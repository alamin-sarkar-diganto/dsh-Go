import 'dart:convert';

import 'gemini_client.dart';
import 'github_client.dart';
import 'lite_settings.dart';
import 'playground_store.dart';
import 'project_store.dart';

/// Asked before github_push / build_apk when approval mode is "ask".
/// Return true to allow, false to decline.
typedef ApprovalCallback = Future<bool> Function(
  String toolName,
  Map<String, dynamic> args,
);

/// Everything the tool executor needs for one project session.
/// [onProgress] receives human-readable build/push progress lines the UI
/// can show while a long tool runs.
class AgentToolContext {
  AgentToolContext({
    required this.store,
    required this.project,
    required this.settings,
    PlaygroundStore? playground,
    this.approvalCallback,
    this.onProgress,
  }) : playground = playground ?? PlaygroundStore();

  final ProjectStore store;

  /// Device-storage workspace access (SAF). The picked folder itself
  /// comes from [settings] (playgroundTreeUri / playgroundName).
  final PlaygroundStore playground;

  String get playgroundTreeUri => settings.playgroundTreeUri;
  String get playgroundName => settings.playgroundName;

  /// Mutable: github_push/build_apk update repo + build metadata here and
  /// persist via [store].
  LiteProject project;

  final LiteSettings settings;
  final ApprovalCallback? approvalCallback;
  final void Function(String message)? onProgress;

  GitHubClient get github {
    if (!settings.hasGithubToken) {
      throw GitHubException(
        'No GitHub token set. Add one in Settings first.',
      );
    }
    return GitHubClient(token: settings.githubToken);
  }
}

/// Tool declarations for Gemini + the executor that runs them.
/// Every result is a JSON object `{"ok": bool, ...}`; failures come back as
/// `{"ok": false, "error": "..."}` so the model can self-correct.
class AgentTools {
  AgentTools(this.context);

  final AgentToolContext context;

  static const int _maxReadChars = 60000;
  static const int _maxErrorChars = 12000;

  /// Gemini functionDeclarations (uppercase schema types, API_SPEC.md §1.3).
  static List<Map<String, dynamic>> declarations() {
    Map<String, dynamic> tool(
      String name,
      String description,
      Map<String, dynamic> properties,
      List<String> required,
    ) {
      return {
        'name': name,
        'description': description,
        'parameters': {
          'type': 'OBJECT',
          'properties': properties,
          'required': required,
        },
      };
    }

    Map<String, dynamic> str(String description) =>
        {'type': 'STRING', 'description': description};

    return [
      tool(
        'read_file',
        'Read a text file from the project. Returns its full content.',
        {'path': str('Project-relative path, e.g. app/build.gradle.kts')},
        ['path'],
      ),
      tool(
        'write_file',
        'Create or overwrite a text file in the project with the full '
            'content given. Parent folders are created automatically.',
        {
          'path': str('Project-relative path'),
          'content': str('Complete file content (plain text, not base64)'),
        },
        ['path', 'content'],
      ),
      tool(
        'edit_file',
        'Replace the first exact occurrence of old_text with new_text in a '
            'file. Read the file first and copy old_text exactly.',
        {
          'path': str('Project-relative path'),
          'old_text': str('Exact text to replace'),
          'new_text': str('Replacement text'),
        },
        ['path', 'old_text', 'new_text'],
      ),
      tool(
        'list_files',
        'List every file in the project with sizes.',
        {},
        [],
      ),
      tool(
        'search_code',
        'Case-insensitive plain-text search across project files. '
            'Returns path, line number and line text for each hit.',
        {'query': str('Text to search for')},
        ['query'],
      ),
      tool(
        'github_push',
        'Push all project files to the project GitHub repo (created '
            'automatically on first push), including the build workflow. '
            'Unchanged files are skipped. Call this before build_apk.',
        {
          'message': str('Commit message, e.g. "Add todo list screen"'),
        },
        [],
      ),
      tool(
        'build_apk',
        'Trigger the GitHub Actions build and wait for it to finish. '
            'On failure returns the build log excerpt so you can fix the '
            'error, push again and rebuild. Push first with github_push.',
        {},
        [],
      ),
      tool(
        'build_status',
        'Check the latest build status without starting a new build.',
        {},
        [],
      ),
      tool(
        'download_apk',
        'Download the APK from the latest successful build to the phone '
            'and return its local path. Build first with build_apk.',
        {},
        [],
      ),
      tool(
        'playground_list',
        'List files and folders in the Playground workspace (the folder '
            'the user picked on device storage) with sizes. Use the '
            'playground_* tools for device files; the plain file tools '
            'only see the current project.',
        {},
        [],
      ),
      tool(
        'playground_read',
        'Read a text file from the Playground workspace on device storage.',
        {'path': str('Path relative to the Playground folder')},
        ['path'],
      ),
      tool(
        'playground_write',
        'Create or overwrite a text file in the Playground workspace on '
            'device storage. Parent folders are created automatically.',
        {
          'path': str('Path relative to the Playground folder'),
          'content': str('Complete file content (plain text, not base64)'),
        },
        ['path', 'content'],
      ),
      tool(
        'playground_edit',
        'Replace the first exact occurrence of old_text with new_text in '
            'a Playground file. Read the file first and copy old_text '
            'exactly.',
        {
          'path': str('Path relative to the Playground folder'),
          'old_text': str('Exact text to replace'),
          'new_text': str('Replacement text'),
        },
        ['path', 'old_text', 'new_text'],
      ),
      tool(
        'playground_search',
        'Case-insensitive plain-text search across Playground text files. '
            'Returns path, line number and line text for each hit.',
        {'query': str('Text to search for')},
        ['query'],
      ),
    ];
  }

