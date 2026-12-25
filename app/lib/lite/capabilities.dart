import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// v1.2 capabilities: web search / website fetch, plugins, phone control
/// (Shizuku shell primary, Accessibility fallback) and native helpers
/// (file pick/share, refresh rate, notification, voice input).
/// Everything here fails honestly: no fake success when a route is off.

const int kMaxUploadBytes = 5 * 1024 * 1024 * 1024; // 5 GB app-side cap

String _stripHtml(String html) {
  var text = html
      .replaceAll(RegExp(r'<script[\s\S]*?</script>', caseSensitive: false), ' ')
      .replaceAll(RegExp(r'<style[\s\S]*?</style>', caseSensitive: false), ' ')
      .replaceAll(RegExp(r'<[^>]+>'), ' ');
  text = text
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&nbsp;', ' ');
  return text.replaceAll(RegExp(r'\s+'), ' ').trim();
}

class WebSearchResult {
  const WebSearchResult(this.title, this.url, this.snippet);
  final String title;
  final String url;
  final String snippet;
  Map<String, dynamic> toJson() =>
      {'title': title, 'url': url, 'snippet': snippet};
}

/// Internet search from the app itself, so the agent can search even
/// though its sandbox has no internet. DuckDuckGo HTML endpoint, no key.
Future<List<WebSearchResult>> webSearch(String query, {int limit = 8}) async {
  final uri = Uri.https('html.duckduckgo.com', '/html/', {'q': query});
  final response = await http.get(uri, headers: {
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36',
  }).timeout(const Duration(seconds: 25));
  if (response.statusCode != 200) {
    throw StateError('Web search failed: HTTP ${response.statusCode}');
  }
  final html = response.body;
  final results = <WebSearchResult>[];
  final linkRe = RegExp(
      r'<a[^>]+class="result__a"[^>]+href="([^"]+)"[^>]*>([\s\S]*?)</a>');
  final snippetRe =
      RegExp(r'<a[^>]+class="result__snippet"[^>]*>([\s\S]*?)</a>');
  final snippets = snippetRe.allMatches(html).toList();
  var i = 0;
  for (final match in linkRe.allMatches(html)) {
    if (results.length >= limit) break;
    var url = match.group(1) ?? '';
    // DDG wraps targets in //duckduckgo.com/l/?uddg=<encoded>
    final wrapped = Uri.tryParse(url.startsWith('//') ? 'https:$url' : url);
    final uddg = wrapped?.queryParameters['uddg'];
    if (uddg != null && uddg.isNotEmpty) url = uddg;
    final title = _stripHtml(match.group(2) ?? '');
    final snippet =
        i < snippets.length ? _stripHtml(snippets[i].group(1) ?? '') : '';
    i++;
    if (title.isNotEmpty && url.isNotEmpty) {
      results.add(WebSearchResult(title, url, snippet));
    }
  }
  if (results.isEmpty) {
    throw StateError('Web search returned no results for "$query".');
  }
  return results;
}

/// Fetch a website and return readable text (capped).
Future<Map<String, dynamic>> fetchWebsite(String url) async {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https')) {
    throw StateError('Not a valid http(s) URL: $url');
  }
  final response = await http.get(uri, headers: {
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36',
  }).timeout(const Duration(seconds: 30));
  final body = response.body;
  final isHtml = (response.headers['content-type'] ?? '').contains('html') ||
      body.trimLeft().startsWith('<');
  var text = isHtml ? _stripHtml(body) : body.trim();
  const cap = 30000;
  final truncated = text.length > cap;
  if (truncated) text = text.substring(0, cap);
  return {
    'url': uri.toString(),
    'status': response.statusCode,
    'text': text,
    'truncated': truncated,
  };
}

// ---------------------------------------------------------------- plugins

class LitePlugin {
  const LitePlugin({
    required this.name,
    required this.source,
    this.description = '',
    this.prompt = '',
    this.enabled = true,
    this.compatible = true,
    this.note = '',
  });

  final String name;
  final String source;
  final String description;

  /// Instruction text injected into the system prompt when enabled.
  final String prompt;
  final bool enabled;

  /// False for runtime plugins Lite cannot run
  /// does not ship. Those are listed honestly, never faked as working.
  final bool compatible;
  final String note;

  LitePlugin copyWith({bool? enabled}) => LitePlugin(
        name: name,
        source: source,
        description: description,
        prompt: prompt,
        enabled: enabled ?? this.enabled,
        compatible: compatible,
        note: note,
      );

  Map<String, dynamic> toJson() => {
        'name': name,
        'source': source,
        'description': description,
        'prompt': prompt,
        'enabled': enabled,
        'compatible': compatible,
        'note': note,
      };

