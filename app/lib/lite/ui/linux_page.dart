import 'package:flutter/material.dart';

import '../../ui/theme/theme.dart';
import '../linux_env.dart';
import 'lite_widgets.dart';

/// Settings > Linux Environment (optional). Status, install/resume,
/// storage honesty, delete/reset. Chat works without this installed.
class LiteLinuxPage extends StatefulWidget {
  const LiteLinuxPage({super.key});

  @override
  State<LiteLinuxPage> createState() => _LiteLinuxPageState();
}

class _LiteLinuxPageState extends State<LiteLinuxPage> {
  final _env = LinuxEnv();
  LinuxStatus? _status;
  bool _working = false;
  String? _testOutput;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    try {
      final s = await _env.status();
      if (mounted) setState(() => _status = s);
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

  Future<void> _delete() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete Linux environment?'),
        content: const Text(
            'Ubuntu rootfs, workspace files inside Linux, and downloads '
            'will be removed. Chat and projects outside Linux stay.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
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
    return LitePage(
      title: 'Linux Environment',
      child: ListView(
        padding: const EdgeInsets.only(top: 4, bottom: 24),
        children: [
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
                  LinuxStage.ready => 'Linux ready',
                  LinuxStage.failed => 'Install problem / interrupted',
                  null => 'Checking…',
                  LinuxStage.notInstalled => 'Not installed',
                  _ => 'Installing: ${s!.stage.name}',
                },
                subtitle: (s?.message.isNotEmpty ?? false)
                    ? s!.message
                    : LinuxEnv.rootfsLabel,
                chevron: false,
              ),
              if (_working || (s?.busy ?? false))
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                  child: LinearProgressIndicator(value: s?.progress),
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
                            ? 'Resume / Repair'
                            : 'Install Ubuntu'),
                      ),
                    if (_working)
                      OutlinedButton(
                        onPressed: _env.cancel,
                        child: const Text('Cancel'),
                      ),
                    if (s?.ready ?? false)
                      FilledButton(
                        onPressed: _working ? null : _test,
                        child: const Text('Test shell'),
                      ),
                    if (s != null && s.stage != LinuxStage.notInstalled)
                      OutlinedButton(
                        onPressed: _working ? null : _delete,
                        child: const Text('Delete / Reset'),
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
          if ((s?.log.isNotEmpty ?? false))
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
          LiteSettingsSection(
            title: 'Storage & device',
            children: [
              LiteSettingsTile(
                icon: AppIcons.archive,
                tint: 2,
                title: 'Free space',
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
          LiteSettingsSection(
            title: 'Licenses',
            footer: const Text(
              'PRoot (GPL-2.0) + libtalloc (LGPL) + libandroid-shmem '
              '(BSD-style), unmodified Termux builds. Ubuntu base image '
              'official cdimages.ubuntu.com theke, SHA-256 verified. '
              'Source links LINUX_MODULE.md te repo te ache.',
            ),
            children: const [],
          ),
        ],
      ),
    );
  }
}
