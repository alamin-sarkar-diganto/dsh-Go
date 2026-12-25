import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../ui/theme/theme.dart';
import '../capabilities.dart';
import '../linux_env.dart';
import '../lite_settings.dart';
import '../plugin_catalog.dart';
import 'i18n.dart';
import 'lite_widgets.dart';

/// Plugin Market: browse / install / enable skill packs and MCP
/// servers. Skill packs install offline as prompt plugins the agent
/// follows. MCP servers run inside Ubuntu (npx) when enabled — the
/// agent launches them via run_linux_command; Ubuntu + Node pack
/// required, said plainly. DSH market list stays visible with its
/// honest compatibility note.
class LitePluginMarketBody extends ConsumerStatefulWidget {
  const LitePluginMarketBody({super.key});
  @override
  ConsumerState<LitePluginMarketBody> createState() => _State();
}

class _State extends ConsumerState<LitePluginMarketBody> {
  final _store = PluginStore();
  final _source = TextEditingController();
  List<LitePlugin> _installed = [];
  List<LitePlugin> _market = [];
  bool _busy = false;
  bool _linuxReady = false;
  String _filter = 'all';
  String? _message;
  DateTime? _marketUpdated;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _source.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final installed = await _store.list();
      // Daily auto-update: registry refresh once per day on open.
      final prefs = await SharedPreferences.getInstance();
      final last = prefs.getInt('lite.marketRefreshedAt') ?? 0;
      _marketUpdated =
          last == 0 ? null : DateTime.fromMillisecondsSinceEpoch(last);
      if (DateTime.now().millisecondsSinceEpoch - last >
          const Duration(days: 1).inMilliseconds) {
        _loadMarket();
      }
      final status = await LinuxEnv().status();
      if (mounted) {
        setState(() {
          _installed = installed;
          _linuxReady = status.ready;
        });
      }
    } catch (_) {}
  }

  bool _isInstalled(String name) => _installed.any((p) => p.name == name);

  Future<void> _installEntry(MarketEntry entry) async {
    setState(() => _busy = true);
    try {
      await _store.installLocal(LitePlugin(
        name: entry.name,
        source: entry.source,
        description: entry.descEn,
        prompt: entry.prompt,
      ));
      await _load();
      if (mounted) setState(() => _message = '"${entry.name}" install hoise');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _installSource() async {
    final src = _source.text.trim();
    if (src.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final plugin = await _store.install(src);
      _source.clear();
      await _load();
      if (mounted) {
        setState(() => _message = plugin.compatible
            ? '"${plugin.name}" install hoise'
            : '"${plugin.name}" reference hisebe install: ${plugin.note}');
      }
    } catch (e) {
      if (mounted) setState(() => _message = 'Install fail: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _loadMarket() async {
    setState(() => _busy = true);
    try {
      final market = await _store.marketList();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(
          'lite.marketRefreshedAt', DateTime.now().millisecondsSinceEpoch);
      if (mounted) {
        setState(() {
          _market = market;
          _marketUpdated = DateTime.now();
        });
      }
    } catch (e) {
      if (mounted) setState(() => _message = 'Market load fail: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _installOther(LitePlugin plugin) async {
    final lang = LiteLang.of(ref.read(liteSettingsProvider));
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(lang.t('Safety warning', 'Safety warning')),
        content: Text(lang.t(
          'Onner plugin install korteso. Plugin er instruction agent '
              'follow korbe — biswas na hole install koiro na. Runtime '
              'plugin hole reference hisebe thakbe, code cholbe na.',
          'You are installing someone else\'s plugin. The agent will '
              'follow its instructions — only install if you trust it. '
              'Runtime plugins stay reference-only; no code runs.',
        )),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(lang.t('Na', 'Cancel'))),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Install')),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => _busy = true);
    try {
      final installed = await _store.install(plugin.source);
      await _load();
      if (mounted) {
        setState(() => _message = installed.compatible
            ? '"${installed.name}" install + enable hoise'
            : '"${installed.name}" install hoise (reference): ${installed.note}');
      }
    } catch (e) {
      if (mounted) setState(() => _message = 'Install fail: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(liteSettingsProvider);
    final lang = LiteLang.of(settings);
    final controller = ref.read(liteSettingsProvider.notifier);
    final entries = marketCatalog
        .where((e) => _filter == 'all' || e.kind == _filter)
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(children: [
              for (final (id, bn, en) in [
                ('all', 'Sob', 'All'),
                ('skill', 'Skill pack', 'Skill packs'),
                ('mcp', 'MCP server', 'MCP servers'),
              ]) ...[
                ChoiceChip(
                  label: Text(lang.t(bn, en)),
                  selected: _filter == id,
                  onSelected: (_) => setState(() => _filter = id),
                ),
                const SizedBox(width: 8),
              ],
            ]),
          ),
        ),
        LiteSettingsSection(
          title: lang.t('Market theke install koro', 'Install from market'),
          footer: Text(lang.t(
            'Skill pack install korlei agent seta follow korbe. MCP '
                'server Ubuntu-r vitore chole — Ubuntu + Node pack lagbe'
                '${_linuxReady ? ' (Ubuntu ready ache)' : ' (Ubuntu ekhono install nai)'}.',
            'Skill packs guide the agent once installed. MCP servers '
                'run inside Ubuntu — Ubuntu + Node pack required'
                '${_linuxReady ? ' (Ubuntu is ready)' : ' (Ubuntu not installed yet)'}.',
          )),
          children: [
            for (final entry in entries)
              if (entry.kind == 'skill')
                LiteSettingsTile(
                  icon: AppIcons.plugin,
                  tint: 2,
                  title: entry.name,
                  subtitle: lang.t(entry.descBn, entry.descEn),
                  trailing: _isInstalled(entry.name)
                      ? const Icon(AppIcons.done, size: 18)
                      : FilledButton(
                          onPressed:
                              _busy ? null : () => _installEntry(entry),
                          child: Text(lang.t('Install', 'Install')),
                        ),
                  chevron: false,
                )
              else
                LiteSettingsSwitchTile(
                  icon: AppIcons.pluginInventory,
                  tint: 5,
                  title: entry.name,
                  subtitle:
                      '${lang.t(entry.descBn, entry.descEn)}\n${entry.command}',
                  value: settings.boolExtra('mcp:${entry.id}'),
                  onChanged: (v) =>
                      controller.setBoolExtra('mcp:${entry.id}', v),
                ),
          ],
        ),
        LiteSettingsSection(
          title: lang.t('GitHub theke install', 'Install from GitHub'),
          footer: Text(lang.t(
            'owner/repo ba SKILL.md / plugin.json URL dao.',
            'Give owner/repo or a SKILL.md / plugin.json URL.',
          )),
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
              child: Row(children: [
                Expanded(
                  child: TextField(
                    controller: _source,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: const InputDecoration(
                      hintText: 'owner/repo or https://…/SKILL.md',
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton(
                  onPressed: _busy ? null : _installSource,
                  child: Text(_busy ? '…' : 'Install'),
                ),
              ]),
            ),
            if (_message != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: SelectableText(_message!),
              ),
          ],
        ),
        if (_installed.isNotEmpty)
          LiteSettingsSection(
            title: lang.t('Install kora plugin', 'Installed plugins'),
            children: [
              for (final plugin in _installed) ...[
                LiteSettingsSwitchTile(
                  icon: AppIcons.plugin,
                  tint: 3,
                  title: plugin.name,
                  subtitle: plugin.compatible
                      ? (plugin.description.isEmpty
                          ? plugin.source
                          : plugin.description)
                      : 'Reference only — ${plugin.note}',
                  value: plugin.enabled && plugin.compatible,
                  onChanged: plugin.compatible
                      ? (v) async {
                          await _store.setEnabled(plugin.name, v);
                          await _load();
                        }
                      : null,
                ),
                LiteSettingsTile(
                  icon: AppIcons.delete,
                  tint: 4,
                  danger: true,
                  title: '${lang.t('Soriye dao', 'Remove')} ${plugin.name}',
                  chevron: false,
                  onTap: () async {
                    await _store.remove(plugin.name);
                    await _load();
                  },
                ),
              ],
            ],
          ),
        LiteSettingsSection(
          title: 'DSH Go market',
          footer: Text(lang.t(
            'DSH market plugin gula runtime host e chole; Lite e Ubuntu '
                'ache, kintu DSH runtime nai — tai egula reference '
                'hisebe dekhano hoy, cholbe bole mithya bola hobe na.',
            'DSH market plugins need the DSH runtime host; Lite has '
                'Ubuntu but not that runtime — listed as reference only.',
          )),
          children: [
            LiteSettingsTile(
              icon: AppIcons.pluginInventory,
              tint: 6,
              title: lang.t('Market list ano', 'Load market list'),
              subtitle: _market.isEmpty
                  ? lang.t('Tap kore list dekho (protidin auto-update hoy)',
                      'Tap to load (auto-updates daily)')
                  : '${_market.length} plugin · updated ${_marketUpdated?.toString().substring(0, 16) ?? ''}',
              chevron: false,
              onTap: _busy ? null : _loadMarket,
            ),
            for (final plugin in _market)
              LiteSettingsTile(
                icon: AppIcons.plugin,
                tint: 6,
                title: plugin.name,
                subtitle: plugin.note,
                trailing: _isInstalled(plugin.name)
                    ? const Icon(AppIcons.done, size: 18)
                    : FilledButton(
                        onPressed:
                            _busy ? null : () => _installOther(plugin),
                        child: const Text('Install'),
                      ),
                chevron: false,
              ),
          ],
        ),
      ],
    );
  }
}
