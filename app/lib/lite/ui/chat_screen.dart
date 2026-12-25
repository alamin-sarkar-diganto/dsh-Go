import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../ui/common/empty_view.dart';
import '../../ui/theme/theme.dart';
import '../capabilities.dart';
import '../gguf.dart';
import '../linux_env.dart';
import '../pets.dart';
import 'pet_maker_page.dart';
import '../zip_tools.dart';
import 'agent_bridge.dart';
import 'i18n.dart';

/// Chat with the agent for one project (or the separate Playground chat):
/// user bubbles, assistant markdown on a solid surface card (contrast on
/// the mist/blue backdrop), expandable tool rows, approval card, thinking
/// card, quick actions, attachments, voice, pet, glass composer.
class LiteChatScreen extends StatefulWidget {
  const LiteChatScreen({
    super.key,
    required this.bridge,
    required this.project,
    required this.settings,
    required this.onProjectUpdated,
    required this.onOpenSettings,
    required this.onNewProject,
    this.mode = 'project',
    this.onNewChat,
    this.onOpenModelPicker,
    this.onSetExtra,
  });

  final LiteAgentBridge bridge;
  final LiteProject? project;
  final LiteSettings settings;
  final ValueChanged<LiteProject> onProjectUpdated;
  final VoidCallback onOpenSettings;
  final VoidCallback onNewProject;

  /// 'project' or 'playground' — separate chats, separate workspaces.
  final String mode;
  final VoidCallback? onNewChat;
  final VoidCallback? onOpenModelPicker;

  /// Persist a settings extra (GGUF select/use from chat panel).
  final Future<void> Function(String key, String value)? onSetExtra;

  @override
  State<LiteChatScreen> createState() => _LiteChatScreenState();
}

class _PendingApproval {
  _PendingApproval(this.toolName, this.args, this.completer);
  final String toolName;
  final Map<String, dynamic> args;
  final Completer<bool> completer;
}

const _quickActions = <(String, String)>[
  ('Project bujhao',
      'Explain this project: structure, main files, how it works, and anything risky. Do not change code yet.'),
  ('Bug khujo/fix koro',
      'Find the most likely bug in this project, explain the root cause, then fix it with the smallest safe change.'),
  ('Test add koro',
      'Add a focused test for the most important untested behavior in this project, and explain how to run it.'),
  ('Review koro',
      'Review the current state / latest change of this project like a code reviewer: bugs, risks, missing tests. Do not edit yet.'),
];

/// Activity line ke manush er bhashay: terminal prefix ($, >, ✓)
/// soriye ki kortase seta. Thinking card e dekhay, terminal na.
String liteThinkingLabel(String line) {
  var t = line.trim();
  for (final prefix in ['\$ ', '> ', '✓ ', '✗ ', '■ ']) {
    if (t.startsWith(prefix)) t = t.substring(prefix.length).trim();
  }
  if (t == 'done') return 'Kaj sesh';
  if (t == 'stopped by user') return 'Thamano hoise';
  if (t.startsWith('error:')) return 'Problem: ${t.substring(6).trim()}';
  return t;
}

class _LiteChatScreenState extends State<LiteChatScreen> {
  final _composer = TextEditingController();
  final _scroll = ScrollController();
  List<LiteChatItem> _items = [];
  List<Map<String, dynamic>> _attachments = [];
  List<String> _activity = [];
  bool _loadingHistory = true;
  bool _running = false;
  bool _thinkingOpen = false;
  _PendingApproval? _approval;
  StreamSubscription<LiteAgentEvent>? _subscription;
  bool? _ggufLoaded;
  bool _ggufBusy = false;
  bool _streamingAssistant = false;
  Timer? _ggufTimer;

  bool get _isPlayground => widget.mode == 'playground';
  LiteLang get _lang => LiteLang.of(widget.settings);
  double get _chatSize => widget.settings.doubleExtra('chatSize', fallback: 16).clamp(12, 22).toDouble();
  bool _fx(String key, {bool fallback = false}) => widget.settings.boolExtra(key, fallback: fallback);

  int get _approxTokens {
    var chars = _composer.text.length;
    for (final item in _items) {
      chars += item.text.length + (item.toolDetail?.length ?? 0);
    }
    return (chars / 4).ceil();
  }

  @override
  void initState() {
    super.initState();
    _composer.addListener(_onComposerChanged);
    _loadHistory();
    _refreshGguf();
    _ggufTimer =
        Timer.periodic(const Duration(seconds: 20), (_) => _refreshGguf());
  }

  void _onComposerChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(LiteChatScreen old) {
    super.didUpdateWidget(old);
    if (old.project?.id != widget.project?.id || old.mode != widget.mode) {
      _subscription?.cancel();
      _running = false;
      _approval = null;
      _attachments = [];
      _activity = [];
      _loadHistory();
    }
  }