  factory LitePlugin.fromJson(Map<String, dynamic> json) => LitePlugin(
        name: json['name'] as String? ?? 'plugin',
        source: json['source'] as String? ?? '',
        description: json['description'] as String? ?? '',
        prompt: json['prompt'] as String? ?? '',
        enabled: json['enabled'] as bool? ?? true,
        compatible: json['compatible'] as bool? ?? true,
        note: json['note'] as String? ?? '',
      );
}

class PluginStore {
  static const _key = 'lite.plugins_v12';

  Future<List<LitePlugin>> list() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null || raw.isEmpty) return [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded
            .whereType<Map>()
            .map((e) => LitePlugin.fromJson(Map<String, dynamic>.from(e)))
            .toList();
      }
    } catch (_) {}
    return [];
  }

  Future<void> _save(List<LitePlugin> plugins) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _key, jsonEncode(plugins.map((p) => p.toJson()).toList()));
  }

  Future<void> setEnabled(String name, bool enabled) async {
    final plugins = await list();
    await _save([
      for (final p in plugins) p.name == name ? p.copyWith(enabled: enabled) : p,
    ]);
  }

  /// Install a built-in prompt pack (Plugin Market skill) offline.
  Future<LitePlugin> installLocal(LitePlugin plugin) async {
    final plugins = await list();
    await _save([plugin, ...plugins.where((p) => p.name != plugin.name)]);
    return plugin;
  }

  Future<void> remove(String name) async {
    final plugins = await list();
    await _save(plugins.where((p) => p.name != name).toList());
  }

  /// Install from a GitHub repo URL (owner/repo or full URL) or any
  /// direct plugin.json / SKILL.md / README URL. A plugin is a prompt
  /// pack: name + description + instructions the agent follows. Code
  /// plugins that need a runtime are marked incompatible, not faked.
  Future<LitePlugin> install(String source) async {
    final src = source.trim();
    if (src.isEmpty) throw StateError('Plugin source is empty.');
    String name = '';
    String description = '';
    String prompt = '';
    var compatible = true;
    var note = '';

    final repoMatch = RegExp(
            r'^(?:https?://github\.com/)?([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+?)(?:\.git)?/?$')
        .firstMatch(src);
    final urls = <String>[];
    if (repoMatch != null && !src.contains('raw.githubusercontent')) {
      final owner = repoMatch.group(1)!;
      final repo = repoMatch.group(2)!;
      name = repo;
      for (final branch in ['main', 'master']) {
        urls.add(
            'https://raw.githubusercontent.com/$owner/$repo/$branch/plugin.json');
        urls.add(
            'https://raw.githubusercontent.com/$owner/$repo/$branch/SKILL.md');
        urls.add(
            'https://raw.githubusercontent.com/$owner/$repo/$branch/README.md');
      }
    } else {
      urls.add(src);
      name = Uri.tryParse(src)?.pathSegments.lastOrNull ?? 'plugin';
    }

    String? body;
    String? usedUrl;
    for (final url in urls) {
      try {
        final r = await http
            .get(Uri.parse(url))
            .timeout(const Duration(seconds: 20));
        if (r.statusCode == 200 && r.body.trim().isNotEmpty) {
          body = r.body;
          usedUrl = url;
          break;
        }
      } catch (_) {}
    }
    if (body == null) {
      throw StateError(
          'Could not fetch plugin from $src (tried plugin.json/SKILL.md/README).');
    }
    if (usedUrl!.endsWith('plugin.json')) {
      try {
        final json = jsonDecode(body);
        if (json is Map) {
          name = (json['name'] as String?)?.trim().isNotEmpty == true
              ? json['name'] as String
              : name;
          description = json['description'] as String? ?? '';
          prompt = (json['prompt'] ?? json['instructions'] ?? '')
              .toString();
          final runtime = '${json['runtime'] ?? ''} ${json['main'] ?? ''}';
          if (runtime.contains('.js') ||
              runtime.contains('.mjs') ||
              runtime.contains('node')) {
            compatible = false;
            note =
                'Runtime plugin — reference hisebe thakbe, code cholbe na.';
          }
        }
      } catch (_) {
        prompt = body;
      }
    } else {
      prompt = body.length > 12000 ? body.substring(0, 12000) : body;
      final firstLine = body
          .split('\n')
          .map((l) => l.replaceAll('#', '').trim())
          .firstWhere((l) => l.isNotEmpty, orElse: () => '');
      description = firstLine.length > 160
          ? firstLine.substring(0, 160)
          : firstLine;
    }
    if (prompt.trim().isEmpty) {
      prompt = 'Plugin "$name" from $src. $description';
    }
    final plugin = LitePlugin(
      name: name,
      source: src,
      description: description,
      prompt: prompt,
      compatible: compatible,
      note: note,
    );
    final plugins = await list();
    await _save([
      plugin,
      ...plugins.where((p) => p.name != plugin.name),
    ]);
    return plugin;
  }

  /// Onner plugin listing. Market
  /// plugins are npm/runtime packages for the full DSH host; Lite lists
  /// them with an honest compatibility verdict instead of pretending.
  Future<List<LitePlugin>> marketList() async {
    final uri = Uri.https('api.github.com',
        '/repos/ccch1mneyyy/dsh-go-market/contents/');
    final r = await http.get(uri, headers: {
      'Accept': 'application/vnd.github+json',
      'User-Agent': 'LiteAgent',
    }).timeout(const Duration(seconds: 25));
    if (r.statusCode != 200) {
      throw StateError(
          'Plugin market unreachable (HTTP ${r.statusCode}). The market repo may have moved.');
    }
    final decoded = jsonDecode(r.body);
    final out = <LitePlugin>[];
    if (decoded is List) {
      for (final entry in decoded.whereType<Map>()) {
        final name = entry['name'] as String? ?? '';
        if (!name.endsWith('.json')) continue;
        // Ajaira repo file (package-lock/policy type) plugin na.
        final lower = name.toLowerCase();
        if (lower.contains('package') || lower.contains('policy') ||
            lower.contains('lock') || lower.startsWith('readme') ||
            lower.startsWith('index')) {
          continue;
        }
        out.add(LitePlugin(
          name: name.replaceAll('.json', ''),
          source: entry['download_url'] as String? ?? entry['html_url'] as String? ?? '',
          description: 'Onner plugin',
          compatible: false,
          note: 'Ei plugin ekhane cholbe na, reference hisebe thakbe.',
          enabled: false,
        ));
      }
    }
    return out;
  }
}

