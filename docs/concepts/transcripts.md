---
title: Transcripts
summary: The text forms of a recording and which forms can change.
status: current
tags:
  - concept
  - transcript
  - processing
---

# Transcripts

## Behavior

**Current:** Live transcript segments are text produced during recording. They can be partial and are replaced when a later segment for the same live segment is final.

**Current:** Polished preliminary text is made from finished live segments. It improves readability before full processing and can be replaced by final content.

**Current:** Final automatic speech recognition creates the final transcript from uploaded audio. Speaker separation assigns speaker labels to time ranges. The merged transcript combines final words with those labels for display.

**Current:** The timeline displays the merged final transcript when it exists. Otherwise it displays polished preliminary blocks, then remaining final live segments. User text edits overlay each displayed form and include the original value in the timeline response.

## Important rules

**Current:** Live and polished text may change as more input or later processing becomes available. Final transcription and diarization can also be regenerated, so their displayed result can change.

**Current:** Transcript polishing is instructed to preserve each spoken language. It does not translate the speech.

**Limit:** A final transcript is the completed product artifact, not an immutable verbatim record. Automatic recognition and user edits can differ from the audio.

## Related pages

- [System overview](../architecture/system-overview.md)
- [Server generated content](../server/generated-content.md)
- [Recording lifecycle](recording-lifecycle.md)
- [Processing pipeline](processing-pipeline.md)
- [Timeline and edits](timeline-and-edits.md)
- [Languages](languages.md)
- [iOS recording and live transcription](../app/recording-and-live-transcription.md)
- [iOS library, sessions, and playback](../app/library-sessions-and-playback.md)
- [ADR 0002: Captured audio is authoritative](../decisions/0002-captured-audio-is-authoritative.md)
- [ADR 0009: Separate language controls](../decisions/0009-separate-language-controls.md)
- [ADR 0010: Edits as overlays](../decisions/0010-edits-as-overlays.md)
- [ADR 0012: Per-user speaker fingerprints](../decisions/0012-per-user-speaker-fingerprints.md)

## Source map

- [Live transcription coordinator](../../ios/Limitlesser/Recording/RecordingCoordinator.swift)
- [Artifact schemas](../../server/src/limitlesser/models.py)
- [Polishing stage](../../server/src/limitlesser/stages/polish.py)
- [Final transcription stage](../../server/src/limitlesser/stages/final_asr.py)
- [Transcript merge stage](../../server/src/limitlesser/stages/merge.py)
