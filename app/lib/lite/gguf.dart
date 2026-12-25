import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'capabilities.dart';
import 'linux_env.dart';
import 'providers.dart';

/// One GGUF model on disk, with header metadata (PocketPal-style
/// list: architecture, quant, params, trained context).
typedef GgufModelInfo = ({
  String name,
  int bytes,
  String quant,
  String arch,
  String modelName,
  int params,
  int contextLength,
  String path,
});

/// Sampling + context settings (Settings > Agent Engine > GGUF).
class GgufSampling {
  const GgufSampling({
    this.contextSize = 2048,
    this.temp = 0.7,
    this.topP = 0.9,
    this.topK = 40,
    this.repeatPenalty = 1.1,
    this.threads = 0,
  });
  final int contextSize;
  final double temp;
  final double topP;
  final int topK;
  final double repeatPenalty;

  /// 0 = auto (big cores).
  final int threads;
}

/// GGUF local models, PocketPal-style: native llama.cpp JNI
/// in-process with mmap — Ubuntu/PRoot lage na, je kono .gguf
/// model try kora jay. PRoot llama-server ekhon shudhu fallback.
/// OpenCode/Pi er jonno native engine er upre loopback
/// OpenAI-compatible mini server (127.0.0.1:8080) chole.
class GgufEngine {
  GgufEngine({MethodChannel? channel, LinuxEnv? linux})
      : _channel = channel ?? const MethodChannel('lite_agent/linux'),
        _linux = linux ?? LinuxEnv();

  final MethodChannel _channel;
  final LinuxEnv _linux;

  static const _native = MethodChannel('lite_agent/llama');
  static const _stream = EventChannel('lite_agent/llama_stream');

  static const version = 'b13710';
  static const downloadUrl =
      'https://github.com/ggml-org/llama.cpp/releases/download/'
      '$version/llama-$version-bin-ubuntu-arm64.tar.gz';
  static const sha256 =
      'e589a316a56925268b60adb13f9516f9f0a1d737b3175d5050fd1c925c70b8d8';
  static const downloadBytes = 20265844;
  static const port = 8080;
  static const baseUrl = 'http://127.0.0.1:$port/v1';

  /// Last sampling the user picked; local server + OpenCode use it.
  static GgufSampling sampling = const GgufSampling();
  static String loadedModelName = '';
  static Map<String, dynamic> lastLoadMeta = const {};
  static HttpServer? _server;
  static bool _generating = false;

  static void configure(GgufSampling value) => sampling = value;

  // ---------------------------------------------------------- dirs

  Future<Directory> modelsDir() async {
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/models');
    await dir.create(recursive: true);
    return dir;
  }

  Future<Directory> _legacyDir() async {
    final rootfs = await _linux.rootfsDir();
    return Directory('${rootfs.path}/root/models');
  }

  /// Native engine built into the APK — download lage na.
  Future<bool> isInstalled() async {
    try {
      final r = await _native.invokeMapMethod<String, dynamic>('ping');
      return r?['ok'] == true;
    } catch (_) {
      return false;
    }
  }

  /// Kept for the old Package tile: native engine is built-in,
  /// nothing to install. PRoot pack install is [installLinuxPack].
  Future<Map<String, dynamic>> install({
    void Function(PackProgress progress)? onProgress,
    void Function(String line)? onLog,
  }) async {
    onLog?.call('Native llama.cpp engine APK er vitorei ache — '
        'Ubuntu/download lage na.');
    onProgress?.call(const PackProgress(
        stage: 'done', percent: 1, downloadedBytes: 0, totalBytes: 0,
        elapsedSec: 0));
    return {'exitCode': 0, 'output': 'native built-in'};
  }

  Future<List<GgufModelInfo>> listModels() async {
    final seen = <String>{};
    final out = <GgufModelInfo>[];
    for (final dir in [await modelsDir(), await _legacyDir()]) {
      if (!await dir.exists()) continue;
      await for (final entry in dir.list()) {
        if (entry is! File || !entry.path.toLowerCase().endsWith('.gguf')) {
          continue;
        }
        final name = entry.uri.pathSegments.last;
        if (!seen.add(name)) continue;
        out.add(await describeModel(entry));
      }
    }
    out.sort((a, b) => a.name.compareTo(b.name));
    return out;
  }

