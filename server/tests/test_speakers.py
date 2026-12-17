"""Recurring-speaker registry v2: samples, identification, claims, propagation."""

import json
from pathlib import Path

import numpy as np
import pytest

from limitlesser import speakers
from limitlesser.config import DiarizationStep
from limitlesser.db import Database, RecordingRow
from limitlesser.diar_windows import (
    DiarizeOutput,
    WindowEmbeddings,
    build_segments,
    load_windows,
    save_windows,
)
from limitlesser.models import Diarization, Provenance
from limitlesser.paths import RecordingPaths, atomic_write_json

CFG = DiarizationStep()
FIX = Path(__file__).parent / "fixtures" / "speaker_windows.npz"


@pytest.fixture()
async def db(data_dir: Path):
    d = await Database.open(data_dir / "test.db")
    yield d
    await d.close()


@pytest.fixture(scope="module")
def fx():
    if not FIX.exists():
        pytest.skip("Optional local speaker vectors are unavailable")
    z = np.load(FIX)
    return {k: z[k] for k in z.files}


def rec(rec_id: str, user_id: int | None = 33, device: str = "iPhone") -> RecordingRow:
    return RecordingRow(
        id=rec_id,
        created_at=f"2026-08-08T12:00:0{rec_id[-1]}",
        title="Test",
        status="done",
        language_hint="de",
        live_engine="none",
        duration_s=600.0,
        device=device,
        user_id=user_id,
    )


def output(voices: dict[str, tuple[np.ndarray, np.ndarray]], gap: float = 100.0) -> DiarizeOutput:
    """A DiarizeOutput from {label: (t, e)}; voices are laid out one after another."""
    names = list(voices)
    ts, es, labels = [], [], []
    offset = 0.0
    for i, name in enumerate(names):
        t, e = voices[name]
        ts.append(t - t[0, 0] + offset)
        es.append(e)
        labels += [i] * len(t)
        offset += float(t[-1, 1] - t[0, 0]) + gap
    w = WindowEmbeddings(
        t=np.concatenate(ts).astype(np.float32),
        e=np.concatenate(es).astype(np.float16),
        labels=np.array(labels, np.int16),
        names=names,
    )
    segments, centroids, _ = build_segments(w)
    return DiarizeOutput(
        Diarization(
            segments=segments,
            num_speakers=len(names),
            centroids=centroids,
            provenance=Provenance(engine="senko"),
        ),
        w,
    )


def voice(fx, name):
    return fx[f"{name}_t"], fx[f"{name}_e"]


async def register(db, data_dir, rec_id, out):
    """What the diarize stage does: write the artifacts, then register."""
    paths = RecordingPaths(data_dir, rec_id).ensure()
    atomic_write_json(paths.diarization("senko"), out.diarization.model_dump())
    if out.windows is not None:
        save_windows(paths.diarization_windows("senko"), out.windows)
    result = await speakers.register_recording(
        db, rec_id, out, paths=paths, engine="senko", cfg=CFG
    )
    return result, paths


class Enqueued:
    def __init__(self):
        self.calls: list[tuple[str, str]] = []

    async def __call__(self, rec_id: str, stage: str):
        self.calls.append((rec_id, stage))


def propagator(db, data_dir, enqueued):
    async def run(owner):
        return await speakers.propagate_for_owner(
            db,
            owner,
            paths_for=lambda r: RecordingPaths(data_dir, r),
            engine="senko",
            enqueue=enqueued,
        )

    return run


async def test_unknown_voices_stay_unassigned_without_samples(db, data_dir, fx) -> None:
    await db.create_recording(rec("r1"))
    await register(db, data_dir, "r1", output({"SPEAKER_01": voice(fx, "pat_iphone_a")}))
    row = (await db.recording_speakers("r1"))[0]
    assert row["state"] == "unassigned" and row["speaker_id"] is None


