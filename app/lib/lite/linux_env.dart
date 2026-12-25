import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

/// Optional Linux module (Phase 1): Ubuntu 24.04 arm64 rootfs inside
/// PRoot, downloaded on demand. The Gemini chat works fully without it;
/// nothing here runs until the user taps Install in Settings.
///
/// Install is a persisted stage machine: kill the app mid-install and
/// the next launch reconciles from the marker file and resumes instead
/// of restarting or claiming success.
enum LinuxStage {
  notInstalled,
  preflight,
  download,
  verify,
  extract,
  configure,
  smokeTest,
  ready,
  failed,
}

class LinuxStatus {
  const LinuxStatus({
    required this.stage,
    this.message = '',
    this.progress,
    this.freeBytes = 0,
    this.rootfsBytes = 0,
    this.batteryExempt = false,
    this.arm64 = false,
    this.prootPresent = false,
    this.log = '',
  });

  final LinuxStage stage;
  final String message;

  /// 0..1 for the current stage when known.
  final double? progress;
  final int freeBytes;
  final int rootfsBytes;
  final bool batteryExempt;
  final bool arm64;
  final bool prootPresent;

  /// Tail of install.log — one screenshot shows stage + entry.
  final String log;

  bool get ready => stage == LinuxStage.ready;
  bool get busy =>
      stage != LinuxStage.notInstalled &&
      stage != LinuxStage.ready &&
      stage != LinuxStage.failed;
}

