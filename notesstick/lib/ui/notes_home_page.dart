import 'dart:async';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../ble/ble_recorder_service.dart';
import '../models/voice_note.dart';
import '../services/background_sync_service.dart';
import '../services/note_repository.dart';
import '../services/openrouter_transcription_service.dart';

class NotesHomePage extends StatefulWidget {
  const NotesHomePage({super.key, this.repository});

  /// Optional override so tests can point storage at a temp directory.
  final NoteRepository? repository;

  @override
  State<NotesHomePage> createState() => _NotesHomePageState();
}

class _NotesHomePageState extends State<NotesHomePage>
    with WidgetsBindingObserver {
  static const _sampleRateKey = 'recording_sample_rate';
  static const _modelKey = 'openrouter_transcription_model';
  static const _defaultModel = 'fish-audio/transcribe-2-pro:free';
  static const _previousDefaultModel = 'openai/whisper-1';

  late final _repository = widget.repository ?? NoteRepository();
  final _ble = BleRecorderService();
  final _transcriber = OpenRouterTranscriptionService();
  final _secureStorage = const FlutterSecureStorage();
  final List<VoiceNote> _notes = [];
  StreamSubscription<double>? _progressSubscription;
  AudioPlayer? _audioPlayerOrNull;
  AudioRecorder? _phoneRecorderOrNull;
  bool _isLoading = true;
  bool _isBusy = false;
  bool _autoSyncEnabled = false;
  bool _isStickConnected = false;
  bool _isPhoneRecording = false;
  bool _isStartingPhoneRecording = false;
  double _progress = 0;
  int _sampleRate = 16000;
  String _model = _defaultModel;
  String _status = 'Ready when you are';
  String? _phoneRecordingPath;
  String? _playingNoteId;

  /// Created on first use so the platform player is only touched when a
  /// note is actually played.
  AudioPlayer get _audioPlayer {
    return _audioPlayerOrNull ??= (AudioPlayer()
      ..onPlayerComplete.listen((_) {
        if (mounted) setState(() => _playingNoteId = null);
      }));
  }

  AudioRecorder get _phoneRecorder => _phoneRecorderOrNull ??= AudioRecorder();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    FlutterForegroundTask.addTaskDataCallback(_onBackgroundTaskData);
    _progressSubscription = _ble.progress.listen((value) {
      if (mounted) setState(() => _progress = value);
    });
    unawaited(_loadAndStartBackgroundSync());
  }

  Future<void> _loadAndStartBackgroundSync() async {
    await _load();
    await _enableBackgroundSync();
  }

  Future<void> _enableBackgroundSync() async {
    if (!Platform.isAndroid || !mounted) return;
    try {
      await startBackgroundSync();
      if (mounted) {
        setState(() {
          _autoSyncEnabled = true;
          _status = 'Automatic sync is active';
        });
      }
    } on Exception catch (error) {
      if (!mounted) return;
      setState(() {
        _autoSyncEnabled = false;
        _status = 'Automatic sync needs permission';
      });
      _showMessage(_friendlyError(error));
    }
  }

  void _onBackgroundTaskData(Object data) {
    if (data is! Map<String, dynamic> || !mounted) return;
    switch (data['type']) {
      case 'status':
        final status = data['status'];
        if (status is String) {
          setState(() {
            if (!_isPhoneRecording) _status = status;
            _autoSyncEnabled = true;
            _isBusy =
                status == 'Receiving your recording' ||
                status == 'Transcribing your note';
          });
        }
        break;
      case 'notesChanged':
        unawaited(_load());
        break;
      case 'stickConnection':
        final connected = data['connected'];
        if (connected is bool) {
          setState(() => _isStickConnected = connected);
        }
        break;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_load());
      unawaited(_enableBackgroundSync());
    }
  }

  Future<void> _load() async {
    final preferences = await SharedPreferences.getInstance();
    final notes = await _repository.loadNotes();
    final savedModel = preferences.getString(_modelKey);
    final model = savedModel == null || savedModel == _previousDefaultModel
        ? _defaultModel
        : savedModel;
    if (savedModel == _previousDefaultModel) {
      await preferences.setString(_modelKey, _defaultModel);
    }
    if (!mounted) return;
    setState(() {
      _notes
        ..clear()
        ..addAll(notes);
      _sampleRate = preferences.getInt(_sampleRateKey) ?? 16000;
      _model = model;
      _isLoading = false;
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    FlutterForegroundTask.removeTaskDataCallback(_onBackgroundTaskData);
    unawaited(_progressSubscription?.cancel());
    unawaited(_ble.dispose());
    _transcriber.close();
    final player = _audioPlayerOrNull;
    if (player != null) unawaited(player.dispose());
    final phoneRecorder = _phoneRecorderOrNull;
    if (phoneRecorder != null) unawaited(phoneRecorder.dispose());
    super.dispose();
  }

  Future<void> _togglePhoneRecording() async {
    if (_isPhoneRecording) {
      await _finishPhoneRecording();
      return;
    }
    if (_isStartingPhoneRecording || _isBusy) return;

    setState(() => _isStartingPhoneRecording = true);
    try {
      final recorder = _phoneRecorder;
      if (!await recorder.hasPermission()) {
        throw StateError('Microphone permission is needed to record a note.');
      }

      final temporaryDirectory = await getTemporaryDirectory();
      final path =
          '${temporaryDirectory.path}${Platform.pathSeparator}'
          'notesstick_${DateTime.now().microsecondsSinceEpoch}.wav';
      await recorder.start(
        RecordConfig(
          encoder: AudioEncoder.wav,
          sampleRate: _sampleRate,
          numChannels: 1,
        ),
        path: path,
      );
      _phoneRecordingPath = path;
      if (!mounted) return;
      setState(() {
        _isStartingPhoneRecording = false;
        _isPhoneRecording = true;
        _status = 'Recording from phone microphone';
      });
    } on Exception catch (error) {
      if (mounted) {
        setState(() => _isStartingPhoneRecording = false);
        _showMessage(_friendlyError(error));
      }
    }
  }

  Future<void> _finishPhoneRecording() async {
    final recorder = _phoneRecorderOrNull;
    if (recorder == null) return;

    setState(() {
      _isPhoneRecording = false;
      _isBusy = true;
      _status = 'Saving phone recording…';
    });
    try {
      final path = await recorder.stop() ?? _phoneRecordingPath;
      if (path == null) {
        throw StateError('The phone recorder did not return an audio file.');
      }
      final note = await _repository.saveWavRecording(sourcePath: path);
      if (!mounted) return;
      setState(() {
        _notes.insert(0, note);
        _status = 'Recording saved';
      });

      final apiKey = await _secureStorage.read(key: 'openrouter_api_key');
      if (apiKey == null || apiKey.trim().isEmpty) {
        _showMessage(
          'Audio saved. Add your OpenRouter key in Settings to transcribe.',
        );
        return;
      }
      await _transcribe(note, apiKey);
    } on Exception catch (error) {
      if (mounted) {
        setState(() => _status = 'Could not save phone recording');
        _showMessage(_friendlyError(error));
      }
    } finally {
      _phoneRecordingPath = null;
      if (mounted) setState(() => _isBusy = false);
    }
  }

  Future<void> _syncRecording() async {
    setState(() {
      _isBusy = true;
      _progress = 0;
      _status = 'Looking for your Notesstick…';
    });
    try {
      final devices = await _ble.scan();
      if (!mounted) return;
      if (devices.isEmpty) {
        throw StateError(
          'No Notesstick found. Turn it on and try scanning again.',
        );
      }
      final device = await _chooseDevice(devices);
      if (!mounted) return;
      if (device == null) {
        setState(() => _status = 'Ready when you are');
        return;
      }
      setState(() => _status = 'Connecting and receiving audio…');
      final note = await _ble.downloadClip<VoiceNote>(
        device,
        onConnectionChanged: (connected) {
          if (mounted) setState(() => _isStickConnected = connected);
        },
        onClipDownloaded: (pcm) =>
            _repository.saveRecording(pcm: pcm, sampleRate: _sampleRate),
      );
      if (!mounted) return;
      setState(() {
        _notes.insert(0, note);
        _status = 'Recording saved';
      });

      final apiKey = await _secureStorage.read(key: 'openrouter_api_key');
      if (apiKey == null || apiKey.trim().isEmpty) {
        _showMessage(
          'Audio saved. Add your OpenRouter key in Settings to transcribe.',
        );
        return;
      }
      await _transcribe(note, apiKey);
    } on Exception catch (error) {
      if (mounted) {
        setState(() => _status = 'Could not sync recording');
        _showMessage(_friendlyError(error));
      }
    } finally {
      if (mounted) {
        setState(() {
          _isBusy = false;
          _progress = 0;
        });
      }
    }
  }

  Future<BluetoothDevice?> _chooseDevice(List<ScanResult> devices) {
    return showModalBottomSheet<BluetoothDevice>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          children: [
            Text(
              'Choose your device',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 8),
            for (final result in devices)
              ListTile(
                leading: const CircleAvatar(
                  backgroundColor: Color(0xFFE6EEE7),
                  child: Icon(Icons.mic_none, color: Color(0xFF173F35)),
                ),
                title: Text(
                  result.device.platformName.isEmpty
                      ? 'VoiceNote'
                      : result.device.platformName,
                ),
                subtitle: Text(result.device.remoteId.str),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.pop(context, result.device),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _transcribe(VoiceNote note, String apiKey) async {
    setState(() {
      _isBusy = true;
      _status = 'Transcribing your note…';
    });
    try {
      final transcript = await _transcriber.transcribe(
        audioPath: note.audioPath,
        apiKey: apiKey,
        model: _model,
      );
      await _repository.updateTranscript(note.id, transcript);
      if (!mounted) return;
      setState(() {
        final index = _notes.indexWhere((item) => item.id == note.id);
        if (index >= 0) _notes[index] = note.copyWith(transcript: transcript);
        _status = 'Note transcribed';
      });
    } on Exception catch (error) {
      if (!mounted) return;
      setState(() => _status = 'Audio saved; transcription needs attention');
      _showMessage(_friendlyError(error));
    } finally {
      if (mounted) setState(() => _isBusy = false);
    }
  }

  Future<void> _retryTranscription(VoiceNote note) async {
    final apiKey = await _secureStorage.read(key: 'openrouter_api_key');
    if (apiKey == null || apiKey.trim().isEmpty) {
      await _openSettings();
      return;
    }
    await _transcribe(note, apiKey);
  }

  Future<void> _playNote(VoiceNote note) async {
    try {
      if (_playingNoteId == note.id) {
        await _audioPlayer.pause();
        if (mounted) setState(() => _playingNoteId = null);
      } else {
        await _audioPlayer.stop();
        await _audioPlayer.play(DeviceFileSource(note.audioPath));
        if (mounted) setState(() => _playingNoteId = note.id);
      }
    } on Exception catch (error) {
      if (mounted) {
        _showMessage('Could not play audio: ${_friendlyError(error)}');
      }
    }
  }

  Future<void> _deleteNote(VoiceNote note) async {
    try {
      await _repository.deleteNote(note);
      if (!mounted) return;
      setState(() => _notes.removeWhere((item) => item.id == note.id));
    } on Exception catch (error) {
      if (mounted) _showMessage(_friendlyError(error));
    }
  }

  Future<void> _openSettings() async {
    final currentKey =
        await _secureStorage.read(key: 'openrouter_api_key') ?? '';
    if (!mounted) return;
    final settings = await showDialog<_TranscriptionSettings>(
      context: context,
      builder: (context) => _SettingsDialog(
        apiKey: currentKey,
        model: _model,
        sampleRate: _sampleRate,
      ),
    );
    if (settings == null) return;
    if (settings.apiKey.trim().isEmpty) {
      await _secureStorage.delete(key: 'openrouter_api_key');
    } else {
      await _secureStorage.write(
        key: 'openrouter_api_key',
        value: settings.apiKey.trim(),
      );
    }
    final preferences = await SharedPreferences.getInstance();
    await preferences.setString(_modelKey, settings.model.trim());
    await preferences.setInt(_sampleRateKey, settings.sampleRate);
    if (!mounted) return;
    setState(() {
      _model = settings.model.trim().isEmpty
          ? _defaultModel
          : settings.model.trim();
      _sampleRate = settings.sampleRate;
    });
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  String _friendlyError(Exception error) {
    if (error is StateError ||
        error is HttpException ||
        error is FormatException) {
      return error.toString().replaceFirst(
        RegExp(r'^(Bad state|HttpException|FormatException):\s*'),
        '',
      );
    }
    return error.toString();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Row(
          children: [
            Icon(Icons.graphic_eq, size: 25),
            SizedBox(width: 9),
            Text('Notesstick', style: TextStyle(fontWeight: FontWeight.w700)),
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'Settings',
            onPressed: _isBusy || _isPhoneRecording ? null : _openSettings,
            icon: const Icon(Icons.tune),
          ),
        ],
      ),
      floatingActionButton: Platform.isAndroid || Platform.isIOS
          ? FloatingActionButton.extended(
              onPressed:
                  (_isBusy || _isStartingPhoneRecording) && !_isPhoneRecording
                  ? null
                  : _togglePhoneRecording,
              backgroundColor: _isPhoneRecording
                  ? const Color(0xFFB63D36)
                  : const Color(0xFFE8B36A),
              foregroundColor: _isPhoneRecording
                  ? Colors.white
                  : const Color(0xFF173F35),
              icon: Icon(_isPhoneRecording ? Icons.stop : Icons.mic),
              label: Text(
                _isPhoneRecording
                    ? 'Stop recording'
                    : _isStartingPhoneRecording
                    ? 'Starting…'
                    : 'Record',
              ),
            )
          : null,
      floatingActionButtonLocation: FloatingActionButtonLocation.endFloat,
      body: SafeArea(
        child: _isLoading
            ? const Center(child: CircularProgressIndicator())
            : RefreshIndicator(
                onRefresh: _load,
                child: ListView(
                  padding: EdgeInsets.fromLTRB(
                    20,
                    12,
                    20,
                    Platform.isAndroid || Platform.isIOS ? 100 : 36,
                  ),
                  children: [
                    _buildRecorderCard(context),
                    const SizedBox(height: 30),
                    Row(
                      children: [
                        Text(
                          'Your notes',
                          style: Theme.of(context).textTheme.titleLarge
                              ?.copyWith(fontWeight: FontWeight.w700),
                        ),
                        const Spacer(),
                        Text(
                          '${_notes.length}',
                          style: Theme.of(context).textTheme.labelLarge
                              ?.copyWith(color: const Color(0xFF66766E)),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    if (_notes.isEmpty)
                      _buildEmptyState(context)
                    else
                      ..._notes.map((note) => _buildNoteCard(context, note)),
                  ],
                ),
              ),
      ),
    );
  }

  Widget _buildRecorderCard(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(22),
      decoration: BoxDecoration(
        color: const Color(0xFF173F35),
        borderRadius: BorderRadius.circular(26),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.mic_none, color: Color(0xFFDAE8D8), size: 30),
          const SizedBox(height: 18),
          Text(
            'A thought worth keeping.',
            style: Theme.of(context).textTheme.headlineSmall?.copyWith(
              color: Colors.white,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 20),
          if (_isBusy && _progress > 0) ...[
            LinearProgressIndicator(
              value: _progress.clamp(0, 1),
              backgroundColor: const Color(0xFF42675D),
              color: const Color(0xFFE8B36A),
            ),
            const SizedBox(height: 10),
          ],
          Text(
            _status,
            style: const TextStyle(color: Color(0xFFD4E1D9), fontSize: 13),
          ),
          const SizedBox(height: 16),
          if (Platform.isAndroid)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: const Color(0xFF284F45),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Row(
                children: [
                  Icon(
                    _isStickConnected
                        ? Icons.bluetooth_connected
                        : Icons.bluetooth,
                    color: _isStickConnected
                        ? const Color(0xFFE8B36A)
                        : const Color(0xFFB7C7C0),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      _isStickConnected
                          ? 'Your stick is connected.'
                          : _autoSyncEnabled
                          ? 'No Notesstick connected. Turn it on and keep it nearby.'
                          : 'Allow Bluetooth and notifications to enable automatic background sync.',
                      style: TextStyle(color: Colors.white, height: 1.4),
                    ),
                  ),
                ],
              ),
            )
          else
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _isBusy || _isPhoneRecording ? null : _syncRecording,
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFFE8B36A),
                  foregroundColor: const Color(0xFF173F35),
                  padding: const EdgeInsets.symmetric(vertical: 15),
                ),
                icon: _isBusy
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.bluetooth_searching),
                label: Text(_isBusy ? 'Working…' : 'Sync a recording'),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildEmptyState(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 34, horizontal: 20),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Column(
        children: [
          const Icon(Icons.notes_rounded, size: 34, color: Color(0xFF829188)),
          const SizedBox(height: 12),
          Text(
            'Your notes will show up here',
            style: Theme.of(
              context,
            ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 5),
          const Text(
            'They stay on this phone after syncing.',
            style: TextStyle(color: Color(0xFF66766E)),
          ),
        ],
      ),
    );
  }

  Widget _buildNoteCard(BuildContext context, VoiceNote note) {
    final isPlaying = _playingNoteId == note.id;
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      color: Colors.white,
      elevation: 0,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 15, 10, 15),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            IconButton.filledTonal(
              tooltip: isPlaying ? 'Pause audio' : 'Play audio',
              onPressed: () => _playNote(note),
              icon: Icon(isPlaying ? Icons.pause : Icons.play_arrow),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    DateFormat('EEE, MMM d · h:mm a').format(note.createdAt),
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: const Color(0xFF66766E),
                    ),
                  ),
                  const SizedBox(height: 7),
                  if (note.transcript.isNotEmpty)
                    Text(
                      note.transcript,
                      style: Theme.of(
                        context,
                      ).textTheme.bodyLarge?.copyWith(height: 1.4),
                    )
                  else
                    TextButton.icon(
                      onPressed: _isBusy
                          ? null
                          : () => _retryTranscription(note),
                      style: TextButton.styleFrom(padding: EdgeInsets.zero),
                      icon: const Icon(Icons.translate, size: 17),
                      label: const Text('Transcribe this note'),
                    ),
                  const SizedBox(height: 6),
                  Text(
                    _formatDuration(note.duration),
                    style: const TextStyle(
                      color: Color(0xFF829188),
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
            PopupMenuButton<String>(
              tooltip: 'Note options',
              onSelected: (value) {
                if (value == 'delete') unawaited(_deleteNote(note));
              },
              itemBuilder: (context) => const [
                PopupMenuItem(value: 'delete', child: Text('Delete note')),
              ],
            ),
          ],
        ),
      ),
    );
  }

  String _formatDuration(Duration duration) {
    final minutes = duration.inMinutes;
    final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }
}

