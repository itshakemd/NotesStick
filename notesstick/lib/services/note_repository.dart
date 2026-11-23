import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import '../models/voice_note.dart';
import 'wav.dart';

/// Stores synced notes as WAV files plus an `index.json` manifest inside the
/// app's documents directory. Everything stays on the phone.
class NoteRepository {
  /// [directory] overrides the storage root (used by tests).
  NoteRepository({this._directory});

  final String? _directory;
  Directory? _root;

  Future<Directory> _resolveRoot() async {
    final cached = _root;
    if (cached != null) return cached;
    final base = _directory ?? (await getApplicationDocumentsDirectory()).path;
    final root = Directory('$base/notes');
    await root.create(recursive: true);
    _root = root;
    return root;
  }

  Future<File> _indexFile(Directory root) async =>
      File('${root.path}/index.json');

  /// All notes, newest first. A missing or corrupt index reads as empty.
  Future<List<VoiceNote>> loadNotes() async {
    final root = await _resolveRoot();
    final index = await _indexFile(root);
    if (!await index.exists()) return [];
    try {
      final decoded = jsonDecode(await index.readAsString());
      if (decoded is! List) return [];
      final notes =
          decoded
              .whereType<Map<String, dynamic>>()
              .map(VoiceNote.fromJson)
              .toList()
            ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
      return notes;
    } on FormatException {
      return [];
    }
  }

  /// Wraps raw device PCM in a WAV file and appends it to the index.
  Future<VoiceNote> saveRecording({
    required Uint8List pcm,
    required int sampleRate,
  }) async {
    if (pcm.isEmpty) {
      throw StateError('The recording was empty.');
    }
    final root = await _resolveRoot();
    final createdAt = DateTime.now();
    final id = createdAt.microsecondsSinceEpoch.toString();
    final note = VoiceNote(
      id: id,
      audioPath: '${root.path}/$id.wav',
      transcript: '',
      createdAt: createdAt,
      duration: pcmDuration(pcm.length, sampleRate),
    );
    await File(
      note.audioPath,
    ).writeAsBytes(encodeWav(pcm, sampleRate), flush: true);
    await _writeIndex([...await loadNotes(), note]);
    return note;
  }

  /// Copies a microphone-generated 16-bit mono WAV into note storage.
  Future<VoiceNote> saveWavRecording({required String sourcePath}) async {
    final source = File(sourcePath);
    final fileLength = await source.length();
    if (fileLength <= 44) {
      throw StateError('The recording was empty.');
    }

    final handle = await source.open();
    final List<int> header;
    try {
      header = await handle.read(44);
    } finally {
      await handle.close();
    }
    if (header.length != 44 ||
        String.fromCharCodes(header.sublist(0, 4)) != 'RIFF' ||
        String.fromCharCodes(header.sublist(8, 12)) != 'WAVE' ||
        String.fromCharCodes(header.sublist(12, 16)) != 'fmt ' ||
        String.fromCharCodes(header.sublist(36, 40)) != 'data') {
      throw const FormatException(
        'The microphone returned an invalid WAV file.',
      );
    }

    final wavHeader = ByteData.sublistView(Uint8List.fromList(header));
    final sampleRate = wavHeader.getUint32(24, Endian.little);
    final dataLength = wavHeader.getUint32(40, Endian.little);
    if (wavHeader.getUint16(20, Endian.little) != 1 ||
        wavHeader.getUint16(22, Endian.little) != 1 ||
        wavHeader.getUint16(34, Endian.little) != 16 ||
        sampleRate <= 0 ||
        dataLength == 0 ||
        dataLength.isOdd ||
        fileLength != 44 + dataLength ||
        wavHeader.getUint32(4, Endian.little) != fileLength - 8) {
      throw const FormatException(
        'The microphone WAV must be 16-bit mono PCM with a valid header.',
      );
    }

    final root = await _resolveRoot();
    final createdAt = DateTime.now();
    final id = createdAt.microsecondsSinceEpoch.toString();
    final note = VoiceNote(
      id: id,
      audioPath: '${root.path}/$id.wav',
      transcript: '',
      createdAt: createdAt,
      duration: pcmDuration(dataLength, sampleRate),
    );
    await source.copy(note.audioPath);
    await _writeIndex([...await loadNotes(), note]);
    return note;
  }

  /// Stores the transcription for [id]; a missing note is a no-op.
  Future<void> updateTranscript(String id, String transcript) async {
    final notes = await loadNotes();
    final index = notes.indexWhere((note) => note.id == id);
    if (index < 0) return;
    notes[index] = notes[index].copyWith(transcript: transcript);
    await _writeIndex(notes);
  }

  /// Removes the note and deletes its audio file.
  Future<void> deleteNote(VoiceNote note) async {
    final notes = await loadNotes()
      ..removeWhere((item) => item.id == note.id);
    await _writeIndex(notes);
    final file = File(note.audioPath);
    if (await file.exists()) {
      await file.delete();
    }
  }

  Future<void> _writeIndex(List<VoiceNote> notes) async {
    final root = await _resolveRoot();
    notes.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    final index = await _indexFile(root);
    await index.writeAsString(
      jsonEncode(notes.map((note) => note.toJson()).toList()),
      flush: true,
    );
  }
}
