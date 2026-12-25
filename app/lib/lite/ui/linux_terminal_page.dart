import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../ui/theme/theme.dart';
import '../linux_env.dart';
import 'lite_widgets.dart';

/// Interactive-ish Ubuntu terminal: one command at a time through
/// PRoot (no PTY), with persistent history, cwd tracking for plain
/// `cd`, output copy and honest exit codes. Same Lite settings
/// styling as the rest of the app — no new design language.
class LiteLinuxTerminalPage extends StatefulWidget {
  const LiteLinuxTerminalPage({super.key});

  @override
  State<LiteLinuxTerminalPage> createState() => _LiteLinuxTerminalPageState();
}

class _Entry {
  _Entry(this.command, this.output, this.exitCode);
  final String command;
  final String output;
  final int exitCode;
}

class _LiteLinuxTerminalPageState extends State<LiteLinuxTerminalPage> {
  static const _historyKey = 'lite.linux_terminal_history';
  final _env = LinuxEnv();
  final _input = TextEditingController();
  final _scroll = ScrollController();
  final List<_Entry> _entries = [];
  List<String> _history = [];
  String _cwd = '/root/workspace';
  bool _running = false;
  bool? _ready;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_historyKey);
    if (raw != null) {
      try {
        _history = (jsonDecode(raw) as List).cast<String>();
      } catch (_) {}
    }
    final status = await _env.status();
    if (mounted) setState(() => _ready = status.ready);
  }

  Future<void> _saveHistory() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _historyKey, jsonEncode(_history.take(100).toList()));
  }

  void _scrollDown() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  Future<void> _run([String? preset]) async {
    final command = (preset ?? _input.text).trim();
    if (command.isEmpty || _running) return;
    _input.clear();
    if (command == 'clear') {
      setState(_entries.clear);
      return;
    }
    setState(() => _running = true);
    _history = [command, ..._history.where((h) => h != command)];
    await _saveHistory();
    try {
      // Plain `cd x` updates the tracked cwd; everything else runs
      // in it. `cd` alone goes to /root/workspace.
      final cd = RegExp(r'^cd(?:\s+(.+))?$').firstMatch(command);
      final effective = cd != null
          ? 'cd ${cd.group(1) ?? '/root/workspace'} && pwd'
          : command;
      final r = await _env.runCommand(effective,
          timeoutSec: 600, cwd: _cwd);
      final exit = (r['exitCode'] as num?)?.toInt() ?? -1;
      var output = '${r['output'] ?? ''}'.trimRight();
      if (cd != null && exit == 0) {
        final lines = output.split('\n');
        _cwd = lines.last.trim();
        output = '';
      }
      if (r['timedOut'] == true) output = '$output\n[timed out]';
      if (mounted) {
        setState(() => _entries.add(_Entry(command, output, exit)));
      }
    } catch (e) {
      if (mounted) setState(() => _entries.add(_Entry(command, '$e', -1)));
    } finally {
      if (mounted) setState(() => _running = false);
      _scrollDown();
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return LitePage(
      title: 'Linux Terminal',
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    _ready == false
                        ? 'Ubuntu install kora nai — Settings > Linux Environment theke install koro.'
                        : 'Ubuntu 24.04 · $_cwd · PTY nai, ekta kore command chole, apt slow hobe.',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant, height: 1.4),
                  ),
                ),
                IconButton(
                  tooltip: 'Copy all output',
                  icon: const Icon(Icons.copy_all_outlined, size: 20),
                  onPressed: _entries.isEmpty
                      ? null
                      : () => Clipboard.setData(ClipboardData(
                          text: _entries
                              .map((e) =>
                                  '\$ ${e.command}\n${e.output}\n[exit ${e.exitCode}]')
                              .join('\n\n'))),
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView(
              controller: _scroll,
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              children: [
                if (_history.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final h in _history.take(8))
                          ActionChip(
                            label: Text(h,
                                maxLines: 1, overflow: TextOverflow.ellipsis),
                            onPressed: _running ? null : () => _run(h),
                          ),
                      ],
                    ),
                  ),
                for (final e in _entries)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: SelectableText(
                                '\$ ${e.command}',
                                style: AppType.monoSmall(
                                    color: scheme.primary),
                              ),
                            ),
                            IconButton(
                              tooltip: 'Copy output',
                              icon: const Icon(Icons.copy_outlined, size: 16),
                              onPressed: () => Clipboard.setData(
                                  ClipboardData(text: e.output)),
                            ),
                          ],
                        ),
                        if (e.output.isNotEmpty)
                          SelectableText(
                            e.output,
                            style:
                                AppType.monoSmall(color: scheme.onSurface),
                          ),
                        Text(
                          '[exit ${e.exitCode}]',
                          style: AppType.monoSmall(
                              color: e.exitCode == 0
                                  ? scheme.onSurfaceVariant
                                  : scheme.error),
                        ),
                      ],
                    ),
                  ),
                if (_running) const LinearProgressIndicator(),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _input,
                    enabled: !_running && _ready == true,
                    autocorrect: false,
                    enableSuggestions: false,
                    style: AppType.monoSmall(color: scheme.onSurface),
                    decoration: InputDecoration(
                      hintText: 'ls -la / apt update / python3 --version',
                      prefixText: '\$ ',
                      border: const OutlineInputBorder(),
                    ),
                    onSubmitted: (_) => _run(),
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton(
                  onPressed:
                      _running || _ready != true ? null : () => _run(),
                  child: const Text('Run'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
