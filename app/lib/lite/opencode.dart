import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import 'linux_env.dart';
import 'lite_settings.dart';
import 'providers.dart';

/// OpenCode engine (optional, inside Ubuntu/PRoot). Pi tools and
/// Gemini direct stay available; this is an alternative engine on
/// the same Project/Playground workspace. Server binds loopback
/// only with a random password; provider keys are passed to the
/// server process environment, never written into the config file.
class OpenCodeEngine {
  OpenCodeEngine({MethodChannel? channel, LinuxEnv? linux})
      : _channel = channel ?? const MethodChannel('lite_agent/linux'),
        _linux = linux ?? LinuxEnv();

  final MethodChannel _channel;
  final LinuxEnv _linux;

  static const version = '2.6.7';
  static const downloadUrl =
      'https://github.com/anomalyco/opencode/releases/download/'
      'v$version/opencode-linux-arm64.tar.gz';
  static const sha256 =
      '0dfa90d9c80b232d017b6d14432306e47ed491eb9e99efdf2a8c2b4e261ee184';
  static const downloadBytes = 127608651;
  static const port = 4096;

  String? _password;

  Future<bool> isInstalled() async {
    final rootfs = await _linux.rootfsDir();
    return File('${rootfs.path}/usr/local/bin/opencode').exists();
  }

  /// Downloads the pinned arm64 binary (127.6 MB), verifies
  /// SHA-256 in the guest, installs to /usr/local/bin/opencode.
  /// Progress polls the guest log (curl % + speed).
  Future<Map<String, dynamic>> install({
    void Function(PackProgress progress)? onProgress,
    void Function(String line)? onLog,
  }) async {
    final watch = Stopwatch()..start();
    final rootfs = await _linux.rootfsDir();
    final logFile = File('${rootfs.path}/var/log/lite-opencode.log');
    final poll = onProgress == null
        ? null
        : Stream.periodic(const Duration(milliseconds: 700)).listen((_) async {
            try {
              if (!await logFile.exists()) return;
              final text = await logFile.readAsString();
              final matches =
                  RegExp(r'(\d+(?:\.\d+)?)%').allMatches(text).toList();
              final pct = matches.isEmpty
                  ? null
                  : (double.tryParse(matches.last.group(1)!) ?? 0) / 100;
              final speedMatch =
                  RegExp(r'([\d.]+[KMG])\s*$', multiLine: true)
                      .allMatches(text)
                      .toList();
              var speed = 0.0;
              if (speedMatch.isNotEmpty) {
                final raw = speedMatch.last.group(1)!;
                final v = double.tryParse(
                        raw.substring(0, raw.length - 1)) ??
                    0;
                speed = v *
                    switch (raw[raw.length - 1]) {
                      'K' => 1024,
                      'M' => 1024 * 1024,
                      'G' => 1024 * 1024 * 1024,
                      _ => 1,
                    };
              }
              onProgress(PackProgress(
                stage: pct != null && pct >= 1 ? 'unpack' : 'download',
                percent: pct == null ? null : pct * 0.9,
                speedBps: speed,
                downloadedBytes:
                    pct == null ? 0 : (downloadBytes * pct).round(),
                totalBytes: downloadBytes,
                elapsedSec: watch.elapsed.inSeconds,
                etaSec: speed > 0 && pct != null && pct < 1
                    ? ((downloadBytes * (1 - pct)) / speed).round()
                    : null,
              ));
            } catch (_) {}
          });
    try {
      onLog?.call(
          'Downloading OpenCode v$version (127.6 MB, SHA-256 verified)…');
      final script = 'set -o pipefail; { '
          'apt-get update >/dev/null 2>&1; '
          'apt-get install -y --no-install-recommends curl ca-certificates tar >/dev/null 2>&1; '
          'cd /tmp && curl -L --progress-bar -o opencode.tar.gz $downloadUrl && '
          'echo "$sha256  opencode.tar.gz" | sha256sum -c - && '
          'tar -xzf opencode.tar.gz && '
          'install -m 0755 opencode /usr/local/bin/opencode 2>/dev/null || '
          'install -m 0755 opencode-linux-arm64 /usr/local/bin/opencode; '
          'rm -f /tmp/opencode.tar.gz; '
          '/usr/local/bin/opencode --version; '
          '} 2>&1 | tee /var/log/lite-opencode.log';
      final result = await _linux.runCommand(script, timeoutSec: 1800);
      onProgress?.call(PackProgress(
        stage: result['exitCode'] == 0 ? 'done' : 'prepare',
        percent: result['exitCode'] == 0 ? 1 : null,
        downloadedBytes: downloadBytes,
        totalBytes: downloadBytes,
        elapsedSec: watch.elapsed.inSeconds,
      ));
      return result;
    } finally {
      await poll?.cancel();
    }
  }

