---
title: Limitlesser handbook
summary: The canonical current-state documentation for the Limitlesser project.
status: current
tags:
  - handbook
  - documentation
---

# Limitlesser handbook

This is the canonical handbook for current Limitlesser behavior and architecture.
When this handbook and a dated working record disagree, this handbook wins.

Read [Writing and page rules](STYLE.md) before adding or changing a page.
Use the [Glossary](glossary.md) for shared terms.

## Sections

- [Architecture](architecture/): system boundaries, data movement, and trust boundaries.
- [Concepts](concepts/): shared meanings for recordings, text, generated content, and user data.
- [iOS app](app/): capture, local storage, synchronization, library, sharing, localization, and release boundaries.
- [Mac server](server/): processing service, persistent jobs, storage, API, configuration, and operations.
- [Pendant recovery](pendant/): optional Pendant connection, evidence capture, import, cleanup, and safety limits.
- [Processing Live Activities](operations/processing-live-activity.md): APNs setup and locked-phone verification.
- [Operations](operations/): local development, service operation, releases, tests, backups, and safe recovery work.
- [Reference](reference/): API behavior, stored data, settings timing, and status values.
- [Architecture decisions](decisions/): accepted records for durable system boundaries and data rules, including Pendant recovery safety.

## Source map

- [Project entry point](../README.md)
- [Documentation checker](../scripts/check-docs.py)
