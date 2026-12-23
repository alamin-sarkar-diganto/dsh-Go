import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// One local Lite Agent project: a folder of source files on the phone,
/// optionally linked to a GitHub repo that builds its APK.
class LiteProject {
  const LiteProject({
    required this.id,
    required this.name,
    this.githubRepo,
    this.lastBuildStatus,
    this.lastBuildUrl,
    this.lastRunId,
    required this.createdAt,
    required this.updatedAt,
  });

  /// Folder-safe unique id (slug + timestamp), also the folder name.
  final String id;
  final String name;

  /// Full repo name `owner/repo`, null until first github_push creates it.
  final String? githubRepo;

  /// Last known build conclusion/status, e.g. `success`, `failure`,
  /// `in_progress`. Null if never built.
  final String? lastBuildStatus;

  /// GitHub Actions run page for the last build.
  final String? lastBuildUrl;

  /// GitHub Actions run id of the last build.
  final int? lastRunId;

  final DateTime createdAt;
  final DateTime updatedAt;

  String? get githubOwner => githubRepo?.split('/').first;
  String? get githubRepoName =>
      githubRepo == null ? null : githubRepo!.split('/').last;

  LiteProject copyWith({
    String? name,
    String? githubRepo,
    String? lastBuildStatus,
    String? lastBuildUrl,
    int? lastRunId,
    DateTime? updatedAt,
  }) {
    return LiteProject(
      id: id,
      name: name ?? this.name,
      githubRepo: githubRepo ?? this.githubRepo,
      lastBuildStatus: lastBuildStatus ?? this.lastBuildStatus,
      lastBuildUrl: lastBuildUrl ?? this.lastBuildUrl,
      lastRunId: lastRunId ?? this.lastRunId,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'githubRepo': githubRepo,
        'lastBuildStatus': lastBuildStatus,
        'lastBuildUrl': lastBuildUrl,
        'lastRunId': lastRunId,
        'createdAt': createdAt.toIso8601String(),
        'updatedAt': updatedAt.toIso8601String(),
      };

  factory LiteProject.fromJson(Map<String, dynamic> json) {
    return LiteProject(
      id: json['id'] as String,
      name: json['name'] as String,
      githubRepo: json['githubRepo'] as String?,
      lastBuildStatus: json['lastBuildStatus'] as String?,
      lastBuildUrl: json['lastBuildUrl'] as String?,
      lastRunId: (json['lastRunId'] as num?)?.toInt(),
      createdAt: DateTime.parse(json['createdAt'] as String),
      updatedAt: DateTime.parse(json['updatedAt'] as String),
    );
  }
}

/// A file inside a project, path relative to the project root (POSIX style).
class ProjectFileEntry {
  const ProjectFileEntry({required this.path, required this.sizeBytes});
  final String path;
  final int sizeBytes;
}

/// One search_code hit.
class CodeSearchHit {
  const CodeSearchHit({
    required this.path,
    required this.line,
    required this.text,
  });
  final String path;

  /// 1-based line number.
  final int line;
  final String text;
}

class ProjectStoreException implements Exception {
  ProjectStoreException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Local project storage under the app documents directory:
///
/// ```
/// <docs>/lite_agent/
///   projects.json        metadata for all projects
///   projects/<id>/...    project source files (what gets pushed)
///   chats/<id>.json      persisted Gemini conversation per project
///   downloads/           APKs downloaded from GitHub Actions artifacts
/// ```
///
/// Metadata/chat files live outside `projects/<id>/` so github_push never
/// uploads them.
class ProjectStore {
  ProjectStore({Directory? rootOverride}) : _rootOverride = rootOverride;

  final Directory? _rootOverride;
  Directory? _root;

  Future<Directory> rootDir() async {
    if (_root != null) return _root!;
    final base = _rootOverride ?? await getApplicationDocumentsDirectory();
    final dir = Directory('${base.path}/lite_agent');
    await dir.create(recursive: true);
    _root = dir;
    return dir;
  }

  Future<Directory> projectDir(String projectId) async {
    _checkId(projectId);
    final root = await rootDir();
    return Directory('${root.path}/projects/$projectId');
  }

  Future<Directory> downloadsDir() async {
    final root = await rootDir();
    final dir = Directory('${root.path}/downloads');
    await dir.create(recursive: true);
    return dir;
  }

  // ---------------------------------------------------------------- metadata

  Future<File> _metadataFile() async {
    final root = await rootDir();
    return File('${root.path}/projects.json');
  }