// ------------------------------------------------------------ phone/native

/// Native channel implemented in MainActivity.kt: phone control
/// (Shizuku shell + Accessibility), file pick/share, refresh rate,
/// notification, voice input, settings intents, foreground service.
class NativeLite {
  static const _channel = MethodChannel('lite_agent/native');

  static Future<T?> _call<T>(String method, [Map<String, dynamic>? args]) {
    return _channel.invokeMethod<T>(method, args);
  }

  /// {shizukuRunning, shizukuPermission, accessibilityEnabled}
  static Future<Map<String, dynamic>> phoneStatus() async {
    final r = await _call<Map>('phoneStatus');
    return r == null ? {} : Map<String, dynamic>.from(r);
  }

  static Future<bool> requestShizukuPermission() async =>
      await _call<bool>('requestShizukuPermission') ?? false;

  /// Run one shell command via Shizuku (shell uid, not root).
  /// Returns {exitCode, output} or throws with an honest reason.
  static Future<Map<String, dynamic>> shizukuShell(String command) async {
    final r = await _call<Map>('shizukuShell', {'command': command});
    return r == null ? {} : Map<String, dynamic>.from(r);
  }

  /// Accessibility action: tap/swipe/type/back/home/scroll/readScreen.
  static Future<Map<String, dynamic>> accessibility(
      String action, Map<String, dynamic> args) async {
    final r = await _call<Map>('accessibility', {'action': action, ...args});
    return r == null ? {} : Map<String, dynamic>.from(r);
  }

  static Future<bool> openSettings(String which) async =>
      await _call<bool>('openSettings', {'which': which}) ?? false;

  /// Pick any file(s), any format, up to 5 GB. Returns list of
  /// {name, uri, size, mime, path?} — path only for small files copied
  /// to cache (images for Gemini); large files stay as SAF uris.
  static Future<List<Map<String, dynamic>>> pickFiles() async {
    final r = await _call<List>('pickFiles', {'maxBytes': kMaxUploadBytes});
    if (r == null) return [];
    return r.whereType<Map>().map(Map<String, dynamic>.from).toList();
  }

  /// Copies a picked SAF uri into cache (attached zip extraction).
  /// Returns the cache file path. Cap matches the zip decode limit.
  static Future<String?> copyUriToCache(String uri, String name,
      {int maxBytes = 256 * 1024 * 1024}) {
    return _call<String>('copyUriToCache', {
      'uri': uri,
      'name': name,
      'maxBytes': maxBytes,
    });
  }

  static Future<bool> shareFile(String pathOrUri, String mime) async =>
      await _call<bool>('shareFile', {'target': pathOrUri, 'mime': mime}) ??
      false;

  /// Open a picked file in another app (ACTION_VIEW).
  static Future<bool> openFile(String pathOrUri, String mime) async =>
      await _call<bool>('openFile', {'target': pathOrUri, 'mime': mime}) ??
      false;

  /// Save bytes to Downloads (zip export). Returns saved name/path.
  static Future<String?> saveToDownloads(
      String name, List<int> bytes, String mime) async {
    return _call<String>('saveToDownloads', {
      'name': name,
      'bytes': Uint8List.fromList(bytes),
      'mime': mime,
    });
  }

