import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import '../agent_loop.dart';
import '../gemini_client.dart';
import '../github_client.dart';
import '../lite_settings.dart';
import '../playground_store.dart';
import '../capabilities.dart' show NativeLite;
import '../project_store.dart';
import '../zip_tools.dart';
import 'lite_widgets.dart' show LiteStatusTone;

export '../gemini_client.dart' show GeminiModelInfo;
export '../lite_settings.dart' show LiteSettings, liteSettingsProvider;
export '../playground_store.dart' show PlaygroundEntry, PlaygroundException;
export '../project_store.dart' show LiteProject;

/// Adapter between the Lite UI and the backend under `app/lib/lite/`.
///
/// This is the only UI file that imports backend classes, so if a backend
/// name changes the fix lands here. Backend surface coded against (read
/// from the actual files, 2026-12-23):
/// - lite_settings.dart: [LiteSettings] fields + `liteSettingsProvider`
///   (LiteSettingsController with setGeminiApiKey/setGithubToken/
///   setModelId/setGithubOwner/setFullAuto).
/// - project_store.dart: `ProjectStore.listProjects/createProject/
///   deleteProject/getProject/updateProject/loadChatHistory/
///   clearChatHistory/downloadsDir`, [LiteProject] fields.
/// - agent_loop.dart: `AgentSession(store:, project:, settings:)`,
///   `load()`, `run(message, approvalCallback:)` -> Stream<AgentEvent>
///   (AssistantTextEvent/ToolStartedEvent/ToolFinishedEvent/
///   AgentProgressEvent/AgentErrorEvent/AgentDoneEvent), mutable
///   `session.project` after tools link the repo / record builds.
/// - agent_tools.dart: ApprovalCallback = Future<bool> Function(toolName, args).
/// - github_client.dart: `GitHubClient(token:)`, getUser/getRun/listRuns/
///   getFailedLogExcerpt/listArtifacts/downloadArtifactZip/
///   GitHubClient.extractApkFromZip.

enum LiteChatKind { user, assistant, tool, progress, error }

/// One rendered chat row. Tool rows mutate [toolOk]/[toolDetail] when the
/// matching finish event (or history functionResponse) arrives.
class LiteChatItem {
  LiteChatItem({required this.kind, this.text = '', this.toolName, this.toolDetail, this.toolOk, this.attachments = const []});

  final LiteChatKind kind;
  String text;
  final String? toolName;
  String? toolDetail;

  /// null = still running (or unknown from history), true/false = finished.
  bool? toolOk;
  final List<Map<String, dynamic>> attachments;
}

sealed class LiteAgentEvent {
  const LiteAgentEvent();
}

class LiteAssistantText extends LiteAgentEvent {
  const LiteAssistantText(this.text);
  final String text;
}

/// Streaming text so far (GGUF native token by token).
class LiteAssistantDelta extends LiteAgentEvent {
  const LiteAssistantDelta(this.text);
  final String text;
}

class LiteToolStarted extends LiteAgentEvent {
  const LiteToolStarted(this.toolName, this.detail, [this.fullDetail = '']);
  final String toolName;
  final String detail;

  /// Full tool args JSON (what is being written) for click-expand.
  final String fullDetail;
}

class LiteToolFinished extends LiteAgentEvent {
  const LiteToolFinished(this.toolName, {required this.ok, required this.summary});
  final String toolName;
  final bool ok;
  final String summary;
}

class LiteProgress extends LiteAgentEvent {
  const LiteProgress(this.message);
  final String message;
}

class LiteAgentError extends LiteAgentEvent {
  const LiteAgentError(this.message);
  final String message;
}

class LiteAgentDone extends LiteAgentEvent {
  const LiteAgentDone(this.finalText, this.project);
  final String finalText;

  /// Project as updated by tools during the run (repo/build metadata).
  final LiteProject project;
}

typedef LiteApprovalCallback = Future<bool> Function(String toolName, Map<String, dynamic> args);

class LiteBuildInfo {
  const LiteBuildInfo({
    required this.project,
    required this.statusLabel,
    required this.tone,
    this.runId,
    this.runUrl,
    this.errorLog,
    this.apkPath,
    this.apkSizeBytes,
    this.refreshError,
  });

