import 'dart:typed_data';

import 'package:flutter/services.dart';

/// One file or folder inside the Playground tree, path relative to the
/// picked folder root (POSIX style).
class PlaygroundEntry {
  const PlaygroundEntry({
    required this.path,
    required this.sizeBytes,
    required this.isDirectory,
  });

  final String path;

  /// 0 for directories (SAF does not report folder sizes).
  final int sizeBytes;
  final bool isDirectory;
}

class PlaygroundException implements Exception {
  PlaygroundException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Device-storage workspace via the Storage Access Framework.
///
/// The user picks one folder (ACTION_OPEN_DOCUMENT_TREE); Android grants
/// persistable read/write access to that tree only — no broad storage
/// permission. All file work goes through the `lite_agent/playground`
/// MethodChannel implemented in MainActivity.kt (DocumentsContract).
class PlaygroundStore {
  PlaygroundStore({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('lite_agent/playground');

  final MethodChannel _channel;

  /// Opens the system folder picker. Returns the tree URI + display name,
  /// or null when the user cancels. Persist the result in LiteSettings.
  Future<({String uri, String name})?> pickFolder() async {
    final result = await _invoke<Map<dynamic, dynamic>>('pickFolder');
    if (result == null) return null;
    final uri = result['uri'] as String? ?? '';
    if (uri.isEmpty) return null;
    return (uri: uri, name: result['name'] as String? ?? '');
  }

  /// Recursive listing of the tree (capped natively at ~500 entries;
  /// .git / build / node_modules are skipped).
  Future<List<PlaygroundEntry>> listFiles(String treeUri) async {
    final result = await _invoke<List<dynamic>>('list', {'treeUri': treeUri});
    if (result == null) return [];
    return result.whereType<Map<dynamic, dynamic>>().map((entry) {
      return PlaygroundEntry(
        path: entry['path'] as String? ?? '',
        sizeBytes: (entry['size'] as num?)?.toInt() ?? 0,
        isDirectory: entry['isDirectory'] as bool? ?? false,
      );
    }).where((entry) => entry.path.isNotEmpty).toList();
  }

  /// Reads a UTF-8 text file. Native side caps reads at 2 MB.
  Future<String> readFile(String treeUri, String path) async {
    final result = await _invoke<String>('read', {
      'treeUri': treeUri,
      'path': _cleanPath(path),
    });
    return result ?? '';
  }

  /// Creates or overwrites a UTF-8 text file, creating parent folders.
  Future<void> writeFile(String treeUri, String path, String content) async {
    await _invoke<bool>('write', {
      'treeUri': treeUri,
      'path': _cleanPath(path),
      'content': content,
    });
  }

  /// Reads raw bytes (zip files, images). Native side caps at 256 MB.
  Future<Uint8List> readFileBytes(String treeUri, String path) async {
    final result = await _invoke<Uint8List>('readBytes', {
      'treeUri': treeUri,
      'path': _cleanPath(path),
    });
    if (result == null) {
      throw PlaygroundException('Could not read file: $path');
    }
    return result;
  }

  /// Creates or overwrites a file with raw bytes (zip extraction),
  /// creating parent folders.
  Future<void> writeFileBytes(
    String treeUri,
    String path,
    List<int> bytes,
  ) async {
    await _invoke<bool>('writeBytes', {
      'treeUri': treeUri,
      'path': _cleanPath(path),
      'bytes': Uint8List.fromList(bytes),
    });
  }

  /// Rejects absolute paths and `..` traversal before anything reaches the
  /// native side; returns the normalized relative path.
  static String _cleanPath(String path) {
    final clean = path.replaceAll(r'\', '/').trim();
    if (clean.isEmpty || clean.startsWith('/')) {
      throw PlaygroundException('Invalid Playground path: $path');
    }
    final segments = <String>[];
    for (final seg in clean.split('/')) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '..') {
        throw PlaygroundException(
          'Path escapes the Playground folder: $path',
        );
      }
      segments.add(seg);
    }
    if (segments.isEmpty) {
      throw PlaygroundException('Invalid Playground path: $path');
    }
    return segments.join('/');
  }

  Future<T?> _invoke<T>(String method, [Map<String, dynamic>? args]) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on PlatformException catch (e) {
      throw PlaygroundException(
        e.message ?? 'Playground operation failed (${e.code}).',
      );
    } on MissingPluginException {
      throw PlaygroundException(
        'Playground is only available in the Android app.',
      );
    }
  }
}
