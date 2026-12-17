import re
import sys
from importlib import util
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
SPEC = util.spec_from_file_location("check_docs", REPO_ROOT / "scripts/check-docs.py")
assert SPEC is not None and SPEC.loader is not None
CHECKER = util.module_from_spec(SPEC)
sys.modules[SPEC.name] = CHECKER
SPEC.loader.exec_module(CHECKER)
validate_repository = CHECKER.validate_repository


def page(title: str, body: str = "") -> str:
    return (
        "---\n"
        f"title: {title}\n"
        f"summary: Facts about {title.lower()}.\n"
        "status: current\n"
        "tags:\n"
        "  - test\n"
        "---\n\n"
        f"# {title}\n\n{body}"
    )


def write_page(root: Path, relative: str, content: str) -> Path:
    target = root / relative
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(content, encoding="utf-8")
    return target


def build_valid_tree(root: Path) -> None:
    write_page(
        root,
        "docs/README.md",
        page("Handbook", "[Concepts](concepts/)\n\n[Archive](superpowers/)\n"),
    )
    write_page(
        root,
        "docs/concepts/README.md",
        page("Concepts", "[Recording](recording.md)\n"),
    )
    write_page(root, "docs/concepts/recording.md", page("Recording"))
    write_page(root, "docs/superpowers/README.md", page("Historical archive"))


def mutate_fixture(root: Path, mutation: str) -> None:
    recording = root / "docs/concepts/recording.md"
    if mutation == "missing_frontmatter":
        recording.write_text("# Recording\n", encoding="utf-8")
    elif mutation == "missing_tags":
        recording.write_text(page("Recording").replace("tags:\n  - test\n", ""), encoding="utf-8")
    elif mutation == "broken_link":
        recording.write_text(page("Recording", "[Missing](missing.md)\n"), encoding="utf-8")
    elif mutation == "absolute_local_link":
        recording.write_text(page("Recording", "[Local](/Users/example/file)\n"), encoding="utf-8")
    elif mutation == "orphan_page":
        write_page(root, "docs/concepts/orphan.md", page("Orphan"))
    elif mutation == "duplicate_adr_number":
        index = page("Decisions", "[One](0001-one.md)\n\n[Two](0001-two.md)\n")
        write_page(root, "docs/decisions/README.md", index)
        root_index = root / "docs/README.md"
        root_index.write_text(
            page(
                "Handbook",
                "[Concepts](concepts/)\n\n[Archive](superpowers/)\n\n[Decisions](decisions/)\n",
            ),
            encoding="utf-8",
        )
        adr_meta = "decision: 1\ndate: 2026-08-15\ndecision_status: accepted\n"
        for name in ("0001-one.md", "0001-two.md"):
            content = page("Decision").replace("status: current\n", "status: current\n" + adr_meta)
            write_page(root, f"docs/decisions/{name}", content)
    elif mutation == "nonstandard_adr_filename":
        write_page(root, "docs/decisions/recording-decision.md", page("Decision"))
    else:
        raise AssertionError(f"Unknown mutation: {mutation}")


def test_valid_canonical_tree_has_no_issues(tmp_path: Path) -> None:
    build_valid_tree(tmp_path)
    assert validate_repository(tmp_path) == []


@pytest.mark.parametrize(
    ("mutation", "expected_code"),
    [
        # Removing required metadata must be reported.
        ("missing_frontmatter", "frontmatter-missing"),
        ("missing_tags", "frontmatter-tags"),
        # Breaking a real link must be reported.
        ("broken_link", "link-broken"),
        # Adding a local filesystem path must be reported.
        ("absolute_local_link", "link-local-absolute"),
        # Removing navigation must leave the added page unreachable.
        ("orphan_page", "page-orphan"),
        # Reusing an ADR number must be reported.
        ("duplicate_adr_number", "adr-number-duplicate"),
        # Every decision record needs the canonical four-digit ADR filename.
        ("nonstandard_adr_filename", "adr-filename"),
    ],
)
def test_invalid_tree_reports_the_specific_contract_break(
    tmp_path: Path, mutation: str, expected_code: str
) -> None:
    build_valid_tree(tmp_path)
    mutate_fixture(tmp_path, mutation)
    issues = validate_repository(tmp_path)
    assert expected_code in {issue.code for issue in issues}


def test_historical_superpowers_files_are_ignored_except_archive_index(
    tmp_path: Path,
) -> None:
    build_valid_tree(tmp_path)
    write_page(tmp_path, "docs/superpowers/plans/old-plan.md", "# Old plan\n")
    assert validate_repository(tmp_path) == []