  /// Executes one model tool call. Never throws: errors are tool results.
  Future<Map<String, dynamic>> execute(GeminiFunctionCall call) async {
    try {
      switch (call.name) {
        case 'read_file':
          return await _readFile(call.args);
        case 'write_file':
          return await _writeFile(call.args);
        case 'edit_file':
          return await _editFile(call.args);
        case 'list_files':
          return await _listFiles();
        case 'search_code':
          return await _searchCode(call.args);
        case 'github_push':
          if (!await _approved(call)) return _declined(call.name);
          return await _githubPush(call.args);
        case 'build_apk':
          if (!await _approved(call)) return _declined(call.name);
          return await _buildApk();
        case 'build_status':
          return await _buildStatus();
        case 'download_apk':
          return await _downloadApk();
        case 'playground_list':
          return await _playgroundList();
        case 'playground_read':
          return await _playgroundRead(call.args);
        case 'playground_write':
          return await _playgroundWrite(call);
        case 'playground_edit':
          return await _playgroundEdit(call);
        case 'playground_search':
          return await _playgroundSearch(call.args);
        default:
          return {'ok': false, 'error': 'Unknown tool: ${call.name}'};
      }
    } catch (e) {
      return {'ok': false, 'error': _truncate(e.toString(), _maxErrorChars)};
    }
  }

  Future<bool> _approved(GeminiFunctionCall call) async {
    if (context.settings.fullAuto) return true;
    final callback = context.approvalCallback;
    if (callback == null) return true;
    return callback(call.name, call.args);
  }

  Map<String, dynamic> _declined(String toolName) => {
        'ok': false,
        'error': 'The user declined $toolName. Do not retry it unless the '
            'user asks again. Tell the user what you were about to do.',
      };

  String _arg(Map<String, dynamic> args, String key) {
    final value = args[key];
    if (value is! String || value.isEmpty) {
      throw ProjectStoreException('Missing required argument: $key');
    }
    return value;
  }

  static String _truncate(String text, int maxChars) {
    if (text.length <= maxChars) return text;
    return '${text.substring(0, maxChars)}\n...(truncated)';
  }

  // ------------------------------------------------------------- file tools

  Future<Map<String, dynamic>> _readFile(Map<String, dynamic> args) async {
    final path = _arg(args, 'path');
    final content = await context.store.readFile(context.project.id, path);
    return {
      'ok': true,
      'path': path,
      'content': _truncate(content, _maxReadChars),
      if (content.length > _maxReadChars) 'truncated': true,
    };
  }

  Future<Map<String, dynamic>> _writeFile(Map<String, dynamic> args) async {
    final path = _arg(args, 'path');
    final content = args['content'];
    if (content is! String) {
      throw ProjectStoreException('Missing required argument: content');
    }
    await context.store.writeFile(context.project.id, path, content);
    return {'ok': true, 'path': path, 'bytes': utf8.encode(content).length};
  }

