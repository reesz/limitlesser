"""Live recording session bridge: phone WebSocket ⇄ live engines ⇄ pipeline.

Frame protocol (spec §5.4 / plan Task 14):
- up binary: s16le mono 16 kHz PCM (mac_stream / mac_batch engines)
- up text:   {"type":"start","live_engine",…} · {"type":"live_segment","segment"} ·
             {"type":"pause"} · {"type":"stop"}
- down text: {"type":"live_segment"} · {"type":"polish_block"} · {"type":"job"} ·
             {"type":"stopped"} · {"type":"error"}
"""

import asyncio
import contextlib
import json
import logging
import math
import time

from fastapi import WebSocket

from limitlesser.engines.registry import open_live_session
from limitlesser.models import LiveSegment, PolishBlock
from limitlesser.paths import append_jsonl, read_jsonl, slugify

log = logging.getLogger(__name__)


class SessionHandler:
    def __init__(self, app_state, rec_id: str, ws: WebSocket):
        self.state = app_state
        self.rec_id = rec_id
        self.ws = ws
        self.session = None
        self.live_engine: str | None = None
        self._part = 0
        self._offset_s = 0.0
        self.paths = app_state.pipeline.paths(rec_id)
        self._finalized_through = 0.0
        # Just below the mac_batch 15 s batch boundaries: batch N's last
        # segment ends slightly before N*15 s, so a strict 30.0 threshold
        # would slip a full batch (observed: first title at ~60 s, not ~30 s).
        self._next_polish_at = 25.0
        self._polish_count = 0
        self._started_mono = time.monotonic()
        self._sent_polish_ids: set[str] = set()
        self._forwarder: asyncio.Task | None = None

    async def run(self) -> None:
        events_q = self.state.events.subscribe()
        self._forwarder = asyncio.create_task(self._forward_events(events_q))
        try:
            while True:
                msg = await self.ws.receive()
                if msg["type"] == "websocket.disconnect":
                    break
                if msg.get("bytes") is not None:
                    await self._on_audio(msg["bytes"])
                elif msg.get("text") is not None:
                    should_close = await self._on_control(json.loads(msg["text"]))
                    if should_close:
                        break
        except Exception:
            log.exception("session %s failed", self.rec_id)
            with contextlib.suppress(Exception):
                await self.ws.send_json(
                    {"type": "error", "message": "session failed; audio upload is unaffected"}
                )
        finally:
            if self._forwarder:
                self._forwarder.cancel()
            self.state.events.unsubscribe(events_q)

    # -- control frames -----------------------------------------------------

    async def _on_control(self, frame: dict) -> bool:
        match frame.get("type"):
            case "start":
                self.live_engine = frame.get("live_engine", "mac_stream")
                if self.live_engine in ("mac_stream", "mac_batch"):
                    # A resumed capture opens a new engine. Its clock and segment
                    # identifiers start at zero even though the audio continues.
                    self._part = int(frame.get("part", 0))
                    self._offset_s = float(frame.get("offset_s", 0))
                    if self._part < 0 or not math.isfinite(self._offset_s) or self._offset_s < 0:
                        raise ValueError("Invalid live recording position")
                    cfg = self.state.config.get()
                    self.session = await asyncio.to_thread(open_live_session, cfg, self.live_engine)
                return False
            case "live_segment":
                seg = LiveSegment.model_validate(frame["segment"])
                if seg.final:
                    append_jsonl(
                        self.paths.live(slugify(seg.engine.split(":")[0])), seg.model_dump()
                    )
                    await self._maybe_enqueue_polish(seg.t1)
                return False
            case "pause" | "stop":
                await self._on_stop(paused=frame["type"] == "pause")
                return True
            case _:
                await self.ws.send_json(
                    {"type": "error", "message": f"unknown frame {frame.get('type')}"}
                )
                return False

    async def _on_audio(self, data: bytes) -> None:
        if self.session is None:
            return
        segments = await asyncio.to_thread(self.session.feed, data)
        await self._emit_segments(segments)

    async def _on_stop(self, *, paused: bool) -> None:
        if self.session is not None:
            segments = await asyncio.to_thread(self.session.finish)
            await self._emit_segments(segments)
            self.session = None
        if not paused:
            await self.state.pipeline.live_finalized(self.rec_id)
        await self.ws.send_json({"type": "stopped"})

    # -- helpers ------------------------------------------------------------

    async def _emit_segments(self, segments: list[LiveSegment]) -> None:
        for seg in segments:
            if self._part:
                seg = seg.model_copy(
                    update={
                        "id": f"p{self._part}-{seg.id}",
                        "t0": self._offset_s + seg.t0,
                        "t1": self._offset_s + seg.t1,
                    }
                )
            if seg.final:
                append_jsonl(self.paths.live(slugify(seg.engine.split(":")[0])), seg.model_dump())
                self._finalized_through = max(self._finalized_through, seg.t1)
            await self.ws.send_json({"type": "live_segment", "segment": seg.model_dump()})
        await self._maybe_enqueue_polish(self._finalized_through)

    async def _maybe_enqueue_polish(self, finalized_t1: float) -> None:
        cfg = self.state.config.get()
        if not cfg.steps.polish.enabled:
            return
        # Wall-clock fallback: engines finalize on their own cadence, so the
        # first working title must never depend on batch boundaries alone.
        overdue = (
            self._polish_count == 0
            and finalized_t1 > 10
            and time.monotonic() - self._started_mono >= 35
        )
        if overdue or finalized_t1 >= self._next_polish_at:
            self._polish_count += 1
            # 30 s → working title, 60 s → refreshed title, then batch cadence.
            self._next_polish_at = (
                60.0 if self._polish_count == 1 else finalized_t1 + cfg.steps.polish.batch_seconds
            )
            await self.state.queue.enqueue(self.rec_id, "polish")

    async def _forward_events(self, q: asyncio.Queue) -> None:
        """Push job progress + freshly polished blocks for this recording."""
        while True:
            event = await q.get()
            if event.get("recording_id") != self.rec_id:
                continue
            with contextlib.suppress(Exception):
                if event.get("type") == "recording" and event.get("title"):
                    # Working title generated mid-recording → phone (Live Activity).
                    await self.ws.send_json({"type": "recording_title", "title": event["title"]})
                elif event.get("type") == "job":
                    await self.ws.send_json(
                        {
                            "type": "job",
                            "stage": event["stage"],
                            "state": event["state"],
                            "detail": event.get("detail"),
                        }
                    )
                    if event["stage"] == "polish" and event["state"] == "done":
                        await self._send_new_polish_blocks()
                        # Live chapter view: refresh the preliminary summary as
                        # the recording grows.
                        await self.state.queue.enqueue(self.rec_id, "summarize_prelim")
                    if event["stage"] == "summarize_prelim" and event["state"] == "done":
                        await self._send_chapters()

    async def _send_chapters(self) -> None:
        files = sorted((self.paths.base / "summary").glob("preliminary.*.json"))
        if not files:
            return
        data = json.loads(files[0].read_text())
        await self.ws.send_json({"type": "chapters", "topics": data["topics"]})

    async def _send_new_polish_blocks(self) -> None:
        for f in sorted((self.paths.base / "polish").glob("*.jsonl")):
            for obj in read_jsonl(f):
                block = PolishBlock.model_validate(obj)
                if block.id not in self._sent_polish_ids:
                    self._sent_polish_ids.add(block.id)
                    await self.ws.send_json({"type": "polish_block", "block": block.model_dump()})
