---
title: Separate language controls
summary: Keep interface, live locale, speech hint, and per-recording generated-output language as separate controls.
status: current
tags:
  - languages
  - localization
  - generated-content
decision: 9
date: 2026-08-15
decision_status: accepted
---

# Separate language controls

## Context

Interface wording, live recognition, spoken-language guidance, and generated output have different users and different timing.

## Decision

Keep four separate axes: interface language, live or on-device transcription locale, spoken-language hint, and per-recording generated-output language. Freeze the output choice when a recording is created until an explicit regeneration changes it. Keep transcript polishing in the spoken language.

## Reasons

Separating these controls prevents an interface setting from silently changing recognition or generated text for existing recordings.

## Consequences

- Benefit: Each language choice has a clear scope and recorded output remains stable. Operational cost: Users must understand several settings, and legacy recordings with no stored output value use an older rule.

## Rejected alternatives

- Use one language setting for interface, recognition, and output. The app and server store and use separate controls.
- Translate speech while polishing transcript text. The polishing stage preserves spoken language instead.

## Related pages

- [Languages](../concepts/languages.md)
- [Transcripts](../concepts/transcripts.md)
- [Generated content](../concepts/generated-content.md)
- [Server generated content](../server/generated-content.md)
- [iOS localization](../app/localization.md)

## Evidence

- [Server configuration](../../ios/Limitlesser/Config/ServerConfig.swift), [output-language rules](../../server/src/limitlesser/output_language.py), and [recording API](../../server/src/limitlesser/api/recordings.py) show the separate controls and recording-level output value.
- [Polishing stage](../../server/src/limitlesser/stages/polish.py) preserves spoken language.
