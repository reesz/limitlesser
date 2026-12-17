---
title: Per-user speaker fingerprints
summary: Match recording-local speaker labels to optional per-user voice centroids and keep speaker photos local to the app.
status: current
tags:
  - speakers
  - diarization
  - identity
decision: 12
date: 2026-08-15
decision_status: accepted
---

# Per-user speaker fingerprints

## Context

Speaker separation produces labels for one recording. Users can benefit from recurring names without treating a voice match as proof of identity.

## Decision

Keep diarization labels local to each recording. Store per-window voice embeddings per recording and human-confirmed voice samples (several per recurring speaker) within one user scope. Link a voice only when both its centroid and most of its windows agree with a sample; otherwise suggest. Keep speaker profile photos only on the app device.

## Reasons

User-scoped matching supports recurring labels while limiting the matching set. Recording-local labels still work when there is no centroid or match.

## Consequences

- Benefit: Users can reuse speaker names while preserving recording-local ownership. Operational cost: Matching is probabilistic, a window artifact can be absent for old recordings, and photos do not synchronize.
- Registry samples are never derived from automatic links, so a wrong automatic match cannot drift the registry (the failure mode of the first version).

## Rejected alternatives

- Treat a fingerprint match as proof of person identity. The matching path uses a threshold and remains probabilistic.
- One running mean fingerprint per speaker fed by automatic matches (first version). It drifted after a few wrong matches and could not recognise a person across capture devices.
- Match speakers across all users. Stored speaker identity and matching are user-scoped.

## Related pages

- [Speakers](../concepts/speakers.md)
- [Identity](../concepts/identity.md)
- [Transcripts](../concepts/transcripts.md)
- [Server generated content](../server/generated-content.md)

## Evidence

- [Speaker matching](../../server/src/limitlesser/speakers.py), [identification rules](../../server/src/limitlesser/speaker_rules.py), [database](../../server/src/limitlesser/db.py), and [recording API](../../server/src/limitlesser/api/recordings.py) show user-scoped sample matching and labels.
- [Local speaker avatars](../../ios/Limitlesser/UI/SpeakerAvatar.swift) shows that photos stay local.