async def test_naming_creates_a_sample_and_links_the_voice_in_a_new_recording(
    db, data_dir, fx
) -> None:
    await db.create_recording(rec("r1"))
    await register(db, data_dir, "r1", output({"SPEAKER_01": voice(fx, "pat_iphone_c")}))
    enq = Enqueued()
    row = await speakers.assign(
        db, "r1", "SPEAKER_01", name="Pat", cfg=CFG, propagate=propagator(db, data_dir, enq)
    )
    assert row["origin"] == "human" and row["similarity"] == 1.0 and row["name"] == "Pat"
    assert [s["speaker_id"] for s in await db.speaker_samples_for_owner(33)] == [row["speaker_id"]]
    assert ("r1", "relabel") not in enq.calls  # nothing open in r1 any more

    await db.create_recording(rec("r2"))
    await register(
        db,
        data_dir,
        "r2",
        output(
            {
                "SPEAKER_01": voice(fx, "pat_iphone_e"),
                "SPEAKER_02": voice(fx, "stranger_en2"),
                # The closest stranger in the fixture sits at the suggestion
                # floor against a single sample: "maybe", never a link.
                "SPEAKER_03": voice(fx, "stranger_de1"),
            }
        ),
    )
    rows = {r["label"]: r for r in await db.recording_speakers("r2")}
    assert rows["SPEAKER_01"]["name"] == "Pat" and rows["SPEAKER_01"]["origin"] == "auto"
    assert rows["SPEAKER_01"]["similarity"] >= 0.85 and rows["SPEAKER_01"]["agreement"] >= 0.7
    assert rows["SPEAKER_02"]["state"] == "unassigned"
    assert rows["SPEAKER_03"]["speaker_id"] is None
    assert rows["SPEAKER_03"]["state"] in ("unassigned", "suggested")


async def test_short_confirmed_voice_is_a_weak_sample_that_only_suggests(db, data_dir, fx) -> None:
    t, e = voice(fx, "alex_iphone")
    await db.create_recording(rec("r1"))
    await register(db, data_dir, "r1", output({"SPEAKER_01": (t, e)}))
    await speakers.assign(db, "r1", "SPEAKER_01", name="Alex", cfg=CFG, propagate=None)
    assert [s["weak"] for s in await db.speaker_samples_for_owner(33)] == [1]
    await db.create_recording(rec("r2"))
    await register(db, data_dir, "r2", output({"SPEAKER_01": (t, e)}))  # identical voice again
    row = (await db.recording_speakers("r2"))[0]
    assert row["state"] == "suggested" and row["suggested_name"] == "Alex"


async def test_pendant_voice_is_suggested_then_linked_after_confirmation(db, data_dir, fx) -> None:
    await db.create_recording(rec("r1"))
    await register(db, data_dir, "r1", output({"SPEAKER_01": voice(fx, "pat_iphone_e")}))
    await speakers.assign(db, "r1", "SPEAKER_01", name="Pat", cfg=CFG, propagate=None)
    t, e = voice(fx, "pat_pendant")
    half = len(t) // 2
    await db.create_recording(rec("p1", device="Limitless Pendant"))
    await register(db, data_dir, "p1", output({"SPEAKER_01": (t[:half], e[:half])}))
    row = (await db.recording_speakers("p1"))[0]
    assert row["state"] in ("suggested", "unassigned") and row["speaker_id"] is None
    pat = (await db.list_speakers(33))[0]["id"]
    enq = Enqueued()
    await speakers.assign(
        db, "p1", "SPEAKER_01", speaker_id=pat, cfg=CFG, propagate=propagator(db, data_dir, enq)
    )
    await db.create_recording(rec("p2", device="Limitless Pendant"))
    await register(db, data_dir, "p2", output({"SPEAKER_01": (t[half:], e[half:])}))
    row = (await db.recording_speakers("p2"))[0]
    assert row["name"] == "Pat" and row["origin"] == "auto" and row["similarity"] >= 0.94


