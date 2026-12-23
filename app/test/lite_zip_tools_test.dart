import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';

import '../lib/lite/zip_tools.dart';

List<int> makeZip(Map<String, List<int>> files) {
  final archive = Archive();
  for (final e in files.entries) {
    archive.addFile(ArchiveFile(e.key, e.value.length, e.value));
  }
  return ZipEncoder().encode(archive);
}

void main() {
  test('nested folders and binary content survive decode', () {
    final zip = makeZip({
      'app/lib/main.dart': utf8.encode('void main() {}'),
      'app/assets/logo.png': [0x89, 0x50, 0x4E, 0x47, 0, 1, 2, 255],
      'README.md': utf8.encode('hi'),
    });
    final entries = decodeZip(zip);
    final byPath = {for (final e in entries) e.path: e};
    expect(byPath['app/lib/main.dart']!.bytes, utf8.encode('void main() {}'));
    expect(byPath['app/assets/logo.png']!.bytes,
        [0x89, 0x50, 0x4E, 0x47, 0, 1, 2, 255]);
    expect(entries.every((e) => !e.unsafe), isTrue);
    expect(commonRootFolder(entries), isNull);
  });

  test('traversal and absolute entries are unsafe, never normalized in',
      () {
    final zip = makeZip({
      '../evil.txt': utf8.encode('x'),
      'a/../../evil2.txt': utf8.encode('x'),
      '/abs.txt': utf8.encode('x'),
      'good/ok.txt': utf8.encode('ok'),
    });
    final entries = decodeZip(zip);
    final unsafe = entries.where((e) => e.unsafe).map((e) => e.path);
    expect(unsafe, containsAll(['../evil.txt', '/abs.txt']));
    expect(entries.where((e) => !e.unsafe).map((e) => e.path),
        contains('good/ok.txt'));
    expect(normalizeZipEntryPath(r'C:\evil.txt'), isNull);
    expect(normalizeZipEntryPath('a/b/../c.txt'), isNull);
    expect(normalizeZipEntryPath('./a//b.txt'), 'a/b.txt');
  });

  test('common root detected only when every file shares it', () {
    final zip = makeZip({
      'myapp/lib/main.dart': utf8.encode('x'),
      'myapp/pubspec.yaml': utf8.encode('y'),
    });
    expect(commonRootFolder(decodeZip(zip)), 'myapp');
  });

  test('list mode keeps metadata without content', () {
    final zip = makeZip({'a.txt': utf8.encode('12345')});
    final entries = decodeZip(zip, withContent: false);
    expect(entries.single.sizeBytes, 5);
    expect(entries.single.bytes, isNull);
  });

  test('corrupt zip fails with a readable error', () {
    expect(
      () => decodeZip([1, 2, 3, 4]),
      throwsA(isA<ZipToolsException>()),
    );
  });
}
