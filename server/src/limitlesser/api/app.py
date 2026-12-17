"""FastAPI application factory: wires db, queue, pipeline, engines, surfaces."""

import asyncio
import contextlib
import logging
from contextlib import asynccontextmanager

from fastapi import FastAPI

from limitlesser.config import (
    Settings,
    load_pipeline_config,
    save_pipeline_config,
)
from limitlesser.db import Database
from limitlesser.engines.llm import LlmClient
from limitlesser.live_activity import LiveActivityService
from limitlesser.logging_setup import setup_logging
from limitlesser.pipeline import Pipeline, build_handlers
from limitlesser.queue import JobQueue

log = logging.getLogger(__name__)


class ConfigHolder:
    def __init__(self, path):
        self.path = path
        self.value = load_pipeline_config(path)

    def get(self):
        return self.value

    def put(self, cfg) -> None:
        self.value = cfg
        save_pipeline_config(cfg, self.path)


class EventHub:
    """Fan-out of queue/job events to any number of WebSocket subscribers."""

    def __init__(self):
        self._subs: list[asyncio.Queue] = []

    def subscribe(self) -> asyncio.Queue:
        q: asyncio.Queue = asyncio.Queue(maxsize=1000)
        self._subs.append(q)
        return q

    def unsubscribe(self, q: asyncio.Queue) -> None:
        with contextlib.suppress(ValueError):
            self._subs.remove(q)

    def publish(self, event: dict) -> None:
        for q in list(self._subs):
            try:
                q.put_nowait(event)
            except asyncio.QueueFull:
                with contextlib.suppress(asyncio.QueueEmpty):
                    q.get_nowait()  # drop oldest
                with contextlib.suppress(asyncio.QueueFull):
                    q.put_nowait(event)


def create_app(settings: Settings | None = None) -> FastAPI:
    settings = settings or Settings()

    from limitlesser.mcp.server import StateRef, build_mcp

    state_ref = StateRef()
    mcp_app = build_mcp(state_ref).http_app(path="/")

    @asynccontextmanager
    async def lifespan(app: FastAPI):
        settings.data_dir.mkdir(parents=True, exist_ok=True)
        setup_logging(settings.data_dir)
        db = await Database.open(settings.data_dir / "limitlesser.db")
        config = ConfigHolder(settings.data_dir / "pipeline.yaml")
        events = EventHub()
        queue = JobQueue(
            db,
            build_handlers(),
            settings.data_dir,
            config.get,
            on_event=events.publish,
        )
        queue.llm = LlmClient(config.get().llm)
        pipeline = Pipeline(db, queue, settings)
        await pipeline.backfill_edit_anchors()

        app.state.settings = settings
        app.state.db = db
        app.state.config = config
        app.state.events = events
        app.state.queue = queue
        app.state.pipeline = pipeline
        app.state.audio_upload_locks = {}
        activities = LiveActivityService(db, pipeline, settings)
        app.state.live_activities = activities
        activities.start()

        state_ref.db = db
        state_ref.queue = queue
        state_ref.pipeline = pipeline
        state_ref.settings = settings
        state_ref.config = config

        bonjour = None
        if settings.bonjour:
            from limitlesser.bonjour import BonjourAdvertiser

            bonjour = BonjourAdvertiser(settings.port)
            bonjour.start()

        await queue.start()
        log.info("limitlesser server up — data dir %s", settings.data_dir)
        try:
            # The MCP sub-app's lifespan must run inside ours, or its session
            # manager task group never starts (documented mounting footgun).
            async with mcp_app.lifespan(mcp_app):
                yield
        finally:
            if bonjour:
                bonjour.stop()
            await activities.close()
            await queue.stop()
            await queue.llm.aclose()
            await db.close()

    app = FastAPI(title="Limitlesser", lifespan=lifespan)

    from fastapi.responses import JSONResponse

    from limitlesser.api.auth import is_local

    @app.middleware("http")
    async def _admin_surfaces_localhost_only(request, call_next):
        if request.url.path.startswith(("/debug", "/mcp")) and not is_local(request.client):
            return JSONResponse({"detail": "admin surface is localhost-only"}, status_code=403)
        return await call_next(request)

    from pathlib import Path

    from fastapi.staticfiles import StaticFiles

    from limitlesser.api.config_api import router as config_router
    from limitlesser.api.ingest import router as ingest_router
    from limitlesser.api.recordings import router as recordings_router
    from limitlesser.api.session_ws import router as ws_router
    from limitlesser.debugui.routes import router as debug_router

    app.include_router(recordings_router)
    app.include_router(config_router)
    app.include_router(ingest_router)
    app.include_router(ws_router)
    app.include_router(debug_router)
    app.mount("/mcp", mcp_app)
    app.mount(
        "/debug/static",
        StaticFiles(directory=Path(__file__).parent.parent / "debugui" / "static"),
        name="debug-static",
    )
    return app


def app() -> FastAPI:  # uvicorn factory entrypoint
    return create_app()