  /// Header metadata for one model file (no weights loaded).
  static Future<GgufModelInfo> describeModel(File file) async {
    final name = file.uri.pathSegments.last;
    final bytes = await file.length();
    var quant = RegExp(r'(IQ\d[_A-Z0-9]*|Q\d[_A-Z0-9]*|F16|BF16|F32)',
                caseSensitive: false)
            .firstMatch(name)
            ?.group(1)
            ?.toUpperCase() ??
        '';
    var arch = '';
    var modelName = '';
    var params = 0;
    var contextLength = 0;
    try {
      final meta = await readGgufMetadata(file);
      arch = '${meta['general.architecture'] ?? ''}';
      modelName = '${meta['general.name'] ?? ''}';
      params = (meta['_params'] as int?) ?? 0;
      contextLength =
          (meta['$arch.context_length'] as num?)?.toInt() ?? 0;
      if (quant.isEmpty) {
        quant = ggufFileTypeName((meta['general.file_type'] as num?)?.toInt());
      }
    } catch (_) {
      // Header pora na gele filename thekei ja pai.
    }
    return (
      name: name,
      bytes: bytes,
      quant: quant.isEmpty ? 'unknown' : quant,
      arch: arch,
      modelName: modelName,
      params: params,
      contextLength: contextLength,
      path: file.path,
    );
  }

  Future<String?> pickAndImportModel() async {
    final picked = await NativeLite.pickFiles();
    if (picked.isEmpty) return null;
    final file = picked.first;
    final name = '${file['name'] ?? 'model.gguf'}';
    if (!name.toLowerCase().endsWith('.gguf')) {
      throw ProviderException('Selected file is not a .gguf model: $name');
    }
    final dir = await modelsDir();
    final target = File('${dir.path}/$name');
    final path = file['path'] as String?;
    if (path != null && await File(path).exists()) {
      if (File(path).absolute.path != target.absolute.path) {
        await File(path).copy(target.path);
        if (await target.length() != await File(path).length()) {
          await target.delete().catchError((_) => target);
          throw ProviderException(
              'Model copy pura hoy nai (size mile nai) — abar import koro.');
        }
      }
    } else {
      final uri = '${file['uri'] ?? ''}';
      final copied = await NativeLite.copyUriToCache(uri, name,
          maxBytes: 16 * 1024 * 1024 * 1024);
      if (copied == null) throw ProviderException('Could not copy model file.');
      await File(copied).copy(target.path);
      await File(copied).delete().catchError((_) => File(copied));
    }
    return name;
  }

  Future<void> deleteModel(String name) async {
    for (final dir in [await modelsDir(), await _legacyDir()]) {
      final file = File('${dir.path}/$name');
      if (await file.exists()) await file.delete();
    }
  }

  Future<File?> _resolveModel(String name) async {
    for (final dir in [await modelsDir(), await _legacyDir()]) {
      final file = File('${dir.path}/$name');
      if (await file.exists() && await file.length() > 0) return file;
    }
    return null;
  }

  // ---------------------------------------------------------- load

  /// Loads [modelName] in the native engine (mmap). Je kono model
  /// try kora jabe — RAM warning UI te, block na. Fail hole real
  /// llama.cpp log shoho error.
  Future<void> load(String modelName, {int? contextSize}) async {
    final file = await _resolveModel(modelName);
    if (file == null) {
      throw ProviderException(
          'Model file pawa gelo na: $modelName — file ta abar import koro.');
    }
    final size = await file.length();
    final raf = await file.open();
    final magic = await raf.read(4);
    await raf.close();
    if (size < 1024 * 1024 ||
        magic.length < 4 ||
        magic[0] != 0x47 || magic[1] != 0x47 ||
        magic[2] != 0x55 || magic[3] != 0x46) {
      throw ProviderException(
          'Model file vanga/truncated mone hocche: $modelName '
          '(${(size / 1048576).toStringAsFixed(1)} MB, GGUF header nai) '
          '— file ta abar import koro. Path: ${file.path}');
    }
    final ctx = (contextSize ?? sampling.contextSize).clamp(512, 8192).toInt();
    String? out;
    try {
      out = await _native.invokeMethod<String>('load', {
        'path': file.path,
        'contextSize': ctx,
        'threads': sampling.threads,
      });
    } on MissingPluginException {
      // Native lib nai (purono build) — PRoot fallback.
      return loadViaLinux(modelName, contextSize: ctx);
    } on PlatformException catch (e) {
      throw ProviderException('GGUF native load fail: ${e.message}');
    }
    if (out == null || out.startsWith('ERROR:')) {
      throw ProviderException(
          '$modelName load hoy nai.\n${out ?? 'native kono answer dey nai'}');
    }
    try {
      lastLoadMeta = jsonDecode(out) as Map<String, dynamic>;
    } catch (_) {
      lastLoadMeta = const {};
    }
    loadedModelName = modelName;
    await _startLocalServer();
  }

