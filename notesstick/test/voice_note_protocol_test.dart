import 'package:flutter_test/flutter_test.dart';
import 'package:notesstick/ble/voice_note_protocol.dart';

void main() {
  group('UUIDs', () {
    // The firmware builds them with NOTE_UUID(last) in little-endian byte
    // order, e.g. the service is
    // {00, 3a, d8, 37, 26, 82, 61, 9f, 7d, 4a, 96, b2, 00, a0, 12, 7d}.
    List<int> firmwareBytes(int last) => [
          last, 0x3a, 0xd8, 0x37, 0x26, 0x82, 0x61, 0x9f, 0x7d, 0x4a, 0x96,
          0xb2, 0x00, 0xa0, 0x12, 0x7d,
        ];

    String asUuid(List<int> bytes) {
      final hex = bytes.reversed
          .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
          .join();
      return '${hex.substring(0, 8)}-${hex.substring(8, 12)}'
          '-${hex.substring(12, 16)}-${hex.substring(16, 20)}'
          '-${hex.substring(20)}';
    }

    test('service reverses the firmware byte order', () {
      expect(VoiceNoteProtocol.serviceUuid, asUuid(firmwareBytes(0x00)));
      expect(VoiceNoteProtocol.serviceUuid,
          '7d12a000-b296-4a7d-9f61-822637d83a00');
    });

    test('characteristics differ only in the last byte', () {
      expect(VoiceNoteProtocol.infoUuid, asUuid(firmwareBytes(0x01)));
      expect(VoiceNoteProtocol.controlUuid, asUuid(firmwareBytes(0x02)));
      expect(VoiceNoteProtocol.dataUuid, asUuid(firmwareBytes(0x03)));
    });
  });

  group('parseInfo', () {
    test('reads version, clip id and clip length', () {
      final value = [
        1,
        0x78, 0x56, 0x34, 0x12, // clip id 0x12345678, little-endian
        0x00, 0x10, 0x00, 0x00, // length 4096, little-endian
      ];
      final info = VoiceNoteProtocol.parseInfo(value);
      expect(info.version, 1);
      expect(info.clipId, 0x12345678);
      expect(info.byteLength, 4096);
      expect(info.isEmpty, isFalse);
    });

    test('treats an all-zero value as no clip', () {
      final info = VoiceNoteProtocol.parseInfo(List.filled(9, 0));
      expect(info.clipId, 0);
      expect(info.byteLength, 0);
      expect(info.isEmpty, isTrue);
    });

    test('rejects values that are not exactly 9 bytes', () {
      expect(() => VoiceNoteProtocol.parseInfo(List.filled(8, 0)),
          throwsFormatException);
      expect(() => VoiceNoteProtocol.parseInfo(List.filled(10, 0)),
          throwsFormatException);
    });
  });

  group('control packets', () {
    test('start command carries the clip id and an even offset', () {
      final packet = VoiceNoteProtocol.buildStartCommand(0x12345678, 0x0400);
      expect(packet, [1, 0x78, 0x56, 0x34, 0x12, 0x00, 0x04, 0x00, 0x00]);
    });

    test('acknowledge command carries the clip id and total length', () {
      final packet =
          VoiceNoteProtocol.buildAcknowledgeCommand(0x0A0B0C0D, 4096);
      expect(packet, [2, 0x0D, 0x0C, 0x0B, 0x0A, 0x00, 0x10, 0x00, 0x00]);
    });

    test('power commands embed the firmware confirmation guard', () {
      // POWER_CONFIRM 0xA55A5AA5, little-endian: A5 5A 5A A5.
      final off =
          VoiceNoteProtocol.buildPowerCommand(VoiceNoteProtocol.commandPowerOff);
      expect(off, [3, 0, 0, 0, 0, 0xA5, 0x5A, 0x5A, 0xA5]);

      final restart = VoiceNoteProtocol
          .buildPowerCommand(VoiceNoteProtocol.commandRestart);
      expect(restart.first, VoiceNoteProtocol.commandRestart);
      expect(restart, [4, 0, 0, 0, 0, 0xA5, 0x5A, 0x5A, 0xA5]);
    });

    test('rejects malformed commands', () {
      expect(() => VoiceNoteProtocol.buildStartCommand(0, 0),
          throwsArgumentError);
      expect(() => VoiceNoteProtocol.buildStartCommand(1, 3),
          throwsArgumentError);
      expect(() => VoiceNoteProtocol.buildAcknowledgeCommand(1, 3),
          throwsArgumentError);
      expect(() => VoiceNoteProtocol.buildPowerCommand(1), throwsArgumentError);
    });
  });

  group('parseIndication', () {
    test('splits the little-endian offset from the payload', () {
      final indication =
          VoiceNoteProtocol.parseIndication([0x02, 0x00, 0x00, 0x00, 9, 8, 7]);
      expect(indication.offset, 2);
      expect(indication.payload, [9, 8, 7]);
      expect(indication.end, 5);
    });

    test('rejects packets too short to hold an offset', () {
      expect(() => VoiceNoteProtocol.parseIndication([1, 2, 3]),
          throwsFormatException);
    });
  });

  group('describeGattError', () {
    test('maps the firmware application errors', () {
      expect(VoiceNoteProtocol.describeGattError(VoiceNoteProtocol.errorWrongClip),
          contains('recording'));
      expect(
          VoiceNoteProtocol.describeGattError(
              VoiceNoteProtocol.errorNotSubscribed),
          contains('sync again'));
      expect(
          VoiceNoteProtocol.describeGattError(
              VoiceNoteProtocol.errorTransferPending),
          contains('sync again'));
      expect(
          VoiceNoteProtocol.describeGattError(VoiceNoteProtocol.errorBadCommand),
          contains('rejected'));
      expect(VoiceNoteProtocol.describeGattError(VoiceNoteProtocol.errorBusy),
          contains('busy'));
    });

    test('maps pairing and unknown errors', () {
      expect(
          VoiceNoteProtocol.describeGattError(
              VoiceNoteProtocol.attInsufficientAuthentication),
          contains('Pair'));
      expect(VoiceNoteProtocol.describeGattError(null),
          'Bluetooth is unavailable right now.');
      expect(VoiceNoteProtocol.describeGattError(133), contains('133'));
    });
  });
}
