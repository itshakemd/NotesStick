import 'package:flutter/material.dart';

import 'services/background_sync_service.dart';
import 'ui/notes_home_page.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  initializeBackgroundSync();
  runApp(const NotesStickApp());
}

/// Root widget for the Notesstick companion app.
///
/// [home] is injectable so widget tests can pump the shell without
/// touching platform channels.
class NotesStickApp extends StatelessWidget {
  const NotesStickApp({super.key, this.home});

  final Widget? home;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Notesstick',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF173F35),
          brightness: Brightness.light,
        ),
        scaffoldBackgroundColor: const Color(0xFFF2F5F1),
      ),
      home: home ?? const NotesHomePage(),
    );
  }
}
