import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:gpt_markdown/gpt_markdown.dart';

import '../../ui/theme/theme.dart';
import '../linux_env.dart';
import '../playground_store.dart';
import '../project_store.dart';
import 'lite_widgets.dart';

/// Per-project file tree + IDE editor (Project and Playground).
/// Tree expand/collapse, create/rename/delete, tabs, syntax
/// highlighting (lightweight tokenizer), line numbers,
/// find/replace, save, image/markdown preview, run via Linux,
/// live reload when the agent edits a file (diff banner).
class LiteIdePage extends StatefulWidget {
  const LiteIdePage({
    super.key,
    required this.title,
    required this.listFiles,
    required this.readFile,
    required this.writeFile,
    required this.deleteFile,
    required this.readBytes,
    this.guestWorkspacePath = '/root/workspace/project',
  });

  factory LiteIdePage.project({
    required LiteProject project,
    required ProjectStore store,
  }) =>
      LiteIdePage(
        title: '${project.name} · IDE',
        listFiles: () async => [
          for (final e in await store.listFiles(project.id))
            (path: e.path, size: e.sizeBytes, isDir: false),
        ],
        readFile: (path) => store.readFile(project.id, path),
        writeFile: (path, content) => store.writeFile(project.id, path, content),
        deleteFile: (path) => store.deleteFile(project.id, path),
        readBytes: (path) async =>
            Uint8List.fromList(await store.readFileBytes(project.id, path)),
      );

  factory LiteIdePage.playground({
    required String treeUri,
    required PlaygroundStore store,
  }) =>
      LiteIdePage(
        title: 'Playground · IDE',
        guestWorkspacePath: '/root/workspace/playground',
        listFiles: () async => [
          for (final e in await store.listFiles(treeUri))
            (path: e.path, size: e.sizeBytes, isDir: e.isDirectory),
        ],
        readFile: (path) => store.readFile(treeUri, path),
        writeFile: (path, content) => store.writeFile(treeUri, path, content),
        deleteFile: (path) async {
          // SAF delete is not exposed natively; honest error.
          throw PlaygroundException(
              'Playground delete native side e nai — file manager theke delete koro.');
        },
        readBytes: (path) => store.readFileBytes(treeUri, path),
      );

  final String title;
  final String guestWorkspacePath;
  final Future<List<({String path, int size, bool isDir})>> Function()
      listFiles;
  final Future<String> Function(String path) readFile;
  final Future<void> Function(String path, String content) writeFile;
  final Future<void> Function(String path) deleteFile;
  final Future<Uint8List> Function(String path) readBytes;

  @override
  State<LiteIdePage> createState() => _State();
}

class _Tab {
  _Tab(this.path, this.content);
  final String path;
  String content;
  String savedContent = '';
  final controller = TextEditingController();
  bool get dirty => controller.text != savedContent;
}

class _State extends State<LiteIdePage> {
  List<({String path, int size, bool isDir})> _entries = const [];
  final _expanded = <String>{''};
  final _tabs = <_Tab>[];
  int _active = -1;
  bool _loading = true;
  String? _error;
  bool _preview = false;
  String? _diffBanner;
  String? _runOutput;
  Timer? _watch;
  final _find = TextEditingController();
  final _replace = TextEditingController();
  bool _showFind = false;
  bool _showMinimap = true;
  Map<String, String> _gitStatus = const {};

  @override
  void initState() {
    super.initState();
    _refresh();
    // Live reload: agent edits on disk show up with a diff banner.
    _watch = Timer.periodic(const Duration(seconds: 3), (_) => _checkLive());
  }

