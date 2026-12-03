# Notesstick

Pocket-sized voice notes. Record on the stick, sync to your phone, then replay
or transcribe. That's the vibe.

## The flow

1. Wake the device, hold the button to record, then release.
2. The app finds it over Bluetooth and saves the audio on your phone.
3. Replay your notes anytime. Add an OpenRouter key if you want transcripts.

Android can sync in the background. Other platforms can sync from the app.
No API key? Your audio still saves. Phone-mic recordings work too.

## Hardware

Built around a Seeed XIAO ESP32-S3, an INMP441 mic, a button, and a battery.

![Notesstick wiring diagram](Diagram.png) 

The enclosure files are ready to print:

- [Base_3d.stl](Base_3d.stl)
- [Lid_3d.stl](Lid_3d.stl)

![Enclosure preview](Preview.png)

![Enclosure inspection](Inspection.png)

## Firmware

[`firmware.cpp`](firmware.cpp) handles recording, Bluetooth sync, and sleep
for the ESP32-S3.

## The app

The Flutter app is in [`notesstick/`](notesstick/). Browse, play, and manage
saved notes right on your phone. Audio stays local; transcription is optional.

### Quick setup

- Allow Bluetooth and notifications when Android asks.
- Allow microphone access to record from your phone.
- Add an OpenRouter key in Settings to get transcripts.
- The default sample rate is 16 kHz; keep it matched with the device.

## Bluetooth

The stick advertises as `VoiceNote`. Pair when prompted; the connection is
encrypted. Clips save to your phone before the device gets the all-clear.

## Build and test

From the app folder:

```sh
cd notesstick
flutter test
flutter build apk --debug
```