  Future<Map<String, dynamic>> _editFile(Map<String, dynamic> args) async {
    final path = _arg(args, 'path');
    await context.store.editFile(
      context.project.id,
      path,
      _arg(args, 'old_text'),
      args['new_text'] as String? ?? '',
    );
    return {'ok': true, 'path': path};
  }

  Future<Map<String, dynamic>> _listFiles() async {
    final files = await context.store.listFiles(context.project.id);
    return {
      'ok': true,
      'files': files
          .map((f) => {'path': f.path, 'size_bytes': f.sizeBytes})
          .toList(),
    };
  }

  Future<Map<String, dynamic>> _searchCode(Map<String, dynamic> args) async {
    final hits = await context.store.searchCode(
      context.project.id,
      _arg(args, 'query'),
    );
    return {
      'ok': true,
      'hits': hits
          .map((h) => {'path': h.path, 'line': h.line, 'text': h.text})
          .toList(),
    };
  }

  // ------------------------------------------------------- playground tools

  static const Set<String> _binaryExtensions = {
    '.png', '.jpg', '.jpeg', '.gif', '.webp', '.ico', '.jar', '.zip',
    '.apk', '.aab', '.so', '.ttf', '.otf', '.woff', '.woff2', '.mp3',
    '.mp4', '.pdf', '.class', '.dex',
  };

  /// The picked Playground tree URI, or the error the model should relay.
  String _playgroundUri() {
    final uri = context.playgroundTreeUri.trim();
    if (uri.isEmpty) {
      throw PlaygroundException(
        'No Playground folder picked. Ask the user to pick a folder in '
        'Playground first.',
      );
    }
    return uri;
  }

  Future<Map<String, dynamic>> _playgroundList() async {
    final entries = await context.playground.listFiles(_playgroundUri());
    return {
      'ok': true,
      'folder': context.playgroundName,
      'files': entries
          .map((e) => {
                'path': e.path,
                'size_bytes': e.sizeBytes,
                'is_directory': e.isDirectory,
              })
          .toList(),
    };
  }

  Future<Map<String, dynamic>> _playgroundRead(
    Map<String, dynamic> args,
  ) async {
    final path = _arg(args, 'path');
    final content =
        await context.playground.readFile(_playgroundUri(), path);
    return {
      'ok': true,
      'path': path,
      'content': _truncate(content, _maxReadChars),
      if (content.length > _maxReadChars) 'truncated': true,
    };
  }

  Future<Map<String, dynamic>> _playgroundWrite(
    GeminiFunctionCall call,
  ) async {
    final uri = _playgroundUri();
    final path = _arg(call.args, 'path');
    final content = call.args['content'];
    if (content is! String) {
      throw PlaygroundException('Missing required argument: content');
    }
    if (!await _approved(call)) return _declined(call.name);
    await context.playground.writeFile(uri, path, content);
    return {'ok': true, 'path': path, 'bytes': utf8.encode(content).length};
  }

  Future<Map<String, dynamic>> _playgroundEdit(
    GeminiFunctionCall call,
  ) async {
    final uri = _playgroundUri();
    final path = _arg(call.args, 'path');
    final oldText = _arg(call.args, 'old_text');
    final newText = call.args['new_text'] as String? ?? '';
    if (!await _approved(call)) return _declined(call.name);
    final content = await context.playground.readFile(uri, path);
    final index = content.indexOf(oldText);
    if (index < 0) {
      throw PlaygroundException(
        'old_text not found in $path. Read the file first and copy '
        'the exact text to replace.',
      );
    }
    final updated =
        content.replaceRange(index, index + oldText.length, newText);
    await context.playground.writeFile(uri, path, updated);
    return {'ok': true, 'path': path};
  }

