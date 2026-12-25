import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../ui/theme/theme.dart';
import '../capabilities.dart';
import '../gemini_client.dart';
import '../lite_settings.dart';
import '../pets.dart';
import '../providers.dart';
import 'lite_widgets.dart';

/// Custom pet maker: describe -> selected model generates the pet
/// spec (emoji/colors/animation), or edit manually / upload an
/// image or GIF. Multiple pets, select/delete, live preview.
/// Honest: text model image banate pare na — spec banay; image
/// chaile upload koro.
class LitePetMakerPage extends ConsumerStatefulWidget {
  const LitePetMakerPage({super.key});

  @override
  ConsumerState<LitePetMakerPage> createState() => _State();
}

class _State extends ConsumerState<LitePetMakerPage> {
  final _describe = TextEditingController();
  bool _busy = false;
  String? _message;

  @override
  void dispose() {
    _describe.dispose();
    super.dispose();
  }

  List<PetSpec> _pets(LiteSettings settings) =>
      PetSpec.decodeList(settings.stringExtra('customPets'));

  Future<void> _savePets(List<PetSpec> pets, {String? selectId}) async {
    final controller = ref.read(liteSettingsProvider.notifier);
    await controller.setExtra('customPets', PetSpec.encodeList(pets));
    if (selectId != null) {
      await controller.setExtra('selectedPetId', selectId);
    }
    if (mounted) setState(() {});
  }

