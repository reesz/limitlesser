---
title: iOS recording and live transcription
summary: Local audio capture, pausing and reopening a take, provisional live text, highlights, and stopping behavior.
status: current
tags:
  - ios
  - recording
  - transcription
---

# iOS recording and live transcription

## Purpose

The recorder captures one session at a time. It writes local audio while it optionally produces provisional live text.

## Behavior

**Current:** Only one recording can be active. Each uninterrupted run of the built-in or Bluetooth microphone writes an M4A file in app storage.

**Current:** Minimize keeps recording and shows the mini recorder bar. Pause releases the microphone, freezes the timer, ends the recording Live Activity and saves a draft on this device. Tap Resume to continue immediately or Close to put the draft in the library’s Paused section. You can start another recording while a draft is closed.

**Current:** Opening a draft leaves the microphone off until you tap Resume. The app keeps the original recording ID, start time, language and live transcription settings, working title, chapters, live text and highlight count. Elapsed time, transcript offsets and highlights exclude the gaps between parts.

**Current:** The same microphone input also becomes 16 kHz mono PCM for the selected live engine. The on-device engine uses iOS speech analysis with the configured locale. Mac streaming and batch choices send PCM and a spoken-language hint to the server session socket.

**Current:** Live results are best effort. A temporary result, called volatile in the speech API, is expected to change until a final result replaces it for the same segment. Live text can fail while audio capture continues. Finished on-device segments are also sent for server-side preliminary processing. The server may send a working title and preliminary topics while recording.

**Current:** A user can mark a highlight during recording. The app saves its elapsed timestamp and sends or queues it; later timeline content resolves its chapter and text context.

**Current:** Stop works during recording or while paused. The app joins the recorded parts into one M4A, then saves the recording, removes its draft and queues outstanding work in one transaction. It keeps the original parts until that save succeeds and requests an immediate sync pass.

## Important rules

**Current:** Audio must be strictly larger than 4,096 bytes to enter the audio-upload outbox. An audio file of 4,096 bytes or less is rejected as no captured audio.

**Current:** Stop still queues `finish` after that tiny-audio rejection. It does not silently omit finalization work.

**Current:** Live text is preliminary. It does not replace the local audio record. See [Transcripts](../concepts/transcripts.md).

## Failure and recovery

**Current:** If recording starts offline, the app makes a local identifier and queues create, available live text, audio, and finish work for later delivery. If the selected engine needs a server, it falls back to on-device transcription when possible.

**Limit:** The Simulator cannot validate an on-device transcription engine or real microphone capture. Simulator scenarios use a bundled audio fixture instead.

**Current:** Saved pauses survive an app restart. A failed resume leaves the draft paused. If the audio export fails, the app keeps the parts so you can retry Stop.

**Limit:** Force-quitting during capture can lose audio recorded since the last saved pause.

## Related pages

- [Recording lifecycle](../concepts/recording-lifecycle.md)
- [Transcripts](../concepts/transcripts.md)
- [Highlights](../concepts/highlights.md)
- [Offline synchronization](../concepts/offline-sync.md)
- [Offline sync and storage](offline-sync-and-storage.md)
- [ADR 0001: Local iOS app and Mac server](../decisions/0001-local-ios-app-and-mac-server.md)
- [ADR 0002: Captured audio is authoritative](../decisions/0002-captured-audio-is-authoritative.md)

## Source map

- [Recording coordinator](../../ios/Limitlesser/Recording/RecordingCoordinator.swift)
- [Draft storage and audio export](../../ios/Limitlesser/Recording/RecordingSession.swift)
- [Audio capture controller](../../ios/Limitlesser/Audio/AudioCaptureController.swift)
- [Audio sources](../../ios/Limitlesser/Audio/AudioSource.swift)
- [PCM conversion](../../ios/Limitlesser/Audio/PCMConverter.swift)
- [On-device live engine](../../ios/Limitlesser/Live/OnDeviceEngine.swift)
- [Mac live engine](../../ios/Limitlesser/Live/MacStreamEngine.swift)
- [Recording interface](../../ios/Limitlesser/UI/RecordView.swift)
- [Live Activity widget](../../ios/LimitlesserWidgets/RecordingLiveActivity.swift)
- [Shared Live Activity attributes](../../ios/Shared/RecordingActivityAttributes.swift)