  /// Ek screenshot ei karon bojhar moto GGUF test log: native lib,
  /// model file, load time, choto generation, tok/s ba real error.
  /// Kokhono throw kore na.
  Future<String> diagnose(String modelName) async {
    final log = StringBuffer('GGUF test log\n');
    try {
      final ping = await _native
          .invokeMapMethod<String, dynamic>('ping')
          .timeout(const Duration(seconds: 10));
      log.writeln('native lib: ${ping?['ok'] == true ? 'OK' : 'FAIL'}'
          '${ping?['error'] != null ? ' (${ping!['error']})' : ''}');
      log.writeln('cores: ${ping?['cores']} · loaded: ${ping?['loaded']}'
          ' · loadedPath: ${ping?['loadedPath']}');
    } catch (e) {
      log.writeln('native lib: FAIL ($e)');
      return log.toString();
    }
    final file = await _resolveModel(modelName);
    if (file == null) {
      log.writeln('model file: PAAWA JAY NAI ($modelName)');
      final models = await listModels().catchError((_) => <GgufModelInfo>[]);
      log.writeln('disk e model: '
          '${models.map((m) => '${m.name} (${(m.bytes / 1048576).round()} MB)').join(', ')}');
      return log.toString();
    }
    final info = await describeModel(file);
    log.writeln('model: ${info.name}');
    log.writeln('path: ${info.path}');
    log.writeln('size: ${(info.bytes / 1048576).toStringAsFixed(0)} MB · '
        'arch: ${info.arch} · quant: ${info.quant} · '
        'params: ${info.params} · trained ctx: ${info.contextLength}');
    final sw = Stopwatch()..start();
    try {
      await load(modelName);
      log.writeln('load: OK (${sw.elapsedMilliseconds} ms, '
          'ctx ${sampling.contextSize})');
      if (lastLoadMeta.isNotEmpty) {
        log.writeln('native meta: arch ${lastLoadMeta['arch']} · '
            'params ${lastLoadMeta['params']} · '
            'trained ctx ${lastLoadMeta['n_ctx_train']} · '
            'desc ${lastLoadMeta['desc']}');
      }
    } catch (e) {
      log.writeln('load: FAIL (${sw.elapsedMilliseconds} ms)\n$e');
      return log.toString();
    }
    sw.reset();
    final out = StringBuffer();
    try {
      final stats = await generate(
        [
          {'role': 'system', 'content': 'Choto kore answer dao.'},
          {'role': 'user', 'content': 'Hi, ek line e bolo tumi ke.'},
        ],
        maxTokens: 32,
        onToken: out.write,
        onProgress: (line) => log.writeln(line),
      );
      log.writeln('generate: OK (${sw.elapsedMilliseconds} ms, '
          'prompt ${stats['prompt_tokens']} token, '
          '${stats['tokens']} token, ${stats['tok_s']} tok/s)');
      log.writeln('answer: ${out.toString().trim()}');
    } catch (e) {
      log.writeln('generate: FAIL (${sw.elapsedMilliseconds} ms)\n$e');
    }
    return log.toString();
  }

  Future<void> unload() async {
    await stopGeneration();
    try {
      await _native.invokeMethod('unload');
    } catch (_) {}
    loadedModelName = '';
    await _server?.close(force: true);
    _server = null;
    // PRoot fallback server thakle setao bondho.
    try {
      await _channel.invokeMethod('stopServer');
    } catch (_) {}
  }