  final LiteProject project;
  final String statusLabel;
  final LiteStatusTone tone;
  final int? runId;
  final String? runUrl;
  final String? errorLog;
  final String? apkPath;
  final int? apkSizeBytes;

  /// Set when the live GitHub refresh failed; the rest is last-known state.
  final String? refreshError;

  bool get hasRepo => project.githubRepo != null && project.githubRepo!.contains('/');
  bool get hasApk => apkPath != null;
}

/// Build-state label/tone for a stored [LiteProject.lastBuildStatus]
/// (`success` / `failure` / `in_progress` / `queued` / null).
(String, LiteStatusTone) liteBuildStatusOf(LiteProject project) {
  return switch (project.lastBuildStatus) {
    'success' => ('Build success', LiteStatusTone.ok),
    'failure' => ('Build failed', LiteStatusTone.error),
    'in_progress' => ('Building', LiteStatusTone.busy),
    'queued' => ('Queued', LiteStatusTone.busy),
    'cancelled' => ('Cancelled', LiteStatusTone.warn),
    null => (project.githubRepo == null ? 'Not pushed yet' : 'Not built yet', LiteStatusTone.idle),
    final other => (other, LiteStatusTone.idle),
  };
}

class LiteAgentBridge {
  LiteAgentBridge({ProjectStore? store, PlaygroundStore? playground})
      : store = store ?? ProjectStore(),
        playground = playground ?? PlaygroundStore();

  final ProjectStore store;
  final PlaygroundStore playground;
  final Map<String, AgentSession> _sessions = {};
  final Map<String, String> _sessionSettingsKey = {};

  static const _installChannel = MethodChannel('lite_agent/install');

  // ------------------------------------------------------------- projects

  Future<List<LiteProject>> listProjects() => store.listProjects();

  Future<LiteProject> createProject(String name) => store.createProject(name);

  Future<void> deleteProject(String projectId) async {
    _sessions.remove(projectId);
    _sessionSettingsKey.remove(projectId);
    await store.deleteProject(projectId);
  }

  Future<LiteProject?> getProject(String projectId) => store.getProject(projectId);

  /// Pi-style session fork: a new project with the same files and a copy
  /// of the chat history, so the conversation can branch. The GitHub
  /// repo link is NOT copied; the fork pushes to its own repo.
  Future<LiteProject> forkProject(LiteProject project) async {
    final fork = await store.createProject('${project.name} (fork)');
    for (final file in await store.listFiles(project.id)) {
      final bytes = await store.readFileBytes(project.id, file.path);
      await store.writeFileBytes(fork.id, file.path, bytes);
    }
    final history = await store.loadChatHistory(project.id);
    await store.saveChatHistory(fork.id, history);
    return fork;
  }

  // ----------------------------------------------------------------- chat

  void cancelAgent(LiteProject project) {
    _sessions[project.id]?.cancel();
  }

  AgentSession _sessionFor(LiteProject project, LiteSettings settings,
      [String? mode]) {
    // A settings change (key/token/model/approval) needs a fresh session;
    // history reloads from disk, so nothing is lost.
    final key = '${settings.geminiApiKey}|${settings.githubToken}|${settings.modelId}|${settings.fullAuto}|${settings.playgroundTreeUri}|${settings.thinkingLevel}|$mode|${settings.extras}';
    final existing = _sessions[project.id];
    if (existing != null && _sessionSettingsKey[project.id] == key) {
      existing.project = project;
      return existing;
    }
    final session = AgentSession(store: store, project: project, settings: settings, playground: playground, mode: mode);
    _sessions[project.id] = session;
    _sessionSettingsKey[project.id] = key;
    return session;
  }

