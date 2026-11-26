# Notesstick

Notesstick is a small wearable voice recorder and its companion app. The
device records speech to local memory and transfers finished clips to a phone
over Bluetooth Low Energy (BLE). The app saves the audio, lets you play it
back, and can transcribe it with OpenRouter.

## How it works

1. Hold the device button to power on, then press and hold it to record.
2. Release the button to finish the recording. The ESP32-S3 keeps the clip
   until it is transferred, acknowledged by the app, or expires.
3. The app scans for the `VoiceNote` device, downloads the clip, and saves it
   as a WAV file before acknowledging it.
4. On Android, background sync can run with a persistent notification. Other
   platforms can sync from the app.
5. Add an OpenRouter API key in the app to transcribe recordings. Without a
   key, recordings still save and can be transcribed later. Phone microphone
   recordings can also be saved and transcribed.

## Hardware

The prototype uses a Seeed XIAO ESP32-S3, an INMP441 I2S microphone, a
push-button, and a rechargeable battery.

![Notesstick wiring diagram](Diagram.png)

The enclosure models are provided as STL files:

- [Base_3d.stl](Base_3d.stl)
- [Lid_3d.stl](Lid_3d.stl)

![Enclosure preview](Preview.png)

![Enclosure inspection](Inspection.png)

## Firmware

`firmware.cpp` implements microphone recording, BLE transfer, and low-power
behavior for the ESP32-S3.

## Companion app

The Flutter app lives in [`notesstick/`](notesstick/). It provides the notes
list, audio playback, phone recording, manual Bluetooth sync, and Android
background sync. Recordings stay on the phone as WAV files, with note metadata
stored in a local `index.json` file.

### Setup

- **Bluetooth** — permissions are requested when Bluetooth sync starts.
  Android 12 and newer use scan/connect permissions; older Android versions
  use location permission.
- **Notifications** — Android needs notification permission to show the
  persistent background-sync status.
- **Microphone** — permission is requested when you start a phone recording.
- **OpenRouter API key** — enter your key from Settings. It is stored using
  `flutter_secure_storage`. Without a key, recordings still save and can be
  transcribed later.
- **Transcription model** — defaults to
  `fish-audio/transcribe-2-pro:free`. You can choose another OpenRouter
  speech-to-text model in Settings; availability and usage limits depend on
  OpenRouter.
- **Sample rate** — defaults to `16000` Hz. Match this to the firmware's
  recording sample rate.
- **Background limits** — Android manufacturer battery settings may restrict
  background work. Force-stopping the app stops automatic sync; reopen
  Notesstick to resume it.

## BLE protocol

The app and firmware share protocol version 1:

| Item | Value |
| --- | --- |
| Device name | `VoiceNote` |
| Service | `7d12a000-b296-4a7d-9f61-822637d83a00` |
| Info (read) | `[version, clipId LE32, clipLength LE32]` |
| Control (write) | 9-byte commands: `1` start/resume, `2` acknowledge, `3` power off, `4` restart |
| Data (indicate) | `[offset LE32, pcm…]`; indications use CCCD value `0x0002` |

Power commands include the confirmation guard `0xA55A5AA5`. The BLE link is
encrypted and requires pairing. The app retries the first info read while
Android completes the pairing handshake. It saves the complete WAV before
acknowledging the clip; after a successful sync, it asks the device to power
off.

## Building

Build the Android app from its directory:

```sh
cd notesstick
flutter build apk --debug
```

Android builds require `compileSdk 37`, configured in
`notesstick/android/app/build.gradle.kts`.

## Tests

Run the app tests from the same directory:

```sh
cd notesstick
flutter test
```

- `voice_note_protocol_test.dart` — BLE UUIDs and packet encoding.
- `clip_buffer_test.dart` — offset-based packet reassembly.
- `clip_persistence_test.dart` — save-before-ack ordering.
- `voice_note_wav_test.dart` — PCM-to-WAV encoding.
- `note_repository_test.dart` — local audio and note storage.
- `widget_test.dart` — app shell, note list, and playback controls.
