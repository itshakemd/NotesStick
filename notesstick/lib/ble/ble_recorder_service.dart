import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';

import 'voice_note_protocol.dart';

/// Talks to a Notesstick device: scans for it, downloads the clip it is
/// holding, persists it before acknowledging, and — per the firmware's design —
/// powers the device off once the sync succeeded.
class BleRecorderService {
  BleRecorderService();

  final _progress = StreamController<double>.broadcast();

  /// Emits values from 0.0 to 1.0 while a clip is downloading.
  Stream<double> get progress => _progress.stream;

  /// Scans for a short while and returns Notesstick devices, strongest
  /// signal first. Matches the advertised service UUID or the device name.
  Future<List<ScanResult>> scan({
    Duration timeout = const Duration(seconds: 8),
  }) async {
    await ensureBluetoothPermissions();

    final found = <String, ScanResult>{};
    StreamSubscription<List<ScanResult>>? subscription;
    Object? scanError;
    try {
      subscription = FlutterBluePlus.scanResults.listen((results) {
        for (final result in results) {
          found[result.device.remoteId.str] = result;
        }
      }, onError: (Object error) => scanError = error);
      await FlutterBluePlus.startScan(timeout: timeout);
      // startScan returns immediately; its internal timer stops the scan
      // after `timeout`, so wait it out and collect what was found.
      await Future<void>.delayed(timeout + const Duration(milliseconds: 250));
    } on FlutterBluePlusException catch (error) {
      throw StateError(_describe(error));
    } finally {
      await subscription?.cancel();
      await FlutterBluePlus.stopScan();
    }

    if (scanError != null) {
      final error = scanError;
      if (error is FlutterBluePlusException) {
        throw StateError(_describe(error));
      }
      throw StateError('Scanning failed — $error');
    }

    final devices = found.values.where(_isNotesstick).toList()
      ..sort((a, b) => b.rssi.compareTo(a.rssi));
    return devices;
  }

  /// ATT statuses that mean "the link is not encrypted yet", which is exactly
  /// the state Android's pairing dialog leaves the device in for a moment.
  static const _pairingErrors = <int>{
    5, // GATT_INSUFFICIENT_AUTHENTICATION
    8, // GATT_INSUFFICIENT_AUTHORIZATION
    15, // GATT_INSUFFICIENT_ENCRYPTION
  };

  /// How long to keep trying while the pairing handshake is in progress.
  static const _pairingWindow = Duration(seconds: 15);
  static const _pairingRetryDelay = Duration(seconds: 1);

  /// The info characteristic is 9 bytes; the 15 s default would swallow the
  /// whole window on a single timeout, so use a tighter one.
  static const _infoReadTimeoutSeconds = 5;

  /// Reads the info characteristic, retrying while the failure looks like a
  /// pairing handshake that is still in progress — the firmware raises the
  /// link's security level on connect, so this first read is the one that
  /// races Android's pairing dialog.
  Future<List<int>> _readWithPairingRetry(
    BluetoothCharacteristic characteristic,
  ) async {
    final deadline = DateTime.now().add(_pairingWindow);
    while (true) {
      try {
        return await characteristic.read(timeout: _infoReadTimeoutSeconds);
      } on FlutterBluePlusException catch (error) {
        if (!_isPairingInProgress(error) || DateTime.now().isAfter(deadline)) {
          rethrow;
        }
        await Future<void>.delayed(_pairingRetryDelay);
      }
    }
  }

  /// Whether [error] looks like a pairing handshake in progress: the read
  /// timing out while the pairing dialog is on screen, or the device
  /// rejecting it because the link is not encrypted yet.
  ///
  /// Both failures share [FlutterBluePlusException.code], so the platform
  /// tells them apart: `fbp` codes are [FbpErrorCode] indexes (whose
  /// `timeout` is 1, which would otherwise collide with ATT status 1) and
  /// `android` codes are raw ATT statuses.
  static bool _isPairingInProgress(FlutterBluePlusException error) {
    if (error.platform == ErrorPlatform.fbp) {
      return error.code == FbpErrorCode.timeout.index;
    }
    if (error.platform != ErrorPlatform.android) return false;
    final code = error.code;
    return code != null && _pairingErrors.contains(code);
  }

