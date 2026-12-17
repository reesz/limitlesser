---
title: Captured audio is authoritative
summary: Treat completed captured audio as the authority for final transcription, while live text remains provisional.
status: current
tags:
  - recording
  - audio
  - transcripts
decision: 2
date: 2026-08-15
decision_status: accepted
---

# Captured audio is authoritative

## Context

Live transcription is available during capture, but it can fail or be incomplete while audio capture continues.

## Decision

Keep local audio capture independent from live text. Create the final automatic speech-recognition transcript from completed uploaded audio. Treat live and polished text as provisional display content.

## Reasons

Audio is the complete captured input for final processing. Keeping the capture path separate prevents a live-text problem from stopping recording.

## Consequences

- Benefit: Final processing uses the completed audio rather than incomplete live text. Operational cost: Audio needs local storage and upload, and final artifacts can replace preliminary text.

## Rejected alternatives

- Use live transcript segments as the final transcript. The final recognition and merge stages instead consume completed audio and publish later transcript content.
- Stop audio capture when live transcription fails. The capture and live paths are separate, so this behavior is not selected.

## Related pages

- [Recording lifecycle](../concepts/recording-lifecycle.md)
- [Transcripts](../concepts/transcripts.md)
- [Data flow](../architecture/data-flow.md)
- [iOS recording and live transcription](../app/recording-and-live-transcription.md)
- [Server recording lifecycle](../server/recording-lifecycle.md)

## Evidence

- [Recording coordinator](../../ios/Limitlesser/Recording/RecordingCoordinator.swift) keeps audio recording and live transcription as separate work.
- [Final transcription stage](../../server/src/limitlesser/stages/final_asr.py) and [merge stage](../../server/src/limitlesser/stages/merge.py) build final display text from final processing artifacts.
