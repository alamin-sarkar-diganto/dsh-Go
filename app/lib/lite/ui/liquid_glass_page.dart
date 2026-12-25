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
                            Text('Press and hold me — squish + spring bounce'),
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
            title: 'Theme',
            footer: const Text(
              'Default = solid cards. Liquid Glass = glass cards over the '
              'app backdrop. Custom Photo + Glass = your photo behind '
              'glass cards, with blur and dim controls.',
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
                ('default', 'Default', 'Solid cards, fastest'),
                ('liquid', 'Liquid Glass', 'Glass cards, editable below'),
                ('photo', 'Custom Photo + Glass', 'Your photo background behind glass'),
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
                title: 'Pick background photo',
                subtitle: settings.stringExtra('liquidGlassPhoto').isEmpty
                    ? 'No photo picked yet'
                    : 'Photo set — pick again to change',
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
              slider('Photo blur', 'Blur applied to the background photo.',
                  settings.doubleExtra('liquidGlassPhotoBlur', fallback: 12),
                  0, 40, 'liquidGlassPhotoBlur',
                  format: (v) => v.toStringAsFixed(0)),
              slider('Photo dim', 'Dark overlay over the photo for readable text.',
                  settings.doubleExtra('liquidGlassPhotoDim', fallback: 0.35),
                  0, 0.85, 'liquidGlassPhotoDim',
                  format: (v) => '${(v * 100).round()}%'),
            ],
          ),
          LiteSettingsSection(
            title: 'Liquid Glass',
            footer: const Text(
              'Real backdrop blur, translucent fill, specular border and '
              'spring press animation on settings/project cards. Blur is '
              'capped for smooth performance on this phone; turn it off '
              'any time to return to solid cards.',
            ),
            children: [
              LiteSettingsSwitchTile(
                icon: Icons.blur_on,
                tint: 3,
                title: 'Enable liquid glass cards',
                subtitle: 'Glass cards across Settings and project lists',
                value: config.enabled,
                onChanged: (v) => controller.setBoolExtra('liquidGlass', v),
              ),
              slider('Blur amount', 'How frosted the glass looks (backdrop blur).',
                  config.blur, 0, 30, 'liquidGlassBlur',
                  format: (v) => v.toStringAsFixed(0)),
              slider('Transparency', 'Fill opacity. Lower = see-through glass.',
                  config.opacity, 0.1, 0.95, 'liquidGlassOpacity',
                  format: (v) => '${(v * 100).round()}%'),
              slider('Squish intensity', 'How much the card squeezes when pressed.',
                  config.squish, 0, 0.12, 'liquidGlassSquish',
                  format: (v) => '${(v * 100).toStringAsFixed(1)}%'),
              slider('Spring stiffness', 'Higher = snappier bounce back.',
                  config.stiffness, 80, 600, 'liquidGlassStiffness',
                  format: (v) => v.toStringAsFixed(0)),
              slider('Spring damping', 'Lower = more jelly wobble, higher = calm.',
                  config.damping, 5, 40, 'liquidGlassDamping',
                  format: (v) => v.toStringAsFixed(0)),
              slider('Animation duration', 'Nominal settle time budget.',
                  config.durationMs.toDouble(), 150, 900, 'liquidGlassDuration',
                  format: (v) => '${v.round()} ms'),
            ],
          ),
          LiteSettingsSection(
            title: 'Presets',
            footer: const Text('One tap sets blur, opacity and spring together.'),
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
                      label: const Text('Reset'),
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
