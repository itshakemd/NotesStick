import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:notesstick/main.dart';
import 'package:notesstick/models/voice_note.dart';
import 'package:notesstick/services/note_repository.dart';
import 'package:notesstick/ui/notes_home_page.dart';

/// In-memory repository: widget tests run inside a fake-async zone where
/// real file I/O would stall the test.
class _InMemoryNoteRepository extends NoteRepository {
  _InMemoryNoteRepository([this.notes = const []]);

  final List<VoiceNote> notes;

  @override
  Future<List<VoiceNote>> loadNotes() async => notes;
}

void main() {
  testWidgets('shows the recorder and the empty notes state', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});

    await tester.pumpWidget(
      NotesStickApp(home: NotesHomePage(repository: _InMemoryNoteRepository())),
    );
    // Let the initial load futures settle.
    await tester.pump();
    await tester.pump();

    expect(find.text('Notesstick'), findsOneWidget);
    expect(find.text('Sync a recording'), findsOneWidget);
    expect(find.text('Ready when you are'), findsOneWidget);
    expect(find.text('Your notes will show up here'), findsOneWidget);
  });

  testWidgets('shows playback controls for saved recordings', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final note = VoiceNote(
      id: '1',
      audioPath: '/recording.wav',
      transcript: 'A saved voice note',
      createdAt: DateTime(2026, 1, 1),
      duration: const Duration(seconds: 4),
    );

    await tester.pumpWidget(
      NotesStickApp(
        home: NotesHomePage(repository: _InMemoryNoteRepository([note])),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('A saved voice note'), findsOneWidget);
    expect(find.byTooltip('Play audio'), findsOneWidget);
  });
}