class LinuxEnv {
  LinuxEnv({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('lite_agent/linux');

  final MethodChannel _channel;

  // Pinned official Ubuntu base image. Hash from the official
  // SHA256SUMS next to the image (verified 2026-12-25).
  static const rootfsUrl =
      'https://cdimages.ubuntu.com/ubuntu-base/releases/24.04/release/'
      'ubuntu-base-24.04.5-base-arm64.tar.gz';
  static const rootfsSha256 =
      'a91d5a93010193712d346d761372b7c9db6dfcf093893161c64ca107f05914f2';
  static const rootfsLabel = 'Ubuntu 24.04.5 LTS base (arm64)';

  /// Free-space gate: rootfs + apt growth headroom.
  static const minFreeBytes = 1200 * 1000 * 1000;

  bool _cancelRequested = false;

  Future<Directory> _base() async {
    // Native handler guards deletes to filesDir and binds
    // filesDir/linux/{workspace,proot-tmp,proc-stubs}, so the Dart
    // tree must live there too. getApplicationDocumentsDirectory()
    // is <data>/app_flutter on Android (sibling of files/, not
    // inside it) — deriving linux/ from it put the tree outside
    // filesDir and every deleteTree was refused.
    final info = await _info();
    final filesDir = info['filesDir'] as String?;
    final Directory dir;
    if (filesDir != null && filesDir.isNotEmpty) {
      dir = Directory('$filesDir/linux');
    } else {
      final support = await getApplicationSupportDirectory();
      dir = Directory('${support.path}/linux');
    }
    // v1.4.0 wrote to the legacy <data>/linux tree; move it over so
    // a downloaded rootfs/marker survives the fix instead of
    // re-downloading.
    try {
      final docs = await getApplicationDocumentsDirectory();
      final legacy = Directory('${docs.parent.path}/linux');
      if (legacy.path != dir.path &&
          await legacy.exists() &&
          !await File('${dir.path}/install.json').exists() &&
          !await File('${dir.path}/rootfs.tar.gz').exists()) {
        if (await dir.exists()) await dir.delete(recursive: true);
        await legacy.rename(dir.path);
      }
    } catch (_) {
      // Migration is best-effort; a fresh install still works.
    }
    await dir.create(recursive: true);
    return dir;
  }

  Future<Directory> rootfsDir() async =>
      Directory('${(await _base()).path}/rootfs');

  File _marker(Directory base) => File('${base.path}/install.json');
  File _partFile(Directory base) => File('${base.path}/rootfs.tar.gz.part');
  File _tarFile(Directory base) => File('${base.path}/rootfs.tar.gz');

  Future<Map<String, dynamic>> _readMarker(Directory base) async {
    try {
      final f = _marker(base);
      if (await f.exists()) {
        final decoded = jsonDecode(await f.readAsString());
        if (decoded is Map<String, dynamic>) return decoded;
      }
    } catch (_) {}
    return {};
  }

  Future<void> _writeMarker(Directory base, Map<String, dynamic> data) async {
    final tmp = File('${base.path}/install.json.tmp');
    await tmp.writeAsString(jsonEncode(data), flush: true);
    await tmp.rename(_marker(base).path);
  }

  File _logFile(Directory base) => File('${base.path}/install.log');

  Future<void> _log(Directory base, String line) async {
    try {
      await _logFile(base).writeAsString(
          '${DateTime.now().toIso8601String()} $line\n',
          mode: FileMode.append, flush: true);
    } catch (_) {}
  }

  Future<String> _logTail(Directory base) async {
    try {
      final f = _logFile(base);
      if (!await f.exists()) return '';
      final lines = await f.readAsLines();
      return lines.length <= 40
          ? lines.join('\n')
          : lines.sublist(lines.length - 40).join('\n');
    } catch (_) {
      return '';
    }
  }

  Future<Map<String, dynamic>> _info() async {
    final raw = await _channel.invokeMapMethod<String, dynamic>('info');
    return raw ?? {};
  }

  /// Current state, reconciled with what is actually on disk.
  Future<LinuxStatus> status() async {
    final base = await _base();
    final info = await _info();
    final abis = (info['abis'] as List?)?.cast<String>() ?? const [];
    final marker = await _readMarker(base);
    final rootfs = await rootfsDir();
    final bash = File('${rootfs.path}/bin/bash');
    var rootfsBytes = 0;
    if (await rootfs.exists()) {
      rootfsBytes =
          await _channel.invokeMethod<int>('dirSize', {'path': rootfs.path}) ??
              0;
    }
    final stageName = marker['stage'] as String?;
    LinuxStage stage;
    if (stageName == 'ready' && await bash.exists()) {
      stage = LinuxStage.ready;
    } else if (stageName == null || stageName == 'notInstalled') {
      stage = LinuxStage.notInstalled;
    } else if (stageName == 'failed') {
      stage = LinuxStage.failed;
    } else {
      // Interrupted mid-install: resumable, shown as failed-with-repair
      // so the user chooses Resume instead of us silently continuing.
      stage = LinuxStage.failed;
    }
    return LinuxStatus(
      stage: stage,
      message: (marker['message'] as String?) ??
          (stage == LinuxStage.failed && stageName != null
              ? 'Install interrupted at $stageName. Tap Resume / Repair.'
              : ''),
      freeBytes: (info['freeBytes'] as num?)?.toInt() ?? 0,
      rootfsBytes: rootfsBytes,
      batteryExempt: info['batteryExempt'] == true,
      arm64: abis.contains('arm64-v8a'),
      prootPresent: info['prootPresent'] == true,
      log: await _logTail(base),
    );
  }

  void cancel() => _cancelRequested = true;

  /// Runs/resumes the install pipeline, reporting each stage.
  Future<void> install(void Function(LinuxStatus) onStatus) async {
    _cancelRequested = false;
    final base = await _base();
    await base.create(recursive: true);
    final rootfs = await rootfsDir();

    Future<void> report(LinuxStage stage, String message,
        {double? progress, bool persist = true}) async {
      if (persist) {
        await _writeMarker(base, {'stage': stage.name, 'message': message});
        await _log(base, '[${stage.name}] $message');
      }
      final info = await _info();
      onStatus(LinuxStatus(
        stage: stage,
        message: message,
        progress: progress,
        freeBytes: (info['freeBytes'] as num?)?.toInt() ?? 0,
        batteryExempt: info['batteryExempt'] == true,
        arm64: ((info['abis'] as List?) ?? const []).contains('arm64-v8a'),
        prootPresent: info['prootPresent'] == true,
        log: await _logTail(base),
      ));
    }

    await _channel.invokeMethod('setForeground', {'on': true});
    try {
      // ---- preflight
      await report(LinuxStage.preflight, 'Checking device…');
      final info = await _info();
      final abis = (info['abis'] as List?)?.cast<String>() ?? const [];
      if (!abis.contains('arm64-v8a')) {
        throw StateError('Linux module needs an arm64 device.');
      }
      if (info['prootPresent'] != true) {
        throw StateError('PRoot binary missing in this build.');
      }
      final free = (info['freeBytes'] as num?)?.toInt() ?? 0;
      final tar = _tarFile(base);
      if (!await tar.exists() && free < minFreeBytes) {
        throw StateError(
            'Not enough free space: need 1.2 GB, have ${(free / 1e9).toStringAsFixed(2)} GB.');
      }

      // ---- download (resumable .part)
      if (!await tar.exists()) {
        await _download(base, (done, total) {
          report(
            LinuxStage.download,
            'Downloading $rootfsLabel…',
            progress: total > 0 ? done / total : null,
            persist: false,
          );
        });
        await _writeMarker(
            base, {'stage': 'download', 'message': 'Download complete'});
      }
      if (_cancelRequested) throw StateError('Cancelled by user.');

      // ---- verify
      await report(LinuxStage.verify, 'Verifying SHA-256…');
      final digest = await sha256.bind(tar.openRead()).first;
      if (digest.toString() != rootfsSha256) {
        await tar.delete();
        throw StateError(
            'Checksum mismatch — download deleted. Tap Resume to retry.');
      }

      // ---- extract (native pure-Kotlin tar extractor, idempotent:
      // a killed extract simply runs again and overwrites; the
      // completion marker, not bash existence, decides "done" —
      // a partial tree can already contain bash).
      final extractDone = File('${base.path}/.extract-complete');
      if (!await extractDone.exists()) {
        await report(LinuxStage.extract, 'Extracting rootfs…');
        final stats = await _channel.invokeMapMethod<String, dynamic>(
            'extract', {'tarPath': tar.path, 'dest': rootfs.path});
        await _log(base, 'extract stats: $stats');
        await extractDone.writeAsString('$stats', flush: true);
      }
      if (_cancelRequested) throw StateError('Cancelled by user.');

      // ---- configure
      await report(LinuxStage.configure, 'Configuring guest…');
      await _configure(base, rootfs);

      // ---- smoke test
      await report(LinuxStage.smokeTest, 'Smoke test (bash + uname)…');
      final smoke = await runCommand('echo lite-linux-ok && uname -m',
          timeoutSec: 60);
      if (smoke['exitCode'] != 0 ||
          !'${smoke['output']}'.contains('lite-linux-ok')) {
        throw StateError('Smoke test failed: ${smoke['output']}');
      }

      await tar.delete().catchError((_) => tar);
      await report(LinuxStage.ready,
          'Linux ready. ${'${smoke['output']}'.trim().replaceAll('\n', ' · ')}');
    } catch (e) {
      await _log(base, '[failed] $e');
      await _writeMarker(base, {'stage': 'failed', 'message': '$e'});
      onStatus(LinuxStatus(
          stage: LinuxStage.failed,
          message: '$e',
          log: await _logTail(base)));
      rethrow;
    } finally {
      await _channel.invokeMethod('setForeground', {'on': false});
    }
  }

  Future<void> _download(
      Directory base, void Function(int, int) onProgress) async {
    final part = _partFile(base);
    var existing = await part.exists() ? await part.length() : 0;
    final client = http.Client();
    try {
      final request = http.Request('GET', Uri.parse(rootfsUrl));
      if (existing > 0) request.headers['Range'] = 'bytes=$existing-';
      final response = await client.send(request);
      if (response.statusCode == 416) {
        existing = 0;
        await part.delete().catchError((_) => part);
        await _download(base, onProgress);
        return;
      }
      if (response.statusCode != 200 && response.statusCode != 206) {
        throw StateError('Download failed: HTTP ${response.statusCode}');
      }
      final resumed = response.statusCode == 206 && existing > 0;
      final total = (response.contentLength ?? 0) + (resumed ? existing : 0);
      var done = resumed ? existing : 0;
      final sink = part.openWrite(
          mode: resumed ? FileMode.append : FileMode.write);
      try {
        await for (final chunk in response.stream) {
          if (_cancelRequested) throw StateError('Cancelled by user.');
          sink.add(chunk);
          done += chunk.length;
          onProgress(done, total);
        }
      } finally {
        await sink.close();
      }
      await part.rename(_tarFile(base).path);
    } finally {
      client.close();
    }
  }

  Future<void> _configure(Directory base, Directory rootfs) async {
    Future<void> write(String rel, String content) async {
      final f = File('${rootfs.path}/$rel');
      await f.parent.create(recursive: true);
      await f.writeAsString(content, flush: true);
    }

    await write('etc/resolv.conf',
        'nameserver 1.1.1.1\nnameserver 8.8.8.8\nnameserver 9.9.9.9\n');
    await write('etc/hosts',
        '127.0.0.1 localhost\n::1 localhost ip6-localhost\n');
    // apt privilege-drop breaks under PRoot fake-root; keep sandbox as root.
    await write('etc/apt/apt.conf.d/99lite-proot',
        'APT::Sandbox::User "root";\nAcquire::Retries "3";\n');
    await Directory('${rootfs.path}/root/workspace')
        .create(recursive: true);
    await Directory('${base.path}/workspace').create(recursive: true);
    await Directory('${base.path}/proot-tmp').create(recursive: true);

    // Fake /proc stubs for values Android hides from guest tools.
    final stubs = Directory('${base.path}/proc-stubs');
    await stubs.create(recursive: true);
    const stubContent = {
      'stat': 'cpu  0 0 0 0 0 0 0 0 0 0\ncpu0 0 0 0 0 0 0 0 0 0 0\n',
      'loadavg': '0.00 0.00 0.00 1/1 1\n',
      'uptime': '0.00 0.00\n',
      'vmstat': 'nr_free_pages 0\n',
    };
    for (final e in stubContent.entries) {
      await File('${stubs.path}/${e.key}').writeAsString(e.value);
    }
  }

  /// Runs one command in the guest. Phase 2 will expose this as an
  /// agent tool; Phase 1 uses it for the smoke test + status screen.
  Future<Map<String, dynamic>> runCommand(String command,
      {int timeoutSec = 120}) async {
    final rootfs = await rootfsDir();
    final raw = await _channel.invokeMapMethod<String, dynamic>('run', {
      'rootfs': rootfs.path,
      'command': command,
      'timeoutSec': timeoutSec,
    });
    return raw ?? {'exitCode': -1, 'output': 'No result from native side'};
  }

  Future<void> deleteAll() async {
    final base = await _base();
    await _channel.invokeMethod('deleteTree', {'path': base.path});
  }

  Future<bool> requestBatteryExemption() async =>
      await _channel.invokeMethod<bool>('requestBatteryExemption') ?? false;
}
