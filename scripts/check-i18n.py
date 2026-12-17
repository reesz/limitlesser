#!/usr/bin/env python3
"""i18n gate for the iOS app, run by pre-commit (and by hand with --sync).

Checks:

1. Catalog completeness — every key in Localizable.xcstrings must carry a
   translated German entry (plain stringUnit or plural variations), unless
   the key is marked "shouldTranslate": false.

2. Extraction membership — the Swift compiler writes every localization key
   it extracts (SwiftUI literals and String(localized:)) into .stringsdata
   files under DerivedData during a build. Every such key from this repo's
   sources must exist in the catalog; xcodebuild does not sync the catalog
   the way the Xcode IDE does, so a missing key silently falls back to
   English. Run `check-i18n.py --sync` after adding strings to insert the
   missing keys, then translate them. Skipped (with a note) when no
   stringsdata exist yet — build once first.

3. Source heuristic — flag multi-word string literals in app code that sit
   outside any recognized localization context. SwiftUI literals passed to
   Text/Button/Label/... are LocalizedStringKeys and fine; a bare literal
   assigned to a String and rendered later bypasses the catalog entirely
   (that is how the map's connection verbs shipped English-only).
   False positives are silenced per line with a trailing `// i18n-exempt`.

Exit code 1 with a per-finding report when any check fails.
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
CATALOG = REPO / "ios/Limitlesser/Resources/Localizable.xcstrings"
SOURCE_ROOT = REPO / "ios/Limitlesser"
DERIVED_DATA = Path.home() / "Library/Developer/Xcode/DerivedData"

# A literal counts as prose when it has two letter-words separated by a space.
PROSE = re.compile(r"[A-Za-z]{2,} [a-z]{2,}")

# A line matching any of these is localization-aware or not user-facing.
# Because SwiftUI calls often break across lines, the current line plus a
# short lookback window above it are all searched.
SAFE_CONTEXT = re.compile(
    r"String\(localized|\blocalized:"
    r"|LocalizedStringKey|NSLocalizedString|LocalizedStringResource"
    r"|\bText\(|\bLabel\(|\bButton\(|\bSection\(|\bToggle\(|\bPicker\(|\bStepper\("
    r"|\bTextField\(|\bSecureField\(|\bMenu\(|\bLink\(|\bAlert\(|\bProgressView\("
    r"|\bContentUnavailableView\(|\bLabeledContent\("
    r"|navigationTitle\(|confirmationDialog\(|\.alert\(|accessibilityLabel\(|accessibilityHint\("
    r"|\bPhotosPicker\("
    # project helpers that take LocalizedStringKey or localize internally
    r"|\bpicker\(|\bpermissionRow\(|\blocale: locale"
    r"|print\(|\bLogger\b|logger\.|os_log|assert(?:ionFailure)?\(|precondition|fatalError\("
    r"|debugPrint\("
    r"|#Predicate|#expect|XCTAssert|XCTFail"
    r"|https?://"
)
LOOKBACK_LINES = 6

COMMENT = re.compile(r"^\s*(//|/\*|\*)")
EXEMPT = "i18n-exempt"


def string_literals(line: str) -> list[str]:
    """Actual string literals on the line, escape-aware (no interpolation
    parsing — a quote inside \\(...) splits the literal, which only makes
    the check stricter on the fragments)."""
    literals = []
    current = None
    i = 0
    while i < len(line):
        ch = line[i]
        if current is None:
            if ch == '"':
                current = []
            elif ch == "/" and line[i : i + 2] == "//":
                break
        elif ch == "\\":
            i += 1  # skip the escaped character
        elif ch == '"':
            literals.append("".join(current))
            current = None
        else:
            current.append(ch)
        i += 1
    return literals


def load_catalog() -> dict:
    return json.loads(CATALOG.read_text())


def catalog_problems() -> list[str]:
    problems = []
    for key, entry in load_catalog()["strings"].items():
        if entry.get("shouldTranslate") is False:
            continue
        de = entry.get("localizations", {}).get("de", {})
        if de.get("stringUnit", {}).get("state") == "translated":
            continue
        plural = de.get("variations", {}).get("plural", {})
        if plural and all(
            v.get("stringUnit", {}).get("state") == "translated" for v in plural.values()
        ):
            continue
        problems.append(f"catalog: no translated 'de' entry for {key!r}")
    return problems


def extracted_keys() -> dict[str, str] | None:
    """key -> source location from the newest build's .stringsdata, limited
    to sources inside this repo. None when no build artifacts exist."""
    files = [
        p
        for p in DERIVED_DATA.glob("Limitlesser-*/Build/Intermediates.noindex/**/*.stringsdata")
        if "Objects-normal" in str(p)
    ]
    keys: dict[str, str] = {}
    found_repo_sources = False
    for path in files:
        try:
            data = json.loads(path.read_text())
        except (OSError, json.JSONDecodeError):
            continue
        source = data.get("source", "")
        if not source.startswith(str(REPO) + "/"):
            continue  # another checkout's build
        found_repo_sources = True
        rel = Path(source).relative_to(REPO)
        for entry in data.get("tables", {}).get("Localizable", []):
            line = entry.get("location", {}).get("startingLine", "?")
            keys.setdefault(entry["key"], f"{rel}:{line}")
    return keys if found_repo_sources else None


def membership_problems(sync: bool) -> list[str]:
    extracted = extracted_keys()
    if extracted is None:
        print("note: no .stringsdata for this checkout under DerivedData — build once, then re-run")
        return []
    catalog = load_catalog()
    missing = {k: loc for k, loc in extracted.items() if k not in catalog["strings"]}
    if not missing:
        return []
    if sync:
        for key in missing:
            catalog["strings"][key] = {}
        CATALOG.write_text(
            json.dumps(catalog, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
        )
        print(f"--sync: added {len(missing)} keys to the catalog (now add translations):")
        for key, loc in sorted(missing.items()):
            print(f"  {loc}: {key!r}")
        return []
    return [
        f"{loc}: extracted key missing from Localizable.xcstrings — "
        f"run scripts/check-i18n.py --sync, then translate\n    {key!r}"
        for key, loc in sorted(missing.items())
    ]


def source_problems() -> list[str]:
    problems = []
    for path in sorted(SOURCE_ROOT.rglob("*.swift")):
        lines = path.read_text().splitlines()
        for lineno, line in enumerate(lines, start=1):
            if EXEMPT in line or COMMENT.match(line):
                continue
            if not any(PROSE.search(lit) for lit in string_literals(line)):
                continue
            window = lines[max(0, lineno - 1 - LOOKBACK_LINES) : lineno]
            if any(SAFE_CONTEXT.search(w) for w in window):
                continue
            rel = path.relative_to(REPO)
            problems.append(
                f"{rel}:{lineno}: prose literal outside a localization context "
                f"— wrap in String(localized:) or append // i18n-exempt\n"
                f"    {line.strip()}"
            )
    return problems


def main() -> int:
    sync = "--sync" in sys.argv
    problems = membership_problems(sync) + catalog_problems() + source_problems()
    if problems:
        print(f"i18n check failed ({len(problems)} problems):")
        for p in problems:
            print(f"  {p}")
        return 1
    print("i18n check passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