  Future<Map<String, dynamic>> _playgroundSearch(
    Map<String, dynamic> args,
  ) async {
    final uri = _playgroundUri();
    final needle = _arg(args, 'query').trim().toLowerCase();
    if (needle.isEmpty) {
      throw PlaygroundException('Search query must not be empty.');
    }
    const maxHits = 100;
    final hits = <Map<String, dynamic>>[];
    for (final entry in await context.playground.listFiles(uri)) {
      if (hits.length >= maxHits) break;
      if (entry.isDirectory) continue;
      if (entry.sizeBytes > 512 * 1024) continue;
      final lower = entry.path.toLowerCase();
      if (_binaryExtensions.any(lower.endsWith)) continue;
      final String content;
      try {
        content = await context.playground.readFile(uri, entry.path);
      } catch (_) {
        continue; // unreadable / non-UTF-8 file: skip, not fatal
      }
      final lines = content.split('\n');
      for (var i = 0; i < lines.length && hits.length < maxHits; i++) {
        if (lines[i].toLowerCase().contains(needle)) {
          hits.add({
            'path': entry.path,
            'line': i + 1,
            'text': _truncate(lines[i].trim(), 300),
          });
        }
      }
    }
    return {'ok': true, 'hits': hits};
  }

  // ----------------------------------------------------------- github tools

  String get _artifactName => '${ProjectStore.slugify(context.project.name)}-apk';

  /// Ensures the project has a GitHub repo, creating it on first push.
  /// Returns (owner, repo).
  Future<(String, String)> _ensureRepo(GitHubClient github) async {
    final existing = context.project.githubRepo;
    if (existing != null && existing.contains('/')) {
      final parts = existing.split('/');
      return (parts.first, parts.last);
    }
    final user = await github.getUser();
    final repoName = ProjectStore.slugify(context.project.name);
    GitHubRepo repo;
    try {
      repo = await github.createRepo(repoName);
      context.onProgress?.call('Created GitHub repo ${repo.fullName}');
    } on GitHubException catch (e) {
      if (e.statusCode != 422) rethrow;
      // Name taken: reuse the existing repo of that name.
      final found = await github.getRepo(user.login, repoName);
      if (found == null) rethrow;
      repo = found;
      context.onProgress?.call('Reusing GitHub repo ${repo.fullName}');
    }
    context.project = await context.store.updateProject(
      context.project.copyWith(githubRepo: repo.fullName),
    );
    return (repo.owner, repo.name);
  }

  Future<Map<String, dynamic>> _githubPush(Map<String, dynamic> args) async {
    final github = context.github;
    final (owner, repo) = await _ensureRepo(github);
    final message = (args['message'] as String?)?.trim();
    final commitMessage =
        (message == null || message.isEmpty) ? 'Lite Agent update' : message;

    final files = await context.store.listFiles(context.project.id);
    if (files.isEmpty) {
      return {
        'ok': false,
        'error': 'Project has no files yet. Write the project files first.',
      };
    }
    var pushed = 0;
    var skipped = 0;
    // Sequential writes only: parallel contents PUTs race on branch HEAD.
    for (final file in files) {
      final bytes =
          await context.store.readFileBytes(context.project.id, file.path);
      final result = await github.putFile(
        owner,
        repo,
        file.path,
        bytes,
        message: commitMessage,
      );
      if (result.skipped) {
        skipped++;
      } else {
        pushed++;
        context.onProgress?.call('Pushed ${file.path}');
      }
    }
    final workflow = await github.ensureWorkflow(
      owner,
      repo,
      artifactName: _artifactName,
    );
    return {
      'ok': true,
      'repo': '$owner/$repo',
      'repo_url': 'https://github.com/$owner/$repo',
      'files_pushed': pushed,
      'files_unchanged': skipped,
      'workflow_updated': !workflow.skipped,
    };
  }

