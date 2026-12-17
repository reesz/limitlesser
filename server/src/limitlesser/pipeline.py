"""Recording lifecycle orchestration: stage wiring, ingest, timeline assembly."""

import asyncio
import json
import logging
import shutil
import sqlite3
from datetime import datetime
from pathlib import Path

from limitlesser.audio import probe_duration, transcode_to_wav16k, wav_pcm_chunks
from limitlesser.config import PipelineConfig, Settings
from limitlesser.db import Database, JobRow, RecordingRow
from limitlesser.highlights import HighlightStore
from limitlesser.models import LiveSegment, Meta, PolishBlock, Summary
from limitlesser.output_language import OutputLanguage
from limitlesser.paths import (
    RecordingPaths,
    append_jsonl,
    atomic_write_json,
    new_recording_id,
    newest_artifact,
    read_jsonl,
)
from limitlesser.queue import JobQueue, StageHandler
from limitlesser.stages import (
    diarize,
    final_asr,
    merge,
    overview,
    polish,
    relabel,
    summarize,
    transcode,
    tree,
)

log = logging.getLogger(__name__)

PROCESSING_STAGES = [
    "transcode",
    "final_asr",
    "diarize",
    "merge",
    "summarize_final",
    "tree_final",
    "overview",
]
LIVE_STAGES = ["polish", "summarize_prelim", "tree_prelim"]


def _running_seconds(job: JobRow) -> float | None:
    """How long a running stage has been going — None for any other state."""
    if job.state != "running" or not job.started_at:
        return None
    try:
        started = datetime.fromisoformat(job.started_at)
    except ValueError:
        return None
    return max((datetime.now() - started).total_seconds(), 0.0)


class RecordingIdentityConflict(Exception):
    """A client-provided recording ID already belongs to another owner."""


def build_handlers() -> dict[str, StageHandler]:
    return {
        "transcode": transcode.run,
        "final_asr": final_asr.run,
        "diarize": diarize.run,
        "merge": merge.run,
        "summarize_final": summarize.run_final,
        "overview": overview.run,
        "relabel": relabel.run,
        "polish": polish.run,
        "summarize_prelim": summarize.run_preliminary,
        "tree_final": tree.run_final,
        "tree_prelim": tree.run_preliminary,
    }


