import 'package:archive/archive.dart';

/// Zip list/extract core shared by agent tools and UI import.
///
/// Honest limits: the whole zip is decoded in memory, so extraction is
/// capped (zip file, entry count, uncompressed total). Password-protected
/// zips are not supported and fail with a clear error.
class ZipToolsException implements Exception {
  ZipToolsException(this.message);
  final String message;
  @override
  String toString() => message;
}

class ZipEntryData {
  const ZipEntryData({
    required this.path,
    required this.sizeBytes,
    required this.isDirectory,
    this.bytes,
    this.unsafe = false,
  });

  /// Normalized workspace-relative path ('' only for unsafe entries).
  final String path;
  final int sizeBytes;
  final bool isDirectory;

  /// File content; null for directories / list-only decoding.
  final List<int>? bytes;

  /// True when the raw entry name tried to escape the workspace
  /// (absolute path, `..`, drive letter, symlink). Never extracted.
  final bool unsafe;
}

const int kZipMaxFileBytes = 256 * 1024 * 1024;
const int kZipMaxEntries = 5000;
const int kZipMaxTotalBytes = 512 * 1024 * 1024;
const int kZipMaxEntryBytes = 256 * 1024 * 1024;

/// Normalizes a zip entry name to a safe relative path, or null when it
/// would escape the workspace.
String? normalizeZipEntryPath(String raw) {
  var name = raw.replaceAll(r'\', '/').trim();
  if (name.isEmpty) return null;
  if (name.startsWith('/') || RegExp(r'^[A-Za-z]:').hasMatch(name)) {
    return null;
  }
  final segments = <String>[];
  for (final seg in name.split('/')) {
    if (seg.isEmpty || seg == '.') continue;
    if (seg == '..') return null;
    segments.add(seg);
  }
  if (segments.isEmpty) return null;
  return segments.join('/');
}

/// Decodes [zipBytes]. With [withContent] false only metadata is kept
/// (zip_list); content bytes are still decompressed by the decoder, so
/// the same caps apply either way.
List<ZipEntryData> decodeZip(List<int> zipBytes, {bool withContent = true}) {
  if (zipBytes.length > kZipMaxFileBytes) {
    throw ZipToolsException(
      'Zip is ${(zipBytes.length / 1048576).toStringAsFixed(1)} MB; '
      'extraction limit is ${kZipMaxFileBytes ~/ 1048576} MB '
      '(decoded in memory). Split the zip and try again.',
    );
  }
  final Archive archive;
  try {
    archive = ZipDecoder().decodeBytes(zipBytes);
  } catch (e) {
    throw ZipToolsException(
      'Could not read this zip (corrupt, or password-protected — '
      'password zips are not supported): $e',
    );
  }
  if (archive.files.length > kZipMaxEntries) {
    throw ZipToolsException(
      'Zip has ${archive.files.length} entries; limit is $kZipMaxEntries.',
    );
  }
  final entries = <ZipEntryData>[];
  var total = 0;
  for (final file in archive.files) {
    final isDir = file.isDirectory || file.name.endsWith('/');
    final path = normalizeZipEntryPath(file.name);
    // Unix symlink entries carry file type 0xA000 in the mode bits.
    final isSymlink = (file.mode & 0xF000) == 0xA000;
    if (path == null || isSymlink) {
      entries.add(ZipEntryData(
        path: file.name,
        sizeBytes: file.size,
        isDirectory: isDir,
        unsafe: true,
      ));
      continue;
    }
    if (!isDir) {
      if (file.size > kZipMaxEntryBytes) {
        throw ZipToolsException(
          'Entry $path is ${(file.size / 1048576).toStringAsFixed(1)} MB '
          'uncompressed; per-file limit is '
          '${kZipMaxEntryBytes ~/ 1048576} MB.',
        );
      }
      total += file.size;
      if (total > kZipMaxTotalBytes) {
        throw ZipToolsException(
          'Zip expands past ${kZipMaxTotalBytes ~/ 1048576} MB '
          'uncompressed; extraction stopped before writing anything.',
        );
      }
    }
    List<int>? bytes;
    if (withContent && !isDir) {
      try {
        bytes = file.content as List<int>;
      } catch (e) {
        throw ZipToolsException(
          'Could not decompress $path (password-protected zips are not '
          'supported): $e',
        );
      }
    }
    entries.add(ZipEntryData(
      path: path,
      sizeBytes: file.size,
      isDirectory: isDir,
      bytes: bytes,
    ));
  }
  return entries;
}

/// When every file sits under one top folder (`myapp/lib/main.dart`),
/// returns that folder name so import can strip it; else null.
String? commonRootFolder(List<ZipEntryData> entries) {
  String? root;
  for (final entry in entries) {
    if (entry.unsafe || entry.isDirectory) continue;
    final slash = entry.path.indexOf('/');
    if (slash <= 0) return null;
    final top = entry.path.substring(0, slash);
    if (root == null) {
      root = top;
    } else if (root != top) {
      return null;
    }
  }
  return root;
}