def mixed_voice(fx):
    """A cluster alternating 10-window blocks of held-out pendant Pat and other
    people; returns (t, e, truth) with truth True on Pat windows."""
    ft, fe = voice(fx, "pat_pendant")
    ot, oe = voice(fx, "pendant_others")
    half = len(fe) // 2
    blocks_t, blocks_e, truth = [], [], []
    fi, oi, cursor = half, 0, 0.0
    while fi + 10 <= len(fe) and oi + 10 <= len(oe):
        for src_t, src_e, i, is_pat in ((ft, fe, fi, True), (ot, oe, oi, False)):
            blk = src_t[i : i + 10]
            blocks_t.append(blk - blk[0, 0] + cursor)
            blocks_e.append(src_e[i : i + 10])
            truth += [is_pat] * 10
            cursor += float(blk[-1, 1] - blk[0, 0]) + 0.6
        fi += 10
        oi += 10
    return np.concatenate(blocks_t), np.concatenate(blocks_e), np.array(truth)


async def test_mixed_cluster_is_split_into_a_claim_label(db, data_dir, fx) -> None:
    await db.create_recording(rec("r1"))
    await register(db, data_dir, "r1", output({"SPEAKER_01": voice(fx, "pat_iphone_e")}))
    await speakers.assign(db, "r1", "SPEAKER_01", name="Pat", cfg=CFG, propagate=None)
    ft, fe = voice(fx, "pat_pendant")
    half = len(fe) // 2
    await db.create_recording(rec("p0", device="Limitless Pendant"))
    await register(db, data_dir, "p0", output({"SPEAKER_01": (ft[:half], fe[:half])}))
    pat = (await db.list_speakers(33))[0]["id"]
    await speakers.assign(db, "p0", "SPEAKER_01", speaker_id=pat, cfg=CFG, propagate=None)

    mt, me, truth = mixed_voice(fx)
    await db.create_recording(rec("p1", device="Limitless Pendant"))
    result, paths = await register(
        db,
        data_dir,
        "p1",
        output({"SPEAKER_01": (mt, me), "SPEAKER_02": voice(fx, "stranger_de2")}),
    )
    assert result.changed_windows
    rows = {r["label"]: r for r in await db.recording_speakers("p1")}
    assert rows["SPEAKER_01"]["speaker_id"] is None
    assert rows["SPEAKER_03"]["name"] == "Pat" and rows["SPEAKER_03"]["origin"] == "claim"
    assert rows["SPEAKER_03"]["duration_s"] >= 12.0
    w = load_windows(paths.diarization_windows("senko"))
    claimed = w.labels == w.names.index("SPEAKER_03")
    mixed_part = np.arange(len(w.labels)) < len(truth)  # windows of the original SPEAKER_01
    assert claimed[mixed_part][truth].mean() >= 0.6
    assert claimed[mixed_part][~truth].mean() <= 0.05
    assert not claimed[~mixed_part].any()
    diar = json.loads(paths.diarization("senko").read_text())
    assert "SPEAKER_03" in diar["centroids"]
    assert any(s["speaker"] == "SPEAKER_03" for s in diar["segments"])
    # Re-identifying a settled recording moves nothing.
    again = await speakers.identify_recording(db, "p1", paths=paths, engine="senko", cfg=CFG)
    assert again.changed_windows is False


async def test_rejection_removes_suggestion_and_candidate(db, data_dir, fx) -> None:
    t, e = voice(fx, "alex_iphone")
    await db.create_recording(rec("r1"))
    await register(db, data_dir, "r1", output({"SPEAKER_01": (t, e)}))
    await speakers.assign(db, "r1", "SPEAKER_01", name="Alex", cfg=CFG, propagate=None)
    alex = (await db.list_speakers(33))[0]["id"]
    await db.create_recording(rec("r2"))
    _, paths = await register(db, data_dir, "r2", output({"SPEAKER_01": (t, e)}))
    assert (await db.recording_speakers("r2"))[0]["state"] == "suggested"
    enq = Enqueued()
    row = await speakers.reject(
        db, "r2", "SPEAKER_01", alex, cfg=CFG, propagate=propagator(db, data_dir, enq)
    )
    assert row["state"] == "unassigned"
    assert ("r2", "relabel") in enq.calls
    await speakers.identify_recording(db, "r2", paths=paths, engine="senko", cfg=CFG)
    assert (await db.recording_speakers("r2"))[0]["state"] == "unassigned"
    with pytest.raises(KeyError):
        await speakers.reject(db, "r2", "SPEAKER_01", "sp-nope", cfg=CFG, propagate=None)


