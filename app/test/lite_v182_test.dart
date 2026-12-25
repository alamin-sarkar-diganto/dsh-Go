import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import '../lib/lite/gguf.dart';
import '../lib/lite/lite_settings.dart';

void main() {
  group('v1.8.2 GGUF run fix', () {
    test('GGUF selected + no key still sends (native, no gate)', () {
      const s = LiteSettings(
        loaded: true,
        extras: {
          'activeProvider': 'gguf',
          'ggufModel': 'Qwen2.5-Coder-3B-Instruct-abliterated.Q5_K_M.gguf',
        },
      );
      expect(s.sendBlockReason, '');
    });

    test('bad magic model header is rejected by metadata parser', () {
      expect(
        () => parseGgufMetadata(Uint8List.fromList(List.filled(64, 0))),
        throwsFormatException,
      );
    });

    test('quant label from file_type (Q5_K_M = 17)', () {
      expect(ggufFileTypeName(17), 'Q5_K_M');
      expect(ggufFileTypeName(15), 'Q4_K_M');
    });

    test('RAM estimate is a warning label, never a block', () {
      final label = ggufRamEstimate(2200 * 1024 * 1024, 2048);
      expect(label, contains('GB RAM'));
    });
  });
}
