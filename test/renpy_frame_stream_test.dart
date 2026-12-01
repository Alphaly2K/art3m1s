import 'dart:typed_data';

import 'package:art3m1s/engine/backends/renpy/renpy_frame_stream.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Ren’Py reads frames split across headers and pixel bytes', () {
    final frames = <RenpyFrame>[];
    final stream = RenpyFrameStream(frames.add);
    final packet = [82, 78, 80, 49, 1, 0, 0, 0, 1, 0, 0, 0, 12, 34, 56, 255];
    stream.add(packet.sublist(0, 3));
    stream.add(packet.sublist(3, 14));
    expect(frames, isEmpty);
    stream.add([...packet.sublist(14), ...packet]);
    expect(frames.length, 2);
    expect(frames.first.width, 1);
    expect(frames.first.height, 1);
    expect(frames.first.pixels, orderedEquals([12, 34, 56, 255]));
    expect(frames.last.pixels, orderedEquals(frames.first.pixels));
    expect(identical(frames.last.pixels, frames.first.pixels), isFalse);
  });

  test('Ren’Py rejects oversized frames before allocating a pixel buffer', () {
    final stream = RenpyFrameStream((_) => fail('Unexpected frame'));
    final header = ByteData(12)
      ..setUint32(0, 0x524e5031)
      ..setUint32(4, 10000, Endian.little)
      ..setUint32(8, 10000, Endian.little);
    expect(
      () => stream.add(header.buffer.asUint8List()),
      throwsFormatException,
    );
  });
}