  /// Persisted Gemini history rendered as chat rows.
  Future<List<LiteChatItem>> loadHistoryItems(LiteProject project) async {
    final contents = await store.loadChatHistory(project.id);
    final items = <LiteChatItem>[];
    for (final turn in contents) {
      final role = turn['role'] as String? ?? '';
      final parts = turn['parts'];
      if (parts is! List) continue;
      for (final part in parts) {
        if (part is! Map) continue;
        final text = part['text'];
        if (text is String && text.trim().isNotEmpty) {
          items.add(
            LiteChatItem(kind: role == 'user' ? LiteChatKind.user : LiteChatKind.assistant, text: text),
          );
          continue;
        }
        final call = part['functionCall'];
        if (call is Map) {
          final args = call['args'];
          items.add(
            LiteChatItem(
              kind: LiteChatKind.tool,
              toolName: call['name'] as String? ?? 'tool',
              toolDetail: args is Map ? _argsDetail(Map<String, dynamic>.from(args)) : null,
            ),
          );
          continue;
        }
        final response = part['functionResponse'];
        if (response is Map) {
          final name = response['name'] as String?;
          final body = response['response'];
          final ok = body is Map ? body['ok'] == true : null;
          // Pair with the latest unfinished tool row of the same name.
          for (final item in items.reversed) {
            if (item.kind == LiteChatKind.tool && item.toolName == name && item.toolOk == null) {
              item.toolOk = ok;
              break;
            }
          }
        }
      }
    }
    // A tool call with no recorded response was interrupted; it is not
    // still running, so don't render a spinner for it in history.
    for (final item in items) {
      if (item.kind == LiteChatKind.tool && item.toolOk == null) {
        item.toolOk = false;
        item.toolDetail = item.toolDetail == null
            ? 'no result recorded'
            : '${item.toolDetail} · no result recorded';
      }
    }
    return items;
  }

  static String? _argsDetail(Map<String, dynamic> args) {
    for (final key in ['path', 'pattern', 'command', 'query', 'message']) {
      final value = args[key];
      if (value is String && value.isNotEmpty) return value;
    }
    return null;
  }

  Future<void> clearChat(LiteProject project) async {
    _sessions.remove(project.id);
    _sessionSettingsKey.remove(project.id);
    await store.clearChatHistory(project.id);
  }

  /// Runs one user message; events are translated to UI events. The
  /// approval callback fires before github_push/build_apk in ask mode
  /// (the backend skips it entirely in full-auto mode).
  Stream<LiteAgentEvent> runAgent({
    required LiteProject project,
    required LiteSettings settings,
    required String message,
    required LiteApprovalCallback approval,
    List<Map<String, dynamic>> attachments = const [],
    String? mode,
  }) {
    final session = _sessionFor(project, settings, mode);
    return session
        .run(message, approvalCallback: approval, attachments: attachments)
        .map((event) {
      return switch (event) {
        AssistantTextEvent(:final text) => LiteAssistantText(text),
        AssistantDeltaEvent(:final text) => LiteAssistantDelta(text),
        ToolStartedEvent(:final toolName, :final argsSummary, :final detail) =>
          LiteToolStarted(toolName, argsSummary, detail),
        ToolFinishedEvent(:final toolName, :final ok, :final summary) =>
          LiteToolFinished(toolName, ok: ok, summary: summary),
        AgentProgressEvent(:final message) => LiteProgress(message),
        AgentErrorEvent(:final message) => LiteAgentError(message),
        AgentDoneEvent(:final finalText) => LiteAgentDone(finalText, session.project),
      };
    });
  }

  // ---------------------------------------------------------------- build

  Future<File> _apkFile(LiteProject project) async {
    final downloads = await store.downloadsDir();
    return File('${downloads.path}/${ProjectStore.slugify(project.name)}.apk');
  }

