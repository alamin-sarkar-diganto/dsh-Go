import 'package:flutter_test/flutter_test.dart';

import '../lib/lite/linux_env.dart';

void main() {
  group('isSafeReadOnly', () {
    test('plain read-only commands are safe', () {
      for (final c in [
        'ls -la',
        'cat /etc/os-release',
        'grep -rn TODO lib',
        'pwd',
        'uname -a',
        'python3 --version',
        'node --version',
        'git status',
        'git log --oneline -5',
        'find . -name "*.dart"',
      ]) {
        expect(LinuxEnv.isSafeReadOnly(c), isTrue, reason: c);
      }
    });

    test('write/chained/substituted commands are risky', () {
      for (final c in [
        'rm -rf /',
        'ls; rm file',
        'cat a > b',
        'ls | head',
        'echo \$(whoami)',
        'apt-get install -y git',
        'python3 script.py',
        'node server.js',
        'git push',
        'find . -delete',
        'find . -exec rm {} +',
        'curl https://example.com',
        '',
      ]) {
        expect(LinuxEnv.isSafeReadOnly(c), isFalse, reason: c);
      }
    });
  });

  group('parseAptProgress', () {
    test('download stage with speed and percent', () {
      final prog = LinuxEnv.parseAptProgress(
        'Get:1 http://ports.ubuntu.com noble/main arm64 git arm64 1:2.43 [3,000 kB]\n'
        'Get:2 http://ports.ubuntu.com noble/main arm64 libx arm64 1.0 [1,000 kB]\n',
        totalBytes: 8000000,
        totalPackages: 4,
      );
      expect(prog.stage, 'download');
      expect(prog.downloadedBytes, 4000000);
      expect(prog.percent, closeTo(0.35, 0.001));
    });

    test('fetched line gives real speed, unpack stage', () {
      final prog = LinuxEnv.parseAptProgress(
        'Fetched 12.3 MB in 4s (3,075 kB/s)\n'
        'Unpacking git (1:2.43) ...\n'
        'Setting up git (1:2.43) ...\n'
        'Progress: [ 50%]\n',
        totalBytes: 12300000,
        totalPackages: 2,
      );
      expect(prog.stage, 'setup');
      expect(prog.speedBps, 3075000);
      expect(prog.percent, closeTo(0.85, 0.001));
    });

    test('format helpers', () {
      expect(LinuxEnv.formatBytes(1536), '1.5 KB');
      expect(LinuxEnv.formatSpeed(0), '—');
      expect(LinuxEnv.formatDuration(125), '2m 05s');
    });
  });

  test('package packs are complete', () {
    expect(LinuxEnv.packagePacks.keys,
        containsAll(['python', 'node', 'git', 'build']));
    for (final pack in LinuxEnv.packagePacks.values) {
      expect(pack.packages, isNotEmpty);
      expect(pack.check, isNotEmpty);
    }
  });
}
