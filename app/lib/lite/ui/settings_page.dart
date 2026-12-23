import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../ui/theme/theme.dart';
import 'agent_bridge.dart';
import 'appearance.dart';
import 'lite_widgets.dart';
import 'model_picker.dart';

/// Settings: Gemini key, GitHub token, model, owner, approval mode,
/// appearance, about — SettingsSection/Tile pattern throughout.
class LiteSettingsPage extends ConsumerStatefulWidget {
  const LiteSettingsPage({super.key, required this.bridge});

  final LiteAgentBridge bridge;

  @override
  ConsumerState<LiteSettingsPage> createState() => _LiteSettingsPageState();
}

class _LiteSettingsPageState extends ConsumerState<LiteSettingsPage> {
  final _geminiKey = TextEditingController();
  final _githubToken = TextEditingController();
  final _modelId = TextEditingController();
  final _githubOwner = TextEditingController();
  bool _seeded = false;
  bool _showGeminiKey = false;
  bool _showGithubToken = false;
  bool _testingToken = false;
  String? _tokenTestResult;
  bool _tokenTestOk = false;
  bool _fetchingModels = false;
  String? _fetchModelsResult;
  bool _fetchModelsOk = false;

  @override
  void dispose() {
    _geminiKey.dispose();
    _githubToken.dispose();
    _modelId.dispose();
    _githubOwner.dispose();
    super.dispose();
  }

  void _seed(LiteSettings settings) {
    if (_seeded || !settings.loaded) return;
    _seeded = true;
    _geminiKey.text = settings.geminiApiKey;
    _githubToken.text = settings.githubToken;
    _modelId.text = settings.modelId;
    _githubOwner.text = settings.githubOwner;
  }

