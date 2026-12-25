import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import '../lib/lite/gguf.dart';
import '../lib/lite/providers.dart';
import '../lib/lite/ui/chat_screen.dart';

void main() {
  group('v1.8.3 GGUF R8 + metadata + thinking', () {
    test('proguard keeps JNI callback onToken name', () {
      final rules =
          File('android/app/proguard-rules.pro').readAsStringSync();
      expect(rules, contains('-keep class com.diganto.liteagent.**'));
      expect(rules, contains('void onToken(java.lang.String);'));
      final kt = File(
              'android/app/src/main/kotlin/com/diganto/liteagent/LlamaNative.kt')
          .readAsStringSync();
      expect(kt, contains('@androidx.annotation.Keep'));
      expect(kt, contains('fun onToken(piece: String)'));
    });

    test('truncated GGUF header still returns parsed arch/ctx', () {
      // Minimal GGUF: magic, version, tensorCount=0, kvCount=2,
      // general.architecture=qwen2, qwen2.context_length=32768,
      // then a huge tokenizer array that is cut off (16MB head).
      final b = BytesBuilder();
      void u32(int v) =>
          b.add((ByteData(4)..setUint32(0, v, Endian.little))
              .buffer
              .asUint8List());
      void u64(int v) =>
          b.add((ByteData(8)..setUint64(0, v, Endian.little))
              .buffer
              .asUint8List());
      void str(String s) {
        u64(s.length);
        b.add(s.codeUnits);
      }

      b.add('GGUF'.codeUnits);
      u32(3); // version
      u64(0); // tensors
      u64(3); // kv
      str('general.architecture');
      u32(8);
      str('qwen2');
      str('qwen2.context_length');
      u32(4);
      u32(32768);
      str('tokenizer.ggml.tokens');
      u32(9); // array
      u32(8); // of string
      u64(151936);
      str('a'); // then truncated
      final meta = parseGgufMetadata(b.toBytes());
      expect(meta['general.architecture'], 'qwen2');
      expect(meta['qwen2.context_length'], 32768);
    });

    test('About version pubspec er sathe mile (purono version na)', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      final v = RegExp(r'version: ([0-9.]+)').firstMatch(pubspec)!.group(1);
      final settings =
          File('lib/lite/ui/settings_page.dart').readAsStringSync();
      expect(settings, contains("value: '$v'"));
    });

    test('Ollama Cloud + Local provider preset ache', () {
      final cloud = providerById('ollama');
      expect(cloud.baseUrl, 'https://ollama.com/v1');
      final local = providerById('ollama-local');
      expect(local.baseUrl, contains('11434'));
    });

    test('thinking label strips terminal prefixes', () {
      expect(liteThinkingLabel(r'$ write_file main.dart'),
          'write_file main.dart');
      expect(liteThinkingLabel('> hello'), 'hello');
      expect(liteThinkingLabel('✓ git push'), 'git push');
      expect(liteThinkingLabel('done'), 'Kaj sesh');
      expect(liteThinkingLabel('error: boom'), 'Problem: boom');
    });
  });
}
