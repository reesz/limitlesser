# Limitlesser — project rules

## Internationalization (mandatory for every new string)

The app ships in English and German. Every user-facing string must go through
the string catalog `ios/Limitlesser/Resources/Localizable.xcstrings`:

- In SwiftUI views, plain literals in `Text("…")`, `Button("…")`, `Label("…")`,
  section titles, dialogs, etc. are `LocalizedStringKey`s already — write the
  English text as the key, nothing else needed in code.
- Anywhere else (models, coordinators, `errorDescription`, strings built in
  helpers and displayed later), wrap the literal in `String(localized: "…")`.
  A bare `String` rendered via `Text(someVariable)` displays verbatim and
  silently skips localization.
- Strings that are genuinely not user-facing (log/debug lines, protocol
  constants, technical NSError details, stored data such as default recording
  titles) get a trailing `// i18n-exempt` comment instead.

Workflow whenever a string is added or changed:

1. Build once (`xcodebuild … build`) so the compiler emits `.stringsdata`
   extraction artifacts under DerivedData.
2. Run `python3 scripts/check-i18n.py --sync` — it harvests those artifacts
   and inserts any missing keys into the catalog, listing them.
3. Add a translated German entry for each new key (edit the catalog JSON via
   a small script; `"state": "translated"`, plural `variations` where German
   grammar needs them, `"shouldTranslate": false` for language-neutral keys).
4. `python3 scripts/check-i18n.py` must pass. It also runs as a pre-commit
   hook and fails the commit on: untranslated catalog keys, extracted keys
   missing from the catalog, or prose literals outside a localization context.

Note: `xcodebuild` does NOT sync the string catalog automatically (only the
Xcode IDE does) — never assume a new string landed in the catalog without
running `--sync` after a build.