@pytest.mark.parametrize(
    "body",
    [
        "<file:///Users/example/file>\n",
        "[Local path][local]\n\n[local]: file:///Users/example/file\n",
    ],
)
def test_local_paths_in_non_inline_markdown_links_are_rejected(tmp_path: Path, body: str) -> None:
    build_valid_tree(tmp_path)
    # Changing the scanner to ignore autolinks or reference destinations is a bug.
    write_page(tmp_path, "docs/concepts/recording.md", page("Recording", body))

    issues = validate_repository(tmp_path)

    assert "link-local-absolute" in {issue.code for issue in issues}


def test_case_mismatched_local_link_is_rejected_on_case_insensitive_volumes(
    tmp_path: Path,
) -> None:
    """A source-map path must use the filesystem's canonical component case."""
    build_valid_tree(tmp_path)
    source = tmp_path / "Packages/Widget.swift"
    source.parent.mkdir()
    source.write_text("// evidence\n", encoding="utf-8")
    write_page(
        tmp_path,
        "docs/concepts/recording.md",
        page("Recording", "[Source](../../packages/Widget.swift)\n"),
    )

    issues = validate_repository(tmp_path)

    assert "link-case-mismatch" in {issue.code for issue in issues}


def test_case_mismatch_wins_over_a_filesystem_independent_missing_resolution(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Canonical component case is checked before an unresolved local destination."""
    build_valid_tree(tmp_path)
    source = tmp_path / "Packages/Widget.swift"
    source.parent.mkdir()
    source.write_text("// evidence\n", encoding="utf-8")
    write_page(
        tmp_path,
        "docs/concepts/recording.md",
        page("Recording", "[Source](../../packages/Widget.swift)\n"),
    )
    monkeypatch.setattr(
        CHECKER,
        "resolve_target",
        lambda source, target: tmp_path / "does-not-resolve-on-this-volume",
    )

    issues = validate_repository(tmp_path)
    recording_codes = {issue.code for issue in issues if issue.path == "docs/concepts/recording.md"}

    assert "link-case-mismatch" in recording_codes
    assert "link-broken" not in recording_codes


def test_local_link_that_escapes_the_repository_is_rejected(tmp_path: Path) -> None:
    """An existing host file must not satisfy a handbook-relative source map."""
    build_valid_tree(tmp_path)
    outside = tmp_path.parent / "outside-evidence.md"
    outside.write_text("host file\n", encoding="utf-8")
    write_page(
        tmp_path,
        "docs/concepts/recording.md",
        page("Recording", "[Host file](../../../outside-evidence.md)\n"),
    )

    issues = validate_repository(tmp_path)

    assert "link-outside-repository" in {issue.code for issue in issues}


def test_escaping_link_is_rejected_before_case_inspection(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """The checker must not enumerate or inspect paths outside the repository."""
    build_valid_tree(tmp_path)
    outside = tmp_path.parent / "outside-evidence.md"
    outside.write_text("host file\n", encoding="utf-8")
    write_page(
        tmp_path,
        "docs/concepts/recording.md",
        page("Recording", "[Host file](../../../outside-evidence.md)\n"),
    )

    def fail_if_called(source: Path, target: str) -> bool:
        if target == "../../../outside-evidence.md":
            raise AssertionError(f"case inspection must not run for {target}")
        return False

    monkeypatch.setattr(CHECKER, "local_target_has_case_mismatch", fail_if_called)

    issues = validate_repository(tmp_path)

    assert "link-outside-repository" in {issue.code for issue in issues}


def test_crlf_frontmatter_is_valid(tmp_path: Path) -> None:
    build_valid_tree(tmp_path)
    write_page(
        tmp_path,
        "docs/concepts/recording.md",
        page("Recording").replace("\n", "\r\n"),
    )

    assert validate_repository(tmp_path) == []


def test_link_inside_shorter_fence_is_ignored(tmp_path: Path) -> None:
    build_valid_tree(tmp_path)
    body = "````md\n```\n[Local](/Users/example/file)\n```\n````\n"
    write_page(tmp_path, "docs/concepts/recording.md", page("Recording", body))

    assert validate_repository(tmp_path) == []


def test_core_architecture_decisions_have_the_required_contract() -> None:
    """The core decisions must remain navigable, complete ADRs."""
    decisions = REPO_ROOT / "docs/decisions"
    expected = {
        f"{number:04d}": title
        for number, title in [
            (1, "local-ios-app-and-mac-server"),
            (2, "captured-audio-is-authoritative"),
            (3, "local-mirror-and-durable-outbox"),
            (4, "sqlite-control-and-file-artifacts"),
            (5, "persistent-dependency-aware-jobs"),
            (6, "anonymous-bearer-identity"),
            (7, "events-are-refresh-hints"),
            (8, "model-variants-and-atomic-publication"),
            (9, "separate-language-controls"),
            (10, "edits-as-overlays"),
            (11, "model-proposed-code-validated-maps"),
            (12, "per-user-speaker-fingerprints"),
            (13, "stable-timestamp-highlights"),
            (14, "normalize-completed-audio"),
        ]
    }
    sections = (
        "Context",
        "Decision",
        "Reasons",
        "Consequences",
        "Rejected alternatives",
        "Related pages",
        "Evidence",
    )

    found = {path.name[:4]: path for path in decisions.glob("[0-9][0-9][0-9][0-9]-*.md")}
    assert set(expected).issubset(found)
    index = (decisions / "README.md").read_text(encoding="utf-8")

    for number, slug in expected.items():
        path = found[number]
        text = path.read_text(encoding="utf-8")
        assert path.name == f"{number}-{slug}.md"
        assert f"decision: {int(number)}" in text
        assert "date: 2026-08-15" in text
        assert "decision_status: accepted" in text
        assert tuple(re.findall(r"^## (.+)$", text, flags=re.MULTILINE)) == sections
        assert path.name in index

        related = text.split("## Related pages\n", 1)[1].split("## Evidence\n", 1)[0]
        for destination in re.findall(r"\]\(([^)]+)\)", related):
            owner = (path.parent / destination).resolve()
            assert path.name in owner.read_text(encoding="utf-8")


def test_core_decisions_keep_the_reviewed_operational_limits() -> None:
    """Decision wording must not turn implementation limits into guarantees."""
    decisions = REPO_ROOT / "docs/decisions"

    identity = (decisions / "0006-anonymous-bearer-identity.md").read_text(encoding="utf-8")
    assert "not automatically recover" in identity
    assert "may manually reassign" in identity
    assert "Sign in with Apple" in identity
    assert "lost keys cannot recover data" not in identity

    edits = (decisions / "0010-edits-as-overlays.md").read_text(encoding="utf-8")
    assert "coordinate duplicate database and file persistence" in edits
    assert "resolution needs both database and file data" not in edits
    assert "api/recordings.py" in edits

    events = (decisions / "0007-events-are-refresh-hints.md").read_text(encoding="utf-8")
    assert "per-subscriber" in events
    assert "1,000-item" in events
    assert "owner-filtered" in events
    assert "global event buffer" not in events

    artifacts = (decisions / "0008-model-variants-and-atomic-publication.md").read_text(
        encoding="utf-8"
    )
    assert "directly to the final JSON path" in artifacts
    assert "Make every artifact reader use the timeline selection rule" not in artifacts

    outbox = (decisions / "0003-local-mirror-and-durable-outbox.md").read_text(encoding="utf-8")
    assert "online immediate session delivery" in outbox
    assert "pending work only in memory" not in outbox

    storage = (decisions / "0004-sqlite-control-and-file-artifacts.md").read_text(encoding="utf-8")
    assert "server/src/limitlesser/paths.py" in storage
    assert "conversation-tree design" not in storage

    audio = (decisions / "0014-normalize-completed-audio.md").read_text(encoding="utf-8")
    assert "Ogg or non-MP4" in audio
    assert "does not establish the AAC codec" in audio
    assert "test_audio_upload_concurrency.py" not in audio


def test_pendant_architecture_decisions_have_the_required_contract() -> None:
    """Pendant safety decisions must stay complete, linked, and current."""
    decisions = REPO_ROOT / "docs/decisions"
    expected = {
        f"{number:04d}": slug
        for number, slug in [
            (15, "single-owner-capability-scoped-ble"),
            (16, "durable-capture-before-interpretation"),
            (17, "separate-import-from-cleanup"),
            (18, "strict-observed-protocol-decoding"),
            (19, "versioned-pendant-grouping"),
            (20, "evidence-bound-pendant-highlights"),
            (21, "operational-pendant-device-trust"),
            (22, "defer-pendant-pairing-experiments"),
        ]
    }
    sections = (
        "Context",
        "Decision",
        "Reasons",
        "Consequences",
        "Rejected alternatives",
        "Related pages",
        "Evidence",
    )

    found = {path.name[:4]: path for path in decisions.glob("[0-9][0-9][0-9][0-9]-*.md")}
    assert set(expected).issubset(found)
    index = (decisions / "README.md").read_text(encoding="utf-8")

    for number, slug in expected.items():
        path = found[number]
        text = path.read_text(encoding="utf-8")
        assert path.name == f"{number}-{slug}.md"
        assert "status: current" in text
        assert f"decision: {int(number)}" in text
        assert "date: 2026-08-15" in text
        assert "decision_status: accepted" in text
        assert tuple(re.findall(r"^## (.+)$", text, flags=re.MULTILINE)) == sections
        assert path.name in index

        related = text.split("## Related pages\n", 1)[1].split("## Evidence\n", 1)[0]
        for destination in re.findall(r"\]\(([^)]+)\)", related):
            owner = (path.parent / destination).resolve()
            assert path.name in owner.read_text(encoding="utf-8")


def test_pendant_decisions_keep_the_reviewed_safety_limits() -> None:
    """The records must not claim unsupported safety or identity guarantees."""
    decisions = REPO_ROOT / "docs/decisions"

    owner = (decisions / "0015-single-owner-capability-scoped-ble.md").read_text(encoding="utf-8")
    assert "one app-wide BLE admission owner" in owner
    assert "status probing" in owner
    assert "write" in owner
    assert "ACK capability" in owner
    assert "permanent connection" not in owner
    assert "same Bluetooth connection" not in owner
    assert "separate operation-owned centrals" in owner
    assert "shared central" not in owner

    capture = (decisions / "0016-durable-capture-before-interpretation.md").read_text(
        encoding="utf-8"
    )
    assert "before ordinary registration" in capture
    assert "does not prove origin" in capture
    assert "no parsing during capture" not in capture
    assert "pending-ledger evidence" in capture
    assert "durable-ledger transition" in capture
    assert "only then" in capture

    cleanup = (decisions / "0017-separate-import-from-cleanup.md").read_text(encoding="utf-8")
    assert "copy-first" in cleanup
    assert "outcomeUncertain" in cleanup
    assert "ACK alone is not proof" in cleanup
    assert "not radio-read-only" in cleanup
    assert "awaitingConfirmation" in cleanup
    assert "failed status query" in cleanup
    assert "may have been issued" in cleanup

    decoding = (decisions / "0018-strict-observed-protocol-decoding.md").read_text(encoding="utf-8")
    assert "fails closed" in decoding
    assert "opaque diagnostics" in decoding
    assert "double-press" in decoding

    grouping = (decisions / "0019-versioned-pendant-grouping.md").read_text(encoding="utf-8")
    assert "physicalSessionsV2" in grouping
    assert "completedVADChunksV1" in grouping
    assert "not a cryptographic device ID" in grouping

    highlights = (decisions / "0020-evidence-bound-pendant-highlights.md").read_text(
        encoding="utf-8"
    )
    assert "ph-" in highlights
    assert "SHA-256" in highlights
    assert "compressed-silence seam" in highlights
    assert "not device identity or absolute physical truth" in highlights

    trust = (decisions / "0021-operational-pendant-device-trust.md").read_text(encoding="utf-8")
    assert "no cryptographic identity" in trust
    assert "first select an unverified service candidate" in trust
    assert "destructive cleanup" in trust

    pairing = (decisions / "0022-defer-pendant-pairing-experiments.md").read_text(encoding="utf-8")
    assert "no implemented migration path" in pairing
    assert "sole device" in pairing
    assert "Unknown" in pairing


def test_pendant_decisions_link_all_affected_canonical_owners() -> None:
    """Every affected canonical owner must link back to its Pendant decision."""
    decisions = REPO_ROOT / "docs/decisions"
    expected_owners = {
        "0015-single-owner-capability-scoped-ble.md": [
            "../pendant/connection-and-device-trust.md",
            "../pendant/import-recovery-and-cleanup.md",
            "../architecture/system-overview.md",
        ],
        "0016-durable-capture-before-interpretation.md": [
            "../pendant/capture-and-verification.md",
            "../pendant/import-recovery-and-cleanup.md",
            "../architecture/data-flow.md",
            "../architecture/trust-and-privacy.md",
            "../concepts/recording-lifecycle.md",
        ],
        "0017-separate-import-from-cleanup.md": [
            "../pendant/capture-and-verification.md",
            "../pendant/import-recovery-and-cleanup.md",
            "../architecture/data-flow.md",
            "../concepts/recording-lifecycle.md",
            "../concepts/offline-sync.md",
        ],
        "0019-versioned-pendant-grouping.md": [
            "../pendant/decoding-grouping-and-highlights.md",
            "../pendant/import-recovery-and-cleanup.md",
            "../architecture/data-flow.md",
            "../concepts/recording-lifecycle.md",
            "../concepts/offline-sync.md",
        ],
        "0021-operational-pendant-device-trust.md": [
            "../pendant/connection-and-device-trust.md",
            "../pendant/import-recovery-and-cleanup.md",
            "../pendant/pairing-status-and-limits.md",
            "../architecture/trust-and-privacy.md",
            "../concepts/identity.md",
        ],
        "0022-defer-pendant-pairing-experiments.md": [
            "../pendant/pairing-status-and-limits.md",
            "../pendant/connection-and-device-trust.md",
            "../architecture/trust-and-privacy.md",
            "../concepts/identity.md",
        ],
    }

    for decision_name, destinations in expected_owners.items():
        decision = decisions / decision_name
        text = decision.read_text(encoding="utf-8")
        for destination in destinations:
            assert f"]({destination})" in text
            owner = (decision.parent / destination).resolve()
            assert decision_name in owner.read_text(encoding="utf-8")


def test_handbook_entry_points_and_source_maps_cover_the_completion_audit() -> None:
    """Task-nine entry points and direct implementation evidence stay documented."""
    root_readme = (REPO_ROOT / "README.md").read_text(encoding="utf-8")
    server_readme = (REPO_ROOT / "server/README.md").read_text(encoding="utf-8")
    pre_commit = (REPO_ROOT / ".pre-commit-config.yaml").read_text(encoding="utf-8")
    app_architecture = (REPO_ROOT / "docs/app/architecture.md").read_text(encoding="utf-8")
    app_recording = (REPO_ROOT / "docs/app/recording-and-live-transcription.md").read_text(
        encoding="utf-8"
    )
    pendant_decoding = (REPO_ROOT / "docs/pendant/decoding-grouping-and-highlights.md").read_text(
        encoding="utf-8"
    )
    pendant_capture = (REPO_ROOT / "docs/pendant/capture-and-verification.md").read_text(
        encoding="utf-8"
    )
    operations_testing = (REPO_ROOT / "docs/operations/testing.md").read_text(encoding="utf-8")
    server_storage = (REPO_ROOT / "docs/server/storage-and-artifacts.md").read_text(
        encoding="utf-8"
    )
    generated_content = (REPO_ROOT / "docs/server/generated-content.md").read_text(encoding="utf-8")
    server_api = (REPO_ROOT / "docs/server/api-and-events.md").read_text(encoding="utf-8")
    reference_api = (
        (REPO_ROOT / "docs/reference/api.md").read_text(encoding="utf-8").replace("\n", " ")
    )

    assert "[canonical handbook](docs/README.md)" in root_readme
    assert "repository-local `data/`" in root_readme
    assert "pyannote is not implemented" in root_readme
    assert (
        "Completed audio produces transcripts, titles, overview and key points, embeddings, and a "
        "conversation tree." in root_readme
    )
    assert (
        "Highlight timestamps are created separately and later receive timeline context."
        in root_readme
    )
    assert "[`storage and artifacts`](../docs/server/storage-and-artifacts.md)" in server_readme
    assert "[`troubleshooting`](../docs/operations/troubleshooting.md)" in server_readme

    assert "- id: docs-check" in pre_commit
    assert "entry: python3 scripts/check-docs.py" in pre_commit
    assert "server/tests/test_docs\\.py" in pre_commit

    assert "ios/Limitlesser/Models/DTOs.swift" in app_architecture
    assert "ios/Shared/RecordingActivityAttributes.swift" in app_recording
    assert "Packages/PendantRecovery/Sources/pendant-tool/main.swift" in pendant_decoding
    assert "Packages/PendantRecovery/Sources/PendantProtocol/Commands.swift" in pendant_decoding
    assert "Packages/PendantRecovery/Sources/PendantCapture/PageLedger.swift" in pendant_capture
    assert "scripts/test-dev.sh" in operations_testing

    assert "none < preliminary < final < user" in generated_content
    assert "user-edited title wins" in generated_content
    assert "server/src/limitlesser/stages/title.py" in generated_content
    assert "parameters or prompt version where applicable" in server_storage
    assert "not every artifact fills every field" in server_storage
    assert "processing time compared with audio duration" in server_storage
    assert "server/src/limitlesser/models.py" in server_storage

    assert "caches a recording owner for the socket lifetime" in server_api
    assert "reconnect after local administrator reassignment" in server_api
    assert "old owner can receive later refresh hints" in reference_api
    assert "new owner can miss them until reconnect" in reference_api
    assert "byte `offset` query parameter" in server_api
    assert "`X-Upload-Complete: true`" in server_api
    assert "byte `offset` query parameter" in reference_api
    assert "not a standard resumable-upload protocol" in reference_api
