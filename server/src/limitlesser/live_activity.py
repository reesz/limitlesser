"""Persistent ActivityKit delivery, independent of the phone's background runtime."""

import asyncio
import contextlib
import json
import logging
import math
import time

import httpx
import jwt

from limitlesser.config import Settings
from limitlesser.db import Database

log = logging.getLogger(__name__)


def content_state(timeline: dict) -> dict:
    rec = timeline["recording"]
    phase = {"ready": "completed", "error": "failed", "failed": "failed"}.get(
        rec["status"], "processing"
    )
    chapters = [c for t in timeline.get("topics", []) for c in t.get("chapters", [])]
    return {
        "title": rec.get("title", "")[:120],
        "chapterTitle": chapters[-1]["title"][:120] if chapters else None,
        "chapterCount": len(chapters),
        "phase": phase,
        "durationSeconds": max(0, int(rec["duration_s"]))
        if rec.get("duration_s") is not None
        else None,
        "stages": [_stage_content(s) for s in timeline["stages"][:16]],
    }


def _stage_content(stage: dict) -> dict:
    content = {"id": stage["stage"], "state": stage["state"]}
    estimate = stage.get("eta_s")
    # Total learned duration, not a countdown. Elapsed time must not turn every
    # delivery poll into a new high-priority push.
    if estimate is not None and math.isfinite(estimate) and estimate > 0:
        content["estimatedSeconds"] = math.ceil(estimate)
    return content


class LiveActivityService:
    def __init__(self, db: Database, pipeline, settings: Settings):
        self.db = db
        self.pipeline = pipeline
        self.settings = settings
        self.client: httpx.AsyncClient | None = None
        self.task: asyncio.Task | None = None
        self._jwt = ""
        self._jwt_at = 0.0

    @property
    def configured(self) -> bool:
        return bool(
            self.settings.apns_key_path and self.settings.apns_key_id and self.settings.apns_team_id
        )

    async def register(
        self, recording_id: str, activity_id: str, token: str, environment: str
    ) -> None:
        # Rotation preserves expiry; retries of an unchanged registration preserve
        # its delivery fingerprint. Never log tokens or notification contents.
        await self.db._conn.execute(
            "INSERT INTO live_activities"
            " (activity_id,recording_id,token,environment,expires_at) VALUES (?,?,?,?,?)"
            " ON CONFLICT(activity_id,recording_id) DO UPDATE SET"
            " fingerprint=CASE WHEN token=excluded.token THEN fingerprint ELSE '' END,"
            " token=excluded.token, environment=excluded.environment, retry_at=0",
            (activity_id, recording_id, token, environment, time.time() + 8 * 3600),
        )
        await self.db._conn.commit()

    async def subscriptions(self) -> list[dict]:
        cur = await self.db._conn.execute("SELECT * FROM live_activities")
        return [dict(row) for row in await cur.fetchall()]

    async def remove(self, row: dict) -> None:
        await self.db._conn.execute(
            "DELETE FROM live_activities WHERE activity_id=? AND recording_id=? AND token=?",
            (row["activity_id"], row["recording_id"], row["token"]),
        )
        await self.db._conn.commit()

    async def send(
        self, token: str, environment: str, payload: dict, *, priority: int = 10
    ) -> httpx.Response:
        now = time.time()
        if now - self._jwt_at > 3000:
            self._jwt = jwt.encode(
                {"iss": self.settings.apns_team_id, "iat": int(now)},
                self.settings.apns_key_path.read_text(),
                algorithm="ES256",
                headers={"kid": self.settings.apns_key_id},
            )
            self._jwt_at = now
        if self.client is None:
            self.client = httpx.AsyncClient(
                http2=True, timeout=15, headers={"User-Agent": "limitlesser/1.0"}
            )
        host = "api.sandbox.push.apple.com" if environment == "sandbox" else "api.push.apple.com"
        return await self.client.post(
            f"https://{host}/3/device/{token}",
            json=payload,
            headers={
                "authorization": f"bearer {self._jwt}",
                "apns-topic": f"{self.settings.apns_bundle_id}.push-type.liveactivity",
                "apns-push-type": "liveactivity",
                "apns-priority": str(priority),
                "apns-expiration": str(int(now + 300)),
            },
        )

    async def deliver(self) -> None:
        for row in await self.subscriptions():
            now = time.time()
            if row["expires_at"] <= now:
                await self.remove(row)
                continue
            if row["retry_at"] > now:
                continue
            try:
                timeline = await self.pipeline.timeline(row["recording_id"])
                if timeline["recording"]["status"] in ("recording", "awaiting_audio"):
                    continue
                state = content_state(timeline)
                fingerprint = json.dumps(state, sort_keys=True)
                if fingerprint == row["fingerprint"] and now - row["last_timestamp"] < 120:
                    continue
                terminal = state["phase"] in ("completed", "failed")
                stamp = max(int(now), row["last_timestamp"] + 1)
                aps = {
                    "timestamp": stamp,
                    "event": "end" if terminal else "update",
                    "content-state": state,
                }
                if terminal:
                    aps["dismissal-date"] = stamp + 300
                else:
                    aps["stale-date"] = stamp + 180
                # Stage changes and completion are time-sensitive while the phone
                # is locked. Only unchanged freshness heartbeats can be deferred.
                priority = 10 if terminal or fingerprint != row["fingerprint"] else 5
                response = await self.send(
                    row["token"], row["environment"], {"aps": aps}, priority=priority
                )
                if response.status_code == 410 or (
                    response.status_code == 400
                    and response.json().get("reason")
                    in ("BadDeviceToken", "DeviceTokenNotForTopic")
                ):
                    await self.remove(row)
                    continue
                if response.status_code != 200:
                    raise RuntimeError(f"APNs status {response.status_code}")
                log.info(
                    "Live Activity push accepted: event=%s priority=%s", aps["event"], priority
                )
                if terminal:
                    await self.remove(row)
                else:
                    await self.db._conn.execute(
                        "UPDATE live_activities SET fingerprint=?,last_timestamp=?,attempts=0"
                        " WHERE activity_id=? AND recording_id=? AND token=?",
                        (fingerprint, stamp, row["activity_id"], row["recording_id"], row["token"]),
                    )
                    await self.db._conn.commit()
            except KeyError:
                await self.remove(row)  # recording deleted
            except Exception:
                # Back off authentication/configuration failures too. Never let push
                # delivery delay or fail the processing queue.
                delay = min(300, 5 * 2 ** min(row["attempts"], 6))
                await self.db._conn.execute(
                    "UPDATE live_activities SET retry_at=?,attempts=attempts+1"
                    " WHERE activity_id=? AND recording_id=? AND token=?",
                    (now + delay, row["activity_id"], row["recording_id"], row["token"]),
                )
                await self.db._conn.commit()
                log.warning("Live Activity delivery failed; retry in %s seconds", delay)

    async def run(self) -> None:
        while True:
            try:
                await self.deliver()
            except Exception:
                log.warning("Live Activity delivery cycle failed")
            await asyncio.sleep(3)

    def start(self) -> None:
        if self.configured:
            self.task = asyncio.create_task(self.run())

    async def close(self) -> None:
        if self.task:
            self.task.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await self.task
        if self.client:
            await self.client.aclose()
