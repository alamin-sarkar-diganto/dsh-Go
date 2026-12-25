import 'dart:io';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import 'capabilities.dart';
import 'linux_env.dart';
import 'providers.dart';

/// GGUF local models via llama.cpp `llama-server` inside Ubuntu.
/// Loopback OpenAI-compatible endpoint, so it plugs into the same
/// provider system / project chat. Honest limit (Innova 30,
/// Unisoc T616): use small Q4 models (1-3B); expect slow tokens,
/// big models will OOM or crawl. No GPU acceleration.
class GgufEngine {
  GgufEngine({MethodChannel? channel, LinuxEnv? linux})
      : _channel = channel ?? const MethodChannel('lite_agent/linux'),
        _linux = linux ?? LinuxEnv();

  final MethodChannel _channel;
  final LinuxEnv _linux;

  static const version = 'b13710';
  static const downloadUrl =
      'https://github.com/ggml-org/llama.cpp/releases/download/'
      '$version/llama-$version-bin-ubuntu-arm64.tar.gz';
  static const sha256 =
      'e589a316a56925268b60adb13f9516f9f0a1d737b3175d5050fd1c925c70b8d8';
  static const downloadBytes = 20265844;
  static const port = 8080;
  static const baseUrl = 'http://127.0.0.1:$port/v1';

  Future<Directory> modelsDir() async {
    final rootfs = await _linux.rootfsDir();
    final dir = Directory('${rootfs.path}/root/models');
    await dir.create(recursive: true);
    return dir;
  }

  Future<bool> isInstalled() async {
    final rootfs = await _linux.rootfsDir();
    if (await File('${rootfs.path}/opt/llama/llama-server').exists()) {
      return true;
    }
    try {
      final r = await _linux.runCommand(
          'test -x /opt/llama/llama-server && echo ok',
          timeoutSec: 30);
      return '${r['output']}'.contains('ok');
    } catch (_) {
      return false;
    }
  }

