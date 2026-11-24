import 'dart:typed_data';

import 'voice_note_protocol.dart';

/// Reassembles offset-addressed PCM indications and tracks missing bytes.
class ClipBuffer {
  ClipBuffer(int byteLength)
    : _bytes = Uint8List(byteLength),
      _received = Uint8List((byteLength + 7) ~/ 8) {
    if (byteLength <= 0 || byteLength.isOdd) {
      throw ArgumentError.value(
        byteLength,
        'byteLength',
        'must be a positive even number',
      );
    }
  }

  final Uint8List _bytes;
  final Uint8List _received;
  int _receivedBytes = 0;

  int get byteLength => _bytes.length;
  int get receivedBytes => _receivedBytes;
  bool get isComplete => _receivedBytes == byteLength;

  void add(ClipIndication indication) {
    final offset = indication.offset;
    final payload = indication.payload;
    if (offset.isOdd || payload.isEmpty || payload.length.isOdd) {
      throw const FormatException(
        'PCM packets must contain a non-empty, even number of bytes.',
      );
    }
    if (indication.end > byteLength) {
      throw FormatException(
        'Received ${indication.end} bytes for a $byteLength-byte clip.',
      );
    }

    for (var i = 0; i < payload.length; i++) {
      final index = offset + i;
      final mask = 1 << (index & 7);
      final slot = index >> 3;
      if ((_received[slot] & mask) != 0) {
        if (_bytes[index] != payload[i]) {
          throw FormatException('Conflicting data received at byte $index.');
        }
        continue;
      }

      _bytes[index] = payload[i];
      _received[slot] |= mask;
      _receivedBytes++;
    }
  }

  Uint8List get bytes {
    if (!isComplete) {
      throw StateError(
        'Clip is incomplete: received $_receivedBytes of $byteLength bytes.',
      );
    }
    return Uint8List.fromList(_bytes);
  }
}
