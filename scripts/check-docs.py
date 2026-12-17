"""Validate the canonical Markdown handbook without third-party packages."""

from __future__ import annotations

import re
import sys
from collections.abc import Sequence
from dataclasses import dataclass
from datetime import date
from pathlib import Path

CANONICAL_ARCHIVE_INDEX = Path("docs/superpowers/README.md")
PAGE_STATUSES = {"current", "draft", "deprecated"}
DECISION_STATUSES = {"proposed", "accepted", "superseded", "rejected"}
ADR_NAME = re.compile(r"docs/decisions/(\d{4})-[^/]+\.md$")
MARKDOWN_LINK = re.compile(r"(?<!!)\[[^\]]*\]\(\s*(?:<([^>]+)>|([^\s)]+))(?:\s+[^)]*)?\)")
AUTOLINK = re.compile(r"<([A-Za-z][A-Za-z0-9+.-]*:[^<>\s]+)>")
REFERENCE_DEFINITION = re.compile(r"(?m)^[ \t]{0,3}\[([^\]]+)\]:[ \t]*(?:<([^>]+)>|(\S+))")
FULL_REFERENCE_LINK = re.compile(r"(?<!!)\[([^\]]+)\]\[([^\]]*)\]")
SHORTCUT_REFERENCE_LINK = re.compile(r"(?<!!)\[([^\]\n]+)\](?![\[(]:)")
LOCAL_ABSOLUTE_LINK = re.compile(r"^(?:/|file:|~/|[a-z]:[\\/])", re.IGNORECASE)


@dataclass(frozen=True, order=True)
class Issue:
    path: str
    code: str
    message: str


@dataclass(frozen=True)
class Page:
    path: Path
    relative_path: str
    metadata: dict[str, object]
    body: str


def canonical_markdown_files(root: Path) -> list[Path]:
    """Return handbook pages, excluding dated Superpowers working records."""
    docs = root / "docs"
    if not docs.exists():
        return []

    pages: list[Path] = []
    for path in docs.rglob("*.md"):
        relative = path.relative_to(root)
        if relative.parts[:2] == ("docs", "superpowers") and relative != CANONICAL_ARCHIVE_INDEX:
            continue
        pages.append(path)
    return sorted(pages)


def parse_frontmatter(text: str) -> tuple[dict[str, object] | None, str]:
    """Parse the handbook's scalar-and-list YAML subset."""
    if not text.startswith("---\n"):
        return None, text

    lines = text.splitlines(keepends=True)
    closing_index = next(
        (index for index, line in enumerate(lines[1:], start=1) if line.rstrip("\r\n") == "---"),
        None,
    )
    if closing_index is None:
        return None, text

    metadata: dict[str, object] = {}
    current_list: str | None = None
    for line in lines[1:closing_index]:
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        list_match = re.match(r"^\s+-\s+(.+?)\s*$", line)
        if list_match and current_list is not None:
            values = metadata.setdefault(current_list, [])
            if isinstance(values, list):
                values.append(list_match.group(1))
            continue
        scalar_match = re.match(r"^([A-Za-z_][A-Za-z0-9_-]*):\s*(.*?)\s*$", line)
        if scalar_match:
            key, value = scalar_match.groups()
            current_list = key if not value else None
            metadata[key] = value if value else []
            continue
        current_list = None

    return metadata, "".join(lines[closing_index + 1 :])


def strip_fenced_code_blocks(text: str) -> str:
    """Remove fenced code so examples do not become handbook navigation."""
    output: list[str] = []
    fence: tuple[str, int] | None = None
    for line in text.splitlines(keepends=True):
        marker = re.match(r"^\s*(`{3,}|~{3,})", line)
        if fence is None:
            if marker:
                fence = (marker.group(1)[0], len(marker.group(1)))
            else:
                output.append(line)
        elif marker and marker.group(1)[0] == fence[0] and len(marker.group(1)) >= fence[1]:
            fence = None
    return "".join(output)


