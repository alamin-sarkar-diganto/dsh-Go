import 'package:flutter_test/flutter_test.dart';

import '../lib/lite/lite_settings.dart';

void main() {
  group('v1.8.1 GGUF no-key gate', () {
    test('GGUF selected + no API key = send allowed (native)', () {
      const s = LiteSettings(
        loaded: true,
        extras: {
          'activeProvider': 'gguf',
          'ggufModel': 'Qwen2.5-Coder-3B-Instruct-abliterated.Q5_K_M.gguf',
        },
      );
      expect(s.hasGeminiKey, isFalse);
      expect(s.ggufSelected, isTrue);
      expect(s.sendBlockReason, '');
      expect(s.isConfigured, isTrue);
      expect(s.providerKey('gguf'), '');
    });

    test('GGUF selected but no model = Bangla load message gate', () {
      const s = LiteSettings(
        loaded: true,
        extras: {'activeProvider': 'gguf'},
      );
      expect(s.sendBlockReason, 'gguf-no-model');
    });

    test('Gemini selected + no key = still blocked', () {
      const s = LiteSettings(loaded: true);
      expect(s.sendBlockReason, 'no-api-key');
    });

    test('Gemini selected + key = allowed', () {
      const s = LiteSettings(loaded: true, geminiApiKey: 'test-key');
      expect(s.sendBlockReason, '');
    });

    test('OpenCode all-GGUF choices + no key = allowed', () {
      const s = LiteSettings(
        loaded: true,
        extras: {
          'activeProvider': 'gemini',
          'engine': 'opencode',
          'opencodeModels': 'gguf/qwen3b:primary,gguf/qwen3b:compare',
        },
      );
      expect(s.opencodeAllGguf, isTrue);
      expect(s.sendBlockReason, '');
    });

    test('selection persists via extras (restart reload shape)', () {
      // extras JSON round-trip is how SharedPreferences reloads it.
      const before = LiteSettings(
        loaded: true,
        extras: {'activeProvider': 'gguf', 'ggufModel': 'm.gguf'},
      );
      final after = LiteSettings(loaded: true, extras: before.extras);
      expect(after.activeProvider, 'gguf');
      expect(after.sendBlockReason, '');
    });
  });
}
