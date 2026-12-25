import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import '../lib/lite/gguf.dart';

Uint8List buildGguf() {
  final out = BytesBuilder();
  void u32(int v) =>
      out.add((ByteData(4)..setUint32(0, v, Endian.little)).buffer.asUint8List());
  void u64(int v) =>
      out.add((ByteData(8)..setUint64(0, v, Endian.little)).buffer.asUint8List());
  void str(String s) {
    final b = utf8.encode(s);
    u64(b.length);
    out.add(b);
  }

  out.add(utf8.encode('GGUF'));
  u32(3); // version
  u64(2); // tensors
  u64(4); // kv
  str('general.architecture');
  u32(8);
  str('qwen2');
  str('general.name');
  u32(8);
  str('Qwen2.5-Coder-3B');
  str('general.file_type');
  u32(4);
  u32(17); // Q5_K_M
  str('qwen2.context_length');
  u32(4);
  u32(32768);
  // tensor 1: 100x200, tensor 2: 50
  str('token_embd.weight');
  u32(2);
  u64(100);
  u64(200);
  u32(0);
  u64(0);
  str('output.weight');
  u32(1);
  u64(50);
  u32(0);
  u64(0);
  return out.toBytes();
}

void main() {
  group('gguf metadata', () {
    test('parses arch, name, file_type, ctx, params', () {
      final meta = parseGgufMetadata(buildGguf());
      expect(meta['general.architecture'], 'qwen2');
      expect(meta['general.name'], 'Qwen2.5-Coder-3B');
      expect(meta['qwen2.context_length'], 32768);
      expect(meta['_params'], 100 * 200 + 50);
      expect(ggufFileTypeName(17), 'Q5_K_M');
      expect(ggufFileTypeName(15), 'Q4_K_M');
      expect(ggufFileTypeName(999), '');
    });

    test('bad magic throws', () {
      expect(() => parseGgufMetadata(Uint8List.fromList([1, 2, 3])),
          throwsFormatException);
    });

    test('ram estimate is a label, not a block', () {
      expect(ggufRamEstimate(2 * 1024 * 1024 * 1024, 2048),
          contains('GB RAM'));
    });

    test('sampling defaults phone-safe', () {
      const s = GgufSampling();
      expect(s.contextSize, 2048);
      expect(s.temp, 0.7);
      expect(s.threads, 0); // auto big cores
    });
  });
}
