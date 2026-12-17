---
title: Normalize completed audio
summary: Normalize completed audio to canonical AAC/M4A before final processing and derive 16 kHz mono WAV for pipeline stages.
status: current
tags:
  - audio
  - pipeline
  - recording
decision: 14
date: 2026-08-15
decision_status: accepted
---

# Normalize completed audio

## Context

Completed uploads and direct server ingestion can provide audio that does not match the canonical recording path. Final stages need a common derived input.

## Decision

Normalize completed Ogg or non-MP4 uploads to canonical AAC/M4A when needed, publishing through a temporary path. Direct server ingestion also normalizes its input before it uses the canonical path. Derive 16 kHz mono WAV from canonical audio for final pipeline stages. The MP4-container check does not establish the AAC codec.

## Reasons

The normalizer produces a canonical AAC/M4A file for the inputs it processes. The common derived WAV input reduces format differences in later stages while retaining completed audio as the processing source.

## Consequences

- Benefit: Final stages receive a common derived audio input and a normalized canonical file is published only after normalization completes. Operational cost: Normalization needs ffmpeg, adds latency and disk use, and finish handling can observe the canonical path while upload work is still concurrent.

## Rejected alternatives

- Send completed Ogg or non-MP4 uploads directly to each final stage. The pipeline instead derives one 16 kHz mono WAV input after normalization.
- Treat `/finish` as proof that normalization completed. Finish only observes the canonical path and can race with upload or normalization.

## Related pages

- [Recording lifecycle](../concepts/recording-lifecycle.md)
- [Processing pipeline](../concepts/processing-pipeline.md)
- [Server recording lifecycle](../server/recording-lifecycle.md)
- [Server pipeline and jobs](../server/pipeline-and-jobs.md)

## Evidence

- [Audio normalization](../../server/src/limitlesser/audio.py), [recording API](../../server/src/limitlesser/api/recordings.py), and [pipeline](../../server/src/limitlesser/pipeline.py) show conditional upload normalization, direct-ingest normalization, canonical M4A publication, and derived WAV processing.
