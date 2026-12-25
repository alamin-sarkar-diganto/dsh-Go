import 'package:flutter/material.dart';

import '../../ui/theme/theme.dart';
import '../linux_env.dart';
import '../opencode.dart';
import 'linux_terminal_page.dart';
import 'lite_widgets.dart';

/// Settings > Linux Environment (optional). Status, install/resume,
/// storage honesty, delete/reset. Chat works without this installed.
/// [mode]: 'all' | 'linux' (Ubuntu/terminal/storage only) |
/// 'package' (package packs only, alada tab). [embedded] = no scaffold.
class LiteLinuxPage extends StatefulWidget {
  const LiteLinuxPage({super.key, this.mode = 'all', this.embedded = false});
  final String mode;
  final bool embedded;

  @override
  State<LiteLinuxPage> createState() => _LiteLinuxPageState();
}

class _LiteLinuxPageState extends State<LiteLinuxPage> {
  final _env = LinuxEnv();
  LinuxStatus? _status;
  bool _working = false;
  String? _testOutput;
  // Multi download: prottek pack er alada job/progress/log.
  final _packJobs = <String, PackProgress>{};
  final _packLogs = <String, String>{};
  Map<String, bool> _packInstalled = const {};
  bool _opencodeBusy = false;
  bool _opencodeInstalled = false;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _installOpenCode() async {
    if (_opencodeBusy) return;
    setState(() {
      _opencodeBusy = true;
      _packJobs['opencode'] = const PackProgress();
      _packLogs['opencode'] = 'Downloading OpenCode v${OpenCodeEngine.version} (127.6 MB)…';
    });
    try {
      final r = await OpenCodeEngine().install(
        onProgress: (prog) {
          if (mounted) setState(() => _packJobs['opencode'] = prog);
        },
        onLog: (line) {
          if (mounted) setState(() => _packLogs['opencode'] = line);
        },
      );
      if (mounted) {
        setState(() {
          _opencodeInstalled = r['exitCode'] == 0;
          _packLogs['opencode'] = 'exit ${r['exitCode']}\n${r['output']}'.trim();
        });
      }
    } catch (e) {
      if (mounted) setState(() => _packLogs['opencode'] = '$e');
    } finally {
      if (mounted) {
        setState(() {
          _opencodeBusy = false;
          _packJobs.remove('opencode');
        });
      }
      await _refresh();
    }
  }