class _TranscriptionSettings {
  const _TranscriptionSettings({
    required this.apiKey,
    required this.model,
    required this.sampleRate,
  });

  final String apiKey;
  final String model;
  final int sampleRate;
}

class _SettingsDialog extends StatefulWidget {
  const _SettingsDialog({
    required this.apiKey,
    required this.model,
    required this.sampleRate,
  });

  final String apiKey;
  final String model;
  final int sampleRate;

  @override
  State<_SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<_SettingsDialog> {
  late final _apiKeyController = TextEditingController(text: widget.apiKey);
  late final _modelController = TextEditingController(text: widget.model);
  late final _sampleRateController = TextEditingController(
    text: widget.sampleRate.toString(),
  );
  String? _error;

  @override
  void dispose() {
    _apiKeyController.dispose();
    _modelController.dispose();
    _sampleRateController.dispose();
    super.dispose();
  }

  void _save() {
    final sampleRate = int.tryParse(_sampleRateController.text.trim());
    if (sampleRate == null || sampleRate < 8000 || sampleRate > 48000) {
      setState(
        () => _error = 'Choose a sample rate between 8000 and 48000 Hz.',
      );
      return;
    }
    Navigator.pop(
      context,
      _TranscriptionSettings(
        apiKey: _apiKeyController.text,
        model: _modelController.text,
        sampleRate: sampleRate,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Settings'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _apiKeyController,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(
                labelText: 'OpenRouter API key',
                hintText: 'Paste your key',
                helperText: 'Stored securely on this device.',
              ),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: _modelController,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: 'Transcription model',
                hintText: 'fish-audio/transcribe-2-pro:free',
              ),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: _sampleRateController,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: 'Device microphone sample rate (Hz)',
                helperText: 'Must match SAMPLE_RATE_HZ in firmware config.h.',
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 10),
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _save, child: const Text('Save')),
      ],
    );
  }
}
