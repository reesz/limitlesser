---
title: Data and artifacts
summary: Local app and server storage, sensitive evidence, temporary exports, and deletion limits.
status: current
tags:
  - reference
  - storage
  - privacy
---

# Data and artifacts

## Server data

The server data directory defaults to repository `data/` and can be changed with `LIMITLESSER_DATA_DIR`. It contains `limitlesser.db`, SQLite WAL and shared-memory companions while active, `pipeline.yaml`, `logs/server.log`, and `recordings/<recording-id>/`.

Each recording directory can contain original and normalized audio, live and polished text, final transcript, diarization (segments plus a per-window embedding artifact, `senko.windows.npz`), merged transcript, summaries, conversation maps, edits, highlights, metadata, and timing data. The database stores recording control rows, users, folders, jobs, edits (paragraph edits carry a timestamp anchor), engine statistics, speaker registrations, confirmed voice samples, rejections, links and suggestions, and embeddings.

Deleting a server recording removes its database row and jobs, then removes its recording directory. An in-flight worker can race with removal. No backup, retention, disk-quota, or at-rest encryption policy is established in the inspected server source.

## iPhone data

The app's Application Support area holds the SwiftData store, local `Recordings` audio, local timeline cache and outbox rows, `PendantCaptures`, the active import sidecar and failure history, `PendantCleanupAttempts`, and local speaker avatar files. The raw bearer account key is in the synchronised iCloud Keychain. SQLite stores only its SHA-256 `key_hash`, not the bearer value.

Local-only recording deletion can remove local state. A server-backed recording remains locally visible until remote deletion succeeds or the server returns not found. Deleting a folder only unassigns recordings. Clearing Pendant history only hides its list; it does not delete retained bundles, receipts, recordings, or cleanup evidence.

## Sensitive artifacts and exports

Audio, transcripts, generated text, local avatars, server artifacts, full capture bundles, and developer ZIPs can contain personal data. A `.pendantcapture` can include audio, raw Bluetooth notifications and writes, flash pages, event records, and diagnostics.

The app removes temporary share files after its share sheet closes. The server builds a developer ZIP in a temporary file and schedules it for deletion after sending. Bounded Pendant button-evidence reports are written below the temporary `PendantButtonEvidence` directory, but the inspected source has no explicit cleanup path for that directory. Treat all temporary paths as sensitive while they exist.

## Related pages

- [Server storage and artifacts](../server/storage-and-artifacts.md)
- [iOS offline sync and storage](../app/offline-sync-and-storage.md)
- [Export](../concepts/export.md)
- [Pendant diagnostics and privacy](../pendant/diagnostics-and-privacy.md)
- [Backups and safe installation](../operations/backups-and-safe-installation.md)
- [ADR 0004: SQLite control and file artifacts](../decisions/0004-sqlite-control-and-file-artifacts.md)

## Source map

- [Runtime data settings](../../server/src/limitlesser/config.py)
- [Server paths](../../server/src/limitlesser/paths.py)
- [Server database](../../server/src/limitlesser/db.py)
- [Export route](../../server/src/limitlesser/api/recordings.py)
- [iOS entities and storage](../../ios/Limitlesser/Store/Entities.swift)
- [iOS share cleanup](../../ios/Limitlesser/Share/ShareSupport.swift)
- [Pendant active import](../../ios/Limitlesser/Pendant/PendantActiveImport.swift)
- [Pendant cleanup journal](../../ios/Limitlesser/Pendant/PendantCleanupJournal.swift)
- [Button-evidence report export](../../ios/Limitlesser/Pendant/PendantImportReceipt.swift)
