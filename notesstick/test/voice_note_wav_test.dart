import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:notesstick/services/wav.dart';

void main() {
  group('encodeWav', () {
    test('writes a canonical 44-byte header around the PCM', () {
      final pcm = Uint8List.fromList([0, 1, 2, 3, 4, 5]); // three samples
      final wav = encodeWav(pcm, 16000);

      expect(wav.length, 44 + pcm.length);

      // RIFF / WAVE.
      expect(String.fromCharCodes(wav.sublist(0, 4)), 'RIFF');
      expect(_le32(wav, 4), 36 + pcm.length);
      expect(String.fromCharCodes(wav.sublist(8, 12)), 'WAVE');

      // fmt chunk: PCM, mono, 16-bit.
      expect(String.fromCharCodes(wav.sublist(12, 16)), 'fmt ');
      expect(_le32(wav, 16), 16);
      expect(_le16(wav, 20), 1); // audio format: PCM
      expect(_le16(wav, 22), 1); // channels
      expect(_le32(wav, 24), 16000); // sample rate
      expect(_le32(wav, 28), 32000); // byte rate
      expect(_le16(wav, 32), 2); // block align
      expect(_le16(wav, 34), 16); // bits per sample

      // data chunk carries the original PCM untouched.
      expect(String.fromCharCodes(wav.sublist(36, 40)), 'data');
      expect(_le32(wav, 40), pcm.length);
      expect(wav.sublist(44), pcm);
    });

    test('rejects PCM that is not a whole number of samples', () {
      expect(() => encodeWav(Uint8List(3), 16000), throwsArgumentError);
    });

    test('rejects a non-positive sample rate', () {
      expect(() => encodeWav(Uint8List(2), 0), throwsArgumentError);
    });
  });

  group('pcmDuration', () {
    test('converts a byte length at a sample rate into a duration', () {
      expect(pcmDuration(16000 * 2, 16000), const Duration(seconds: 1));
      expect(
        pcmDuration(16000 * 2 * 90, 16000),
        const Duration(minutes: 1, seconds: 30),
      );
      expect(pcmDuration(0, 16000), Duration.zero);
    });

    test('rejects a non-positive sample rate', () {
      expect(() => pcmDuration(100, 0), throwsArgumentError);
    });
  });
}

int _le32(Uint8List bytes, int at) =>
    bytes[at] |
    (bytes[at + 1] << 8) |
    (bytes[at + 2] << 16) |
    (bytes[at + 3] << 24);

int _le16(Uint8List bytes, int at) => bytes[at] | (bytes[at + 1] << 8);