  Future<bool> isLoaded() async {
    try {
      final r = await _native.invokeMapMethod<String, dynamic>('ping');
      if (r?['loaded'] == true) return true;
    } catch (_) {}
    try {
      final res = await http
          .get(Uri.parse('http://127.0.0.1:$port/health'))
          .timeout(const Duration(seconds: 2));
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  Future<void> stopGeneration() async {
    try {
      await _native.invokeMethod('stop');
    } catch (_) {}
  }

  // ------------------------------------------------------ generate

  /// Token-by-token streaming generation. [messages] OpenAI style
  /// role/content; model er nijer chat template native side e.
  /// Returns stats map (tokens, tok_s, prompt_tokens, stopped).
  Future<Map<String, dynamic>> generate(
    List<Map<String, String>> messages, {
    int maxTokens = 1024,
    GgufSampling? withSampling,
    void Function(String piece)? onToken,
    void Function(String line)? onProgress,
  }) async {
    if (_generating) {
      throw ProviderException('GGUF generation cholche, ektu wait koro.');
    }
    _generating = true;
    final s = withSampling ?? sampling;
    StreamSubscription<dynamic>? sub;
    try {
      if (onToken != null || onProgress != null) {
        sub = _stream.receiveBroadcastStream().listen((event) {
          if (event is! String || event.isEmpty) return;
          if (onToken == null && !event.startsWith('\u0001PROMPT:')) {
            return;
          }
          // Native prompt-progress marker, token na.
          if (event.startsWith('\u0001PROMPT:')) {
            onProgress?.call(
                'Prompt porche ${event.substring(8)} token…');
            return;
          }
          onToken?.call(event);
        });
      }
      final out = await _native.invokeMethod<String>('generate', {
        'roles': [for (final m in messages) m['role'] ?? 'user'],
        'contents': [for (final m in messages) m['content'] ?? ''],
        'maxTokens': maxTokens,
        'temp': s.temp,
        'topP': s.topP,
        'topK': s.topK,
        'repeatPenalty': s.repeatPenalty,
      });
      if (out == null || out.startsWith('ERROR:')) {
        throw ProviderException(out ?? 'GGUF generation fail');
      }
      final decoded = jsonDecode(out);
      return decoded is Map<String, dynamic> ? decoded : {};
    } finally {
      await sub?.cancel();
      _generating = false;
    }
  }

  // ------------------------------------------- local OpenAI server

  /// Loopback OpenAI-compatible server over the native engine, so
  /// OpenCode (Ubuntu vitore) ar Pi ek-i baseUrl diye model use
  /// korte pare. PRoot shared network namespace, tai guest theke
  /// 127.0.0.1:8080 host ei ashe.
  Future<void> _startLocalServer() async {
    if (_server != null) return;
    try {
      _server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    } catch (_) {
      return; // port busy (PRoot server cholche) — setai choluk
    }
    _server!.listen((request) async {
      try {
        await _handleLocal(request);
      } catch (e) {
        try {
          request.response
            ..statusCode = 500
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'error': {'message': '$e'}}));
          await request.response.close();
        } catch (_) {}
      }
    });
  }

  Future<void> _handleLocal(HttpRequest request) async {
    final path = request.uri.path;
    if (path == '/health') {
      request.response
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'status': 'ok'}));
      return request.response.close();
    }
    if (path == '/v1/models') {
      request.response
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({
          'object': 'list',
          'data': [
            {'id': loadedModelName, 'object': 'model'}
          ],
        }));
      return request.response.close();
    }
    if (path != '/v1/chat/completions' || request.method != 'POST') {
      request.response.statusCode = 404;
      return request.response.close();
    }
    final body = jsonDecode(await utf8.decoder.bind(request).join())
        as Map<String, dynamic>;
    final messages = <Map<String, String>>[
      for (final m in (body['messages'] as List? ?? const []))
        if (m is Map)
          {
            'role': '${m['role'] ?? 'user'}',
            'content': m['content'] is String
                ? m['content'] as String
                : jsonEncode(m['content'] ?? ''),
          },
    ];
    final stream = body['stream'] == true;
    final maxTokens = (body['max_tokens'] as num?)?.toInt() ?? 1024;
    final s = GgufSampling(
      contextSize: sampling.contextSize,
      temp: (body['temperature'] as num?)?.toDouble() ?? sampling.temp,
      topP: (body['top_p'] as num?)?.toDouble() ?? sampling.topP,
      topK: sampling.topK,
      repeatPenalty: sampling.repeatPenalty,
      threads: sampling.threads,
    );
    if (stream) {
      request.response.headers
        ..contentType = ContentType('text', 'event-stream')
        ..set('Cache-Control', 'no-cache');
      final stats = await generate(messages,
          maxTokens: maxTokens, withSampling: s, onToken: (piece) {
        request.response.write('data: ${jsonEncode({
              'id': 'chatcmpl-lite',
              'object': 'chat.completion.chunk',
              'model': loadedModelName,
              'choices': [
                {
                  'index': 0,
                  'delta': {'content': piece},
                  'finish_reason': null,
                }
              ],
            })}\n\n');
        request.response.flush();
      });
      request.response.write('data: ${jsonEncode({
            'id': 'chatcmpl-lite',
            'object': 'chat.completion.chunk',
            'model': loadedModelName,
            'choices': [
              {'index': 0, 'delta': {}, 'finish_reason': 'stop'}
            ],
            'usage': {
              'prompt_tokens': stats['prompt_tokens'] ?? 0,
              'completion_tokens': stats['tokens'] ?? 0,
            },
          })}\n\ndata: [DONE]\n\n');
      return request.response.close();
    }
    final text = StringBuffer();
    final stats = await generate(messages,
        maxTokens: maxTokens, withSampling: s, onToken: text.write);
    request.response
      ..headers.contentType = ContentType.json
      ..write(jsonEncode({
        'id': 'chatcmpl-lite',
        'object': 'chat.completion',
        'model': loadedModelName,
        'choices': [
          {
            'index': 0,
            'message': {'role': 'assistant', 'content': text.toString()},
            'finish_reason': 'stop',
          }
        ],
        'usage': {
          'prompt_tokens': stats['prompt_tokens'] ?? 0,
          'completion_tokens': stats['tokens'] ?? 0,
        },
      }));
    return request.response.close();
  }

  // --------------------------------------------- PRoot fallback

  static const logGuestPath = '/var/log/lite-gguf.log';

  /// Phone-safe PRoot server args (fallback path only).
  static String serverCommand(String modelName, int contextSize, int ubatch) {
    final quoted = "'/root/models/${modelName.replaceAll("'", "'\\''")}'";
    return 'mkdir -p /var/log; : > $logGuestPath; '
        'exec /opt/llama/llama-server -m $quoted '
        '--host 127.0.0.1 --port $port '
        '-c $contextSize -np 1 -b 512 -ub $ubatch -t 4 '
        '--jinja --load-mode mmap --no-warmup '
        '>>$logGuestPath 2>&1';
  }

  Future<String> _logTail(Directory rootfs) async {
    try {
      final file = File('${rootfs.path}$logGuestPath');
      if (!await file.exists()) return '(log file nai)';
      final lines = (await file.readAsString())
          .split('\n')
          .where((l) => l.trim().isNotEmpty)
          .toList();
      final tail = lines.skip(lines.length > 12 ? lines.length - 12 : 0);
      var text = tail.join('\n');
      if (text.length > 1500) text = text.substring(text.length - 1500);
      return text.isEmpty ? '(log khali)' : text;
    } catch (_) {
      return '(log pora gelo na)';
    }
  }

  /// Old PRoot llama-server load. Native engine-i default; eta
  /// shudhu native lib na thakle fallback.
  Future<void> loadViaLinux(String modelName,
      {int contextSize = 2048}) async {
    final rootfs = await _linux.rootfsDir();
    final modelFile = File('${rootfs.path}/root/models/$modelName');
    if (!await modelFile.exists() || await modelFile.length() == 0) {
      throw ProviderException(
          'Model file pawa gelo na: /root/models/$modelName');
    }
    if (!await File('${rootfs.path}/opt/llama/llama-server').exists()) {
      throw ProviderException(
          'Native engine nai ar llama pack-o install nai.');
    }
    await _channel.invokeMethod('startServer', {
      'rootfs': rootfs.path,
      'command': serverCommand(modelName, contextSize, 256),
      'env': <String, String>{},
    });
    for (var i = 0; i < 300; i++) {
      try {
        final res = await http
            .get(Uri.parse('http://127.0.0.1:$port/health'))
            .timeout(const Duration(seconds: 2));
        if (res.statusCode == 200) {
          loadedModelName = modelName;
          return;
        }
      } catch (_) {}
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    throw ProviderException(
        'llama-server load hoy nai.\nLog:\n${await _logTail(rootfs)}');
  }
}

