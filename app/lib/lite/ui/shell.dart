import 'dart:convert';
import 'dart:math' as math;

import 'package:archive/archive.dart';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ui/common/empty_view.dart';
import '../../ui/theme/theme.dart';
import 'agent_bridge.dart';
import 'build_page.dart';
import 'chat_screen.dart';
import 'ide_page.dart';
import 'lite_widgets.dart';
import '../capabilities.dart';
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

  /// 'project' or 'playground' — the two chats/workspaces never mix.
  String _mode = 'project';
  bool _exporting = false;
  bool _importing = false;

  /// Distinct pseudo-project so Playground chat history is stored
  /// separately from every real project chat.
  static final LiteProject _playgroundProject = LiteProject(
    id: 'playground-chat',
    name: 'Playground chat',
    createdAt: DateTime.fromMillisecondsSinceEpoch(0),
    updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
  );

  bool get _isPlayground => _mode == 'playground';
  LiteProject? get _current => _isPlayground ? _playgroundProject : _selected;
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
    if (!mounted || updated.id == _playgroundProject.id) return;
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
        _mode = 'project';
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
          _mode = 'project';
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

  /// New chat = fork the current chat as a new session. Playground has
  /// one folder workspace, so its new chat clears that chat's history
  /// (after asking) instead of forking files into a project.
  Future<void> _newChat() async {
    if (_isPlayground) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Notun Playground chat?'),
          content: const Text('Playground chat history clear hoye jabe. Folder er file thakbe.'),
          actions: [
            TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.of(context).pop(true), child: const Text('Notun chat')),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
      await _bridge.clearChat(_playgroundProject);
      if (!mounted) return;
      setState(() => _chatEpoch++);
      _scaffoldKey.currentState?.closeDrawer();
      return;
    }
    final project = _selected;
    if (project == null) {
      await _newProject();
      return;
    }
    try {
      final fork = await _bridge.forkProject(project);
      if (!mounted) return;
      setState(() {
        _projects = [fork, ..._projects];
        _selectedId = fork.id;
        _mode = 'project';
      });
      _scaffoldKey.currentState?.closeDrawer();
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Notun chat: "${fork.name}"')));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Notun chat fail: $e')));
    }
  }

  /// Zip export of the current workspace (project files, or Playground
  /// text files) into Downloads, with a share action when a path returns.
  Future<void> _exportZip() async {
    if (_exporting) return;
    final settings = ref.read(liteSettingsProvider);
    setState(() => _exporting = true);
    try {
      final archive = Archive();
      var count = 0;
      var skipped = 0;
      final String zipName;
      if (_isPlayground) {
        zipName = 'playground.zip';
        for (final entry in await _bridge.listPlaygroundFiles(settings)) {
          if (entry.isDirectory) continue;
          if (entry.sizeBytes > 2 * 1024 * 1024) {
            skipped++;
            continue;
          }
          try {
            final text = await _bridge.readPlaygroundFile(settings, entry.path);
            archive.add(ArchiveFile.bytes(entry.path, utf8.encode(text)));
            count++;
          } catch (_) {
            skipped++;
          }
        }
      } else {
        final project = _selected;
        if (project == null) return;
        zipName = '${project.name.replaceAll(RegExp(r'[^A-Za-z0-9_-]+'), '-')}.zip';
        for (final file in await _bridge.store.listFiles(project.id)) {
          final bytes = await _bridge.store.readFileBytes(project.id, file.path);
          archive.add(ArchiveFile.bytes(file.path, bytes));
          count++;
        }
      }
      if (count == 0) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Zip korar moto file nai ekhane.')),
          );
        }
        return;
      }
      final bytes = ZipEncoder().encode(archive);
      final saved = await NativeLite.saveToDownloads(zipName, bytes, 'application/zip');
      if (!mounted) return;
      _scaffoldKey.currentState?.closeDrawer();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Exported $count files to Downloads/${saved ?? zipName}'
            '${skipped > 0 ? ' ($skipped skipped: too large / not text)' : ''}',
          ),
          action: saved != null && saved.contains('/')
              ? SnackBarAction(
                  label: 'Share',
                  onPressed: () => NativeLite.shareFile(saved, 'application/zip'),
                )
              : null,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Zip export failed: $e')));
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  /// Import zip: pick a .zip, choose destination (current project /
  /// new project / Playground), extract with progress + result.
  Future<void> _importZip() async {
    if (_importing) return;
    final settings = ref.read(liteSettingsProvider);
    final picked = await NativeLite.pickFiles();
    if (!mounted || picked.isEmpty) return;
    final zip = picked.firstWhere(
      (f) => '${f['name'] ?? ''}'.toLowerCase().endsWith('.zip'),
      orElse: () => picked.first,
    );
    if (!'${zip['name'] ?? ''}'.toLowerCase().endsWith('.zip')) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Zip file pick koro (.zip).')),
      );
      return;
    }
    final choice = await showDialog<({String dest, bool overwrite})>(
      context: context,
      builder: (context) => _ImportZipDialog(
        zipName: '${zip['name']}',
        currentProject: _selected?.name,
        hasPlayground: settings.hasPlayground,
        defaultDest: _isPlayground ? 'playground' : 'current',
      ),
    );
    if (choice == null || !mounted) return;
    setState(() => _importing = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final result = await _bridge.importZip(
        picked: zip,
        settings: settings,
        project: choice.dest == 'current' ? _selected : null,
        newProjectName: choice.dest == 'new'
            ? '${zip['name']}'.replaceAll(RegExp(r'\.zip$', caseSensitive: false), '')
            : null,
        toPlayground: choice.dest == 'playground',
        overwrite: choice.overwrite,
        onProgress: (m) => messenger.showSnackBar(
          SnackBar(content: Text(m), duration: const Duration(seconds: 2)),
        ),
      );
      if (!mounted) return;
      if (result.project != null) {
        setState(() {
          _projects = [
            result.project!,
            ..._projects.where((p) => p.id != result.project!.id),
          ];
          _selectedId = result.project!.id;
          _mode = 'project';
          _chatEpoch++;
        });
      }
      _scaffoldKey.currentState?.closeDrawer();
      messenger.showSnackBar(SnackBar(content: Text(result.message)));
    } catch (e) {
      if (mounted) {
        messenger.showSnackBar(
            SnackBar(content: Text('Zip import failed: $e')));
      }
    } finally {
      if (mounted) setState(() => _importing = false);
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

  void _openIde() {
    final settings = ref.read(liteSettingsProvider);
    if (_isPlayground) {
      if (!settings.hasPlayground) return;
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => LiteIdePage.playground(
            treeUri: settings.playgroundTreeUri,
            store: _bridge.playground,
          ),
        ),
      );
      return;
    }
    final project = _selected;
    if (project == null) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            LiteIdePage.project(project: project, store: _bridge.store),
      ),
    );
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
    final project = _current;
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
                        title: 'Project load holo na',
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
                      onOpenModelPicker: _openModelPicker,
                      onSetExtra: (key, value) => ref
                          .read(liteSettingsProvider.notifier)
                          .setExtra(key, value),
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
    final ggufName = settings.stringExtra('ggufModel');
    final modelLabel = settings.activeProvider == 'gguf' && ggufName.isNotEmpty
        ? 'GGUF: $ggufName'
        : settings.modelId;
    Widget circleButton(IconData icon, VoidCallback? onTap, String label,
        {bool busy = false}) {
      return Semantics(
        button: true,
        label: label,
        child: GlassSurface(
          tier: GlassTier.chrome,
          circle: true,
          onTap: onTap,
          // 48dp touch target: build icon squeezed/click-miss fix.
          child: SizedBox.square(
            dimension: 48,
            child: busy
                ? const Padding(
                    padding: EdgeInsets.all(14),
                    child: CircularProgressIndicator(strokeWidth: 2))
                : Icon(icon, size: 21, color: theme.colorScheme.onSurface),
          ),
        ),
      );
    }

    final shortModel = settings.activeProvider == 'gguf' &&
            ggufName.isNotEmpty
        ? 'GGUF: ${ggufName.replaceAll('.gguf', '')}'
        : modelLabel;
    Widget actionChip(IconData icon, String label, VoidCallback? onTap,
        {bool busy = false}) {
      return GlassSurface(
        tier: GlassTier.chrome,
        stadium: true,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        onTap: onTap,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (busy)
            const SizedBox.square(
                dimension: 16,
                child: CircularProgressIndicator(strokeWidth: 2))
          else
            Icon(icon, size: 17, color: theme.colorScheme.onSurface),
          const SizedBox(width: 7),
          Text(label,
              maxLines: 1,
              softWrap: false,
              style: theme.textTheme.labelLarge),
        ]),
      );
    }

    return Padding(
      padding: EdgeInsets.fromLTRB(12, topPad + 8, 12, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Row 1: menu + project naam (full) + model + new chat.
          // Scroll na, kata porbe na — lomba naam holei sudhu ellipsis.
          Row(
            children: [
              circleButton(AppIcons.menu,
                  () => _scaffoldKey.currentState?.openDrawer(), 'Menu'),
              const SizedBox(width: 8),
              Expanded(
                child: GlassSurface(
                  tier: GlassTier.chrome,
                  stadium: true,
                  padding: const EdgeInsets.symmetric(
                      horizontal: 16, vertical: 14),
                  onTap: () => _scaffoldKey.currentState?.openDrawer(),
                  child: Text(
                    _isPlayground
                        ? 'Playground chat'
                        : (project?.name ?? 'Lite Agent'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 132),
                child: GlassSurface(
                  tier: GlassTier.chrome,
                  stadium: true,
                  padding: const EdgeInsets.symmetric(
                      horizontal: 12, vertical: 14),
                  onTap: _openModelPicker,
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Icon(AppIcons.model,
                        size: 16,
                        color: theme.colorScheme.onSurfaceVariant),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        shortModel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelLarge,
                      ),
                    ),
                  ]),
                ),
              ),
              const SizedBox(width: 8),
              circleButton(AppIcons.newChat, _newChat, 'Notun chat'),
            ],
          ),
          const SizedBox(height: 8),
          // Row 2: kajer button gula, label shoho, scrollable,
          // prottekta full dekhabe (48dp touch target).
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                actionChip(Icons.code, 'IDE', _openIde),
                if (project != null && !_isPlayground) ...[
                  const SizedBox(width: 8),
                  actionChip(AppIcons.working, 'Build APK', _openBuild),
                ],
                const SizedBox(width: 8),
                actionChip(AppIcons.archive, 'Zip export',
                    _exporting ? null : _exportZip,
                    busy: _exporting),
              ],
            ),
          ),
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
                          Text('Notun project', style: theme.textTheme.labelLarge),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
                child: Text(
                  'Project gula',
                  style: theme.textTheme.labelLarge?.copyWith(color: theme.colorScheme.onSurfaceVariant, fontWeight: FontWeight.w600),
                ),
              ),
              Expanded(
                child: _projects.isEmpty
                    ? const Center(
                        child: EmptyView(
                          compact: true,
                          icon: AppIcons.folder,
                          title: 'Ekhono project nai',
                          message: 'Notun project chap diye shuru koro.',
                        ),
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        itemCount: _projects.length,
                        itemBuilder: (context, index) {
                          final project = _projects[index];
                          final (statusLabel, tone) = liteBuildStatusOf(project);
                          final isSelected = !_isPlayground && project.id == selected?.id;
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
                                subtitle: project.githubRepo ?? 'Ekhono push hoy nai',
                                selected: isSelected,
                                trailing: LiteStatusChip(tone: tone, label: statusLabel),
                                chevron: false,
                                onTap: () {
                                  setState(() {
                                    _selectedId = project.id;
                                    _mode = 'project';
                                  });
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
                    LiteListRow(
                      icon: AppIcons.chat,
                      title: 'Playground chat',
                      subtitle: 'Alada chat, sudhu Playground folder',
                      selected: _isPlayground,
                      onTap: () {
                        setState(() => _mode = 'playground');
                        _scaffoldKey.currentState?.closeDrawer();
                      },
                    ),
                    LiteListRow(
                      icon: AppIcons.folder,
                      title: 'Playground file gula',
                      subtitle: settings.playgroundName.trim().isEmpty
                          ? 'Device storage folder pick koro'
                          : settings.playgroundName,
                      onTap: _openPlayground,
                    ),
                    LiteListRow(
                      icon: AppIcons.newChat,
                      title: 'Notun chat',
                      subtitle: 'Ei chat theke notun chat banaw',
                      onTap: _newChat,
                    ),
                    LiteListRow(
                      icon: AppIcons.archive,
                      title: _importing ? 'Zip import hocche…' : 'Zip import koro',
                      subtitle: '.zip Project ba Playground e extract koro',
                      onTap: _importing ? null : _importZip,
                    ),
                    LiteListRow(
                      icon: AppIcons.archive,
                      title: 'Zip export koro',
                      subtitle: _isPlayground ? 'Playground file Downloads e' : 'Ei project Downloads e',
                      onTap: _exporting ? null : _exportZip,
                    ),
                    if (selected != null && !_isPlayground)
                      LiteListRow(
                        icon: AppIcons.working,
                        title: 'Build',
                        subtitle: 'Status, error log ar APK',
                        onTap: _openBuild,
                      ),
                    LiteListRow(
                      icon: AppIcons.settings,
                      title: 'Settings',
                      subtitle: 'Provider, model, GGUF, GitHub token',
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
      title: const Text('Notun project'),
      content: TextField(
        controller: _name,
        autofocus: true,
        textInputAction: TextInputAction.done,
        onSubmitted: (_) => _create(),
        onChanged: (_) => setState(() {}),
        decoration: const InputDecoration(hintText: 'Project er naam, jemon Todo App'),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(onPressed: _name.text.trim().isEmpty ? null : _create, child: const Text('Banaw')),
      ],
    );
  }
}


class _ImportZipDialog extends StatefulWidget {
  const _ImportZipDialog({
    required this.zipName,
    required this.currentProject,
    required this.hasPlayground,
    required this.defaultDest,
  });

  final String zipName;
  final String? currentProject;
  final bool hasPlayground;
  final String defaultDest;

  @override
  State<_ImportZipDialog> createState() => _ImportZipDialogState();
}

class _ImportZipDialogState extends State<_ImportZipDialog> {
  late String _dest = widget.defaultDest == 'playground' &&
          !widget.hasPlayground
      ? 'new'
      : widget.defaultDest;
  bool _overwrite = false;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('Import ${widget.zipName}'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Kothay extract korba? Unsafe entries (../) '
              'skip hobe. Limit: zip 256 MB, password zip cholbe na.'),
          RadioGroup<String>(
            groupValue: _dest,
            onChanged: (v) {
              if (v != null) setState(() => _dest = v);
            },
            child: Column(children: [
          RadioListTile<String>(
            value: 'current',
            enabled: widget.currentProject != null,
            title: Text('Current project'
                '${widget.currentProject == null ? '' : ' (${widget.currentProject})'}'),
            dense: true,
            contentPadding: EdgeInsets.zero,
          ),
          RadioListTile<String>(
            value: 'new',
            title: const Text('New project (zip er naam e)'),
            dense: true,
            contentPadding: EdgeInsets.zero,
          ),
          RadioListTile<String>(
            value: 'playground',
            enabled: widget.hasPlayground,
            title: Text(widget.hasPlayground
                ? 'Playground folder'
                : 'Playground folder (age pick koro)'),
            dense: true,
            contentPadding: EdgeInsets.zero,
          ),
            ]),
          ),
          SwitchListTile(
            value: _overwrite,
            onChanged: (v) => setState(() => _overwrite = v),
            title: const Text('Overwrite existing files'),
            subtitle: const Text('Off thakle existing file skip hobe'),
            dense: true,
            contentPadding: EdgeInsets.zero,
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Na'),
        ),
        FilledButton(
          onPressed: () =>
              Navigator.of(context).pop((dest: _dest, overwrite: _overwrite)),
          child: const Text('Extract'),
        ),
      ],
    );
  }
}
