import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ui/common/empty_view.dart';
import '../../ui/theme/theme.dart';
import 'agent_bridge.dart';
import 'build_page.dart';
import 'chat_screen.dart';
import 'lite_widgets.dart';
import 'model_picker.dart';
import 'playground_page.dart';
import 'settings_page.dart';

/// Chat-first shell with a sessions-style drawer (project list +
/// destinations), floating top capsule bar. No bottom nav — DSH Go lock.
class LiteShell extends ConsumerStatefulWidget {
  const LiteShell({super.key});

  @override
  ConsumerState<LiteShell> createState() => _LiteShellState();
}

class _LiteShellState extends ConsumerState<LiteShell> {
  final _bridge = LiteAgentBridge();
  final _scaffoldKey = GlobalKey<ScaffoldState>();
  List<LiteProject> _projects = [];
  String? _selectedId;
  bool _loading = true;
  String? _loadError;

  /// Bumped when a chat is cleared so the chat screen reloads history.
  int _chatEpoch = 0;

  LiteProject? get _selected {
    for (final project in _projects) {
      if (project.id == _selectedId) return project;
    }
    return _projects.isEmpty ? null : _projects.first;
  }

  @override
  void initState() {
    super.initState();
    _loadProjects();
  }

  Future<void> _loadProjects() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final projects = await _bridge.listProjects();
      if (!mounted) return;
      setState(() {
        _projects = projects;
        _selectedId ??= projects.isEmpty ? null : projects.first.id;
        if (!projects.any((p) => p.id == _selectedId)) {
          _selectedId = projects.isEmpty ? null : projects.first.id;
        }
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadError = e.toString();
        _loading = false;
      });
    }
  }

  void _onProjectUpdated(LiteProject updated) {
    if (!mounted) return;
    setState(() {
      final index = _projects.indexWhere((p) => p.id == updated.id);
      if (index >= 0) {
        _projects = [..._projects]..[index] = updated;
      } else {
        _projects = [updated, ..._projects];
      }
    });
  }

  Future<void> _newProject() async {
    final name = await showDialog<String>(
      context: context,
      builder: (context) => const _NewProjectDialog(),
    );
    if (name == null || name.trim().isEmpty || !mounted) return;
    try {
      final project = await _bridge.createProject(name.trim());
      if (!mounted) return;
      setState(() {
        _projects = [project, ..._projects];
        _selectedId = project.id;
      });
      _scaffoldKey.currentState?.closeDrawer();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not create project: $e')));
    }
  }

  Future<void> _projectActions(LiteProject project) async {
    final action = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(project.name),
        content: const Text('Fork this chat into a new project, clear its history, or delete the whole project?'),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.of(context).pop('fork'), child: const Text('Fork chat')),
          TextButton(onPressed: () => Navigator.of(context).pop('clear'), child: const Text('Clear chat')),
          FilledButton(
            onPressed: () => Navigator.of(context).pop('delete'),
            style: FilledButton.styleFrom(
              backgroundColor: DshColors.of(context).danger,
              foregroundColor: DshColors.of(context).onDanger,
            ),
            child: const Text('Delete project'),
          ),
        ],
      ),
    );
    if (action == null || !mounted) return;
    try {
      if (action == 'fork') {
        final fork = await _bridge.forkProject(project);
        if (!mounted) return;
        setState(() {
          _projects = [fork, ..._projects];
          _selectedId = fork.id;
        });
        _scaffoldKey.currentState?.closeDrawer();
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Forked as "${fork.name}"')));
      } else if (action == 'clear') {
        await _bridge.clearChat(project);
        if (!mounted) return;
        setState(() => _chatEpoch++);
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Chat cleared')));
      } else if (action == 'delete') {
        await _bridge.deleteProject(project.id);
        if (!mounted) return;
        setState(() {
          _projects = _projects.where((p) => p.id != project.id).toList();
          if (_selectedId == project.id) {
            _selectedId = _projects.isEmpty ? null : _projects.first.id;
          }
        });
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Deleted "${project.name}"')));
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Failed: $e')));
    }
  }

  void _openSettings() {
    _scaffoldKey.currentState?.closeDrawer();
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => LiteSettingsPage(bridge: _bridge)));
  }

  void _openModelPicker() {
    showLiteModelPicker(context, bridge: _bridge);
  }

  void _openPlayground() {
    _scaffoldKey.currentState?.closeDrawer();
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => LitePlaygroundPage(bridge: _bridge)));
  }

  void _openBuild() {
    final project = _selected;
    if (project == null) return;
    _scaffoldKey.currentState?.closeDrawer();
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => LiteBuildPage(
          bridge: _bridge,
          project: project,
          settings: ref.read(liteSettingsProvider),
          onProjectUpdated: _onProjectUpdated,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(liteSettingsProvider);
    final project = _selected;
    return Scaffold(
      key: _scaffoldKey,
      backgroundColor: Colors.transparent,
      drawerScrimColor: DshSurfaces.of(context).scrim,
      drawer: _drawer(context, project, settings),
      body: AppBackdrop(
        child: Column(
          children: [
            _topBar(context, project, settings),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _loadError != null
                  ? Center(
                      child: EmptyView(
                        icon: AppIcons.error,
                        title: 'Could not load projects',
                        message: _loadError,
                        actionLabel: 'Retry',
                        onAction: _loadProjects,
                      ),
                    )
                  : LiteChatScreen(
                      key: ValueKey('${project?.id ?? 'none'}-$_chatEpoch'),
                      bridge: _bridge,
                      project: project,
                      settings: settings,
                      onProjectUpdated: _onProjectUpdated,
                      onOpenSettings: _openSettings,
                      onNewProject: _newProject,
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _topBar(BuildContext context, LiteProject? project, LiteSettings settings) {
    final theme = Theme.of(context);
    final topPad = MediaQuery.paddingOf(context).top;
    return Padding(
      padding: EdgeInsets.fromLTRB(12, topPad + 8, 12, 8),
      child: Row(
        children: [
          GlassSurface(
            tier: GlassTier.chrome,
            circle: true,
            onTap: () => _scaffoldKey.currentState?.openDrawer(),
            child: SizedBox.square(
              dimension: 40,
              child: Icon(AppIcons.menu, size: 20, color: theme.colorScheme.onSurface),
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: GlassSurface(
              tier: GlassTier.chrome,
              stadium: true,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              onTap: () => _scaffoldKey.currentState?.openDrawer(),
              child: Text(
                project?.name ?? 'Lite Agent',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
              ),
            ),
          ),
          const SizedBox(width: 8),
          GlassSurface(
            tier: GlassTier.chrome,
            stadium: true,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            onTap: _openModelPicker,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(AppIcons.model, size: 15, color: theme.colorScheme.onSurfaceVariant),
                const SizedBox(width: 6),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 110),
                  child: Text(
                    settings.modelId,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelLarge,
                  ),
                ),
              ],
            ),
          ),
          if (project != null) ...[
            const SizedBox(width: 8),
            GlassSurface(
              tier: GlassTier.chrome,
              circle: true,
              onTap: _openBuild,
              child: SizedBox.square(
                dimension: 40,
                child: Icon(AppIcons.working, size: 20, color: theme.colorScheme.onSurface),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _drawer(BuildContext context, LiteProject? selected, LiteSettings settings) {
    final theme = Theme.of(context);
    final width = math.min(320 + MediaQuery.paddingOf(context).left, MediaQuery.sizeOf(context).width - 56);
    const radius = BorderRadius.only(
      topRight: Radius.circular(AppShape.xl),
      bottomRight: Radius.circular(AppShape.xl),
    );
    return Drawer(
      width: width,
      backgroundColor: Colors.transparent,
      elevation: 0,
      shape: const RoundedRectangleBorder(borderRadius: radius),
      child: GlassSurface(
        tier: GlassTier.sheet,
        borderRadius: radius,
        child: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 14, 12, 10),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Lite Agent',
                        style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                      ),
                    ),
                    GlassSurface(
                      tier: GlassTier.pill,
                      stadium: true,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      onTap: _newProject,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(AppIcons.add, size: 15, color: theme.colorScheme.onSurface),
                          const SizedBox(width: 5),
                          Text('New project', style: theme.textTheme.labelLarge),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
                child: Text(
                  'Projects',
                  style: theme.textTheme.labelLarge?.copyWith(color: DshColors.of(context).textTertiary),
                ),
              ),
              Expanded(
                child: _projects.isEmpty
                    ? const Center(
                        child: EmptyView(
                          compact: true,
                          icon: AppIcons.folder,
                          title: 'No projects yet',
                          message: 'Tap New project to start.',
                        ),
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        itemCount: _projects.length,
                        itemBuilder: (context, index) {
                          final project = _projects[index];
                          final (statusLabel, tone) = liteBuildStatusOf(project);
                          final isSelected = project.id == selected?.id;
                          return Padding(
                            padding: const EdgeInsets.only(bottom: 2),
                            child: DecoratedBox(
                              decoration: ShapeDecoration(
                                color: isSelected
                                    ? theme.colorScheme.primaryContainer.withValues(alpha: 0.55)
                                    : Colors.transparent,
                                shape: const RoundedSuperellipseBorder(borderRadius: AppShape.radiusMd),
                              ),
                              child: LiteListRow(
                                icon: AppIcons.folder,
                                title: project.name,
                                subtitle: project.githubRepo ?? 'Not pushed yet',
                                selected: isSelected,
                                trailing: LiteStatusChip(tone: tone, label: statusLabel),
                                chevron: false,
                                onTap: () {
                                  setState(() => _selectedId = project.id);
                                  _scaffoldKey.currentState?.closeDrawer();
                                },
                                onLongPress: () => _projectActions(project),
                              ),
                            ),
                          );
                        },
                      ),
              ),
              const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (selected != null)
                      LiteListRow(
                        icon: AppIcons.working,
                        title: 'Build',
                        subtitle: 'Status, error log and APK',
                        onTap: _openBuild,
                      ),
                    LiteListRow(
                      icon: AppIcons.folder,
                      title: 'Playground',
                      subtitle: settings.playgroundName.trim().isEmpty
                          ? 'Device storage folder pick koro'
                          : settings.playgroundName,
                      onTap: _openPlayground,
                    ),
                    LiteListRow(
                      icon: AppIcons.settings,
                      title: 'Settings',
                      subtitle: 'Gemini key, model, GitHub token',
                      onTap: _openSettings,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _NewProjectDialog extends StatefulWidget {
  const _NewProjectDialog();

  @override
  State<_NewProjectDialog> createState() => _NewProjectDialogState();
}

class _NewProjectDialogState extends State<_NewProjectDialog> {
  final _name = TextEditingController();

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _create() {
    final name = _name.text.trim();
    if (name.isEmpty) return;
    Navigator.of(context).pop(name);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('New project'),
      content: TextField(
        controller: _name,
        autofocus: true,
        textInputAction: TextInputAction.done,
        onSubmitted: (_) => _create(),
        onChanged: (_) => setState(() {}),
        decoration: const InputDecoration(hintText: 'Project name, e.g. Todo App'),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(onPressed: _name.text.trim().isEmpty ? null : _create, child: const Text('Create')),
      ],
    );
  }
}
