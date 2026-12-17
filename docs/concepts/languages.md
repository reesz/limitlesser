---
title: Languages
summary: Four independent language choices for interface, transcription, speech hints, and generated output.
status: current
tags:
  - concept
  - language
  - localization
---

# Languages

## Behavior

Limitlesser has four separate language axes.

**Current:** The interface language controls iOS interface text. The app has English and German interface catalogs.

**Current:** The live or on-device transcription locale controls the locale passed to on-device live transcription. It can be automatic, English, or German.

**Current:** The spoken-language hint is sent with a recording to guide server processing. Its default is `mixed`.

**Current:** The generated-output language controls generated titles, summaries, chapters, and map text. It resolves to English or German and is saved on the recording when that recording is created.

## Important rules

**Current:** A recording keeps its generated-output choice even if the current app setting changes. An explicit regeneration request can choose a new output language for that recording.

**Current:** Transcript polishing preserves the spoken language of each sentence. It does not translate speech into the generated-output language.

## Limits and unknowns

**Limit:** Older recordings can have no stored generated-output language. Their generation uses the older automatic language rule.

**Limit:** The language choices guide model and transcription behavior; they do not verify that spoken language was detected correctly.

## Related pages

- [System overview](../architecture/system-overview.md)
- [Transcripts](transcripts.md)
- [Generated content](generated-content.md)
- [Server generated content](../server/generated-content.md)
- [Recording lifecycle](recording-lifecycle.md)
- [iOS setup, settings, and identity](../app/setup-settings-and-identity.md)
- [iOS localization](../app/localization.md)
- [ADR 0009: Separate language controls](../decisions/0009-separate-language-controls.md)

## Source map

- [Server configuration](../../ios/Limitlesser/Config/ServerConfig.swift)
- [Output-language rules](../../server/src/limitlesser/output_language.py)
- [Transcript polishing](../../server/src/limitlesser/stages/polish.py)
- [Generated summary stage](../../server/src/limitlesser/stages/summarize.py)
- [Recording API](../../server/src/limitlesser/api/recordings.py)
