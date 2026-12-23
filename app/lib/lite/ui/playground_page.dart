import 'dart:async';
import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ui/common/empty_view.dart';
import '../../ui/theme/theme.dart';
import 'agent_bridge.dart';
import '../capabilities.dart';
import 'lite_widgets.dart';
import 'model_picker.dart' show liteReadableError;

const _playgroundNote =
    'Playground chat theke agent ei folder ei kaj korbe, project chat alada. '
    'Sudhu picked folder access, full storage na. File list live auto-refresh hoy, '
    'tai agent kaj korle change ekhane dekhabe.';

/// Files larger than this are not opened in the editor.
const _maxEditBytes = 512 * 1024;

String _formatSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

String _baseName(String path) => path.split('/').last;

/// Playground: one user-picked device-storage folder (SAF tree) the agent
/// can read/write through its playground tools. Browse, search, create and
/// edit text files here; access stays scoped to the picked folder only.
class LitePlaygroundPage extends ConsumerStatefulWidget {
  const LitePlaygroundPage({super.key, required this.bridge});

  final LiteAgentBridge bridge;

  @override
  ConsumerState<LitePlaygroundPage> createState() => _LitePlaygroundPageState();
}

class _LitePlaygroundPageState extends ConsumerState<LitePlaygroundPage> {
  final _search = TextEditingController();
  String _query = '';
  List<PlaygroundEntry>? _entries;
  bool _loading = false;
  bool _exporting = false;
  String? _error;
  Timer? _liveTimer;
  DateTime? _lastRefresh;