  Future<void> _refresh() async {
    try {
      final s = await _env.status();
      final oc = await OpenCodeEngine().isInstalled();
      final installed =
          (s.ready) ? await _env.packInstalled() : <String, bool>{};
      if (mounted) {
        setState(() {
          _status = s;
          _opencodeInstalled = oc;
          _packInstalled = installed;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() =>
            _status = LinuxStatus(stage: LinuxStage.failed, message: '$e'));
      }
    }
  }

  Future<void> _install() async {
    if (_working) return;
    setState(() {
      _working = true;
      _testOutput = null;
    });
    try {
      await _env.install((s) {
        if (mounted) setState(() => _status = s);
      });
    } catch (_) {
      // Status already shows the failure; Resume / Repair stays available.
    } finally {
      if (mounted) setState(() => _working = false);
      await _refresh();
    }
  }

  Future<void> _test() async {
    setState(() => _testOutput = 'Running…');
    try {
      final r = await _env.runCommand(
          'uname -a; cat /etc/os-release | head -2; echo workspace:; ls /root/workspace',
          timeoutSec: 60);
      if (mounted) {
        setState(() => _testOutput =
            'exit ${r['exitCode']}\n${r['output']}'.trim());
      }
    } catch (e) {
      if (mounted) setState(() => _testOutput = '$e');
    }
  }

  Future<void> _installPack(String packId) async {
    if (_packJobs.containsKey(packId)) return;
    setState(() {
      _packJobs[packId] = const PackProgress();
      _packLogs[packId] =
          'Download shuru… ek sathe aro pack o namate parba.';
    });
    try {
      final r = await _env.installPack(packId, onLog: (line) {
        if (mounted) setState(() => _packLogs[packId] = line);
      }, onProgress: (prog) {
        if (mounted) setState(() => _packJobs[packId] = prog);
      });
      if (mounted) {
        setState(() => _packLogs[packId] = r['exitCode'] == -2
            ? 'Stop kora hoise.'
            : 'exit ${r['exitCode']}\n${r['output']}'.trim());
      }
    } catch (e) {
      if (mounted) setState(() => _packLogs[packId] = '$e');
    } finally {
      if (mounted) setState(() => _packJobs.remove(packId));
      await _refresh();
    }
  }

  Future<void> _stopPack(String packId) async {
    setState(() => _packLogs[packId] = 'Stop hocche…');
    await _env.stopPack(packId);
  }

  Future<void> _deletePack(String packId, String label) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('$label delete korba?'),
        content: const Text(
            'Package gula Ubuntu theke remove hoye jabe, storage '
            'khali hobe. Pore abar install korte parba.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Bad dao')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Delete')),
        ],
      ),
    );
    if (ok != true || _packJobs.containsKey(packId)) return;
    setState(() {
      _packJobs[packId] = const PackProgress(stage: 'setup');
      _packLogs[packId] = '$label delete hocche…';
    });
    try {
      final r = await _env.deletePack(packId, onLog: (line) {
        if (mounted) setState(() => _packLogs[packId] = line);
      });
      if (mounted) {
        setState(() => _packLogs[packId] =
            'Delete sesh (exit ${r['exitCode']})');
      }
    } catch (e) {
      if (mounted) setState(() => _packLogs[packId] = '$e');
    } finally {
      if (mounted) setState(() => _packJobs.remove(packId));
      await _refresh();
    }
  }

  Future<void> _delete() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Linux environment delete korba?'),
        content: const Text(
            'Ubuntu, Linux er vitore workspace file ar download sob '
            'muche jabe. Chat ar baire project thakbe.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Bad dao')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Delete')),
        ],
      ),
    );
    if (ok != true) return;
    await _env.deleteAll();
    if (mounted) setState(() => _testOutput = null);
    await _refresh();
  }

  String _gb(int bytes) => '${(bytes / 1e9).toStringAsFixed(2)} GB';

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final s = _status;
    final body = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.mode != 'package')
          LiteSettingsSection(
            title: 'Ubuntu 24.04 (optional)',
            footer: const Text(
              'Optional module. Chat, projects ar Playground Linux charai '
              'chole. Install korle phone er vitore real Ubuntu shell paba '
              '(PRoot, root lage na). Honest limit: prothom install e '
              '~1.2 GB+ storage lagbe, apt/npm slow hobe, Docker/systemd '
              'cholbe na.',
            ),
            children: [
              LiteSettingsTile(
                icon: AppIcons.terminal,
                tint: 1,
                title: switch (s?.stage) {
                  LinuxStage.ready => 'Linux ready ache',
                  LinuxStage.failed => 'Install problem / majhkhane theme gese',
                  null => 'Check hocche…',
                  LinuxStage.notInstalled => 'Install kora nai',
                  _ => 'Install hocche: ${s!.stage.name}',
                },
                subtitle: (s?.message.isNotEmpty ?? false)
                    ? s!.message
                    : LinuxEnv.rootfsLabel,
                chevron: false,
              ),
              if (_working || (s?.busy ?? false))
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                  child: _ProgressBlock(
                    percent: s?.progress,
                    stage: s?.stage.name ?? 'install',
                    speedBps: s?.speedBps ?? 0,
                    downloadedBytes: s?.downloadedBytes ?? 0,
                    totalBytes: s?.totalBytes ?? 0,
                    elapsedSec: s?.elapsedSec ?? 0,
                    etaSec: s?.etaSec,
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                child: Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  children: [
                    if (!(s?.ready ?? false))
                      FilledButton(
                        onPressed: _working ? null : _install,
                        child: Text(s?.stage == LinuxStage.failed
                            ? 'Resume / Repair koro'
                            : 'Ubuntu install koro'),
                      ),
                    if (_working)
                      OutlinedButton(
                        onPressed: _env.cancel,
                        child: const Text('Bad dao'),
                      ),
                    if (s?.ready ?? false)
                      FilledButton(
                        onPressed: _working ? null : _test,
                        child: const Text('Shell test koro'),
                      ),
                    if (s != null && s.stage != LinuxStage.notInstalled)
                      OutlinedButton(
                        onPressed: _working ? null : _delete,
                        child: const Text('Delete / Reset koro'),
                      ),
                  ],
                ),
              ),
              if (_testOutput case final out?)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: SelectableText(
                    out,
                    style: AppType.monoSmall(color: scheme.onSurface),
                  ),
                ),
            ],
          ),
          if ((s?.ready ?? false) && widget.mode != 'package')
            LiteSettingsSection(
              title: 'Terminal ar agent tool',
              footer: const Text(
                'Agent ekhon run_linux_command tool diye Ubuntu te real '
                'command chalate pare. Project sync hoy '
                '/root/workspace/project, Playground '
                '/root/workspace/playground (text file, run er por '
                'sync back; delete propagate hoy na). Risky command e '
                'ask mode e age approval chaibe.',
              ),
              children: [
                LiteSettingsTile(
                  icon: AppIcons.terminal,
                  tint: 1,
                  title: 'Terminal kholo',
                  subtitle: 'Command chalaw · history · output copy',
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const LiteLinuxTerminalPage(),
                    ),
                  ),
                ),
              ],
            ),
          if ((s?.ready ?? false) && widget.mode != 'linux')
            LiteSettingsSection(
              title: 'Package pack',
              footer: const Text(
                'Ek sathe koyekta pack download korte parba, prottektar '
                'alada progress/speed, Stop button ache. Install ekta '
                'ekta kore boshe (dpkg lock). Installed pack Delete '
                'kora jay. PRoot e apt slow hote pare.',
              ),
              children: [
                LiteSettingsTile(
                  icon: AppIcons.terminal,
                  tint: 1,
                  title: 'OpenCode v${OpenCodeEngine.version}',
                  subtitle: _opencodeInstalled
                      ? 'Installed — Settings > Agent Engine e enable koro.'
                      : 'AI coding agent Ubuntu-r vitore, same project. Optional · 127.6 MB · SHA-256 verified',
                  trailing: _opencodeBusy
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : null,
                  chevron: false,
                  onTap: _opencodeBusy ? null : _installOpenCode,
                ),
                if (_packJobs['opencode'] case final prog?)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
                    child: _ProgressBlock(
                      percent: prog.percent,
                      stage: prog.stage,
                      speedBps: prog.speedBps,
                      downloadedBytes: prog.downloadedBytes,
                      totalBytes: prog.totalBytes,
                      elapsedSec: prog.elapsedSec,
                      etaSec: prog.etaSec,
                      detail: prog.detail,
                    ),
                  ),
                for (final pack in LinuxEnv.packagePacks.entries) ...[
                  LiteSettingsTile(
                    icon: AppIcons.archive,
                    tint: 2,
                    title: pack.value.label,
                    subtitle: _packJobs.containsKey(pack.key)
                        ? 'Download/install cholche…'
                        : _packInstalled[pack.key] == true
                            ? 'Installed ✓ · ${pack.value.packages}'
                            : '${pack.value.description}\n${pack.value.packages}',
                    trailing: _packJobs.containsKey(pack.key)
                        ? OutlinedButton.icon(
                            onPressed: () => _stopPack(pack.key),
                            icon: const Icon(Icons.stop, size: 14),
                            label: const Text('Stop'),
                          )
                        : _packInstalled[pack.key] == true
                            ? IconButton(
                                icon: const Icon(Icons.delete_outline),
                                tooltip: 'Delete pack',
                                onPressed: () =>
                                    _deletePack(pack.key, pack.value.label),
                              )
                            : const Icon(Icons.download_outlined),
                    chevron: false,
                    onTap: _packJobs.containsKey(pack.key)
                        ? null
                        : () => _installPack(pack.key),
                  ),
                  if (_packJobs[pack.key] case final prog?)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 6, 16, 4),
                      child: _ProgressBlock(
                        percent: prog.percent,
                        stage: prog.stage,
                        speedBps: prog.speedBps,
                        downloadedBytes: prog.downloadedBytes,
                        totalBytes: prog.totalBytes,
                        elapsedSec: prog.elapsedSec,
                        etaSec: prog.etaSec,
                        detail: prog.detail,
                      ),
                    ),
                  if (_packLogs[pack.key] case final log?)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                      child: SelectableText(
                        log,
                        maxLines: 4,
                        style: AppType.monoSmall(
                            color:
                                Theme.of(context).colorScheme.onSurface),
                      ),
                    ),
                ],
                if (_packLogs['opencode'] case final log?)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                    child: SelectableText(
                      log,
                      maxLines: 4,
                      style: AppType.monoSmall(
                          color: Theme.of(context).colorScheme.onSurface),
                    ),
                  ),
              ],
            ),
          if (widget.mode == 'package' && !(s?.ready ?? false))
            LiteSettingsSection(
              title: 'Package pack',
              footer: const Text(
                  'Package install korte age Linux tab theke Ubuntu '
                  'install koro. Ubuntu ready hole ekhane Python, Node, '
                  'Git, Build tools, Android pack paba.'),
              children: const [],
            ),
          if ((s?.log.isNotEmpty ?? false) && widget.mode != 'package')
            LiteSettingsSection(
              title: 'Install log',
              footer: const Text(
                  'Problem hole ei log er screenshot pathalei hobe — '
                  'stage ar entry shoho thake.'),
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                  child: SelectableText(
                    s!.log,
                    style: AppType.monoSmall(color: scheme.onSurface),
                  ),
                ),
              ],
            ),
          if (widget.mode != 'package')
          LiteSettingsSection(
            title: 'Storage ar device',
            children: [
              LiteSettingsTile(
                icon: AppIcons.archive,
                tint: 2,
                title: 'Khali jayga',
                subtitle: s == null
                    ? '…'
                    : '${_gb(s.freeBytes)} free · Linux uses ${_gb(s.rootfsBytes)} · install gate 1.20 GB',
                chevron: false,
              ),
              LiteSettingsTile(
                icon: AppIcons.terminal,
                tint: 3,
                title: 'Device',
                subtitle: s == null
                    ? '…'
                    : 'arm64: ${s.arm64 ? 'yes' : 'no'} · PRoot bundled: ${s.prootPresent ? 'yes' : 'no'}',
                chevron: false,
              ),
              LiteSettingsTile(
                icon: AppIcons.done,
                tint: 4,
                title: 'Battery exemption',
                subtitle: (s?.batteryExempt ?? false)
                    ? 'Allowed — long installs/runs background e bachbe'
                    : 'Not allowed — long install background e bondho hote pare. Tap to allow.',
                chevron: !(s?.batteryExempt ?? false),
                onTap: (s?.batteryExempt ?? false)
                    ? null
                    : () async {
                        await _env.requestBatteryExemption();
                        await _refresh();
                      },
              ),
            ],
          ),
          if (widget.mode != 'package')
          LiteSettingsSection(
            title: 'License',
            footer: const Text(
              'PRoot (GPL-2.0) + libtalloc (LGPL) + libandroid-shmem '
              '(BSD-style), unmodified Termux builds. Ubuntu base image '
              'official cdimages.ubuntu.com theke, SHA-256 verified. '
              'Source links LINUX_MODULE.md te repo te ache.',
            ),
            children: const [],
          ),
        ],
      );
    if (widget.embedded) return body;
    return LitePage(
      title: 'Linux Environment',
      child: ListView(
        padding: const EdgeInsets.only(top: 4, bottom: 24),
        children: [body],
      ),
    );
  }
}

