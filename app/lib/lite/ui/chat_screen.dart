import 'dart:async';

import 'package:flutter/material.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../ui/common/empty_view.dart';
import '../../ui/theme/theme.dart';
import 'agent_bridge.dart';

/// Chat with the agent for one project: user bubbles, assistant plain
/// markdown, tool rows, approval card, glass composer — the DSH Go chat
/// structure with the Gemini agent loop behind it.
class LiteChatScreen extends StatefulWidget {
  const LiteChatScreen({
    super.key,
    required this.bridge,
    required this.project,
    required this.settings,
    required this.onProjectUpdated,
    required this.onOpenSettings,
    required this.onNewProject,
  });

  final LiteAgentBridge bridge;

  /// Null when no project exists yet.
  final LiteProject? project;
  final LiteSettings settings;
  final ValueChanged<LiteProject> onProjectUpdated;
  final VoidCallback onOpenSettings;
  final VoidCallback onNewProject;

  @override
  State<LiteChatScreen> createState() => _LiteChatScreenState();
}

class _PendingApproval {
  _PendingApproval(this.toolName, this.args, this.completer);

  final String toolName;
  final Map<String, dynamic> args;
  final Completer<bool> completer;
}

class _LiteChatScreenState extends State<LiteChatScreen> {
  final _composer = TextEditingController();
  final _scroll = ScrollController();
  List<LiteChatItem> _items = [];
  bool _loadingHistory = true;
  bool _running = false;
  _PendingApproval? _approval;
  StreamSubscription<LiteAgentEvent>? _subscription;

  @override
  void initState() {
    super.initState();
    _composer.addListener(_onComposerChanged);
    _loadHistory();
  }

  void _onComposerChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(LiteChatScreen old) {
    super.didUpdateWidget(old);
    if (old.project?.id != widget.project?.id) {
      _subscription?.cancel();
      _running = false;
      _approval = null;
      _loadHistory();
    }
  }