  /// Writes opencode.json with provider definitions. Keys are
  /// referenced as {env:NAME} and supplied only via the server
  /// process environment — never persisted in the config file.
  Future<Map<String, String>> syncConfig(LiteSettings settings) async {
    final rootfs = await _linux.rootfsDir();
    final env = <String, String>{};
    final providers = <String, dynamic>{};
    for (final preset in providerPresets) {
      final key = settings.providerKey(preset.id);
      if (key.trim().isEmpty) continue;
      final envName = 'LITE_${preset.id.toUpperCase()}_API_KEY';
      env[envName] = key.trim();
      if (preset.nativeGemini) {
        providers['google'] = {
          'options': {'apiKey': '{env:$envName}'},
        };
      } else {
        final base = settings.providerBaseUrl(preset.id, preset.baseUrl);
        if (base.trim().isEmpty) continue;
        providers[preset.id] = {
          'npm': '@ai-sdk/openai-compatible',
          'name': preset.label,
          'options': {
            'baseURL': base.trim(),
            'apiKey': '{env:$envName}',
          },
          'models': {
            settings.providerModel(preset.id, preset.defaultModel): {},
          },
        };
      }
    }
    final dir = Directory('${rootfs.path}/root/.config/opencode');
    await dir.create(recursive: true);
    final file = File('${dir.path}/opencode.json');
    await file.writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        '\$schema': 'https://opencode.ai/config.json',
        'provider': providers,
      }),
      flush: true,
    );
    return env;
  }

  String _newPassword() {
    final rand = Random.secure();
    return base64UrlEncode(List.generate(24, (_) => rand.nextInt(256)));
  }

  /// Starts `opencode serve` on 127.0.0.1:[port] with basic auth.
  Future<void> startServer(LiteSettings settings) async {
    final env = await syncConfig(settings);
    _password = _newPassword();
    final rootfs = await _linux.rootfsDir();
    await _channel.invokeMethod('startServer', {
      'rootfs': rootfs.path,
      'command':
          'cd /root/workspace && exec opencode serve --hostname 127.0.0.1 --port $port',
      'env': {...env, 'OPENCODE_SERVER_PASSWORD': _password},
    });
    // Wait for the server to answer (loopback only).
    for (var i = 0; i < 60; i++) {
      try {
        final res = await http
            .get(Uri.parse('http://127.0.0.1:$port/global/health'),
                headers: _authHeaders)
            .timeout(const Duration(seconds: 2));
        if (res.statusCode == 200) return;
      } catch (_) {}
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    throw ProviderException(
        'OpenCode server did not start on 127.0.0.1:$port. '
        'Check Linux Environment install log.');
  }

  Map<String, String> get _authHeaders => {
        'Authorization':
            'Basic ${base64Encode(utf8.encode('opencode:${_password ?? ''}'))}',
        'Content-Type': 'application/json',
      };

  Future<void> stopServer() async {
    await _channel.invokeMethod('stopServer');
    _password = null;
  }

  /// Sends one prompt through the server session API in the shared
  /// workspace; falls back to `opencode run` CLI if the API shape
  /// differs. Returns assistant text.
  Future<String> runPrompt({
    required LiteSettings settings,
    required String prompt,
    required String workspaceGuestPath,
    void Function(String line)? onProgress,
  }) async {
    if (!await isInstalled()) {
      throw ProviderException(
          'OpenCode is not installed. Settings > Linux Environment > '
          'OpenCode > Install (127.6 MB), or switch engine back to Direct.');
    }
    final preset = providerById(settings.activeProvider);
    final providerId = preset.nativeGemini ? 'google' : preset.id;
    final modelId = preset.nativeGemini
        ? settings.modelId
        : settings.providerModel(preset.id, preset.defaultModel);
    try {
      await startServer(settings);
      onProgress?.call('OpenCode server ready (127.0.0.1:$port)');
      final sessionRes = await http
          .post(
            Uri.parse(
                'http://127.0.0.1:$port/session?directory=$workspaceGuestPath'),
            headers: _authHeaders,
            body: jsonEncode({'title': 'Lite Agent'}),
          )
          .timeout(const Duration(seconds: 30));
      if (sessionRes.statusCode >= 300) {
        throw ProviderException('session HTTP ${sessionRes.statusCode}');
      }
      final session = jsonDecode(sessionRes.body) as Map;
      final sessionId = '${session['id']}';
      final msgRes = await http
          .post(
            Uri.parse('http://127.0.0.1:$port/session/$sessionId/message'),
            headers: _authHeaders,
            body: jsonEncode({
              'model': {'providerID': providerId, 'modelID': modelId},
              'parts': [
                {'type': 'text', 'text': prompt},
              ],
            }),
          )
          .timeout(const Duration(minutes: 30));
      if (msgRes.statusCode >= 300) {
        throw ProviderException('message HTTP ${msgRes.statusCode}: '
            '${msgRes.body.length > 300 ? msgRes.body.substring(0, 300) : msgRes.body}');
      }
      final decoded = jsonDecode(msgRes.body) as Map;
      final parts = decoded['parts'] as List? ?? const [];
      final text = [
        for (final part in parts)
          if (part is Map && part['type'] == 'text') '${part['text'] ?? ''}',
      ].join('\n').trim();
      return text.isEmpty ? '(OpenCode finished without text output)' : text;
    } on ProviderException {
      rethrow;
    } catch (e) {
      // API shape mismatch: CLI fallback in the same workspace.
      onProgress?.call('OpenCode API fallback to CLI run…');
      final env = await syncConfig(settings);
      final exports = env.entries
          .map((e) => "export ${e.key}='${e.value.replaceAll("'", "'\\''")}'")
          .join('; ');
      final escaped = prompt.replaceAll("'", "'\\''");
      final result = await _linux.runCommand(
        '$exports; cd $workspaceGuestPath && '
        "opencode run --model $providerId/$modelId '$escaped'",
        timeoutSec: 1800,
        cwd: workspaceGuestPath,
      );
      if (result['exitCode'] != 0) {
        throw ProviderException(
            'OpenCode failed (exit ${result['exitCode']}): ${result['output']}');
      }
      return '${result['output']}'.trim();
    } finally {
      await stopServer().catchError((_) {});
    }
  }
}
