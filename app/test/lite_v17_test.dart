import 'package:flutter_test/flutter_test.dart';

import '../lib/lite/gguf.dart';
import '../lib/lite/lite_settings.dart';
import '../lib/lite/opencode.dart';
import '../lib/lite/plugin_catalog.dart';
import '../lib/lite/ui/i18n.dart';

void main() {
  group('language', () {
    test('Bangla default, English toggle', () {
      expect(LiteLang.of(const LiteSettings()).isBn, isTrue);
      expect(
          LiteLang.of(const LiteSettings(extras: {'uiLang': 'en'})).isBn,
          isFalse);
      expect(const LiteLang('bn').t('Aro', 'More'), 'Aro');
      expect(const LiteLang('en').t('Aro', 'More'), 'More');
    });
  });

  group('plugin market catalog', () {
    test('skill packs have prompts, MCP have commands, both languages', () {
      for (final e in marketCatalog) {
        expect(e.descBn, isNotEmpty, reason: e.id);
        expect(e.descEn, isNotEmpty, reason: e.id);
        if (e.kind == 'skill') expect(e.prompt, isNotEmpty, reason: e.id);
        if (e.kind == 'mcp') expect(e.command, contains('npx'), reason: e.id);
      }
      expect(marketCatalog.where((e) => e.kind == 'skill').length,
          greaterThanOrEqualTo(5));
      expect(marketCatalog.where((e) => e.kind == 'mcp').length,
          greaterThanOrEqualTo(3));
    });

    test('agentic tools list includes linux tools', () {
      final names = agenticTools.map((t) => t.$1).join(' ');
      expect(names, contains('run_linux_command'));
      expect(names, contains('install_linux_pack'));
    });
  });

  group('opencode multi-model', () {
    test('parse/encode roles, max 3', () {
      final choices = OpenCodeModelChoice.parse(
          'google/gemini-x:primary,groq/llama:subagent,'
          'gguf/model-q4.gguf:compare,deepseek/chat:primary');
      expect(choices.length, 3);
      expect(choices[0].role, 'primary');
      expect(choices[1].role, 'subagent');
      expect(choices[2].provider, 'gguf');
      expect(choices[2].model, 'model-q4.gguf');
      expect(OpenCodeModelChoice.encode(choices),
          'google/gemini-x:primary,groq/llama:subagent,gguf/model-q4.gguf:compare');
    });

    test('bad entries skipped, bad role becomes primary', () {
      final choices =
          OpenCodeModelChoice.parse('junk,groq/llama:weird,:primary');
      expect(choices.length, 1);
      expect(choices.single.role, 'primary');
    });
  });

  group('gguf server command', () {
    test('phone-safe args: one slot, small ctx/batch, mmap, log', () {
      final cmd = GgufEngine.serverCommand('Qwen 3B.Q5_K_M.gguf', 2048, 256);
      expect(cmd, contains("-m '/root/models/Qwen 3B.Q5_K_M.gguf'"));
      expect(cmd, contains('-c 2048 -np 1 -b 512 -ub 256'));
      expect(cmd, contains('--load-mode mmap --no-warmup'));
      expect(cmd, contains('>>/var/log/lite-gguf.log 2>&1'));
    });
  });
}