  Future<List<LiteProject>> listProjects() async {
    final file = await _metadataFile();
    if (!await file.exists()) return [];
    final raw = await file.readAsString();
    if (raw.trim().isEmpty) return [];
    final decoded = jsonDecode(raw);
    if (decoded is! List) {
      throw ProjectStoreException('projects.json is corrupted (not a list).');
    }
    final projects = decoded
        .map((e) => LiteProject.fromJson(e as Map<String, dynamic>))
        .toList();
    projects.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return projects;
  }

  Future<LiteProject?> getProject(String projectId) async {
    for (final p in await listProjects()) {
      if (p.id == projectId) return p;
    }
    return null;
  }

  Future<void> _saveAll(List<LiteProject> projects) async {
    final file = await _metadataFile();
    await file.writeAsString(
      const JsonEncoder.withIndent('  ')
          .convert(projects.map((p) => p.toJson()).toList()),
    );
  }

  Future<LiteProject> createProject(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw ProjectStoreException('Project name must not be empty.');
    }
    final now = DateTime.now();
    final id = '${slugify(trimmed)}-${now.millisecondsSinceEpoch}';
    final project = LiteProject(
      id: id,
      name: trimmed,
      createdAt: now,
      updatedAt: now,
    );
    final dir = await projectDir(id);
    await dir.create(recursive: true);
    final projects = await listProjects();
    projects.add(project);
    await _saveAll(projects);
    return project;
  }

  /// Persists [project] (matched by id), bumping updatedAt.
  Future<LiteProject> updateProject(LiteProject project) async {
    final projects = await listProjects();
    final index = projects.indexWhere((p) => p.id == project.id);
    if (index < 0) {
      throw ProjectStoreException('Project ${project.id} not found.');
    }
    final saved = project.copyWith(updatedAt: DateTime.now());
    projects[index] = saved;
    await _saveAll(projects);
    return saved;
  }

  Future<void> deleteProject(String projectId) async {
    _checkId(projectId);
    final projects = await listProjects();
    projects.removeWhere((p) => p.id == projectId);
    await _saveAll(projects);
    final dir = await projectDir(projectId);
    if (await dir.exists()) await dir.delete(recursive: true);
    final chat = await _chatFile(projectId);
    if (await chat.exists()) await chat.delete();
  }

  // ------------------------------------------------------------------- files

  void _checkId(String projectId) {
    if (projectId.isEmpty ||
        projectId.contains('/') ||
        projectId.contains(r'\') ||
        projectId.contains('..')) {
      throw ProjectStoreException('Invalid project id: $projectId');
    }
  }

  /// Resolves [relativePath] inside the project folder, rejecting absolute
  /// paths and `..` traversal outside the project.
  Future<File> resolveFile(String projectId, String relativePath) async {
    final dir = await projectDir(projectId);
    final clean = relativePath.replaceAll(r'\', '/').trim();
    if (clean.isEmpty || clean.startsWith('/')) {
      throw ProjectStoreException('Invalid file path: $relativePath');
    }
    final segments = <String>[];
    for (final seg in clean.split('/')) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '..') {
        throw ProjectStoreException(
          'Path escapes the project folder: $relativePath',
        );
      }
      segments.add(seg);
    }
    if (segments.isEmpty) {
      throw ProjectStoreException('Invalid file path: $relativePath');
    }
    return File('${dir.path}/${segments.join('/')}');
  }

  /// POSIX relative path of [file] inside the project (for listings/push).
  String _relative(Directory dir, File file) =>
      file.path.substring(dir.path.length + 1).replaceAll(r'\', '/');

  Future<List<ProjectFileEntry>> listFiles(String projectId) async {
    final dir = await projectDir(projectId);
    if (!await dir.exists()) return [];
    final entries = <ProjectFileEntry>[];
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is File) {
        entries.add(ProjectFileEntry(
          path: _relative(dir, entity),
          sizeBytes: await entity.length(),
        ));
      }
    }
    entries.sort((a, b) => a.path.compareTo(b.path));
    return entries;
  }

  Future<String> readFile(String projectId, String relativePath) async {
    final file = await resolveFile(projectId, relativePath);
    if (!await file.exists()) {
      throw ProjectStoreException('File not found: $relativePath');
    }
    return file.readAsString();
  }

  Future<List<int>> readFileBytes(
    String projectId,
    String relativePath,
  ) async {
    final file = await resolveFile(projectId, relativePath);
    if (!await file.exists()) {
      throw ProjectStoreException('File not found: $relativePath');
    }
    return file.readAsBytes();
  }

