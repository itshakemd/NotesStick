import 'dart:async';
import 'dart:io';

import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../ble/ble_recorder_service.dart';
import '../models/voice_note.dart';
import 'note_repository.dart';
import 'openrouter_transcription_service.dart';

const _sampleRateKey = 'recording_sample_rate';
const _modelKey = 'openrouter_transcription_model';
const _apiKeyKey = 'openrouter_api_key';
const _defaultModel = 'fish-audio/transcribe-2-pro:free';
const _previousDefaultModel = 'openai/whisper-1';

void initializeBackgroundSync() {
  FlutterForegroundTask.initCommunicationPort();
  FlutterForegroundTask.init(
    androidNotificationOptions: AndroidNotificationOptions(
      channelId: 'notesstick_auto_sync',
      channelName: 'Notesstick automatic sync',
      channelDescription: 'Bluetooth monitoring and voice-note sync status.',
      onlyAlertOnce: true,
    ),
    iosNotificationOptions: const IOSNotificationOptions(
      showNotification: false,
      playSound: false,
    ),
    foregroundTaskOptions: ForegroundTaskOptions(
      eventAction: ForegroundTaskEventAction.repeat(30000),
      autoRunOnBoot: true,
      autoRunOnMyPackageReplaced: true,
      allowWakeLock: true,
    ),
  );
}

Future<void> startBackgroundSync() async {
  if (!Platform.isAndroid) return;
  await BleRecorderService.ensureBluetoothPermissions();
  if (await FlutterForegroundTask.isRunningService) return;

  var notificationPermission =
      await FlutterForegroundTask.checkNotificationPermission();
  if (notificationPermission != NotificationPermission.granted) {
    notificationPermission =
        await FlutterForegroundTask.requestNotificationPermission();
  }
  if (notificationPermission != NotificationPermission.granted) {
    throw StateError(
      'Notification permission is needed to keep automatic sync running.',
    );
  }

  final result = await FlutterForegroundTask.startService(
    serviceId: 3107,
    serviceTypes: const [ForegroundServiceTypes.connectedDevice],
    notificationTitle: 'Notesstick automatic sync',
    notificationText: 'Waiting for your Notesstick',
    callback: startNotesstickSyncTask,
  );
  if (result case ServiceRequestFailure(:final error)) {
    throw StateError('Could not start background sync: $error');
  }
}

@pragma('vm:entry-point')
void startNotesstickSyncTask() {
  FlutterForegroundTask.setTaskHandler(_NotesstickSyncTask());
}

class _NotesstickSyncTask extends TaskHandler {
  final _ble = BleRecorderService();
  final _repository = NoteRepository();
  final _transcriber = OpenRouterTranscriptionService();
  final _secureStorage = const FlutterSecureStorage();
  bool _polling = false;

  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    await _publishStatus(
      'Automatic sync is active',
      'Waiting for your Notesstick',
    );
    unawaited(_syncIfAvailable());
  }

  @override
  void onRepeatEvent(DateTime timestamp) {
    unawaited(_syncIfAvailable());
  }

  Future<void> _syncIfAvailable() async {
    if (_polling) return;
    _polling = true;
    try {
      final devices = await _ble.scan(timeout: const Duration(seconds: 8));
      if (devices.isEmpty) {
        await _publishStatus(
          'Automatic sync is active',
          'Waiting for your Notesstick',
        );
        return;
      }

      for (final result in devices) {
        await _publishStatus(
          'Notesstick found; checking for a recording',
          'Checking recording',
        );
        try {
          final preferences = await SharedPreferences.getInstance();
          await preferences.reload();
          final sampleRate = preferences.getInt(_sampleRateKey) ?? 16000;
          final savedModel = preferences.getString(_modelKey);
          final model =
              savedModel == null || savedModel == _previousDefaultModel
              ? _defaultModel
              : savedModel;
          if (savedModel == _previousDefaultModel) {
            await preferences.setString(_modelKey, _defaultModel);
          }

          await _publishStatus('Receiving your recording', 'Syncing recording');
          final note = await _ble.downloadClip<VoiceNote>(
            result.device,
            onConnectionChanged: (connected) =>
                FlutterForegroundTask.sendDataToMain({
                  'type': 'stickConnection',
                  'connected': connected,
                }),
            onClipDownloaded: (pcm) =>
                _repository.saveRecording(pcm: pcm, sampleRate: sampleRate),
          );
          FlutterForegroundTask.sendDataToMain({'type': 'notesChanged'});
          await _publishStatus('Recording saved', 'Recording saved');

          final apiKey = await _secureStorage.read(key: _apiKeyKey);
          if (apiKey == null || apiKey.trim().isEmpty) {
            await _publishStatus(
              'Audio saved; add an OpenRouter key to transcribe',
              'Audio saved',
            );
            return;
          }

          await _publishStatus(
            'Transcribing your note',
            'Transcribing recording',
          );
          try {
            final transcript = await _transcriber.transcribe(
              audioPath: note.audioPath,
              apiKey: apiKey,
              model: model,
            );
            await _repository.updateTranscript(note.id, transcript);
            FlutterForegroundTask.sendDataToMain({'type': 'notesChanged'});
            await _publishStatus('Note transcribed', 'Note transcribed');
          } on Object catch (error) {
            await _publishStatus(
              'Audio saved; transcription failed: ${_errorMessage(error)}',
              'Audio saved; transcription failed',
            );
          }
          return;
        } on StateError catch (error) {
          if (error.message.toString().startsWith('No recording waiting.')) {
            await _publishStatus(
              'Waiting for you to finish recording',
              'Waiting for a recording',
            );
            continue;
          }
          rethrow;
        }
      }
    } on Object catch (error) {
      await _publishStatus(
        'Automatic sync will retry: ${_errorMessage(error)}',
        'Sync interrupted; retrying automatically',
      );
    } finally {
      _polling = false;
    }
  }

  Future<void> _publishStatus(String status, String notification) async {
    final result = await FlutterForegroundTask.updateService(
      notificationTitle: 'Notesstick automatic sync',
      notificationText: notification,
    );
    if (result case ServiceRequestFailure(:final error)) {
      status = '$status (notification update failed: $error)';
    }
    FlutterForegroundTask.sendDataToMain({'type': 'status', 'status': status});
  }

  String _errorMessage(Object error) {
    final message = error.toString().replaceFirst(
      RegExp(r'^(Bad state|HttpException|FormatException):\s*'),
      '',
    );
    return message.length > 120 ? '${message.substring(0, 120)}…' : message;
  }

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {
    await _ble.dispose();
    _transcriber.close();
  }
}