def markdown_targets(text: str) -> list[str]:
    """Return ordinary Markdown link targets outside fenced code blocks."""
    text = strip_fenced_code_blocks(text)
    targets: list[str] = []
    for match in MARKDOWN_LINK.finditer(text):
        target = match.group(1) or match.group(2)
        if target:
            targets.append(target)
    targets.extend(match.group(1) for match in AUTOLINK.finditer(text))

    definitions = {
        normalize_reference_label(match.group(1)): match.group(2) or match.group(3)
        for match in REFERENCE_DEFINITION.finditer(text)
    }
    for match in FULL_REFERENCE_LINK.finditer(text):
        label = match.group(2) or match.group(1)
        target = definitions.get(normalize_reference_label(label))
        if target:
            targets.append(target)
    for match in SHORTCUT_REFERENCE_LINK.finditer(text):
        target = definitions.get(normalize_reference_label(match.group(1)))
        if target:
            targets.append(target)
    return list(dict.fromkeys(targets))


def normalize_reference_label(label: str) -> str:
    """Match reference labels using Markdown's space- and case-insensitive form."""
    return " ".join(label.casefold().split())


def issue(path: str, code: str, message: str) -> Issue:
    return Issue(path=path, code=code, message=message)


def validate_metadata(page: Page) -> list[Issue]:
    issues: list[Issue] = []
    if page.metadata.get("_missing"):
        return [issue(page.relative_path, "frontmatter-missing", "Frontmatter is required.")]

    for field in ("title", "summary", "status"):
        value = page.metadata.get(field)
        if not isinstance(value, str) or not value.strip():
            issues.append(
                issue(
                    page.relative_path,
                    f"frontmatter-{field}",
                    f"{field} must be a non-empty scalar.",
                )
            )

    tags = page.metadata.get("tags")
    if not isinstance(tags, list) or not any(isinstance(tag, str) and tag.strip() for tag in tags):
        issues.append(
            issue(page.relative_path, "frontmatter-tags", "tags must contain at least one item.")
        )

    status = page.metadata.get("status")
    if isinstance(status, str) and status.strip() and status not in PAGE_STATUSES:
        issues.append(
            issue(
                page.relative_path,
                "frontmatter-status",
                "status must be current, draft, or deprecated.",
            )
        )
    return issues


def validate_adr_metadata(page: Page) -> list[Issue]:
    if not ADR_NAME.fullmatch(page.relative_path):
        return []

    issues: list[Issue] = []
    decision = page.metadata.get("decision")
    if not isinstance(decision, str) or not decision.strip():
        issues.append(issue(page.relative_path, "adr-decision", "decision is required."))

    date_value = page.metadata.get("date")
    if not isinstance(date_value, str) or not date_value.strip():
        issues.append(issue(page.relative_path, "adr-date", "date must be an ISO date."))
    else:
        try:
            date.fromisoformat(date_value)
        except ValueError:
            issues.append(issue(page.relative_path, "adr-date", "date must be an ISO date."))

    decision_status = page.metadata.get("decision_status")
    if not isinstance(decision_status, str) or decision_status not in DECISION_STATUSES:
        issues.append(
            issue(
                page.relative_path,
                "adr-decision-status",
                "decision_status must be proposed, accepted, superseded, or rejected.",
            )
        )
    return issues


def resolve_target(source: Path, target: str) -> Path | None:
    """Resolve an internal target after discarding its query and fragment."""
    clean_target = target.split("#", 1)[0].split("?", 1)[0]
    if not clean_target:
        return None
    return (source.parent / clean_target).resolve()


def local_target_has_case_mismatch(source: Path, target: str) -> bool:
    """Return whether an existing local target spells a path component with the wrong case."""
    clean_target = target.split("#", 1)[0].split("?", 1)[0]
    if not clean_target:
        return False

    candidate = source.parent / clean_target
    current = Path(candidate.anchor)
    for component in candidate.parts[1:]:
        if component == ".":
            continue
        if component == "..":
            current = current.parent
            continue
        if not current.is_dir():
            return False
        entries = {entry.name for entry in current.iterdir()}
        if component not in entries:
            return any(entry.casefold() == component.casefold() for entry in entries)
        current /= component
    return False


