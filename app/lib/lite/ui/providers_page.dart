import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ui/theme/theme.dart';
import '../lite_settings.dart';
import '../gguf.dart';
import '../linux_env.dart';
import '../opencode.dart';
import '../providers.dart';
import 'lite_widgets.dart';

/// Settings > Providers & Engine. One project, every engine:
/// Direct (Pi tools) with Gemini/Groq/NVIDIA/OpenRouter/DeepSeek/
/// custom OpenAI-compatible, or OpenCode inside Ubuntu. Switching
/// never touches project files or chat history.
class LiteProvidersPage extends ConsumerStatefulWidget {
  const LiteProvidersPage({super.key});

  @override
  ConsumerState<LiteProvidersPage> createState() => _State();
}

class _State extends ConsumerState<LiteProvidersPage> {
  final _keyControllers = <String, TextEditingController>{};
  final _modelControllers = <String, TextEditingController>{};
  final _baseController = TextEditingController();
  String? _busy;
  String? _message;
  bool _opencodeInstalled = false;
  bool _llamaInstalled = false;
  bool _ggufBusy = false;
  PackProgress? _ggufProgress;
  List<({String name, int bytes, String quant})> _ggufModels = const [];

  @override
  void initState() {
    super.initState();
    OpenCodeEngine().isInstalled().then((v) {
      if (mounted) setState(() => _opencodeInstalled = v);
    });
    _refreshGguf();
  }

  @override
  void dispose() {
    for (final c in _keyControllers.values) {
      c.dispose();
    }
    for (final c in _modelControllers.values) {
      c.dispose();
    }
    _baseController.dispose();
    super.dispose();
  }

  TextEditingController _keyFor(String id) =>
      _keyControllers.putIfAbsent(id, TextEditingController.new);
  TextEditingController _modelFor(String id, String initial) =>
      _modelControllers.putIfAbsent(
          id, () => TextEditingController(text: initial));

  Future<void> _refreshGguf() async {
    final engine = GgufEngine();
    final installed = await engine.isInstalled().catchError((_) => false);
    final models = await engine.listModels().catchError(
        (_) => <({String name, int bytes, String quant})>[]);
    if (mounted) {
      setState(() {
        _llamaInstalled = installed;
        _ggufModels = models;
      });
    }
  }