/// Animated install progress: bar + % + speed + size + stage +
/// elapsed/ETA. Indeterminate (animated) when percent is unknown.
class _ProgressBlock extends StatelessWidget {
  const _ProgressBlock({
    required this.percent,
    required this.stage,
    required this.speedBps,
    required this.downloadedBytes,
    required this.totalBytes,
    required this.elapsedSec,
    this.etaSec,
    this.detail = '',
  });

  final double? percent;
  final String stage;
  final double speedBps;
  final int downloadedBytes;
  final int totalBytes;
  final int elapsedSec;
  final int? etaSec;
  final String detail;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final pct = percent == null ? null : (percent! * 100).clamp(0, 100);
    final stageLabel = switch (stage) {
      'download' => 'Downloading',
      'unpack' => 'Unpacking',
      'setup' => 'Setting up',
      'prepare' => 'Preparing',
      'done' => 'Done',
      'extract' => 'Extracting',
      'verify' => 'Verifying',
      'configure' => 'Configuring',
      'smokeTest' => 'Smoke test',
      _ => stage,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            SizedBox.square(
              dimension: 16,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                value: percent,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                pct == null
                    ? '$stageLabel…'
                    : '$stageLabel · ${pct.toStringAsFixed(0)}%',
                style: Theme.of(context).textTheme.bodyMedium,
              ),
            ),
            Text(
              LinuxEnv.formatSpeed(speedBps),
              style: AppType.monoSmall(color: scheme.primary),
            ),
          ],
        ),
        const SizedBox(height: 8),
        TweenAnimationBuilder<double>(
          tween: Tween(end: percent ?? 0),
          duration: const Duration(milliseconds: 600),
          builder: (context, value, _) => LinearProgressIndicator(
            value: percent == null ? null : value.clamp(0, 1),
            minHeight: 6,
            borderRadius: BorderRadius.circular(3),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          [
            if (totalBytes > 0)
              '${LinuxEnv.formatBytes(downloadedBytes)} / '
                  '${LinuxEnv.formatBytes(totalBytes)}',
            'elapsed ${LinuxEnv.formatDuration(elapsedSec)}',
            if (etaSec != null) 'ETA ${LinuxEnv.formatDuration(etaSec!)}',
          ].join(' · '),
          style: AppType.monoSmall(color: scheme.onSurfaceVariant),
        ),
        if (detail.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(
            detail,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppType.monoSmall(color: scheme.onSurfaceVariant),
          ),
        ],
      ],
    );
  }
}
