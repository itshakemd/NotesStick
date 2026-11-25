import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:notesstick/services/note_repository.dart';
import 'package:notesstick/services/wav.dart';

void main() {
  late Directory temp;
  late NoteRepository repository;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('notesstick_repo_test');
    repository = NoteRepository(directory: temp.path);
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test('saves, lists, transcribes and deletes notes round-trip', () async {
    // One second of 16-bit mono PCM (two bytes per sample).
    final pcm = Uint8List.fromList(List.generate(16000 * 2, (i) => i & 0xFF));

    final first = await repository.saveRecording(pcm: pcm, sampleRate: 16000);
    expect(first.transcript, '');
    expect(first.duration, const Duration(seconds: 1));
    expect(await File(first.audioPath).exists(), isTrue);

    final wav = await File(first.audioPath).readAsBytes();
    expect(String.fromCharCodes(wav.sublist(0, 4)), 'RIFF');
    expect(String.fromCharCodes(wav.sublist(8, 12)), 'WAVE');

    await Future<void>.delayed(const Duration(milliseconds: 5));
    final second = await repository.saveRecording(pcm: pcm, sampleRate: 8000);
    expect(second.duration, const Duration(seconds: 2));

    // Newest first.
    final notes = await repository.loadNotes();
    expect(notes.map((note) => note.id), [second.id, first.id]);

    await repository.updateTranscript(first.id, 'Hello world');
    final transcribed = await repository.loadNotes();
    expect(
      transcribed.firstWhere((note) => note.id == first.id).transcript,
      'Hello world',
    );

    await repository.deleteNote(second);
    final afterDelete = await repository.loadNotes();
    expect(afterDelete.map((note) => note.id), [first.id]);
    expect(await File(second.audioPath).exists(), isFalse);
    expect(await File(first.audioPath).exists(), isTrue);
  });

  test('reads a missing index as an empty list', () async {
    expect(await repository.loadNotes(), isEmpty);
  });

  test('reads a corrupt index as an empty list', () async {
    // The first load creates the storage directory.
    expect(await repository.loadNotes(), isEmpty);
    await File('${temp.path}/notes/index.json').writeAsString('{not json');
    expect(await repository.loadNotes(), isEmpty);
  });

  test('rejects empty recordings', () async {
    await expectLater(
      repository.saveRecording(pcm: Uint8List(0), sampleRate: 16000),
      throwsStateError,
    );
  });

  test('imports a recorded WAV and calculates its duration', () async {
    final pcm = Uint8List(16000 * 2);
    final source = File('${temp.path}/phone_recording.wav');
    final wav = encodeWav(pcm, 16000);
    await source.writeAsBytes(wav);

    final note = await repository.saveWavRecording(sourcePath: source.path);

    expect(note.duration, const Duration(seconds: 1));
    expect(await File(note.audioPath).readAsBytes(), wav);
    expect((await repository.loadNotes()).single.id, note.id);
  });

  test('rejects a malformed recorded WAV', () async {
    final source = File('${temp.path}/invalid.wav');
    await source.writeAsBytes(Uint8List(64));

    await expectLater(
      repository.saveWavRecording(sourcePath: source.path),
      throwsFormatException,
    );
  });

  test('rejects a microphone WAV with a non-PCM encoding', () async {
    final source = File('${temp.path}/compressed.wav');
    final wav = encodeWav(Uint8List(160), 16000);
    wav[20] = 3;
    await source.writeAsBytes(wav);

    await expectLater(
      repository.saveWavRecording(sourcePath: source.path),
      throwsFormatException,
    );
  });
}