  Future<Map<String, dynamic>> install({
    void Function(PackProgress progress)? onProgress,
    void Function(String line)? onLog,
  }) async {
    final watch = Stopwatch()..start();
    final rootfs = await _linux.rootfsDir();
    final logFile = File('${rootfs.path}/var/log/lite-llama.log');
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
              onProgress(PackProgress(
                stage: pct != null && pct >= 1 ? 'unpack' : 'download',
                percent: pct == null ? null : pct * 0.9,
                downloadedBytes:
                    pct == null ? 0 : (downloadBytes * pct).round(),
                totalBytes: downloadBytes,
                elapsedSec: watch.elapsed.inSeconds,
              ));
            } catch (_) {}
          });
    try {
      onLog?.call('Downloading llama.cpp $version (19.3 MB, SHA-256 verified)…');
      final script = 'set -o pipefail; { '
          'apt-get update >/dev/null 2>&1; '
          'apt-get install -y --no-install-recommends curl ca-certificates tar libgomp1 >/dev/null 2>&1; '
          'cd /tmp && curl -L --progress-bar -o llama.tar.gz $downloadUrl && '
          'echo "$sha256  llama.tar.gz" | sha256sum -c - && '
          'mkdir -p /opt/llama && tar -xzf llama.tar.gz -C /opt/llama --strip-components=1 && '
          'rm -f /tmp/llama.tar.gz; '
          'ls /opt/llama/llama-server && /opt/llama/llama-server --version; '
          '} 2>&1 | tee /var/log/lite-llama.log';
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

  /// Model files already in the guest models dir, with size/quant.
  Future<List<({String name, int bytes, String quant})>> listModels() async {
    final dir = await modelsDir();
    if (!await dir.exists()) return const [];
    final out = <({String name, int bytes, String quant})>[];
    await for (final entry in dir.list()) {
      if (entry is File && entry.path.toLowerCase().endsWith('.gguf')) {
        final name = entry.uri.pathSegments.last;
        final quant = RegExp(r'(Q\d[_A-Z0-9]*|IQ\d[_A-Z0-9]*|F16|BF16)',
                    caseSensitive: false)
                .firstMatch(name)
                ?.group(1)
                ?.toUpperCase() ??
            'unknown';
        out.add((name: name, bytes: await entry.length(), quant: quant));
      }
    }
    out.sort((a, b) => a.name.compareTo(b.name));
    return out;
  }

  /// Picks a .gguf via SAF and copies it into the guest models dir.
  /// Returns the model name, or null if cancelled.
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
      await File(path).copy(target.path);
    } else {
      final uri = '${file['uri'] ?? ''}';
      final copied =
          await NativeLite.copyUriToCache(uri, name, maxBytes: 8 * 1024 * 1024 * 1024);
      if (copied == null) throw ProviderException('Could not copy model file.');
      await File(copied).copy(target.path);
      await File(copied).delete().catchError((_) => File(copied));
    }
    return name;
  }

  Future<void> deleteModel(String name) async {
    final dir = await modelsDir();
    final file = File('${dir.path}/$name');
    if (await file.exists()) await file.delete();
  }

  /// Guest log file; host side reads the same path under rootfs so
  /// a load failure shows the real llama-server error, not a guess.
  static const logGuestPath = '/var/log/lite-gguf.log';

  /// Phone-safe server args. Defaults are desktop-sized: parallel
  /// auto = 4 slots, each with the full ctx as KV pool (3B model at
  /// ctx 4096 ≈ 590 MB KV alone) — that OOMs/times out on Innova 30.
  /// One slot, ctx 2048, small batch, mmap (low RAM), no warmup.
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

  Future<void> _loadOnce(
      Directory rootfs, String modelName, int contextSize, int ubatch) async {
    await _channel.invokeMethod('startServer', {
      'rootfs': rootfs.path,
      'command': serverCommand(modelName, contextSize, ubatch),
      'env': <String, String>{},
    });
    // PRoot + mmap page faults make first load slow; 300s ceiling,
    // but bail as soon as the server process dies.
    for (var i = 0; i < 300; i++) {
      try {
        final res = await http
            .get(Uri.parse('http://127.0.0.1:$port/health'))
            .timeout(const Duration(seconds: 2));
        if (res.statusCode == 200) return;
      } catch (_) {}
      if (i % 5 == 4) {
        try {
          final status =
              await _channel.invokeMapMethod<String, dynamic>('serverStatus');
          if (status != null && status['alive'] != true) {
            final code = status['exitCode'];
            throw ProviderException(
                'llama-server bondho hoye gese (exit $code'
                '${code == 137 ? ', RAM sesh/OOM kill' : ''}).\n'
                'Log:\n${await _logTail(rootfs)}');
          }
        } on ProviderException {
          rethrow;
        } catch (_) {}
      }
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    await unload().catchError((_) {});
    throw ProviderException(
        'llama-server 300s eo load hoy nai (ctx $contextSize).\n'
        'Log:\n${await _logTail(rootfs)}');
  }

  /// Loads [modelName] in llama-server (loopback, OpenAI-compatible).
  /// First try ctx 2048; on failure one retry at ctx 1024.
  Future<void> load(String modelName, {int contextSize = 2048}) async {
    final rootfs = await _linux.rootfsDir();
    final modelFile = File('${rootfs.path}/root/models/$modelName');
    if (!await modelFile.exists() || await modelFile.length() == 0) {
      throw ProviderException(
          'Model file pawa gelo na: /root/models/$modelName — '
          'file ta abar import koro.');
    }
    if (!await File('${rootfs.path}/opt/llama/llama-server').exists()) {
      throw ProviderException(
          'llama.cpp pack install nai — Package theke GGUF/llama pack '
          'install koro age.');
    }
    try {
      await _loadOnce(rootfs, modelName, contextSize, 256);
    } on ProviderException catch (first) {
      final log = await _logTail(rootfs);
      if (log.contains('cannot open shared object') ||
          log.contains('No such file')) {
        throw ProviderException(
            'llama-server start-i hoy nai, pack vanga mone hocche — '
            'Package theke llama pack abar install koro.\nLog:\n$log');
      }
      try {
        await _loadOnce(rootfs, modelName, 1024, 128);
      } on ProviderException catch (second) {
        throw ProviderException(
            '$modelName load hoy nai (ctx $contextSize ar 1024 duitai '
            'fail).\nProthom try: ${first.message}\n'
            'Ditiyo try: ${second.message}');
      }
    }
  }

  Future<void> unload() async {
    await _channel.invokeMethod('stopServer');
  }

  Future<bool> isLoaded() async {
    try {
      final res = await http
          .get(Uri.parse('http://127.0.0.1:$port/health'))
          .timeout(const Duration(seconds: 2));
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }
}