  Future<Map<String, dynamic>> _buildApk() async {
    final github = context.github;
    final repoFull = context.project.githubRepo;
    if (repoFull == null || !repoFull.contains('/')) {
      return {
        'ok': false,
        'error': 'No GitHub repo yet. Call github_push first.',
      };
    }
    final parts = repoFull.split('/');
    final owner = parts.first;
    final repo = parts.last;

    await github.ensureWorkflow(owner, repo, artifactName: _artifactName);
    context.onProgress?.call('Starting GitHub Actions build...');
    final dispatchedAt = await github.dispatchWorkflow(owner, repo);
    final run = await github.findRunAfter(owner, repo, dispatchedAt);
    context.onProgress?.call('Build queued: ${run.htmlUrl}');
    context.project = await context.store.updateProject(
      context.project.copyWith(
        lastRunId: run.id,
        lastBuildStatus: run.status,
        lastBuildUrl: run.htmlUrl,
      ),
    );

    final finished = await github.waitForRun(
      owner,
      repo,
      run.id,
      onStatus: (r) => context.onProgress?.call(
        'Build ${r.status}${r.conclusion == null ? '' : ': ${r.conclusion}'}',
      ),
    );
    context.project = await context.store.updateProject(
      context.project.copyWith(
        lastRunId: finished.id,
        lastBuildStatus: finished.conclusion ?? finished.status,
        lastBuildUrl: finished.htmlUrl,
      ),
    );

    if (finished.isSuccess) {
      return {
        'ok': true,
        'conclusion': 'success',
        'run_id': finished.id,
        'run_url': finished.htmlUrl,
        'next': 'Call download_apk to get the APK on the phone.',
      };
    }
    final log = await github.getFailedLogExcerpt(owner, repo, finished.id);
    return {
      'ok': false,
      'conclusion': finished.conclusion ?? finished.status,
      'run_id': finished.id,
      'run_url': finished.htmlUrl,
      'error': 'Build ${finished.conclusion ?? 'failed'}. '
          'Fix the error below, github_push, then build_apk again.',
      'log_excerpt': _truncate(log, _maxErrorChars),
    };
  }

  Future<Map<String, dynamic>> _buildStatus() async {
    final github = context.github;
    final repoFull = context.project.githubRepo;
    if (repoFull == null || !repoFull.contains('/')) {
      return {'ok': true, 'status': 'never_built', 'repo': null};
    }
    final parts = repoFull.split('/');
    final runId = context.project.lastRunId;
    final WorkflowRun? run;
    if (runId != null) {
      run = await github.getRun(parts.first, parts.last, runId);
    } else {
      final runs = await github.listRuns(parts.first, parts.last, perPage: 1);
      run = runs.isEmpty ? null : runs.first;
    }
    if (run == null) return {'ok': true, 'status': 'never_built'};
    return {
      'ok': true,
      'status': run.status,
      'conclusion': run.conclusion,
      'run_id': run.id,
      'run_url': run.htmlUrl,
    };
  }

  Future<Map<String, dynamic>> _downloadApk() async {
    final github = context.github;
    final repoFull = context.project.githubRepo;
    if (repoFull == null || !repoFull.contains('/')) {
      return {
        'ok': false,
        'error': 'No GitHub repo yet. github_push and build_apk first.',
      };
    }
    final parts = repoFull.split('/');
    final owner = parts.first;
    final repo = parts.last;

    // Latest successful run: prefer the recorded run, else scan recent runs.
    WorkflowRun? run;
    final lastRunId = context.project.lastRunId;
    if (lastRunId != null) {
      final candidate = await github.getRun(owner, repo, lastRunId);
      if (candidate.isSuccess) run = candidate;
    }
    if (run == null) {
      final runs = await github.listRuns(owner, repo);
      for (final candidate in runs) {
        if (candidate.isSuccess) {
          run = candidate;
          break;
        }
      }
    }
    if (run == null) {
      return {
        'ok': false,
        'error': 'No successful build found. Run build_apk first.',
      };
    }

    final artifacts = await github.listArtifacts(owner, repo, run.id);
    final usable = artifacts.where((a) => !a.expired).toList();
    if (usable.isEmpty) {
      return {
        'ok': false,
        'error': 'Build succeeded but its artifact expired or is missing. '
            'Run build_apk again.',
      };
    }
    final artifact = usable.firstWhere(
      (a) => a.name == _artifactName,
      orElse: () => usable.first,
    );
    context.onProgress?.call('Downloading APK artifact ${artifact.name}...');
    final zipBytes = await github.downloadArtifactZip(owner, repo, artifact.id);
    final downloads = await context.store.downloadsDir();
    final apk = await GitHubClient.extractApkFromZip(
      zipBytes,
      downloads,
      fileName: '${ProjectStore.slugify(context.project.name)}.apk',
    );
    return {
      'ok': true,
      'apk_path': apk.path,
      'size_bytes': await apk.length(),
      'run_id': run.id,
      'run_url': run.htmlUrl,
    };
  }
}