  /// Last-known build state, refreshed live from GitHub when a token and
  /// repo are available. Never throws: a failed refresh is reported in
  /// [LiteBuildInfo.refreshError] alongside the stored state.
  Future<LiteBuildInfo> loadBuildInfo(LiteProject project, LiteSettings settings) async {
    var current = project;
    String? errorLog;
    String? refreshError;
    int? runId = project.lastRunId;
    String? runUrl = project.lastBuildUrl;

    final repo = project.githubRepo;
    if (settings.hasGithubToken && repo != null && repo.contains('/')) {
      final parts = repo.split('/');
      final github = GitHubClient(token: settings.githubToken);
      try {
        WorkflowRun? run;
        if (runId != null) {
          run = await github.getRun(parts.first, parts.last, runId);
        } else {
          final runs = await github.listRuns(parts.first, parts.last, perPage: 1);
          run = runs.isEmpty ? null : runs.first;
        }
        if (run != null) {
          runId = run.id;
          runUrl = run.htmlUrl;
          final status = run.isCompleted ? (run.conclusion ?? run.status) : run.status;
          if (status != current.lastBuildStatus || run.id != current.lastRunId || run.htmlUrl != current.lastBuildUrl) {
            current = await store.updateProject(
              current.copyWith(lastBuildStatus: status, lastRunId: run.id, lastBuildUrl: run.htmlUrl),
            );
          }
          if (run.isCompleted && run.conclusion == 'failure') {
            errorLog = await github.getFailedLogExcerpt(parts.first, parts.last, run.id);
            if (errorLog.trim().isEmpty) errorLog = null;
          }
        }
      } catch (e) {
        refreshError = e.toString();
      }
    }

    final apk = await _apkFile(current);
    final hasApk = await apk.exists();
    final (label, tone) = liteBuildStatusOf(current);
    return LiteBuildInfo(
      project: current,
      statusLabel: label,
      tone: tone,
      runId: runId,
      runUrl: runUrl,
      errorLog: errorLog,
      apkPath: hasApk ? apk.path : null,
      apkSizeBytes: hasApk ? await apk.length() : null,
      refreshError: refreshError,
    );
  }

  /// Downloads the APK artifact of the latest successful build to the
  /// downloads folder (same naming the download_apk tool uses).
  /// Throws a user-readable message on failure.
  Future<String> downloadApk(LiteProject project, LiteSettings settings) async {
    final repo = project.githubRepo;
    if (!settings.hasGithubToken) {
      throw StateError('No GitHub token set. Add one in Settings first.');
    }
    if (repo == null || !repo.contains('/')) {
      throw StateError('No GitHub repo yet. Push and build first.');
    }
    final parts = repo.split('/');
    final github = GitHubClient(token: settings.githubToken);
    WorkflowRun? run;
    if (project.lastRunId != null) {
      final candidate = await github.getRun(parts.first, parts.last, project.lastRunId!);
      if (candidate.isSuccess) run = candidate;
    }
    if (run == null) {
      for (final candidate in await github.listRuns(parts.first, parts.last)) {
        if (candidate.isSuccess) {
          run = candidate;
          break;
        }
      }
    }
    if (run == null) throw StateError('No successful build found. Build the APK first.');
    final artifacts = (await github.listArtifacts(parts.first, parts.last, run.id))
        .where((a) => !a.expired)
        .toList();
    if (artifacts.isEmpty) {
      throw StateError('Build succeeded but its artifact expired or is missing. Build again.');
    }
    final artifactName = '${ProjectStore.slugify(project.name)}-apk';
    final artifact = artifacts.firstWhere((a) => a.name == artifactName, orElse: () => artifacts.first);
    final zipBytes = await github.downloadArtifactZip(parts.first, parts.last, artifact.id);
    final apk = await GitHubClient.extractApkFromZip(
      zipBytes,
      await store.downloadsDir(),
      fileName: '${ProjectStore.slugify(project.name)}.apk',
    );
    return apk.path;
  }

  /// Hands the APK to Android's installer via the `lite_agent/install`
  /// channel. Throws [MissingPluginException]/[PlatformException] when the
  /// channel is unavailable; the UI shows that honestly.
  Future<void> installApk(String path) async {
    await _installChannel.invokeMethod<bool>('installApk', {'path': path});
  }

  /// Verifies a GitHub token and returns the account login.
  Future<String> testGithubToken(String token) async {
    final user = await GitHubClient(token: token.trim()).getUser();
    return user.login;
  }

  // --------------------------------------------------------------- models

  /// Fetches the models [apiKey] can use, live from the Gemini API
  /// (flash first, then pro). Throws a user-readable message on a bad
  /// key / network failure. Persist ids via
  /// `LiteSettingsController.setFetchedModelIds`.
  Future<List<GeminiModelInfo>> fetchGeminiModels(String apiKey) async {
    final key = apiKey.trim();
    if (key.isEmpty) {
      throw StateError('No Gemini API key set. Add your AI Studio key first.');
    }
    final client = GeminiClient(apiKey: key, modelId: LiteSettings.defaultModelId);
    return client.fetchModels();
  }

  // ----------------------------------------------------------- playground

  /// Opens the system folder picker for the Playground workspace.
  /// Returns (uri, name), or null when the user cancels. Persist via
  /// `LiteSettingsController.setPlayground`.
  Future<({String uri, String name})?> pickPlaygroundFolder() =>
      playground.pickFolder();