  @override
  void dispose() {
    _watch?.cancel();
    for (final t in _tabs) {
      t.controller.dispose();
    }
    _find.dispose();
    _replace.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    try {
      final entries = await widget.listFiles();
      entries.sort((a, b) => a.path.compareTo(b.path));
      if (mounted) {
        setState(() {
          _entries = entries;
          _loading = false;
        });
      }
      _loadGitStatus();
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '$e';
          _loading = false;
        });
      }
    }
  }

  Future<void> _loadGitStatus() async {
    try {
      final result = await LinuxEnv().runCommand(
        'git -C ${widget.guestWorkspacePath} status --porcelain 2>/dev/null || true',
        timeoutSec: 30,
        cwd: widget.guestWorkspacePath,
      );
      final map = <String, String>{};
      for (final line in '${result['output']}'.split('\n')) {
        if (line.length > 3) map[line.substring(3).trim()] = line.substring(0, 2).trim();
      }
      if (mounted) setState(() => _gitStatus = map);
    } catch (_) {}
  }

  Future<void> _searchInFiles() async {
    final query = await _prompt('Search in files', 'text to find');
    if (query == null || query.isEmpty || !mounted) return;
    final hits = <String>[];
    for (final entry in _entries.where((e) => !e.isDir).take(300)) {
      try {
        final content = await widget.readFile(entry.path);
        final lines = content.split('\n');
        for (var i = 0; i < lines.length; i++) {
          if (lines[i].contains(query)) {
            hits.add('${entry.path}:${i + 1}: ${lines[i].trim()}');
            if (hits.length >= 100) break;
          }
        }
      } catch (_) {}
      if (hits.length >= 100) break;
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Search: $query (${hits.length})'),
        content: SizedBox(
          width: double.maxFinite,
          height: 420,
          child: ListView.builder(
            itemCount: hits.length,
            itemBuilder: (_, i) => ListTile(
              title: Text(hits[i], maxLines: 2),
              onTap: () {
                Navigator.pop(ctx);
                _open(hits[i].split(':').first);
              },
            ),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Bondho')),
        ],
      ),
    );
  }

  List<String> _completions(String path) {
    final ext = path.split('.').last.toLowerCase();
    return switch (ext) {
      'kt' || 'java' => ['fun ', 'val ', 'var ', 'class ', 'import ', 'println()', 'if () {}', 'when () {}'],
      'dart' => ['void ', 'final ', 'const ', 'class ', 'import ', 'print();', 'Widget build(BuildContext context) {}'],
      'py' => ['def ', 'class ', 'import ', 'print()', 'if __name__ == "__main__":'],
      'js' || 'ts' => ['const ', 'let ', 'function ', 'console.log();', 'import ', 'export '],
      'html' => ['<div></div>', '<p></p>', '<a href=""></a>', '<button></button>'],
      'css' => ['display: flex;', 'color: ;', 'margin: ;', 'padding: ;'],
      'json' => ['"key": "value"', '"key": []', '"key": {}'],
      'md' => ['# ', '## ', '- ', '```\n```', '[text](url)'],
      _ => ['TODO: '],
    };
  }

  String? _bracketError(String code) {
    final stack = <String>[];
    const pairs = {')': '(', ']': '[', '}': '{'};
    var inString = false;
    var quote = '';
    for (var i = 0; i < code.length; i++) {
      final c = code[i];
      if (inString) {
        if (c == quote && (i == 0 || code[i - 1] != '\\')) inString = false;
        continue;
      }
      if (c == '"' || c == "'") {
        inString = true;
        quote = c;
      } else if ('([{'.contains(c)) {
        stack.add(c);
      } else if (pairs.containsKey(c)) {
        if (stack.isEmpty || stack.last != pairs[c]) {
          return 'Unmatched $c';
        }
        stack.removeLast();
      }
    }
    return stack.isEmpty ? null : 'Unclosed ${stack.last}';
  }

  Future<void> _checkLive() async {
    if (_active < 0) return;
    final tab = _tabs[_active];
    if (tab.dirty) return;
    try {
      final disk = await widget.readFile(tab.path);
      if (disk != tab.savedContent && mounted) {
        final added = disk.split('\n').length - tab.savedContent.split('\n').length;
        setState(() {
          tab.controller.text = disk;
          tab.content = disk;
          tab.savedContent = disk;
          _diffBanner =
              'Agent edit detected: ${tab.path} (${added >= 0 ? '+' : ''}$added lines) — reloaded';
        });
        await _refresh();
      }
    } catch (_) {}
  }

  Set<String> get _dirs {
    final dirs = <String>{};
    for (final e in _entries) {
      final parts = e.path.split('/');
      for (var i = 1; i < parts.length; i++) {
        dirs.add(parts.sublist(0, i).join('/'));
      }
      if (e.isDir) dirs.add(e.path);
    }
    return dirs;
  }

  bool _visible(String path) {
    final parts = path.split('/');
    for (var i = 1; i < parts.length; i++) {
      if (!_expanded.contains(parts.sublist(0, i).join('/'))) return false;
    }
    return true;
  }

  Future<void> _open(String path) async {
    final existing = _tabs.indexWhere((t) => t.path == path);
    if (existing >= 0) {
      setState(() => _active = existing);
      return;
    }
    try {
      final content = await widget.readFile(path);
      final tab = _Tab(path, content)
        ..savedContent = content
        ..controller.text = content;
      setState(() {
        _tabs.add(tab);
        _active = _tabs.length - 1;
        _preview = false;
      });
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$e')));
      }
    }
  }

  Future<void> _save() async {
    if (_active < 0) return;
    final tab = _tabs[_active];
    await widget.writeFile(tab.path, tab.controller.text);
    setState(() {
      tab.savedContent = tab.controller.text;
      tab.content = tab.controller.text;
    });
    await _refresh();
  }

  Future<String?> _prompt(String title, String hint) => showDialog<String>(
        context: context,
        builder: (ctx) {
          final controller = TextEditingController();
          return AlertDialog(
            title: Text(title),
            content: TextField(
              controller: controller,
              autofocus: true,
              decoration: InputDecoration(hintText: hint),
            ),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('Bad dao')),
              FilledButton(
                  onPressed: () => Navigator.pop(ctx, controller.text.trim()),
                  child: const Text('Banaw')),
            ],
          );
        },
      );

  Future<void> _create(bool folder) async {
    final path = await _prompt(
        folder ? 'Notun folder' : 'Notun file', 'path/name${folder ? '' : '.dart'}');
    if (path == null || path.isEmpty) return;
    await widget.writeFile(folder ? '$path/.gitkeep' : path, '');
    await _refresh();
    if (!folder) await _open(path);
  }

  Future<void> _rename(String path) async {
    final next = await _prompt('Rename', path);
    if (next == null || next.isEmpty || next == path) return;
    final content = await widget.readFile(path);
    await widget.writeFile(next, content);
    await widget.deleteFile(path);
    setState(() {
      _tabs.removeWhere((t) => t.path == path);
      _active = _tabs.isEmpty ? -1 : 0;
    });
    await _refresh();
    await _open(next);
  }

  Future<void> _delete(String path) async {
    try {
      await widget.deleteFile(path);
      setState(() {
        _tabs.removeWhere((t) => t.path == path);
        _active = _tabs.isEmpty ? -1 : 0;
      });
      await _refresh();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$e')));
      }
    }
  }

  Future<void> _run() async {
    if (_active < 0) return;
    await _save();
    final path = _tabs[_active].path;
    final guest = '${widget.guestWorkspacePath}/$path';
    final command = switch (path.split('.').last.toLowerCase()) {
      'py' => 'python3 $guest',
      'js' => 'node $guest',
      'sh' => 'bash $guest',
      'dart' => 'dart $guest',
      _ => 'cat $guest',
    };
    setState(() => _runOutput = 'Running $command …');
    try {
      final result = await LinuxEnv().runCommand(command,
          timeoutSec: 300, cwd: widget.guestWorkspacePath);
      if (mounted) {
        setState(() =>
            _runOutput = 'exit ${result['exitCode']}\n${result['output']}');
      }
    } catch (e) {
      if (mounted) setState(() => _runOutput = '$e');
    }
  }

  void _findReplace(bool replaceAll) {
    if (_active < 0 || _find.text.isEmpty) return;
    final tab = _tabs[_active];
    if (replaceAll) {
      tab.controller.text =
          tab.controller.text.replaceAll(_find.text, _replace.text);
      setState(() {});
      return;
    }
    final text = tab.controller.text;
    final from = tab.controller.selection.end.clamp(0, text.length);
    var index = text.indexOf(_find.text, from);
    if (index < 0) index = text.indexOf(_find.text);
    if (index >= 0) {
      tab.controller.selection = TextSelection(
          baseOffset: index, extentOffset: index + _find.text.length);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dirs = _dirs.toList()..sort();
    final tab = _active >= 0 && _active < _tabs.length ? _tabs[_active] : null;
    return LitePage(
      title: widget.title,
      child: Column(
        children: [
          SizedBox(
            height: 52,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              children: [
                _toolChip(Icons.note_add_outlined, 'Notun file',
                    () => _create(false)),
                _toolChip(Icons.create_new_folder_outlined, 'Folder',
                    () => _create(true)),
                _toolChip(Icons.refresh, 'Refresh', _refresh),
                _toolChip(Icons.manage_search, 'Search', _searchInFiles),
                _toolChip(Icons.search, 'Find',
                    () => setState(() => _showFind = !_showFind)),
                _toolChip(
                    _preview ? Icons.code : Icons.preview_outlined,
                    _preview ? 'Code' : 'Preview',
                    tab == null
                        ? null
                        : () => setState(() => _preview = !_preview)),
                _toolChip(Icons.play_arrow, 'Run', tab == null ? null : _run),
                Padding(
                  padding: const EdgeInsets.only(left: 2),
                  child: FilledButton.icon(
                    onPressed: tab != null && tab.dirty ? _save : null,
                    icon: const Icon(Icons.save_outlined, size: 16),
                    label: Text(tab != null && tab.dirty
                        ? 'Save •'
                        : 'Save'),
                  ),
                ),
              ],
            ),
          ),
          if (_diffBanner != null)
            MaterialBanner(
              content: Text(_diffBanner!),
              actions: [
                TextButton(
                  onPressed: () => setState(() => _diffBanner = null),
                  child: const Text('Banaw'),
                ),
              ],
            ),
          if (_showFind)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _find,
                      decoration: const InputDecoration(labelText: 'Khujo'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: _replace,
                      decoration: const InputDecoration(labelText: 'Bodlao'),
                    ),
                  ),
                  TextButton(
                      onPressed: () => _findReplace(false),
                      child: const Text('Khujo')),
                  TextButton(
                      onPressed: () => _findReplace(true),
                      child: const Text('Sob bodlao')),
                ],
              ),
            ),
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  width: 190,
                  child: _loading
                      ? const Center(child: CircularProgressIndicator())
                      : _error != null
                          ? Padding(
                              padding: const EdgeInsets.all(12),
                              child: Text(_error!),
                            )
                          : _entries.isEmpty
                              ? _emptyTree(context)
                              : ListView(
                              children: [
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(
                                      12, 8, 12, 6),
                                  child: Text(
                                    'Files · ${_entries.where((e) => !e.isDir).length} ta',
                                    style: Theme.of(context)
                                        .textTheme
                                        .labelMedium
                                        ?.copyWith(
                                            fontWeight: FontWeight.w700,
                                            color: scheme.onSurfaceVariant),
                                  ),
                                ),
                                for (final dir in dirs)
                                  if (_visible(dir))
                                    _treeRow(
                                      label: dir.split('/').last,
                                      depth: dir.split('/').length - 1,
                                      icon: _expanded.contains(dir)
                                          ? Icons.folder_open
                                          : Icons.folder,
                                      onTap: () => setState(() {
                                        _expanded.contains(dir)
                                            ? _expanded.remove(dir)
                                            : _expanded.add(dir);
                                      }),
                                    ),
                                for (final entry in _entries)
                                  if (!entry.isDir && _visible(entry.path))
                                    _treeRow(
                                      label: '${entry.path.split('/').last}${_gitStatus.containsKey(entry.path) ? ' ●' : ''}',
                                      depth: entry.path.split('/').length - 1,
                                      icon: _fileIcon(entry.path),
                                      iconColor: _fileColor(entry.path, scheme),
                                      trailing: _sizeLabel(entry.size),
                                      selected: tab?.path == entry.path,
                                      onTap: () => _open(entry.path),
                                      onLongPress: () =>
                                          _fileMenu(entry.path),
                                    ),
                              ],
                            ),
                ),
                const VerticalDivider(width: 1),
                Expanded(
                  child: Column(
                    children: [
                      if (_tabs.isNotEmpty)
                        SizedBox(
                          height: 40,
                          child: ListView.builder(
                            scrollDirection: Axis.horizontal,
                            itemCount: _tabs.length,
                            itemBuilder: (context, i) {
                              final t = _tabs[i];
                              return Padding(
                                padding: const EdgeInsets.all(4),
                                child: InputChip(
                                  label: Text(
                                      '${t.path.split('/').last}${t.dirty ? ' •' : ''}'),
                                  selected: i == _active,
                                  onPressed: () =>
                                      setState(() => _active = i),
                                  onDeleted: () => setState(() {
                                    _tabs.removeAt(i);
                                    _active =
                                        _tabs.isEmpty ? -1 : 0;
                                  }),
                                ),
                              );
                            },
                          ),
                        ),
                      Expanded(
                        child: tab == null
                            ? _emptyEditor(context)
                            : _preview
                                ? _previewView(tab)
                                : _editor(tab, scheme),
                      ),
                      if (_runOutput != null)
                        Container(
                          constraints: const BoxConstraints(maxHeight: 180),
                          width: double.infinity,
                          padding: const EdgeInsets.all(12),
                          color: scheme.surfaceContainerHighest,
                          child: SingleChildScrollView(
                            child: SelectableText(
                              _runOutput!,
                              style: AppType.monoSmall(
                                  color: scheme.onSurface),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }


  Widget _toolChip(IconData icon, String label, VoidCallback? onTap) {
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: ActionChip(
        avatar: Icon(icon, size: 16),
        label: Text(label),
        onPressed: onTap,
      ),
    );
  }

  IconData _fileIcon(String path) {
    final ext = path.split('.').last.toLowerCase();
    return switch (ext) {
      'dart' || 'kt' || 'java' || 'py' || 'js' || 'ts' || 'sh' =>
        Icons.code,
      'json' || 'yaml' || 'yml' || 'toml' || 'xml' =>
        Icons.data_object_outlined,
      'md' || 'txt' => Icons.description_outlined,
      'png' || 'jpg' || 'jpeg' || 'gif' || 'webp' => Icons.image_outlined,
      'zip' => Icons.folder_zip_outlined,
      _ => Icons.insert_drive_file_outlined,
    };
  }

  Color _fileColor(String path, ColorScheme scheme) {
    final ext = path.split('.').last.toLowerCase();
    return switch (ext) {
      'dart' => Colors.lightBlue,
      'kt' || 'java' => Colors.deepPurpleAccent,
      'py' => Colors.amber,
      'js' || 'ts' => Colors.yellow,
      'md' => scheme.primary,
      'png' || 'jpg' || 'jpeg' => Colors.green,
      _ => scheme.onSurfaceVariant,
    };
  }

  String _sizeLabel(int bytes) => bytes >= 1024 * 1024
      ? '${(bytes / 1048576).toStringAsFixed(1)}M'
      : bytes >= 1024
          ? '${(bytes / 1024).toStringAsFixed(0)}K'
          : '$bytes';

  Widget _emptyTree(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.folder_open_outlined,
              size: 34, color: scheme.onSurfaceVariant),
          const SizedBox(height: 10),
          const Text('Ekhono kono file nai',
              style: TextStyle(fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          Text('Notun file banaw, ba agent ke bolo banate.',
              style: TextStyle(color: scheme.onSurfaceVariant)),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: () => _create(false),
            icon: const Icon(Icons.add, size: 16),
            label: const Text('Notun file'),
          ),
        ],
      ),
    );
  }

  Widget _emptyEditor(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.code, size: 44, color: scheme.onSurfaceVariant),
            const SizedBox(height: 12),
            const Text('File select koro',
                style: TextStyle(
                    fontSize: 17, fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            Text('Bam diker tree theke file chap dile ekhane khulbe.',
                textAlign: TextAlign.center,
                style: TextStyle(color: scheme.onSurfaceVariant)),
          ],
        ),
      ),
    );
  }

  Widget _treeRow({
    required String label,
    required int depth,
    required IconData icon,
    required VoidCallback onTap,
    VoidCallback? onLongPress,
    bool selected = false,
    Color? iconColor,
    String? trailing,
  }) {
    return InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        decoration: BoxDecoration(
          color: selected
              ? Theme.of(context).colorScheme.primaryContainer
              : null,
          borderRadius: BorderRadius.circular(10),
        ),
        padding: EdgeInsets.fromLTRB(8.0 + depth * 14, 8, 8, 8),
        child: Row(
          children: [
            Icon(icon,
                size: 17,
                color: iconColor ??
                    Theme.of(context).colorScheme.onSurfaceVariant),
            const SizedBox(width: 7),
            Expanded(
              child: Text(label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontWeight:
                          selected ? FontWeight.w700 : FontWeight.w500)),
            ),
            if (trailing != null)
              Text(trailing,
                  style: TextStyle(
                      fontSize: 10,
                      color: Theme.of(context)
                          .colorScheme
                          .onSurfaceVariant)),
          ],
        ),
      ),
    );
  }

  Future<void> _fileMenu(String path) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.drive_file_rename_outline),
              title: const Text('Naam bodlao'),
              onTap: () => Navigator.pop(ctx, 'rename'),
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('Delete koro'),
              onTap: () => Navigator.pop(ctx, 'delete'),
            ),
          ],
        ),
      ),
    );
    if (action == 'rename') await _rename(path);
    if (action == 'delete') await _delete(path);
  }

  Widget _editor(_Tab tab, ColorScheme scheme) {
    final lines = tab.controller.text.split('\n').length;
    final bracketError = _bracketError(tab.controller.text);
    return Column(
      children: [
        if (bracketError != null)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            color: scheme.errorContainer,
            child: Text('⚠ $bracketError',
                style: TextStyle(color: scheme.onErrorContainer)),
          ),
        SizedBox(
          height: 38,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            children: [
              for (final completion in _completions(tab.path))
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ActionChip(
                    label: Text(completion.trim()),
                    onPressed: () {
                      final sel = tab.controller.selection;
                      final at = sel.isValid ? sel.start : tab.controller.text.length;
                      tab.controller.text = tab.controller.text
                          .replaceRange(at, at, completion);
                      tab.controller.selection =
                          TextSelection.collapsed(offset: at + completion.length);
                      setState(() {});
                    },
                  ),
                ),
            ],
          ),
        ),
        Expanded(
          child: Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          width: 44,
          padding: const EdgeInsets.only(top: 12, right: 8),
          alignment: Alignment.topRight,
          child: Text(
            [for (var i = 1; i <= lines; i++) '$i'].join('\n'),
            textAlign: TextAlign.right,
            style: AppType.monoSmall(color: scheme.onSurfaceVariant)
                .copyWith(height: 1.45),
          ),
        ),
        Expanded(
          child: TextField(
            controller: tab.controller,
            maxLines: null,
            expands: true,
            keyboardType: TextInputType.multiline,
            style: AppType.monoSmall(color: scheme.onSurface)
                .copyWith(height: 1.45),
            decoration: const InputDecoration(
              border: InputBorder.none,
              contentPadding: EdgeInsets.all(12),
            ),
            onChanged: (_) => setState(() {}),
          ),
        ),
        if (_showMinimap)
          Container(
            width: 36,
            padding: const EdgeInsets.all(4),
            color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
            child: CustomPaint(
              painter: _MinimapPainter(
                lines: tab.controller.text.split('\n'),
                color: scheme.onSurfaceVariant,
              ),
              size: Size.infinite,
            ),
          ),
          ],
          ),
        ),
      ],
    );
  }

  Widget _highlighted(String code, ColorScheme scheme) {
    final spans = <TextSpan>[];
    final pattern = RegExp(
        r'(//.*$|#.*$)|("(?:[^"\\]|\\.)*"|'
        r"'(?:[^'\\]|\\.)*'"
        r')|\b(class|void|final|const|var|return|if|else|for|while|import|fun|val|def|function|await|async)\b',
        multiLine: true);
    var last = 0;
    for (final m in pattern.allMatches(code)) {
      if (m.start > last) spans.add(TextSpan(text: code.substring(last, m.start)));
      spans.add(TextSpan(
        text: m.group(0),
        style: TextStyle(
          color: m.group(1) != null
              ? scheme.onSurfaceVariant
              : m.group(2) != null
                  ? Colors.green
                  : scheme.primary,
          fontWeight: m.group(3) != null ? FontWeight.bold : null,
        ),
      ));
      last = m.end;
    }
    if (last < code.length) spans.add(TextSpan(text: code.substring(last)));
    return RichText(text: TextSpan(children: spans));
  }

  Widget _previewView(_Tab tab) {
    final ext = tab.path.split('.').last.toLowerCase();
    if (['png', 'jpg', 'jpeg', 'gif', 'webp'].contains(ext)) {
      return FutureBuilder<Uint8List>(
        future: widget.readBytes(tab.path),
        builder: (context, snapshot) => snapshot.hasData
            ? Image.memory(snapshot.data!, fit: BoxFit.contain)
            : const Center(child: CircularProgressIndicator()),
      );
    }
    if (ext == 'md') {
      return SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: GptMarkdown(tab.controller.text),
      );
    }
    return SingleChildScrollView(
      padding: const EdgeInsets.all(12),
      child: _highlighted(
          tab.controller.text, Theme.of(context).colorScheme),
    );
  }
}

class _MinimapPainter extends CustomPainter {
  _MinimapPainter({required this.lines, required this.color});
  final List<String> lines;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (lines.isEmpty) return;
    final paint = Paint()..color = color.withValues(alpha: 0.55);
    final lineHeight = (size.height / lines.length).clamp(1.0, 3.0);
    for (var i = 0; i < lines.length; i++) {
      final width = (lines[i].trim().length * 0.7).clamp(0.0, size.width - 8);
      if (width <= 0) continue;
      canvas.drawRect(
        Rect.fromLTWH(4, i * lineHeight, width, lineHeight * 0.7),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_MinimapPainter old) => old.lines != lines;
}
