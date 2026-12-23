import 'dart:async';
import 'dart:convert';

import 'agent_tools.dart';
import 'gemini_client.dart';
import 'lite_settings.dart';
import 'project_store.dart';

/// Events the chat UI renders while the agent works.
sealed class AgentEvent {
  const AgentEvent();
}

/// Assistant text (may arrive before tool calls in the same turn).
class AssistantTextEvent extends AgentEvent {
  const AssistantTextEvent(this.text);
  final String text;
}

/// A tool call started. [argsSummary] is a short human-readable preview.
class ToolStartedEvent extends AgentEvent {
  const ToolStartedEvent(this.toolName, this.argsSummary);
  final String toolName;
  final String argsSummary;
}

/// A tool call finished. [summary] is a short human-readable result line.
class ToolFinishedEvent extends AgentEvent {
  const ToolFinishedEvent(this.toolName, {required this.ok, required this.summary});
  final String toolName;
  final bool ok;
  final String summary;
}

/// Progress line from a long tool (push file, build status, download).
class AgentProgressEvent extends AgentEvent {
  const AgentProgressEvent(this.message);
  final String message;
}

/// The run failed (bad key, network, quota, ...). Message is user-readable.
class AgentErrorEvent extends AgentEvent {
  const AgentErrorEvent(this.message);
  final String message;
}

/// The run finished; [finalText] is the model's closing message.
class AgentDoneEvent extends AgentEvent {
  const AgentDoneEvent(this.finalText);
  final String finalText;
}

/// One project's agent session: conversation history (persisted), system
/// prompt, and the Gemini tool loop wired to [AgentTools].
class AgentSession {
  AgentSession({
    required this.store,
    required this.project,
    required this.settings,
  });

  final ProjectStore store;

  /// Updated in place as tools link the repo / record builds.
  LiteProject project;

  final LiteSettings settings;

  List<Map<String, dynamic>> _contents = [];
  bool _loaded = false;
  bool _running = false;

  bool get isRunning => _running;

  /// Gemini `contents` history (read-only view, for UI/debug).
  List<Map<String, dynamic>> get contents => List.unmodifiable(_contents);

  Future<void> load() async {
    _contents = await store.loadChatHistory(project.id);
    _loaded = true;
  }

  Future<void> clearHistory() async {
    _contents = [];
    _loaded = true;
    await store.clearChatHistory(project.id);
  }

  String get systemPrompt => buildSystemPrompt(project, settings);

  static String buildSystemPrompt(LiteProject project, [LiteSettings? settings]) {
    final repoLine = project.githubRepo == null
        ? 'No GitHub repo yet; github_push creates one automatically.'
        : 'GitHub repo: ${project.githubRepo}';
    final playgroundLine = (settings?.hasPlayground ?? false)
        ? 'Playground workspace: the user picked the device folder '
            '"${settings!.playgroundName}". For files on device storage '
            'use the playground_* tools (playground_list, playground_read, '
            'playground_write, playground_edit, playground_search) with '
            'paths relative to that folder. The plain file tools only see '
            'the current project.'
        : 'No Playground folder is picked yet. If the user wants you to '
            'work with files on device storage, tell them to pick a folder '
            'in Playground first, then use the playground_* tools.';
    return '''
You are Lite Agent, an Android coding agent running on the user's phone.
You write complete, buildable Android projects in Kotlin, push them to
GitHub with your tools, and build APKs with GitHub Actions. There is no
local compiler: the GitHub Actions build is the only way to verify code.

Current project: "${project.name}". $repoLine
$playgroundLine

Workflow:
1. Explore first when unsure: list_files, read_file, search_code.
2. Write complete files with write_file (full content, never placeholders,
   never "..." omissions). Use edit_file for small fixes.
3. github_push to upload everything, then build_apk.
4. If the build fails, read the log excerpt, fix the cause, push, rebuild.
   Repeat until the build succeeds, then download_apk and tell the user
   the APK is ready. Do not give up after one failure.
5. Keep replies short and concrete. Never claim a file or build exists
   unless a tool result says so.

Project structure you must write for a new app (all of it, every time):
- settings.gradle.kts (pluginManagement + dependencyResolutionManagement
  with google() and mavenCentral(), include(":app"))
- build.gradle.kts (root: plugin aliases declared with apply false, or
  classic buildscript-free plugin versions)
- gradle.properties (android.useAndroidX=true, kotlin.code.style=official)
- app/build.gradle.kts
- app/src/main/AndroidManifest.xml
- Kotlin sources under app/src/main/java/<package>/...
- Resources under app/src/main/res/... (at minimum values/strings.xml,
  values/themes.xml, and a launcher icon or android:icon removed)

Version pins that are known to work together on JDK 17 — use exactly these
unless the user asks otherwise, never "latest":
- Android Gradle Plugin 8.7.3
- Kotlin 2.0.21 (org.jetbrains.kotlin.android, plus
  org.jetbrains.kotlin.plugin.compose if using Compose)
- compileSdk 35, targetSdk 35, minSdk 24
- Jetpack Compose BOM 2024.12.01, androidx.activity:activity-compose:1.9.3,
  androidx.compose.material3:material3 (version from the BOM)
- Java/Kotlin target 17 (compileOptions + kotlinOptions jvmTarget "17")

Gradle wrapper rule (important): do NOT create gradlew, gradlew.bat, or
gradle/wrapper/gradle-wrapper.jar — the jar is binary and cannot be written
as text, and a gradlew without its jar breaks the CI build. Omit the
wrapper entirely; CI installs Gradle 8.9 itself. You may include
gradle/wrapper/gradle-wrapper.properties, but it is not required.
Never write local.properties; CI provides the Android SDK.

Code rules:
- One clear package name, e.g. com.example.<appname>, used consistently in
  namespace, applicationId, manifest and source folders.
- Manifest: launcher activity with android:exported="true" and the
  MAIN/LAUNCHER intent-filter; declare every permission the code needs.
- Prefer Jetpack Compose + Material 3 for UI unless the user asks for Views.
- Write finished, working features — no TODO stubs for requested behaviour.
- If a file would be very large, split it into several smaller files
  instead of one huge write_file call.
''';
  }

