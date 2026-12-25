import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ui/theme/theme.dart';
import '../lite_settings.dart';
import '../gguf.dart';
import '../linux_env.dart';
import '../opencode.dart';
import '../providers.dart';
import 'i18n.dart';
import 'lite_widgets.dart';

/// Settings > Providers & Engine. One project, every engine:
/// Direct (Pi tools) with Gemini/Groq/NVIDIA/OpenRouter/DeepSeek/
/// custom OpenAI-compatible, or OpenCode inside Ubuntu. Switching
/// never touches project files or chat history.
/// [section]: 'all' | 'provider' (AI Provider tab) | 'engine'
/// (Agent Engine tab: Direct/OpenCode + multi-model + GGUF).
/// [embedded] renders without its own page scaffold (settings tab).
class LiteProvidersPage extends ConsumerStatefulWidget {
  const LiteProvidersPage({super.key, this.section = 'all', this.embedded = false});
  final String section;
  final bool embedded;

  @override
  ConsumerState<LiteProvidersPage> createState() => _State();
}

class _State extends ConsumerState<LiteProvidersPage> {
  final _keyControllers = <String, TextEditingController>{};
  final _modelControllers = <String, TextEditingController>{};
  final _baseControllers = <String, TextEditingController>{};
  String? _busy;
  String? _message;
  bool _opencodeInstalled = false;
  bool _llamaInstalled = false;
  bool _ggufBusy = false;
  PackProgress? _ggufProgress;
  List<GgufModelInfo> _ggufModels = const [];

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
    for (final c in _baseControllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  TextEditingController _keyFor(String id) =>
      _keyControllers.putIfAbsent(id, TextEditingController.new);
  TextEditingController _modelFor(String id, String initial) =>
      _modelControllers.putIfAbsent(
          id, () => TextEditingController(text: initial));
  TextEditingController _baseFor(String id, String initial) =>
      _baseControllers.putIfAbsent(
          id, () => TextEditingController(text: initial));

  Future<void> _refreshGguf() async {
    final engine = GgufEngine();
    final installed = await engine.isInstalled().catchError((_) => false);
    final models = await engine.listModels().catchError(
        (_) => <GgufModelInfo>[]);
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
    final body = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.section != 'provider')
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
                subtitle: settings.engine == 'direct' ? 'Active' : 'Use korte chap dao',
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
          if (widget.section != 'provider') _multiModelSection(settings, controller),
          if (widget.section != 'engine')
          for (final preset in providerPresets)
            LiteSettingsSection(
              title: preset.label,
              footer: Text(
                '${preset.description}\n'
                '${preset.nativeGemini ? 'Native Gemini API.' : 'OpenAI-compatible · ${preset.baseUrl.isEmpty ? 'custom base URL' : preset.baseUrl}'} '
                'Key phone er secure storage ei thake.',
              ),
              children: [
                LiteSettingsTile(
                  icon: AppIcons.model,
                  tint: 3,
                  title: settings.activeProvider == preset.id
                      ? 'Active provider'
                      : 'Ei provider use koro',
                  subtitle: settings.providerKey(preset.id).isEmpty
                      ? 'API key save kora nai'
                      : 'API key save ache',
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
                            ? 'Key bosaw'
                            : 'Save ache — bodlate notun bosaw',
                      ),
                    ),
                  ),
                  if (preset.id == 'custom' ||
                      preset.id == 'ollama' ||
                      preset.id == 'ollama-local')
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                      child: TextField(
                        controller: _baseFor(
                          preset.id,
                          settings.providerBaseUrl(
                              preset.id, preset.baseUrl),
                        ),
                        decoration: InputDecoration(
                          labelText: 'Base URL (OpenAI-compatible)',
                          hintText: preset.baseUrl.isEmpty
                              ? 'https://api.example.com/v1'
                              : preset.baseUrl,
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
                            if (preset.id == 'custom' ||
                                preset.id == 'ollama' ||
                                preset.id == 'ollama-local') {
                              await controller.setExtra(
                                  'providerBaseUrl:${preset.id}',
                                  _baseFor(preset.id, '').text.trim());
                            }
                            await controller.setExtra(
                                'providerModel:${preset.id}',
                                _modelFor(preset.id, '').text.trim());
                            if (mounted) {
                              setState(
                                  () => _message = '${preset.label} saved');
                            }
                          },
                          child: const Text('Save koro'),
                        ),
                        OutlinedButton(
                          onPressed:
                              _busy == preset.id ? null : () => _fetchModels(preset),
                          child: Text(_busy == preset.id
                              ? 'Antese…'
                              : 'Model ano'),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          if (widget.section != 'provider')
          LiteSettingsSection(
            title: 'GGUF local models',
            footer: const Text(
              'PocketPal er moto native engine — Ubuntu lage na, je '
              'kono .gguf model try kora jabe. Boro model slow hobe / '
              'RAM beshi lagbe, kintu block nai.',
            ),
            children: [
              LiteSettingsTile(
                icon: AppIcons.archive,
                tint: 4,
                title: _llamaInstalled
                    ? 'Native llama.cpp ${GgufEngine.version} ready'
                    : 'Native engine pawa gelo na',
                subtitle: 'APK er vitorei ache · download/Ubuntu lage na',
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
                      '${model.arch.isEmpty ? '' : ' · ${model.arch}'}'
                      '${model.params > 0 ? ' · ${(model.params / 1e9).toStringAsFixed(1)}B params' : ''}'
                      '${model.contextLength > 0 ? ' · ctx ${model.contextLength}' : ''}'
                      '\n${ggufRamEstimate(model.bytes, settings.doubleExtra('ggufCtx', fallback: 2048).round())}'
                      '${settings.stringExtra('ggufModel') == model.name ? ' · selected' : ''}',
                  chevron: false,
                  onTap: () async {
                    await controller.setExtra('ggufModel', model.name);
                    if (settings.boolExtra('ggufAutoSelect',
                        fallback: true)) {
                      await controller.setExtra('activeProvider', 'gguf');
                    }
                    setState(() => _message =
                        'Selected ${model.name} — chat e gele load hobe');
                  },
                ),
              _ggufSlider(settings, controller, 'Context size',
                  'ggufCtx', 2048, 512, 8192, 15, (v) => '${v.round()}'),
              _ggufSlider(settings, controller, 'Temperature',
                  'ggufTemp', 0.7, 0, 2, 20, (v) => v.toStringAsFixed(2)),
              _ggufSlider(settings, controller, 'Top P', 'ggufTopP',
                  0.9, 0.1, 1, 18, (v) => v.toStringAsFixed(2)),
              _ggufSlider(settings, controller, 'Top K', 'ggufTopK', 40,
                  0, 200, 40, (v) => '${v.round()}'),
              _ggufSlider(settings, controller, 'Repeat penalty',
                  'ggufRepeat', 1.1, 1, 2, 20,
                  (v) => v.toStringAsFixed(2)),
              LiteSettingsSwitchTile(
                icon: AppIcons.model,
                tint: 3,
                title: 'Load hole auto Use',
                subtitle:
                    'GGUF load/select korlei active provider hoye jabe',
                value: settings.boolExtra('ggufAutoSelect', fallback: true),
                onChanged: (v) =>
                    controller.setBoolExtra('ggufAutoSelect', v),
              ),
              if (settings.stringExtra('ggufModel').isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                  child: FilledButton.icon(
                    icon: const Icon(AppIcons.done, size: 18),
                    label: Text(
                        'Use GGUF: ${settings.stringExtra('ggufModel')}'),
                    onPressed: () async {
                      await controller.setExtra('activeProvider', 'gguf');
                      if (mounted) {
                        setState(() => _message =
                            'GGUF active provider — chat e message pathalei cholbe');
                      }
                    },
                  ),
                ),
              LiteSettingsTile(
                icon: AppIcons.done,
                tint: 2,
                title: 'Unload GGUF model',
                subtitle: 'Native model bondho kore RAM chere dao',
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
      );
    if (widget.embedded) return body;
    return LitePage(
      title: 'Providers & Engine',
      child: ListView(
        padding: const EdgeInsets.only(top: 4, bottom: 24),
        children: [body],
      ),
    );
  }


  Widget _ggufSlider(LiteSettings settings, dynamic controller,
      String label, String key, double fallback, double min, double max,
      int divisions, String Function(double) format) {
    final value = settings.doubleExtra(key, fallback: fallback)
        .clamp(min, max)
        .toDouble();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            Expanded(child: Text(label)),
            Text(format(value)),
          ]),
          Slider(
            value: value,
            min: min,
            max: max,
            divisions: divisions,
            label: format(value),
            onChanged: (v) => controller.setExtra(key, '$v'),
          ),
        ],
      ),
    );
  }

  /// OpenCode multi-model: pick 2-3 models with roles
  /// (primary / subagent / compare), used together in one run.
  Widget _multiModelSection(LiteSettings settings, dynamic controller) {
    final lang = LiteLang.of(settings);
    final choices =
        OpenCodeModelChoice.parse(settings.stringExtra('opencodeModels'));
    final candidates = <(String, String)>[
      ('google', settings.modelId),
      for (final preset in providerPresets)
        if (preset.id != 'gemini' && preset.id != 'custom')
          (
            preset.id,
            preset.id == 'gguf'
                ? settings.stringExtra('ggufModel',
                    fallback: preset.defaultModel)
                : settings.providerModel(preset.id, preset.defaultModel),
          ),
    ];
    Future<void> save(List<OpenCodeModelChoice> next) =>
        controller.setExtra(
            'opencodeModels', OpenCodeModelChoice.encode(next));
    return LiteSettingsSection(
      title: lang.t('OpenCode multi-model (2-3 ta eksathe)',
          'OpenCode multi-model (2-3 together)'),
      footer: Text(lang.t(
        'Primary main answer dibe, subagent seta review/improve '
            'korbe, compare alada answer dibe tulona korar jonno. '
            'Role chip e tap kore role bodlao. Max 3 ta.',
        'Primary answers, subagent reviews/improves it, compare '
            'answers independently. Tap a role chip to change role. '
            'Max 3 models.',
      )),
      children: [
        if (choices.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
            child: Text(lang.t(
                'Ekhono model select kora nai — niche theke add koro.',
                'No model selected yet — add from below.')),
          ),
        for (var i = 0; i < choices.length; i++)
          LiteSettingsTile(
            icon: AppIcons.model,
            tint: i,
            title: choices[i].label,
            subtitle: choices[i].role,
            trailing: Wrap(spacing: 6, children: [
              ActionChip(
                label: Text(choices[i].role),
                onPressed: () {
                  final roles = OpenCodeModelChoice.roles;
                  final next = [...choices];
                  next[i] = OpenCodeModelChoice(
                    choices[i].provider,
                    choices[i].model,
                    roles[(roles.indexOf(choices[i].role) + 1) %
                        roles.length],
                  );
                  save(next);
                },
              ),
              IconButton(
                icon: const Icon(AppIcons.delete, size: 18),
                onPressed: () => save([...choices]..removeAt(i)),
              ),
            ]),
            chevron: false,
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
          child: Wrap(spacing: 8, runSpacing: 8, children: [
            for (final (provider, model) in candidates)
              ActionChip(
                label: Text('+ $provider/$model'),
                onPressed: choices.length >= 3 ||
                        choices.any((c) =>
                            c.provider == provider && c.model == model)
                    ? null
                    : () => save([
                          ...choices,
                          OpenCodeModelChoice(
                            provider,
                            model,
                            choices.isEmpty
                                ? 'primary'
                                : choices.length == 1
                                    ? 'subagent'
                                    : 'compare',
                          ),
                        ]),
              ),
          ]),
        ),
      ],
    );
  }
}
