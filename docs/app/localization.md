---
title: iOS localization
summary: Interface-language selection, locale application, catalog ownership, and localization validation.
status: current
tags:
  - ios
  - localization
  - interface
---

# iOS localization

## Purpose

Localization controls interface text. It does not define transcription or generated-content language.

## Behavior

**Current:** The app offers System Default, English, and German interface language choices. A change applies the selected locale to the SwiftUI root view immediately and persists in user defaults.

**Current:** An explicit English or German choice preserves the device region. For example, German can use a United States region. System Default uses the device locale unchanged.

**Current:** The main app catalog, generated Info.plist strings catalog, and widget catalog contain the interface strings. The widget target is built separately and carries its own catalog.

## Important rules

**Current:** English and German are the supported interface languages. The static localization tests check that a stored choice is restored safely and that explicit language selection preserves region.

**Current:** `python3 scripts/check-i18n.py` is the localization gate. It requires a translated German value for each translatable entry in the main interface catalog, including every plural variation. It scans main-app Swift source for multi-word user-facing prose outside recognized localization contexts, which must be localized or marked as an intentional exemption.

**Current:** After a build, the compiler's extracted localization data is also checked against the main catalog. If this checkout has no extracted build data, the script prints a note and skips that membership check; build once and run it again. When a build reveals missing keys, run `python3 scripts/check-i18n.py --sync`, add the generated catalog entries, then translate their German values. Pre-commit runs the gate for iOS Swift and catalog changes.

**Limit:** Interface language is only one of four language axes. For live-transcription locale, spoken-language hint, and frozen generated-output language, see [Languages](../concepts/languages.md).

## Related pages

- [Languages](../concepts/languages.md)
- [Setup, settings, and identity](setup-settings-and-identity.md)
- [Development, testing, and release](development-testing-and-release.md)
- [ADR 0009: Separate language controls](../decisions/0009-separate-language-controls.md)

## Source map

- [Interface-language preferences](../../ios/Shared/AppLanguage.swift)
- [Root locale application](../../ios/Limitlesser/LimitlesserApp.swift)
- [Main app catalog](../../ios/Limitlesser/Resources/Localizable.xcstrings)
- [Info.plist catalog](../../ios/Limitlesser/Resources/InfoPlist.xcstrings)
- [Widget catalog](../../ios/LimitlesserWidgets/Resources/Localizable.xcstrings)
- [Localization tests](../../ios/LimitlesserTests/LocalizationTests.swift)
- [Localization check](../../scripts/check-i18n.py)
- [Pre-commit configuration](../../.pre-commit-config.yaml)