  Future<void> _fetchModels(ProviderPreset preset) async {
    final settings = ref.read(liteSettingsProvider);
    setState(() {
      _busy = preset.id;
      _message = null;
    });
    try {
      final client = OpenAiCompatClient(
        baseUrl: settings.providerBaseUrl(preset.id, preset.baseUrl),
        apiKey: settings.providerKey(preset.id),
        modelId: '',
      );
      final models = await client.fetchModels();
      if (!mounted) return;
      setState(() => _message = '${preset.label}: ${models.length} models');
      if (models.isEmpty) return;
      final picked = await showDialog<String>(
        context: context,
        builder: (ctx) => SimpleDialog(
          title: Text('${preset.label} models'),
          children: [
            SizedBox(
              width: double.maxFinite,
              height: 420,
              child: ListView.builder(
                itemCount: models.length,
                itemBuilder: (_, i) => ListTile(
                  title: Text(models[i]),
                  onTap: () => Navigator.pop(ctx, models[i]),
                ),
              ),
            ),
          ],
        ),
      );
      if (picked != null && mounted) {
        await ref
            .read(liteSettingsProvider.notifier)
            .setExtra('providerModel:${preset.id}', picked);
        _modelFor(preset.id, picked).text = picked;
        setState(() {});
      }
    } catch (e) {
      if (mounted) setState(() => _message = '$e');
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(liteSettingsProvider);
    final controller = ref.read(liteSettingsProvider.notifier);
    if (_baseController.text.isEmpty) {
      _baseController.text =
          settings.providerBaseUrl('custom', 'https://api.example.com/v1');
    }
    return LitePage(
      title: 'Providers & Engine',
      child: ListView(
        padding: const EdgeInsets.only(top: 4, bottom: 24),
        children: [
          LiteSettingsSection(
            title: 'Engine',
            footer: const Text(
              'Direct = Pi tools + provider API. OpenCode = Ubuntu-r '
              'vitore OpenCode server (loopback, auth shoho), same '
              'project/workspace. Switch korle file/chat harabe na.',
            ),
            children: [
              LiteSettingsTile(
                icon: AppIcons.model,
                tint: 1,
                title: 'Direct (Pi tools)',
                subtitle: settings.engine == 'direct' ? 'Active' : 'Tap to use',
                chevron: false,
                onTap: () => controller.setExtra('engine', 'direct'),
              ),
              LiteSettingsTile(
                icon: AppIcons.terminal,
                tint: 2,
                title: 'OpenCode (Ubuntu)',
                subtitle: _opencodeInstalled
                    ? (settings.engine == 'opencode'
                        ? 'Active · v${OpenCodeEngine.version}'
                        : 'Installed · tap to use')
                    : 'Not installed — Linux Environment theke install koro '
                        '(127.6 MB)',
                chevron: false,
                onTap: _opencodeInstalled
                    ? () => controller.setExtra('engine', 'opencode')
                    : null,
              ),
            ],
          ),
          for (final preset in providerPresets)
            LiteSettingsSection(
              title: preset.label,
              footer: Text(
                '${preset.description}\n'
                '${preset.nativeGemini ? 'Native Gemini API.' : 'OpenAI-compatible · ${preset.baseUrl.isEmpty ? 'custom base URL' : preset.baseUrl}'} '
                'Key stays in secure storage on this phone.',
              ),
              children: [
                LiteSettingsTile(
                  icon: AppIcons.model,
                  tint: 3,
                  title: settings.activeProvider == preset.id
                      ? 'Active provider'
                      : 'Use this provider',
                  subtitle: settings.providerKey(preset.id).isEmpty
                      ? 'No API key saved'
                      : 'API key saved',
                  chevron: false,
                  onTap: () =>
                      controller.setExtra('activeProvider', preset.id),
                ),
                if (!preset.nativeGemini && preset.id != 'gguf') ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                    child: TextField(
                      controller: _keyFor(preset.id),
                      obscureText: true,
                      decoration: InputDecoration(
                        labelText: '${preset.label} API key',
                        hintText: settings.providerKey(preset.id).isEmpty
                            ? 'Paste key'
                            : 'Saved — paste to replace',
                      ),
                    ),
                  ),
                  if (preset.id == 'custom')
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                      child: TextField(
                        controller: _baseController,
                        decoration: const InputDecoration(
                          labelText: 'Base URL (OpenAI-compatible)',
                          hintText: 'https://api.example.com/v1',
                        ),
                      ),
                    ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                    child: TextField(
                      controller: _modelFor(
                        preset.id,
                        settings.providerModel(preset.id, preset.defaultModel),
                      ),
                      decoration: const InputDecoration(
                        labelText: 'Model id',
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                    child: Wrap(
                      spacing: 10,
                      children: [
                        FilledButton(
                          onPressed: () async {
                            final key = _keyFor(preset.id).text.trim();
                            if (key.isNotEmpty) {
                              await controller.setProviderKey(preset.id, key);
                            }
                            if (preset.id == 'custom') {
                              await controller.setExtra(
                                  'providerBaseUrl:custom',
                                  _baseController.text.trim());
                            }
                            await controller.setExtra(
                                'providerModel:${preset.id}',
                                _modelFor(preset.id, '').text.trim());
                            if (mounted) {
                              setState(
                                  () => _message = '${preset.label} saved');
                            }
                          },
                          child: const Text('Save'),
                        ),
                        OutlinedButton(
                          onPressed:
                              _busy == preset.id ? null : () => _fetchModels(preset),
                          child: Text(_busy == preset.id
                              ? 'Fetching…'
                              : 'Fetch models'),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          LiteSettingsSection(
            title: 'GGUF local models',
            footer: const Text(
              'llama.cpp phone ei chole, internet lage na. Innova 30 '
              'er jonno choto Q4 model (1-3B) nao — boro model slow '
              'hobe / RAM e atbe na. Tool calling choto model e durbol '
              'hote pare.',
            ),
            children: [
              LiteSettingsTile(
                icon: AppIcons.archive,
                tint: 4,
                title: _llamaInstalled
                    ? 'llama.cpp ${GgufEngine.version} installed'
                    : 'Install llama.cpp ${GgufEngine.version}',
                subtitle: '19.3 MB download · SHA-256 verified',
                chevron: false,
                onTap: _ggufBusy
                    ? null
                    : () async {
                        setState(() => _ggufBusy = true);
                        try {
                          final r = await GgufEngine().install(
                            onProgress: (prog) {
                              if (mounted) {
                                setState(() => _ggufProgress = prog);
                              }
                            },
                          );
                          if (mounted) {
                            setState(() => _message =
                                'llama.cpp exit ${r['exitCode']}');
                          }
                        } catch (e) {
                          if (mounted) setState(() => _message = '$e');
                        } finally {
                          if (mounted) setState(() => _ggufBusy = false);
                          await _refreshGguf();
                        }
                      },
              ),
              if (_ggufBusy && _ggufProgress != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      LinearProgressIndicator(
                        value: _ggufProgress!.percent,
                        minHeight: 6,
                        borderRadius: BorderRadius.circular(3),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '${_ggufProgress!.stage} · '
                        '${((_ggufProgress!.percent ?? 0) * 100).toStringAsFixed(0)}% · '
                        '${LinuxEnv.formatBytes(_ggufProgress!.downloadedBytes)} / '
                        '${LinuxEnv.formatBytes(_ggufProgress!.totalBytes)} · '
                        'elapsed ${LinuxEnv.formatDuration(_ggufProgress!.elapsedSec)}',
                      ),
                    ],
                  ),
                ),
              LiteSettingsTile(
                icon: AppIcons.archive,
                tint: 5,
                title: 'Load .gguf file',
                subtitle: 'Phone storage theke model pick koro',
                chevron: false,
                onTap: _ggufBusy
                    ? null
                    : () async {
                        setState(() => _ggufBusy = true);
                        try {
                          final name =
                              await GgufEngine().pickAndImportModel();
                          if (name != null) {
                            await controller.setExtra('ggufModel', name);
                            await controller.setExtra(
                                'activeProvider', 'gguf');
                            if (mounted) {
                              setState(() => _message = 'Model added: $name');
                            }
                          }
                        } catch (e) {
                          if (mounted) setState(() => _message = '$e');
                        } finally {
                          if (mounted) setState(() => _ggufBusy = false);
                          await _refreshGguf();
                        }
                      },
              ),
              for (final model in _ggufModels)
                LiteSettingsTile(
                  icon: AppIcons.model,
                  tint: 1,
                  title: model.name,
                  subtitle:
                      '${LinuxEnv.formatBytes(model.bytes)} · ${model.quant}'
                      '${settings.stringExtra('ggufModel') == model.name ? ' · selected' : ''}',
                  chevron: false,
                  onTap: () async {
                    await controller.setExtra('ggufModel', model.name);
                    await controller.setExtra('activeProvider', 'gguf');
                    setState(() => _message =
                        'Selected ${model.name} — chat e gele load hobe');
                  },
                ),
              LiteSettingsTile(
                icon: AppIcons.done,
                tint: 2,
                title: 'Unload GGUF model',
                subtitle: 'llama-server bondho kore RAM chere dao',
                chevron: false,
                onTap: () async {
                  await GgufEngine().unload();
                  if (mounted) setState(() => _message = 'GGUF unloaded');
                },
              ),
            ],
          ),
          if (_message != null)
            Padding(
              padding: const EdgeInsets.all(16),
              child: SelectableText(_message!),
            ),
        ],
      ),
    );
  }
}
