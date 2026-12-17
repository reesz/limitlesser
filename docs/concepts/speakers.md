---
title: Speakers
summary: Recording labels, recurring speaker identities, and local profile photos.
status: current
tags:
  - concept
  - speakers
  - diarization
---

# Speakers

## Behavior

**Current:** Speaker separation first produces recording-local labels for time ranges. A label can be linked to a recurring speaker identity owned by the recording's user.

**Current:** Speaker separation stores every window's voice embedding next to the diarization. A recurring speaker is represented by the set of voice samples a person confirmed (each naming, assignment, confirmed suggestion, or paragraph reassignment adds one, so a speaker may have a sample per device, room, or language). A detected voice is linked automatically only when its fingerprint is close to a sample (cosine ≥ 0.85), most of its windows agree (≥ 70 % of them at ≥ 0.65), it has at least 12 s of speech, and the sample itself is at least 12 s long. Weaker matches are shown as suggestions the user confirms or rejects; a rejection is remembered per voice. This is probabilistic matching, not proof of a person's identity.

**Current:** When a cluster mixes a known speaker with other people, the runs of windows that match a confirmed sample are split into their own recording-local label linked to that speaker; the remaining windows keep the original label.

**Current:** Confirming a sample or rejecting a suggestion re-identifies the owner's other recordings from their stored windows (a `relabel` job) and regenerates the merged transcript when windows moved. Paragraph reassignments are anchored by timestamp and survive regeneration.

**Current:** A user can name a label, link it to an existing recurring speaker, change a recurring speaker's name or color, or merge same-named identities. Names and colors are returned through the server and sync to app views.

**Current:** Speaker profile photos are stored only by the iOS app, keyed by recurring speaker identifier. They are never uploaded.

**Current:** A single transcript paragraph can be reassigned to another voice, to any known recurring speaker, or to a newly created one. Reassignment to a person without a detected voice links a manual label to them. The windows inside the reassigned paragraph become a confirmed sample of that person, so even a speaker the diarizer merged with others can be recognised and split out afterwards.

**Current:** Naming distinguishes two intents: renaming the linked recurring speaker (a spelling fix that follows the person everywhere) and declaring the voice to be a different, possibly new person, which relinks the voice and never renames anyone.

## Limits and unknowns

**Current:** A voice that is mostly fragments at a low word rate is offered as "Noise?"; a user can mark a whole voice or a single paragraph as silence / not a speaker. Such voices and paragraphs keep their place in the transcript but never count for identification, samples, or claims.

**Limit:** A matching score can be wrong. Recording-local labels remain meaningful even when there is no recurring match.

**Limit:** Recognition warms up: with a single confirmed sample roughly half of a person's other recordings link outright and the rest appear as suggestions; each confirmation adds a sample. A sample from a different capture device or language than the recording rarely links by itself.

**Limit:** Recordings diarized before speaker identity v2 have no window artifact until they are re-diarized (`tools/backfill_speakers`); until then they cannot be identified or relabelled.

**Limit:** A local photo does not follow the speaker to another device through the server.

## Related pages

- [System overview](../architecture/system-overview.md)
- [Server generated content](../server/generated-content.md)
- [Transcripts](transcripts.md)
- [Identity](identity.md)
- [Offline synchronization](offline-sync.md)
- [iOS library, sessions, and playback](../app/library-sessions-and-playback.md)
- [ADR 0012: Per-user speaker fingerprints](../decisions/0012-per-user-speaker-fingerprints.md)

## Source map

- [Speaker matching](../../server/src/limitlesser/speakers.py)
- [Identification rules](../../server/src/limitlesser/speaker_rules.py)
- [Window embeddings artifact](../../server/src/limitlesser/diar_windows.py)
- [Relabel stage](../../server/src/limitlesser/stages/relabel.py)
- [Speaker and edit API](../../server/src/limitlesser/api/recordings.py)
- [Artifact schemas](../../server/src/limitlesser/models.py)
- [Local speaker avatars](../../ios/Limitlesser/UI/SpeakerAvatar.swift)