/// GGUF header metadata parser (weights na porei). Returns KV map
/// plus `_params` (tensor dims theke mot parameter).
Future<Map<String, Object?>> readGgufMetadata(File file) async {
  final raf = await file.open();
  try {
    final length = await raf.length();
    final head = await raf.read(length < 32 * 1024 * 1024
        ? length
        : 32 * 1024 * 1024);
    return parseGgufMetadata(head);
  } finally {
    await raf.close();
  }
}

/// Pure parser, testable. Throws FormatException on bad magic.
Map<String, Object?> parseGgufMetadata(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  var pos = 0;
  int u32() {
    final v = data.getUint32(pos, Endian.little);
    pos += 4;
    return v;
  }

  int u64() {
    final v = data.getUint64(pos, Endian.little);
    pos += 8;
    return v;
  }

  String str() {
    final len = u64();
    if (len < 0 || pos + len > bytes.length) {
      throw const FormatException('gguf string overflow');
    }
    final s = utf8.decode(bytes.sublist(pos, pos + len),
        allowMalformed: true);
    pos += len;
    return s;
  }

  Object? value(int type) {
    switch (type) {
      case 0:
        return bytes[pos++];
      case 1:
        return data.getInt8(pos++);
      case 2:
        final v = data.getUint16(pos, Endian.little);
        pos += 2;
        return v;
      case 3:
        final v = data.getInt16(pos, Endian.little);
        pos += 2;
        return v;
      case 4:
        return u32();
      case 5:
        final v = data.getInt32(pos, Endian.little);
        pos += 4;
        return v;
      case 6:
        final v = data.getFloat32(pos, Endian.little);
        pos += 4;
        return v;
      case 7:
        return bytes[pos++] != 0;
      case 8:
        return str();
      case 9:
        final elemType = u32();
        final count = u64();
        // Boro array (tokenizer tokens) skip — shudhu count rakho.
        for (var i = 0; i < count; i++) {
          if (elemType == 8) {
            pos += u64(); // string decode na kore skip
          } else {
            value(elemType);
          }
        }
        return count;
      case 10:
        return u64();
      case 11:
        final v = data.getInt64(pos, Endian.little);
        pos += 8;
        return v;
      case 12:
        final v = data.getFloat64(pos, Endian.little);
        pos += 8;
        return v;
      default:
        throw FormatException('gguf unknown value type $type');
    }
  }

  if (bytes.length < 24 ||
      bytes[0] != 0x47 || // G
      bytes[1] != 0x47 ||
      bytes[2] != 0x55 || // U
      bytes[3] != 0x46) {
    // F
    throw const FormatException('not a GGUF file');
  }
  pos = 4;
  u32(); // version
  final tensorCount = u64();
  final kvCount = u64();
  final meta = <String, Object?>{};
  // Header 16MB er beshi hote pare (Qwen tokenizer array boro) —
  // majhkhane kata porle ja parse hoise tai rakho, pura metadata
  // fele dio na (arch/ctx agei ashe, params pore).
  try {
    for (var i = 0; i < kvCount; i++) {
      final key = str();
      final type = u32();
      meta[key] = value(type);
    }
  } catch (_) {
    meta['_params'] = 0;
    return meta;
  }
  var params = 0;
  try {
    for (var i = 0; i < tensorCount; i++) {
      str(); // tensor name
      final dims = u32();
      var count = 1;
      for (var d = 0; d < dims; d++) {
        count *= u64();
      }
      u32(); // tensor type
      u64(); // offset
      params += count;
    }
  } catch (_) {}
  meta['_params'] = params;
  return meta;
}