  String _playgroundUri(LiteSettings settings) {
    final uri = settings.playgroundTreeUri.trim();
    if (uri.isEmpty) {
      throw PlaygroundException(
        'No Playground folder picked. Ask the user to pick a folder in '
        'Playground first.',
      );
    }
    return uri;
  }

  /// Recursive listing of the picked Playground folder.
  Future<List<PlaygroundEntry>> listPlaygroundFiles(LiteSettings settings) =>
      playground.listFiles(_playgroundUri(settings));

  /// Reads a UTF-8 text file from the Playground folder.
  Future<String> readPlaygroundFile(LiteSettings settings, String path) =>
      playground.readFile(_playgroundUri(settings), path);

  /// Imports a picked zip into a project or the Playground folder.
  /// Exactly one of [project] / [toPlayground] decides the destination;
  /// [newProjectName] creates a fresh project first. Unsafe entries are
  /// skipped, existing files skipped unless [overwrite]. Returns a
  /// human-readable result line; throws readable errors.
  Future<({String message, LiteProject? project})> importZip({
    required Map<String, dynamic> picked,
    required LiteSettings settings,
    LiteProject? project,
    String? newProjectName,
    bool toPlayground = false,
    bool overwrite = false,
    void Function(String message)? onProgress,
  }) async {
    final name = '${picked['name'] ?? 'file.zip'}';
    List<int> bytes;
    final localPath = picked['path'] as String?;
    if (localPath != null && localPath.isNotEmpty &&
        await File(localPath).exists()) {
      bytes = await File(localPath).readAsBytes();
    } else {
      final uri = picked['uri'] as String?;
      if (uri == null || uri.isEmpty) {
        throw StateError('Picked zip could not be opened.');
      }
      final copied = await NativeLite.copyUriToCache(uri, name);
      if (copied == null) throw StateError('Picked zip could not be opened.');
      bytes = await File(copied).readAsBytes();
    }
    onProgress?.call('Reading $name…');
    final entries = decodeZip(bytes);
    final stripRoot = commonRootFolder(entries);
    LiteProject? target = project;
    if (newProjectName != null && newProjectName.trim().isNotEmpty) {
      target = await store.createProject(newProjectName.trim());
    }
    if (!toPlayground && target == null) {
      throw StateError('No project selected for zip import.');
    }
    final existing = <String>{};
    if (toPlayground) {
      for (final e in await listPlaygroundFiles(settings)) {
        if (!e.isDirectory) existing.add(e.path);
      }
    } else {
      for (final f in await store.listFiles(target!.id)) {
        existing.add(f.path);
      }
    }
    var extracted = 0, overwritten = 0, skipped = 0, unsafe = 0;
    for (final entry in entries) {
      if (entry.unsafe) {
        unsafe++;
        continue;
      }
      if (entry.isDirectory) continue;
      var rel = entry.path;
      if (stripRoot != null && rel.startsWith('$stripRoot/')) {
        rel = rel.substring(stripRoot.length + 1);
      }
      if (existing.contains(rel) && !overwrite) {
        skipped++;
        continue;
      }
      if (toPlayground) {
        await playground.writeFileBytes(
            _playgroundUri(settings), rel, entry.bytes!);
      } else {
        await store.writeFileBytes(target!.id, rel, entry.bytes!);
      }
      if (existing.contains(rel)) {
        overwritten++;
      } else {
        extracted++;
      }
      existing.add(rel);
      if ((extracted + overwritten) % 100 == 0) {
        onProgress?.call('Extracting… ${extracted + overwritten} files');
      }
    }
    final where = toPlayground
        ? 'Playground folder'
        : 'project "${target!.name}"';
    return (
      message: 'Imported $name into $where: $extracted new, '
          '$overwritten overwritten, $skipped skipped (already exists), '
          '$unsafe unsafe skipped.',
      project: toPlayground ? null : target,
    );
  }

  /// Creates or overwrites a UTF-8 text file in the Playground folder.
  Future<void> writePlaygroundFile(
    LiteSettings settings,
    String path,
    String content,
  ) =>
      playground.writeFile(_playgroundUri(settings), path, content);
}