def validate_links_and_graph(
    root: Path, pages: list[Page]
) -> tuple[list[Issue], dict[Path, set[Path]]]:
    """Check links and build graph edges between canonical pages."""
    issues: list[Issue] = []
    canonical_paths = {page.path.resolve() for page in pages}
    graph = {path: set() for path in canonical_paths}

    for page in pages:
        source = page.path.resolve()
        for target in markdown_targets(page.body):
            if target.startswith("#") or target.lower().startswith(("http:", "https:", "mailto:")):
                continue
            if LOCAL_ABSOLUTE_LINK.match(target):
                issues.append(
                    issue(
                        page.relative_path,
                        "link-local-absolute",
                        f"Local absolute link is not allowed: {target}",
                    )
                )
                continue

            destination = resolve_target(source, target)
            if destination is None:
                continue
            if not destination.is_relative_to(root):
                issues.append(
                    issue(
                        page.relative_path,
                        "link-outside-repository",
                        f"Link must stay inside the repository: {target}",
                    )
                )
                continue
            if local_target_has_case_mismatch(source, target):
                issues.append(
                    issue(
                        page.relative_path,
                        "link-case-mismatch",
                        f"Link uses non-canonical path case: {target}",
                    )
                )
                continue
            if destination.is_dir():
                destination = destination / "README.md"
            if not destination.is_file():
                issues.append(
                    issue(page.relative_path, "link-broken", f"Link does not resolve: {target}")
                )
                continue
            if destination in canonical_paths:
                graph[source].add(destination)

    return issues, graph


def validate_repository(root: Path) -> list[Issue]:
    """Return every canonical documentation contract violation."""
    root = root.resolve()
    pages: list[Page] = []
    issues: list[Issue] = []
    adr_numbers: dict[str, list[Page]] = {}

    for path in canonical_markdown_files(root):
        relative_path = path.relative_to(root).as_posix()
        metadata, body = parse_frontmatter(path.read_text(encoding="utf-8"))
        if metadata is None:
            metadata = {"_missing": True}
        page = Page(path=path, relative_path=relative_path, metadata=metadata, body=body)
        pages.append(page)
        issues.extend(validate_metadata(page))
        if (
            path.parent == root / "docs/decisions"
            and path.name != "README.md"
            and not ADR_NAME.fullmatch(relative_path)
        ):
            issues.append(
                issue(
                    relative_path,
                    "adr-filename",
                    "Decision records must use a four-digit ADR filename.",
                )
            )
        issues.extend(validate_adr_metadata(page))

        adr_match = ADR_NAME.fullmatch(relative_path)
        if adr_match:
            adr_numbers.setdefault(adr_match.group(1), []).append(page)

    for number, numbered_pages in adr_numbers.items():
        if len(numbered_pages) > 1:
            for page in numbered_pages:
                issues.append(
                    issue(
                        page.relative_path,
                        "adr-number-duplicate",
                        f"ADR number {number} is used more than once.",
                    )
                )

    link_issues, graph = validate_links_and_graph(root, pages)
    issues.extend(link_issues)

    root_index = (root / "docs/README.md").resolve()
    if pages and root_index not in graph:
        issues.append(
            issue("docs/README.md", "root-index-missing", "Root handbook index is required.")
        )
    elif root_index in graph:
        reachable = {root_index}
        pending = [root_index]
        while pending:
            current = pending.pop()
            for destination in graph[current] - reachable:
                reachable.add(destination)
                pending.append(destination)
        for page in pages:
            if page.path.resolve() not in reachable:
                issues.append(
                    issue(
                        page.relative_path,
                        "page-orphan",
                        "Canonical page is not linked from docs/README.md.",
                    )
                )

    return sorted(issues)


def main(argv: Sequence[str] | None = None) -> int:
    """Print stable one-line issues and return 1 when validation fails."""
    arguments = list(argv) if argv is not None else sys.argv[1:]
    root = Path(arguments[0]) if arguments else Path(__file__).resolve().parents[1]
    issues = validate_repository(root)
    if issues:
        for item in issues:
            print(f"{item.path}: {item.code}: {item.message}")
        return 1

    page_count = len(canonical_markdown_files(root.resolve()))
    print(f"Documentation check passed ({page_count} canonical pages).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