/// general.file_type (llama_ftype) -> quant label.
String ggufFileTypeName(int? fileType) => switch (fileType) {
      0 => 'F32',
      1 => 'F16',
      2 => 'Q4_0',
      3 => 'Q4_1',
      7 => 'Q8_0',
      8 => 'Q5_0',
      9 => 'Q5_1',
      10 => 'Q2_K',
      11 => 'Q3_K_S',
      12 => 'Q3_K_M',
      13 => 'Q3_K_L',
      14 => 'Q4_K_S',
      15 => 'Q4_K_M',
      16 => 'Q5_K_S',
      17 => 'Q5_K_M',
      18 => 'Q6_K',
      19 => 'IQ2_XXS',
      20 => 'IQ2_XS',
      21 => 'Q2_K_S',
      22 => 'IQ3_XS',
      23 => 'IQ3_XXS',
      24 => 'IQ1_S',
      25 => 'IQ4_NL',
      26 => 'IQ3_S',
      27 => 'IQ3_M',
      28 => 'IQ2_S',
      29 => 'IQ2_M',
      30 => 'IQ4_XS',
      31 => 'IQ1_M',
      32 => 'BF16',
      _ => '',
    };

/// RAM estimate label: model bytes + KV cache rough. Warning only,
/// kokhono block na — je kono model try kora jabe.
String ggufRamEstimate(int modelBytes, int contextSize) {
  final kvMb = contextSize * 0.04; // ~40KB/token rough 3B class
  final totalGb = (modelBytes / (1024 * 1024 * 1024)) + kvMb / 1024;
  return '~${totalGb.toStringAsFixed(1)} GB RAM lagte pare';
}