async def test_propagation_targets_only_the_owners_open_recordings(db, data_dir, fx) -> None:
    await db.create_recording(rec("r1"))
    await db.create_recording(rec("r2"))
    await db.create_recording(rec("x1", user_id=4))
    for r in ("r1", "r2", "x1"):
        await register(db, data_dir, r, output({"SPEAKER_01": voice(fx, "pat_iphone_a")}))
    enq = Enqueued()
    await speakers.assign(
        db, "r1", "SPEAKER_01", name="Pat", cfg=CFG, propagate=propagator(db, data_dir, enq)
    )
    assert enq.calls == [("r2", "relabel")]


async def test_human_link_survives_rerun_and_follows_the_voice_when_labels_flip(
    db, data_dir, fx
) -> None:
    pat, stranger = voice(fx, "pat_iphone_c"), voice(fx, "stranger_de1")
    await db.create_recording(rec("r1"))
    await register(db, data_dir, "r1", output({"SPEAKER_01": pat, "SPEAKER_02": stranger}))
    await speakers.assign(db, "r1", "SPEAKER_01", name="Pat", cfg=CFG, propagate=None)
    await register(db, data_dir, "r1", output({"SPEAKER_01": pat, "SPEAKER_02": stranger}))
    assert (await db.recording_speakers("r1"))[0]["origin"] == "human"
    # Labels flipped in a new generation: the human link is dropped from the
    # stranger's label and the voice is recognised under its new label.
    await register(db, data_dir, "r1", output({"SPEAKER_01": stranger, "SPEAKER_02": pat}))
    rows = {r["label"]: r for r in await db.recording_speakers("r1")}
    assert rows["SPEAKER_01"]["speaker_id"] is None
    assert rows["SPEAKER_02"]["name"] == "Pat"


async def test_existing_name_relinks_instead_of_renaming(db, data_dir, fx) -> None:
    await db.create_recording(rec("r1"))
    await register(
        db,
        data_dir,
        "r1",
        output({"SPEAKER_01": voice(fx, "pat_iphone_a"), "SPEAKER_02": voice(fx, "alex_iphone")}),
    )
    await speakers.assign(db, "r1", "SPEAKER_01", name="Pat", cfg=CFG, propagate=None)
    await speakers.assign(db, "r1", "SPEAKER_02", name="Alex", cfg=CFG, propagate=None)
    await speakers.assign(db, "r1", "SPEAKER_02", name="Pat", cfg=CFG, propagate=None)
    names = [(s["name"], s["recordings"]) for s in await db.list_speakers(33)]
    assert names == [("Pat", 2)]  # Alex pruned, both voices Pat
    await speakers.assign(
        db, "r1", "SPEAKER_02", name="Ben", cfg=CFG, force_new=True, propagate=None
    )
    assert sorted(s["name"] for s in await db.list_speakers(33)) == ["Ben", "Pat"]
    # A fresh name on a human-linked voice is a spelling fix for that speaker.
    await speakers.assign(db, "r1", "SPEAKER_02", name="Benjamin", cfg=CFG, propagate=None)
    assert sorted(s["name"] for s in await db.list_speakers(33)) == ["Benjamin", "Pat"]


async def test_none_owner_pool_is_isolated(db, data_dir, fx) -> None:
    await db.create_recording(rec("r1", user_id=None))
    await register(db, data_dir, "r1", output({"SPEAKER_01": voice(fx, "pat_iphone_a")}))
    await speakers.assign(db, "r1", "SPEAKER_01", name="Pat", cfg=CFG, propagate=None)
    await db.create_recording(rec("r2", user_id=33))
    await register(db, data_dir, "r2", output({"SPEAKER_01": voice(fx, "pat_iphone_d")}))
    assert (await db.recording_speakers("r2"))[0]["state"] == "unassigned"
    with pytest.raises(KeyError):
        pat = (await db.list_speakers(all_users=True))[0]["id"]
        await speakers.assign(db, "r2", "SPEAKER_01", speaker_id=pat, cfg=CFG, propagate=None)