class Pipeline:
    def __init__(self, db: Database, queue: JobQueue, settings: Settings):
        self.db = db
        self.queue = queue
        self.settings = settings

    @property
    def config(self) -> PipelineConfig:
        return self.queue.config_provider()

    def paths(self, rec_id: str) -> RecordingPaths:
        return RecordingPaths(self.settings.data_dir, rec_id)

    # -- lifecycle ----------------------------------------------------------

    async def start_recording(
        self,
        language_hint: str | None,
        live_engine: str,
        device: str | None = None,
        title: str = "",
        user_id: int | None = None,
        client_recording_id: str | None = None,
        recorded_at: str | None = None,
        output_language: OutputLanguage | None = None,
    ) -> Meta:
        if client_recording_id is not None:
            existing = await self.db.get_recording(client_recording_id)
            if existing is not None:
                if existing.user_id != user_id:
                    raise RecordingIdentityConflict(client_recording_id)
                return self._meta(existing)

        rec_id = client_recording_id or new_recording_id(datetime.now())
        created = recorded_at or datetime.now().isoformat(timespec="seconds")
        title = title or f"Recording {created[:16].replace('T', ' ')}"
        meta = Meta(
            id=rec_id,
            title=title,
            created_at=created,
            language_hint=language_hint,
            live_engine=live_engine,
            output_language=output_language,
            device=device,
            status="recording",
        )
        row = RecordingRow(
            rec_id,
            created,
            title,
            "recording",
            language_hint,
            live_engine,
            None,
            device,
            user_id=user_id,
            output_language=output_language,
        )
        try:
            await self.db.create_recording(row)
        except sqlite3.IntegrityError:
            existing = await self.db.get_recording(rec_id)
            if (
                client_recording_id is not None
                and existing is not None
                and existing.user_id == user_id
            ):
                return self._meta(existing)
            raise RecordingIdentityConflict(rec_id) from None
        paths = self.paths(rec_id).ensure()
        atomic_write_json(paths.meta, meta.model_dump())
        return meta

    @staticmethod
    def _meta(recording: RecordingRow) -> Meta:
        return Meta(
            id=recording.id,
            title=recording.title,
            created_at=recording.created_at,
            language_hint=recording.language_hint,
            live_engine=recording.live_engine or "on_device",
            output_language=recording.output_language,
            device=recording.device,
            duration_s=recording.duration_s,
            status=recording.status,
        )

    async def _ensure_processing_jobs(self, rec_id: str) -> None:
        await self.db.set_recording_status(rec_id, "processing")
        await self.queue.enqueue_missing(rec_id, PROCESSING_STAGES)

    async def audio_uploaded(self, rec_id: str) -> None:
        await self._ensure_processing_jobs(rec_id)
        await self.queue.reconcile_recording_status(rec_id)

    async def live_finalized(self, rec_id: str) -> None:
        for stage in LIVE_STAGES:
            await self.queue.enqueue(rec_id, stage)

    async def finish_recording(self, rec_id: str) -> None:
        rec = await self.db.get_recording(rec_id)
        if rec is None:
            raise KeyError(rec_id)
        if self.paths(rec_id).audio_m4a.exists():
            await self._ensure_processing_jobs(rec_id)
        else:
            await self.db.set_recording_status(rec_id, "awaiting_audio")
        await self.live_finalized(rec_id)
        await self.queue.reconcile_recording_status(rec_id)

    async def delete_recording(self, rec_id: str) -> None:
        await self.db.delete_recording(rec_id)
        base = self.paths(rec_id).base
        if base.exists():
            shutil.rmtree(base)

    # -- ingest (dev/test/soak: register an audio file as a finished session) --

    async def ingest(
        self,
        audio_path: Path,
        language_hint: str | None = "de",
        simulate_live: bool = False,
        live_engine: str = "mac_batch",
        title: str | None = None,
        user_id: int | None = None,
        output_language: OutputLanguage | None = None,
    ) -> str:
        meta = await self.start_recording(
            language_hint=language_hint,
            live_engine=live_engine if simulate_live else "none",
            device="ingest",
            title=title or f"Ingest {audio_path.name}",
            user_id=user_id,
            output_language=output_language,
        )
        paths = self.paths(meta.id)
        # A fast decode probe refuses junk without transcoding anything, so
        # the response returns immediately even for hour-long files. The raw
        # bytes are stored as-is; the transcode job normalizes them into a
        # real AAC m4a (AVPlayer plays silence when foreign bytes hide in a
        # .m4a), so playback is correct by the time processing finishes.
        try:
            await asyncio.to_thread(probe_duration, audio_path)
            paths.audio_m4a.parent.mkdir(parents=True, exist_ok=True)
            await asyncio.to_thread(shutil.copyfile, audio_path, paths.audio_m4a)
        except Exception:
            # Undecodable input must not leave a ghost recording behind.
            await self.delete_recording(meta.id)
            raise

        if simulate_live:
            await self._simulate_live(meta.id, live_engine)

        await self.finish_recording(meta.id)
        return meta.id

    async def _simulate_live(self, rec_id: str, live_engine: str) -> None:
        """Run the server-side live session over the file, as if a phone streamed it."""
        from limitlesser.engines.registry import open_live_session

        paths = self.paths(rec_id)
        tmp_wav = paths.base / "audio" / ".ingest-live.wav"
        await asyncio.to_thread(transcode_to_wav16k, paths.audio_m4a, tmp_wav)
        try:
            session = open_live_session(self.config, live_engine)
            out_path = paths.live(live_engine)

            def pump() -> None:
                for chunk in wav_pcm_chunks(tmp_wav, chunk_ms=500):
                    for seg in session.feed(chunk):
                        if seg.final:
                            append_jsonl(out_path, seg.model_dump())
                for seg in session.finish():
                    if seg.final:
                        append_jsonl(out_path, seg.model_dump())

            await asyncio.to_thread(pump)
        finally:
            tmp_wav.unlink(missing_ok=True)

    # -- timeline (app-facing merged view) ----------------------------------

    async def timeline(self, rec_id: str) -> dict:
        rec = await self.db.get_recording(rec_id)
        if rec is None:
            raise KeyError(rec_id)
        paths = self.paths(rec_id)
        jobs = await self.db.jobs_for_recording(rec_id)
        etas = await self.queue.eta(rec_id)
        stages = [
            {
                "stage": j.stage,
                "state": j.state,
                "eta_s": etas.get(j.stage),
                # Seconds the stage has been running — lets the app draw a
                # time-based progress ring against eta_s.
                "running_s": _running_seconds(j),
                # True for user-triggered (re)generation jobs — the app's
                # busy/stop affordance must not claim the initial pipeline.
                "forced": bool(j.params.get("force")),
                "error": j.error,
                "blocked_reason": j.blocked_reason,
            }
            for j in jobs
        ]

        summary, summary_kind = self._load_summary(paths)
        edits = await self.db.edits_for_recording(rec_id)
        overlay: dict[tuple[str, str, str], str] = {}
        for e in edits:
            overlay[(e.target_type, e.target_id, e.field)] = e.value

        topics = []
        if summary:
            for t in summary.topics:
                td = t.model_dump()
                self._apply_edit(overlay, "topic", t.id, td, ("title", "one_liner"))
                td["chapters"] = []
                for c in t.chapters:
                    cd = c.model_dump()
                    self._apply_edit(overlay, "chapter", c.id, cd, ("title", "summary"))
                    td["chapters"].append(cd)
                topics.append(td)

        blocks = {}
        for p in sorted((paths.base / "polish").glob("*.jsonl")):
            for obj in read_jsonl(p):
                b = PolishBlock.model_validate(obj)
                bd = b.model_dump()
                self._apply_edit(overlay, "block", b.id, bd, ("text",))
                blocks[b.id] = bd

        live_segments = []
        for f in sorted((paths.base / "live").glob("*.jsonl")):
            for obj in read_jsonl(f):
                seg = LiveSegment.model_validate(obj)
                if seg.final:
                    sd = seg.model_dump()
                    self._apply_edit(overlay, "segment", seg.id, sd, ("text",))
                    if seg.id in blocks:
                        continue
                    live_segments.append(sd)

        merged_segments = []
        if paths.merged.exists():
            raw = json.loads(paths.merged.read_text())["segments"]
            resolved = self.resolve_segment_overlays(edits, raw)
            for s in raw:
                for field in ("text", "speaker"):
                    if (s["id"], field) in resolved:
                        s[f"original_{field}"] = s.get(field)
                        s[field] = resolved[(s["id"], field)]
                s.pop("words", None)
                merged_segments.append(s)

        title = overlay.get(("recording", rec_id, "title"), rec.title)
        folder = await self.db.get_folder(rec.folder_id) if rec.folder_id else None
        return {
            "recording": {
                "id": rec.id,
                "title": title,
                "created_at": rec.created_at,
                "status": rec.status,
                "duration_s": rec.duration_s,
                "language_hint": rec.language_hint,
                "output_language": rec.output_language,
                "live_engine": rec.live_engine,
                "folder_id": rec.folder_id,
                "folder": folder["name"] if folder else None,
                "folder_icon": folder["icon"] if folder else None,
            },
            "stages": stages,
            "summary_kind": summary_kind,
            "topics": topics,
            "blocks": blocks,
            "live_segments": live_segments,
            "merged_segments": merged_segments,
            "speakers": await self.db.recording_speakers(rec_id),
            "overview": self._load_overview(paths, overlay, rec_id),
            "tree": self._load_tree(paths),
            "highlights": sorted(
                (
                    {
                        "id": h["id"],
                        "t": h["t"],
                        **(
                            {"client_highlight_id": h["client_highlight_id"]}
                            if "client_highlight_id" in h
                            else {}
                        ),
                    }
                    for h in await asyncio.to_thread(
                        HighlightStore(paths.highlights, paths.highlights_lock).list
                    )
                ),
                key=lambda h: h["t"],
            ),
        }

    @staticmethod
    def _load_tree(paths: RecordingPaths) -> dict | None:
        for kind in ("final", "preliminary"):
            chosen = newest_artifact((paths.base / "tree").glob(f"{kind}.*.json"))
            if chosen:
                data = json.loads(chosen.read_text())
                return {
                    "kind": data.get("kind", kind),
                    "degraded": data.get("degraded", False),
                    "nodes": data.get("nodes", []),
                    "edges": data.get("edges", []),
                }
        return None

    @staticmethod
    def _load_overview(
        paths: RecordingPaths, overlay: dict[tuple[str, str, str], str], rec_id: str
    ) -> dict | None:
        chosen = newest_artifact((paths.base / "summary").glob("overview.*.json"))
        if chosen is None:
            return None
        data = json.loads(chosen.read_text())
        generated_summary = data.get("summary", "")
        out: dict = {"summary": generated_summary}
        edited_summary = overlay.get(("overview", rec_id, "summary"))
        if edited_summary is not None:
            out["original_summary"] = generated_summary
            out["summary"] = edited_summary
        items: list[dict] = []
        visible: list[str] = []
        for i, text in enumerate(data.get("highlights", []), 1):
            item_id = f"kp-{i}"
            value = overlay.get(("key_point", item_id, "text"))
            if value is None:
                items.append({"id": item_id, "text": text})
                visible.append(text)
            elif value.strip():
                items.append({"id": item_id, "text": value, "original_text": text})
                visible.append(value)
            else:
                # Deleted: dropped from highlights, kept for restore in the app.
                items.append({"id": item_id, "text": "", "original_text": text, "deleted": True})
        out["highlights"] = visible
        out["highlight_items"] = items
        return out

    def _load_summary(self, paths: RecordingPaths) -> tuple[Summary | None, str | None]:
        for kind in ("final", "preliminary"):
            chosen = newest_artifact((paths.base / "summary").glob(f"{kind}.*.json"))
            if chosen:
                return (
                    Summary.model_validate(json.loads(chosen.read_text())),
                    kind,
                )
        return None, None

    @staticmethod
    def resolve_segment_overlays(edits, segments: list[dict]) -> dict[tuple[str, str], str]:
        """Merged-paragraph overlays follow timestamps across regenerated
        merges: the same id while its t0 still matches the anchor, else the
        paragraph containing the anchor, else the nearest paragraph start
        within 5 s. Anchor-less (pre-v2) edits apply by id. Later edits win."""
        by_id = {s["id"]: s for s in segments}
        resolved: dict[tuple[str, str], str] = {}
        for e in edits:
            if e.target_type != "segment":
                continue
            target = None
            if e.anchor_t0 is None:
                target = by_id.get(e.target_id)
            else:
                same = by_id.get(e.target_id)
                if same is not None and abs(same["t0"] - e.anchor_t0) <= 1.0:
                    target = same
                else:
                    containing = [s for s in segments if s["t0"] <= e.anchor_t0 <= s["t1"]]
                    if containing:
                        target = containing[0]
                    elif segments:
                        nearest = min(segments, key=lambda s: abs(s["t0"] - e.anchor_t0))
                        if abs(nearest["t0"] - e.anchor_t0) <= 5.0:
                            target = nearest
            if target is not None:
                resolved[(target["id"], e.field)] = e.value
        return resolved

    async def backfill_edit_anchors(self) -> int:
        """Give pre-v2 paragraph edits a timestamp anchor from the merged
        artifact they were made against (idempotent, runs at startup)."""
        done = 0
        cache: dict[str, dict[str, float]] = {}
        for e in await self.db.edits_missing_anchor():
            if e.recording_id not in cache:
                p = self.paths(e.recording_id).merged
                cache[e.recording_id] = (
                    {s["id"]: s["t0"] for s in json.loads(p.read_text())["segments"]}
                    if p.exists()
                    else {}
                )
            t0 = cache[e.recording_id].get(e.target_id)
            if t0 is not None:
                await self.db.set_edit_anchor(e.id, t0)
                done += 1
        return done

    @staticmethod
    def _apply_edit(overlay: dict, target_type: str, target_id: str, obj: dict, fields) -> None:
        for field in fields:
            key = (target_type, target_id, field)
            if key in overlay:
                obj[f"original_{field}"] = obj.get(field)
                obj[field] = overlay[key]