  /// Guards against a slower earlier list load overwriting a newer one.
  int _loadGen = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _refresh());
    // Live activity: agent file change gula nije nije dekhabe.
    _liveTimer = Timer.periodic(const Duration(seconds: 8), (_) {
      if (mounted && !_loading) _refresh();
    });
  }

  @override
  void dispose() {
    _liveTimer?.cancel();
    _search.dispose();
    super.dispose();
  }

  void _snack(String message) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _refresh() async {
    final settings = ref.read(liteSettingsProvider);
    final gen = ++_loadGen;
    if (settings.playgroundTreeUri.trim().isEmpty) {
      if (mounted) {
        setState(() {
          _entries = null;
          _error = null;
          _loading = false;
        });
      }
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final entries = [...await widget.bridge.listPlaygroundFiles(settings)];
      if (!mounted || gen != _loadGen) return;
      entries.sort((a, b) {
        if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
        return a.path.toLowerCase().compareTo(b.path.toLowerCase());
      });
      setState(() {
        _entries = entries;
        _loading = false;
        _lastRefresh = DateTime.now();
      });
    } catch (e) {
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _error = liteReadableError(e);
        _loading = false;
      });
    }
  }

  Future<void> _pickFolder() async {
    try {
      final picked = await widget.bridge.pickPlaygroundFolder();
      if (picked == null || !mounted) return;
      await ref.read(liteSettingsProvider.notifier).setPlayground(uri: picked.uri, name: picked.name);
      if (!mounted) return;
      _snack('Playground folder: ${picked.name}');
      await _refresh();
    } catch (e) {
      if (mounted) _snack('Folder pick failed: ${liteReadableError(e)}');
    }
  }

  Future<void> _clearFolder() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Remove playground folder?'),
        content: const Text('Files delete hobe na. Sudhu app er ei folder access bondho hobe.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancel')),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: FilledButton.styleFrom(
              backgroundColor: DshColors.of(context).danger,
              foregroundColor: DshColors.of(context).onDanger,
            ),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await ref.read(liteSettingsProvider.notifier).clearPlayground();
    if (!mounted) return;
    setState(() {
      _entries = null;
      _error = null;
      _query = '';
      _search.clear();
    });
  }

  Future<void> _openEditor(String path, {String? initialContent}) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _PlaygroundEditorPage(bridge: widget.bridge, path: path, initialContent: initialContent),
      ),
    );
    if (mounted) await _refresh();
  }

  void _openEntry(PlaygroundEntry entry) {
    if (entry.isDirectory) {
      // Entries carry full relative paths, so filtering by the folder
      // prefix shows exactly what is inside it.
      final prefix = entry.path.endsWith('/') ? entry.path : '${entry.path}/';
      setState(() {
        _query = prefix;
        _search.text = prefix;
        _search.selection = TextSelection.collapsed(offset: prefix.length);
      });
      return;
    }
    if (entry.sizeBytes > _maxEditBytes) {
      _snack('File too large to edit here (${_formatSize(entry.sizeBytes)}). Agent chat theke kaj korte parbe.');
      return;
    }
    _openEditor(entry.path);
  }

  Future<void> _newFile() async {
    final name = await showDialog<String>(
      context: context,
      builder: (context) => const _NewFileDialog(),
    );
    if (name == null || name.trim().isEmpty || !mounted) return;
    final path = name.trim();
    if ((_entries ?? const []).any((entry) => entry.path == path)) {
      _snack('"$path" already exists');
      return;
    }
    try {
      await widget.bridge.writePlaygroundFile(ref.read(liteSettingsProvider), path, '');
    } catch (e) {
      if (mounted) _snack('Could not create file: ${liteReadableError(e)}');
      return;
    }
    if (!mounted) return;
    await _openEditor(path, initialContent: '');
  }

  Future<void> _exportZip() async {
    final entries = _entries;
    if (entries == null || _exporting) return;
    setState(() => _exporting = true);
    try {
      final settings = ref.read(liteSettingsProvider);
      final archive = Archive();
      var count = 0;
      var skipped = 0;
      for (final entry in entries) {
        if (entry.isDirectory) continue;
        if (entry.sizeBytes > 2 * 1024 * 1024) {
          skipped++;
          continue;
        }
        try {
          final text = await widget.bridge.readPlaygroundFile(settings, entry.path);
          archive.add(ArchiveFile.bytes(entry.path, utf8.encode(text)));
          count++;
        } catch (_) {
          skipped++;
        }
      }
      if (count == 0) {
        _snack('Zip korar moto text file nai ekhane.');
        return;
      }
      final bytes = ZipEncoder().encode(archive);
      final saved = await NativeLite.saveToDownloads('playground.zip', bytes, 'application/zip');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Exported $count files to Downloads/${saved ?? 'playground.zip'}'
            '${skipped > 0 ? ' ($skipped skipped: too large / not text)' : ''}',
          ),
          action: saved != null && saved.contains('/')
              ? SnackBarAction(label: 'Share', onPressed: () => NativeLite.shareFile(saved, 'application/zip'))
              : null,
        ),
      );
    } catch (e) {
      _snack('Zip export failed: ${liteReadableError(e)}');
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _shareEntry(PlaygroundEntry entry) async {
    try {
      final text = await widget.bridge.readPlaygroundFile(ref.read(liteSettingsProvider), entry.path);
      final saved = await NativeLite.saveToDownloads(
        _baseName(entry.path),
        utf8.encode(text),
        'text/plain',
      );
      if (saved != null && saved.contains('/')) {
        final ok = await NativeLite.shareFile(saved, 'text/plain');
        if (!ok) _snack('Share khula gelo na. File Downloads e save hoise.');
      } else {
        _snack('File Downloads e save hoise: ${saved ?? _baseName(entry.path)}');
      }
    } catch (e) {
      _snack('Share failed: ${liteReadableError(e)}');
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(liteSettingsProvider);
    // Picking/changing/clearing the folder elsewhere reloads the list.
    ref.listen<String>(liteSettingsProvider.select((s) => s.playgroundTreeUri), (_, _) => _refresh());
    final picked = settings.playgroundTreeUri.trim().isNotEmpty;
    final theme = Theme.of(context);

    return LitePage(
      title: 'Playground',
      actions: [
        if (picked) ...[
          GlassSurface(
            tier: GlassTier.chrome,
            circle: true,
            onTap: _newFile,
            child: SizedBox.square(
              dimension: 40,
              child: Icon(AppIcons.add, size: 20, color: theme.colorScheme.onSurface),
            ),
          ),
          const SizedBox(width: 8),
          GlassSurface(
            tier: GlassTier.chrome,
            circle: true,
            onTap: _exporting ? null : _exportZip,
            child: SizedBox.square(
              dimension: 40,
              child: _exporting
                  ? const Padding(padding: EdgeInsets.all(11), child: CircularProgressIndicator(strokeWidth: 2))
                  : Icon(AppIcons.archive, size: 19, color: theme.colorScheme.onSurface),
            ),
          ),
          const SizedBox(width: 8),
          GlassSurface(
            tier: GlassTier.chrome,
            circle: true,
            onTap: _loading ? null : _refresh,
            child: SizedBox.square(
              dimension: 40,
              child: _loading
                  ? const Padding(
                      padding: EdgeInsets.all(11),
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Icon(AppIcons.refresh, size: 19, color: theme.colorScheme.onSurface),
            ),
          ),
        ],
      ],
      child: picked ? _pickedBody(context, settings) : _emptyBody(context),
    );
  }

  Widget _emptyBody(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 24, 16, 24),
      children: [
        EmptyView(
          icon: AppIcons.folder,
          title: 'No folder picked yet',
          message: _playgroundNote,
          actionLabel: 'Pick folder',
          onAction: _pickFolder,
        ),
      ],
    );
  }

  Widget _pickedBody(BuildContext context, LiteSettings settings) {
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final query = _query.trim().toLowerCase();
    final entries = _entries ?? const <PlaygroundEntry>[];
    final visible = query.isEmpty
        ? entries
        : entries.where((entry) => entry.path.toLowerCase().contains(query)).toList();

    return RefreshIndicator(
      onRefresh: _refresh,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.only(top: 4, bottom: 24),
        children: [
          LiteSettingsSection(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                child: Row(
                  children: [
                    const LiteSettingsIcon(AppIcons.folder, tint: 1),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            settings.playgroundName.trim().isEmpty ? 'Playground folder' : settings.playgroundName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: liteRowTitleStyle(context)?.copyWith(fontWeight: FontWeight.w600),
                          ),
                          const SizedBox(height: 1),
                          Text(
                            _entries == null ? 'Device storage folder' : '${entries.length} items · live${_lastRefresh == null ? '' : ' · updated ${_lastRefresh!.hour.toString().padLeft(2, '0')}:${_lastRefresh!.minute.toString().padLeft(2, '0')}:${_lastRefresh!.second.toString().padLeft(2, '0')}'}',
                            style: theme.textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                    OutlinedButton(onPressed: _pickFolder, child: const Text('Change')),
                    const SizedBox(width: 4),
                    TextButton(
                      onPressed: _clearFolder,
                      style: TextButton.styleFrom(foregroundColor: colors.danger),
                      child: const Text('Clear'),
                    ),
                  ],
                ),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: TextField(
              controller: _search,
              autocorrect: false,
              enableSuggestions: false,
              onChanged: (value) => setState(() => _query = value),
              decoration: InputDecoration(
                hintText: 'Search files',
                isDense: true,
                prefixIcon: const Icon(AppIcons.search, size: 18),
                suffixIcon: _query.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(AppIcons.close, size: 16),
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                        tooltip: 'Clear search',
                        onPressed: () => setState(() {
                          _query = '';
                          _search.clear();
                        }),
                      ),
              ),
            ),
          ),
          if (_error case final error?)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
              child: EmptyView(
                icon: AppIcons.error,
                title: 'Could not list files',
                message: error,
                actionLabel: 'Retry',
                onAction: _refresh,
              ),
            )
          else if (_entries == null)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 48),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (visible.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
              child: EmptyView(
                compact: true,
                icon: AppIcons.document,
                title: query.isEmpty ? 'No files yet' : 'Nothing matches',
                message: query.isEmpty
                    ? 'Tap + to create a file, or ask the agent in chat.'
                    : 'No file path contains "$_query".',
                actionLabel: query.isEmpty ? 'New file' : null,
                onAction: query.isEmpty ? _newFile : null,
              ),
            )
          else
            LiteSettingsSection(
              title: 'Files',
              footer: const Text(_playgroundNote),
              children: [
                for (final entry in visible)
                  LiteListRow(
                    icon: entry.isDirectory ? AppIcons.folder : AppIcons.document,
                    title: _baseName(entry.path),
                    subtitle: entry.isDirectory
                        ? entry.path
                        : entry.path.contains('/')
                        ? '${entry.path} · ${_formatSize(entry.sizeBytes)}'
                        : _formatSize(entry.sizeBytes),
                    trailing: entry.isDirectory
                        ? null
                        : IconButton(
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(AppIcons.share, size: 17),
                            color: theme.colorScheme.onSurfaceVariant,
                            tooltip: 'Share file',
                            onPressed: () => _shareEntry(entry),
                          ),
                    chevron: entry.isDirectory ? null : false,
                    onTap: () => _openEntry(entry),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

class _NewFileDialog extends StatefulWidget {
  const _NewFileDialog();

  @override
  State<_NewFileDialog> createState() => _NewFileDialogState();
}

class _NewFileDialogState extends State<_NewFileDialog> {
  final _name = TextEditingController();

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  bool get _valid {
    final name = _name.text.trim();
    return name.isNotEmpty && !name.contains('/') && !name.contains('\\');
  }

  void _create() {
    if (!_valid) return;
    Navigator.of(context).pop(_name.text.trim());
  }

  @override
  Widget build(BuildContext context) {
    final invalidChars = _name.text.contains('/') || _name.text.contains('\\');
    return AlertDialog(
      title: const Text('New file'),
      content: TextField(
        controller: _name,
        autofocus: true,
        autocorrect: false,
        enableSuggestions: false,
        textInputAction: TextInputAction.done,
        onSubmitted: (_) => _create(),
        onChanged: (_) => setState(() {}),
        style: AppType.monoSmall(color: Theme.of(context).colorScheme.onSurface),
        decoration: InputDecoration(
          hintText: 'notes.txt',
          errorText: invalidChars ? 'File name e / use kora jabe na' : null,
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(onPressed: _valid ? _create : null, child: const Text('Create')),
      ],
    );
  }
}

/// Full-screen mono editor for one playground file.
class _PlaygroundEditorPage extends ConsumerStatefulWidget {
  const _PlaygroundEditorPage({required this.bridge, required this.path, this.initialContent});

  final LiteAgentBridge bridge;
  final String path;

  /// Set for a just-created file; null means load from the folder.
  final String? initialContent;

  @override
  ConsumerState<_PlaygroundEditorPage> createState() => _PlaygroundEditorPageState();
}

class _PlaygroundEditorPageState extends ConsumerState<_PlaygroundEditorPage> {
  final _text = TextEditingController();
  String _savedContent = '';
  bool _loading = true;
  bool _saving = false;
  String? _loadError;

  bool get _dirty => !_loading && _loadError == null && _text.text != _savedContent;

  @override
  void initState() {
    super.initState();
    _text.addListener(_onTextChanged);
    final initial = widget.initialContent;
    if (initial != null) {
      _text.text = initial;
      _savedContent = initial;
      _loading = false;
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) => _load());
    }
  }

  @override
  void dispose() {
    _text.removeListener(_onTextChanged);
    _text.dispose();
    super.dispose();
  }

  void _onTextChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    try {
      final content = await widget.bridge.readPlaygroundFile(ref.read(liteSettingsProvider), widget.path);
      if (!mounted) return;
      setState(() {
        _text.text = content;
        _savedContent = content;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        // Binary / oversized / unreadable files land here with the
        // backend's readable message.
        _loadError = liteReadableError(e);
        _loading = false;
      });
    }
  }

  Future<void> _save() async {
    if (!_dirty || _saving) return;
    setState(() => _saving = true);
    try {
      await widget.bridge.writePlaygroundFile(ref.read(liteSettingsProvider), widget.path, _text.text);
      if (!mounted) return;
      setState(() {
        _savedContent = _text.text;
        _saving = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Saved ${_baseName(widget.path)}')));
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Save failed: ${liteReadableError(e)}')));
    }
  }

  Future<bool> _confirmDiscard() async {
    final discard = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Unsaved changes'),
        content: Text('${_baseName(widget.path)} er changes save hoy nai. Discard kore ber hoba?'),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Keep editing')),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: FilledButton.styleFrom(
              backgroundColor: DshColors.of(context).danger,
              foregroundColor: DshColors.of(context).onDanger,
            ),
            child: const Text('Discard'),
          ),
        ],
      ),
    );
    return discard ?? false;
  }

  @override
  Widget build(BuildContext context) {
    final colors = DshColors.of(context);
    final name = _baseName(widget.path);
    return PopScope(
      canPop: !_dirty,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        final navigator = Navigator.of(context);
        if (await _confirmDiscard() && mounted) navigator.pop();
      },
      child: LitePage(
        title: name.length > 28 ? '${name.substring(0, 27)}…' : name,
        actions: [
          if (_dirty) ...[
            const LiteStatusChip(tone: LiteStatusTone.warn, label: 'Unsaved'),
            const SizedBox(width: 8),
          ],
          FilledButton.icon(
            onPressed: _dirty && !_saving ? _save : null,
            icon: _saving
                ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(AppIcons.write, size: 16),
            label: Text(_saving ? 'Saving…' : 'Save'),
          ),
        ],
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : _loadError != null
            ? Center(
                child: EmptyView(
                  icon: AppIcons.error,
                  title: 'Could not open file',
                  message: _loadError,
                  actionLabel: 'Retry',
                  onAction: () => setState(() {
                    _loading = true;
                    _loadError = null;
                    _load();
                  }),
                ),
              )
            : Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: DecoratedBox(
                  decoration: ShapeDecoration(
                    color: colors.codeWellBg,
                    shape: AppShape.outlined(colors.codeWellBorder, radius: AppShape.lg),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
                    child: TextField(
                      controller: _text,
                      expands: true,
                      maxLines: null,
                      minLines: null,
                      textAlignVertical: TextAlignVertical.top,
                      keyboardType: TextInputType.multiline,
                      autocorrect: false,
                      enableSuggestions: false,
                      style: AppType.mono(color: colors.codeWellFg),
                      decoration: const InputDecoration(
                        border: InputBorder.none,
                        hintText: 'Empty file',
                      ),
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}
