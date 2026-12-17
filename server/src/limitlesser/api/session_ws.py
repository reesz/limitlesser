"""WebSocket endpoints: per-recording live session + global event feed."""

import asyncio
import contextlib
import logging
from types import SimpleNamespace

from fastapi import APIRouter, WebSocket, WebSocketDisconnect

from limitlesser.api.auth import ws_user
from limitlesser.live import SessionHandler

log = logging.getLogger(__name__)

router = APIRouter()


@router.websocket("/v1/recordings/{rec_id}/session")
async def session_ws(websocket: WebSocket, rec_id: str):
    ctx = await ws_user(websocket)
    if ctx is None:
        await websocket.close(code=4401, reason="account key required")
        return
    rec = await websocket.app.state.db.get_recording(rec_id)
    if rec is None or (not ctx.all_access and rec.user_id != ctx.user_id):
        await websocket.close(code=4404, reason="recording not found")
        return
    # Config for a live session is resolved once at start (frozen for the
    # session's lifetime) — it runs under the recording owner's steps overlay.
    state = websocket.app.state
    cfg = await state.queue.config_for_recording(rec_id)
    scoped = SimpleNamespace(
        settings=state.settings,
        db=state.db,
        config=SimpleNamespace(get=lambda: cfg),
        events=state.events,
        queue=state.queue,
        pipeline=state.pipeline,
    )
    await websocket.accept()
    await SessionHandler(scoped, rec_id, websocket).run()


@router.websocket("/v1/events")
async def events_ws(websocket: WebSocket):
    ctx = await ws_user(websocket)
    if ctx is None:
        await websocket.close(code=4401, reason="account key required")
        return
    await websocket.accept()
    q = websocket.app.state.events.subscribe()
    owners: dict[str, int | None] = {}

    async def allowed(event: dict) -> bool:
        if ctx.all_access:
            return True
        rec_id = event.get("recording_id")
        if rec_id is None:
            return True  # global refresh pings (folders/speakers) — refetch is scoped
        if rec_id not in owners:
            rec = await websocket.app.state.db.get_recording(rec_id)
            owners[rec_id] = rec.user_id if rec else None
        return owners[rec_id] == ctx.user_id

    async def forward() -> None:
        while True:
            event = await q.get()
            if await allowed(event):
                await websocket.send_json(event)

    task = asyncio.create_task(forward())
    try:
        while True:  # receive loop only to detect client disconnect
            await websocket.receive_text()
    except WebSocketDisconnect:
        pass
    finally:
        task.cancel()
        try:
            # forward() can also die on its own (e.g. send_json raising
            # RuntimeError when the client vanished mid-delivery, before the
            # receive loop above ever notices). task.cancel() is then a
            # no-op — the task already finished with that exception — so
            # `await task` re-raises it rather than CancelledError. Suppress
            # broadly (Exception) so a broken send never skips the
            # unsubscribe below or escapes this handler — asyncio.CancelledError
            # is a BaseException since 3.8, not an Exception subclass, so it
            # still needs its own arm for the ordinary "we cancelled a task
            # that was actually still running" case.
            with contextlib.suppress(asyncio.CancelledError, Exception):
                await task
        finally:
            websocket.app.state.events.unsubscribe(q)
