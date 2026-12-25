import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capabilities.dart';
import 'gemini_client.dart';
import 'github_client.dart';
import 'linux_env.dart';
import 'lite_settings.dart';
import 'playground_store.dart';
import 'project_store.dart';
import 'zip_tools.dart';

/// One workspace entry (project file or Playground file/folder).
class _WsEntry {
  const _WsEntry(this.path, this.sizeBytes, this.isDirectory);
  final String path;
  final int sizeBytes;
  final bool isDirectory;
}

/// A bash built-in failure; becomes an honest tool error, never success.
class _BashError implements Exception {
  _BashError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Asked before github_push / build_apk, Playground writes/edits and
/// bash write commands (mkdir/cp/mv/rm) when approval mode is "ask".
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
    this.mode,
    this.attachments = const [],
  }) : playground = playground ?? PlaygroundStore();

  /// Files the user attached to this message ({name, uri, path, mime,
  /// size}); zip_list/zip_extract can open an attached zip by name.
  final List<Map<String, dynamic>> attachments;

  /// 'project' or 'playground': chats are fully separate, tools are
  /// locked to that workspace. Null = legacy mixed behaviour.
  final String? mode;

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

    Map<String, dynamic> integer(String description) =>
        {'type': 'INTEGER', 'description': description};

    Map<String, dynamic> boolean(String description) =>
        {'type': 'BOOLEAN', 'description': description};

    Map<String, dynamic> workspace() => {
          'type': 'STRING',
          'enum': ['project', 'playground'],
          'description': 'Which workspace: "project" (current app '
              'project) or "playground" (device folder the user picked). '
              'Default: playground when a folder is picked, else '
              'project. For Android app code always pass "project".',
        };

    return [
      // Pi-named tool set (primary). The read_file/playground_* tools
      // below remain as aliases.
      tool(
        'read',
        'Read a text file with line numbers. offset is the 1-based '
            'first line, limit the number of lines (default 2000, cap '
            '2000 lines / 100KB; truncation is noted so you can page '
            'with offset). Image files return size/mime metadata only '
            '(pixels are not visible to you).',
        {
          'path': str('Workspace-relative path'),
          'offset': integer('First line to read, 1-based (default 1)'),
          'limit': integer('Max lines to return (default 2000)'),
          'workspace': workspace(),
        },
        ['path'],
      ),
      tool(
        'write',
        'Create or overwrite a text file with the full content given. '
            'Parent folders are created automatically. Playground '
            'writes ask the user first in ask mode.',
        {
          'path': str('Workspace-relative path'),
          'content': str('Complete file content (plain text, not base64)'),
          'workspace': workspace(),
        },
        ['path', 'content'],
      ),
      tool(
        'edit',
        'Apply exact-text edits to a file. Each old_text must occur '
            'exactly once in the file and edits must not overlap; '
            'read the file first and copy old_text exactly (without '
            'the line numbers read adds). Returns a diff summary.',
        {
          'path': str('Workspace-relative path'),
          'edits': {
            'type': 'ARRAY',
            'description': 'List of {old_text, new_text} replacements',
            'items': {
              'type': 'OBJECT',
              'properties': {
                'old_text': str('Exact unique text to replace'),
                'new_text': str('Replacement text'),
              },
              'required': ['old_text', 'new_text'],
            },
          },
          'old_text': str('Single-edit form: exact unique text to replace'),
          'new_text': str('Single-edit form: replacement text'),
          'workspace': workspace(),
        },
        ['path'],
      ),
      tool(
        'ls',
        'List one directory level (folders end with /), sorted. '
            'Default path is the workspace root.',
        {
          'path': str('Directory path relative to the workspace root'),
          'limit': integer('Max entries (default 500)'),
          'workspace': workspace(),
        },
        [],
      ),
      tool(
        'find',
        'Find files/folders by glob pattern (** crosses folders, * and '
            '? stay within one level, {a,b} alternates). A pattern '
            'without / matches basenames anywhere.',
        {
          'pattern': str('Glob, e.g. **/*.kt or MainActivity.kt'),
          'path': str('Folder to search under (default root)'),
          'limit': integer('Max matches (default 500)'),
          'workspace': workspace(),
        },
        ['pattern'],
      ),
      tool(
        'grep',
        'Search file contents by regex (case-sensitive). Invalid '
            'regex falls back to a literal search, noted in the '
            'result. Returns path/line/text hits with optional '
            'context lines.',
        {
          'pattern': str('Regex pattern (or literal text with literal=true)'),
          'path': str('File or folder to search (default whole workspace)'),
          'glob': str('Only search files matching this glob, e.g. *.kt'),
          'limit': integer('Max hits (default 100)'),
          'context': integer('Context lines around each hit (default 0)'),
          'literal': boolean('Treat pattern as literal text, not regex'),
          'workspace': workspace(),
        },
        ['pattern'],
      ),
      tool(
        'bash',
        'Run ONE built-in command. There is NO real shell/runtime on '
            'the phone: only pwd, ls, cat, echo, date, find, grep, '
            'head, tail, wc, mkdir, cp, mv, rm (project files only), '
            'clear, help. No pipes/redirection/chaining/variables. '
            'gradle/npm/git/python etc. cannot run here; builds go '
            'through github_push + build_apk (GitHub Actions). '
            'Write commands (mkdir/cp/mv/rm) ask first in ask mode.',
        {
          'command': str('One simple command, e.g. ls app/src'),
          'timeout': integer('Timeout in seconds (built-ins are instant)'),
          'workspace': workspace(),
        },
        ['command'],
      ),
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
      tool(
        'web_search',
        'Search the internet from the app (the sandbox has no internet, '
            'this tool is the internet route). Returns titles, URLs, snippets.',
        {'query': str('Search query'), 'limit': integer('Max results')},
        ['query'],
      ),
      tool(
        'fetch_website',
        'Fetch a website URL and return its readable text.',
        {'url': str('http(s) URL')},
        ['url'],
      ),
      tool(
        'plugin_list',
        'List installed plugins and the DSH market compatibility verdict.',
        {},
        [],
      ),
      tool(
        'plugin_install',
        'Install a prompt/skill plugin from a GitHub repo (owner/repo) or URL. '
            'Runtime/code plugins are marked incompatible, never faked.',
        {'source': str('owner/repo or URL')},
        ['source'],
      ),
      tool(
        'phone_control',
        'Control the phone: Shizuku shell (ADB-level, shell uid not root) '
            'when running+permitted, else Accessibility fallback. Actions: '
            'tap{x,y}, swipe{x1,y1,x2,y2}, type{text}, key{key}, back, home, '
            'scroll{direction}, open_app{package}, read_screen, screenshot, '
            'shell{command} (Shizuku only). Cannot bypass lock/secure/banking '
            'screens. Sensitive actions ask the user first.',
        {
          'action': str('tap|swipe|type|key|back|home|scroll|open_app|read_screen|screenshot|shell'),
          'x': integer('tap x'), 'y': integer('tap y'),
          'x1': integer('swipe x1'), 'y1': integer('swipe y1'),
          'x2': integer('swipe x2'), 'y2': integer('swipe y2'),
          'text': str('text to type'), 'key': str('keyevent name'),
          'direction': str('up|down'), 'package': str('app package'),
          'command': str('shell command (Shizuku only)'),
        },
        ['action'],
      ),
      tool(
        'zip_export',
        'Zip the current workspace (project or playground text files) and '
            'save it to Downloads for sharing.',
        {'workspace': workspace()},
        [],
      ),
      tool(
        'zip_list',
        'List entries inside a zip file (path, size, count) without '
            'extracting. The zip can be in the workspace (path) or '
            'attached to the user message (attachment name). Password '
            'zips are not supported.',
        {
          'path': str('Workspace-relative path of the .zip file'),
          'attachment': str('Name of an attached zip file instead of path'),
          'workspace': workspace(),
        },
        [],
      ),
      tool(
        'zip_extract',
        'Extract a zip file into the current workspace (Project or '
            'Playground, matching this chat). Nested folders and binary '
            'files are kept. Unsafe entries (../, absolute, symlink) are '
            'skipped and reported, never written outside. Existing files '
            'are skipped unless overwrite=true; extraction asks first in '
            'ask mode. Limits: zip 256 MB, 5000 entries, 512 MB '
            'uncompressed. Password zips are not supported. The zip can '
            'be in the workspace (path) or attached (attachment name).',
        {
          'path': str('Workspace-relative path of the .zip file'),
          'attachment': str('Name of an attached zip file instead of path'),
          'dest': str('Folder inside the workspace to extract into '
              '(default: workspace root)'),
          'overwrite': boolean('Replace existing files (default false: skip)'),
          'strip_common_root': boolean('Drop the single top folder when '
              'every file is inside it (default false)'),
          'workspace': workspace(),
        },
        [],
      ),
      tool(
        'run_linux_command',
        'Run a real shell command in the optional Ubuntu 24.04 Linux '
            'environment (PRoot, no root) when the user installed it in '
            'Settings > Linux Environment. Full bash: pipes, chaining, '
            'apt, python3/node/git when installed (package packs in '
            'Settings). Shared workspace: guest /root/workspace; the '
            'current Project syncs to /root/workspace/project and the '
            'Playground to /root/workspace/playground (text files, '
            'synced back after the run; deletions are not propagated). '
            'Default cwd is that synced folder. Output is capped; exit '
            'code and timeout state are returned. Risky/write commands '
            'ask the user first in ask mode; safe read-only commands '
            'may run directly when enabled in Settings. If Linux is '
            'not installed the tool returns an error telling the user '
            'where to install it — do not retry.',
        {
          'command': str('Bash command to run in Ubuntu'),
          'timeout': integer('Timeout seconds (default 120, max 1800)'),
          'cwd': str('Guest working directory, e.g. '
              '/root/workspace/project (default: synced workspace)'),
        },
        ['command'],
      ),
      tool(
        'install_linux_pack',
        'Install software inside Ubuntu yourself: a package pack '
            '(python, node, git, build, android, opencode, llama) or arbitrary '
            'apt packages (compilers/tools). Use this when a command '
            'fails because a tool is missing instead of telling the '
            'user to install it. The user sees a permission prompt '
            '(ask mode) and live download progress with speed. '
            'apt under PRoot is slow; large installs take minutes.',
        {
          'pack': str('Pack id: python|node|git|build|android|opencode|llama'),
          'packages': str('Or space-separated apt package names, '
              'e.g. "gcc make cmake"'),
        },
        [],
      ),
      tool(
        'undo_last_change',
        'Undo the last write/edit the agent made (restores previous content).',
        {},
        [],
      ),
    ];
  }

  /// Executes one model tool call. Never throws: errors are tool results.
  Future<Map<String, dynamic>> execute(GeminiFunctionCall call) async {
    try {
      final mode = context.mode;
      if (mode == 'playground' &&
          const {'github_push', 'build_apk', 'build_status', 'download_apk',
            'read_file', 'write_file', 'edit_file', 'list_files', 'search_code'}
              .contains(call.name)) {
        return {'ok': false, 'error': 'Playground chat is separate from Project chat. '
            '${call.name} is a Project tool; tell the user to switch to the Project chat.'};
      }
      if (mode == 'project' && call.name.startsWith('playground_')) {
        return {'ok': false, 'error': 'Project chat is separate from Playground chat. '
            '${call.name} is a Playground tool; tell the user to switch to the Playground chat.'};
      }
      switch (call.name) {
        case 'read':
          return await _piRead(call.args);
        case 'write':
          return await _piWrite(call);
        case 'edit':
          return await _piEdit(call);
        case 'ls':
          return await _piLs(call.args);
        case 'find':
          return await _piFind(call.args);
        case 'grep':
          return await _piGrep(call.args);
        case 'bash':
          return await _piBash(call);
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
        case 'web_search':
          return await _webSearch(call.args);
        case 'fetch_website':
          return await _fetchWebsite(call.args);
        case 'plugin_list':
          return await _pluginList();
        case 'plugin_install':
          if (!await _approved(call)) return _declined(call.name);
          return await _pluginInstall(call.args);
        case 'phone_control':
          return await _phoneControl(call);
        case 'zip_export':
          return await _zipExport(call.args);
        case 'zip_list':
          return await _zipList(call.args);
        case 'zip_extract':
          if (!await _approved(call)) return _declined(call.name);
          return await _zipExtract(call.args);
        case 'run_linux_command':
          return await _runLinux(call);
        case 'install_linux_pack':
          if (!await _approved(call)) return _declined(call.name);
          return await _installLinuxPack(call);
        case 'undo_last_change':
          return await _undoLast();
        default:
          return {'ok': false, 'error': 'Unknown tool: ${call.name}'};
      }
    } catch (e) {
      return {'ok': false, 'error': _truncate(e.toString(), _maxErrorChars)};
    }
  }

  // ---------------------------------------------------------- Linux tool

  static const _syncSkipDirs = {'.git', 'node_modules', 'build', '.dart_tool'};
  static const _syncBinaryExts = {
    'apk', 'aab', 'zip', 'png', 'jpg', 'jpeg', 'gif', 'webp', 'ico',
    'so', 'dex', 'jar', 'class', 'pdf', 'mp3', 'mp4', 'ttf', 'otf',
    'woff', 'woff2', 'bin', 'exe', 'dylib', 'a',
  };

  bool _syncable(String path, int size) {
    if (size > 2 * 1024 * 1024) return false;
    final parts = path.split('/');
    if (parts.any(_syncSkipDirs.contains)) return false;
    final ext = parts.last.contains('.')
        ? parts.last.split('.').last.toLowerCase()
        : '';
    return !_syncBinaryExts.contains(ext);
  }

  /// Syncs the current workspace (text files) into the Linux shared
  /// workspace so guest commands see the same files. Returns the
  /// guest folder + a sync-back closure. Deletions are deliberately
  /// not propagated either way (a guest `rm` must not silently wipe
  /// the project, and vice versa).
  Future<({String guestDir, Future<int> Function() syncBack})>
      _syncWorkspaceToLinux(LinuxEnv env) async {
    final workspace = await env.workspaceDir();
    final playgroundMode = context.mode == 'playground';
    final folder = playgroundMode ? 'playground' : 'project';
    final hostDir = Directory('${workspace.path}/$folder');
    await hostDir.create(recursive: true);
    var count = 0;

    Future<void> put(String rel, String content) async {
      final f = File('${hostDir.path}/$rel');
      await f.parent.create(recursive: true);
      await f.writeAsString(content, flush: true);
      count++;
    }

    if (playgroundMode) {
      if (context.playgroundTreeUri.isNotEmpty) {
        for (final e in await context.playground
            .listFiles(context.playgroundTreeUri)) {
          if (count >= 500) break;
          if (e.isDirectory || !_syncable(e.path, e.sizeBytes)) continue;
          try {
            await put(e.path,
                await context.playground.readFile(context.playgroundTreeUri, e.path));
          } catch (_) {}
        }
      }
    } else {
      for (final f in await context.store.listFiles(context.project.id)) {
        if (count >= 500) break;
        if (!_syncable(f.path, f.sizeBytes)) continue;
        try {
          await put(f.path,
              await context.store.readFile(context.project.id, f.path));
        } catch (_) {}
      }
    }

    Future<int> syncBack() async {
      var written = 0;
      if (!await hostDir.exists()) return 0;
      await for (final entity
          in hostDir.list(recursive: true, followLinks: false)) {
        if (written >= 500 || entity is! File) continue;
        final rel = entity.path
            .substring(hostDir.path.length + 1)
            .replaceAll(r'\', '/');
        final size = await entity.length();
        if (!_syncable(rel, size)) continue;
        String content;
        try {
          content = await entity.readAsString();
        } catch (_) {
          continue; // binary that slipped through: leave it in Linux
        }
        try {
          if (playgroundMode) {
            if (context.playgroundTreeUri.isEmpty) break;
            String? before;
            try {
              before = await context.playground
                  .readFile(context.playgroundTreeUri, rel);
            } catch (_) {}
            if (before != content) {
              await context.playground
                  .writeFile(context.playgroundTreeUri, rel, content);
              written++;
            }
          } else {
            String? before;
            try {
              before =
                  await context.store.readFile(context.project.id, rel);
            } catch (_) {}
            if (before != content) {
              await context.store
                  .writeFile(context.project.id, rel, content);
              written++;
            }
          }
        } catch (_) {}
      }
      return written;
    }

    return (guestDir: '/root/workspace/$folder', syncBack: syncBack);
  }

  Future<Map<String, dynamic>> _runLinux(GeminiFunctionCall call) async {
    final command = _arg(call.args, 'command');
    final env = LinuxEnv();
    final status = await env.status();
    if (!status.ready) {
      return {
        'ok': false,
        'error': 'Linux environment is not installed/ready '
            '(stage: ${status.stage.name}). Tell the user to install '
            'Ubuntu in Settings > Linux Environment first. Do not retry.',
      };
    }
    final safeAuto =
        context.settings.boolExtra('linuxSafeAuto', fallback: true);
    final safe = LinuxEnv.isSafeReadOnly(command);
    if ((!safe || !safeAuto) && !await _approved(call)) {
      return _declined(call.name);
    }
    final timeout = (call.args['timeout'] as num?)?.toInt() ?? 120;
    final synced = await _syncWorkspaceToLinux(env);
    final cwdArg = call.args['cwd'] as String?;
    final cwd = (cwdArg != null && cwdArg.startsWith('/'))
        ? cwdArg
        : synced.guestDir;
    context.onProgress?.call('Linux: $command');
    final result = await env.runCommand(command,
        timeoutSec: timeout.clamp(1, 1800), cwd: cwd);
    final syncedBack = await synced.syncBack();
    final exitCode = (result['exitCode'] as num?)?.toInt() ?? -1;
    return {
      'ok': exitCode == 0,
      'exit_code': exitCode,
      'output': result['output'],
      'cwd': cwd,
      'timed_out': result['timedOut'] == true,
      'truncated': result['truncated'] == true,
      'synced_back_files': syncedBack,
      if (exitCode != 0)
        'error': 'Command exited with code $exitCode. Read output and fix.',
    };
  }

  Future<Map<String, dynamic>> _installLinuxPack(
      GeminiFunctionCall call) async {
    final env = LinuxEnv();
    final status = await env.status();
    if (!status.ready) {
      return {
        'ok': false,
        'error': 'Linux environment is not installed. Tell the user '
            'to install Ubuntu in Settings > Linux Environment first.',
      };
    }
    final pack = (call.args['pack'] as String?)?.trim() ?? '';
    final packages = (call.args['packages'] as String?)?.trim() ?? '';
    void progress(PackProgress prog) {
      context.onProgress?.call(
        'Installing ${pack.isNotEmpty ? pack : packages}: ${prog.stage} '
        '${((prog.percent ?? 0) * 100).toStringAsFixed(0)}% · '
        '${LinuxEnv.formatSpeed(prog.speedBps)} · '
        '${LinuxEnv.formatBytes(prog.downloadedBytes)}/'
        '${LinuxEnv.formatBytes(prog.totalBytes)}'
        '${prog.etaSec != null ? ' · ETA ${LinuxEnv.formatDuration(prog.etaSec!)}' : ''}',
      );
    }

    if (pack == 'opencode' || pack == 'llama') {
      // Imported lazily via linux packs is not possible here;
      // run the same pinned install scripts through apt/curl.
      final result = await env.runCommand(
        pack == 'opencode'
            ? 'test -x /usr/local/bin/opencode && opencode --version || echo NOT_INSTALLED'
            : 'test -x /opt/llama/llama-server && /opt/llama/llama-server --version || echo NOT_INSTALLED',
        timeoutSec: 120,
      );
      if ('${result['output']}'.contains('NOT_INSTALLED')) {
        return {
          'ok': false,
          'error': '$pack is not installed yet. Tell the user to tap '
              'Install for $pack in Settings > Linux Environment '
              '(large download with progress), then retry.',
        };
      }
      return {'ok': true, 'output': result['output']};
    }
    if (pack.isNotEmpty) {
      if (!LinuxEnv.packagePacks.containsKey(pack)) {
        return {'ok': false, 'error': 'Unknown pack: $pack'};
      }
      final result = await env.installPack(pack, onProgress: progress);
      final exitCode = (result['exitCode'] as num?)?.toInt() ?? -1;
      return {
        'ok': exitCode == 0,
        'exit_code': exitCode,
        'output': result['output'],
        if (exitCode != 0) 'error': 'Pack install failed. Read output.',
      };
    }
    if (packages.isEmpty) {
      return {'ok': false, 'error': 'Pass pack or packages.'};
    }
    if (!RegExp(r'^[A-Za-z0-9.+\- ]+$').hasMatch(packages)) {
      return {'ok': false, 'error': 'Invalid package names.'};
    }
    final result = await env.runCommand(
      'export DEBIAN_FRONTEND=noninteractive; set -o pipefail; '
      '{ dpkg --configure -a; apt-get update && '
      'apt-get install -y --no-install-recommends $packages; } '
      '2>&1 | tee /var/log/lite-pack.log',
      timeoutSec: 1800,
    );
    final exitCode = (result['exitCode'] as num?)?.toInt() ?? -1;
    return {
      'ok': exitCode == 0,
      'exit_code': exitCode,
      'output': result['output'],
      if (exitCode != 0) 'error': 'apt install failed. Read output.',
    };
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

  // ------------------------------------------------------------- Pi tools
  //
  // Pi-named tool set (read/write/edit/ls/find/grep/bash) implemented in
  // Dart over the two Lite workspaces: the current project folder and the
  // Playground SAF folder. `workspace` picks one; the default is the
  // Playground when a folder is picked, otherwise the project. The older
  // read_file/write_file/... and playground_* tools stay as aliases.
  //
  // bash is NOT a real shell (no local runtime on the phone): it is a
  // small built-in interpreter for file inspection/manipulation commands.
  // Anything else fails honestly and points at github_push + build_apk.

  static const int _piMaxReadLines = 2000;
  static const int _piMaxReadChars = 100 * 1024;

  static const Map<String, String> _imageMimeTypes = {
    '.png': 'image/png',
    '.jpg': 'image/jpeg',
    '.jpeg': 'image/jpeg',
    '.gif': 'image/gif',
    '.webp': 'image/webp',
    '.bmp': 'image/bmp',
  };

  String _workspaceOf(Map<String, dynamic> args) {
    if (context.mode != null) return context.mode!;
    final raw = (args['workspace'] as String?)?.trim().toLowerCase();
    if (raw == null || raw.isEmpty) {
      return context.settings.hasPlayground ? 'playground' : 'project';
    }
    if (raw != 'project' && raw != 'playground') {
      throw ProjectStoreException(
        "workspace must be 'project' or 'playground', got '$raw'.",
      );
    }
    return raw;
  }

  int _intArg(
    Map<String, dynamic> args,
    String key,
    int fallback, {
    required int min,
    required int max,
  }) {
    final value = args[key];
    final parsed = value is num
        ? value.toInt()
        : value is String
            ? int.tryParse(value.trim())
            : null;
    if (parsed == null) return fallback;
    return parsed.clamp(min, max);
  }

  /// Normalizes a workspace-relative path: strips a leading `/` (and a
  /// leading `project/`/`playground/` segment after it, so paths printed
  /// by bash `pwd` work), resolves `.`/`..` inside the workspace, and
  /// rejects escaping it. Returns '' for the root when [allowRoot].
  String _normalizeRel(String path, {bool allowRoot = false}) {
    var clean = path.replaceAll(r'\', '/').trim();
    final hadLeadingSlash = clean.startsWith('/');
    if (hadLeadingSlash) clean = clean.replaceFirst(RegExp(r'^/+'), '');
    final segments = <String>[];
    for (final seg in clean.split('/')) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '~' && segments.isEmpty) continue;
      if (seg == '..') {
        if (segments.isEmpty) {
          throw ProjectStoreException(
            'Path escapes the workspace folder: $path',
          );
        }
        segments.removeLast();
        continue;
      }
      segments.add(seg);
    }
    if (hadLeadingSlash &&
        segments.isNotEmpty &&
        (segments.first == 'project' || segments.first == 'playground')) {
      segments.removeAt(0);
    }
    if (segments.isEmpty && !allowRoot) {
      throw ProjectStoreException('Invalid file path: $path');
    }
    return segments.join('/');
  }

  Future<List<_WsEntry>> _wsEntries(String workspace) async {
    if (workspace == 'playground') {
      final entries = await context.playground.listFiles(_playgroundUri());
      return entries
          .map((e) => _WsEntry(e.path, e.sizeBytes, e.isDirectory))
          .toList();
    }
    final files = await context.store.listFiles(context.project.id);
    return files.map((f) => _WsEntry(f.path, f.sizeBytes, false)).toList();
  }

  /// Every path in the workspace mapped to isDirectory, including parent
  /// folders derived from file paths (the project listing is files-only).
  Map<String, bool> _allPaths(List<_WsEntry> entries) {
    final paths = <String, bool>{};
    for (final entry in entries) {
      paths[entry.path] = entry.isDirectory;
      final parts = entry.path.split('/');
      for (var i = 1; i < parts.length; i++) {
        paths.putIfAbsent(parts.sublist(0, i).join('/'), () => true);
      }
    }
    return paths;
  }

  Future<String> _wsRead(String workspace, String path) {
    if (workspace == 'playground') {
      return context.playground.readFile(_playgroundUri(), path);
    }
    return context.store.readFile(context.project.id, path);
  }

  Future<void> _wsWrite(String workspace, String path, String content) async {
    await _backupForUndo(workspace, path);
    if (workspace == 'playground') {
      return context.playground.writeFile(_playgroundUri(), path, content);
    }
    return context.store.writeFile(context.project.id, path, content);
  }

  Future<void> _backupForUndo(String workspace, String path) async {
    try {
      String? previous;
      try {
        previous = await _wsRead(workspace, path);
      } catch (_) {
        previous = null;
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('lite.undo_v12', jsonEncode({
        'workspace': workspace,
        'path': path,
        'previous': previous,
        'projectId': context.project.id,
      }));
    } catch (_) {}
  }

  bool _isBinaryPath(String path) {
    final lower = path.toLowerCase();
    return _binaryExtensions.any(lower.endsWith) ||
        _imageMimeTypes.keys.any(lower.endsWith);
  }

  static List<String> _contentLines(String content) {
    if (content.isEmpty) return const [];
    final lines = content.split('\n');
    if (lines.isNotEmpty && lines.last.isEmpty) lines.removeLast();
    return lines;
  }

  Future<Map<String, dynamic>> _piRead(Map<String, dynamic> args) async {
    final workspace = _workspaceOf(args);
    final path = _normalizeRel(_arg(args, 'path'));
    final lower = path.toLowerCase();
    String? mime;
    for (final e in _imageMimeTypes.entries) {
      if (lower.endsWith(e.key)) mime = e.value;
    }
    if (mime != null) {
      final entries = await _wsEntries(workspace);
      _WsEntry? entry;
      for (final e in entries) {
        if (e.path == path) entry = e;
      }
      if (entry == null || entry.isDirectory) {
        throw ProjectStoreException('File not found: $path');
      }
      return {
        'ok': true,
        'path': path,
        'workspace': workspace,
        'is_image': true,
        'mime_type': mime,
        'size_bytes': entry.sizeBytes,
        'note': 'Image file. Its pixels are not sent to the model in '
            'this version, so you cannot see it; only this metadata is '
            'available. Ask the user to describe it if needed.',
      };
    }
    if (_isBinaryPath(path)) {
      throw ProjectStoreException(
        'Binary file, cannot read as text: $path',
      );
    }
    final offset = _intArg(args, 'offset', 1, min: 1, max: 1 << 30);
    final limit =
        _intArg(args, 'limit', _piMaxReadLines, min: 1, max: _piMaxReadLines);
    final lines = _contentLines(await _wsRead(workspace, path));
    final total = lines.length;
    if (offset > total) {
      return {
        'ok': true,
        'path': path,
        'workspace': workspace,
        'content': '',
        'total_lines': total,
        'start_line': offset,
        'end_line': total,
        'truncated': false,
        'note': 'offset $offset is past the end of the file '
            '($total lines).',
      };
    }
    final buffer = StringBuffer();
    var endLine = offset - 1;
    final lastWanted = (offset + limit - 1).clamp(0, total);
    for (var lineNo = offset; lineNo <= lastWanted; lineNo++) {
      final rendered = '$lineNo: ${lines[lineNo - 1]}';
      if (buffer.isNotEmpty &&
          buffer.length + rendered.length + 1 > _piMaxReadChars) {
        break;
      }
      if (buffer.isNotEmpty) buffer.write('\n');
      buffer.write(rendered.length > _piMaxReadChars
          ? '${rendered.substring(0, _piMaxReadChars)}...(line truncated)'
          : rendered);
      endLine = lineNo;
    }
    final truncated = endLine < total;
    return {
      'ok': true,
      'path': path,
      'workspace': workspace,
      'content': buffer.toString(),
      'total_lines': total,
      'start_line': offset,
      'end_line': endLine,
      'truncated': truncated,
      if (truncated)
        'note': 'Truncated: showing lines $offset-$endLine of $total '
            '(cap $_piMaxReadLines lines / 100KB). Call read again with '
            'offset=${endLine + 1} to continue. Line numbers are not '
            'part of the file; strip them before using text in edit.',
    };
  }

  Future<Map<String, dynamic>> _piWrite(GeminiFunctionCall call) async {
    final workspace = _workspaceOf(call.args);
    final path = _normalizeRel(_arg(call.args, 'path'));
    final content = call.args['content'];
    if (content is! String) {
      throw ProjectStoreException('Missing required argument: content');
    }
    // Playground writes ask first (device storage); project writes keep
    // the existing no-approval behaviour.
    if ((workspace == 'playground' ||
            context.settings.boolExtra('diffPreview', fallback: false)) &&
        !await _approved(call)) {
      return _declined(call.name);
    }
    await _wsWrite(workspace, path, content);
    return {
      'ok': true,
      'path': path,
      'workspace': workspace,
      'bytes': utf8.encode(content).length,
    };
  }

  Future<Map<String, dynamic>> _piEdit(GeminiFunctionCall call) async {
    final workspace = _workspaceOf(call.args);
    final path = _normalizeRel(_arg(call.args, 'path'));
    final edits = <(String, String)>[];
    final rawEdits = call.args['edits'];
    if (rawEdits is List && rawEdits.isNotEmpty) {
      for (final raw in rawEdits) {
        if (raw is! Map) {
          throw ProjectStoreException(
            'Each edit must be an object {old_text, new_text}.',
          );
        }
        final oldText = raw['old_text'] ?? raw['oldText'];
        final newText = raw['new_text'] ?? raw['newText'];
        if (oldText is! String || oldText.isEmpty) {
          throw ProjectStoreException(
            'Each edit needs a non-empty old_text.',
          );
        }
        edits.add((oldText, newText is String ? newText : ''));
      }
    } else {
      final oldText = call.args['old_text'] ?? call.args['oldText'];
      final newText = call.args['new_text'] ?? call.args['newText'];
      if (oldText is! String || oldText.isEmpty) {
        throw ProjectStoreException(
          'Missing required argument: edits (or old_text/new_text).',
        );
      }
      edits.add((oldText, newText is String ? newText : ''));
    }
    if (workspace == 'playground' && !await _approved(call)) {
      return _declined(call.name);
    }
    final content = await _wsRead(workspace, path);

    // Validate every edit against the ORIGINAL content: each old_text
    // must occur exactly once, and the matched ranges must not overlap.
    final ranges = <(int, int, int)>[]; // (start, end, edit index)
    for (var i = 0; i < edits.length; i++) {
      final oldText = edits[i].$1;
      var count = 0;
      var firstIndex = -1;
      var from = 0;
      while (true) {
        final index = content.indexOf(oldText, from);
        if (index < 0) break;
        if (firstIndex < 0) firstIndex = index;
        count++;
        from = index + 1; // count overlapping occurrences too
      }
      if (count == 0) {
        throw ProjectStoreException(
          'Edit ${i + 1}: old_text not found in $path. Read the file '
          'first and copy the exact text (without line numbers).',
        );
      }
      if (count > 1) {
        throw ProjectStoreException(
          'Edit ${i + 1}: old_text matches $count places in $path; it '
          'must be unique. Include more surrounding context.',
        );
      }
      ranges.add((firstIndex, firstIndex + oldText.length, i));
    }
    final sorted = [...ranges]..sort((a, b) => a.$1.compareTo(b.$1));
    for (var i = 1; i < sorted.length; i++) {
      if (sorted[i].$1 < sorted[i - 1].$2) {
        throw ProjectStoreException(
          'Edits ${sorted[i - 1].$3 + 1} and ${sorted[i].$3 + 1} overlap '
          'in $path. Merge them into one edit.',
        );
      }
    }
    var updated = content;
    for (final range in sorted.reversed) {
      updated = updated.replaceRange(range.$1, range.$2, edits[range.$3].$2);
    }
    await _wsWrite(workspace, path, updated);

    // Unified-diff-ish summary, capped.
    var linesAdded = 0;
    var linesRemoved = 0;
    final diff = StringBuffer();
    var diffLines = 0;
    const maxDiffLines = 40;
    for (var i = 0; i < edits.length; i++) {
      final oldLines = _contentLines(edits[i].$1);
      final newLines = _contentLines(edits[i].$2);
      linesRemoved += oldLines.length;
      linesAdded += newLines.length;
      if (diffLines >= maxDiffLines) continue;
      diff.writeln('@@ edit ${i + 1} @@');
      diffLines++;
      for (final line in oldLines) {
        if (diffLines >= maxDiffLines) break;
        diff.writeln('- ${_truncate(line, 200)}');
        diffLines++;
      }
      for (final line in newLines) {
        if (diffLines >= maxDiffLines) break;
        diff.writeln('+ ${_truncate(line, 200)}');
        diffLines++;
      }
    }
    return {
      'ok': true,
      'path': path,
      'workspace': workspace,
      'edits_applied': edits.length,
      'lines_added': linesAdded,
      'lines_removed': linesRemoved,
      'changed_lines': linesAdded + linesRemoved,
      'diff': diff.toString().trimRight(),
      if (diffLines >= maxDiffLines) 'diff_truncated': true,
    };
  }

  /// One directory level: names sorted alphabetically, folders with a
  /// trailing `/`. Throws when [dirPath] is a file or does not exist.
  Future<List<String>> _lsEntries(String workspace, String dirPath) async {
    if (workspace == 'project') {
      final base = await context.store.projectDir(context.project.id);
      final dir =
          dirPath.isEmpty ? base : Directory('${base.path}/$dirPath');
      if (await File(dir.path).exists()) {
        throw ProjectStoreException(
          'Not a directory: $dirPath (use read for files).',
        );
      }
      if (!await dir.exists()) {
        if (dirPath.isEmpty) return const [];
        throw ProjectStoreException('Directory not found: $dirPath');
      }
      final names = <String>[];
      await for (final entity in dir.list(followLinks: false)) {
        final name = entity.path.split('/').last;
        names.add(entity is Directory ? '$name/' : name);
      }
      names.sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
      return names;
    }
    final entries = await _wsEntries(workspace);
    final prefix = dirPath.isEmpty ? '' : '$dirPath/';
    final children = <String, bool>{};
    var dirExists = dirPath.isEmpty;
    for (final entry in entries) {
      if (entry.path == dirPath) {
        if (!entry.isDirectory) {
          throw ProjectStoreException(
            'Not a directory: $dirPath (use read for files).',
          );
        }
        dirExists = true;
        continue;
      }
      if (!entry.path.startsWith(prefix)) continue;
      dirExists = true;
      final rest = entry.path.substring(prefix.length);
      final slash = rest.indexOf('/');
      if (slash >= 0) {
        children[rest.substring(0, slash)] = true;
      } else {
        children[rest] = entry.isDirectory;
      }
    }
    if (!dirExists) {
      throw ProjectStoreException('Directory not found: $dirPath');
    }
    final names = children.entries
        .map((e) => e.value ? '${e.key}/' : e.key)
        .toList()
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    return names;
  }

  Future<Map<String, dynamic>> _piLs(Map<String, dynamic> args) async {
    final workspace = _workspaceOf(args);
    final rawPath = args['path'] as String? ?? '';
    final dirPath = _normalizeRel(rawPath, allowRoot: true);
    final limit = _intArg(args, 'limit', 500, min: 1, max: 500);
    final names = await _lsEntries(workspace, dirPath);
    return {
      'ok': true,
      'path': dirPath.isEmpty ? '.' : dirPath,
      'workspace': workspace,
      'entries': names.take(limit).toList(),
      'count': names.length > limit ? limit : names.length,
      'truncated': names.length > limit,
    };
  }

  /// Glob (`**`, `*`, `?`, `{a,b}`) to an anchored RegExp.
  static RegExp _globRegex(String pattern, {bool caseSensitive = true}) {
    return RegExp('^${_globFragment(pattern)}\$',
        caseSensitive: caseSensitive);
  }

  static String _globFragment(String pattern) {
    final out = StringBuffer();
    var i = 0;
    while (i < pattern.length) {
      final ch = pattern[i];
      if (ch == '*') {
        if (pattern.startsWith('**/', i)) {
          out.write('(?:.*/)?');
          i += 3;
        } else if (pattern.startsWith('**', i)) {
          out.write('.*');
          i += 2;
        } else {
          out.write('[^/]*');
          i++;
        }
      } else if (ch == '?') {
        out.write('[^/]');
        i++;
      } else if (ch == '{') {
        final close = pattern.indexOf('}', i);
        if (close < 0) {
          out.write(r'\{');
          i++;
        } else {
          final options = pattern.substring(i + 1, close).split(',');
          out.write('(?:${options.map(_globFragment).join('|')})');
          i = close + 1;
        }
      } else {
        out.write(RegExp.escape(ch));
        i++;
      }
    }
    return out.toString();
  }

  /// A pattern without `/` matches the basename anywhere; with `/` it
  /// matches the whole workspace-relative path.
  static bool _globMatches(RegExp regex, String pattern, String path) {
    if (pattern.contains('/')) return regex.hasMatch(path);
    return regex.hasMatch(path.split('/').last);
  }

  Future<List<String>> _findPaths(
    String workspace,
    String pattern,
    String scope, {
    required int limit,
    bool caseSensitive = true,
  }) async {
    var cleanPattern = pattern.trim().replaceAll(r'\', '/');
    if (cleanPattern.startsWith('/')) {
      cleanPattern = cleanPattern.replaceFirst(RegExp(r'^/+'), '');
    }
    if (cleanPattern.isEmpty) {
      throw ProjectStoreException('find pattern must not be empty.');
    }
    final regex = _globRegex(cleanPattern, caseSensitive: caseSensitive);
    final paths = _allPaths(await _wsEntries(workspace));
    final matches = <String>[];
    for (final entry in paths.entries) {
      final path = entry.key;
      if (scope.isNotEmpty &&
          path != scope &&
          !path.startsWith('$scope/')) {
        continue;
      }
      final relative = scope.isEmpty || path == scope
          ? path
          : path.substring(scope.length + 1);
      if (_globMatches(regex, cleanPattern, path) ||
          (scope.isNotEmpty &&
              _globMatches(regex, cleanPattern, relative))) {
        matches.add(entry.value ? '$path/' : path);
      }
    }
    matches.sort();
    return matches.take(limit).toList();
  }

  Future<Map<String, dynamic>> _piFind(Map<String, dynamic> args) async {
    final workspace = _workspaceOf(args);
    final pattern = _arg(args, 'pattern');
    final scope =
        _normalizeRel(args['path'] as String? ?? '', allowRoot: true);
    final limit = _intArg(args, 'limit', 500, min: 1, max: 1000);
    final matches =
        await _findPaths(workspace, pattern, scope, limit: limit + 1);
    return {
      'ok': true,
      'pattern': pattern,
      'workspace': workspace,
      'matches': matches.take(limit).toList(),
      'count': matches.length > limit ? limit : matches.length,
      'truncated': matches.length > limit,
    };
  }

  Future<({List<Map<String, dynamic>> hits, bool truncated, String? note})>
      _grepCore(
    String workspace,
    String pattern, {
    required String scope,
    String? glob,
    required int limit,
    required int contextLines,
    required bool literal,
    required bool caseSensitive,
  }) async {
    RegExp regex;
    String? note;
    if (literal) {
      regex = RegExp(RegExp.escape(pattern), caseSensitive: caseSensitive);
    } else {
      try {
        regex = RegExp(pattern, caseSensitive: caseSensitive);
      } on FormatException {
        regex =
            RegExp(RegExp.escape(pattern), caseSensitive: caseSensitive);
        note = 'Pattern is not a valid regex; searched literally instead.';
      }
    }
    final globRegex =
        (glob == null || glob.trim().isEmpty) ? null : _globRegex(glob.trim());
    final entries = await _wsEntries(workspace);
    final scopeIsFile =
        entries.any((e) => e.path == scope && !e.isDirectory);
    final hits = <Map<String, dynamic>>[];
    var truncated = false;
    for (final entry in entries) {
      if (hits.length >= limit) {
        truncated = true;
        break;
      }
      if (entry.isDirectory || entry.sizeBytes > 512 * 1024) continue;
      if (_isBinaryPath(entry.path)) continue;
      if (scope.isNotEmpty) {
        final inScope = scopeIsFile
            ? entry.path == scope
            : entry.path.startsWith('$scope/');
        if (!inScope) continue;
      }
      if (globRegex != null &&
          !_globMatches(globRegex, glob!.trim(), entry.path)) {
        continue;
      }
      final String content;
      try {
        content = await _wsRead(workspace, entry.path);
      } catch (_) {
        continue; // unreadable / non-UTF-8 file: skip, not fatal
      }
      final lines = content.split('\n');
      for (var i = 0; i < lines.length; i++) {
        if (!regex.hasMatch(lines[i])) continue;
        if (hits.length >= limit) {
          truncated = true;
          break;
        }
        hits.add({
          'path': entry.path,
          'line': i + 1,
          'text': _truncate(lines[i].trim(), 300),
          if (contextLines > 0) ...{
            'context_before': [
              for (var j = (i - contextLines).clamp(0, i); j < i; j++)
                _truncate(lines[j], 300),
            ],
            'context_after': [
              for (var j = i + 1;
                  j <= (i + contextLines).clamp(0, lines.length - 1);
                  j++)
                _truncate(lines[j], 300),
            ],
          },
        });
      }
    }
    return (hits: hits, truncated: truncated, note: note);
  }

  Future<Map<String, dynamic>> _piGrep(Map<String, dynamic> args) async {
    final workspace = _workspaceOf(args);
    final pattern = _arg(args, 'pattern');
    final scope =
        _normalizeRel(args['path'] as String? ?? '', allowRoot: true);
    final limit = _intArg(args, 'limit', 100, min: 1, max: 500);
    final contextLines = _intArg(args, 'context', 0, min: 0, max: 10);
    final result = await _grepCore(
      workspace,
      pattern,
      scope: scope,
      glob: args['glob'] as String?,
      limit: limit,
      contextLines: contextLines,
      literal: args['literal'] == true,
      caseSensitive: true,
    );
    return {
      'ok': true,
      'pattern': pattern,
      'workspace': workspace,
      'hits': result.hits,
      'count': result.hits.length,
      'truncated': result.truncated,
      if (result.note != null) 'note': result.note,
    };
  }

  // ------------------------------------------------------------------ bash
  //
  // Built-in safe command interpreter. Supported: pwd, ls, cat, echo,
  // date, find, grep, head, tail, wc, mkdir, cp, mv, rm (project only),
  // clear, help. No pipes/redirection/chaining/variables, no real
  // binaries: gradle/npm/git/python/... fail with an honest pointer to
  // github_push + build_apk (GitHub Actions). Never fake success.

  static const String _bashHelp =
      'Built-in commands (no real shell on this phone):\n'
      '  pwd                       workspace root\n'
      '  ls [path]                 list one directory level\n'
      '  cat <path>                print a text file (2000-line cap)\n'
      '  echo <text...>            print text\n'
      '  date                      current date/time\n'
      '  find <glob> [path]        find paths by glob, e.g. find "**/*.kt"\n'
      '  grep [-i] [-F] <pattern> [path]\n'
      '  head|tail [-n N] <path>\n'
      '  wc [-l|-w|-c] <path>\n'
      '  mkdir [-p] <path>         create a folder (asks first)\n'
      '  cp <src> <dst>            copy a text file (asks first)\n'
      '  mv <src> <dst>            move a text file (asks first)\n'
      '  rm <path>                 delete a project file (asks first)\n'
      '  clear, help\n'
      'No pipes, redirection, chaining or variables. Builds/runs go '
      'through github_push + build_apk (GitHub Actions).';

  Future<Map<String, dynamic>> _piBash(GeminiFunctionCall call) async {
    final workspace = _workspaceOf(call.args);
    final command = (call.args['command'] as String? ?? '').trim();
    Map<String, dynamic> fail(String error, {int exitCode = 1}) => {
          'ok': false,
          'command': command,
          'workspace': workspace,
          'exit_code': exitCode,
          'output': '',
          'error': _truncate(error, _maxErrorChars),
        };
    if (command.isEmpty) return fail('bash: empty command.');
    final timeout = call.args['timeout'];
    if (timeout != null && (timeout is! num || timeout <= 0)) {
      return fail('bash: timeout must be a positive number of seconds.');
    }
    try {
      final operator = _unsupportedOperator(command);
      if (operator != null) {
        return fail(
          'bash: "$operator" is not supported. This is a built-in '
          'command interpreter, not a real shell: one simple command '
          'per call, no pipes/redirection/chaining/variables. Run '
          'separate bash calls, or use the read/grep/find tools.',
        );
      }
      final tokens = _shellTokens(command);
      if (tokens.isEmpty) return fail('bash: empty command.');
      final name = tokens.first.split('/').last.toLowerCase();
      final rest = tokens.sublist(1);
      const writeCommands = {'mkdir', 'cp', 'mv', 'rm'};
      if (writeCommands.contains(name) && !await _approved(call)) {
        return {..._declined(call.name), 'exit_code': 1, 'output': ''};
      }
      final (output, exitCode) = await _bashRun(workspace, name, rest);
      return {
        'ok': true,
        'command': command,
        'workspace': workspace,
        'exit_code': exitCode,
        'output': _truncate(output, _piMaxReadChars),
        if (output.length > _piMaxReadChars) 'truncated': true,
      };
    } on _BashError catch (e) {
      return fail(e.message);
    } catch (e) {
      return fail('bash: $e');
    }
  }

  /// First unsupported shell operator outside quotes, or null.
  static String? _unsupportedOperator(String command) {
    String? quote;
    for (var i = 0; i < command.length; i++) {
      final ch = command[i];
      if (quote == "'") {
        if (ch == "'") quote = null;
        continue;
      }
      if (quote == '"') {
        if (ch == r'\') i++;
        if (ch == '"') quote = null;
        continue;
      }
      if (ch == "'" || ch == '"') {
        quote = ch;
      } else if (ch == '\n') {
        return 'newline (one command per call)';
      } else if (ch == '|' || ch == ';' || ch == '>' || ch == '<' ||
          ch == '`' || ch == '&') {
        return ch;
      } else if (ch == r'$' && i + 1 < command.length) {
        final next = command[i + 1];
        if (RegExp(r'[A-Za-z_{(@#?!*0-9-]').hasMatch(next)) {
          return 'variable expansion';
        }
      }
    }
    return null;
  }

  /// Shell-like tokenizing: single quotes literal, double quotes allow
  /// \" and \\, backslash escapes outside quotes.
  static List<String> _shellTokens(String command) {
    final tokens = <String>[];
    final current = StringBuffer();
    var hasToken = false;
    String? quote;
    for (var i = 0; i < command.length; i++) {
      final ch = command[i];
      if (quote == "'") {
        if (ch == "'") {
          quote = null;
        } else {
          current.write(ch);
        }
        continue;
      }
      if (quote == '"') {
        if (ch == '"') {
          quote = null;
        } else if (ch == r'\' &&
            i + 1 < command.length &&
            (command[i + 1] == '"' || command[i + 1] == r'\')) {
          current.write(command[++i]);
        } else {
          current.write(ch);
        }
        continue;
      }
      if (ch == "'" || ch == '"') {
        quote = ch;
        hasToken = true;
      } else if (ch == r'\' && i + 1 < command.length) {
        current.write(command[++i]);
        hasToken = true;
      } else if (ch == ' ' || ch == '\t') {
        if (hasToken) {
          tokens.add(current.toString());
          current.clear();
          hasToken = false;
        }
      } else {
        current.write(ch);
        hasToken = true;
      }
    }
    if (quote != null) {
      throw _BashError('unterminated quote in command.');
    }
    if (hasToken) tokens.add(current.toString());
    return tokens;
  }

  /// Splits args into (flags, positionals). Flags are single letters from
  /// `-abc` groups; unknown flags are an error, never silently ignored.
  (Set<String>, List<String>) _bashArgs(
    String name,
    List<String> args,
    String allowedFlags,
  ) {
    final flags = <String>{};
    final positional = <String>[];
    var noMoreFlags = false;
    for (final arg in args) {
      if (!noMoreFlags && arg == '--') {
        noMoreFlags = true;
      } else if (!noMoreFlags &&
          arg.length > 1 &&
          arg.startsWith('-') &&
          !RegExp(r'^-\d+$').hasMatch(arg)) {
        for (final flag in arg.substring(1).split('')) {
          if (!allowedFlags.contains(flag)) {
            throw _BashError('$name: unsupported flag -$flag.');
          }
          flags.add(flag);
        }
      } else {
        positional.add(arg);
      }
    }
    return (flags, positional);
  }

  String _bashPath(String name, List<String> positional, int index) {
    if (index >= positional.length) {
      throw _BashError('$name: missing path argument.');
    }
    return _normalizeRel(positional[index]);
  }

  Future<String> _bashReadText(
    String workspace,
    String name,
    String path,
  ) async {
    if (_isBinaryPath(path)) {
      throw _BashError('$name: $path is a binary file.');
    }
    return _wsRead(workspace, path);
  }

  /// Runs one built-in; returns (output, exitCode). Throws [_BashError]
  /// for failures. Exit code 1 with empty output = grep found nothing.
  Future<(String, int)> _bashRun(
    String workspace,
    String name,
    List<String> args,
  ) async {
    switch (name) {
      case 'pwd':
        return ('/$workspace', 0);
      case 'clear':
        return ('', 0);
      case 'help':
      case '--help':
        return (_bashHelp, 0);
      case 'date':
        return (DateTime.now().toIso8601String(), 0);
      case 'echo':
        final parts = [...args];
        if (parts.isNotEmpty && parts.first == '-n') parts.removeAt(0);
        return (parts.join(' '), 0);
      case 'ls':
        final (flags, positional) = _bashArgs(name, args, 'lah');
        if (positional.length > 1) {
          throw _BashError('ls: one path at a time.');
        }
        final dirPath = positional.isEmpty
            ? ''
            : _normalizeRel(positional.first, allowRoot: true);
        final names = await _lsEntries(workspace, dirPath);
        if (!flags.contains('l')) {
          return (names.take(500).join('\n'), 0);
        }
        final sizes = {
          for (final e in await _wsEntries(workspace)) e.path: e.sizeBytes,
        };
        final lines = names.take(500).map((entry) {
          final isDir = entry.endsWith('/');
          final bare = isDir ? entry.substring(0, entry.length - 1) : entry;
          final full = dirPath.isEmpty ? bare : '$dirPath/$bare';
          return '${isDir ? 'd' : '-'} ${isDir ? '-' : (sizes[full] ?? 0)} $entry';
        });
        return (lines.join('\n'), 0);
      case 'cat':
        final (flags, positional) = _bashArgs(name, args, 'n');
        final path = _bashPath(name, positional, 0);
        final lines =
            _contentLines(await _bashReadText(workspace, name, path));
        final shownLines = lines.take(_piMaxReadLines).toList();
        final shown = flags.contains('n')
            ? [
                for (var i = 0; i < shownLines.length; i++)
                  '${i + 1}: ${shownLines[i]}',
              ].join('\n')
            : shownLines.join('\n');
        return (
          lines.length > _piMaxReadLines
              ? '$shown\n[truncated: ${lines.length} lines total, '
                  'showing first $_piMaxReadLines]'
              : shown,
          0,
        );
      case 'head':
      case 'tail':
        var count = 10;
        final rest = <String>[];
        for (var i = 0; i < args.length; i++) {
          final arg = args[i];
          if (arg == '-n' && i + 1 < args.length) {
            count = int.tryParse(args[++i]) ??
                (throw _BashError('$name: -n needs a number.'));
          } else if (RegExp(r'^-\d+$').hasMatch(arg)) {
            count = int.parse(arg.substring(1));
          } else if (arg.startsWith('-n') && arg.length > 2) {
            count = int.tryParse(arg.substring(2)) ??
                (throw _BashError('$name: -n needs a number.'));
          } else {
            rest.add(arg);
          }
        }
        if (count < 0) throw _BashError('$name: count must not be negative.');
        if (rest.any((a) => a.startsWith('-'))) {
          throw _BashError('$name: unsupported flag. Use -n N.');
        }
        final path = _bashPath(name, rest, 0);
        final lines =
            _contentLines(await _bashReadText(workspace, name, path));
        final slice = name == 'head'
            ? lines.take(count)
            : lines.skip((lines.length - count).clamp(0, lines.length));
        return (slice.join('\n'), 0);
      case 'wc':
        final (flags, positional) = _bashArgs(name, args, 'lwc');
        final path = _bashPath(name, positional, 0);
        final content = await _bashReadText(workspace, name, path);
        final counts = <String, int>{
          'l': _contentLines(content).length,
          'w': content.trim().isEmpty
              ? 0
              : content.trim().split(RegExp(r'\s+')).length,
          'c': utf8.encode(content).length,
        };
        final selected =
            flags.isEmpty ? const ['l', 'w', 'c'] : flags.toList()..sort();
        // Keep the classic l/w/c order regardless of flag order.
        final ordered = ['l', 'w', 'c'].where(selected.contains);
        return ('${ordered.map((f) => counts[f]).join(' ')} $path', 0);
      case 'find':
        String? namePattern;
        var caseSensitive = true;
        final positional = <String>[];
        for (var i = 0; i < args.length; i++) {
          if ((args[i] == '-name' || args[i] == '-iname') &&
              i + 1 < args.length) {
            caseSensitive = args[i] == '-name';
            namePattern = args[++i];
          } else if (args[i].startsWith('-')) {
            throw _BashError('find: unsupported option ${args[i]}. '
                'Use: find <glob> [path] or find [path] -name <glob>.');
          } else {
            positional.add(args[i]);
          }
        }
        final String pattern;
        var scope = '';
        if (namePattern != null) {
          pattern = namePattern;
          if (positional.isNotEmpty) {
            scope = _normalizeRel(positional.first, allowRoot: true);
          }
        } else if (positional.isEmpty) {
          throw _BashError('find: missing glob pattern, '
              'e.g. find "**/*.kt".');
        } else if (positional.first.contains('*') ||
            positional.first.contains('?')) {
          pattern = positional.first;
          if (positional.length > 1) {
            scope = _normalizeRel(positional[1], allowRoot: true);
          }
        } else {
          // `find <dir>` lists everything under it; `find <name>` is a
          // basename glob. Tell them apart by whether the dir exists.
          final candidate =
              _normalizeRel(positional.first, allowRoot: true);
          var isDir = candidate.isEmpty;
          if (!isDir) {
            try {
              await _lsEntries(workspace, candidate);
              isDir = true;
            } catch (_) {
              isDir = false;
            }
          }
          if (isDir) {
            scope = candidate;
            pattern = '**';
          } else {
            pattern = positional.first;
            if (positional.length > 1) {
              scope = _normalizeRel(positional[1], allowRoot: true);
            }
          }
        }
        final matches = await _findPaths(
          workspace,
          pattern,
          scope,
          limit: 500,
          caseSensitive: caseSensitive,
        );
        return (
          matches.map((m) => m.endsWith('/') ? m.substring(0, m.length - 1) : m).join('\n'),
          0,
        );
      case 'grep':
        final (flags, positional) = _bashArgs(name, args, 'inrRF');
        if (positional.isEmpty) {
          throw _BashError('grep: missing pattern.');
        }
        final scope = positional.length > 1
            ? _normalizeRel(positional[1], allowRoot: true)
            : '';
        final result = await _grepCore(
          workspace,
          positional.first,
          scope: scope,
          limit: 100,
          contextLines: 0,
          literal: flags.contains('F'),
          caseSensitive: !flags.contains('i'),
        );
        if (result.hits.isEmpty) return ('', 1);
        final lines = result.hits
            .map((h) => '${h['path']}:${h['line']}:${h['text']}')
            .join('\n');
        return (
          result.note == null ? lines : '${result.note}\n$lines',
          0,
        );
      case 'mkdir':
        final (_, positional) = _bashArgs(name, args, 'p');
        final path = _bashPath(name, positional, 0);
        if (workspace == 'project') {
          final base = await context.store.projectDir(context.project.id);
          await Directory('${base.path}/$path').create(recursive: true);
          return ('Created directory $path', 0);
        }
        final paths = _allPaths(await _wsEntries(workspace));
        if (paths[path] == true) {
          return ('Directory already exists: $path', 0);
        }
        if (paths[path] == false) {
          throw _BashError('mkdir: $path exists and is a file.');
        }
        await _wsWrite(workspace, '$path/.gitkeep', '');
        return (
          'Created directory $path (kept via $path/.gitkeep; the '
              'Playground storage API has no empty-folder create)',
          0,
        );
      case 'cp':
      case 'mv':
        final (_, positional) = _bashArgs(name, args, 'rf');
        final src = _bashPath(name, positional, 0);
        if (positional.length < 2) {
          throw _BashError('$name: missing destination path.');
        }
        var dst = _normalizeRel(positional[1]);
        if (positional[1].endsWith('/')) {
          dst = '$dst/${src.split('/').last}';
        }
        final content = await _bashReadText(workspace, name, src);
        await _wsWrite(workspace, dst, content);
        if (name == 'cp') return ('Copied $src to $dst', 0);
        if (workspace == 'project') {
          await context.store.deleteFile(context.project.id, src);
          return ('Moved $src to $dst', 0);
        }
        return (
          'Copied $src to $dst. The source was NOT deleted: the '
              'Playground storage API has no delete, so remove $src '
              'yourself if needed.',
          0,
        );
      case 'rm':
        final (_, positional) = _bashArgs(name, args, 'rf');
        final path = _bashPath(name, positional, 0);
        if (workspace == 'playground') {
          throw _BashError(
            'rm: cannot delete in the Playground workspace (the storage '
            'API has no delete). Delete $path in your file manager, or '
            'use workspace "project" for project files.',
          );
        }
        final base = await context.store.projectDir(context.project.id);
        if (await Directory('${base.path}/$path').exists()) {
          throw _BashError(
            'rm: $path is a directory; only files can be removed.',
          );
        }
        await context.store.deleteFile(context.project.id, path);
        return ('Removed $path', 0);
      case 'cd':
        throw _BashError(
          'cd is not supported: each bash call starts at the workspace '
          'root (/$workspace). Pass paths relative to the root, or set '
          'the workspace argument.',
        );
      default:
        throw _BashError(
          '$name: not available in the built-in bash. Use '
          'run_linux_command for a real Ubuntu shell (when Linux is '
          'installed in Settings), or github_push + build_apk '
          '(GitHub Actions) for APK builds. Type "help" for the '
          'built-in commands.',
        );
    }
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

  // ------------------------------------------------------ v1.2 capabilities

  Future<Map<String, dynamic>> _webSearch(Map<String, dynamic> args) async {
    if (!context.settings.boolExtra('capWebSearch', fallback: true)) {
      return {'ok': false, 'error': 'Web Search is off in Settings > Capability.'};
    }
    final results = await webSearch(_arg(args, 'query'),
        limit: _intArg(args, 'limit', 8, min: 1, max: 15));
    return {'ok': true, 'results': results.map((r) => r.toJson()).toList()};
  }

  Future<Map<String, dynamic>> _fetchWebsite(Map<String, dynamic> args) async {
    if (!context.settings.boolExtra('capWebsite', fallback: true)) {
      return {'ok': false, 'error': 'Website fetch is off in Settings > Capability.'};
    }
    final r = await fetchWebsite(_arg(args, 'url'));
    return {'ok': true, ...r};
  }

  Future<Map<String, dynamic>> _pluginList() async {
    final installed = await PluginStore().list();
    return {
      'ok': true,
      'installed': installed.map((p) => p.toJson()).toList(),
      'market_note': 'DSH market plugins need the DSH runtime host; Lite '
          'lists them in Settings > Capability with compatibility verdicts.',
    };
  }

  Future<Map<String, dynamic>> _pluginInstall(Map<String, dynamic> args) async {
    if (!context.settings.boolExtra('capPlugins', fallback: true)) {
      return {'ok': false, 'error': 'Plugins are off in Settings > Capability.'};
    }
    final plugin = await PluginStore().install(_arg(args, 'source'));
    return {'ok': true, 'plugin': plugin.toJson()};
  }

  Future<Map<String, dynamic>> _phoneControl(GeminiFunctionCall call) async {
    if (!context.settings.boolExtra('phoneControl', fallback: false)) {
      return {'ok': false, 'error': 'Phone control is off. Ask the user to '
          'enable it in Settings > Permission (Shizuku or Accessibility).'};
    }
    final action = _arg(call.args, 'action');
    const sensitive = {'tap', 'swipe', 'type', 'key', 'open_app', 'shell'};
    if (sensitive.contains(action) && !await _approved(call)) {
      return _declined(call.name);
    }
    final r = await PhoneControl.act(
      action,
      call.args,
      // Two selectable modes: Basic (Accessibility only) vs
      // ADB/Shizuku (Shizuku shell first, Accessibility fallback).
      allowShizuku: context.settings.stringExtra('phoneMode', fallback: 'adb') != 'basic' &&
          context.settings.boolExtra('phoneShizuku', fallback: true),
      allowAccessibility:
          context.settings.boolExtra('phoneAccessibility', fallback: true),
    );
    final out = Map<String, dynamic>.from(r);
    if (out['output'] is String) {
      out['output'] = _truncate(out['output'] as String, 20000);
    }
    return {'ok': true, ...out};
  }

  Future<Map<String, dynamic>> _zipExport(Map<String, dynamic> args) async {
    final workspace = _workspaceOf(args);
    final entries = await _wsEntries(workspace);
    final archive = Archive();
    var count = 0;
    for (final entry in entries) {
      if (entry.isDirectory || _isBinaryPath(entry.path)) continue;
      try {
        final content = await _wsRead(workspace, entry.path);
        final bytes = utf8.encode(content);
        archive.addFile(ArchiveFile(entry.path, bytes.length, bytes));
        count++;
      } catch (_) {}
    }
    if (count == 0) return {'ok': false, 'error': 'No text files to zip.'};
    final zip = ZipEncoder().encode(archive);
    final name = '${ProjectStore.slugify(context.project.name)}-$workspace.zip';
    final saved = await NativeLite.saveToDownloads(name, zip, 'application/zip');
    return {'ok': true, 'files': count, 'zip': name, 'saved': saved};
  }

  /// Zip bytes from an attachment (by name, or the only attached zip)
  /// or from a workspace file.
  Future<(List<int>, String)> _zipBytes(
      Map<String, dynamic> args, String workspace) async {
    final attachmentName = (args['attachment'] as String?)?.trim() ?? '';
    final path = (args['path'] as String?)?.trim() ?? '';
    if (attachmentName.isNotEmpty || path.isEmpty) {
      final zips = context.attachments.where((a) {
        final name = '${a['name'] ?? ''}'.toLowerCase();
        final mime = '${a['mime'] ?? ''}'.toLowerCase();
        return name.endsWith('.zip') || mime.contains('zip');
      }).toList();
      Map<String, dynamic>? match;
      for (final a in zips) {
        if ('${a['name'] ?? ''}' == attachmentName) match = a;
      }
      match ??= zips.length == 1 ? zips.first : null;
      if (match == null) {
        throw ProjectStoreException(
          zips.isEmpty
              ? 'No zip attached to this message. Ask the user to attach '
                  'the .zip file, or pass path for a workspace zip.'
              : 'Attached zips: ${zips.map((a) => a['name']).join(', ')}. '
                  'Pass attachment with the exact name.',
        );
      }
      final localPath = match['path'] as String?;
      if (localPath != null && localPath.isNotEmpty) {
        final file = File(localPath);
        if (await file.exists()) {
          return (await file.readAsBytes(), '${match['name']}');
        }
      }
      final uri = match['uri'] as String?;
      if (uri != null && uri.isNotEmpty) {
        final copied =
            await NativeLite.copyUriToCache(uri, '${match['name'] ?? 'file.zip'}');
        if (copied != null) {
          return (await File(copied).readAsBytes(), '${match['name']}');
        }
      }
      throw ProjectStoreException(
          'Attached zip ${match['name']} could not be opened.');
    }
    final clean = _normalizeRel(path);
    final bytes = workspace == 'playground'
        ? await context.playground.readFileBytes(_playgroundUri(), clean)
        : await context.store.readFileBytes(context.project.id, clean);
    return (bytes, clean);
  }

  Future<Map<String, dynamic>> _zipList(Map<String, dynamic> args) async {
    final workspace = _workspaceOf(args);
    final (bytes, source) = await _zipBytes(args, workspace);
    final entries = decodeZip(bytes, withContent: false);
    var total = 0;
    for (final e in entries) {
      if (!e.isDirectory) total += e.sizeBytes;
    }
    return {
      'ok': true,
      'source': source,
      'count': entries.length,
      'total_uncompressed_bytes': total,
      'entries': entries
          .take(500)
          .map((e) => {
                'path': e.path,
                'size_bytes': e.sizeBytes,
                'is_directory': e.isDirectory,
                if (e.unsafe) 'unsafe': true,
              })
          .toList(),
      if (entries.length > 500)
        'note': 'Showing first 500 of ${entries.length} entries.',
    };
  }

  Future<Map<String, dynamic>> _zipExtract(Map<String, dynamic> args) async {
    final workspace = _workspaceOf(args);
    final (bytes, source) = await _zipBytes(args, workspace);
    final entries = decodeZip(bytes);
    final overwrite = args['overwrite'] == true;
    final stripRoot = args['strip_common_root'] == true
        ? commonRootFolder(entries)
        : null;
    final destRaw = (args['dest'] as String?)?.trim() ?? '';
    final dest = destRaw.isEmpty
        ? ''
        : _normalizeRel(destRaw, allowRoot: true);
    final existing = {
      for (final e in await _wsEntries(workspace))
        if (!e.isDirectory) e.path,
    };
    var extracted = 0;
    var overwritten = 0;
    final skipped = <String>[];
    final unsafe = <String>[];
    for (final entry in entries) {
      if (entry.unsafe) {
        unsafe.add(entry.path);
        continue;
      }
      if (entry.isDirectory) continue;
      var rel = entry.path;
      if (stripRoot != null && rel.startsWith('$stripRoot/')) {
        rel = rel.substring(stripRoot.length + 1);
      }
      final target = dest.isEmpty ? rel : '$dest/$rel';
      if (existing.contains(target) && !overwrite) {
        skipped.add(target);
        continue;
      }
      if (workspace == 'playground') {
        await context.playground
            .writeFileBytes(_playgroundUri(), target, entry.bytes!);
      } else {
        await context.store
            .writeFileBytes(context.project.id, target, entry.bytes!);
      }
      if (existing.contains(target)) {
        overwritten++;
      } else {
        extracted++;
      }
      existing.add(target);
      if ((extracted + overwritten) % 100 == 0) {
        context.onProgress
            ?.call('Extracting… ${extracted + overwritten} files');
      }
    }
    return {
      'ok': true,
      'source': source,
      'workspace': workspace,
      'dest': dest.isEmpty ? '(root)' : dest,
      'extracted': extracted,
      'overwritten': overwritten,
      'skipped_existing': skipped.length,
      if (skipped.isNotEmpty) 'skipped_sample': skipped.take(20).toList(),
      'skipped_unsafe': unsafe.length,
      if (unsafe.isNotEmpty) 'unsafe_sample': unsafe.take(20).toList(),
      if (!overwrite && skipped.isNotEmpty)
        'note': 'Existing files were skipped. Re-run with overwrite=true '
            'to replace them.',
    };
  }

  Future<Map<String, dynamic>> _undoLast() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('lite.undo_v12');
    if (raw == null) return {'ok': false, 'error': 'Nothing to undo.'};
    final data = jsonDecode(raw) as Map<String, dynamic>;
    final workspace = data['workspace'] as String? ?? 'project';
    final path = data['path'] as String? ?? '';
    final previous = data['previous'] as String?;
    if (previous == null) {
      return {'ok': false, 'error': '$path was newly created; undo would '
          'need delete, which is not automatic. Delete it manually if wanted.'};
    }
    if (workspace == 'playground') {
      await context.playground.writeFile(_playgroundUri(), path, previous);
    } else {
      await context.store.writeFile(context.project.id, path, previous);
    }
    await prefs.remove('lite.undo_v12');
    return {'ok': true, 'path': path, 'workspace': workspace, 'restored': true};
  }
}