  @override
  void dispose() {
    _subscription?.cancel();
    if (_approval != null && !_approval!.completer.isCompleted) {
      _approval!.completer.complete(false);
    }
    _ggufTimer?.cancel();
    _composer.removeListener(_onComposerChanged);
    _composer.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _refreshGguf() async {
    try {
      final loaded = await GgufEngine().isLoaded();
      if (mounted && loaded != _ggufLoaded) {
        setState(() => _ggufLoaded = loaded);
      }
    } catch (_) {}
  }

  Future<void> _useGguf(String name, {bool load = true}) async {
    if (_ggufBusy) return;
    setState(() => _ggufBusy = true);
    try {
      await widget.onSetExtra?.call('ggufModel', name);
      await widget.onSetExtra?.call('activeProvider', 'gguf');
      if (load) {
        await GgufEngine().load(name);
      }
      await _refreshGguf();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text('GGUF use hocche: $name — message pathao')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('GGUF fail: $e'),
          // Log shoho error — screenshot neyar somoy dao.
          duration: const Duration(seconds: 30),
        ));
      }
    } finally {
      if (mounted) setState(() => _ggufBusy = false);
    }
  }

  /// GGUF control sheet from chat: status, Use, load/unload, switch.
  Future<void> _openGgufSheet() async {
    final models = await GgufEngine()
        .listModels()
        .catchError((_) => <GgufModelInfo>[]);
    await _refreshGguf();
    if (!mounted) return;
    final selected = widget.settings.stringExtra('ggufModel');
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('GGUF local model (key lage na)',
                  style: Theme.of(ctx).textTheme.titleMedium),
              const SizedBox(height: 6),
              Text(
                selected.isEmpty
                    ? 'Model select kora nai'
                    : '$selected · ${_ggufLoaded == true ? 'loaded' : 'not loaded'}'
                        '${widget.settings.activeProvider == 'gguf' ? ' · active provider' : ''}',
              ),
              const SizedBox(height: 14),
              if (selected.isNotEmpty)
                FilledButton.icon(
                  icon: const Icon(AppIcons.done, size: 18),
                  label: Text('Use koro: $selected'),
                  onPressed: _ggufBusy
                      ? null
                      : () {
                          Navigator.pop(ctx);
                          _useGguf(selected);
                        },
                ),
              const SizedBox(height: 8),
              if (selected.isNotEmpty)
                OutlinedButton.icon(
                  icon: const Icon(AppIcons.done, size: 18),
                  label: const Text('Test koro (log dekhabe)'),
                  onPressed: () async {
                    Navigator.pop(ctx);
                    setState(() => _ggufBusy = true);
                    final log = await GgufEngine().diagnose(selected);
                    if (mounted) setState(() => _ggufBusy = false);
                    await _refreshGguf();
                    if (!mounted) return;
                    await showDialog<void>(
                      context: context,
                      builder: (dctx) => AlertDialog(
                        title: const Text('GGUF test log'),
                        content: SingleChildScrollView(
                            child: SelectableText(log)),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(dctx),
                            child: const Text('Bondho'),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              const SizedBox(height: 8),
              Wrap(spacing: 8, children: [
                OutlinedButton(
                  onPressed: () async {
                    Navigator.pop(ctx);
                    await GgufEngine().unload();
                    await _refreshGguf();
                  },
                  child: const Text('Unload koro'),
                ),
                OutlinedButton(
                  onPressed: () async {
                    Navigator.pop(ctx);
                    final name = await GgufEngine().pickAndImportModel();
                    if (name != null) {
                      if (widget.settings
                          .boolExtra('ggufAutoSelect', fallback: true)) {
                        await _useGguf(name);
                      } else {
                        await widget.onSetExtra?.call('ggufModel', name);
                      }
                    }
                  },
                  child: const Text('.gguf file load koro'),
                ),
              ]),
              if (models.isNotEmpty) ...[
                const SizedBox(height: 14),
                Text('Model bodlao',
                    style: Theme.of(ctx).textTheme.labelLarge),
                for (final model in models)
                  ListTile(
                    dense: true,
                    leading: const Icon(AppIcons.model, size: 18),
                    title: Text(model.name),
                    subtitle: Text(
                        '${LinuxEnv.formatBytes(model.bytes)} · ${model.quant}'
                        '${model.arch.isEmpty ? '' : ' · ${model.arch}'}'
                        '${model.params > 0 ? ' · ${(model.params / 1e9).toStringAsFixed(1)}B' : ''}'),
                    trailing: model.name == selected
                        ? const Icon(AppIcons.done, size: 18)
                        : null,
                    onTap: () {
                      Navigator.pop(ctx);
                      _useGguf(model.name);
                    },
                  ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _loadHistory() async {
    final project = widget.project;
    if (project == null) {
      setState(() {
        _items = [];
        _loadingHistory = false;
      });
      return;
    }
    setState(() => _loadingHistory = true);
    try {
      final items = await widget.bridge.loadHistoryItems(project);
      if (!mounted || widget.project?.id != project.id) return;
      setState(() {
        _items = items;
        _loadingHistory = false;
      });
      _scrollToBottom(jump: true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _items = [LiteChatItem(kind: LiteChatKind.error, text: 'Could not load chat history: $e')];
        _loadingHistory = false;
      });
    }
  }

  void _scrollToBottom({bool jump = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;
      final target = _scroll.position.maxScrollExtent;
      if (jump) {
        _scroll.jumpTo(target);
      } else {
        _scroll.animateTo(target, duration: AppMotion.of(context, AppMotion.standard), curve: AppMotion.std);
      }
    });
  }

  void _logActivity(String line) {
    final clean = line.trim();
    if (clean.isEmpty) return;
    _activity = [..._activity, clean];
    if (_activity.length > 40) _activity = _activity.sublist(_activity.length - 40);
  }

  Future<bool> _askApproval(String toolName, Map<String, dynamic> args) {
    final completer = Completer<bool>();
    setState(() => _approval = _PendingApproval(toolName, args, completer));
    _scrollToBottom();
    return completer.future;
  }

  void _resolveApproval(bool allowed) {
    final approval = _approval;
    if (approval == null) return;
    setState(() => _approval = null);
    if (!approval.completer.isCompleted) approval.completer.complete(allowed);
  }

  void _snack(String message) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _attach() async {
    try {
      final picked = await NativeLite.pickFiles();
      if (!mounted || picked.isEmpty) return;
      final ok = picked.where((f) => f['error'] == null).toList();
      final failed = picked.where((f) => f['error'] != null).toList();
      if (ok.isNotEmpty) {
        setState(() => _attachments = [..._attachments, ...ok]);
        _snack('Attachment add hoise: ${ok.map((f) => f['name'] ?? 'file').join(', ')}');
      }
      for (final f in failed) {
        _snack('${f['name'] ?? 'file'}: ${f['error']}');
      }
    } catch (e) {
      _snack('File pick failed: $e');
    }
  }

  Future<void> _previewAttachment(BuildContext context, Map<String, dynamic> file) async {
    final name = '${file['name'] ?? 'file'}';
    final mime = '${file['mime'] ?? ''}';
    final path = file['path'] as String?;
    Widget body;
    if (mime.startsWith('image/') && path != null && File(path).existsSync()) {
      body = Image.file(File(path), fit: BoxFit.contain);
    } else if ((name.toLowerCase().endsWith('.zip') || mime.contains('zip')) && path != null) {
      try {
        final entries = decodeZip(await File(path).readAsBytes(), withContent: false);
        body = SingleChildScrollView(
          child: SelectableText(
            entries.isEmpty
                ? 'Zip khali.'
                : entries.map((e) => '${e.isDirectory ? '📁' : '📄'} ${e.path} (${e.sizeBytes} B)').join('\n'),
          ),
        );
      } catch (e) {
        body = Text('Zip preview holo na: $e');
      }
    } else if (path != null && (mime.startsWith('text/') || name.endsWith('.md') || name.endsWith('.txt') || name.endsWith('.json') || name.endsWith('.dart') || name.endsWith('.kt'))) {
      try {
        final bytes = await File(path).readAsBytes();
        body = SingleChildScrollView(child: SelectableText(utf8.decode(bytes.take(20000).toList(), allowMalformed: true)));
      } catch (e) {
        body = Text('Preview holo na: $e');
      }
    } else {
      body = Text('$name\n$mime\n${file['size'] ?? '?'} bytes\n\nPreview nai ei format e, Open/Share diye khulo.');
    }
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(name, maxLines: 2, overflow: TextOverflow.ellipsis),
        content: ConstrainedBox(constraints: const BoxConstraints(maxHeight: 420, maxWidth: 520), child: body),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Bondho')),
          TextButton(onPressed: () { Navigator.pop(ctx); _shareAttachment(file); }, child: const Text('Share koro')),
          FilledButton(
            onPressed: () async {
              Navigator.pop(ctx);
              final target = '${file['path'] ?? file['uri'] ?? ''}';
              final ok = target.isNotEmpty && await NativeLite.openFile(target, mime.isEmpty ? '*/*' : mime);
              if (!ok) _snack('Open khula gelo na, Share try koro.');
            },
            child: const Text('Kholo'),
          ),
        ],
      ),
    );
  }

  Future<void> _shareAttachment(Map<String, dynamic> file) async {
    final target = '${file['path'] ?? file['uri'] ?? ''}';
    if (target.isEmpty) {
      _snack('Ei file ta share korar moto path/uri nai.');
      return;
    }
    try {
      final ok = await NativeLite.shareFile(target, '${file['mime'] ?? '*/*'}');
      if (!ok) _snack('Share khula gelo na.');
    } catch (e) {
      _snack('Share failed: $e');
    }
  }

  Future<void> _voice() async {
    try {
      final text = await NativeLite.voiceInput();
      if (!mounted || text == null || text.trim().isEmpty) return;
      final current = _composer.text.trim();
      _composer.text = current.isEmpty ? text.trim() : '$current ${text.trim()}';
      _composer.selection = TextSelection.collapsed(offset: _composer.text.length);
    } catch (e) {
      _snack('Voice input failed: $e');
    }
  }

  void _stop() {
    final project = widget.project;
    _subscription?.cancel();
    _subscription = null;
    if (project != null) widget.bridge.cancelAgent(project);
    if (_approval != null && !_approval!.completer.isCompleted) {
      _approval!.completer.complete(false);
    }
    setState(() {
      _approval = null;
      _running = false;
      _logActivity('■ stopped by user');
      _items = [..._items, LiteChatItem(kind: LiteChatKind.progress, text: _lang.t('Thamano hoise.', 'Stopped.'))];
    });
    _scrollToBottom();
  }

  void _send([String? preset]) {
    final project = widget.project;
    var text = (preset ?? _composer.text).trim();
    if (project == null || _running) return;
    if (text.isEmpty && _attachments.isEmpty) return;
    if (text.isEmpty) text = 'Attached file(s) dekho ar sei onujayi kaj koro.';
    if (!widget.settings.loaded) {
      _snack('Settings are still loading — try again in a moment.');
      return;
    }
    final attachments = List<Map<String, dynamic>>.from(_attachments);
    final attachmentNote = attachments.isEmpty
        ? ''
        : '\n\n[Attachments: ${attachments.map((f) => '${f['name'] ?? 'file'} (${f['mime'] ?? 'unknown'}, ${f['size'] ?? '?'} bytes)').join(', ')}. '
              'Images are reference images — look at them and match what they show. '
              'Zip attachments can be opened with zip_list / zip_extract '
              'using the attachment name.]';
    final message = '$text$attachmentNote';
    if (widget.settings.sendBlockReason.isNotEmpty) {
      setState(() {
        _items = [
          ..._items,
          LiteChatItem(kind: LiteChatKind.user, text: text, attachments: attachments),
          LiteChatItem(
            kind: LiteChatKind.error,
            text: widget.settings.sendBlockReason == 'gguf-no-model'
                ? 'Age GGUF model load koro — niche GGUF chip theke model select kore Use chap dao.'
                : _lang.t(
                    'API key bosano nai. Settings theke key bosiye abar pathao, ba GGUF model select koro — GGUF e key lage na.',
                    'No API key yet. Add it in Settings, or select a GGUF model — GGUF needs no key.'),
          ),
        ];
      });
      _composer.clear();
      setState(() => _attachments = []);
      _scrollToBottom();
      return;
    }
    _composer.clear();
    setState(() {
      _attachments = [];
      _activity = [];
      _logActivity('> $text');
      _items = [..._items, LiteChatItem(kind: LiteChatKind.user, text: text, attachments: attachments)];
      _running = true;
    });
    _scrollToBottom();
    _subscription = widget.bridge
        .runAgent(
          project: project,
          settings: widget.settings,
          message: message,
          approval: _askApproval,
          attachments: attachments,
          mode: widget.mode,
        )
        .listen(
          _onEvent,
          onError: (Object e) {
            if (!mounted) return;
            setState(() {
              _logActivity('error: $e');
              _items = [..._items, LiteChatItem(kind: LiteChatKind.error, text: e.toString())];
              _running = false;
            });
            _scrollToBottom();
          },
          onDone: () {
            if (!mounted) return;
            setState(() => _running = false);
            _scrollToBottom();
          },
        );
  }

  void _onEvent(LiteAgentEvent event) {
    if (!mounted) return;
    setState(() {
      switch (event) {
        case LiteAssistantText(:final text):
          _streamingAssistant = false;
          if (text.trim().isNotEmpty) {
            _logActivity(text.trim().split('\n').first);
            _items = [..._items, LiteChatItem(kind: LiteChatKind.assistant, text: text)];
          }
        case LiteAssistantDelta(:final text):
          // GGUF token streaming: ek-i bubble update hoy.
          if (_streamingAssistant &&
              _items.isNotEmpty &&
              _items.last.kind == LiteChatKind.assistant) {
            _items.last.text = text;
          } else {
            _streamingAssistant = true;
            _items = [
              ..._items,
              LiteChatItem(kind: LiteChatKind.assistant, text: text)
            ];
          }
        case LiteToolStarted(:final toolName, :final detail):
          _logActivity('\$ $toolName ${detail.trim()}');
          _items = [
            ..._items,
            LiteChatItem(kind: LiteChatKind.tool, toolName: toolName, toolDetail: detail.isEmpty ? null : detail),
          ];
        case LiteToolFinished(:final toolName, :final ok, :final summary):
          _logActivity('${ok ? '✓' : '✗'} $toolName $summary');
          var paired = false;
          for (final item in _items.reversed) {
            if (item.kind == LiteChatKind.tool && item.toolName == toolName && item.toolOk == null) {
              item.toolOk = ok;
              if (summary.isNotEmpty) {
                item.toolDetail = item.toolDetail == null ? summary : '${item.toolDetail}\n$summary';
              }
              paired = true;
              break;
            }
          }
          if (!paired) {
            _items = [
              ..._items,
              LiteChatItem(kind: LiteChatKind.tool, toolName: toolName, toolDetail: summary, toolOk: ok),
            ];
          }
        case LiteProgress(:final message):
          _logActivity(message);
          if (_items.isNotEmpty && _items.last.kind == LiteChatKind.progress) {
            _items.last.text = message;
          } else {
            _items = [..._items, LiteChatItem(kind: LiteChatKind.progress, text: message)];
          }
        case LiteAgentError(:final message):
          _logActivity('error: $message');
          _items = [..._items, LiteChatItem(kind: LiteChatKind.error, text: message)];
        case LiteAgentDone(:final finalText, :final project):
          _streamingAssistant = false;
          _logActivity('done');
          final alreadyShown = _items.any(
            (i) => i.kind == LiteChatKind.assistant && i.text.trim() == finalText.trim(),
          );
          if (finalText.trim().isNotEmpty && !alreadyShown) {
            _items = [..._items, LiteChatItem(kind: LiteChatKind.assistant, text: finalText)];
          }
          if (!_isPlayground) widget.onProjectUpdated(project);
      }
    });
    _scrollToBottom();
  }

  @override
  Widget build(BuildContext context) {
    final project = widget.project;
    if (project == null) {
      return Center(
        child: EmptyView(
          icon: AppIcons.folder,
          title: _lang.t('Ekhono project nai', 'No project yet'),
          message: _lang.t(
              'Project banaw, tarpor bolo ki app banate hobe.',
              'Create a project and tell Lite Agent what app to build.'),
          actionLabel: _lang.t('Notun project', 'New project'),
          onAction: widget.onNewProject,
        ),
      );
    }
    final edgeBlur = _fx('edgeBlur');
    return Stack(
      children: [
        Column(
          children: [
            Expanded(
              child: _loadingHistory
                  ? const Center(child: CircularProgressIndicator())
                  : _items.isEmpty && _approval == null
                  ? _emptyState(context, project)
                  : ListView.builder(
                      controller: _scroll,
                      padding: const EdgeInsets.fromLTRB(AppSpace.gutter, 8, AppSpace.gutter, 16),
                      itemCount:
                          _items.length + (_approval == null ? 0 : 1) + (_running && _approval == null ? 1 : 0),
                      itemBuilder: (context, index) {
                        if (index < _items.length) {
                          return _ChatRow(
                            onPreviewAttachment: (f) => _previewAttachment(context, f),
                            item: _items[index],
                            chatSize: _chatSize,
                            collapseWhenDone: widget.settings.boolExtra('collapseSteps', fallback: true),
                          );
                        }
                        if (_approval != null) {
                          return _ApprovalCard(
                            toolName: _approval!.toolName,
                            args: _approval!.args,
                            onAllow: () => _resolveApproval(true),
                            onDeny: () => _resolveApproval(false),
                          );
                        }
                        return _WorkingRow(
                          shimmer: _fx('shimmer', fallback: true),
                          blink: _fx('blinkingText'),
                          scramble: _fx('textScramble'),
                        );
                      },
                    ),
            ),
            _aboveComposer(context),
            _composerBar(context),
          ],
        ),
        if (edgeBlur) ...[
          const Positioned(top: 0, left: 0, right: 0, child: _EdgeBlur(top: true)),
          const Positioned(bottom: 0, left: 0, right: 0, child: _EdgeBlur(top: false)),
        ],
      ],
    );
  }

  Widget _emptyState(BuildContext context, LiteProject project) {
    final suggestions = _isPlayground
        ? const [
            'Playground folder er file gula list kore bolo ki ki ache',
            'Ekta notes.md banaw playground e',
            'Playground er code review koro',
          ]
        : const [
            'Local storage shoho todo app banaw',
            'Habit tracker app banaw',
            'Search shoho notes app banaw',
          ];
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: AppSpace.gutter, vertical: 24),
      child: Column(
        children: [
          EmptyView(
            icon: AppIcons.chat,
            title: _isPlayground
                ? 'Playground chat'
                : _lang.t('Ki banabo bolo?', 'What should we build?'),
            message: _isPlayground
                ? 'Ei chat sudhu Playground folder niye kaj korbe. Project chat alada, mix hobe na.'
                : _lang.t(
                    '"${project.name}" er jonno ki app lagbe bolo. Code likhe GitHub e push kore Actions diye APK baniye dibo.',
                    'Describe the app for "${project.name}". Lite Agent writes the code, pushes it to GitHub and builds the APK with GitHub Actions.'),
          ),
          const SizedBox(height: 20),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.center,
            children: [
              for (final suggestion in suggestions)
                GlassSurface(
                  tier: GlassTier.pill,
                  stadium: true,
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                  onTap: () {
                    _composer.text = suggestion;
                    _composer.selection = TextSelection.collapsed(offset: suggestion.length);
                  },
                  child: Text(
                    suggestion,
                    style: Theme.of(context).textTheme.labelLarge?.copyWith(
                      color: Theme.of(context).colorScheme.onSurface,
                    ),
                  ),
                ),
            ],
          ),
          if (widget.settings.loaded &&
              widget.settings.sendBlockReason == 'no-api-key') ...[
            const SizedBox(height: 20),
            TextButton.icon(
              onPressed: widget.onOpenSettings,
              icon: const Icon(AppIcons.apiKey, size: 18),
              label: Text(_lang.t('Settings theke API key bosaw',
                  'Add your API key in Settings')),
            ),
          ],
          if (widget.settings.loaded &&
              widget.settings.sendBlockReason == 'gguf-no-model') ...[
            const SizedBox(height: 20),
            TextButton.icon(
              onPressed: _openGgufSheet,
              icon: const Icon(AppIcons.archive, size: 18),
              label: Text(_lang.t('Age GGUF model load koro',
                  'Load a GGUF model first')),
            ),
          ],
        ],
      ),
    );
  }

  Widget _aboveComposer(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dynamic = _fx('dynamicToolbar', fallback: true);
    final animate = _fx('interfaceAnimation', fallback: true);
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppSpace.floatInset, 2, AppSpace.floatInset, 0),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: AppSpace.floatingWidth),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  if (widget.settings.boolExtra('pets', fallback: true)) ...[
                    Builder(builder: (context) {
                      final pets = PetSpec.decodeList(
                          widget.settings.stringExtra('customPets'));
                      final selected = pets
                          .where((p) =>
                              p.id ==
                              widget.settings.stringExtra('selectedPetId'))
                          .firstOrNull;
                      if (selected != null && selected.position == 'left') {
                        return Row(mainAxisSize: MainAxisSize.min, children: [
                          PetPreview(pet: selected, running: _running),
                          const SizedBox(width: 8),
                        ]);
                      }
                      if (selected == null) {
                        return Row(mainAxisSize: MainAxisSize.min, children: [
                          _Pet(
                              running: _running,
                              animate: animate || _fx('liquidMotion')),
                          const SizedBox(width: 8),
                        ]);
                      }
                      return const SizedBox.shrink();
                    }),
                  ],
                  if (!widget.settings.ggufSelected)
                  GlassSurface(
                    tier: GlassTier.pill,
                    stadium: true,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    onTap: widget.onOpenModelPicker,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(AppIcons.model, size: 14, color: scheme.onSurface),
                        const SizedBox(width: 5),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 84),
                          child: Text(
                            widget.settings.activeProvider == 'gguf' &&
                                    widget.settings
                                        .stringExtra('ggufModel')
                                        .isNotEmpty
                                ? 'GGUF: ${widget.settings.stringExtra('ggufModel')}'
                                : widget.settings.modelId,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelMedium?.copyWith(color: scheme.onSurface),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (!widget.settings.ggufSelected)
                    const SizedBox(width: 8),
                  GlassSurface(
                    tier: GlassTier.pill,
                    stadium: true,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    onTap: _ggufBusy ? null : _openGgufSheet,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _ggufLoaded == true
                              ? AppIcons.done
                              : AppIcons.archive,
                          size: 14,
                          color: _ggufLoaded == true
                              ? scheme.primary
                              : scheme.onSurface,
                        ),
                        const SizedBox(width: 5),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 110),
                          child: Text(
                            _ggufBusy
                                ? 'GGUF…'
                                : widget.settings
                                        .stringExtra('ggufModel')
                                        .isEmpty
                                    ? 'GGUF'
                                    : 'GGUF ${_ggufLoaded == true ? 'loaded' : 'use'}: '
                                        '${widget.settings.stringExtra('ggufModel')}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelMedium
                                ?.copyWith(color: scheme.onSurface),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Expanded(child: SizedBox(width: 8)),
                  Text(
                    _approxTokens >= 1000
                        ? '~${(_approxTokens / 1000).toStringAsFixed(1)}k tok'
                        : '~$_approxTokens tok',
                    maxLines: 1,
                    softWrap: false,
                    style: AppType.monoLabel(color: scheme.onSurfaceVariant),
                  ),
                  if (widget.onNewChat != null) ...[
                    const SizedBox(width: 8),
                    GlassSurface(
                      tier: GlassTier.pill,
                      stadium: true,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      onTap: _running ? null : widget.onNewChat,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(AppIcons.newChat, size: 14, color: scheme.onSurface),
                          const SizedBox(width: 5),
                          Text(_lang.t('Notun chat', 'New chat'), style: theme.textTheme.labelMedium?.copyWith(color: scheme.onSurface)),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
              AnimatedSize(
                duration: dynamic && animate ? AppMotion.of(context, AppMotion.standard) : Duration.zero,
                curve: AppMotion.std,
                alignment: Alignment.topCenter,
                child: _running
                    ? const SizedBox.shrink()
                    : Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: [
                              for (final (label, prompt) in _quickActions) ...[
                                GlassSurface(
                                  tier: GlassTier.pill,
                                  stadium: true,
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                                  onTap: () => _send(prompt),
                                  child: Text(
                                    label,
                                    style: theme.textTheme.labelMedium?.copyWith(color: scheme.onSurface),
                                  ),
                                ),
                                const SizedBox(width: 8),
                              ],
                            ],
                          ),
                        ),
                      ),
              ),
              if (_attachments.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Attachment add hoise (${_attachments.length}) — tap kore preview, send korle agent pabe',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: scheme.primary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                        for (var i = 0; i < _attachments.length; i++) _attachmentChip(context, _attachments[i], i),
                      ],
                      ),
                    ],
                  ),
                ),
              if (_activity.isNotEmpty || _running) _thinkingCard(context),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }

  Widget _attachmentChip(BuildContext context, Map<String, dynamic> file, int index) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final name = '${file['name'] ?? 'file'}';
    final mime = '${file['mime'] ?? ''}';
    final size = (file['size'] as num?)?.toInt();
    final sizeLabel = size == null
        ? ''
        : size >= 1024 * 1024
        ? ' · ${(size / 1048576).toStringAsFixed(1)} MB'
        : ' · ${(size / 1024).toStringAsFixed(0)} KB';
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: scheme.surfaceContainerLowest.withValues(alpha: 0.95),
        shape: AppShape.outlined(scheme.primary, radius: AppShape.md),
      ),
      child: InkWell(
        onTap: () => _previewAttachment(context, file),
        borderRadius: AppShape.radiusMd,
        child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(mime.startsWith('image/') ? AppIcons.image : AppIcons.document, size: 16, color: scheme.onSurface),
            const SizedBox(width: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 160),
              child: Text(
                '$name$sizeLabel',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelMedium?.copyWith(color: scheme.onSurface),
              ),
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              icon: const Icon(AppIcons.share, size: 16),
              color: scheme.onSurfaceVariant,
              tooltip: 'Share',
              onPressed: () => _shareAttachment(file),
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              icon: const Icon(AppIcons.close, size: 16),
              color: scheme.onSurfaceVariant,
              tooltip: 'Remove',
              onPressed: () => setState(() => _attachments = [..._attachments]..removeAt(index)),
            ),
          ],
        ),
        ),
      ),
    );
  }

  /// Terminal box na — model ki bhabche/kortase setar clean card.
  Widget _thinkingCard(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final steps = _activity.map(liteThinkingLabel).toList();
    final current = steps.isEmpty
        ? _lang.t('Bhabche…', 'Thinking…')
        : steps.last;
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: scheme.surfaceContainerLow.withValues(alpha: 0.92),
          shape: AppShape.outlined(scheme.outlineVariant,
              radius: AppShape.lg),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  if (_running)
                    SizedBox.square(
                      dimension: 16,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: scheme.primary),
                    )
                  else
                    Icon(Icons.check_circle_outline,
                        size: 16, color: scheme.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _running
                          ? _lang.t('Bhabche…', 'Thinking…')
                          : _lang.t('Kaj sesh', 'Done'),
                      style: theme.textTheme.titleSmall?.copyWith(
                          color: scheme.onSurface,
                          fontWeight: FontWeight.w700),
                    ),
                  ),
                  if (steps.length > 1)
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      icon: Icon(
                          _thinkingOpen
                              ? Icons.expand_less
                              : Icons.expand_more,
                          size: 18),
                      color: scheme.onSurfaceVariant,
                      tooltip: _lang.t('Step gula dekho', 'Show steps'),
                      onPressed: () =>
                          setState(() => _thinkingOpen = !_thinkingOpen),
                    ),
                ],
              ),
              const SizedBox(height: 2),
              Text(
                current,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium
                    ?.copyWith(color: scheme.onSurfaceVariant),
              ),
              if (_thinkingOpen && steps.length > 1) ...[
                const SizedBox(height: 8),
                for (final step in steps.sublist(
                    math.max(0, steps.length - 7), steps.length - 1))
                  Padding(
                    padding: const EdgeInsets.only(bottom: 3),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.check,
                            size: 13, color: scheme.primary),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(step,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                  color: scheme.onSurfaceVariant)),
                        ),
                      ],
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _composerBar(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final bottomPad = MediaQuery.paddingOf(context).bottom;
    final canSend = !_running && (_composer.text.trim().isNotEmpty || _attachments.isNotEmpty);
    final glass = _fx('glassBar', fallback: true);
    final animate = _fx('interfaceAnimation', fallback: true);
    final liquid = _fx('liquidMotion');
    final inner = Padding(
      padding: const EdgeInsets.fromLTRB(6, 6, 6, 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          IconButton(
            icon: const Icon(AppIcons.add, size: 20),
            color: scheme.onSurface,
            tooltip: 'Attach file (any format, up to 5 GB)',
            onPressed: _running ? null : _attach,
          ),
          IconButton(
            icon: const Icon(AppIcons.voice, size: 20),
            color: scheme.onSurface,
            tooltip: 'Voice input',
            onPressed: _running ? null : _voice,
          ),
          Expanded(
            child: TextField(
              controller: _composer,
              minLines: 1,
              maxLines: 5,
              textInputAction: TextInputAction.newline,
              style: theme.textTheme.bodyLarge?.copyWith(fontSize: 15, height: 1.45, color: scheme.onSurface),
              decoration: InputDecoration(
                hintText: _isPlayground
                  ? _lang.t('Playground chat e lekho…',
                      'Message Playground chat…')
                  : _lang.t('Lite Agent ke lekho…', 'Message Lite Agent…'),
                hintStyle: theme.textTheme.bodyLarge?.copyWith(
                  fontSize: 15,
                  height: 1.45,
                  color: scheme.onSurfaceVariant,
                ),
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                filled: false,
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(vertical: 9),
              ),
            ),
          ),
          const SizedBox(width: 6),
          Semantics(
            button: true,
            enabled: _running || canSend,
            label: _running ? 'Stop' : 'Send',
            child: GestureDetector(
              onTap: _running ? _stop : (canSend ? () => _send() : null),
              child: AnimatedContainer(
                duration: animate ? AppMotion.of(context, AppMotion.quick) : Duration.zero,
                curve: liquid ? Curves.elasticOut : AppMotion.std,
                width: _running && liquid ? 42 : 36,
                height: 36,
                decoration: ShapeDecoration(
                  color: _running
                      ? DshColors.of(context).danger
                      : canSend
                      ? scheme.primary
                      : scheme.onSurface.withValues(alpha: 0.12),
                  shape: const StadiumBorder(),
                ),
                child: Icon(
                  _running ? AppIcons.stopGenerating : AppIcons.send,
                  size: 20,
                  color: _running
                      ? DshColors.of(context).onDanger
                      : canSend
                      ? scheme.onPrimary
                      : scheme.onSurface.withValues(alpha: 0.45),
                ),
              ),
            ),
          ),
        ],
      ),
    );
    return Padding(
      padding: EdgeInsets.fromLTRB(AppSpace.floatInset, 0, AppSpace.floatInset, bottomPad + 12),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: AppSpace.floatingWidth),
          child: glass
              ? GlassSurface(tier: GlassTier.chrome, borderRadius: AppShape.radiusXl, child: inner)
              : DecoratedBox(
                  decoration: ShapeDecoration(
                    color: scheme.surfaceContainerLowest,
                    shape: AppShape.outlined(scheme.outlineVariant, radius: AppShape.xl),
                  ),
                  child: inner,
                ),
        ),
      ),
    );
  }
}

class _EdgeBlur extends StatelessWidget {
  const _EdgeBlur({required this.top});
  final bool top;

  @override
  Widget build(BuildContext context) {
    final surface = Theme.of(context).colorScheme.surface;
    return IgnorePointer(
      child: Container(
        height: 36,
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: top ? Alignment.topCenter : Alignment.bottomCenter,
            end: top ? Alignment.bottomCenter : Alignment.topCenter,
            colors: [surface.withValues(alpha: 0.55), surface.withValues(alpha: 0)],
          ),
        ),
      ),
    );
  }
}

class _Pet extends StatefulWidget {
  const _Pet({required this.running, required this.animate});
  final bool running;
  final bool animate;

  @override
  State<_Pet> createState() => _PetState();
}

class _PetState extends State<_Pet> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );

  @override
  void initState() {
    super.initState();
    if (widget.animate) _controller.repeat(reverse: true);
  }

  @override
  void didUpdateWidget(_Pet old) {
    super.didUpdateWidget(old);
    if (widget.animate && !_controller.isAnimating) {
      _controller.repeat(reverse: true);
    } else if (!widget.animate && _controller.isAnimating) {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        final bob = widget.animate ? math.sin(_controller.value * math.pi) * (widget.running ? 4 : 2) : 0.0;
        return Transform.translate(offset: Offset(0, -bob), child: child);
      },
      child: Semantics(
        label: widget.running ? 'Pet, agent is working' : 'Pet',
        child: DecoratedBox(
          decoration: ShapeDecoration(color: scheme.primaryContainer, shape: const CircleBorder()),
          child: SizedBox.square(
            dimension: 34,
            child: Icon(AppIcons.pet, size: 19, color: scheme.onPrimaryContainer),
          ),
        ),
      ),
    );
  }
}

class _WorkingRow extends StatefulWidget {
  const _WorkingRow({required this.shimmer, required this.blink, required this.scramble});
  final bool shimmer;
  final bool blink;
  final bool scramble;

  @override
  State<_WorkingRow> createState() => _WorkingRowState();
}

class _WorkingRowState extends State<_WorkingRow> {
  Timer? _timer;
  int _tick = 0;
  static const _glyphs = r'!<>-_\/[]{}=+*^?#';

  @override
  void initState() {
    super.initState();
    if (widget.shimmer || widget.blink || widget.scramble) {
      _timer = Timer.periodic(const Duration(milliseconds: 160), (_) {
        if (mounted) setState(() => _tick++);
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  String get _label {
    const base = 'Kaj cholche';
    if (widget.scramble) {
      final chars = base.split('');
      for (var i = 0; i < chars.length; i++) {
        if ((_tick + i) % 4 == 0) chars[i] = _glyphs[(_tick * 3 + i * 5) % _glyphs.length];
      }
      return '${chars.join()}…';
    }
    return '$base${'.' * (1 + _tick % 3)}';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final opacity = widget.blink
        ? (_tick.isEven ? 1.0 : 0.25)
        : widget.shimmer
        ? 0.55 + 0.45 * (0.5 + 0.5 * math.sin(_tick * 0.9))
        : 1.0;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          SizedBox.square(
            dimension: 14,
            child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
          ),
          const SizedBox(width: 10),
          Opacity(
            opacity: opacity,
            child: Text(
              _label,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: scheme.onSurface,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ChatRow extends StatelessWidget {
  const _ChatRow({required this.item, required this.chatSize, required this.collapseWhenDone, this.onPreviewAttachment});
  final LiteChatItem item;
  final double chatSize;
  final bool collapseWhenDone;
  final ValueChanged<Map<String, dynamic>>? onPreviewAttachment;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final surfaces = DshSurfaces.of(context);
    final colors = DshColors.of(context);
    final scale = chatSize / 16;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: AppSpace.readingWidth),
        child: switch (item.kind) {
          LiteChatKind.user => Padding(
            padding: const EdgeInsets.only(top: AppSpace.betweenTurns, bottom: AppSpace.inTurn),
            child: Align(
              alignment: Alignment.centerRight,
              child: LayoutBuilder(
                builder: (context, constraints) => ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: constraints.maxWidth * 0.82),
                  child: DecoratedBox(
                    decoration: ShapeDecoration(color: surfaces.userBubble, shape: AppShape.bubble),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SelectableText(
                            item.text,
                            style: AppType.chatBody(context, scale: scale, color: surfaces.onUserBubble),
                          ),
                          for (final f in item.attachments) ...[
                            const SizedBox(height: 8),
                            InkWell(
                              onTap: () => onPreviewAttachment?.call(f),
                              borderRadius: AppShape.radiusMd,
                              child: DecoratedBox(
                                decoration: ShapeDecoration(
                                  color: scheme.surfaceContainerLowest.withValues(alpha: 0.95),
                                  shape: AppShape.outlined(scheme.primary, radius: AppShape.md),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon('${f['mime'] ?? ''}'.startsWith('image/') ? AppIcons.image : AppIcons.document, size: 18, color: scheme.onSurface),
                                      const SizedBox(width: 8),
                                      Flexible(
                                        child: Text(
                                          '${f['name'] ?? 'file'} · ${f['size'] ?? '?'} bytes — tap kore open',
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: theme.textTheme.labelMedium?.copyWith(color: scheme.onSurface, fontWeight: FontWeight.w600),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          LiteChatKind.assistant => Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpace.inTurn),
            child: Align(
              alignment: Alignment.centerLeft,
              child: DecoratedBox(
                decoration: ShapeDecoration(
                  color: scheme.surfaceContainerLowest.withValues(alpha: 0.96),
                  shape: AppShape.outlined(scheme.outlineVariant, radius: AppShape.lg),
                ),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                  child: GptMarkdown(
                    item.text,
                    style: AppType.chatBody(context, scale: scale, color: scheme.onSurface),
                    followLinkColor: false,
                    onLinkTap: (url, title) {
                      final uri = Uri.tryParse(url);
                      if (uri != null && (uri.scheme == 'https' || uri.scheme == 'http')) {
                        launchUrl(uri, mode: LaunchMode.externalApplication);
                      }
                    },
                  ),
                ),
              ),
            ),
          ),
          LiteChatKind.tool => _ToolRow(item: item, collapseWhenDone: collapseWhenDone),
          LiteChatKind.progress => Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                Icon(AppIcons.loading, size: 14, color: scheme.onSurfaceVariant),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    item.text,
                    style: theme.textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          ),
          LiteChatKind.error => Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpace.inTurn),
            child: DecoratedBox(
              decoration: ShapeDecoration(color: colors.dangerContainer, shape: AppShape.bubble),
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(AppIcons.error, size: 18, color: colors.onDangerContainer),
                    const SizedBox(width: 10),
                    Expanded(
                      child: SelectableText(
                        item.text,
                        style: theme.textTheme.bodyMedium?.copyWith(color: colors.onDangerContainer, height: 1.55),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        },
      ),
    );
  }
}

class _ToolRow extends StatefulWidget {
  const _ToolRow({required this.item, required this.collapseWhenDone});
  final LiteChatItem item;
  final bool collapseWhenDone;

  @override
  State<_ToolRow> createState() => _ToolRowState();
}

class _ToolRowState extends State<_ToolRow> {
  bool? _expandedOverride;

  bool get _expanded => _expandedOverride ?? !(widget.collapseWhenDone && widget.item.toolOk != null);

  (IconData, ToolTone) get _glyph => switch (widget.item.toolName) {
    'read_file' => (AppIcons.document, ToolTone.read),
    'write_file' => (AppIcons.write, ToolTone.edit),
    'edit_file' => (AppIcons.edit, ToolTone.edit),
    'list_files' => (AppIcons.folder, ToolTone.read),
    'search_code' => (AppIcons.search, ToolTone.search),
    'web_search' => (AppIcons.webSearch, ToolTone.web),
    'fetch_website' => (AppIcons.web, ToolTone.web),
    'github_push' => (AppIcons.uploadToHost, ToolTone.web),
    'build_apk' => (AppIcons.working, ToolTone.terminal),
    'build_status' => (AppIcons.timeline, ToolTone.plan),
    'download_apk' => (AppIcons.download, ToolTone.web),
    'zip_list' || 'zip_extract' || 'zip_export' => (AppIcons.archive, ToolTone.read),
    _ => (AppIcons.tool, ToolTone.neutral),
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final item = widget.item;
    final (icon, tone) = _glyph;
    final (container, onContainer) = colors.tool(tone);
    final detail = (item.toolDetail ?? '').trim();
    final firstLine = detail.isEmpty ? '' : detail.split('\n').first;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: scheme.surfaceContainerLowest.withValues(alpha: 0.88),
          shape: AppShape.outlined(scheme.outlineVariant, radius: AppShape.md),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            InkWell(
              onTap: () => setState(() => _expandedOverride = !_expanded),
              borderRadius: AppShape.radiusMd,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 36),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  child: Row(
                    children: [
                      DecoratedBox(
                        decoration: ShapeDecoration(
                          color: container,
                          shape: const RoundedSuperellipseBorder(borderRadius: AppShape.radiusSm),
                        ),
                        child: SizedBox.square(
                          dimension: 24,
                          child: Icon(icon, size: 14, color: onContainer),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Text(
                        item.toolName ?? 'tool',
                        style: theme.textTheme.labelLarge?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: scheme.onSurface,
                        ),
                      ),
                      if (firstLine.isNotEmpty) ...[
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            firstLine,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppType.monoSmall(color: scheme.onSurfaceVariant),
                          ),
                        ),
                      ] else
                        const Spacer(),
                      const SizedBox(width: 8),
                      if (item.toolOk == null)
                        SizedBox.square(
                          dimension: 14,
                          child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
                        )
                      else
                        Icon(
                          item.toolOk! ? AppIcons.done : AppIcons.failed,
                          size: 16,
                          color: item.toolOk! ? colors.success : colors.danger,
                        ),
                      Icon(_expanded ? AppIcons.collapse : AppIcons.expand, size: 16, color: scheme.onSurfaceVariant),
                    ],
                  ),
                ),
              ),
            ),
            if (_expanded)
              Padding(
                padding: const EdgeInsets.fromLTRB(42, 2, 10, 10),
                child: DecoratedBox(
                  decoration: ShapeDecoration(
                    color: colors.codeWellBg,
                    shape: AppShape.outlined(colors.codeWellBorder, radius: AppShape.md),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(10),
                    child: SelectableText(
                      detail.isEmpty ? '(no detail recorded for this step)' : detail,
                      style: AppType.monoSmall(color: colors.codeWellFg),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ApprovalCard extends StatelessWidget {
  const _ApprovalCard({required this.toolName, required this.args, required this.onAllow, required this.onDeny});
  final String toolName;
  final Map<String, dynamic> args;
  final VoidCallback onAllow;
  final VoidCallback onDeny;

  String get _title => switch (toolName) {
    'github_push' => 'GitHub e push korte diba?',
    'build_apk' => 'APK build shuru korte diba?',
    'run_linux_command' => 'Ei Linux command chalate diba?',
    _ => '$toolName chalate diba?',
  };

  String get _detail {
    final lines = <String>[];
    for (final entry in args.entries) {
      final value = entry.value.toString();
      lines.add('${entry.key}: ${value.length > 4000 ? '${value.substring(0, 4000)}…' : value}');
    }
    return lines.isEmpty ? toolName : lines.join('\n');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: AppSpace.readingWidth),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpace.inTurn),
          child: GlassSurface(
            tier: GlassTier.card,
            borderRadius: AppShape.radiusLg,
            style: DshSurfaces.of(context).card.copyWith(hairline: colors.warning, hairlineWidth: 1),
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Icon(AppIcons.approval, size: 20, color: colors.warning),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _title,
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: scheme.onSurface,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  'Ask mode on ache. Allow na dile kichu cholbe na.',
                  style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
                const SizedBox(height: 12),
                DecoratedBox(
                  decoration: ShapeDecoration(
                    color: colors.codeWellBg,
                    shape: AppShape.outlined(colors.codeWellBorder, radius: AppShape.md),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(10),
                    child: SelectableText(_detail, style: AppType.monoSmall(color: colors.codeWellFg)),
                  ),
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(child: OutlinedButton(onPressed: onDeny, child: const Text('Na'))),
                    const SizedBox(width: 12),
                    Expanded(child: FilledButton(onPressed: onAllow, child: const Text('Ekbar allow'))),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
