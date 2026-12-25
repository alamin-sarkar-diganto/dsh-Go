import 'package:flutter_test/flutter_test.dart';

import '../lib/lite/linux_env.dart';
import '../lib/lite/lite_settings.dart';
import '../lib/lite/pets.dart';
import '../lib/lite/providers.dart';
import '../lib/lite/ui/liquid_glass.dart';

void main() {
  group('provider presets', () {
    test('all presets have English description and sane base URL', () {
      for (final preset in providerPresets) {
        expect(preset.description, isNotEmpty, reason: preset.id);
        if (!preset.nativeGemini && preset.id != 'custom') {
          expect(preset.baseUrl, startsWith('http'), reason: preset.id);
        }
        if (preset.id != 'custom') {
          expect(preset.defaultModel, isNotEmpty, reason: preset.id);
        }
      }
    });

    test('groq/nvidia/openrouter/deepseek/gguf present', () {
      final ids = providerPresets.map((p) => p.id).toSet();
      expect(ids,
          containsAll(['gemini', 'groq', 'nvidia', 'openrouter', 'deepseek', 'gguf', 'custom']));
    });
  });

  group('package packs', () {
    test('every pack has English description', () {
      for (final entry in LinuxEnv.packagePacks.entries) {
        expect(entry.value.description, isNotEmpty, reason: entry.key);
        expect(entry.value.packages, isNotEmpty, reason: entry.key);
      }
      expect(LinuxEnv.packagePacks.keys,
          containsAll(['python', 'node', 'git', 'build', 'android']));
    });

    test('format helpers', () {
      expect(LinuxEnv.formatBytes(1536), contains('KB'));
      expect(LinuxEnv.formatSpeed(2 * 1024 * 1024), contains('MB/s'));
      expect(LinuxEnv.formatDuration(125), '2m 05s');
    });
  });

  group('pet config', () {
    test('json round trip', () {
      const pet = PetSpec(
        id: 'p1',
        name: 'Mimi',
        emoji: '🐱',
        animation: 'wave',
        speed: 1.5,
        position: 'right',
      );
      final back = PetSpec.fromJson(pet.toJson());
      expect(back.name, 'Mimi');
      expect(back.animation, 'wave');
      expect(back.speed, 1.5);
      expect(back.position, 'right');
    });
  });

  group('liquid glass config', () {
    test('clamps out-of-range values', () {
      final config = LiquidGlassConfig.fromSettings(
        const LiteSettings(extras: {
          'liquidGlass': 'true',
          'liquidGlassBlur': '999',
          'liquidGlassOpacity': '0.01',
          'liquidGlassSquish': '5',
          'liquidGlassStiffness': '1',
          'liquidGlassDamping': '999',
          'liquidGlassDuration': '99999',
        }),
      );
      expect(config.enabled, isTrue);
      expect(config.blur, 30);
      expect(config.opacity, 0.1);
      expect(config.squish, 0.12);
      expect(config.stiffness, 80);
      expect(config.damping, 40);
      expect(config.durationMs, 900);
    });

    test('presets are enabled and in range', () {
      for (final preset in LiquidGlassConfig.presets.values) {
        expect(preset.enabled, isTrue);
        expect(preset.blur, inInclusiveRange(0, 30));
        expect(preset.opacity, inInclusiveRange(0.1, 0.95));
      }
    });
  });

  group('settings provider helpers', () {
    test('provider key/model/base url resolution', () {
      const settings = LiteSettings(
        geminiApiKey: 'g-key',
        providerKeys: {'groq': 'groq-key'},
        extras: {
          'activeProvider': 'groq',
          'engine': 'opencode',
          'providerModel:groq': 'llama-x',
        },
      );
      expect(settings.activeProvider, 'groq');
      expect(settings.engine, 'opencode');
      expect(settings.providerKey('gemini'), 'g-key');
      expect(settings.providerKey('groq'), 'groq-key');
      expect(settings.providerModel('groq', 'fallback'), 'llama-x');
      expect(settings.providerModel('nvidia', 'fallback'), 'fallback');
    });
  });
}