  /// Connects to [device], downloads the whole clip it holds as raw 16-bit
  /// PCM, acknowledges it so the firmware can drop it, and (by default)
  /// sends the power-off command before disconnecting.
  Future<T> downloadClip<T>(
    BluetoothDevice device, {
    bool powerOffAfterSync = true,
    void Function(bool connected)? onConnectionChanged,
    required Future<T> Function(Uint8List pcm) onClipDownloaded,
  }) async {
    _progress.add(0);
    StreamSubscription<List<int>>? dataSubscription;
    Timer? stallTimer;
    try {
      // License.nonprofit: personal / educational use of FlutterBluePlus.
      // The default mtu of 512 lets Android negotiate the firmware's 247.
      await device.connect(license: License.nonprofit);
      onConnectionChanged?.call(true);

      final services = await device.discoverServices();
      final service = services.firstWhere(
        (candidate) => candidate.uuid == Guid(VoiceNoteProtocol.serviceUuid),
        orElse: () =>
            throw StateError('This device does not run Notesstick firmware.'),
      );
      BluetoothCharacteristic characteristic(String uuid) =>
          service.characteristics.firstWhere(
            (candidate) => candidate.uuid == Guid(uuid),
            orElse: () => throw StateError(
              'This device does not run Notesstick firmware.',
            ),
          );

      final info = characteristic(VoiceNoteProtocol.infoUuid);
      final control = characteristic(VoiceNoteProtocol.controlUuid);
      final data = characteristic(VoiceNoteProtocol.dataUuid);

      // Can race Android's pairing dialog; see _readWithPairingRetry.
      final clip = VoiceNoteProtocol.parseInfo(
        await _readWithPairingRetry(info),
      );
      if (clip.isEmpty) {
        throw StateError(
          'No recording waiting. Hold the button on your Notesstick, '
          'release it, then sync again.',
        );
      }
      if (clip.version != VoiceNoteProtocol.version) {
        throw StateError(
          'Notesstick speaks protocol v${clip.version}, but this app '
          'expects v${VoiceNoteProtocol.version}. Update the app or firmware.',
        );
      }

      // Subscribe before Start: the firmware rejects the command otherwise.
      await data.setNotifyValue(true);

      final buffer = Uint8List(clip.byteLength);
      var received = 0;
      Object? failure;
      final done = Completer<void>();

      // No packet for this long means the link went stale.
      void armStallTimer() {
        stallTimer?.cancel();
        stallTimer = Timer(const Duration(seconds: 20), () {
          failure ??= StateError(
            'The transfer stalled. Make sure the Notesstick stays near '
            'your phone, then sync again.',
          );
          if (!done.isCompleted) done.complete();
        });
      }

      dataSubscription = data.onValueReceived.listen((value) {
        if (done.isCompleted) return;
        final ClipIndication indication;
        try {
          indication = VoiceNoteProtocol.parseIndication(value);
        } on FormatException catch (error) {
          failure ??= error;
          if (!done.isCompleted) done.complete();
          return;
        }
        if (indication.end > buffer.length) {
          failure ??= FormatException(
            'Received ${indication.end} bytes for a ${buffer.length}-byte clip.',
          );
          if (!done.isCompleted) done.complete();
          return;
        }
        buffer.setRange(indication.offset, indication.end, indication.payload);
        received = math.max(received, indication.end);
        armStallTimer();
        _progress.add(received / buffer.length);
        if (received == buffer.length && !done.isCompleted) done.complete();
      });

      armStallTimer();
      await control.write(VoiceNoteProtocol.buildStartCommand(clip.clipId, 0));
      await done.future;
      if (failure != null) throw failure!;
      stallTimer?.cancel();

      final result = await onClipDownloaded(buffer);

      await control.write(
        VoiceNoteProtocol.buildAcknowledgeCommand(clip.clipId, clip.byteLength),
      );
      _progress.add(1);

      if (powerOffAfterSync) {
        try {
          await control.write(
            VoiceNoteProtocol.buildPowerCommand(
              VoiceNoteProtocol.commandPowerOff,
            ),
          );
          // The firmware closes the link itself ~300 ms after the write
          // response; give it a moment before we touch the connection.
          await Future<void>.delayed(const Duration(milliseconds: 400));
        } on FlutterBluePlusException {
          // Not fatal: the device sleeps on its own once we disconnect.
        }
      }
      return result;
    } on FlutterBluePlusException catch (error) {
      throw StateError(_describe(error));
    } finally {
      stallTimer?.cancel();
      await dataSubscription?.cancel();
      try {
        await device.disconnect();
      } on FlutterBluePlusException {
        // Already gone — the firmware may have closed the link itself.
      }
      onConnectionChanged?.call(false);
    }
  }

  /// Releases the progress stream.
  Future<void> dispose() async {
    await _progress.close();
  }

  static bool _isNotesstick(ScanResult result) {
    if (result.advertisementData.serviceUuids.contains(
      Guid(VoiceNoteProtocol.serviceUuid),
    )) {
      return true;
    }
    final advertised = result.advertisementData.advName;
    final name = advertised.isNotEmpty
        ? advertised
        : result.device.platformName;
    return name == VoiceNoteProtocol.deviceName;
  }

  static Future<void> ensureBluetoothPermissions() async {
    if (!Platform.isAndroid) return;
    final androidInfo = await DeviceInfoPlugin().androidInfo;
    if (androidInfo.version.sdkInt >= 31) {
      final scanStatus = await Permission.bluetoothScan.status;
      final connectStatus = await Permission.bluetoothConnect.status;
      if (scanStatus.isGranted && connectStatus.isGranted) return;
      final statuses = await <Permission>[
        Permission.bluetoothScan,
        Permission.bluetoothConnect,
      ].request();
      if (statuses.values.every((status) => status.isGranted)) return;
    } else {
      if (await Permission.locationWhenInUse.isGranted) return;
      final location = await Permission.locationWhenInUse.request();
      if (location.isGranted) return;
    }

    throw StateError(
      'Bluetooth permissions are needed for automatic sync. '
      'Allow them in system settings, then reopen Notesstick.',
    );
  }

  /// Maps flutter_blue_plus exceptions onto messages the UI can show as-is.
  static String _describe(FlutterBluePlusException error) {
    if (error.platform != ErrorPlatform.fbp) {
      return VoiceNoteProtocol.describeGattError(error.code);
    }
    switch (error.code) {
      case 1: // FbpErrorCode.timeout
        return 'The Notesstick did not respond — make sure it is on and nearby.';
      case 6: // FbpErrorCode.deviceIsDisconnected
        return 'The connection dropped — try syncing again.';
      case 7: // FbpErrorCode.serviceNotFound
      case 8: // FbpErrorCode.characteristicNotFound
        return 'This device does not run Notesstick firmware.';
      case 9: // FbpErrorCode.adapterIsOff
        return 'Turn on Bluetooth to sync with your Notesstick.';
      case 10: // FbpErrorCode.connectionCanceled
      case 11: // FbpErrorCode.userRejected
        return 'Pairing was cancelled — sync again and accept the pairing prompt.';
      default:
        return VoiceNoteProtocol.describeGattError(error.code);
    }
  }
}
