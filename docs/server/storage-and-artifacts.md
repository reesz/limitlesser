---
title: Server storage and artifacts
summary: SQLite control records, per-recording files, artifact variants, overlays, and export.
status: current
tags:
  - server
  - storage
  - artifacts
---

# Server storage and artifacts

## Behavior

**Current:** The default data directory is the repository `data/` directory. `LIMITLESSER_DATA_DIR` changes it. It contains `limitlesser.db`, `pipeline.yaml`, logs, and `recordings/<recording-id>/` directories.

**Current:** SQLite holds control records: recordings, users, folders, jobs, edits, engine statistics, speaker registrations and links, and embedding rows. The recording directory holds metadata, canonical and derived audio, live and polished text, transcripts, diarization, merged text, summaries, trees, edits, highlights, and timing data.

**Current:** The database enables WAL mode and enables SQLite foreign-key checking. The current table definitions declare no foreign-key constraints. Therefore the PRAGMA is not referential-integrity enforcement for these rows.

**Current:** Schema changes are guarded at startup by table-column inspection and additive `ALTER TABLE` statements. There is no schema-version framework or migration history table.

**Current:** JSON artifact writers publish through a temporary sibling and atomic replacement. JSONL live, polish, edits, and highlights have their own append or locking behavior. Highlights use a sibling lock file and fail closed for unsafe lock or data-file paths.

**Current:** Model-specific artifacts coexist. The assembled timeline chooses the newest modification-time variant for final or preliminary summaries, trees, and overview artifacts. It prefers final over preliminary when both kinds exist.

**Current:** Generated artifact records can carry the engine and model, parameters or prompt version where applicable, wall and audio timing, processing time compared with audio duration (real-time factor), and finished time. The producing stage decides which values are available; not every artifact fills every field.

**Limit:** Several generic reads choose a lexicographically selected variant instead of the timeline's newest modification-time variant. This affects generic artifact and MCP transcript reads, text search, generated-title suggestions, live chapter pushes, semantic-search snippets, and merge fallback. These results can disagree with the timeline's current view.

**Current:** Edits are durable database rows plus an append-only per-recording file. Timeline assembly applies the latest edit value as an overlay and includes the original value when it is replaced. Highlights are timestamp rows whose current chapter and text context is calculated from the timeline.

**Current:** Developer ZIP export enumerates the complete recording directory, writes a temporary ZIP, and schedules that temporary file for deletion after the response.

## Limits and unknowns

**Limit:** Recording metadata and artifacts are coordinated by application logic, not by one transaction spanning SQLite and the filesystem.

**Unknown:** No backup, retention, disk-quota, or at-rest encryption policy is implemented in the server source inspected here.

## Related pages

- [Recording lifecycle](recording-lifecycle.md)
- [Timeline and edits](../concepts/timeline-and-edits.md)
- [Highlights](../concepts/highlights.md)
- [Export](../concepts/export.md)
- [ADR 0004: SQLite control and file artifacts](../decisions/0004-sqlite-control-and-file-artifacts.md)
- [ADR 0008: Model variants and atomic publication](../decisions/0008-model-variants-and-atomic-publication.md)
- [ADR 0010: Edits as overlays](../decisions/0010-edits-as-overlays.md)
- [ADR 0013: Stable timestamp highlights](../decisions/0013-stable-timestamp-highlights.md)

## Source map

- [Database schema and guarded changes](../../server/src/limitlesser/db.py)
- [Recording path contract and atomic helpers](../../server/src/limitlesser/paths.py)
- [Timeline artifact selection](../../server/src/limitlesser/pipeline.py)
- [Artifact provenance fields](../../server/src/limitlesser/models.py)
- [Overview artifact writer](../../server/src/limitlesser/stages/overview.py)
- [Artifact and ZIP routes](../../server/src/limitlesser/api/recordings.py)
- [Highlight store](../../server/src/limitlesser/highlights.py)
