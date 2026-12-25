import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../ui/theme/theme.dart';
import 'agent_bridge.dart';
import 'lite_widgets.dart';

/// Build status for one project: push → build → APK steps, error log,
/// APK download + install (SettingsSection + tool-row step pattern).
class LiteBuildPage extends StatefulWidget {
  const LiteBuildPage({
    super.key,
    required this.bridge,
    required this.project,
    required this.settings,
    required this.onProjectUpdated,
  });

  final LiteAgentBridge bridge;
  final LiteProject project;
  final LiteSettings settings;
  final ValueChanged<LiteProject> onProjectUpdated;

  @override
  State<LiteBuildPage> createState() => _LiteBuildPageState();
}

class _LiteBuildPageState extends State<LiteBuildPage> {
  LiteBuildInfo? _info;
  bool _loading = true;
  bool _downloading = false;
  bool _installing = false;
  String? _actionError;

  LiteProject get _project => _info?.project ?? widget.project;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    setState(() => _loading = true);
    final info = await widget.bridge.loadBuildInfo(_project, widget.settings);
    if (!mounted) return;
    setState(() {
      _info = info;
      _loading = false;
    });
    widget.onProjectUpdated(info.project);
  }

  Future<void> _download() async {
    setState(() {
      _downloading = true;
      _actionError = null;
    });
    try {
      await widget.bridge.downloadApk(_project, widget.settings);
      if (!mounted) return;
      await _refresh();
    } catch (e) {
      if (!mounted) return;
      setState(() => _actionError = e.toString());
    } finally {
      if (mounted) setState(() => _downloading = false);
    }
  }

  Future<void> _install() async {
    final path = _info?.apkPath;
    if (path == null) return;
    setState(() {
      _installing = true;
      _actionError = null;
    });
    try {
      await widget.bridge.installApk(path);
    } on MissingPluginException {
      if (mounted) {
        setState(() => _actionError = 'APK installer is not available in this build. APK saved at:\n$path');
      }
    } on PlatformException catch (e) {
      if (mounted) {
        setState(() => _actionError = 'Could not open the installer: ${e.message ?? e.code}\nAPK saved at:\n$path');
      }
    } catch (e) {
      if (mounted) setState(() => _actionError = e.toString());
    } finally {
      if (mounted) setState(() => _installing = false);
    }
  }

  String _sizeLabel(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final info = _info;
    final project = _project;
    final (statusLabel, tone) = info == null ? liteBuildStatusOf(project) : (info.statusLabel, info.tone);
    final hasRepo = project.githubRepo != null;
    final buildDone = project.lastBuildStatus == 'success';
    final buildFailed = project.lastBuildStatus == 'failure';
    final buildRunning = project.lastBuildStatus == 'in_progress' || project.lastBuildStatus == 'queued';

    return LitePage(
      title: 'Build',
      actions: [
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
                : Icon(AppIcons.refresh, size: 20, color: Theme.of(context).colorScheme.onSurface),
          ),
        ),
      ],
      child: ListView(
        padding: const EdgeInsets.only(top: 4, bottom: 24),
        children: [
          LiteSettingsSection(
            title: project.name,
            children: [
              LiteSettingsTile(
                icon: AppIcons.folder,
                tint: 0,
                title: 'GitHub repo',
                subtitle: project.githubRepo ?? 'Not pushed yet — ask the agent to push',
                trailing: project.githubRepo == null ? null : const Icon(AppIcons.openExternal, size: 18),
                chevron: false,
                onTap: project.githubRepo == null
                    ? null
                    : () => launchUrl(
                        Uri.parse('https://github.com/${project.githubRepo}'),
                        mode: LaunchMode.externalApplication,
                      ),
              ),
              LiteSettingsTile(
                icon: AppIcons.working,
                tint: 1,
                title: 'Build er obostha',
                subtitle: info?.runId == null ? null : 'Actions run #${info!.runId}',
                trailing: LiteStatusChip(tone: tone, label: statusLabel),
                chevron: false,
                onTap: info?.runUrl == null
                    ? null
                    : () => launchUrl(Uri.parse(info!.runUrl!), mode: LaunchMode.externalApplication),
              ),
              if (info?.refreshError != null)
                LiteSettingsTile(
                  icon: AppIcons.warning,
                  tint: 3,
                  title: 'GitHub theke refresh holo na',
                  subtitle: info!.refreshError,
                  chevron: false,
                ),
            ],
          ),
          LiteSettingsSection(
            title: 'Step gula',
            children: [
              _StepRow(
                icon: AppIcons.uploadToHost,
                title: 'GitHub e push',
                state: hasRepo ? _StepState.done : _StepState.pending,
                detail: project.githubRepo,
              ),
              _StepRow(
                icon: AppIcons.working,
                title: 'Build APK (GitHub Actions)',
                state: buildDone
                    ? _StepState.done
                    : buildFailed
                    ? _StepState.failed
                    : buildRunning
                    ? _StepState.running
                    : _StepState.pending,
                detail: statusLabel,
              ),
              _StepRow(
                icon: AppIcons.download,
                title: 'Phone e APK',
                state: (info?.hasApk ?? false) ? _StepState.done : _StepState.pending,
                detail: info?.apkSizeBytes == null ? null : _sizeLabel(info!.apkSizeBytes!),
              ),
            ],
          ),
          if (info?.errorLog != null)
            LiteSettingsSection(
              title: 'Build error log',
              children: [
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: LiteCodeBlock(code: info!.errorLog!, maxHeight: 320),
                ),
              ],
            ),
          LiteSettingsSection(
            title: 'APK',
            footer: const Text(
              'Installing asks Android for permission to install from Lite Agent the first time.',
            ),
            children: [
              if (info?.hasApk ?? false) ...[
                LiteInfoRow(label: 'File', value: info!.apkPath!.split('/').last, mono: true),
                if (info.apkSizeBytes != null) LiteInfoRow(label: 'Size', value: _sizeLabel(info.apkSizeBytes!)),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                  child: Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: _downloading ? null : _download,
                          icon: _downloading
                              ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                              : const Icon(AppIcons.download, size: 18),
                          label: const Text('Abar download'),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: _installing ? null : _install,
                          icon: _installing
                              ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                              : const Icon(AppIcons.download, size: 18),
                          label: const Text('APK install koro'),
                        ),
                      ),
                    ],
                  ),
                ),
              ] else if (hasRepo)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                  child: FilledButton.icon(
                    onPressed: _downloading ? null : _download,
                    icon: _downloading
                        ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(AppIcons.download, size: 18),
                    label: Text(_downloading ? 'Downloading…' : 'Download APK'),
                  ),
                )
              else
                const LiteSettingsTile(
                  icon: AppIcons.info,
                  tint: 4,
                  title: 'Ekhono APK nai',
                  subtitle: 'Agent ke bolo: push kore build korbe, APK ekhane asbe.',
                  chevron: false,
                ),
              if (_actionError != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                  child: SelectableText(
                    _actionError!,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: DshColors.of(context).danger,
                      height: 1.55,
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

enum _StepState { done, running, failed, pending }

/// One build step, tool-row style: sm icon block, name, detail, status glyph.
class _StepRow extends StatelessWidget {
  const _StepRow({required this.icon, required this.title, required this.state, this.detail});

  final IconData icon;
  final String title;
  final _StepState state;
  final String? detail;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final (container, onContainer) = switch (state) {
      _StepState.done => (colors.successContainer, colors.onSuccessContainer),
      _StepState.failed => (colors.dangerContainer, colors.onDangerContainer),
      _StepState.running => (theme.colorScheme.primaryContainer, theme.colorScheme.onPrimaryContainer),
      _StepState.pending => (theme.colorScheme.surfaceContainerHigh, theme.colorScheme.onSurfaceVariant),
    };
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 52),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Row(
          children: [
            DecoratedBox(
              decoration: ShapeDecoration(
                color: container,
                shape: const RoundedSuperellipseBorder(borderRadius: AppShape.radiusSm),
              ),
              child: SizedBox.square(
                dimension: 32,
                child: Icon(icon, size: 17, color: onContainer),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(title, style: liteRowTitleStyle(context)),
                  if (detail != null && detail!.isNotEmpty)
                    Text(
                      detail!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            switch (state) {
              _StepState.done => Icon(AppIcons.success, size: 20, color: colors.success),
              _StepState.failed => Icon(AppIcons.error, size: 20, color: colors.danger),
              _StepState.running => SizedBox.square(
                dimension: 18,
                child: CircularProgressIndicator(strokeWidth: 2, color: theme.colorScheme.primary),
              ),
              _StepState.pending => Icon(AppIcons.pending, size: 20, color: colors.textDisabled),
            },
          ],
        ),
      ),
    );
  }
}
