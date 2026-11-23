import 'dart:typed_data';

/// Encoding and decoding for the Notesstick BLE protocol.
///
/// This mirrors `firmware.cpp` line for line: the UUIDs, command bytes,
/// confirmation guard and application error codes below must stay in sync
/// with the device firmware.
abstract final class VoiceNoteProtocol {
  // ---------------------------------------------------------------------
  // UUIDs
  //
  // The firmware stores them little-endian, e.g. the service is
  // NOTE_UUID(0x00) = {00, 3a, d8, 37, 26, 82, 61, 9f, 7d, 4a, 96, b2,
  //                    00, a0, 12, 7d}
  // which reversed is the standard string form used here.
  // ---------------------------------------------------------------------
  static const serviceUuid = '7d12a000-b296-4a7d-9f61-822637d83a00';
  static const infoUuid = '7d12a000-b296-4a7d-9f61-822637d83a01';
  static const controlUuid = '7d12a000-b296-4a7d-9f61-822637d83a02';
  static const dataUuid = '7d12a000-b296-4a7d-9f61-822637d83a03';

  /// Protocol version reported in the first byte of the info characteristic.
  static const version = 1;

  /// Device name used in the scan response.
  static const deviceName = 'VoiceNote';

  // ---------------------------------------------------------------------
  // Control commands (first byte of the 9-byte control value).
  // ---------------------------------------------------------------------
  static const commandStartTransfer = 1;
  static const commandAcknowledgeClip = 2;
  static const commandPowerOff = 3;
  static const commandRestart = 4;

  /// Confirmation guard the firmware requires for power commands so that
  /// stray writes cannot switch the device off (`POWER_CONFIRM`).
  static const powerConfirm = 0xA55A5AA5;

  // ---------------------------------------------------------------------
  // Application error codes returned in ATT error responses.
  // ---------------------------------------------------------------------
  static const errorWrongClip = 0x80;
  static const errorNotSubscribed = 0x81;
  static const errorTransferPending = 0x82;
  static const errorBadCommand = 0x83;
  static const errorBusy = 0x84;

  // Standard ATT errors that show up while pairing/encryption is pending.
  static const attInsufficientAuthentication = 0x05;
  static const attInsufficientEncryption = 0x08;
  static const attInsufficientEncryptionKeySize = 0x0F;

  /// Reads the 9-byte value of the info characteristic:
  /// `[version, clipId LE32, clipLength LE32]`. The firmware reports a zero
  /// clip id/length while a recording is still in progress.
  static ClipInfo parseInfo(List<int> value) {
    if (value.length != 9) {
      throw FormatException('info characteristic must be 9 bytes, got ${value.length}');
    }
    return ClipInfo(
      version: value[0],
      clipId: _readLe32(value, 1),
      byteLength: _readLe32(value, 5),
    );
  }

  /// `Start/Resume transfer`: download the clip from [offset].
  /// [offset] must be even (16-bit samples) and no larger than the clip.
  static Uint8List buildStartCommand(int clipId, int offset) {
    if (clipId == 0) {
      throw ArgumentError.value(clipId, 'clipId', 'must not be zero');
    }
    if (offset < 0 || offset.isOdd) {
      throw ArgumentError.value(offset, 'offset', 'must be a non-negative even number');
    }
    final packet = Uint8List(9);
    packet[0] = commandStartTransfer;
    _writeLe32(packet, 1, clipId);
    _writeLe32(packet, 5, offset);
    return packet;
  }

  /// `Acknowledge clip`: tells the firmware the whole clip arrived, after
  /// which it drops the recording from RAM. [byteLength] must equal the
  /// length the firmware advertised.
  static Uint8List buildAcknowledgeCommand(int clipId, int byteLength) {
    if (clipId == 0) {
      throw ArgumentError.value(clipId, 'clipId', 'must not be zero');
    }
    if (byteLength < 0 || byteLength.isOdd) {
      throw ArgumentError.value(byteLength, 'byteLength', 'must be a non-negative even number');
    }
    final packet = Uint8List(9);
    packet[0] = commandAcknowledgeClip;
    _writeLe32(packet, 1, clipId);
    _writeLe32(packet, 5, byteLength);
    return packet;
  }

  /// Power commands: [command] must be [commandPowerOff] or [commandRestart].
  /// The firmware only acts on them when bytes 5..8 equal [powerConfirm].
  static Uint8List buildPowerCommand(int command) {
    if (command != commandPowerOff && command != commandRestart) {
      throw ArgumentError.value(command, 'command', 'must be power-off or restart');
    }
    final packet = Uint8List(9);
    packet[0] = command;
    _writeLe32(packet, 5, powerConfirm);
    return packet;
  }

  /// Decodes one indication on the data characteristic:
  /// `[offset LE32, pcm payload...]`.
  static ClipIndication parseIndication(List<int> value) {
    if (value.length < 5) {
      throw FormatException('data indication must be at least 5 bytes, got ${value.length}');
    }
    return ClipIndication(
      offset: _readLe32(value, 0),
      payload: Uint8List.fromList(value.sublist(4)),
    );
  }

  /// Turns an ATT/GATT error code into a message that fits the app's
  /// friendly-error handling (plain text, no exception jargon).
  static String describeGattError(int? code) {
    switch (code) {
      case errorWrongClip:
        return 'The device no longer has that recording — sync again.';
      case errorNotSubscribed:
        return 'The connection dropped mid-transfer — sync again.';
      case errorTransferPending:
        return 'A transfer is already running — sync again.';
      case errorBadCommand:
        return 'The device rejected the command — sync again.';
      case errorBusy:
        return 'The device is busy — try again in a moment.';
      case attInsufficientAuthentication:
      case attInsufficientEncryption:
      case attInsufficientEncryptionKeySize:
        return 'Pair with your Notesstick when prompted, then sync again.';
      default:
        return code == null
            ? 'Bluetooth is unavailable right now.'
            : 'Bluetooth error ($code) — try again.';
    }
  }

  static int _readLe32(List<int> bytes, int at) =>
      bytes[at] | (bytes[at + 1] << 8) | (bytes[at + 2] << 16) | (bytes[at + 3] << 24);

  static void _writeLe32(Uint8List bytes, int at, int value) {
    for (var i = 0; i < 4; i++) {
      bytes[at + i] = (value >> (8 * i)) & 0xFF;
    }
  }
}

/// The value of the info characteristic for one clip.
class ClipInfo {
  const ClipInfo({
    required this.version,
    required this.clipId,
    required this.byteLength,
  });

  final int version;

  /// Random id the firmware generates when a recording finishes.
  final int clipId;

  /// Total size of the 16-bit PCM clip in bytes.
  final int byteLength;

  /// True when the device holds nothing to download.
  bool get isEmpty => clipId == 0 || byteLength == 0;
}

/// One indication received on the data characteristic.
class ClipIndication {
  const ClipIndication({required this.offset, required this.payload});

  /// Byte offset this packet belongs to inside the clip.
  final int offset;

  /// Raw PCM bytes of this packet.
  final Uint8List payload;

  /// Offset just past the last byte of [payload].
  int get end => offset + payload.length;
}
