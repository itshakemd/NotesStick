import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:notesstick/ble/clip_buffer.dart';
import 'package:notesstick/ble/voice_note_protocol.dart';

void main() {
  test('reassembles out-of-order packets and ignores matching retransmits', () {
    final clip = ClipBuffer(8);

    clip.add(_indication(4, [5, 6, 7, 8]));
    clip.add(_indication(0, [1, 2, 3, 4]));
    clip.add(_indication(0, [1, 2, 3, 4]));

    expect(clip.isComplete, isTrue);
    expect(clip.receivedBytes, 8);
    expect(clip.bytes, [1, 2, 3, 4, 5, 6, 7, 8]);
  });

  test('does not report completion while any byte range is missing', () {
    final clip = ClipBuffer(8)..add(_indication(4, [5, 6, 7, 8]));

    expect(clip.isComplete, isFalse);
    expect(clip.receivedBytes, 4);
    expect(() => clip.bytes, throwsStateError);
  });

  test('rejects conflicting retransmitted data and out-of-range packets', () {
    final clip = ClipBuffer(4)..add(_indication(0, [1, 2]));

    expect(() => clip.add(_indication(0, [9, 2])), throwsFormatException);
    expect(() => clip.add(_indication(2, [3, 4, 5, 6])), throwsFormatException);
  });

  test('requires a positive even clip length', () {
    expect(() => ClipBuffer(0), throwsArgumentError);
    expect(() => ClipBuffer(3), throwsArgumentError);
  });
}

ClipIndication _indication(int offset, List<int> payload) =>
    ClipIndication(offset: offset, payload: Uint8List.fromList(payload));
