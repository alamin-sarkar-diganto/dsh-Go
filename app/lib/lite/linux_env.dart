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
    this.speedBps = 0,
    this.downloadedBytes = 0,
    this.totalBytes = 0,
    this.elapsedSec = 0,
    this.etaSec,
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
  final double speedBps;
  final int downloadedBytes;
  final int totalBytes;
  final int elapsedSec;
  final int? etaSec;

  bool get ready => stage == LinuxStage.ready;
  bool get busy =>
      stage != LinuxStage.notInstalled &&
      stage != LinuxStage.ready &&
      stage != LinuxStage.failed;
}

/// Live package-pack progress parsed from apt output.
class PackProgress {
  const PackProgress({
    this.stage = 'prepare',
    this.percent,
    this.speedBps = 0,
    this.downloadedBytes = 0,
    this.totalBytes = 0,
    this.elapsedSec = 0,
    this.etaSec,
    this.detail = '',
  });
  final String stage; // prepare|download|unpack|setup|done
  final double? percent; // 0..1
  final double speedBps;
  final int downloadedBytes;
  final int totalBytes;
  final int elapsedSec;
  final int? etaSec;
  final String detail;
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

    var dlSpeed = 0.0;
    var dlDone = 0;
    var dlTotal = 0;
    var dlEtaSec = null as int?;
    final installWatch = Stopwatch()..start();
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
        speedBps: dlSpeed,
        downloadedBytes: dlDone,
        totalBytes: dlTotal,
        elapsedSec: installWatch.elapsed.inSeconds,
        etaSec: dlEtaSec,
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
        var lastDone = 0;
        var lastAt = DateTime.now();
        await _download(base, (done, total) {
          final now = DateTime.now();
          final dt = now.difference(lastAt).inMilliseconds;
          if (dt >= 500) {
            final inst = (done - lastDone) * 1000 / dt;
            dlSpeed = dlSpeed == 0 ? inst : dlSpeed * 0.6 + inst * 0.4;
            lastDone = done;
            lastAt = now;
          }
          dlDone = done;
          dlTotal = total;
          dlEtaSec = dlSpeed > 0 && total > done
              ? ((total - done) / dlSpeed).round()
              : null;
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

  /// Host dir bound to guest /root/workspace.
  Future<Directory> workspaceDir() async {
    final dir = Directory('${(await _base()).path}/workspace');
    await dir.create(recursive: true);
    return dir;
  }

  static const maxOutputChars = 60000;

  static String formatBytes(num bytes) {
    if (bytes < 1024) return '${bytes.round()} B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  static String formatSpeed(double bps) =>
      bps <= 0 ? '—' : '${formatBytes(bps)}/s';

  static String formatDuration(int sec) {
    if (sec < 60) return '${sec}s';
    return '${sec ~/ 60}m ${(sec % 60).toString().padLeft(2, '0')}s';
  }

  static double _parseSize(String value, String unit) {
    final v = double.tryParse(value.replaceAll(',', '')) ?? 0;
    return switch (unit.toLowerCase()) {
      'kb' => v * 1000,
      'mb' => v * 1000 * 1000,
      'gb' => v * 1000 * 1000 * 1000,
      'kib' => v * 1024,
      'mib' => v * 1024 * 1024,
      _ => v,
    };
  }

  /// Parses apt-get output (Get:/Fetched/Progress/Unpacking/
  /// Setting up) into stage + downloaded bytes + speed.
  static PackProgress parseAptProgress(String output,
      {int totalBytes = 0, int totalPackages = 0, int elapsedSec = 0}) {
    var stage = 'prepare';
    var downloaded = 0.0;
    var speed = 0.0;
    double? dpkgPercent;
    var unpacked = 0;
    var setup = 0;
    var detail = '';
    final getRe = RegExp(r'^Get:\d+ .*\[([\d,]+(?:\.\d+)?) (kB|MB|GB|B)\]',
        multiLine: true);
    for (final m in getRe.allMatches(output)) {
      downloaded += _parseSize(m.group(1)!, m.group(2)!);
      stage = 'download';
    }
    final fetched = RegExp(
            r'Fetched ([\d.,]+) (kB|MB|GB|B) in ([\d.]+)s \(([\d.,]+) (kB|MB|GB|B)/s\)')
        .firstMatch(output);
    if (fetched != null) {
      downloaded = _parseSize(fetched.group(1)!, fetched.group(2)!);
      speed = _parseSize(fetched.group(4)!, fetched.group(5)!);
      stage = 'unpack';
    }
    for (final line in output.split('\n')) {
      if (line.startsWith('Unpacking ')) {
        unpacked++;
        stage = 'unpack';
        detail = line.trim();
      } else if (line.startsWith('Setting up ')) {
        setup++;
        stage = 'setup';
        detail = line.trim();
      } else if (line.startsWith('Get:')) {
        detail = line.trim();
      }
    }
    final prog = RegExp(r'Progress: \[\s*(\d+)%\]').allMatches(output);
    if (prog.isNotEmpty) {
      dpkgPercent = (int.tryParse(prog.last.group(1)!) ?? 0) / 100;
    }
    double? percent;
    if (stage == 'download' && totalBytes > 0) {
      percent = (downloaded / totalBytes).clamp(0, 1) * 0.7;
    } else if (stage == 'unpack' || stage == 'setup') {
      final inner = dpkgPercent ??
          (totalPackages > 0
              ? ((unpacked + setup) / (totalPackages * 2)).clamp(0, 1)
              : null);
      percent = inner == null ? 0.7 : 0.7 + inner * 0.3;
    }
    final eta = (speed > 0 && totalBytes > downloaded)
        ? ((totalBytes - downloaded) / speed).round()
        : null;
    return PackProgress(
      stage: stage,
      percent: percent,
      speedBps: speed,
      downloadedBytes: downloaded.round(),
      totalBytes: totalBytes,
      elapsedSec: elapsedSec,
      etaSec: eta,
      detail: detail,
    );
  }

  /// Runs one command in the guest via PRoot. [cwd] is a guest path
  /// (default /root/workspace); a missing cwd falls back there in the
  /// shell wrapper instead of failing the whole run.
  Future<Map<String, dynamic>> runCommand(String command,
      {int timeoutSec = 120,
      String cwd = '/root/workspace',
      String? jobId}) async {
    final rootfs = await rootfsDir();
    final safeCwd = cwd.startsWith('/') && !cwd.contains('..')
        ? cwd
        : '/root/workspace';
    final quoted = "'${safeCwd.replaceAll("'", "'\\''")}'";
    final raw = await _channel.invokeMapMethod<String, dynamic>('run', {
      'rootfs': rootfs.path,
      'command':
          'cd $quoted 2>/dev/null || cd /root/workspace; $command',
      'timeoutSec': timeoutSec.clamp(1, 1800),
      'cwd': safeCwd,
      if (jobId != null) 'jobId': jobId,
    });
    final result = raw ?? {'exitCode': -1, 'output': 'No result from native side'};
    var output = '${result['output'] ?? ''}';
    var truncated = result['truncated'] == true;
    if (output.length > maxOutputChars) {
      output = '${output.substring(0, maxOutputChars)}\n...(truncated)';
      truncated = true;
    }
    return {...result, 'output': output, 'truncated': truncated, 'cwd': safeCwd};
  }

  /// Read-only commands that may run without asking (when the user
  /// leaves "safe Linux commands auto" on). Anything with shell
  /// chaining, redirection, substitution or a write verb is risky
  /// and always asks in ask mode. This is a UX gate, not a sandbox:
  /// PRoot guest code runs as the app uid either way.
  static bool isSafeReadOnly(String command) {
    final c = command.trim();
    if (c.isEmpty) return false;
    if (RegExp(r'[;|&><`$\\]|\n').hasMatch(c)) return false;
    final first = c.split(RegExp(r'\s+')).first.split('/').last;
    const safe = {
      'ls', 'cat', 'head', 'tail', 'wc', 'pwd', 'whoami', 'uname',
      'date', 'echo', 'which', 'type', 'df', 'du', 'free', 'env',
      'printenv', 'id', 'hostname', 'grep', 'find', 'file', 'stat',
      'python3', 'node', 'git',
    };
    if (!safe.contains(first)) return false;
    // Interpreters/VCS are only safe for version/help/status forms.
    if (first == 'python3' || first == 'node') {
      return RegExp(r'^(python3|node)\s+(--version|-V|--help|-h)$')
          .hasMatch(c);
    }
    if (first == 'git') {
      return RegExp(r'^git\s+(status|log|diff|branch|show|remote)(\s|$)')
          .hasMatch(c) &&
          !c.contains('--output');
    }
    if (first == 'find') {
      return !RegExp(r'-(delete|exec|execdir|fprint|fprintf|fls)\b')
          .hasMatch(c);
    }
    if (first == 'grep') return !c.contains('--file=');
    return true;
  }

  /// One-tap apt package packs. Installs run in the guest with
  /// DEBIAN_FRONTEND=noninteractive; progress lands in install.log.
  static const packagePacks = <String, ({String label, String packages, String check, String description})>{
    'python': (
      label: 'Python',
      packages: 'python3 python3-pip python3-venv',
      check: 'python3 --version',
      description: 'Python interpreter, pip and venv — run and build Python scripts and tools.',
    ),
    'node': (
      label: 'Node.js',
      packages: 'nodejs npm',
      check: 'node --version',
      description: 'Node.js runtime and npm — run JavaScript/TypeScript tools and servers.',
    ),
    'git': (
      label: 'Git',
      packages: 'git ca-certificates',
      check: 'git --version',
      description: 'Git version control — clone, commit and push repositories from Ubuntu.',
    ),
    'android': (
      label: 'Android Build (JDK17 + SDK + Gradle)',
      packages: 'openjdk-17-jdk-headless',
      check: 'java -version',
      description: 'Optional local Android compile setup: JDK 17, '
          'Android SDK command-line tools and Gradle inside Ubuntu. '
          'Large download (~1 GB+ with SDK) and slow on this phone; '
          'GitHub Actions remains the default, faster build route.',
    ),
    'build': (
      label: 'Build tools',
      packages: 'build-essential pkg-config',
      check: 'gcc --version | head -1',
      description: 'C/C++ compiler toolchain (gcc, make) — compile native programs and libraries.',
    ),
  };

  /// Dart diye download (Android er cert store): guest curl er
  /// ca-certificates na thakle curl (77) error dito, tai boro
  /// download gula ekhon app nije namay, guest sudhu install kore.
  static Future<int> downloadToFile(
    String url,
    File target, {
    void Function(int downloaded, double speedBps)? onBytes,
    bool Function()? isStopped,
  }) async {
    await target.parent.create(recursive: true);
    final part = File('${target.path}.part');
    final client = http.Client();
    try {
      final response =
          await client.send(http.Request('GET', Uri.parse(url)));
      if (response.statusCode != 200) {
        throw HttpException(
            'Download fail HTTP ${response.statusCode}: $url');
      }
      final sink = part.openWrite();
      var downloaded = 0;
      final watch = Stopwatch()..start();
      var lastAt = 0;
      var lastBytes = 0;
      var speed = 0.0;
      await for (final chunk in response.stream) {
        if (isStopped?.call() == true) {
          await sink.close();
          throw const HttpException('User stop koreche');
        }
        sink.add(chunk);
        downloaded += chunk.length;
        final now = watch.elapsedMilliseconds;
        if (now - lastAt >= 500) {
          final inst = (downloaded - lastBytes) * 1000 / (now - lastAt);
          speed = speed == 0 ? inst : speed * 0.6 + inst * 0.4;
          lastAt = now;
          lastBytes = downloaded;
          onBytes?.call(downloaded, speed);
        }
      }
      await sink.close();
      onBytes?.call(downloaded, speed);
      if (await target.exists()) await target.delete();
      await part.rename(target.path);
      return downloaded;
    } finally {
      client.close();
    }
  }

  /// Pack jobs user Stop chap dise — installPack majhkhane check kore.
  static final _stoppedPacks = <String>{};

  /// Ekta pack download/install thamaw (native process kill).
  Future<void> stopPack(String packId) async {
    _stoppedPacks.add(packId);
    try {
      await _channel.invokeMethod('stopRun', {'jobId': 'pack-$packId'});
    } catch (_) {}
  }

  bool _packStopped(String packId) => _stoppedPacks.contains(packId);

  /// Kon pack installed ache (check command diye).
  Future<Map<String, bool>> packInstalled() async {
    final checks = packagePacks.entries
        .map((e) => 'if ${e.value.check} >/dev/null 2>&1; '
            'then echo ${e.key}:1; else echo ${e.key}:0; fi')
        .join('; ');
    try {
      final r = await runCommand(checks, timeoutSec: 120);
      final out = <String, bool>{};
      for (final line in '${r['output']}'.split('\n')) {
        final parts = line.trim().split(':');
        if (parts.length == 2) out[parts[0]] = parts[1] == '1';
      }
      return out;
    } catch (_) {
      return {};
    }
  }

  /// Installed pack delete/remove (apt remove + autoremove).
  /// Android pack e SDK/Gradle folder o soray.
  Future<Map<String, dynamic>> deletePack(String packId,
      {void Function(String line)? onLog}) async {
    final pack = packagePacks[packId];
    if (pack == null) {
      return {'exitCode': -1, 'output': 'Unknown package pack: $packId'};
    }
    onLog?.call('${pack.label} delete hocche…');
    final extra = packId == 'android'
        ? 'rm -rf /opt/android-sdk /opt/gradle-8.9 '
            '/usr/local/bin/gradle; '
        : '';
    final script = 'export DEBIAN_FRONTEND=noninteractive; '
        'exec 9>/tmp/lite-apt.lock; flock 9; '
        '$extra'
        'apt-get remove -y ${pack.packages} 2>&1 | tail -20; '
        'apt-get autoremove -y >/dev/null 2>&1; '
        'rm -rf /var/cache/lite-packs/$packId; echo DELETE_DONE';
    final r = await runCommand(script,
        timeoutSec: 900, jobId: 'pack-$packId');
    onLog?.call('${pack.label} delete sesh (exit ${r['exitCode']})');
    return r;
  }

  Future<Map<String, dynamic>> installPack(String packId,
      {void Function(String line)? onLog,
      void Function(PackProgress progress)? onProgress}) async {
    final pack = packagePacks[packId];
    if (pack == null) {
      return {'exitCode': -1, 'output': 'Unknown package pack: $packId'};
    }
    final base = await _base();
    Future<void> note(String line) async {
      await _log(base, '[pack:$packId] $line');
      onLog?.call(line);
    }

    _stoppedPacks.remove(packId);
    await _channel.invokeMethod('setForeground', {'on': true});
    try {
      await note('Installing ${pack.label} (${pack.packages}) — '
          'apt under PRoot is slow, koyek minute lagte pare…');
      // Total download size up front (apt --print-uris) so the UI
      // can show real %/speed/ETA instead of a blind spinner.
      var totalBytes = 0;
      var totalPackages = 0;
      final debUrls = <({String url, String file})>[];
      try {
        final uris = await runCommand(
            'export DEBIAN_FRONTEND=noninteractive; '
            'exec 9>/tmp/lite-apt.lock; flock 9; '
            'dpkg --configure -a; apt-get update >/dev/null 2>&1; '
            'apt-get install -y --no-install-recommends ca-certificates >/dev/null 2>&1; '
            'update-ca-certificates >/dev/null 2>&1; '
            'apt-get install -y --no-install-recommends --print-uris '
            '${pack.packages} 2>/dev/null',
            timeoutSec: 600,
            jobId: 'pack-$packId');
        for (final line in '${uris['output']}'.split('\n')) {
          final m = RegExp(r"^'([^']+)' (\S+) (\d+) ")
              .firstMatch(line.trim());
          if (m != null) {
            totalBytes += int.tryParse(m.group(3)!) ?? 0;
            totalPackages++;
            debUrls.add((url: m.group(1)!, file: m.group(2)!));
          }
        }
      } catch (_) {}
      await note(totalBytes > 0
          ? 'Download size ${formatBytes(totalBytes)} · $totalPackages packages'
          : 'Download size unknown — progress will be estimated');
      final watch = Stopwatch()..start();
      final rootfs = await rootfsDir();
      final aptLog = File('${rootfs.path}/var/log/lite-pack-$packId.log');
      var lastDownloaded = 0;
      var lastAt = DateTime.now();
      var smoothSpeed = 0.0;
      Timer? poll;
      if (onProgress != null) {
        poll = Timer.periodic(const Duration(milliseconds: 700), (_) async {
          try {
            final text =
                await aptLog.exists() ? await aptLog.readAsString() : '';
            var prog = parseAptProgress(text,
                totalBytes: totalBytes,
                totalPackages: totalPackages,
                elapsedSec: watch.elapsed.inSeconds);
            final now = DateTime.now();
            final dt = now.difference(lastAt).inMilliseconds;
            if (dt >= 700 && prog.downloadedBytes > lastDownloaded) {
              final inst =
                  (prog.downloadedBytes - lastDownloaded) * 1000 / dt;
              smoothSpeed =
                  smoothSpeed == 0 ? inst : smoothSpeed * 0.6 + inst * 0.4;
              lastDownloaded = prog.downloadedBytes;
              lastAt = now;
            }
            // Parallel download phase: cache folder er size-i
            // downloaded bytes (curl silent thake).
            var cacheBytes = 0;
            try {
              final cacheDir = Directory(
                  '${rootfs.path}/var/cache/lite-packs/$packId');
              if (await cacheDir.exists()) {
                await for (final e in cacheDir.list()) {
                  if (e is File) cacheBytes += await e.length();
                }
              }
            } catch (_) {}
            if (cacheBytes > prog.downloadedBytes &&
                prog.stage != 'unpack' &&
                prog.stage != 'setup') {
              prog = PackProgress(
                stage: 'download',
                percent: totalBytes > 0
                    ? (cacheBytes / totalBytes).clamp(0, 1) * 0.7
                    : null,
                downloadedBytes: cacheBytes,
                totalBytes: totalBytes,
                elapsedSec: watch.elapsed.inSeconds,
                detail: '${pack.label} download hocche…',
              );
              final now2 = DateTime.now();
              final dt2 = now2.difference(lastAt).inMilliseconds;
              if (dt2 >= 700 && cacheBytes > lastDownloaded) {
                final inst = (cacheBytes - lastDownloaded) * 1000 / dt2;
                smoothSpeed =
                    smoothSpeed == 0 ? inst : smoothSpeed * 0.6 + inst * 0.4;
                lastDownloaded = cacheBytes;
                lastAt = now2;
              }
            }
            final speed = prog.speedBps > 0 ? prog.speedBps : smoothSpeed;
            onProgress(PackProgress(
              stage: prog.stage,
              percent: prog.percent,
              speedBps: speed,
              downloadedBytes: prog.downloadedBytes,
              totalBytes: totalBytes,
              elapsedSec: watch.elapsed.inSeconds,
              etaSec: speed > 0 && totalBytes > prog.downloadedBytes
                  ? ((totalBytes - prog.downloadedBytes) / speed).round()
                  : prog.etaSec,
              detail: prog.detail,
            ));
          } catch (_) {}
        });
      }
      // Auto-repair first: an interrupted dpkg (killed apt, old
      // build without --link2symlink) must heal itself instead of
      // failing every pack with exit 100. Retry the whole pack
      // once after a repair pass if it still fails.
      Future<Map<String, dynamic>> attempt() async {
        if (_packStopped(packId)) {
          return {'exitCode': -2, 'output': 'User stop koreche'};
        }
        if (packId != 'android' && debUrls.isNotEmpty) {
          // Download phase: prottek pack alada cache e parallel
          // download (multi download), dpkg lock lage na.
          await note('${pack.label} download hocche '
              '(${formatBytes(totalBytes)})…');
          try {
            var doneBytes = 0;
            for (final d in debUrls) {
              if (_packStopped(packId)) {
                return {'exitCode': -2, 'output': 'User stop koreche'};
              }
              final target = File(
                  '${rootfs.path}/var/cache/lite-packs/$packId/${d.file}');
              if (await target.exists() && await target.length() > 0) {
                doneBytes += await target.length();
                continue;
              }
              final base = doneBytes;
              doneBytes += await downloadToFile(d.url, target,
                  isStopped: () => _packStopped(packId),
                  onBytes: (bytes, speed) {
                onProgress?.call(PackProgress(
                  stage: 'download',
                  percent: totalBytes > 0
                      ? ((base + bytes) / totalBytes).clamp(0, 1) * 0.7
                      : null,
                  speedBps: speed,
                  downloadedBytes: base + bytes,
                  totalBytes: totalBytes,
                  elapsedSec: watch.elapsed.inSeconds,
                  etaSec: speed > 0 && totalBytes > base + bytes
                      ? ((totalBytes - base - bytes) / speed).round()
                      : null,
                  detail: '${d.file} namche…',
                ));
              });
            }
          } catch (e) {
            if (_packStopped(packId)) {
              return {'exitCode': -2, 'output': 'User stop koreche'};
            }
            await note('${pack.label} download problem ($e) — '
                'apt diye try kortesi…');
          }
        }
        if (packId == 'android') {
          final script = 'export DEBIAN_FRONTEND=noninteractive; '
              'exec 9>/tmp/lite-apt.lock; flock 9; '
              'set -o pipefail; { '
              'dpkg --configure -a; apt-get update && '
              'apt-get install -y --no-install-recommends '
              'openjdk-17-jdk-headless curl unzip ca-certificates && '
              'mkdir -p /opt/android-sdk/cmdline-tools && '
              'cd /tmp && curl -L --progress-bar -o cmdtools.zip '
              'https://dl.google.com/android/repository/commandlinetools-linux-11076708_latest.zip && '
              'unzip -q -o cmdtools.zip -d /opt/android-sdk/cmdline-tools && '
              'mv /opt/android-sdk/cmdline-tools/cmdline-tools '
              '/opt/android-sdk/cmdline-tools/latest 2>/dev/null || true; '
              'export ANDROID_HOME=/opt/android-sdk; '
              'yes | /opt/android-sdk/cmdline-tools/latest/bin/sdkmanager '
              '--licenses >/dev/null 2>&1; '
              '/opt/android-sdk/cmdline-tools/latest/bin/sdkmanager '
              '"platform-tools" "platforms;android-35" "build-tools;35.0.0" && '
              'curl -L --progress-bar -o /tmp/gradle.zip '
              'https://services.gradle.org/distributions/gradle-8.9-bin.zip && '
              'unzip -q -o /tmp/gradle.zip -d /opt && '
              'ln -sf /opt/gradle-8.9/bin/gradle /usr/local/bin/gradle && '
              'java -version && gradle --version | head -3; '
              '} 2>&1 | tee /var/log/lite-pack-$packId.log';
          return runCommand(script,
              timeoutSec: 1800, jobId: 'pack-$packId');
        }
        // Install phase serial (dpkg lock): flock diye ekta ekta,
        // download kora .deb cache theke boshe.
        final script = 'export DEBIAN_FRONTEND=noninteractive; '
            'exec 9>/tmp/lite-apt.lock; flock 9; '
            'set -o pipefail; '
            '{ dpkg --configure -a; '
            'apt-get install -y --no-install-recommends ca-certificates >/dev/null 2>&1; '
            'update-ca-certificates >/dev/null 2>&1; '
            'export SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt; '
            'apt-get -f install -y --no-install-recommends; '
            'apt-get install -y --no-install-recommends '
            '-o Dir::Cache::archives=/var/cache/lite-packs/$packId '
            '${pack.packages} || '
            'apt-get install -y --no-install-recommends '
            '${pack.packages}; '
            '${pack.check}; } 2>&1 | tee /var/log/lite-pack-$packId.log';
        return runCommand(script,
            timeoutSec: 1800, jobId: 'pack-$packId');
      }

      var result = await attempt();
      if (result['exitCode'] != 0 && !_packStopped(packId)) {
        await note('${pack.label} first attempt failed '
            '(exit ${result['exitCode']}) — repairing dpkg and retrying once…');
        await runCommand(
            'export DEBIAN_FRONTEND=noninteractive; '
            'dpkg --configure -a; apt-get -f install -y',
            timeoutSec: 900);
        result = await attempt();
      }
      poll?.cancel();
      if (_packStopped(packId)) {
        await note('${pack.label} stop kora hoise');
        return {'exitCode': -2, 'output': 'User stop koreche'};
      }
      onProgress?.call(PackProgress(
        stage: result['exitCode'] == 0 ? 'done' : 'prepare',
        percent: result['exitCode'] == 0 ? 1 : null,
        downloadedBytes: totalBytes,
        totalBytes: totalBytes,
        elapsedSec: watch.elapsed.inSeconds,
      ));
      await note(result['exitCode'] == 0
          ? '${pack.label} ready: ${'${result['output']}'.trim().split('\n').last}'
          : '${pack.label} install failed (exit ${result['exitCode']})');
      return result;
    } finally {
      await _channel.invokeMethod('setForeground', {'on': false});
    }
  }

  Future<void> deleteAll() async {
    final base = await _base();
    await _channel.invokeMethod('deleteTree', {'path': base.path});
  }

  Future<bool> requestBatteryExemption() async =>
      await _channel.invokeMethod<bool>('requestBatteryExemption') ?? false;
}
