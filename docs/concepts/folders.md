---
title: Folders
summary: User-scoped recording organization with one folder per recording.
status: current
tags:
  - concept
  - folders
  - organization
---

# Folders

## Behavior

**Current:** A recording can belong to zero or one folder. Folders have a name and optional display icon, and the library can filter recordings by folder.

**Current:** Folders belong to one server user. A user can create, rename, update, and delete only their own folders.

**Current:** Deleting a folder unassigns its recordings. It does not delete the recordings.

**Current:** Pendant imports are assigned to a `Pendant` folder. The app uses an existing exact or case-insensitive match, or creates that folder if it does not exist.

## Limits and unknowns

**Not implemented:** Nested folders and multiple-folder assignment are absent.

## Related pages

- [System overview](../architecture/system-overview.md)
- [Server identity and configuration](../server/identity-and-configuration.md)
- [Identity](identity.md)
- [Offline synchronization](offline-sync.md)
- [Recording lifecycle](recording-lifecycle.md)
- [iOS library, sessions, and playback](../app/library-sessions-and-playback.md)

## Source map

- [Folder API](../../server/src/limitlesser/api/recordings.py)
- [Server database](../../server/src/limitlesser/db.py)
- [Local mirror entities](../../ios/Limitlesser/Store/Entities.swift)
- [Pendant registration](../../ios/Limitlesser/Store/SyncEngine.swift)