async def test_blank_name_rejected(db, data_dir, fx) -> None:
    await db.create_recording(rec("r1"))
    await register(db, data_dir, "r1", output({"SPEAKER_01": voice(fx, "pat_iphone_a")}))
    with pytest.raises(ValueError):
        await speakers.assign(db, "r1", "SPEAKER_01", name="  ", cfg=CFG, propagate=None)


async def test_assign_without_diarization_row_and_relabel_without_windows(db, data_dir) -> None:
    await db.create_recording(rec("r1"))
    row = await speakers.assign(db, "r1", "manual-abc", name="Guest", cfg=CFG, propagate=None)
    assert row["name"] == "Guest" and await db.speaker_samples_for_owner(33) == []
    paths = RecordingPaths(data_dir, "r1").ensure()
    result = await speakers.identify_recording(db, "r1", paths=paths, engine="senko", cfg=CFG)
    assert result.changed_windows is False and result.decisions == {}


async def test_cosine_basics() -> None:
    assert speakers.cosine([1.0, 0.0], [1.0, 0.0]) == pytest.approx(1.0)
    assert speakers.cosine([1.0, 0.0], [0.0, 1.0]) == pytest.approx(0.0)
    assert speakers.cosine([], []) == 0.0
    assert speakers.cosine([1.0], [1.0, 2.0]) == 0.0


async def test_learn_from_span_makes_a_sample_that_splits_a_mixed_cluster(db, data_dir, fx) -> None:
    """The pendant cold start: nobody is enrolled on this device, the diarizer
    merged Pat with other people, and the user hands one paragraph to Pat."""
    await db.create_recording(rec("r1"))
    await register(db, data_dir, "r1", output({"SPEAKER_01": voice(fx, "pat_iphone_e")}))
    await speakers.assign(db, "r1", "SPEAKER_01", name="Pat", cfg=CFG, propagate=None)
    pat = (await db.list_speakers(33))[0]["id"]
    mt, me, truth = mixed_voice(fx)
    await db.create_recording(rec("p1", device="Limitless Pendant"))
    result, paths = await register(db, data_dir, "p1", output({"SPEAKER_01": (mt, me)}))
    assert result.changed_windows is False  # iPhone sample alone claims nothing
    assert (await db.recording_speakers("p1"))[0]["speaker_id"] is None

    # The user reassigns a paragraph (a Pat block) to Pat: manual label + span.
    await speakers.assign(db, "p1", "manual-pat", speaker_id=pat, cfg=CFG, propagate=None)
    pat_block = np.flatnonzero(truth)[:10]
    span = (float(mt[pat_block[0], 0]), float(mt[pat_block[-1], 1]))
    enq = Enqueued()
    learned = await speakers.learn_from_span(
        db,
        "p1",
        "manual-pat",
        span,
        segment_id="ms-0007",
        paths=paths,
        engine="senko",
        cfg=CFG,
        propagate=propagator(db, data_dir, enq),
    )
    assert learned and ("p1", "relabel") in enq.calls
    samples = await db.speaker_samples_for_owner(33)
    assert len(samples) == 2 and all(s["speaker_id"] == pat for s in samples)

    result = await speakers.identify_recording(db, "p1", paths=paths, engine="senko", cfg=CFG)
    assert result.changed_windows
    rows = {r["label"]: r for r in await db.recording_speakers("p1")}
    claim = next(r for r in rows.values() if r["origin"] == "claim")
    assert claim["name"] == "Pat"
    w = load_windows(paths.diarization_windows("senko"))
    claimed = w.labels == w.names.index(claim["label"])
    # A single ~7 s paragraph is a small sample: it recovers part of Pat's
    # speech, cleanly. Confirming the claim label adds a larger clean sample
    # and the next pass recovers most of it.
    assert claimed[truth].mean() >= 0.25 and claimed[~truth].mean() <= 0.05
    await speakers.assign(db, "p1", claim["label"], speaker_id=pat, cfg=CFG, propagate=None)
    result = await speakers.identify_recording(db, "p1", paths=paths, engine="senko", cfg=CFG)
    assert result.changed_windows
    w = load_windows(paths.diarization_windows("senko"))
    pat_labels = {
        w.names.index(r["label"])
        for r in await db.recording_speakers("p1")
        if r["speaker_id"] == pat and r["label"] in w.names
    }
    recovered = np.isin(w.labels, list(pat_labels))
    # 55 % measured on this alternating 10-window layout, a worst case: real
    # turns are longer, and smoothing straddles every synthetic block edge.
    assert recovered[truth].mean() >= 0.5 and recovered[~truth].mean() <= 0.05
    # Nothing to learn from an unlinked label or a span without windows.
    assert not await speakers.learn_from_span(
        db,
        "p1",
        "SPEAKER_01",
        span,
        segment_id="x",
        paths=paths,
        engine="senko",
        cfg=CFG,
        propagate=None,
    )
    assert not await speakers.learn_from_span(
        db,
        "p1",
        "manual-pat",
        (9e6, 9e6 + 1),
        segment_id="y",
        paths=paths,
        engine="senko",
        cfg=CFG,
        propagate=None,
    )


