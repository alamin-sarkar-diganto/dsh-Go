import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../ui/theme/theme.dart';
import '../capabilities.dart';
import 'agent_bridge.dart';
import 'appearance.dart';
import 'linux_page.dart';
import 'liquid_glass_page.dart';
import 'pet_maker_page.dart';
import 'providers_page.dart';
import 'i18n.dart';
import 'lite_widgets.dart';
import 'plugin_market_page.dart';
import '../plugin_catalog.dart';
import 'model_picker.dart';

/// Settings v1.2: Capability, AI, Agent, Permission, Personalization,
/// Appearance, Performance, Interface effects, General, Notification,
/// Help & About. Secrets stay in secure storage; feature toggles live in
/// the extras map. No key/token is hardcoded or logged.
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
  final _pluginSource = TextEditingController();
  final _systemPrompt = TextEditingController();
  final _soulMd = TextEditingController();
  final _memoryMd = TextEditingController();
  final _userName = TextEditingController();
  final _callStyle = TextEditingController();
  bool _seeded = false;
  bool _showGeminiKey = false;
  bool _showGithubToken = false;
  bool _testingToken = false;
  String? _tokenTestResult;
  bool _tokenTestOk = false;
  bool _fetchingModels = false;
  String? _fetchModelsResult;
  bool _fetchModelsOk = false;

  final _pluginStore = PluginStore();
  List<LitePlugin> _plugins = [];
  bool _pluginBusy = false;
  String? _pluginMessage;

  Map<String, dynamic> _phoneStatus = {};
  bool _phoneBusy = false;
  List<double> _refreshRates = [];
  double? _chatSizeDraft;
  String _settingsQuery = '';
  String _tab = 'provider';
  final List<String> _permLog = [];

  @override
  void initState() {
    super.initState();
    _loadPlugins();
    _loadPhoneStatus();
    _loadRefreshRates();
  }

  @override
  void dispose() {
    for (final c in [
      _geminiKey,
      _githubToken,
      _modelId,
      _githubOwner,
      _pluginSource,
      _systemPrompt,
      _soulMd,
      _memoryMd,
      _userName,
      _callStyle,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  void _seed(LiteSettings settings) {
    if (_seeded || !settings.loaded) return;
    _seeded = true;
    _geminiKey.text = settings.geminiApiKey;
    _githubToken.text = settings.githubToken;
    _modelId.text = settings.modelId;
    _githubOwner.text = settings.githubOwner;
    _systemPrompt.text = settings.stringExtra('systemPrompt');
    _soulMd.text = settings.stringExtra('soulMd');
    _memoryMd.text = settings.stringExtra('memoryMd');
    _userName.text = settings.stringExtra('userName');
    _callStyle.text = settings.stringExtra('callStyle');
  }

  void _saved(String what) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$what saved')));
  }

  void _snack(String message) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  // ------------------------------------------------------------- plugins

  Future<void> _loadPlugins() async {
    try {
      final plugins = await _pluginStore.list();
      if (mounted) setState(() => _plugins = plugins);
    } catch (_) {}
  }

  Future<void> _installPlugin() async {
    final source = _pluginSource.text.trim();
    if (source.isEmpty || _pluginBusy) return;
    setState(() {
      _pluginBusy = true;
      _pluginMessage = null;
    });
    try {
      final plugin = await _pluginStore.install(source);
      _pluginSource.clear();
      await _loadPlugins();
      if (mounted) {
        setState(() {
          _pluginMessage = plugin.compatible
              ? 'Installed "${plugin.name}".'
              : 'Installed "${plugin.name}" as reference only: ${plugin.note}';
        });
      }
    } catch (e) {
      if (mounted) setState(() => _pluginMessage = 'Install failed: ${liteReadableError(e)}');
    } finally {
      if (mounted) setState(() => _pluginBusy = false);
    }
  }

  Future<void> _showMarket() async {
    setState(() => _pluginBusy = true);
    try {
      final market = await _pluginStore.marketList();
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('DSH Go plugin market'),
          content: SizedBox(
            width: double.maxFinite,
            child: market.isEmpty
                ? const Text('Market list khali ashlo. GitHub theke prompt/skill plugin install koro.')
                : ListView(
                    shrinkWrap: true,
                    children: [
                      const Text(
                        'Market plugin gula DSH runtime host e chole — '
                        'tai egula ekhane cholbe na. Prompt/skill plugin GitHub theke install koro.',
                      ),
                      const SizedBox(height: 12),
                      for (final plugin in market)
                        ListTile(
                          dense: true,
                          leading: const Icon(AppIcons.plugin, size: 18),
                          title: Text(plugin.name),
                          subtitle: Text(plugin.note),
                        ),
                    ],
                  ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close')),
          ],
        ),
      );
    } catch (e) {
      _snack('Market load failed: ${liteReadableError(e)}');
    } finally {
      if (mounted) setState(() => _pluginBusy = false);
    }
  }

  // --------------------------------------------------------------- phone

  Future<void> _loadPhoneStatus() async {
    try {
      final status = await NativeLite.phoneStatus();
      if (mounted) setState(() => _phoneStatus = status);
    } catch (_) {
      if (mounted) setState(() => _phoneStatus = {});
    }
  }

  void _logPerm(String line) {
    if (mounted) {
      setState(() => _permLog.insert(
          0, '${DateTime.now().toIso8601String().substring(11, 19)} $line'));
    }
  }

  Future<void> _openNativeSettings(String which, String label) async {
    try {
      final ok = await NativeLite.openSettings(which);
      _logPerm('$label open: ${ok ? 'ok' : 'FAILED'}');
      if (!ok) _snack('$label khula gelo na. Android Settings theke manually kholo.');
    } catch (e) {
      _logPerm('$label open error: $e');
      _snack('$label khula gelo na: $e');
    }
    await Future<void>.delayed(const Duration(milliseconds: 600));
    await _loadPhoneStatus();
  }

  Future<void> _requestShizuku() async {
    setState(() => _phoneBusy = true);
    try {
      final ok = await NativeLite.requestShizukuPermission();
      _logPerm('Shizuku permission: ${ok ? 'granted' : 'denied/not running'} '
          'status=$_phoneStatus');
      _snack(ok ? 'Shizuku permission granted.' : 'Shizuku permission paoa jay nai. Shizuku app chalu ache kina dekho.');
    } catch (e) {
      _logPerm('Shizuku permission error: $e');
      _snack('Shizuku permission failed: $e');
    } finally {
      if (mounted) setState(() => _phoneBusy = false);
      await _loadPhoneStatus();
    }
  }

  Future<void> _setBackgroundRunning(bool on) async {
    await ref.read(liteSettingsProvider.notifier).setBoolExtra('backgroundRunning', on);
    try {
      final ok = await NativeLite.setBackgroundRunning(on);
      if (!ok && on) _snack('Background running start hoilo na. Battery restriction check koro.');
    } catch (e) {
      _snack('Background running failed: $e');
    }
  }

  Future<void> _loadRefreshRates() async {
    try {
      final rates = await NativeLite.refreshRates();
      if (mounted) setState(() => _refreshRates = rates);
    } catch (_) {}
  }

  // ----------------------------------------------------------------- AI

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
                  if (level == current) Icon(AppIcons.done, size: 18, color: DshColors.of(context).success),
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

  // --------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(liteSettingsProvider);
    final appearance = ref.watch(liteAppearanceProvider);
    _seed(settings);
    final controller = ref.read(liteSettingsProvider.notifier);
    final colors = DshColors.of(context);
    final scheme = Theme.of(context).colorScheme;

    Widget boolTile(
      IconData icon,
      int tint,
      String title,
      String subtitle,
      String key, {
      bool fallback = false,
    }) {
      return LiteSettingsSwitchTile(
        icon: icon,
        tint: tint,
        title: title,
        subtitle: subtitle,
        value: settings.boolExtra(key, fallback: fallback),
        onChanged: (v) => controller.setBoolExtra(key, v),
      );
    }

    final phoneMode = settings.stringExtra('phoneMode', fallback: 'adb');
    final shizukuRunning = _phoneStatus['shizukuRunning'] == true;
    final shizukuPermission = _phoneStatus['shizukuPermission'] == true;
    final accessibilityOn = _phoneStatus['accessibilityEnabled'] == true;
    final chatSize = _chatSizeDraft ?? settings.doubleExtra('chatSize', fallback: 16);
    final selectedRate = settings.doubleExtra('refreshRate');

    final lang = LiteLang.of(settings);
    final tabs = <(String, String, String, IconData)>[
      ('provider', 'AI Provider', 'AI Provider', AppIcons.model),
      ('engine', 'Agent Engine', 'Agent Engine', AppIcons.terminal),
      ('behavior', 'Agent Behavior', 'Agent Behavior', AppIcons.autoApprove),
      ('agentic', 'Agentic Tool', 'Agentic Tool', AppIcons.plugin),
      ('market', 'Plugin Market', 'Plugin Market', AppIcons.pluginInventory),
      ('linux', 'Linux', 'Linux', AppIcons.terminal),
      ('package', 'Package', 'Package', AppIcons.archive),
      ('appearance', 'Appearance', 'Appearance', AppIcons.theme),
      ('pet', 'Pet', 'Pet', AppIcons.pet),
      ('more', 'Aro', 'More', AppIcons.settings),
    ];
    return LitePage(
      title: lang.t('Settings', 'Settings'),
      child: Column(
        children: [
          // Upre scrollable bar: alada alada button, squeeze hobe na.
          SizedBox(
            height: 52,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              children: [
                for (final (id, bn, en, icon) in tabs) ...[
                  ChoiceChip(
                    avatar: Icon(icon, size: 16),
                    label: Text(lang.t(bn, en)),
                    selected: _tab == id,
                    onSelected: (_) => setState(() => _tab = id),
                  ),
                  const SizedBox(width: 8),
                ],
                ChoiceChip(
                  label: Text(lang.isBn ? 'বাংলা' : 'English'),
                  selected: false,
                  onSelected: (_) => controller.setExtra(
                      'uiLang', lang.isBn ? 'en' : 'bn'),
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView(
              key: ValueKey(_tab),
              padding: const EdgeInsets.only(top: 4, bottom: 24),
              children: [
                if (_tab == 'provider')
                  const LiteProvidersPage(section: 'provider', embedded: true),
                if (_tab == 'engine')
                  const LiteProvidersPage(section: 'engine', embedded: true),
                if (_tab == 'market') const LitePluginMarketBody(),
                if (_tab == 'linux')
                  const LiteLinuxPage(mode: 'linux', embedded: true),
                if (_tab == 'package')
                  const LiteLinuxPage(mode: 'package', embedded: true),
                if (_tab == 'linux')
                  LiteSettingsSection(
                    title: lang.t('Linux permission', 'Linux permission'),
                    children: [
                      boolTile(
                        AppIcons.terminal,
                        1,
                        lang.t('Safe Linux command auto',
                            'Safe Linux commands auto'),
                        lang.t(
                            'Read-only command approval chara cholbe; risky command e approval chaibe',
                            'Read-only commands run without approval; risky ones ask'),
                        'linuxSafeAuto',
                        fallback: true,
                      ),
                    ],
                  ),
                if (_tab == 'agentic')
                  LiteSettingsSection(
                    title: lang.t('Agentic tool gula', 'Agentic tools'),
                    footer: Text(lang.t(
                      'Ubuntu thakay Linux tool gulao ekhon use korte parba.',
                      'With Ubuntu installed, the Linux tools work too.',
                    )),
                    children: [
                      for (final (name, bn, en, needsLinux) in agenticTools)
                        LiteSettingsTile(
                          icon: needsLinux
                              ? AppIcons.terminal
                              : AppIcons.plugin,
                          tint: needsLinux ? 1 : 2,
                          title: name,
                          subtitle:
                              '${lang.t(bn, en)}${needsLinux ? ' · Ubuntu' : ''}',
                          chevron: false,
                        ),
                    ],
                  ),
                if (_tab == 'more')
                  LiteSettingsSection(
                    title: lang.t('Vasha / Language', 'Language'),
                    footer: Text(lang.t(
                      'Ekhon Bangladeshi Bangla te ache. Production ready hole English select koro.',
                      'Bangla now; switch to English for production.',
                    )),
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                        child: Wrap(spacing: 8, children: [
                          ChoiceChip(
                            label: const Text('বাংলা (Bangla)'),
                            selected: lang.isBn,
                            onSelected: (_) =>
                                controller.setExtra('uiLang', 'bn'),
                          ),
                          ChoiceChip(
                            label: const Text('English'),
                            selected: !lang.isBn,
                            onSelected: (_) =>
                                controller.setExtra('uiLang', 'en'),
                          ),
                        ]),
                      ),
                    ],
                  ),
          // -------------------------------------------------- Capability
          if (_tab == 'agentic')
          LiteSettingsSection(
            title: lang.t('Agentic Tool capability', 'Agentic Tool capability'),
            footer: const Text(
              'Web Search / Website app thekei internet use kore. '
              'Plugin Market theke skill pack ar MCP server install koro.',
            ),
            children: [
              boolTile(AppIcons.webSearch, 0, 'Web Search', 'Agent internet search korte parbe', 'capWebSearch', fallback: true),
              boolTile(AppIcons.web, 1, 'Website', 'Agent website fetch kore porte parbe', 'capWebsite', fallback: true),
              boolTile(AppIcons.plugin, 2, 'Plugins', 'Installed plugin gula agent use korbe', 'capPlugins', fallback: true),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('Install plugin (GitHub repo / URL)', style: liteRowTitleStyle(context)),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _pluginSource,
                            autocorrect: false,
                            enableSuggestions: false,
                            style: AppType.monoSmall(color: scheme.onSurface),
                            decoration: const InputDecoration(
                              hintText: 'owner/repo or https://…/SKILL.md',
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        FilledButton(
                          onPressed: _pluginBusy ? null : _installPlugin,
                          child: Text(_pluginBusy ? 'Working…' : 'Install'),
                        ),
                      ],
                    ),
                    if (_pluginMessage case final message?) ...[
                      const SizedBox(height: 8),
                      Text(message, style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.45)),
                    ],
                  ],
                ),
              ),
              for (final plugin in _plugins)
                LiteSettingsSwitchTile(
                  icon: AppIcons.plugin,
                  tint: 3,
                  title: plugin.name,
                  subtitle: plugin.compatible
                      ? (plugin.description.isEmpty ? plugin.source : plugin.description)
                      : 'Reference only — ${plugin.note}',
                  value: plugin.enabled && plugin.compatible,
                  onChanged: plugin.compatible
                      ? (v) async {
                          await _pluginStore.setEnabled(plugin.name, v);
                          await _loadPlugins();
                        }
                      : null,
                ),
              for (final plugin in _plugins)
                LiteSettingsTile(
                  icon: AppIcons.delete,
                  tint: 4,
                  danger: true,
                  title: 'Remove ${plugin.name}',
                  chevron: false,
                  onTap: () async {
                    await _pluginStore.remove(plugin.name);
                    await _loadPlugins();
                  },
                ),
              LiteSettingsTile(
                icon: AppIcons.archive,
                tint: 6,
                title: 'Agent tools (zip shoho)',
                subtitle: 'zip_list · zip_extract · zip_export · read/write/edit · grep/find · web_search · github_push · build_apk · phone_control · run_linux_command',
                onTap: () => showDialog<void>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    title: const Text('Agent tools'),
                    content: const SingleChildScrollView(
                      child: SelectableText(
                        'Zip: zip_list (zip na khule file list), zip_extract (workspace e extract), zip_export\n'
                        'File: read, write, edit, ls, find, grep, read_file, write_file, edit_file, list_files, search_code\n'
                        'Web: web_search, fetch_website\n'
                        'GitHub/APK: github_push, build_apk, build_status, download_apk\n'
                        'Playground: playground_list/read/write/edit/search\n'
                        'Plugin: plugin_list, plugin_install\n'
                        'Phone: phone_control (Basic Accessibility / ADB-Shizuku)\n'
                        'Linux: run_linux_command (Ubuntu install thakle real shell, risky command e approval)\n'
                        'Other: bash (built-in + Actions), undo_last_change\n\n'
                        'Chat e zip attach kore bolo: zip_list diye dekho, zip_extract kore extract koro.',
                      ),
                    ),
                    actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close'))],
                  ),
                ),
              ),
              LiteSettingsTile(
                icon: AppIcons.pluginInventory,
                tint: 5,
                title: 'Plugin market',
                subtitle: 'DSH Go market list + Lite compatibility note',
                onTap: _pluginBusy ? null : _showMarket,
              ),
            ],
          ),


          // ---------------------------------------------------------- AI
          if (_tab == 'engine')
          LiteSettingsSection(
            title: lang.t('Model save (Agent Engine)', 'Model (saved in Agent Engine)'),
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
                title: 'Thinking level',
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
                            ? scheme.onSurfaceVariant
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

          // ------------------------------------------------------- Agent
          if (_tab == 'behavior')
          LiteSettingsSection(
            title: 'Agent Behavior',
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
                            ? scheme.onSurfaceVariant
                            : _tokenTestOk
                            ? colors.success
                            : colors.danger,
                      ),
                chevron: false,
                onTap: _testingToken ? null : _testToken,
              ),
              _EditorRow(
                label: 'System prompt',
                controller: _systemPrompt,
                hint: 'Extra instruction agent er jonno…',
                onSave: () async {
                  await controller.setExtra('systemPrompt', _systemPrompt.text);
                  if (mounted) _saved('System prompt');
                },
              ),
              _EditorRow(
                label: 'SOUL.md',
                controller: _soulMd,
                hint: 'Agent er personality / soul…',
                onSave: () async {
                  await controller.setExtra('soulMd', _soulMd.text);
                  if (mounted) _saved('SOUL.md');
                },
              ),
              _EditorRow(
                label: 'MEMORY.md',
                controller: _memoryMd,
                hint: 'Agent ja mone rakhbe…',
                onSave: () async {
                  await controller.setExtra('memoryMd', _memoryMd.text);
                  if (mounted) _saved('MEMORY.md');
                },
              ),
            ],
          ),

          // --------------------------------------- ADB setup guide
          if (_tab == 'agentic')
          LiteSettingsSection(
            title: lang.t('Phone control ADB setup (step by step)',
                'Phone control ADB setup (step by step)'),
            footer: Text(lang.t(
              'Reboot er por Shizuku abar start korte hoy (root chara). '
                  'Pairing code protibar notun ashe, purano code kaj korbe na. '
                  'Wi-Fi ek-i network e thakte hobe pairing er somoy.',
              'After reboot Shizuku must be started again (no root). '
                  'Pairing codes are one-time. Same Wi-Fi during pairing.',
            )),
            children: [
              LiteInfoRow(
                  label: lang.t('Developer options', 'Developer options'),
                  value: _phoneStatus['developerOptions'] == true
                      ? lang.t('On ache', 'On')
                      : lang.t('Off — step 1 koro', 'Off — do step 1')),
              LiteInfoRow(
                  label: lang.t('Wireless debugging', 'Wireless debugging'),
                  value: _phoneStatus['wirelessDebugging'] == true
                      ? lang.t('On ache', 'On')
                      : lang.t('Off — step 2 koro', 'Off — do step 2')),
              LiteInfoRow(
                  label: 'Shizuku',
                  value: _phoneStatus['shizukuInstalled'] != true
                      ? lang.t('Install nai', 'Not installed')
                      : _phoneStatus['shizukuRunning'] == true
                          ? (_phoneStatus['shizukuPermission'] == true
                              ? lang.t('Chalu + permission ache',
                                  'Running + permission granted')
                              : lang.t('Chalu, permission nai — step 5',
                                  'Running, no permission — step 5'))
                          : lang.t('Install ache, chalu nai — step 3-4',
                              'Installed, not running — steps 3-4')),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                child: SelectableText(
                  lang.t(
                    '1. Developer options on koro: Settings > About phone > '
                        'Build number e 7 bar tap. Tarpor niche button diye '
                        'Developer options kholo.\n'
                        '2. Developer options er vitore Wireless debugging ON koro '
                        '(USB debugging o ON rakho).\n'
                        '3. Shizuku app kholo > "Start via Wireless debugging" '
                        'select koro.\n'
                        '4. Wireless debugging > "Pair device with pairing code" '
                        '— 6 digit code ta Shizuku notification e bosao. '
                        'Pair hole Shizuku te Start chap dao.\n'
                        '5. Ekhane eshe "Request Shizuku permission" chap dao, '
                        'Allow koro.\n'
                        '6. Phone control ON kore mode ADB / Shizuku select koro. '
                        'Status upore green hole setup sesh.',
                    '1. Enable Developer options: Settings > About phone > '
                        'tap Build number 7 times, then open it below.\n'
                        '2. Turn on Wireless debugging (and USB debugging).\n'
                        '3. Open Shizuku > Start via Wireless debugging.\n'
                        '4. Wireless debugging > Pair device with pairing '
                        'code — enter the 6-digit code in the Shizuku '
                        'notification, then tap Start in Shizuku.\n'
                        '5. Come back and tap Request Shizuku permission, Allow.\n'
                        '6. Turn Phone control on, mode ADB / Shizuku.',
                  ),
                  style: Theme.of(context)
                      .textTheme
                      .bodyMedium
                      ?.copyWith(height: 1.6),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                child: Wrap(spacing: 8, runSpacing: 8, children: [
                  FilledButton(
                    onPressed: () =>
                        _openNativeSettings('developer', 'Developer options'),
                    child: Text(lang.t(
                        'Developer options kholo', 'Open Developer options')),
                  ),
                  FilledButton(
                    onPressed: () => _openNativeSettings(
                        'wirelessDebugging', 'Wireless debugging'),
                    child: Text(lang.t(
                        'Wireless debugging kholo', 'Open Wireless debugging')),
                  ),
                  OutlinedButton(
                    onPressed: () => _openNativeSettings('shizuku', 'Shizuku'),
                    child: Text(lang.t('Shizuku kholo', 'Open Shizuku')),
                  ),
                  OutlinedButton(
                    onPressed: _loadPhoneStatus,
                    child: Text(lang.t('Status refresh', 'Refresh status')),
                  ),
                ]),
              ),
              if (_permLog.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: SelectableText(
                    '${lang.t('Error log', 'Error log')}:\n${_permLog.take(8).join('\n')}',
                    style: AppType.monoSmall(color: scheme.onSurfaceVariant),
                  ),
                ),
            ],
          ),

          // -------------------------------------------------- Permission
          if (_tab == 'agentic')
          LiteSettingsSection(
            title: 'Permission',
            footer: const Text(
              'Sensitive action (payment, delete, send, password…) e agent age approval chaibe. '
              'Lock screen / secure / banking screen control kora jabe na. Root nai.',
            ),
            children: [
              boolTile(
                AppIcons.phoneControl,
                0,
                'Phone control',
                'Agent phone tap/swipe/type/open app korte parbe',
                'phoneControl',
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('Phone control mode', style: liteRowTitleStyle(context)),
                    const SizedBox(height: 10),
                    LiteSegmentedPill<String>(
                      segments: const [
                        LitePillSegment('basic', 'Basic (Accessibility)'),
                        LitePillSegment('adb', 'ADB / Shizuku'),
                      ],
                      selected: phoneMode == 'basic' ? 'basic' : 'adb',
                      onChanged: (mode) => controller.setExtra('phoneMode', mode),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      phoneMode == 'basic'
                          ? 'Basic: sudhu Accessibility Service diye tap/swipe/type/back/home/scroll/read screen. '
                                'Setup shohoj, kintu kichu app e limited.'
                          : 'ADB / Shizuku: Shizuku shell primary (tap/swipe/text/keyevent/app open/screenshot), '
                                'Accessibility fallback. Beshi powerful, setup ektu beshi.',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.5),
                    ),
                  ],
                ),
              ),
              LiteInfoRow(
                label: 'Basic (Accessibility)',
                value: accessibilityOn ? 'Enabled' : 'Not enabled',
              ),
              LiteSettingsTile(
                icon: AppIcons.accessibility,
                tint: 1,
                title: 'Setup Basic (Accessibility)',
                subtitle: 'Android Accessibility settings e Lite Agent on koro',
                onTap: () => _openNativeSettings('accessibility', 'Accessibility settings'),
              ),
              LiteInfoRow(
                label: 'ADB / Shizuku',
                value: shizukuRunning
                    ? (shizukuPermission ? 'Running, permission granted' : 'Running, permission nai')
                    : 'Not running',
              ),
              LiteSettingsTile(
                icon: AppIcons.phoneControl,
                tint: 2,
                title: 'Request Shizuku permission',
                subtitle: 'Shizuku app chalu thakte hobe',
                trailing: _phoneBusy
                    ? const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : null,
                chevron: false,
                onTap: _phoneBusy ? null : _requestShizuku,
              ),
              LiteSettingsTile(
                icon: AppIcons.openExternal,
                tint: 3,
                title: 'Open Shizuku',
                subtitle: 'Reboot er por Shizuku abar start korte hoy (root chara)',
                onTap: () => _openNativeSettings('shizuku', 'Shizuku'),
              ),
              LiteSettingsTile(
                icon: AppIcons.settings,
                tint: 4,
                title: 'Wireless debugging guidance',
                subtitle:
                    'Developer options > Wireless debugging on > Shizuku te "Start via Wireless debugging" > pair code dao',
                onTap: () => _openNativeSettings('wirelessDebugging', 'Wireless debugging'),
              ),
              LiteSettingsTile(
                icon: AppIcons.refresh,
                tint: 5,
                title: 'Refresh permission status',
                chevron: false,
                onTap: _loadPhoneStatus,
              ),
              LiteSettingsSwitchTile(
                icon: AppIcons.keepAlive,
                tint: 6,
                title: 'Background running',
                subtitle: 'App background e agent kaj chaliye jabe',
                value: settings.boolExtra('backgroundRunning'),
                onChanged: _setBackgroundRunning,
              ),
              LiteSettingsTile(
                icon: AppIcons.permissions,
                tint: 7,
                title: 'System permission',
                subtitle: 'App info / Android permission settings',
                onTap: () => _openNativeSettings('app', 'App settings'),
              ),
            ],
          ),

          // --------------------------------------------- Personalization
          if (_tab == 'behavior')
          LiteSettingsSection(
            title: 'Personalization',
            children: [
              _TextFieldRow(
                label: 'Your name',
                controller: _userName,
                hint: 'Agent tomake ki name chinbe',
                onSave: () async {
                  await controller.setExtra('userName', _userName.text.trim());
                  if (mounted) _saved('Name');
                },
              ),
              _TextFieldRow(
                label: 'Call style',
                controller: _callStyle,
                hint: 'Agent tomake kivabe dakbe, e.g. beb',
                onSave: () async {
                  await controller.setExtra('callStyle', _callStyle.text.trim());
                  if (mounted) _saved('Call style');
                },
              ),
            ],
          ),

          // -------------------------------------------------- Appearance
          if (_tab == 'appearance')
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
                          style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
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
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(child: Text('Chat size', style: liteRowTitleStyle(context))),
                        Text(
                          chatSize.toStringAsFixed(0),
                          style: AppType.monoLabel(color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                    Slider(
                      value: chatSize.clamp(12, 22).toDouble(),
                      min: 12,
                      max: 22,
                      divisions: 10,
                      label: chatSize.toStringAsFixed(0),
                      onChanged: (v) => setState(() => _chatSizeDraft = v),
                      onChangeEnd: (v) async {
                        await controller.setExtra('chatSize', v.toStringAsFixed(0));
                        if (mounted) setState(() => _chatSizeDraft = null);
                      },
                    ),
                    Text(
                      'Preview: agent er lekha emon size e dekhabe.',
                      style: TextStyle(fontSize: chatSize, color: scheme.onSurface, height: 1.4),
                    ),
                    const SizedBox(height: 8),
                  ],
                ),
              ),
              boolTile(
                AppIcons.compact,
                0,
                'Collapse steps when done',
                'Ses hoya tool step gula guchiye rakhbe, click e khulbe',
                'collapseSteps',
                fallback: true,
              ),
              LiteSettingsTile(
                icon: Icons.blur_on,
                tint: 3,
                title: 'Liquid Glass',
                subtitle: 'Editable glass cards: blur, transparency, squish/spring, presets',
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const LiteLiquidGlassPage(),
                  ),
                ),
              ),
            ],
          ),

          // ------------------------------------------------------- Pet
          if (_tab == 'pet')
          LiteSettingsSection(
            title: 'Pet',
            children: [
              boolTile(AppIcons.pet, 1, 'Pets', 'Composer er upore pet dekhabe', 'pets', fallback: true),
              LiteSettingsTile(
                icon: AppIcons.pet,
                tint: 1,
                title: 'Custom Pet Maker',
                subtitle: 'Model diye pet banaw / image upload / animation',
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const LitePetMakerPage(),
                  ),
                ),
              ),
            ],
          ),

          // ------------------------------------------------- Performance
          if (_tab == 'appearance')
          LiteSettingsSection(
            title: 'Performance',
            footer: const Text('Refresh rate display jeta support kore setai dekhabe. Beshi Hz = smooth, battery beshi khabe.'),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('Refresh rate', style: liteRowTitleStyle(context)),
                    const SizedBox(height: 10),
                    if (_refreshRates.isEmpty)
                      Text(
                        'Display refresh rate list paoa jay nai ekhono.',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      )
                    else
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final hz in _refreshRates)
                            ChoiceChip(
                              label: Text('${hz.toStringAsFixed(hz == hz.roundToDouble() ? 0 : 1)} Hz'),
                              selected: (selectedRate - hz).abs() < 0.5,
                              onSelected: (_) async {
                                await controller.setExtra('refreshRate', hz.toString());
                                try {
                                  final ok = await NativeLite.setRefreshRate(hz);
                                  if (!ok) _snack('Refresh rate set hoilo na. Display support nao korte pare.');
                                } catch (e) {
                                  _snack('Refresh rate failed: $e');
                                }
                              },
                            ),
                        ],
                      ),
                  ],
                ),
              ),
            ],
          ),

          // ------------------------------------------- Interface effects
          if (_tab == 'appearance')
          LiteSettingsSection(
            title: 'Interface effects',
            children: [
              boolTile(AppIcons.theme, 0, 'Glass bar', 'Composer / toolbar glass style', 'glassBar', fallback: true),
              boolTile(AppIcons.modes, 1, 'Interface animation', 'UI movement animation', 'interfaceAnimation', fallback: true),
              boolTile(AppIcons.modes, 2, 'Liquid motion', 'Pet / send button e liquid spring motion', 'liquidMotion'),
              boolTile(AppIcons.edgeGlow, 3, 'Progressive edge blur', 'Chat er upore/niche soft edge veil', 'edgeBlur'),
              boolTile(AppIcons.textSpeed, 4, 'Blinking text', 'Working lekha blink korbe', 'blinkingText'),
              boolTile(AppIcons.generating, 5, 'Shimmer', 'Working lekha shimmer korbe', 'shimmer', fallback: true),
              boolTile(AppIcons.plainText, 6, 'Text scramble', 'Working lekha scramble effect', 'textScramble'),
              boolTile(AppIcons.configure, 7, 'Dynamic toolbar motion', 'Quick action toolbar animate hoye lukabe/dekhabe', 'dynamicToolbar', fallback: true),
            ],
          ),

          // ----------------------------------------------------- General
          if (_tab == 'more')
          LiteSettingsSection(
            title: lang.t('General / Notification', 'General / Notification'),
            children: [
              LiteSettingsSwitchTile(
                icon: AppIcons.keepAlive,
                tint: 0,
                title: 'Background running',
                subtitle: 'Screen off / app background eo kaj cholbe',
                value: settings.boolExtra('backgroundRunning'),
                onChanged: _setBackgroundRunning,
              ),
              LiteSettingsTile(
                icon: AppIcons.permissions,
                tint: 1,
                title: 'System permission',
                subtitle: 'Android app permission settings',
                onTap: () => _openNativeSettings('app', 'App settings'),
              ),
            ],
          ),

          // ------------------------------------------------ Notification
          if (_tab == 'more')
          LiteSettingsSection(
            title: lang.t('Notification', 'Notification'),
            children: [
              boolTile(
                AppIcons.notifications,
                0,
                'Notifications',
                'Build / agent ses hole janabe',
                'notifications',
                fallback: true,
              ),
              LiteSettingsTile(
                icon: AppIcons.notificationsOn,
                tint: 1,
                title: 'Test notification',
                chevron: false,
                onTap: () async {
                  try {
                    final ok = await NativeLite.notify('Lite Agent', 'Test notification — kaj kortese.');
                    if (!ok) _snack('Notification pathano gelo na. Permission check koro.');
                  } catch (e) {
                    _snack('Notification failed: $e');
                  }
                },
              ),
              LiteSettingsTile(
                icon: AppIcons.settings,
                tint: 2,
                title: 'Notification settings',
                subtitle: 'Android notification permission',
                onTap: () => _openNativeSettings('notifications', 'Notification settings'),
              ),
            ],
          ),

          // ----------------------------------------------- Help & About
          if (_tab == 'more')
          LiteSettingsSection(
            title: 'Help / About',
            children: [
              const LiteInfoRow(label: 'App', value: 'Lite Agent'),
              const LiteInfoRow(label: 'Version', value: '1.7.0'),
              LiteInfoRow(
                  label: lang.t('Developer', 'Developer'),
                  value: 'Alamin Sarkar Diganto'),
              LiteInfoRow(
                  label: lang.t('Runtime', 'Runtime'),
                  value: lang.t(
                      'Ubuntu (PRoot) + Pi / OpenCode / GGUF',
                      'Ubuntu (PRoot) + Pi / OpenCode / GGUF')),
              LiteInfoRow(
                  label: lang.t('Max file', 'Max file'),
                  value: lang.t('5 GB attach / share', '5 GB attach / share')),
              const LiteInfoRow(label: 'License', value: 'AGPL-3.0'),
              LiteSettingsTile(
                icon: AppIcons.openExternal,
                tint: 5,
                title: 'Portfolio',
                subtitle: 'alamin-sarkar-diganto.is-a.dev',
                onTap: () => launchUrl(
                  Uri.parse('https://alamin-sarkar-diganto.is-a.dev/'),
                  mode: LaunchMode.externalApplication,
                ),
              ),
              LiteSettingsTile(
                icon: AppIcons.openExternal,
                tint: 6,
                title: 'GitHub',
                subtitle: 'github.com/alamin-sarkar-diganto',
                onTap: () => launchUrl(
                  Uri.parse('https://github.com/alamin-sarkar-diganto'),
                  mode: LaunchMode.externalApplication,
                ),
              ),
            ],
          ),
              ],
            ),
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
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: Theme.of(context).colorScheme.onSurface,
                  ),
                  decoration: InputDecoration(hintText: hint, isDense: true),
                ),
              ),
              const SizedBox(width: 10),
              FilledButton(onPressed: onSave, child: const Text('Save')),
            ],
          ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Multiline editor (system prompt / SOUL.md / MEMORY.md) with Save.
class _EditorRow extends StatelessWidget {
  const _EditorRow({required this.label, required this.controller, required this.hint, required this.onSave});

  final String label;
  final TextEditingController controller;
  final String hint;
  final VoidCallback onSave;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: Text(label, style: liteRowTitleStyle(context))),
              FilledButton(onPressed: onSave, child: const Text('Save')),
            ],
          ),
          const SizedBox(height: 10),
          TextField(
            controller: controller,
            minLines: 3,
            maxLines: 8,
            keyboardType: TextInputType.multiline,
            style: AppType.monoSmall(color: scheme.onSurface),
            decoration: InputDecoration(hintText: hint, isDense: true),
          ),
        ],
      ),
    );
  }
}