  Future<void> writeFile(
    String projectId,
    String relativePath,
    String content,
  ) async {
    final file = await resolveFile(projectId, relativePath);
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
  }

  Future<void> writeFileBytes(
    String projectId,
    String relativePath,
    List<int> bytes,
  ) async {
    final file = await resolveFile(projectId, relativePath);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
  }

  /// Replaces the first occurrence of [oldText] with [newText].
  /// Throws if [oldText] is not present, so the model knows to re-read.
  Future<void> editFile(
    String projectId,
    String relativePath,
    String oldText,
    String newText,
  ) async {
    if (oldText.isEmpty) {
      throw ProjectStoreException('old_text must not be empty.');
    }
    final content = await readFile(projectId, relativePath);
    final index = content.indexOf(oldText);
    if (index < 0) {
      throw ProjectStoreException(
        'old_text not found in $relativePath. Read the file first and copy '
        'the exact text to replace.',
      );
    }
    final updated = content.replaceRange(index, index + oldText.length, newText);
    await writeFile(projectId, relativePath, updated);
  }

  Future<void> deleteFile(String projectId, String relativePath) async {
    final file = await resolveFile(projectId, relativePath);
    if (!await file.exists()) {
      throw ProjectStoreException('File not found: $relativePath');
    }
    await file.delete();
  }

  static const Set<String> _binaryExtensions = {
    '.png', '.jpg', '.jpeg', '.gif', '.webp', '.ico', '.jar', '.zip',
    '.apk', '.aab', '.so', '.ttf', '.otf', '.woff', '.woff2', '.mp3',
    '.mp4', '.pdf', '.class', '.dex',
  };

  /// Plain-text substring search across project text files (case-insensitive).
  Future<List<CodeSearchHit>> searchCode(
    String projectId,
    String query, {
    int maxHits = 100,
  }) async {
    final needle = query.trim().toLowerCase();
    if (needle.isEmpty) {
      throw ProjectStoreException('Search query must not be empty.');
    }
    final hits = <CodeSearchHit>[];
    for (final entry in await listFiles(projectId)) {
      if (hits.length >= maxHits) break;
      final lower = entry.path.toLowerCase();
      if (_binaryExtensions.any(lower.endsWith)) continue;
      if (entry.sizeBytes > 512 * 1024) continue;
      final String content;
      try {
        content = await readFile(projectId, entry.path);
      } on FileSystemException {
        continue; // unreadable file: skip, not fatal for search
      } on FormatException {
        continue; // not valid UTF-8 text: skip
      }
      final lines = content.split('\n');
      for (var i = 0; i < lines.length && hits.length < maxHits; i++) {
        if (lines[i].toLowerCase().contains(needle)) {
          hits.add(CodeSearchHit(
            path: entry.path,
            line: i + 1,
            text: lines[i].trim(),
          ));
        }
      }
    }
    return hits;
  }

  // ------------------------------------------------------------ chat history

  Future<File> _chatFile(String projectId) async {
    _checkId(projectId);
    final root = await rootDir();
    final dir = Directory('${root.path}/chats');
    await dir.create(recursive: true);
    return File('${dir.path}/$projectId.json');
  }

  /// Gemini `contents` history for the project (verbatim model turns,
  /// including thoughtSignature, survive the JSON round trip).
  Future<List<Map<String, dynamic>>> loadChatHistory(String projectId) async {
    final file = await _chatFile(projectId);
    if (!await file.exists()) return [];
    final raw = await file.readAsString();
    if (raw.trim().isEmpty) return [];
    final decoded = jsonDecode(raw);
    if (decoded is! List) return [];
    return decoded
        .whereType<Map<String, dynamic>>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
  }

  Future<void> saveChatHistory(
    String projectId,
    List<Map<String, dynamic>> contents,
  ) async {
    final file = await _chatFile(projectId);
    final encoded = jsonEncode(contents);
    await file.writeAsString(encoded);
    // Auto backup: keep a .bak copy next to the chat history.
    try {
      await File('${file.path}.bak').writeAsString(encoded);
    } catch (_) {}
  }

  Future<void> clearChatHistory(String projectId) async {
    final file = await _chatFile(projectId);
    if (await file.exists()) await file.delete();
  }

  /// `My Todo App!` -> `my-todo-app`. Used for folder ids and repo names.
  static String slugify(String name) {
    final slug = name
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    return slug.isEmpty ? 'project' : slug;
  }
}
