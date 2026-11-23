import 'dart:typed_data';

/// Wraps raw 16-bit little-endian mono PCM in a canonical 44-byte
/// RIFF/WAVE header, ready for playback and for transcription uploads.
Uint8List encodeWav(List<int> pcm, int sampleRate) {
  if (sampleRate <= 0) {
    throw ArgumentError.value(sampleRate, 'sampleRate', 'must be positive');
  }
  if (pcm.length.isOdd) {
    throw ArgumentError.value(
      pcm.length,
      'pcm',
      'must be a whole number of 16-bit samples',
    );
  }

  const channels = 1;
  const bitsPerSample = 16;
  const bytesPerSample = bitsPerSample ~/ 8;
  final dataSize = pcm.length;

  final header = ByteData(44);
  void ascii(int offset, String text) {
    for (var i = 0; i < text.length; i++) {
      header.setUint8(offset + i, text.codeUnitAt(i));
    }
  }

  // RIFF chunk.
  ascii(0, 'RIFF');
  header.setUint32(4, 36 + dataSize, Endian.little);
  ascii(8, 'WAVE');

  // fmt chunk (16 bytes, PCM).
  ascii(12, 'fmt ');
  header.setUint32(16, 16, Endian.little);
  header.setUint16(20, 1, Endian.little); // audio format: PCM
  header.setUint16(22, channels, Endian.little);
  header.setUint32(24, sampleRate, Endian.little);
  header.setUint32(28, sampleRate * channels * bytesPerSample, Endian.little);
  header.setUint16(32, channels * bytesPerSample, Endian.little);
  header.setUint16(34, bitsPerSample, Endian.little);

  // data chunk.
  ascii(36, 'data');
  header.setUint32(40, dataSize, Endian.little);

  final wav = Uint8List(44 + dataSize);
  wav.setRange(0, 44, header.buffer.asUint8List());
  wav.setRange(44, 44 + dataSize, pcm);
  return wav;
}

/// Duration of [byteLength] bytes of 16-bit mono PCM at [sampleRate].
Duration pcmDuration(int byteLength, int sampleRate) {
  if (sampleRate <= 0) {
    throw ArgumentError.value(sampleRate, 'sampleRate', 'must be positive');
  }
  final wholeSamples = byteLength ~/ 2;
  return Duration(milliseconds: wholeSamples * 1000 ~/ sampleRate);
}