  static Future<bool> setRefreshRate(double hz) async =>
      await _call<bool>('setRefreshRate', {'hz': hz}) ?? false;

  static Future<List<double>> refreshRates() async {
    final r = await _call<List>('refreshRates');
    return r?.whereType<num>().map((e) => e.toDouble()).toList() ?? [];
  }

  static Future<bool> notify(String title, String body) async =>
      await _call<bool>('notify', {'title': title, 'body': body}) ?? false;

  static Future<bool> setBackgroundRunning(bool on) async =>
      await _call<bool>('setBackgroundRunning', {'on': on}) ?? false;

  /// System speech recognizer; returns recognized text or null.
  static Future<String?> voiceInput() => _call<String>('voiceInput');
}

/// Phone control with route selection: Shizuku shell first when it is
/// running and permitted, Accessibility as fallback. Sensitive actions
/// are gated by the caller (approval callback) before reaching here.
class PhoneControl {
  static Future<Map<String, dynamic>> act(
    String action,
    Map<String, dynamic> args, {
    required bool allowShizuku,
    required bool allowAccessibility,
  }) async {
    final status = await NativeLite.phoneStatus();
    final shizukuReady = allowShizuku &&
        status['shizukuRunning'] == true &&
        status['shizukuPermission'] == true;
    if (shizukuReady) {
      final command = _shellCommand(action, args);
      if (command != null) {
        final r = await NativeLite.shizukuShell(command);
        return {'route': 'shizuku', 'command': command, ...r};
      }
    }
    if (allowAccessibility && status['accessibilityEnabled'] == true) {
      final r = await NativeLite.accessibility(action, args);
      return {'route': 'accessibility', ...r};
    }
    throw StateError(
        'Phone control is not ready. Shizuku running: ${status['shizukuRunning']}, '
        'Shizuku permission: ${status['shizukuPermission']}, '
        'Accessibility enabled: ${status['accessibilityEnabled']}. '
        'Enable Shizuku (start it after every reboot, no root) or turn on '
        'Lite Agent in Android Accessibility settings. Secure/lock/banking '
        'screens cannot be controlled either way.');
  }

  static String? _shellCommand(String action, Map<String, dynamic> args) {
    int n(String key) => (args[key] as num?)?.round() ?? 0;
    switch (action) {
      case 'tap':
        return 'input tap ${n('x')} ${n('y')}';
      case 'swipe':
        return 'input swipe ${n('x1')} ${n('y1')} ${n('x2')} ${n('y2')} ${n('durationMs') == 0 ? 300 : n('durationMs')}';
      case 'type':
        final text = (args['text'] as String? ?? '')
            .replaceAll("'", "'\\''")
            .replaceAll(' ', '%s');
        return "input text '$text'";
      case 'key':
        return 'input keyevent ${args['key'] ?? 'KEYCODE_BACK'}';
      case 'back':
        return 'input keyevent KEYCODE_BACK';
      case 'home':
        return 'input keyevent KEYCODE_HOME';
      case 'scroll':
        final down = args['direction'] != 'up';
        return down
            ? 'input swipe 500 1500 500 600 300'
            : 'input swipe 500 600 500 1500 300';
      case 'open_app':
        final pkg = args['package'] as String? ?? '';
        if (!RegExp(r'^[A-Za-z0-9_.]+$').hasMatch(pkg)) return null;
        return 'monkey -p $pkg -c android.intent.category.LAUNCHER 1';
      case 'read_screen':
        return 'uiautomator dump /sdcard/lite_window_dump.xml && cat /sdcard/lite_window_dump.xml';
      case 'screenshot':
        return 'screencap -p /sdcard/lite_screenshot.png && ls -l /sdcard/lite_screenshot.png';
      case 'shell':
        // Explicit shell tool: still shell uid via Shizuku, never root.
        return args['command'] as String?;
      default:
        return null;
    }
  }
}

/// Read a picked image file for Gemini inlineData. Honest cap: Gemini
/// inline images must stay small; big files are shared/exported, not
/// silently stuffed into the prompt.
Future<Map<String, dynamic>?> imagePartForFile(String path, String mime) async {
  final file = File(path);
  if (!await file.exists()) return null;
  final size = await file.length();
  const cap = 15 * 1024 * 1024;
  if (size > cap) {
    throw StateError(
        'Image is ${(size / 1048576).toStringAsFixed(1)} MB; Gemini inline '
        'image limit here is 15 MB. The file can still be shared/exported.');
  }
  final bytes = await file.readAsBytes();
  return {
    'inlineData': {'mimeType': mime, 'data': base64Encode(bytes)},
  };
}