async def test_noise_span_and_noise_voice_are_never_identified_or_sampled(db, data_dir, fx) -> None:
    await db.create_recording(rec("r1"))
    await register(db, data_dir, "r1", output({"SPEAKER_01": voice(fx, "pat_iphone_c")}))
    await speakers.assign(db, "r1", "SPEAKER_01", name="Pat", cfg=CFG, propagate=None)
    pat = (await db.list_speakers(33))[0]["id"]
    t, e = voice(fx, "pat_iphone_e")
    await db.create_recording(rec("r2"))
    _, paths = await register(db, data_dir, "r2", output({"SPEAKER_01": (t, e)}))
    assert (await db.recording_speakers("r2"))[0]["name"] == "Pat"  # links on its own

    # Mark the whole voice as silence: link gone, never re-identified, not "open".
    row = await speakers.set_voice_noise(db, "r2", "SPEAKER_01", True, propagate=None)
    assert row["state"] == "noise" and row["speaker_id"] is None
    assert await db.recordings_with_open_voices(33) == []
    await speakers.identify_recording(db, "r2", paths=paths, engine="senko", cfg=CFG)
    assert (await db.recording_speakers("r2"))[0]["state"] == "noise"
    # Restoring re-identifies (propagation queues the relabel).
    enq = Enqueued()
    row = await speakers.set_voice_noise(
        db, "r2", "SPEAKER_01", False, propagate=propagator(db, data_dir, enq)
    )
    assert row["state"] == "unassigned" and ("r2", "relabel") in enq.calls
    await speakers.identify_recording(db, "r2", paths=paths, engine="senko", cfg=CFG)
    assert (await db.recording_speakers("r2"))[0]["name"] == "Pat"

    # A silence span: those windows stop counting; the rest still links.
    full = (await db.recording_speakers("r2"))[0]["duration_s"]
    span = (float(t[0, 0]), float(t[len(t) // 2, 1]))
    changed = await speakers.mark_span_noise(
        db, "r2", span, noise=True, paths=paths, engine="senko"
    )
    assert changed > 0
    shorter = (await db.recording_speakers("r2"))[0]["duration_s"]
    assert shorter < full
    w = load_windows(paths.diarization_windows("senko"))
    assert w.noise.sum() == changed and len(w.indices("SPEAKER_01")) == len(t) - changed
    await speakers.identify_recording(db, "r2", paths=paths, engine="senko", cfg=CFG)
    assert (await db.recording_speakers("r2"))[0]["name"] == "Pat"
    # Handing that span to a person un-marks it and samples from it.
    await speakers.assign(db, "r2", "manual-pat", speaker_id=pat, cfg=CFG, propagate=None)
    assert await speakers.learn_from_span(
        db,
        "r2",
        "manual-pat",
        span,
        segment_id="ms-0001",
        paths=paths,
        engine="senko",
        cfg=CFG,
        propagate=None,
    )
    w = load_windows(paths.diarization_windows("senko"))
    assert not w.noise.any()
    assert (await db.recording_speakers("r2"))[0]["duration_s"] == full
    # Flagging everything leaves the voice with no fingerprint but keeps its row.
    await speakers.mark_span_noise(db, "r2", (0.0, 9e9), noise=True, paths=paths, engine="senko")
    await speakers.identify_recording(db, "r2", paths=paths, engine="senko", cfg=CFG)
    rows = await db.recording_speakers("r2")
    assert [r["label"] for r in rows] == ["SPEAKER_01", "manual-pat"]
    assert rows[0]["duration_s"] == 0.0


async def test_voices_without_paragraphs_are_hidden_and_revived(db, data_dir, fx) -> None:
    await db.create_recording(rec("r1"))
    await register(
        db,
        data_dir,
        "r1",
        output({"SPEAKER_01": voice(fx, "pat_iphone_c"), "SPEAKER_02": voice(fx, "stranger_de1")}),
    )
    await speakers.assign(db, "r1", "SPEAKER_01", name="Pat", cfg=CFG, propagate=None)
    # SPEAKER_02 lost its last paragraph (silenced or handed away): hidden.
    changed = await speakers.settle_empty_voices(db, "r1", {"SPEAKER_01": 3}, propagate=None)
    assert changed == ["SPEAKER_02"]
    rows = {r["label"]: r for r in await db.recording_speakers("r1")}
    assert rows["SPEAKER_02"]["state"] == "empty" and rows["SPEAKER_01"]["state"] == "linked"
    assert await db.recordings_with_open_voices(33) == []
    # Human-named voices are never hidden, even with no paragraph.
    assert await speakers.settle_empty_voices(db, "r1", {}, propagate=None) == []
    # Neither are automatically linked ones: a second label of the same person
    # is aliased in the transcript and has no paragraph of its own.
    await db.create_recording(rec("r2"))
    await register(db, data_dir, "r2", output({"SPEAKER_01": voice(fx, "pat_iphone_e")}))
    assert (await db.recording_speakers("r2"))[0]["origin"] == "auto"
    assert await speakers.settle_empty_voices(db, "r2", {}, propagate=None) == []
    assert (await db.recording_speakers("r2"))[0]["name"] == "Pat"
    # A paragraph handed back revives the voice and re-identifies.
    enq = Enqueued()
    changed = await speakers.settle_empty_voices(
        db, "r1", {"SPEAKER_01": 3, "SPEAKER_02": 1}, propagate=propagator(db, data_dir, enq)
    )
    assert changed == ["SPEAKER_02"]
    rows = {r["label"]: r for r in await db.recording_speakers("r1")}
    assert rows["SPEAKER_02"]["state"] == "unassigned"
    assert ("r1", "relabel") in enq.calls


async def test_identification_never_revives_a_voice_hidden_while_it_ran(
    db, data_dir, fx, monkeypatch
) -> None:
    """A relabel job snapshots the voices, scores them, then writes. A
    paragraph edit can hide a voice in between (its last paragraph handed
    to someone else); the stale decision must not bring it back."""
    await db.create_recording(rec("r1"))
    await register(db, data_dir, "r1", output({"SPEAKER_01": voice(fx, "pat_iphone_c")}))
    await speakers.assign(db, "r1", "SPEAKER_01", name="Pat", cfg=CFG, propagate=None)
    await db.create_recording(rec("r2"))
    _, paths = await register(db, data_dir, "r2", output({"SPEAKER_01": voice(fx, "pat_iphone_e")}))
    assert (await db.recording_speakers("r2"))[0]["state"] == "linked"

    original = db.recording_speaker_rows

    async def snapshot_then_hide(rec_id: str):
        rows = await original(rec_id)
        await db.set_voice_empty(rec_id, "SPEAKER_01", True)
        return rows

    monkeypatch.setattr(db, "recording_speaker_rows", snapshot_then_hide)
    await speakers.identify_recording(db, "r2", paths=paths, engine="senko", cfg=CFG)
    row = (await db.recording_speakers("r2"))[0]
    assert row["state"] == "empty" and row["speaker_id"] is None