  @override
  void dispose() {
    _subscription?.cancel();
    if (_approval != null && !_approval!.completer.isCompleted) {
      _approval!.completer.complete(false);
    }
    _composer.removeListener(_onComposerChanged);
    _composer.dispose();
    _scroll.dispose();
    super.dispose();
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

  void _send() {
    final project = widget.project;
    final text = _composer.text.trim();
    if (project == null || text.isEmpty || _running) return;
    if (!widget.settings.loaded) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Settings are still loading — try again in a moment.')),
      );
      return;
    }
    if (!widget.settings.hasGeminiKey) {
      setState(() {
        _items = [
          ..._items,
          LiteChatItem(kind: LiteChatKind.user, text: text),
          LiteChatItem(
            kind: LiteChatKind.error,
            text: 'No Gemini API key yet. Add your AI Studio key in Settings, then send again.',
          ),
        ];
      });
      _composer.clear();
      _scrollToBottom();
      return;
    }
    _composer.clear();
    setState(() {
      _items = [..._items, LiteChatItem(kind: LiteChatKind.user, text: text)];
      _running = true;
    });
    _scrollToBottom();
    _subscription = widget.bridge
        .runAgent(project: project, settings: widget.settings, message: text, approval: _askApproval)
        .listen(
          _onEvent,
          onError: (Object e) {
            if (!mounted) return;
            setState(() {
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
          if (text.trim().isNotEmpty) {
            _items = [..._items, LiteChatItem(kind: LiteChatKind.assistant, text: text)];
          }
        case LiteToolStarted(:final toolName, :final detail):
          _items = [
            ..._items,
            LiteChatItem(kind: LiteChatKind.tool, toolName: toolName, toolDetail: detail.isEmpty ? null : detail),
          ];
        case LiteToolFinished(:final toolName, :final ok, :final summary):
          // Pair with the latest running row of the same tool.
          var paired = false;
          for (final item in _items.reversed) {
            if (item.kind == LiteChatKind.tool && item.toolName == toolName && item.toolOk == null) {
              item.toolOk = ok;
              if (summary.isNotEmpty) {
                item.toolDetail = item.toolDetail == null ? summary : '${item.toolDetail} · $summary';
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
          // Progress replaces the previous progress line instead of stacking.
          if (_items.isNotEmpty && _items.last.kind == LiteChatKind.progress) {
            _items.last.text = message;
          } else {
            _items = [..._items, LiteChatItem(kind: LiteChatKind.progress, text: message)];
          }
        case LiteAgentError(:final message):
          _items = [..._items, LiteChatItem(kind: LiteChatKind.error, text: message)];
        case LiteAgentDone(:final finalText, :final project):
          // The closing text usually already arrived as assistant text;
          // only add it when it is new.
          final alreadyShown = _items.any(
            (i) => i.kind == LiteChatKind.assistant && i.text.trim() == finalText.trim(),
          );
          if (finalText.trim().isNotEmpty && !alreadyShown) {
            _items = [..._items, LiteChatItem(kind: LiteChatKind.assistant, text: finalText)];
          }
          widget.onProjectUpdated(project);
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
          title: 'No project yet',
          message: 'Create a project and tell Lite Agent what app to build.',
          actionLabel: 'New project',
          onAction: widget.onNewProject,
        ),
      );
    }
    return Column(
      children: [
        Expanded(
          child: _loadingHistory
              ? const Center(child: CircularProgressIndicator())
              : _items.isEmpty && _approval == null
              ? _emptyState(context, project)
              : ListView.builder(
                  controller: _scroll,
                  padding: const EdgeInsets.fromLTRB(AppSpace.gutter, 8, AppSpace.gutter, 16),
                  itemCount: _items.length + (_approval == null ? 0 : 1) + (_running && _approval == null ? 1 : 0),
                  itemBuilder: (context, index) {
                    if (index < _items.length) {
                      return _ChatRow(item: _items[index]);
                    }
                    if (_approval != null) {
                      return _ApprovalCard(
                        toolName: _approval!.toolName,
                        args: _approval!.args,
                        onAllow: () => _resolveApproval(true),
                        onDeny: () => _resolveApproval(false),
                      );
                    }
                    return const _WorkingRow();
                  },
                ),
        ),
        _composerBar(context),
      ],
    );
  }

  Widget _emptyState(BuildContext context, LiteProject project) {
    const suggestions = [
      'Build a todo app with local storage',
      'Build a habit tracker app',
      'Build a notes app with search',
    ];
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: AppSpace.gutter, vertical: 24),
      child: Column(
        children: [
          EmptyView(
            icon: AppIcons.chat,
            title: 'What should we build?',
            message:
                'Describe the app for "${project.name}". Lite Agent writes the code, '
                'pushes it to GitHub and builds the APK with GitHub Actions.',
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
                  child: Text(suggestion, style: Theme.of(context).textTheme.labelLarge),
                ),
            ],
          ),
          if (widget.settings.loaded && !widget.settings.hasGeminiKey) ...[
            const SizedBox(height: 20),
            TextButton.icon(
              onPressed: widget.onOpenSettings,
              icon: const Icon(AppIcons.apiKey, size: 18),
              label: const Text('Add your Gemini API key in Settings'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _composerBar(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final bottomPad = MediaQuery.paddingOf(context).bottom;
    final canSend = !_running && _composer.text.trim().isNotEmpty;
    return Padding(
      padding: EdgeInsets.fromLTRB(AppSpace.floatInset, 4, AppSpace.floatInset, bottomPad + 12),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: AppSpace.floatingWidth),
          child: GlassSurface(
            tier: GlassTier.chrome,
            borderRadius: AppShape.radiusXl,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 6, 6, 6),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: TextField(
                      controller: _composer,
                      minLines: 1,
                      maxLines: 5,
                      textInputAction: TextInputAction.newline,
                      style: theme.textTheme.bodyLarge?.copyWith(fontSize: 15, height: 1.45),
                      decoration: InputDecoration(
                        hintText: 'Message Lite Agent…',
                        hintStyle: theme.textTheme.bodyLarge?.copyWith(
                          fontSize: 15,
                          height: 1.45,
                          color: DshColors.of(context).textTertiary,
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
                    enabled: canSend,
                    label: _running ? 'Agent is working' : 'Send',
                    child: GestureDetector(
                      onTap: canSend ? _send : null,
                      child: AnimatedContainer(
                        duration: AppMotion.of(context, AppMotion.quick),
                        curve: AppMotion.std,
                        width: 36,
                        height: 36,
                        decoration: ShapeDecoration(
                          color: canSend ? scheme.primary : scheme.onSurface.withValues(alpha: 0.12),
                          shape: const StadiumBorder(),
                        ),
                        child: _running
                            ? Padding(
                                padding: const EdgeInsets.all(9),
                                child: CircularProgressIndicator(strokeWidth: 2, color: scheme.onSurfaceVariant),
                              )
                            : Icon(
                                AppIcons.send,
                                size: 20,
                                color: canSend ? scheme.onPrimary : scheme.onSurface.withValues(alpha: 0.38),
                              ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _WorkingRow extends StatelessWidget {
  const _WorkingRow();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          SizedBox.square(
            dimension: 14,
            child: CircularProgressIndicator(strokeWidth: 2, color: Theme.of(context).colorScheme.primary),
          ),
          const SizedBox(width: 10),
          Text(
            'Working…',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
          ),
        ],
      ),
    );
  }
}

class _ChatRow extends StatelessWidget {
  const _ChatRow({required this.item});

  final LiteChatItem item;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final surfaces = DshSurfaces.of(context);
    final colors = DshColors.of(context);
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
                      child: SelectableText(
                        item.text,
                        style: AppType.chatBody(context, color: surfaces.onUserBubble),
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
              child: GptMarkdown(
                item.text,
                style: AppType.chatBody(context),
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
          LiteChatKind.tool => _ToolRow(item: item),
          LiteChatKind.progress => Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                Icon(AppIcons.loading, size: 14, color: colors.textTertiary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    item.text,
                    style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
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

/// Tool-call row: sm-radius icon block + tool name + detail + status,
/// expandable to a mono detail well (tool_row pattern, 32dp single line).
class _ToolRow extends StatefulWidget {
  const _ToolRow({required this.item});

  final LiteChatItem item;

  @override
  State<_ToolRow> createState() => _ToolRowState();
}

class _ToolRowState extends State<_ToolRow> {
  bool _expanded = false;

  (IconData, ToolTone) get _glyph => switch (widget.item.toolName) {
    'read_file' => (AppIcons.document, ToolTone.read),
    'write_file' => (AppIcons.write, ToolTone.edit),
    'edit_file' => (AppIcons.edit, ToolTone.edit),
    'list_files' => (AppIcons.folder, ToolTone.read),
    'search_code' => (AppIcons.search, ToolTone.search),
    'github_push' => (AppIcons.uploadToHost, ToolTone.web),
    'build_apk' => (AppIcons.working, ToolTone.terminal),
    'build_status' => (AppIcons.timeline, ToolTone.plan),
    'download_apk' => (AppIcons.download, ToolTone.web),
    _ => (AppIcons.tool, ToolTone.neutral),
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final item = widget.item;
    final (icon, tone) = _glyph;
    final (container, onContainer) = colors.tool(tone);
    final detail = item.toolDetail;
    final expandable = detail != null && detail.length > 60;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: expandable ? () => setState(() => _expanded = !_expanded) : null,
            borderRadius: AppShape.radiusSm,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 32),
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
                    style: theme.textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600),
                  ),
                  if (detail != null && detail.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        detail,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppType.monoSmall(color: colors.textTertiary),
                      ),
                    ),
                  ] else
                    const Spacer(),
                  const SizedBox(width: 8),
                  if (item.toolOk == null)
                    SizedBox.square(
                      dimension: 14,
                      child: CircularProgressIndicator(strokeWidth: 2, color: theme.colorScheme.primary),
                    )
                  else
                    Icon(
                      item.toolOk! ? AppIcons.done : AppIcons.failed,
                      size: 16,
                      color: item.toolOk! ? colors.success : colors.danger,
                    ),
                  if (expandable)
                    Icon(
                      _expanded ? AppIcons.collapse : AppIcons.expand,
                      size: 16,
                      color: colors.textTertiary,
                    ),
                ],
              ),
            ),
          ),
          if (_expanded && detail != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(34, 4, 0, 6),
              child: DecoratedBox(
                decoration: ShapeDecoration(
                  color: colors.codeWellBg,
                  shape: AppShape.outlined(colors.codeWellBorder, radius: AppShape.md),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(10),
                  child: SelectableText(detail, style: AppType.monoSmall(color: colors.codeWellFg)),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Approval card (approval_card pattern): lg radius, warning shield,
/// mono detail well, Deny / Allow equal-width keys, primary only on Allow.
class _ApprovalCard extends StatelessWidget {
  const _ApprovalCard({required this.toolName, required this.args, required this.onAllow, required this.onDeny});

  final String toolName;
  final Map<String, dynamic> args;
  final VoidCallback onAllow;
  final VoidCallback onDeny;

  String get _title => switch (toolName) {
    'github_push' => 'Allow pushing to GitHub?',
    'build_apk' => 'Allow starting the APK build?',
    _ => 'Allow $toolName?',
  };

  String get _detail {
    final lines = <String>[];
    for (final entry in args.entries) {
      final value = entry.value.toString();
      lines.add('${entry.key}: ${value.length > 200 ? '${value.substring(0, 200)}…' : value}');
    }
    return lines.isEmpty ? toolName : lines.join('\n');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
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
                        style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  'Ask mode is on. Nothing runs until you allow it.',
                  style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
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
                    Expanded(
                      child: OutlinedButton(onPressed: onDeny, child: const Text('Deny')),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: FilledButton(onPressed: onAllow, child: const Text('Allow once')),
                    ),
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