  Future<void> _generate() async {
    final description = _describe.text.trim();
    if (description.isEmpty || _busy) return;
    final settings = ref.read(liteSettingsProvider);
    final preset = providerById(settings.activeProvider);
    setState(() {
      _busy = true;
      _message = 'Selected model (${preset.label}) diye pet banacchi…';
    });
    try {
      final String text;
      if (preset.nativeGemini) {
        final client = GeminiClient(
          apiKey: settings.geminiApiKey,
          modelId: settings.modelId,
          thinkingLevel: settings.thinkingLevel,
        );
        final turn = await client.generate(
          systemInstruction: 'You design chat pets as JSON only.',
          contents: [
            {
              'role': 'user',
              'parts': [
                {'text': '${PetSpec.modelPrompt}$description'},
              ],
            },
          ],
          tools: const [],
        );
        text = turn.text;
      } else {
        final client = OpenAiCompatClient(
          baseUrl: preset.id == 'gguf'
              ? GgufBase.url
              : settings.providerBaseUrl(preset.id, preset.baseUrl),
          apiKey: settings.providerKey(preset.id),
          modelId:
              settings.providerModel(preset.id, preset.defaultModel),
        );
        text = await client.runToolLoop(
          systemInstruction: 'You design chat pets as JSON only.',
          messages: [
            {
              'role': 'user',
              'content': '${PetSpec.modelPrompt}$description',
            },
          ],
          declarations: const [],
          executeTool: (_) async => {'ok': false},
          maxIterations: 1,
        );
      }
      final pet = PetSpec.fromModelText(
        text,
        id: 'pet-${DateTime.now().millisecondsSinceEpoch}',
      );
      if (pet == null) {
        throw ProviderException(
            'Model JSON spec dilo na. Abar try koro ba manual banaw.');
      }
      final pets = [..._pets(settings), pet];
      await _savePets(pets, selectId: pet.id);
      if (mounted) {
        setState(() => _message =
            'Pet ready: ${pet.emoji} ${pet.name} (${pet.animation})');
      }
    } catch (e) {
      if (mounted) setState(() => _message = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _uploadImage(PetSpec pet) async {
    final picked = await NativeLite.pickFiles();
    if (picked.isEmpty) return;
    final file = picked.first;
    final path = file['path'] as String?;
    if (path == null || !await File(path).exists()) {
      if (mounted) {
        setState(() => _message =
            'Image path paowa gelo na — choto image/GIF pick koro.');
      }
      return;
    }
    final docs = await getApplicationSupportDirectory();
    final dir = Directory('${docs.path}/pets');
    await dir.create(recursive: true);
    final ext = path.contains('.') ? path.split('.').last : 'png';
    final target = File('${dir.path}/${pet.id}.$ext');
    await File(path).copy(target.path);
    final settings = ref.read(liteSettingsProvider);
    final pets = [
      for (final p in _pets(settings))
        if (p.id == pet.id) p.copyWith(imagePath: target.path) else p,
    ];
    await _savePets(pets);
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(liteSettingsProvider);
    final controller = ref.read(liteSettingsProvider.notifier);
    final pets = _pets(settings);
    final selectedId = settings.stringExtra('selectedPetId');
    final selected = pets.where((p) => p.id == selectedId).firstOrNull;
    return LitePage(
      title: 'Custom Pet Maker',
      child: ListView(
        padding: const EdgeInsets.only(top: 4, bottom: 24),
        children: [
          LiteSettingsSection(
            title: 'Model diye banaw',
            footer: const Text(
              'Selected provider/model pet spec banabe (emoji, color, '
              'animation). Text model image banate pare na — image/GIF '
              'chaile niche upload koro.',
            ),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: TextField(
                  controller: _describe,
                  decoration: const InputDecoration(
                    labelText: 'Pet describe koro',
                    hintText: 'e.g. sleepy blue cat, slow float, heart tap',
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: FilledButton(
                  onPressed: _busy ? null : _generate,
                  child: Text(_busy ? 'Banacchi…' : 'Generate pet'),
                ),
              ),
              if (_message != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: SelectableText(_message!),
                ),
            ],
          ),
          LiteSettingsSection(
            title: 'Preview (input er upore emn dekhabe)',
            children: [
              Padding(
                padding: const EdgeInsets.all(16),
                child: Row(
                  children: [
                    if (selected != null) PetPreview(pet: selected),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(selected == null
                          ? 'Default pet — niche ekta select koro'
                          : '${selected.name} · ${selected.animation} · '
                              'speed ${selected.speed.toStringAsFixed(1)} · '
                              'tap: ${selected.tapReaction}'),
                    ),
                  ],
                ),
              ),
            ],
          ),
          LiteSettingsSection(
            title: 'My pets',
            children: [
              if (pets.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(16),
                  child: Text('Ekhono custom pet nai.'),
                ),
              for (final pet in pets) ...[
                LiteSettingsTile(
                  icon: AppIcons.pet,
                  tint: 1,
                  title: '${pet.emoji} ${pet.name}',
                  subtitle:
                      '${pet.animation} · size ${pet.size.round()} · ${pet.position}'
                      '${pet.id == selectedId ? ' · selected' : ''}',
                  chevron: false,
                  onTap: () => controller.setExtra('selectedPetId', pet.id),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton(
                        onPressed: () => _uploadImage(pet),
                        child: const Text('Upload image/GIF'),
                      ),
                      OutlinedButton(
                        onPressed: () async {
                          final next = [
                            for (final p in pets)
                              if (p.id != pet.id) p,
                          ];
                          await _savePets(next,
                              selectId: pet.id == selectedId ? '' : null);
                        },
                        child: const Text('Delete'),
                      ),
                    ],
                  ),
                ),
                if (pet.id == selectedId) ...[
                  _slider('Size', pet.size, 24, 72, (v) async {
                    await _savePets([
                      for (final p in pets)
                        if (p.id == pet.id) p.copyWith(size: v) else p,
                    ]);
                  }),
                  _slider('Speed', pet.speed, 0.2, 3, (v) async {
                    await _savePets([
                      for (final p in pets)
                        if (p.id == pet.id) p.copyWith(speed: v) else p,
                    ]);
                  }),
                  _slider('Amplitude', pet.amplitude, 0, 16, (v) async {
                    await _savePets([
                      for (final p in pets)
                        if (p.id == pet.id) p.copyWith(amplitude: v) else p,
                    ]);
                  }),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                    child: Wrap(
                      spacing: 8,
                      children: [
                        for (final anim in const [
                          'bounce',
                          'float',
                          'spin',
                          'wave',
                          'blink',
                          'none',
                        ])
                          ChoiceChip(
                            label: Text(anim),
                            selected: pet.animation == anim,
                            onSelected: (_) async {
                              await _savePets([
                                for (final p in pets)
                                  if (p.id == pet.id)
                                    p.copyWith(animation: anim)
                                  else
                                    p,
                              ]);
                            },
                          ),
                        for (final pos in const ['left', 'right'])
                          ChoiceChip(
                            label: Text(pos),
                            selected: pet.position == pos,
                            onSelected: (_) async {
                              await _savePets([
                                for (final p in pets)
                                  if (p.id == pet.id)
                                    p.copyWith(position: pos)
                                  else
                                    p,
                              ]);
                            },
                          ),
                        for (final tap in const [
                          'jump',
                          'spin',
                          'shake',
                          'heart',
                        ])
                          ChoiceChip(
                            label: Text('tap:$tap'),
                            selected: pet.tapReaction == tap,
                            onSelected: (_) async {
                              await _savePets([
                                for (final p in pets)
                                  if (p.id == pet.id)
                                    p.copyWith(tapReaction: tap)
                                  else
                                    p,
                              ]);
                            },
                          ),
                      ],
                    ),
                  ),
                ],
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _slider(String label, double value, double min, double max,
      Future<void> Function(double) onChanged) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
      child: Row(
        children: [
          SizedBox(width: 84, child: Text(label)),
          Expanded(
            child: Slider(
              value: value.clamp(min, max),
              min: min,
              max: max,
              onChanged: (v) => onChanged(v),
            ),
          ),
          Text(value.toStringAsFixed(1)),
        ],
      ),
    );
  }
}

/// GGUF loopback base (avoid importing gguf.dart cycle in UI).
class GgufBase {
  static const url = 'http://127.0.0.1:8080/v1';
}

/// Animated pet preview / chat pet renderer.
class PetPreview extends StatefulWidget {
  const PetPreview({super.key, required this.pet, this.running = false});
  final PetSpec pet;
  final bool running;

  @override
  State<PetPreview> createState() => _PetPreviewState();
}

class _PetPreviewState extends State<PetPreview>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );
  bool _tapped = false;

  @override
  void initState() {
    super.initState();
    _sync();
  }

  void _sync() {
    _controller.duration =
        Duration(milliseconds: (900 / widget.pet.speed).round());
    if (widget.pet.animation == 'none') {
      _controller.stop();
    } else if (!_controller.isAnimating) {
      _controller.repeat(reverse: widget.pet.animation != 'spin');
    }
  }

  @override
  void didUpdateWidget(PetPreview old) {
    super.didUpdateWidget(old);
    _sync();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Color get _color {
    final hex = widget.pet.colorHex.replaceAll('#', '');
    final value = int.tryParse(hex, radix: 16);
    return value == null ? const Color(0xFF7C9A6D) : Color(0xFF000000 | value);
  }

  @override
  Widget build(BuildContext context) {
    final pet = widget.pet;
    return GestureDetector(
      onTap: () async {
        setState(() => _tapped = true);
        await Future<void>.delayed(const Duration(milliseconds: 450));
        if (mounted) setState(() => _tapped = false);
      },
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, child) {
          final t = _controller.value;
          final amp = pet.amplitude * (widget.running ? 1.5 : 1);
          var dx = 0.0;
          var dy = 0.0;
          var angle = 0.0;
          var scale = 1.0;
          switch (pet.animation) {
            case 'bounce':
              dy = -math.sin(t * math.pi) * amp;
            case 'float':
              dy = math.sin(t * math.pi * 2) * amp * 0.6;
            case 'spin':
              angle = t * math.pi * 2;
            case 'wave':
              angle = math.sin(t * math.pi * 2) * 0.35;
              dx = math.sin(t * math.pi * 2) * amp * 0.5;
            case 'blink':
              scale = 1 - math.sin(t * math.pi) * 0.12;
          }
          if (_tapped) {
            switch (pet.tapReaction) {
              case 'jump':
                dy -= 14;
              case 'spin':
                angle += math.pi;
              case 'shake':
                dx += 6;
              case 'heart':
                scale *= 1.25;
            }
          }
          return Transform.translate(
            offset: Offset(dx, dy),
            child: Transform.rotate(
              angle: angle,
              child: Transform.scale(scale: scale, child: child),
            ),
          );
        },
        child: Semantics(
          label: 'Pet ${pet.name}',
          child: DecoratedBox(
            decoration: ShapeDecoration(
              color: _color.withValues(alpha: 0.35),
              shape: const CircleBorder(),
            ),
            child: SizedBox.square(
              dimension: pet.size,
              child: pet.imagePath.isNotEmpty &&
                      File(pet.imagePath).existsSync()
                  ? ClipOval(
                      child: Image.file(File(pet.imagePath),
                          fit: BoxFit.cover))
                  : Center(
                      child: Text(
                        _tapped && pet.tapReaction == 'heart'
                            ? '💚'
                            : pet.emoji,
                        style: TextStyle(fontSize: pet.size * 0.55),
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}