  void _saved(String what) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$what saved')));
  }

  Future<void> _testToken() async {
    final token = _githubToken.text.trim();
    if (token.isEmpty) {
      setState(() {
        _tokenTestResult = 'Paste a GitHub token first.';
        _tokenTestOk = false;
      });
      return;
    }
    setState(() {
      _testingToken = true;
      _tokenTestResult = null;
    });
    try {
      // Save first so the tested token is the stored token.
      final controller = ref.read(liteSettingsProvider.notifier);
      await controller.setGithubToken(token);
      final login = await widget.bridge.testGithubToken(token);
      await controller.setGithubOwner(login);
      if (!mounted) return;
      setState(() {
        _githubOwner.text = login;
        _tokenTestResult = 'Token works. Signed in as $login.';
        _tokenTestOk = true;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _tokenTestResult = 'Token test failed: $e';
        _tokenTestOk = false;
      });
    } finally {
      if (mounted) setState(() => _testingToken = false);
    }
  }

  Future<void> _openModelPicker() async {
    await showLiteModelPicker(context, bridge: widget.bridge, apiKey: _geminiKey.text);
    if (!mounted) return;
    // Keep the advanced manual field in sync with the picked model.
    setState(() => _modelId.text = ref.read(liteSettingsProvider).modelId);
  }

  Future<void> _openThinkingPicker() async {
    final current = ref.read(liteSettingsProvider).thinkingLevel;
    final picked = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('Thinking level'),
        children: [
          for (final level in LiteSettings.thinkingLevels)
            SimpleDialogOption(
              onPressed: () => Navigator.of(context).pop(level),
              child: Row(
                children: [
                  Expanded(child: Text(_thinkingLabel(level))),
                  if (level == current)
                    Icon(AppIcons.done, size: 18, color: DshColors.of(context).success),
                ],
              ),
            ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    await ref.read(liteSettingsProvider.notifier).setThinkingLevel(picked);
  }

  static String _thinkingLabel(String level) => switch (level) {
    'off' => 'Off',
    'minimal' => 'Minimal',
    'low' => 'Low',
    'medium' => 'Medium',
    'high' => 'High',
    'xhigh' => 'Extra high',
    'max' => 'Max',
    _ => level,
  };

  Future<void> _fetchModels() async {
    final key = _geminiKey.text.trim();
    if (key.isEmpty) {
      setState(() {
        _fetchModelsResult = 'Settings e Gemini API key bosaw age';
        _fetchModelsOk = false;
      });
      return;
    }
    setState(() {
      _fetchingModels = true;
      _fetchModelsResult = null;
    });
    try {
      // Save first so the fetched list matches the stored key.
      final controller = ref.read(liteSettingsProvider.notifier);
      await controller.setGeminiApiKey(key);
      final models = await widget.bridge.fetchGeminiModels(key);
      await controller.setFetchedModelIds([for (final model in models) model.id]);
      if (!mounted) return;
      setState(() {
        _fetchModelsResult = '${models.length} models fetched';
        _fetchModelsOk = true;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _fetchModelsResult = liteReadableError(e);
        _fetchModelsOk = false;
      });
    } finally {
      if (mounted) setState(() => _fetchingModels = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(liteSettingsProvider);
    final appearance = ref.watch(liteAppearanceProvider);
    _seed(settings);
    final controller = ref.read(liteSettingsProvider.notifier);
    final colors = DshColors.of(context);

    return LitePage(
      title: 'Settings',
      child: ListView(
        padding: const EdgeInsets.only(top: 4, bottom: 24),
        children: [
          LiteSettingsSection(
            title: 'Gemini',
            footer: const Text(
              'Your own Google AI Studio key. Stored in Android secure storage on this phone only.',
            ),
            children: [
              _SecretField(
                label: 'Gemini API key',
                controller: _geminiKey,
                hint: 'AIza…',
                obscure: !_showGeminiKey,
                onToggleObscure: () => setState(() => _showGeminiKey = !_showGeminiKey),
                saved: settings.hasGeminiKey,
                onSave: () async {
                  await controller.setGeminiApiKey(_geminiKey.text);
                  if (mounted) _saved('Gemini API key');
                },
              ),
              LiteSettingsTile(
                icon: AppIcons.model,
                tint: 0,
                title: 'Model',
                subtitle: settings.modelId,
                onTap: _openModelPicker,
              ),
              LiteSettingsTile(
                icon: AppIcons.tip,
                tint: 4,
                title: 'Thinking',
                subtitle: _thinkingLabel(settings.thinkingLevel),
                onTap: _openThinkingPicker,
              ),
              LiteSettingsTile(
                icon: AppIcons.refresh,
                tint: 1,
                title: 'Fetch models',
                subtitle:
                    _fetchModelsResult ??
                    (settings.fetchedModelIds.isNotEmpty
                        ? '${settings.fetchedModelIds.length} models fetched'
                        : 'Key diye live model list ano'),
                trailing: _fetchingModels
                    ? const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : Icon(
                        _fetchModelsResult == null
                            ? AppIcons.disclosure
                            : _fetchModelsOk
                            ? AppIcons.success
                            : AppIcons.error,
                        size: 18,
                        color: _fetchModelsResult == null
                            ? colors.textTertiary
                            : _fetchModelsOk
                            ? colors.success
                            : colors.danger,
                      ),
                chevron: false,
                onTap: _fetchingModels ? null : _fetchModels,
              ),
              _TextFieldRow(
                label: 'Model ID (advanced)',
                controller: _modelId,
                hint: LiteSettings.defaultModelId,
                onSave: () async {
                  await controller.setModelId(_modelId.text);
                  if (mounted) _saved('Model');
                },
              ),
            ],
          ),
          LiteSettingsSection(
            title: 'GitHub',
            footer: const Text(
              'Classic personal access token with repo + workflow scopes. '
              'Projects are pushed to your account and built with GitHub Actions.',
            ),
            children: [
              _SecretField(
                label: 'GitHub token',
                controller: _githubToken,
                hint: 'ghp_…',
                obscure: !_showGithubToken,
                onToggleObscure: () => setState(() => _showGithubToken = !_showGithubToken),
                saved: settings.hasGithubToken,
                onSave: () async {
                  await controller.setGithubToken(_githubToken.text);
                  if (mounted) _saved('GitHub token');
                },
              ),
              _TextFieldRow(
                label: 'GitHub owner',
                controller: _githubOwner,
                hint: 'your-username',
                onSave: () async {
                  await controller.setGithubOwner(_githubOwner.text);
                  if (mounted) _saved('GitHub owner');
                },
              ),
              LiteSettingsTile(
                icon: AppIcons.testConnection,
                tint: 2,
                title: 'Test token',
                subtitle: _tokenTestResult,
                trailing: _testingToken
                    ? const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : Icon(
                        _tokenTestResult == null
                            ? AppIcons.disclosure
                            : _tokenTestOk
                            ? AppIcons.success
                            : AppIcons.error,
                        size: 18,
                        color: _tokenTestResult == null
                            ? colors.textTertiary
                            : _tokenTestOk
                            ? colors.success
                            : colors.danger,
                      ),
                chevron: false,
                onTap: _testingToken ? null : _testToken,
              ),
            ],
          ),
          LiteSettingsSection(
            title: 'Approval',
            footer: Text(
              settings.fullAuto
                  ? 'Full auto: the agent pushes and builds without asking.'
                  : 'Ask mode: the agent asks in chat before pushing to GitHub or starting a build.',
            ),
            children: [
              LiteSettingsSwitchTile(
                icon: AppIcons.autoApprove,
                tint: 3,
                title: 'Full auto',
                subtitle: settings.fullAuto ? 'Push and build without asking' : 'Ask before push / build',
                value: settings.fullAuto,
                onChanged: (value) => controller.setFullAuto(value),
              ),
            ],
          ),
          LiteSettingsSection(
            title: 'Appearance',
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('Theme', style: liteRowTitleStyle(context)),
                    const SizedBox(height: 10),
                    LiteSegmentedPill<ThemeMode>(
                      segments: const [
                        LitePillSegment(ThemeMode.system, 'System'),
                        LitePillSegment(ThemeMode.light, 'Light'),
                        LitePillSegment(ThemeMode.dark, 'Dark'),
                      ],
                      selected: appearance.themeMode,
                      onChanged: (mode) => ref.read(liteAppearanceProvider.notifier).setThemeMode(mode),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(child: Text('Accent', style: liteRowTitleStyle(context))),
                        Text(
                          appearance.accent.label,
                          style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                            color: Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        for (final preset in AppAccent.presets)
                          _AccentSwatch(
                            accent: preset,
                            selected: preset.id == appearance.accent.id,
                            onTap: () => ref.read(liteAppearanceProvider.notifier).setAccent(preset),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          LiteSettingsSection(
            title: 'About',
            children: [
              const LiteInfoRow(label: 'App', value: 'Lite Agent'),
              const LiteInfoRow(label: 'Version', value: '1.1.0'),
              const LiteInfoRow(label: 'License', value: 'AGPL-3.0'),
              LiteSettingsTile(
                icon: AppIcons.openExternal,
                tint: 5,
                title: 'Based on DSH Go',
                subtitle: 'UI from the open-source DSH Go app',
                onTap: () => launchUrl(
                  Uri.parse('https://github.com/ccch1mneyyy/dsh-Go'),
                  mode: LaunchMode.externalApplication,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _AccentSwatch extends StatelessWidget {
  const _AccentSwatch({required this.accent, required this.selected, required this.onTap});

  final AppAccent accent;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final seed = accent.seedFor(dark ? Brightness.dark : Brightness.light);
    final onSeed = dark ? accent.onSeedDark : accent.onSeed;
    return Semantics(
      button: true,
      selected: selected,
      label: accent.label,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: AppMotion.of(context, AppMotion.quick),
          curve: AppMotion.std,
          width: 40,
          height: 40,
          decoration: ShapeDecoration(
            color: seed,
            shape: CircleBorder(
              side: selected
                  ? BorderSide(color: Theme.of(context).colorScheme.onSurface, width: 2)
                  : BorderSide.none,
            ),
          ),
          child: selected ? Icon(AppIcons.done, size: 18, color: onSeed) : null,
        ),
      ),
    );
  }
}

/// Obscured secret field with show/hide eye and an explicit Save key.
/// Nothing is stored until Save (or Test token) is tapped.
class _SecretField extends StatelessWidget {
  const _SecretField({
    required this.label,
    required this.controller,
    required this.hint,
    required this.obscure,
    required this.onToggleObscure,
    required this.saved,
    required this.onSave,
  });

  final String label;
  final TextEditingController controller;
  final String hint;
  final bool obscure;
  final VoidCallback onToggleObscure;
  final bool saved;
  final VoidCallback onSave;

  @override
  Widget build(BuildContext context) {
    final colors = DshColors.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: Text(label, style: liteRowTitleStyle(context))),
              LiteStatusChip(
                tone: saved ? LiteStatusTone.ok : LiteStatusTone.idle,
                label: saved ? 'Saved' : 'Not set',
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: controller,
                  obscureText: obscure,
                  autocorrect: false,
                  enableSuggestions: false,
                  style: AppType.monoSmall(color: Theme.of(context).colorScheme.onSurface),
                  decoration: InputDecoration(
                    hintText: hint,
                    isDense: true,
                    suffixIcon: IconButton(
                      icon: Icon(obscure ? AppIcons.showSecret : AppIcons.hideSecret, size: 18),
                      color: colors.textTertiary,
                      tooltip: obscure ? 'Show' : 'Hide',
                      onPressed: onToggleObscure,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              FilledButton(onPressed: onSave, child: const Text('Save')),
            ],
          ),
        ],
      ),
    );
  }
}

class _TextFieldRow extends StatelessWidget {
  const _TextFieldRow({required this.label, required this.controller, required this.hint, required this.onSave});

  final String label;
  final TextEditingController controller;
  final String hint;
  final VoidCallback onSave;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(label, style: liteRowTitleStyle(context)),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: controller,
                  autocorrect: false,
                  enableSuggestions: false,
                  style: AppType.monoSmall(color: Theme.of(context).colorScheme.onSurface),
                  decoration: InputDecoration(hintText: hint, isDense: true),
                ),
              ),
              const SizedBox(width: 10),
              FilledButton(onPressed: onSave, child: const Text('Save')),
            ],
          ),
        ],
      ),
    );
  }
}
