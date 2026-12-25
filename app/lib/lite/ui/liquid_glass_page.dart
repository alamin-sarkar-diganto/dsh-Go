import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../capabilities.dart';
import '../lite_settings.dart';
import 'liquid_glass.dart';
import 'lite_widgets.dart';

/// Settings > Appearance > Liquid Glass: editable blur, opacity,
/// squish/spring, presets, reset, live preview.
class LiteLiquidGlassPage extends ConsumerWidget {
  const LiteLiquidGlassPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(liteSettingsProvider);
    final controller = ref.read(liteSettingsProvider.notifier);
    final config = LiquidGlassConfig.fromSettings(settings);
    final scheme = Theme.of(context).colorScheme;

    Future<void> set(String key, Object value) =>
        controller.setExtra(key, '$value');

    Widget slider(
      String label,
      String description,
      double value,
      double min,
      double max,
      String key, {
      String Function(double)? format,
    }) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(child: Text(label, style: liteRowTitleStyle(context))),
                Text(format?.call(value) ?? value.toStringAsFixed(2)),
              ],
            ),
            Text(description,
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: scheme.onSurfaceVariant)),
            Slider(
              value: value.clamp(min, max),
              min: min,
              max: max,
              onChanged: (v) => set(key, v),
            ),
          ],
        ),
      );
    }

    return Scaffold(
      appBar: AppBar(title: const Text('Liquid Glass')),
      body: ListView(
        padding: const EdgeInsets.only(top: 12, bottom: 24),
        children: [
          // Live preview over a colorful backdrop so blur shows.
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(28),
              child: Container(
                height: 190,
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    colors: [Color(0xFF7C9A6D), Color(0xFF4A7C9B), Color(0xFFC98A5E)],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                ),
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: LiquidGlassCard(
                      config: config.copyEnabled(),
                      child: const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 28, vertical: 22),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text('Liquid Glass',
                                style: TextStyle(
                                    fontSize: 20, fontWeight: FontWeight.w700)),
                            SizedBox(height: 6),
                            Text('Chepe dhoro — squish + spring bounce hobe'),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          LiteSettingsSection(
            title: 'Theme bachai',
            footer: const Text(
              'Default = solid card. Liquid Glass = pichoner rong bend hoye '
              'dekhabe emon glass card. Custom Photo + Glass = tomar '
              'photo pichone, glass card upore.',
            ),
            children: [
              RadioGroup<String>(
                groupValue:
                    settings.stringExtra('themeOption', fallback: 'default'),
                onChanged: (v) async {
                  if (v == null) return;
                  await controller.setExtra('themeOption', v);
                  await controller.setBoolExtra('liquidGlass', v != 'default');
                },
                child: Column(
                  children: [
              for (final (id, label, desc) in const [
                ('default', 'Default', 'Solid card, sobcheye fast'),
                ('liquid', 'Liquid Glass', 'Glass card, niche sajate parba'),
                ('photo', 'Nijer Photo + Glass', 'Tomar photo pichone, glass upore'),
              ])
                RadioListTile<String>(
                  value: id,
                  title: Text(label),
                  subtitle: Text(desc),
                ),
                  ],
                ),
              ),
              LiteSettingsTile(
                icon: Icons.photo_library_outlined,
                tint: 2,
                title: 'Background photo bachai',
                subtitle: settings.stringExtra('liquidGlassPhoto').isEmpty
                    ? 'Ekhono photo bachai hoy nai'
                    : 'Photo set ache — bodlate abar bachai koro',
                onTap: () async {
                  final picked = await NativeLite.pickFiles();
                  if (picked.isEmpty) return;
                  final path = picked.first['path'] as String?;
                  if (path == null || !await File(path).exists()) return;
                  final docs = await getApplicationSupportDirectory();
                  final ext = path.contains('.') ? path.split('.').last : 'jpg';
                  final target = File('${docs.path}/glass_background.$ext');
                  await File(path).copy(target.path);
                  await controller.setExtra('liquidGlassPhoto', target.path);
                  await controller.setExtra('themeOption', 'photo');
                  await controller.setBoolExtra('liquidGlass', true);
                },
              ),
              slider('Photo blur', 'Background photo kotota blur hobe.',
                  settings.doubleExtra('liquidGlassPhotoBlur', fallback: 12),
                  0, 40, 'liquidGlassPhotoBlur',
                  format: (v) => v.toStringAsFixed(0)),
              slider('Photo dim', 'Lekha porar jonno photo kotota kalo hobe.',
                  settings.doubleExtra('liquidGlassPhotoDim', fallback: 0.35),
                  0, 0.85, 'liquidGlassPhotoDim',
                  format: (v) => '${(v * 100).round()}%'),
            ],
          ),
          LiteSettingsSection(
            title: 'Liquid Glass',
            footer: const Text(
              'Pichoner jinish bend hoye dekhabe (refraction), blur ar '
              'spring press animation. Phone smooth rakhar jonno blur '
              'limit kora; off korlei solid card fire asbe.',
            ),
            children: [
              LiteSettingsSwitchTile(
                icon: Icons.blur_on,
                tint: 3,
                title: 'Liquid glass card chalu',
                subtitle: 'Settings ar project list e glass card',
                value: config.enabled,
                onChanged: (v) => controller.setBoolExtra('liquidGlass', v),
              ),
              slider('Blur poriman', 'Glass kotota frosted dekhabe.',
                  config.blur, 0, 30, 'liquidGlassBlur',
                  format: (v) => v.toStringAsFixed(0)),
              slider('Transparency', 'Kom mane beshi see-through glass.',
                  config.opacity, 0.1, 0.95, 'liquidGlassOpacity',
                  format: (v) => '${(v * 100).round()}%'),
              slider('Squish', 'Chap dile card kotota chepe jabe.',
                  config.squish, 0, 0.12, 'liquidGlassSquish',
                  format: (v) => '${(v * 100).toStringAsFixed(1)}%'),
              slider('Spring stiffness', 'Beshi mane taratari bounce back.',
                  config.stiffness, 80, 600, 'liquidGlassStiffness',
                  format: (v) => v.toStringAsFixed(0)),
              slider('Spring damping', 'Kom mane jelly wobble, beshi mane shanto.',
                  config.damping, 5, 40, 'liquidGlassDamping',
                  format: (v) => v.toStringAsFixed(0)),
              slider('Animation somoy', 'Bounce sesh hote kotokkhon lagbe.',
                  config.durationMs.toDouble(), 150, 900, 'liquidGlassDuration',
                  format: (v) => '${v.round()} ms'),
            ],
          ),
          LiteSettingsSection(
            title: 'Preset',
            footer: const Text('Ek chap e blur, transparency ar spring set hoye jabe.'),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final entry in LiquidGlassConfig.presets.entries)
                      ActionChip(
                        label: Text(entry.key),
                        onPressed: () async {
                          final p = entry.value;
                          await controller.setBoolExtra('liquidGlass', true);
                          await set('liquidGlassBlur', p.blur);
                          await set('liquidGlassOpacity', p.opacity);
                          await set('liquidGlassSquish', p.squish);
                          await set('liquidGlassStiffness', p.stiffness);
                          await set('liquidGlassDamping', p.damping);
                          await set('liquidGlassDuration', p.durationMs);
                        },
                      ),
                    ActionChip(
                      label: const Text('Reset koro'),
                      onPressed: () async {
                        const d = LiquidGlassConfig();
                        await set('liquidGlassBlur', d.blur);
                        await set('liquidGlassOpacity', d.opacity);
                        await set('liquidGlassSquish', d.squish);
                        await set('liquidGlassStiffness', d.stiffness);
                        await set('liquidGlassDamping', d.damping);
                        await set('liquidGlassDuration', d.durationMs);
                      },
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

extension on LiquidGlassConfig {
  LiquidGlassConfig copyEnabled() => LiquidGlassConfig(
        enabled: true,
        blur: blur,
        opacity: opacity,
        squish: squish,
        stiffness: stiffness,
        damping: damping,
        durationMs: durationMs,
      );
}
