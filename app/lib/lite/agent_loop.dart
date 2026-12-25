import 'dart:async';
import 'dart:convert';

import 'agent_tools.dart';
import 'capabilities.dart';
import 'gemini_client.dart';
import 'lite_settings.dart';
import 'gguf.dart';
import 'opencode.dart';
import 'providers.dart';
import 'playground_store.dart';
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

/// Streaming assistant text so far (GGUF native, token by token).
/// UI replaces the last assistant bubble instead of appending.
class AssistantDeltaEvent extends AgentEvent {
  const AssistantDeltaEvent(this.text);
  final String text;
}

/// A tool call started. [argsSummary] is a short human-readable preview.
class ToolStartedEvent extends AgentEvent {
  const ToolStartedEvent(this.toolName, this.argsSummary, [this.detail = '']);
  final String toolName;
  final String argsSummary;

  /// Full args (what is being written) for click-expand detail.
  final String detail;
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
    this.playground,
    this.mode,
  });

  /// 'project' | 'playground' — separate chats, locked workspace.
  final String? mode;

  final ProjectStore store;

  /// Updated in place as tools link the repo / record builds.
  LiteProject project;

  final LiteSettings settings;

  /// Playground access for context files (AGENTS.md/skills/templates);
  /// defaults to a fresh [PlaygroundStore] on the same channel.
  final PlaygroundStore? playground;

  List<Map<String, dynamic>> _contents = [];
  bool _loaded = false;
  bool _running = false;
  bool _cancelled = false;

  void cancel() {
    _cancelled = true;
    // GGUF native generation thamaw (stop button).
    unawaited(GgufEngine().stopGeneration());
  }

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
            '"${settings!.playgroundName}". Pi tools default to the '
            'Playground when a folder is picked, so for Android app '
            'code ALWAYS pass workspace: "project"; use '
            'workspace: "playground" for device-storage files.'
        : 'No Playground folder is picked yet. Pi tools default to the '
            'project workspace. If the user wants you to work with '
            'files on device storage, tell them to pick a folder in '
            'Playground first.';
    return '''
You are Lite Agent, an Android coding agent running on the user's phone.
You write complete, buildable Android projects in Kotlin, push them to
GitHub with your tools, and build APKs with GitHub Actions. There is no
local compiler: the GitHub Actions build is the only way to verify code.

Current project: "${project.name}". $repoLine
$playgroundLine

Tools (Pi-style): read, write, edit, ls, find, grep, bash, plus
github_push, build_apk, build_status, download_apk. read/write/edit/ls/
find/grep take a workspace argument ("project" or "playground").
bash is a built-in command interpreter, NOT a real shell: only pwd, ls,
cat, echo, date, find, grep, head, tail, wc, mkdir, cp, mv, rm (project
files only), clear, help. No pipes/redirection/chaining in bash.
run_linux_command is the real shell: when the user installed the
optional Ubuntu environment (Settings > Linux Environment) it runs
full bash in Ubuntu via PRoot (apt/python3/node/git when installed,
project synced to /root/workspace/project, Playground to
/root/workspace/playground). If it returns "not installed", tell the
user where to install it and do not retry. Android APK builds still go
through github_push + build_apk (GitHub Actions). Never claim a
command ran unless a tool result says so.
Skills listed below are progressive disclosure: read the full SKILL.md
with read before following a skill. A project AGENTS.md, when present,
is included below and its instructions apply.

Workflow:
1. Explore first when unsure: ls, read, grep, find (workspace: "project"
   for app code).
2. Write complete files with write (full content, never placeholders,
   never "..." omissions). Use edit for small fixes; old_text must be
   unique and copied without the line numbers read adds.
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
  instead of one huge write call.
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
    List<Map<String, dynamic>> attachments = const [],
  }) {
    final controller = StreamController<AgentEvent>();
    unawaited(_run(userMessage, controller, approvalCallback, maxIterations,
        attachments));
    return controller.stream;
  }

  Future<void> _run(
    String userMessage,
    StreamController<AgentEvent> controller,
    ApprovalCallback? approvalCallback,
    int maxIterations, [
    List<Map<String, dynamic>> attachments = const [],
  ]) async {
    if (_running) {
      controller.add(const AgentErrorEvent(
        'The agent is already working. Wait for it to finish.',
      ));
      await controller.close();
      return;
    }
    final preset = providerById(settings.activeProvider);
    if (settings.sendBlockReason == 'no-api-key') {
      controller.add(AgentErrorEvent(
        'No ${preset.label} API key set. Add it in Settings > Providers first.',
      ));
      await controller.close();
      return;
    }
    _running = true;
    _cancelled = false;
    try {
      if (!_loaded) await load();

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
        mode: mode,
        attachments: attachments,
      );
      final tools = AgentTools(context);

      // OpenCode engine: same project/workspace, OpenCode does its
      // own tool work inside Ubuntu. Pi/Direct stays the fallback.
      if (settings.engine == 'opencode') {
        final expanded = await _expandTemplate(userMessage);
        _contents.add({
          'role': 'user',
          'parts': [
            {'text': expanded}
          ],
        });
        final guestPath = mode == 'playground'
            ? '/root/workspace/playground'
            : '/root/workspace/project';
        // Sync project/playground into the guest workspace first.
        await tools.execute(const GeminiFunctionCall(
            name: 'ls', args: {'workspace': 'project'}));
        final text = await OpenCodeEngine().runPrompt(
          settings: settings,
          prompt: '${await _fullSystemPrompt()}\n\nUser: $expanded',
          workspaceGuestPath: guestPath,
          onProgress: (line) => controller.add(AgentProgressEvent(line)),
        );
        _contents.add({
          'role': 'model',
          'parts': [
            {'text': text}
          ],
        });
        project = context.project;
        await store.saveChatHistory(project.id, _contents);
        controller.add(AssistantTextEvent(text));
        controller.add(AgentDoneEvent(text));
        return;
      }

      final gemini = GeminiClient(
        apiKey: settings.geminiApiKey,
        modelId: settings.modelId,
        thinkingLevel: settings.thinkingLevel,
      );

      // GGUF/native: Gemini compact call na, key lagbe na.
      if (!settings.usesLocalGguf) await _maybeCompact(gemini, controller);
      final expandedMessage = await _expandTemplate(userMessage);
      final parts = <Map<String, dynamic>>[
        {'text': expandedMessage},
      ];
      for (final attachment in attachments) {
        final path = attachment['path'] as String?;
        final mime = attachment['mime'] as String? ?? '';
        if (path != null && mime.startsWith('image/')) {
          final part = await imagePartForFile(path, mime);
          if (part != null) parts.add(part);
        }
      }
      _contents.add({'role': 'user', 'parts': parts});

      final String finalText;
      if (preset.id == 'gguf') {
        // Native engine (PocketPal-style): in-process llama.cpp,
        // token streaming, stop button. Ubuntu lage na.
        final modelName = settings.stringExtra('ggufModel');
        if (modelName.isEmpty) {
          throw ProviderException(
              'Age GGUF model load koro — chat panel er GGUF chip theke model select kore Use chap dao.');
        }
        final sampling = GgufSampling(
          contextSize:
              settings.doubleExtra('ggufCtx', fallback: 2048).round(),
          temp: settings.doubleExtra('ggufTemp', fallback: 0.7),
          topP: settings.doubleExtra('ggufTopP', fallback: 0.9),
          topK: settings.doubleExtra('ggufTopK', fallback: 40).round(),
          repeatPenalty:
              settings.doubleExtra('ggufRepeat', fallback: 1.1),
        );
        GgufEngine.configure(sampling);
        controller.add(AgentProgressEvent('GGUF model load hocche: $modelName…'));
        await GgufEngine().load(modelName);
        // Local model choto ctx (2048): full agent system prompt
        // (base-i ~1050 token, plugin/SOUL shoho aro boro) dile
        // prompt decode ei minute lege jay, first token ashe na —
        // tai GGUF er jonno choto prompt + last koyekta turn.
        final history = <Map<String, String>>[
          for (final turn in _contents)
            if ((turn['parts'] as List? ?? const [])
                .any((part) => part is Map && part['text'] != null))
              {
                'role': turn['role'] == 'model' ? 'assistant' : 'user',
                'content': [
                  for (final part in (turn['parts'] as List))
                    if (part is Map && part['text'] != null) '${part['text']}',
                ].join('\n'),
              },
        ];
        final recent = history.length > 6
            ? history.sublist(history.length - 6)
            : history;
        final messages = <Map<String, String>>[
          {
            'role': 'system',
            'content': 'Tumi Lite Agent, user er phone e chola local '
                'AI. Bangla/Banglish e choto, clear answer dao. '
                'Project: ${project.name}. Tool call korte parba na, '
                'shudhu answer dao.',
          },
          for (final m in recent)
            {
              'role': m['role']!,
              'content': m['content']!.length > 1200
                  ? m['content']!.substring(m['content']!.length - 1200)
                  : m['content']!,
            },
        ];
        controller.add(const AgentProgressEvent(
            'Model bhabche… prompt porche, ektu wait koro'));
        final buffer = StringBuffer();
        final stats = await GgufEngine().generate(
          messages,
          maxTokens: 768,
          withSampling: sampling,
          onProgress: (line) {
            if (!controller.isClosed) {
              controller.add(AgentProgressEvent(line));
            }
          },
          onToken: (piece) {
            buffer.write(piece);
            if (!controller.isClosed) {
              controller.add(AssistantDeltaEvent(buffer.toString()));
            }
          },
        );
        finalText = buffer.toString();
        if (finalText.trim().isEmpty) {
          throw ProviderException(stats['stopped'] == true
              ? 'GGUF generation thamano hoise.'
              : 'GGUF model kono answer dey nai (tokens: '
                  '${stats['tokens']}). GGUF chip theke Test koro '
                  'chap diye log ta dekho.\n${stats['log'] ?? ''}');
        }
        final tokS = (stats['tok_s'] as num?)?.toDouble() ?? 0;
        if (tokS > 0) {
          controller.add(AgentProgressEvent(
              'GGUF ${stats['tokens']} tokens · ${tokS.toStringAsFixed(1)} tok/s'));
        }
        _contents.add({
          'role': 'model',
          'parts': [
            {'text': finalText}
          ],
        });
      } else if (!preset.nativeGemini) {
        final client = OpenAiCompatClient(
          baseUrl: settings.providerBaseUrl(preset.id, preset.baseUrl),
          apiKey: settings.providerKey(preset.id),
          modelId: preset.id == 'gguf'
              ? settings.stringExtra('ggufModel',
                  fallback: preset.defaultModel)
              : settings.providerModel(preset.id, preset.defaultModel),
        );
        // Text history from the shared contents (tool parts are
        // engine-specific; switching providers keeps the chat).
        final messages = <Map<String, dynamic>>[
          for (final turn in _contents)
            if ((turn['parts'] as List? ?? const [])
                .any((part) => part is Map && part['text'] != null))
              {
                'role': turn['role'] == 'model' ? 'assistant' : 'user',
                'content': [
                  for (final part in (turn['parts'] as List))
                    if (part is Map && part['text'] != null) '${part['text']}',
                ].join('\n'),
              },
        ];
        finalText = await client.runToolLoop(
          systemInstruction: await _fullSystemPrompt(),
          messages: messages,
          declarations: AgentTools.declarations(),
          executeTool: (call) async {
            if (_cancelled) {
              return {'ok': false, 'error': 'Stopped by the user.'};
            }
            return tools.execute(call);
          },
          maxIterations: maxIterations,
          onAssistantText: (text) =>
              controller.add(AssistantTextEvent(text)),
          onToolCall: (call) => controller.add(
            ToolStartedEvent(call.name, _argsSummary(call),
                const JsonEncoder.withIndent('  ').convert(call.args)),
          ),
          onToolResult: (call, result) => controller.add(
            ToolFinishedEvent(
              call.name,
              ok: result['ok'] == true,
              summary: _resultSummary(call.name, result),
            ),
          ),
        );
        _contents.add({
          'role': 'model',
          'parts': [
            {'text': finalText}
          ],
        });
      } else {
        finalText = await gemini.runToolLoop(
        systemInstruction: await _fullSystemPrompt(),
        contents: _contents,
        tools: AgentTools.declarations(),
        executeTool: (call) async {
          if (_cancelled) {
            return {'ok': false, 'error': 'Stopped by the user.'};
          }
          return tools.execute(call);
        },
        maxIterations: maxIterations,
        onAssistantText: (text) =>
            controller.add(AssistantTextEvent(text)),
        onToolCall: (call) => controller.add(
          ToolStartedEvent(call.name, _argsSummary(call),
              const JsonEncoder.withIndent('  ').convert(call.args)),
        ),
        onToolResult: (call, result) => controller.add(
          ToolFinishedEvent(
            call.name,
            ok: result['ok'] == true,
            summary: _resultSummary(call.name, result),
          ),
        ),
        );
      }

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

  // ------------------------------------------------- context files (Pi)
  //
  // Pi-style context: project AGENTS.md is included in the system
  // prompt; skills (.pi/skills/<name>/SKILL.md in either workspace) are
  // listed by name+description only (progressive disclosure — the model
  // reads the full SKILL.md with the read tool when it applies); prompt
  // templates (.pi/prompts/<name>.md) are listed and expand on /name.

  PlaygroundStore get _playground => playground ?? PlaygroundStore();

  Future<String?> _tryReadProject(String path) async {
    try {
      return await store.readFile(project.id, path);
    } catch (_) {
      return null;
    }
  }

  Future<String?> _tryReadPlayground(String path) async {
    if (!settings.hasPlayground) return null;
    try {
      return await _playground.readFile(settings.playgroundTreeUri, path);
    } catch (_) {
      return null;
    }
  }

  /// (workspace, path) pairs for files matching [isWanted] in either
  /// workspace, Playground first (it wins name clashes, like templates).
  Future<List<(String, String)>> _contextFiles(
    bool Function(String path) isWanted,
  ) async {
    final found = <(String, String)>[];
    if (settings.hasPlayground) {
      try {
        for (final entry
            in await _playground.listFiles(settings.playgroundTreeUri)) {
          if (!entry.isDirectory && isWanted(entry.path)) {
            found.add(('playground', entry.path));
          }
        }
      } catch (_) {
        // Playground unreadable: context files are best-effort.
      }
    }
    try {
      for (final entry in await store.listFiles(project.id)) {
        if (isWanted(entry.path)) found.add(('project', entry.path));
      }
    } catch (_) {
      // Same: never block a run on context discovery.
    }
    return found;
  }

  static bool _isSkillPath(String path) {
    final parts = path.split('/');
    return parts.length == 4 &&
        parts[0] == '.pi' &&
        parts[1] == 'skills' &&
        parts[3] == 'SKILL.md';
  }

  static bool _isPromptPath(String path) {
    final parts = path.split('/');
    return parts.length == 3 &&
        parts[0] == '.pi' &&
        parts[1] == 'prompts' &&
        parts[2].endsWith('.md');
  }

  /// name/description from SKILL.md YAML frontmatter (simple key: value
  /// lines; quotes stripped). Falls back to the folder name.
  static (String, String) _skillFrontmatter(String path, String content) {
    var name = path.split('/')[2];
    var description = '';
    final lines = content.split('\n');
    if (lines.isNotEmpty && lines.first.trim() == '---') {
      for (var i = 1; i < lines.length && i < 40; i++) {
        final line = lines[i];
        if (line.trim() == '---') break;
        final colon = line.indexOf(':');
        if (colon <= 0) continue;
        final key = line.substring(0, colon).trim().toLowerCase();
        var value = line.substring(colon + 1).trim();
        if (value.length >= 2 &&
            ((value.startsWith('"') && value.endsWith('"')) ||
                (value.startsWith("'") && value.endsWith("'")))) {
          value = value.substring(1, value.length - 1);
        }
        if (key == 'name' && value.isNotEmpty) name = value;
        if (key == 'description') description = value;
      }
    }
    if (description.length > 300) {
      description = '${description.substring(0, 300)}...';
    }
    return (name, description);
  }

  /// Base prompt + AGENTS.md + skill/template listings, rebuilt per run
  /// so edits to those files take effect immediately.
  Future<String> _fullSystemPrompt() async {
    final buffer = StringBuffer(systemPrompt);
    if (mode != null) {
      buffer.write('\nChat mode: $mode. This chat is fully separate from '
          'the other workspace; never mix Playground and Project work.\n');
    }
    buffer.write('\nCapabilities: web_search + fetch_website (internet '
        'from the app), plugin_list/plugin_install, phone_control '
        '(Shizuku shell primary, Accessibility fallback; sensitive '
        'actions ask first; never bypass lock/secure/banking), '
        'zip_export, zip_list, zip_extract (attached or workspace zip; '
        'unsafe entries skipped; overwrite asks), undo_last_change. '
        'When the user attaches a .zip and asks to extract/open it, '
        'call zip_list then zip_extract with the attachment name. '
        'Attached images are visible to '
        'you; when the user gives a reference image, match it.\n');
    final custom = settings.stringExtra('systemPrompt').trim();
    if (custom.isNotEmpty) buffer.write('\nUser system prompt:\n$custom\n');
    for (final (label, key, file) in [
      ('SOUL.md', 'soulMd', 'SOUL.md'),
      ('MEMORY.md', 'memoryMd', 'MEMORY.md'),
    ]) {
      var text = settings.stringExtra(key).trim();
      if (text.isEmpty) {
        text = (await _tryReadProject(file) ??
                await _tryReadPlayground(file) ??
                '')
            .trim();
      }
      if (text.isNotEmpty) {
        buffer.write('\n$label:\n${text.length > 8000 ? text.substring(0, 8000) : text}\n');
      }
    }
    if (settings.boolExtra('capPlugins', fallback: true)) {
      try {
        final plugins = await PluginStore().list();
        for (final plugin in plugins.where((p) => p.enabled && p.compatible)) {
          buffer.write('\nPlugin "${plugin.name}":\n'
              '${plugin.prompt.length > 6000 ? plugin.prompt.substring(0, 6000) : plugin.prompt}\n');
        }
      } catch (_) {}
    }

    final agentsMd = await _tryReadProject('AGENTS.md');
    if (agentsMd != null && agentsMd.trim().isNotEmpty) {
      final capped = agentsMd.length > 8000
          ? '${agentsMd.substring(0, 8000)}\n...(AGENTS.md truncated)'
          : agentsMd;
      buffer.write('\nProject instructions (AGENTS.md):\n$capped\n');
    }

    final skillFiles = await _contextFiles(_isSkillPath);
    if (skillFiles.isNotEmpty) {
      buffer.write(
        '\nAvailable skills (read the full SKILL.md with the read tool '
        'before using one; only name+description are loaded here):\n',
      );
      var listed = 0;
      for (final (workspace, path) in skillFiles) {
        if (listed >= 50) break;
        final content = workspace == 'playground'
            ? await _tryReadPlayground(path)
            : await _tryReadProject(path);
        if (content == null) continue;
        final (name, description) = _skillFrontmatter(path, content);
        buffer.writeln(
          '- $name${description.isEmpty ? '' : ' — $description'} '
          '(read $path, workspace: $workspace)',
        );
        listed++;
      }
    }

    final promptFiles = await _contextFiles(_isPromptPath);
    if (promptFiles.isNotEmpty) {
      final names = <String>{};
      for (final (_, path) in promptFiles) {
        names.add(path.split('/').last.replaceAll('.md', ''));
      }
      buffer.write(
        '\nPrompt templates the user can invoke as /name args: '
        '${names.map((n) => '/$n').join(', ')} '
        '(.pi/prompts/<name>.md, expanded before you see the message).\n',
      );
    }
    return buffer.toString();
  }

  /// Expands a `/name args` prompt template (.pi/prompts/name.md,
  /// Playground first, then project). $ARGUMENTS/$@ = all args,
  /// $1..$9 = positional args. Unknown /name stays a normal message.
  Future<String> _expandTemplate(String userMessage) async {
    final match =
        RegExp(r'^/([A-Za-z0-9_-]+)(?:\s+([\s\S]*))?$').firstMatch(
      userMessage.trim(),
    );
    if (match == null) return userMessage;
    final name = match.group(1)!;
    final argsText = (match.group(2) ?? '').trim();
    final template = await _tryReadPlayground('.pi/prompts/$name.md') ??
        await _tryReadProject('.pi/prompts/$name.md');
    if (template == null) return userMessage;
    final positional =
        argsText.isEmpty ? const <String>[] : argsText.split(RegExp(r'\s+'));
    return template.replaceAllMapped(
      RegExp(r'\$(ARGUMENTS|@|[1-9])'),
      (m) {
        final key = m.group(1)!;
        if (key == 'ARGUMENTS' || key == '@') return argsText;
        final index = int.parse(key) - 1;
        return index < positional.length ? positional[index] : '';
      },
    );
  }

  // ------------------------------------------------------ compaction (Pi)

  /// Pi-style auto-compaction: when history gets large (>80 turns or
  /// ~500k chars), summarize the oldest part with one tool-less Gemini
  /// call and keep [summary turn] + the recent turns. Best-effort: any
  /// failure keeps the original history and the run proceeds.
  Future<void> _maybeCompact(
    GeminiClient gemini,
    StreamController<AgentEvent> controller,
  ) async {
    final turns = _contents.length;
    if (turns <= 12) return;
    int approxChars;
    try {
      approxChars = jsonEncode(_contents).length;
    } catch (_) {
      approxChars = 0;
    }
    if (turns <= 80 && approxChars <= 500000) return;

    final keep = turns > 40 ? 30 : (turns ~/ 2).clamp(6, turns - 1);
    var cut = turns - keep;
    // Never start the kept tail with a functionResponse whose matching
    // functionCall was summarized away; keep that model turn too.
    if (_isFunctionResponseTurn(_contents[cut]) && cut > 0) cut--;
    if (cut <= 0) return;
    final oldest = _contents.sublist(0, cut);
    final recent = _contents.sublist(cut);

    controller.add(const AgentProgressEvent('Compacting context…'));
    try {
      final turn = await gemini.generate(
        systemInstruction:
            'You compact a coding-agent conversation. Write a dense '
            'summary the agent can continue from: user goals and '
            'decisions, files created/changed (paths), repo/build '
            'state, errors seen and fixes applied, open TODOs, and any '
            'exact names/values that matter. No preamble.',
        contents: [
          {
            'role': 'user',
            'parts': [
              {'text': 'Summarize this conversation:\n\n${_transcript(oldest)}'},
            ],
          },
        ],
        tools: const [],
        maxOutputTokens: 4096,
      );
      final summary = turn.text.trim();
      if (summary.isEmpty) return;
      _contents = [
        {
          'role': 'user',
          'parts': [
            {
              'text': '[Compacted summary of the earlier conversation]\n'
                  '$summary',
            },
          ],
        },
        ...recent,
      ];
      await store.saveChatHistory(project.id, _contents);
      controller.add(AgentProgressEvent(
        'Context compacted: $turns turns -> ${_contents.length} turns.',
      ));
    } catch (_) {
      controller.add(const AgentProgressEvent(
        'Compaction failed; continuing with the full context.',
      ));
    }
  }

  static bool _isFunctionResponseTurn(Map<String, dynamic> turn) {
    final parts = turn['parts'];
    if (parts is! List) return false;
    return parts.any(
      (p) => p is Map && p.containsKey('functionResponse'),
    );
  }

  /// Plain-text transcript of [turns] for the summary call, per-part
  /// capped so one huge tool result cannot blow up the request.
  static String _transcript(List<Map<String, dynamic>> turns) {
    String cap(String text, int max) =>
        text.length <= max ? text : '${text.substring(0, max)}...(truncated)';
    final buffer = StringBuffer();
    for (final turn in turns) {
      final role = turn['role'] as String? ?? 'user';
      final parts = turn['parts'];
      if (parts is! List) continue;
      for (final part in parts) {
        if (part is! Map) continue;
        final text = part['text'];
        if (text is String && text.trim().isNotEmpty) {
          buffer.writeln('$role: ${cap(text.trim(), 4000)}');
        }
        final call = part['functionCall'];
        if (call is Map) {
          buffer.writeln(
            'tool call: ${call['name']} ${cap(jsonEncode(call['args'] ?? {}), 1000)}',
          );
        }
        final response = part['functionResponse'];
        if (response is Map) {
          buffer.writeln(
            'tool result ${response['name']}: '
            '${cap(jsonEncode(response['response'] ?? {}), 2000)}',
          );
        }
      }
      if (buffer.length > 150000) {
        buffer.writeln('...(older transcript truncated)');
        break;
      }
    }
    return buffer.toString();
  }

  static String _argsSummary(GeminiFunctionCall call) {
    final args = call.args;
    switch (call.name) {
      case 'read':
      case 'write':
      case 'edit':
      case 'ls':
        return args['path'] as String? ?? '';
      case 'find':
      case 'grep':
        return args['pattern'] as String? ?? '';
      case 'bash':
        return args['command'] as String? ?? '';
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
      case 'web_search':
        return args['query'] as String? ?? '';
      case 'fetch_website':
        return args['url'] as String? ?? '';
      case 'phone_control':
        return args['action'] as String? ?? '';
      case 'plugin_install':
        return args['source'] as String? ?? '';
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
      case 'read':
      case 'write':
      case 'edit':
        return result['path'] as String? ?? 'done';
      case 'ls':
        final entries = result['entries'];
        return entries is List ? '${entries.length} entries' : 'done';
      case 'find':
        final matches = result['matches'];
        return matches is List ? '${matches.length} matches' : 'done';
      case 'grep':
        final hits = result['hits'];
        return hits is List ? '${hits.length} hits' : 'done';
      case 'bash':
        final output = (result['output'] as String? ?? '').trim();
        if (output.isEmpty) return 'exit ${result['exit_code'] ?? 0}';
        final firstLine = output.split('\n').first;
        return firstLine.length > 160
            ? '${firstLine.substring(0, 160)}...'
            : firstLine;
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
