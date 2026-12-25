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

  test('package packs are complete', () {
    expect(LinuxEnv.packagePacks.keys,
        containsAll(['python', 'node', 'git', 'build']));
    for (final pack in LinuxEnv.packagePacks.values) {
      expect(pack.packages, isNotEmpty);
      expect(pack.check, isNotEmpty);
    }
  });
}