  /// Runs one user message through the agent. Emits [AgentEvent]s; the
  /// stream closes after [AgentDoneEvent] or [AgentErrorEvent].
  /// [approvalCallback] is consulted before github_push/build_apk when
  /// settings.fullAuto is false.
  Stream<AgentEvent> run(
    String userMessage, {
    ApprovalCallback? approvalCallback,
    int maxIterations = 40,
  }) {
    final controller = StreamController<AgentEvent>();
    unawaited(_run(userMessage, controller, approvalCallback, maxIterations));
    return controller.stream;
  }

  Future<void> _run(
    String userMessage,
    StreamController<AgentEvent> controller,
    ApprovalCallback? approvalCallback,
    int maxIterations,
  ) async {
    if (_running) {
      controller.add(const AgentErrorEvent(
        'The agent is already working. Wait for it to finish.',
      ));
      await controller.close();
      return;
    }
    if (!settings.hasGeminiKey) {
      controller.add(const AgentErrorEvent(
        'No Gemini API key set. Add your AI Studio key in Settings first.',
      ));
      await controller.close();
      return;
    }
    _running = true;
    try {
      if (!_loaded) await load();
      _contents.add({
        'role': 'user',
        'parts': [
          {'text': userMessage},
        ],
      });

      final context = AgentToolContext(
        store: store,
        project: project,
        settings: settings,
        approvalCallback: approvalCallback,
        onProgress: (message) {
          if (!controller.isClosed) {
            controller.add(AgentProgressEvent(message));
          }
        },
      );
      final tools = AgentTools(context);
      final gemini = GeminiClient(
        apiKey: settings.geminiApiKey,
        modelId: settings.modelId,
      );

      final finalText = await gemini.runToolLoop(
        systemInstruction: systemPrompt,
        contents: _contents,
        tools: AgentTools.declarations(),
        executeTool: tools.execute,
        maxIterations: maxIterations,
        onAssistantText: (text) =>
            controller.add(AssistantTextEvent(text)),
        onToolCall: (call) => controller.add(
          ToolStartedEvent(call.name, _argsSummary(call)),
        ),
        onToolResult: (call, result) => controller.add(
          ToolFinishedEvent(
            call.name,
            ok: result['ok'] == true,
            summary: _resultSummary(call.name, result),
          ),
        ),
      );

      project = context.project;
      await store.saveChatHistory(project.id, _contents);
      controller.add(AgentDoneEvent(finalText));
    } catch (e) {
      // Persist whatever history we have so the conversation can continue.
      try {
        await store.saveChatHistory(project.id, _contents);
      } catch (_) {
        // History save is best-effort on the error path; the original
        // error below is the one the user needs.
      }
      controller.add(AgentErrorEvent(e.toString()));
    } finally {
      _running = false;
      await controller.close();
    }
  }

  static String _argsSummary(GeminiFunctionCall call) {
    final args = call.args;
    switch (call.name) {
      case 'read_file':
      case 'write_file':
      case 'edit_file':
      case 'playground_read':
      case 'playground_write':
      case 'playground_edit':
        return args['path'] as String? ?? '';
      case 'search_code':
      case 'playground_search':
        return args['query'] as String? ?? '';
      case 'github_push':
        return args['message'] as String? ?? '';
      default:
        return '';
    }
  }

  static String _resultSummary(String toolName, Map<String, dynamic> result) {
    if (result['ok'] != true) {
      final error = result['error'] as String? ?? 'failed';
      final firstLine = error.split('\n').first;
      return firstLine.length > 160
          ? '${firstLine.substring(0, 160)}...'
          : firstLine;
    }
    switch (toolName) {
      case 'write_file':
      case 'edit_file':
      case 'read_file':
      case 'playground_write':
      case 'playground_edit':
      case 'playground_read':
        return result['path'] as String? ?? 'done';
      case 'list_files':
      case 'playground_list':
        final files = result['files'];
        return files is List ? '${files.length} files' : 'done';
      case 'search_code':
      case 'playground_search':
        final hits = result['hits'];
        return hits is List ? '${hits.length} hits' : 'done';
      case 'github_push':
        return 'pushed ${result['files_pushed']} files '
            '(${result['files_unchanged']} unchanged) to ${result['repo']}';
      case 'build_apk':
        return 'build ${result['conclusion']}';
      case 'build_status':
        return '${result['status']}'
            '${result['conclusion'] == null ? '' : ': ${result['conclusion']}'}';
      case 'download_apk':
        return 'APK saved: ${result['apk_path']}';
      default:
        return 'done';
    }
  }

  /// Debug helper: history as pretty JSON (contains thoughtSignatures —
  /// do not share publicly, and never log API keys; none are in here).
  String debugHistoryJson() =>
      const JsonEncoder.withIndent('  ').convert(_contents);
}
