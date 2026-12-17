"""Recording CRUD, audio upload, artifacts, timeline, edits."""

import asyncio
import json
import os
import re
import tempfile
import uuid
import zipfile
from datetime import datetime
from pathlib import Path
from typing import Literal

from fastapi import APIRouter, Depends, HTTPException, Request
from fastapi.responses import PlainTextResponse
from pydantic import BaseModel, Field, field_validator

from limitlesser.api.auth import UserCtx, config_for_user, current_user
from limitlesser.audio import AudioError, is_mp4_container, normalize_to_m4a
from limitlesser.highlights import (
    HighlightConflict,
    HighlightNotFound,
    HighlightStore,
    validate_client_highlight_id,
)
from limitlesser.models import LiveSegment
from limitlesser.output_language import OutputLanguage
from limitlesser.paths import append_jsonl, slugify
from limitlesser.pipeline import RecordingIdentityConflict

router = APIRouter(prefix="/v1")

ARTIFACT_STAGES = {
    "meta",
    "timings",
    "live",
    "polish",
    "final",
    "diarization",
    "merged",
    "summary_preliminary",
    "summary_final",
}


class StartRecording(BaseModel):
    client_recording_id: str | None = None
    recorded_at: str | None = None
    language_hint: str | None = None
    output_language: OutputLanguage | None = None
    live_engine: str = "on_device"
    device: str | None = None
    title: str = ""

    @field_validator("client_recording_id")
    @classmethod
    def validate_client_recording_id(cls, value: str | None) -> str | None:
        if value is None:
            return None
        if re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}", value) is None:
            raise ValueError("client_recording_id must be a path-safe identifier")
        return value

    @field_validator("recorded_at")
    @classmethod
    def validate_recorded_at(cls, value: str | None) -> str | None:
        if value is None:
            return None
        try:
            parsed = datetime.fromisoformat(value)
        except ValueError as error:
            raise ValueError("recorded_at must be an ISO 8601 timestamp") from error
        if parsed.tzinfo is None or parsed.utcoffset() is None:
            raise ValueError("recorded_at must include a UTC offset")
        return value


class EditIn(BaseModel):
    target_type: str
    target_id: str
    field: str
    value: str


class MeUpdate(BaseModel):
    display_name: str | None = None


async def _recording_or_404(request: Request, rec_id: str, user: UserCtx):
    rec = await request.app.state.db.get_recording(rec_id)
    if rec is None or (not user.all_access and rec.user_id != user.user_id):
        raise HTTPException(404, f"recording {rec_id} not found")
    return rec


async def _to_thread_before_releasing_upload_lock(function, *args):
    """Finish a started worker before cancellation can release its upload lock."""
    worker = asyncio.create_task(asyncio.to_thread(function, *args))
    try:
        return await asyncio.shield(worker)
    except asyncio.CancelledError as cancellation:
        while not worker.done():
            try:
                await asyncio.shield(worker)
            except asyncio.CancelledError:
                continue
            except BaseException:
                break
        if not worker.cancelled():
            worker.exception()
        raise cancellation


def _owns_folder(folder: dict | None, user: UserCtx) -> bool:
    return folder is not None and (user.all_access or folder["user_id"] == user.user_id)


def _owns_speaker(speaker: dict | None, user: UserCtx) -> bool:
    return speaker is not None and (user.all_access or speaker["user_id"] == user.user_id)


def _segment_span(merged_path, segment_id: str) -> tuple[float, float] | None:
    if not merged_path.exists():
        return None
    for seg in json.loads(merged_path.read_text())["segments"]:
        if seg["id"] == segment_id:
            return float(seg["t0"]), float(seg["t1"])
    return None


def _propagator(request: Request, engine: str):
    """A registry change re-identifies the owner's other recordings: queue a
    cheap relabel job for each one that still has an automatically decided
    voice (speakers.propagate_for_owner)."""
    from limitlesser import speakers as speaker_registry

    async def run(owner: int | None) -> list[str]:
        queue = request.app.state.queue

        async def enqueue(rec_id: str, stage: str) -> None:
            await queue.enqueue(rec_id, stage, {})

        return await speaker_registry.propagate_for_owner(
            request.app.state.db,
            owner,
            paths_for=request.app.state.pipeline.paths,
            engine=engine,
            enqueue=enqueue,
        )

    return run


async def _stage_status(request: Request, rec_id: str) -> list[dict]:
    jobs = await request.app.state.db.jobs_for_recording(rec_id)
    etas = await request.app.state.queue.eta(rec_id)
    return [
        {
            "stage": j.stage,
            "state": j.state,
            "eta_s": etas.get(j.stage),
            "error": j.error,
            "blocked_reason": j.blocked_reason,
        }
        for j in jobs
    ]


@router.get("/me")
async def me(request: Request, user: UserCtx = Depends(current_user)):
    return {
        "id": user.user_id,
        "display_name": user.display_name,
        "is_admin": user.is_admin,
    }


@router.patch("/me")
async def update_me(request: Request, body: MeUpdate, user: UserCtx = Depends(current_user)):
    if user.all_access:
        raise HTTPException(400, "server-admin context has no profile")
    if body.display_name is not None:
        await request.app.state.db.set_user_fields(
            user.user_id, display_name=body.display_name.strip()[:80]
        )
    row = await request.app.state.db.get_user(user.user_id)
    return {"id": row["id"], "display_name": row["display_name"], "is_admin": bool(row["is_admin"])}


@router.post("/recordings")
async def start_recording(
    request: Request, body: StartRecording, user: UserCtx = Depends(current_user)
):
    try:
        meta = await request.app.state.pipeline.start_recording(
            language_hint=body.language_hint,
            live_engine=body.live_engine,
            device=body.device,
            title=body.title,
            user_id=user.user_id,
            client_recording_id=body.client_recording_id,
            recorded_at=body.recorded_at,
            output_language=body.output_language,
        )
    except RecordingIdentityConflict as error:
        raise HTTPException(409, "recording identifier unavailable") from error
    return meta.model_dump()


@router.get("/recordings")
async def list_recordings(
    request: Request,
    status: str | None = None,
    since: str | None = None,
    speaker_id: str | None = None,
    user: UserCtx = Depends(current_user),
):
    rows = await request.app.state.db.list_recordings(
        status=status, since=since, user_id=user.user_id, all_users=user.all_access
    )
    by_recording = await request.app.state.db.speakers_by_recording(
        user_id=user.user_id, all_users=user.all_access
    )
    folders_by_id = {
        f["id"]: f
        for f in await request.app.state.db.list_folders(
            user_id=user.user_id, all_users=user.all_access
        )
    }
    out = []
    for r in rows:
        speakers = by_recording.get(r.id, [])
        if speaker_id and all(s["speaker_id"] != speaker_id for s in speakers):
            continue
        jobs = await request.app.state.db.jobs_for_recording(r.id)
        out.append(
            {
                "id": r.id,
                "title": r.title,
                "created_at": r.created_at,
                "status": r.status,
                "duration_s": r.duration_s,
                "language_hint": r.language_hint,
                "output_language": r.output_language,
                "live_engine": r.live_engine,
                "jobs_done": sum(1 for j in jobs if j.state == "done"),
                "jobs_total": len(jobs),
                "blocked": any(j.state == "blocked" for j in jobs),
                "failed": any(j.state == "failed" for j in jobs),
                "speakers": speakers,
                "folder_id": r.folder_id,
                "folder": (folders_by_id.get(r.folder_id) or {}).get("name"),
                "folder_icon": (folders_by_id.get(r.folder_id) or {}).get("icon"),
            }
        )
    return {"recordings": out}


class FolderIn(BaseModel):
    name: str
    # SF Symbol shown for this folder throughout the app.
    icon: str | None = None


class FolderUpdate(BaseModel):
    name: str | None = None
    icon: str | None = None


def _clean_icon(icon: str | None) -> str | None:
    if icon is None:
        return None
    icon = icon.strip()
    if not icon or len(icon) > 64:
        raise HTTPException(422, "icon must be a short SF Symbol name")
    return icon


@router.get("/folders")
async def list_folders(request: Request, user: UserCtx = Depends(current_user)):
    return {
        "folders": await request.app.state.db.list_folders(
            user_id=user.user_id, all_users=user.all_access
        )
    }


@router.post("/folders")
async def create_folder(request: Request, body: FolderIn, user: UserCtx = Depends(current_user)):
    name = body.name.strip()
    if not name:
        raise HTTPException(422, "name must not be empty")
    folder_id = f"fo-{uuid.uuid4().hex[:8]}"
    icon = _clean_icon(body.icon) or "folder"
    await request.app.state.db.create_folder(folder_id, name, icon, user_id=user.user_id)
    request.app.state.events.publish({"type": "folders"})
    return {"id": folder_id, "name": name, "icon": icon}


@router.put("/folders/{folder_id}")
async def update_folder(
    request: Request, folder_id: str, body: FolderUpdate, user: UserCtx = Depends(current_user)
):
    folder = await request.app.state.db.get_folder(folder_id)
    if not _owns_folder(folder, user):
        raise HTTPException(404, f"folder {folder_id} not found")
    if body.name is not None:
        name = body.name.strip()
        if not name:
            raise HTTPException(422, "name must not be empty")
        await request.app.state.db.rename_folder(folder_id, name)
    if body.icon is not None:
        await request.app.state.db.set_folder_icon(folder_id, _clean_icon(body.icon))
    request.app.state.events.publish({"type": "folders"})
    return await request.app.state.db.get_folder(folder_id)


@router.delete("/folders/{folder_id}")
async def delete_folder(request: Request, folder_id: str, user: UserCtx = Depends(current_user)):
    folder = await request.app.state.db.get_folder(folder_id)
    if not _owns_folder(folder, user):
        raise HTTPException(404, f"folder {folder_id} not found")
    await request.app.state.db.delete_folder(folder_id)
    request.app.state.events.publish({"type": "folders"})
    return {"deleted": folder_id}


@router.get("/speakers")
async def list_speakers(request: Request, user: UserCtx = Depends(current_user)):
    speakers = await request.app.state.db.list_speakers(
        user_id=user.user_id, all_users=user.all_access
    )
    return {"speakers": speakers}


class SpeakerUpdate(BaseModel):
    name: str | None = None
    # Label color used across the app, "#RRGGBB"; null keeps the automatic one.
    color: str | None = None


@router.put("/speakers/{speaker_id}")
async def update_speaker(
    request: Request, speaker_id: str, body: SpeakerUpdate, user: UserCtx = Depends(current_user)
):
    db = request.app.state.db
    speaker = await db.get_speaker(speaker_id)
    if not _owns_speaker(speaker, user):
        raise HTTPException(404, f"speaker {speaker_id} not found")

    target_id = speaker_id
    merged = False
    if body.name is not None:
        name = body.name.strip()
        if not name:
            raise HTTPException(422, "name must not be empty")
        # Renaming onto an existing name means "same person" — merge, don't
        # create two indistinguishable registry entries.
        existing = await db.find_speaker_by_name(name, speaker["user_id"])
        if existing and existing["id"] != speaker_id:
            await db.merge_speakers(speaker_id, existing["id"])
            target_id, merged = existing["id"], True
        else:
            await db.rename_speaker(speaker_id, name)
    if body.color is not None:
        import re

        if not re.fullmatch(r"#[0-9a-fA-F]{6}", body.color):
            raise HTTPException(422, "color must be #RRGGBB")
        await db.set_speaker_color(target_id, body.color)

    request.app.state.events.publish({"type": "speakers"})
    speaker = await db.get_speaker(target_id)
    return {**speaker, "merged": merged}


@router.delete("/speakers/{speaker_id}")
async def delete_speaker(request: Request, speaker_id: str, user: UserCtx = Depends(current_user)):
    speaker = await request.app.state.db.get_speaker(speaker_id)
    if not _owns_speaker(speaker, user):
        raise HTTPException(404, f"speaker {speaker_id} not found")
    await request.app.state.db.delete_speaker(speaker_id)
    engine = request.app.state.config.get().steps.diarization.engine
    await _propagator(request, engine)(speaker["user_id"])
    request.app.state.events.publish({"type": "speakers"})
    return {"deleted": speaker_id}


@router.get("/recordings/{rec_id}/speakers")
async def recording_speakers(request: Request, rec_id: str, user: UserCtx = Depends(current_user)):
    await _recording_or_404(request, rec_id, user)
    return {"speakers": await request.app.state.db.recording_speakers(rec_id)}


class HighlightIn(BaseModel):
    t: float
    client_highlight_id: str | None = None

    @field_validator("client_highlight_id")
    @classmethod
    def validate_client_id(cls, value: str | None) -> str | None:
        if value is None:
            return None
        try:
            return validate_client_highlight_id(value)
        except ValueError as error:
            raise ValueError(str(error)) from error


class HighlightUpdateIn(BaseModel):
    expected_t: float
    t: float


def _highlight_store(request: Request, rec_id: str) -> HighlightStore:
    paths = request.app.state.pipeline.paths(rec_id)
    return HighlightStore(paths.highlights, paths.highlights_lock)


async def _run_highlight_mutation(request: Request, rec_id: str, function, *args, **kwargs):
    worker = asyncio.create_task(asyncio.to_thread(function, *args, **kwargs))
    try:
        result = await asyncio.shield(worker)
    except asyncio.CancelledError as cancellation:
        while not worker.done():
            try:
                await asyncio.shield(worker)
            except asyncio.CancelledError:
                continue
            except BaseException:
                break
        if not worker.cancelled() and worker.exception() is None:
            result = worker.result()
            if result.mutated:
                request.app.state.events.publish({"type": "highlight", "recording_id": rec_id})
        elif not worker.cancelled():
            worker.exception()
        raise cancellation
    if result.mutated:
        request.app.state.events.publish({"type": "highlight", "recording_id": rec_id})
    return result


def _validate_imported_highlight_path_id(highlight_id: str) -> None:
    try:
        validate_client_highlight_id(highlight_id)
    except ValueError as error:
        raise HTTPException(422, str(error)) from error


@router.post("/recordings/{rec_id}/highlights")
async def add_highlight(
    request: Request, rec_id: str, body: HighlightIn, user: UserCtx = Depends(current_user)
):
    """A moment the user marked while recording (or replaying) — stored as a
    timestamp; chapters/lines covering it are resolved dynamically, so marks
    survive chapter regeneration."""
    await _recording_or_404(request, rec_id, user)
    if body.t < 0:
        raise HTTPException(422, "t must be >= 0")
    try:
        result = await _run_highlight_mutation(
            request,
            rec_id,
            _highlight_store(request, rec_id).create,
            body.t,
            client_highlight_id=body.client_highlight_id,
        )
    except HighlightConflict as error:
        raise HTTPException(409, "client highlight timestamp conflict") from error
    return result.row


@router.delete("/recordings/{rec_id}/highlights/{highlight_id}")
async def delete_highlight(
    request: Request, rec_id: str, highlight_id: str, user: UserCtx = Depends(current_user)
):
    await _recording_or_404(request, rec_id, user)
    if not highlight_id.startswith("hl-"):
        _validate_imported_highlight_path_id(highlight_id)
    try:
        await _run_highlight_mutation(
            request, rec_id, _highlight_store(request, rec_id).delete, highlight_id
        )
    except HighlightNotFound as error:
        raise HTTPException(404, f"highlight {highlight_id} not found") from error
    return {"deleted": highlight_id}


@router.put("/recordings/{rec_id}/highlights/{client_highlight_id}")
async def update_highlight(
    request: Request,
    rec_id: str,
    client_highlight_id: str,
    body: HighlightUpdateIn,
    user: UserCtx = Depends(current_user),
):
    await _recording_or_404(request, rec_id, user)
    _validate_imported_highlight_path_id(client_highlight_id)
    if body.expected_t < 0 or body.t < 0:
        raise HTTPException(422, "highlight times must be >= 0")
    try:
        result = await _run_highlight_mutation(
            request,
            rec_id,
            _highlight_store(request, rec_id).update,
            client_highlight_id,
            expected_t=body.expected_t,
            t=body.t,
        )
    except HighlightConflict as error:
        raise HTTPException(409, "client highlight timestamp conflict") from error
    except HighlightNotFound as error:
        raise HTTPException(404, f"highlight {client_highlight_id} not found") from error
    return result.row


@router.get("/recordings/{rec_id}")
async def get_recording(request: Request, rec_id: str, user: UserCtx = Depends(current_user)):
    rec = await _recording_or_404(request, rec_id, user)
    folder = await request.app.state.db.get_folder(rec.folder_id) if rec.folder_id else None
    return {
        "id": rec.id,
        "title": rec.title,
        "created_at": rec.created_at,
        "status": rec.status,
        "duration_s": rec.duration_s,
        "language_hint": rec.language_hint,
        "output_language": rec.output_language,
        "live_engine": rec.live_engine,
        "folder_id": rec.folder_id,
        "folder": folder["name"] if folder else None,
        "folder_icon": folder["icon"] if folder else None,
        "stages": await _stage_status(request, rec_id),
    }


@router.get("/recordings/{rec_id}/timeline")
async def timeline(request: Request, rec_id: str, user: UserCtx = Depends(current_user)):
    await _recording_or_404(request, rec_id, user)
    return await request.app.state.pipeline.timeline(rec_id)


@router.put("/recordings/{rec_id}/audio")
async def upload_audio(
    request: Request, rec_id: str, offset: int = 0, user: UserCtx = Depends(current_user)
):
    await _recording_or_404(request, rec_id, user)
    lock = request.app.state.audio_upload_locks.setdefault(rec_id, asyncio.Lock())
    async with lock:
        paths = request.app.state.pipeline.paths(rec_id)
        media_type = request.headers.get("content-type", "").partition(";")[0].strip().lower()
        upload_path = paths.audio_ogg if media_type == "audio/ogg" else paths.audio_m4a
        upload_path.parent.mkdir(parents=True, exist_ok=True)

        current = upload_path.stat().st_size if upload_path.exists() else 0
        if offset > current:
            # Seeking past EOF would zero-fill the gap — silently corrupt audio.
            raise HTTPException(416, f"upload offset {offset} beyond current size {current}")

        mode = "r+b" if upload_path.exists() else "wb"
        with upload_path.open(mode) as f:
            f.seek(offset)
            async for chunk in request.stream():
                f.write(chunk)
            f.truncate()
            total = f.tell()

        if request.headers.get("X-Upload-Complete", "").lower() == "true":
            try:
                if upload_path == paths.audio_ogg:
                    await _to_thread_before_releasing_upload_lock(
                        normalize_to_m4a, paths.audio_ogg, paths.audio_m4a
                    )
                elif not is_mp4_container(paths.audio_m4a):
                    # Foreign bytes (mp3/wav/…) in the m4a slot play as silence
                    # on the device — normalize them, or refuse loudly below.
                    await _to_thread_before_releasing_upload_lock(
                        normalize_to_m4a, paths.audio_m4a, paths.audio_m4a
                    )
            except AudioError as e:
                raise HTTPException(422, f"uploaded audio is not decodable: {e}") from e
            await request.app.state.pipeline.audio_uploaded(rec_id)
        return {"received": total}


@router.post("/recordings/{rec_id}/live")
async def upload_live_transcript(
    request: Request, rec_id: str, user: UserCtx = Depends(current_user)
):
    """Offline-recorded live transcript upload (jsonl body, one segment per line)."""
    await _recording_or_404(request, rec_id, user)
    body = (await request.body()).decode()
    paths = request.app.state.pipeline.paths(rec_id)
    count = 0
    for line in body.splitlines():
        if not line.strip():
            continue
        try:
            seg = LiveSegment.model_validate(json.loads(line))
        except (json.JSONDecodeError, ValueError) as e:
            raise HTTPException(422, f"invalid live segment line: {e}") from e
        engine_file = slugify(seg.engine.split(":")[0])
        append_jsonl(paths.live(engine_file), seg.model_dump())
        count += 1
    if count:
        await request.app.state.pipeline.live_finalized(rec_id)
    return {"stored": count}


@router.post("/recordings/{rec_id}/finish")
async def finish_recording(request: Request, rec_id: str, user: UserCtx = Depends(current_user)):
    await _recording_or_404(request, rec_id, user)
    await request.app.state.pipeline.finish_recording(rec_id)
    rec = await request.app.state.db.get_recording(rec_id)
    return {"id": rec_id, "status": rec.status}


@router.get("/recordings/{rec_id}/audio")
async def stream_audio(request: Request, rec_id: str, user: UserCtx = Depends(current_user)):
    """Playback stream of the original recording. FileResponse honors HTTP
    Range requests, so multi-hour files are scrubbed/streamed, never fully
    downloaded by the app."""
    await _recording_or_404(request, rec_id, user)
    path = request.app.state.pipeline.paths(rec_id).audio_m4a
    if not path.exists():
        raise HTTPException(404, "no audio uploaded yet")
    from fastapi.responses import FileResponse

    return FileResponse(path, media_type="audio/mp4", filename="recording.m4a")


def _zip_directory(source: Path, target: Path, arc_root: str) -> None:
    with zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED) as zf:
        for path in sorted(source.rglob("*")):
            if path.is_file():
                zf.write(path, f"{arc_root}/{path.relative_to(source)}")


@router.get("/recordings/{rec_id}/export.zip")
async def export_zip(request: Request, rec_id: str, user: UserCtx = Depends(current_user)):
    """Everything the pipeline stored for one recording, as a single zip
    (the app's developer export). Built in a temp file, deleted after send."""
    await _recording_or_404(request, rec_id, user)
    base = request.app.state.pipeline.paths(rec_id).base
    fd, tmp_path = tempfile.mkstemp(prefix=f"export-{rec_id}-", suffix=".zip")
    os.close(fd)
    await asyncio.to_thread(_zip_directory, base, Path(tmp_path), rec_id)
    from fastapi.responses import FileResponse
    from starlette.background import BackgroundTask

    return FileResponse(
        tmp_path,
        media_type="application/zip",
        filename=f"{rec_id}.zip",
        background=BackgroundTask(os.unlink, tmp_path),
    )


@router.get("/recordings/{rec_id}/artifacts/{stage}")
async def artifact(
    request: Request, rec_id: str, stage: str, user: UserCtx = Depends(current_user)
):
    await _recording_or_404(request, rec_id, user)
    if stage not in ARTIFACT_STAGES:
        raise HTTPException(422, f"unknown stage {stage}; one of {sorted(ARTIFACT_STAGES)}")
    paths = request.app.state.pipeline.paths(rec_id)

    if stage in ("live", "polish"):
        files = sorted((paths.base / stage).glob("*.jsonl"))
        if not files:
            raise HTTPException(404, f"no {stage} artifacts yet")
        return PlainTextResponse(
            "\n".join(f.read_text().strip() for f in files), media_type="application/jsonl"
        )

    path_map = {"meta": paths.meta, "timings": paths.timings, "merged": paths.merged}
    if stage in path_map:
        path = path_map[stage]
    else:
        subdir, prefix = {
            "final": ("final", ""),
            "diarization": ("diarization", ""),
            "summary_preliminary": ("summary", "preliminary."),
            "summary_final": ("summary", "final."),
        }[stage]
        candidates = sorted((paths.base / subdir).glob(f"{prefix}*.json"))
        if not candidates:
            raise HTTPException(404, f"no {stage} artifact yet")
        path = candidates[0]
    if not path.exists():
        raise HTTPException(404, f"no {stage} artifact yet")
    return json.loads(path.read_text())


@router.post("/recordings/{rec_id}/edits")
async def add_edit(
    request: Request, rec_id: str, body: EditIn, user: UserCtx = Depends(current_user)
):
    await _recording_or_404(request, rec_id, user)
    edit_id = f"ed-{uuid.uuid4().hex[:8]}"
    ts = datetime.now().isoformat(timespec="seconds")
    paths = request.app.state.pipeline.paths(rec_id)
    # Paragraph edits are anchored by the paragraph's start time so they
    # survive a regenerated merge (ids are positional).
    span = _segment_span(paths.merged, body.target_id) if body.target_type == "segment" else None
    anchor_t0 = span[0] if span else None
    await request.app.state.db.add_edit(
        edit_id, rec_id, ts, body.target_type, body.target_id, body.field, body.value, anchor_t0
    )
    append_jsonl(
        paths.edits, {"id": edit_id, "ts": ts, **body.model_dump(), "anchor_t0": anchor_t0}
    )

    if body.target_type == "segment" and body.field == "speaker" and span is not None:
        from limitlesser import speakers as speaker_registry

        cfg = await request.app.state.queue.config_for_recording(rec_id)
        engine = cfg.steps.diarization.engine
        # A voice that lost its last paragraph disappears; one that got a
        # paragraph back returns. This runs BEFORE the sample below queues a
        # relabel: the worker shares this event loop, so a relabel started
        # mid-request would otherwise see the voice still open and link it
        # before it is hidden.
        segments = (await request.app.state.pipeline.timeline(rec_id))["merged_segments"]
        counts: dict[str, int] = {}
        for seg in segments:
            counts[seg["speaker"]] = counts.get(seg["speaker"], 0) + 1
        await speaker_registry.settle_empty_voices(
            request.app.state.db, rec_id, counts, propagate=_propagator(request, engine)
        )
        # Handing a paragraph to a person is the cleanest voice sample there
        # is: the windows inside that span become a confirmed sample of that
        # speaker, and the owner's recordings are re-identified (this one
        # included, which can split the speaker out of a merged cluster).
        if body.value == "noise":
            # Silence / not a speaker: the paragraph keeps its place, its
            # windows stop counting as anyone's voice.
            await speaker_registry.mark_span_noise(
                request.app.state.db, rec_id, span, noise=True, paths=paths, engine=engine
            )
        else:
            await speaker_registry.learn_from_span(
                request.app.state.db,
                rec_id,
                body.value,
                span,
                segment_id=body.target_id,
                paths=paths,
                engine=engine,
                cfg=cfg.steps.diarization,
                propagate=_propagator(request, engine),
            )
        request.app.state.events.publish({"type": "speakers", "recording_id": rec_id})

    # Naming a detected voice enrolls it in the recurring-speaker registry;
    # field=speaker_id relinks the voice to an existing registry speaker;
    # field=reject records "not this person". All of them re-identify the
    # owner's other recordings (relabel jobs).
    if body.target_type == "speaker" and body.field in (
        "name",
        "speaker_id",
        "new_name",
        "reject",
        "noise",
        "noise_kept",
    ):
        from limitlesser import speakers as speaker_registry

        cfg = await request.app.state.queue.config_for_recording(rec_id)
        propagate = _propagator(request, cfg.steps.diarization.engine)
        try:
            if body.field == "noise":
                await speaker_registry.set_voice_noise(
                    request.app.state.db,
                    rec_id,
                    body.target_id,
                    body.value == "1",
                    propagate=propagate,
                )
            elif body.field == "noise_kept":
                await request.app.state.db.set_noise_kept(rec_id, body.target_id, body.value == "1")
            elif body.field == "reject":
                await speaker_registry.reject(
                    request.app.state.db,
                    rec_id,
                    body.target_id,
                    body.value,
                    cfg=cfg.steps.diarization,
                    propagate=propagate,
                )
            else:
                await speaker_registry.assign(
                    request.app.state.db,
                    rec_id,
                    body.target_id,
                    name=body.value if body.field in ("name", "new_name") else None,
                    speaker_id=body.value if body.field == "speaker_id" else None,
                    force_new=body.field == "new_name",
                    cfg=cfg.steps.diarization,
                    propagate=propagate,
                )
        except ValueError as e:
            raise HTTPException(422, str(e)) from e
        except KeyError as e:
            raise HTTPException(404, f"speaker {e.args[0]} not found") from e
        request.app.state.events.publish({"type": "speakers", "recording_id": rec_id})

    # Folder assignment: one folder per recording; empty value = no folder.
    if body.target_type == "recording" and body.field == "folder":
        folder_id = body.value.strip() or None
        if folder_id and not _owns_folder(await request.app.state.db.get_folder(folder_id), user):
            raise HTTPException(404, f"folder {folder_id} not found")
        await request.app.state.db.set_recording_fields(rec_id, folder_id=folder_id)
        request.app.state.events.publish({"type": "folders", "recording_id": rec_id})

    # A user-chosen recording title becomes authoritative: reflect it in the
    # library row and stop auto-title passes from overwriting it.
    if body.target_type == "recording" and body.field == "title":
        await request.app.state.db.set_recording_fields(rec_id, title=body.value)
        if paths.meta.exists():
            meta = json.loads(paths.meta.read_text())
            meta["title"] = body.value
            meta["title_source"] = "user"
            from limitlesser.paths import atomic_write_json

            atomic_write_json(paths.meta, meta)

    # Overview/key-point edits change what semantic search should match on: a
    # non-force overview job reuses the artifact and only re-embeds (no LLM).
    if body.target_type in ("overview", "key_point"):
        await request.app.state.queue.enqueue(rec_id, "overview", {})

    request.app.state.events.publish({"type": "edit", "recording_id": rec_id, "edit_id": edit_id})
    return {"id": edit_id, "ts": ts, **body.model_dump(), "anchor_t0": anchor_t0}


def _snippet(text: str, needle: str, radius: int = 44) -> str:
    idx = text.lower().find(needle)
    start = max(0, idx - radius)
    end = min(len(text), idx + len(needle) + radius)
    prefix = "…" if start > 0 else ""
    suffix = "…" if end < len(text) else ""
    return f"{prefix}{text[start:end].strip()}{suffix}"


@router.get("/search")
async def search(request: Request, q: str, limit: int = 20, user: UserCtx = Depends(current_user)):
    """Grouped live search: one result per recording, with matched chapters
    (deduped) and their matching transcript segments nested underneath."""
    needle = q.strip().lower()
    if len(needle) < 2:
        return {"results": []}

    results: list[dict] = []
    for rec in await request.app.state.db.list_recordings(
        limit=500, user_id=user.user_id, all_users=user.all_access
    ):
        if len(results) >= limit:
            break
        paths = request.app.state.pipeline.paths(rec.id)
        title_match = needle in rec.title.lower()

        # Flatten the best summary into chapter spans (topics count as entries
        # when their own title/one-liner matches).
        chapter_spans: list[dict] = []
        entries: dict[str, dict] = {}

        def entry_for(
            cid: str,
            title: str,
            t0: float,
            t1: float,
            _entries: dict = entries,  # bind loop-local dict per iteration (B023)
        ) -> dict:
            if cid not in _entries:
                _entries[cid] = {
                    "id": cid,
                    "title": title,
                    "t0": t0,
                    "t1": t1,
                    "matched": False,
                    "snippet": None,
                    "segments": [],
                }
            return _entries[cid]

        for kind in ("final", "preliminary"):
            files = sorted((paths.base / "summary").glob(f"{kind}.*.json"))
            if not files:
                continue
            data = json.loads(files[0].read_text())
            for topic in data["topics"]:
                topic_text = f"{topic['title']} {topic['one_liner']}"
                if needle in topic_text.lower():
                    e = entry_for(topic["id"], topic["title"], topic["t0"], topic["t1"])
                    e["matched"] = True
                    e["snippet"] = _snippet(topic["one_liner"] or topic["title"], needle)
                for chapter in topic["chapters"]:
                    chapter_spans.append(chapter)
                    if needle in chapter["title"].lower() or needle in chapter["summary"].lower():
                        e = entry_for(chapter["id"], chapter["title"], chapter["t0"], chapter["t1"])
                        e["matched"] = True
                        source = (
                            chapter["summary"]
                            if needle in chapter["summary"].lower()
                            else chapter["title"]
                        )
                        e["snippet"] = _snippet(source, needle)
            break

        # Transcript hits, nested under the chapter they fall into.
        segments: list[dict] = []
        if paths.merged.exists():
            segments = json.loads(paths.merged.read_text())["segments"]
        else:
            from limitlesser.paths import read_jsonl

            for f in sorted((paths.base / "live").glob("*.jsonl")):
                segments.extend(o for o in read_jsonl(f) if o.get("final"))

        seg_hits = 0
        for seg in segments:
            if seg_hits >= 6:
                break
            if needle not in seg["text"].lower():
                continue
            seg_hits += 1
            hit = {
                "id": seg["id"],
                "t0": seg["t0"],
                "speaker": seg.get("speaker"),
                "snippet": _snippet(seg["text"], needle),
            }
            host = None
            for chapter in chapter_spans:
                if chapter["t0"] <= seg["t0"]:
                    host = chapter
                else:
                    break
            if host is not None:
                entry_for(host["id"], host["title"], host["t0"], host["t1"])["segments"].append(hit)
            else:
                bucket = entry_for("transcript", "Transcript", 0.0, rec.duration_s or 0.0)
                bucket["segments"].append(hit)

        if not (title_match or entries):
            continue

        # A topic and its chapter often share a title — collapse same-titled
        # entries whose spans overlap (smallest span wins, hits merged), while
        # keeping genuinely distinct chapters that merely repeat a title.
        deduped: list[dict] = []
        for e in sorted(entries.values(), key=lambda e: e["t1"] - e["t0"]):
            twin = next(
                (
                    d
                    for d in deduped
                    if d["title"].casefold() == e["title"].casefold()
                    and d["t0"] < e["t1"]
                    and e["t0"] < d["t1"]
                ),
                None,
            )
            if twin is not None:
                twin["segments"].extend(e["segments"])
                twin["matched"] = twin["matched"] or e["matched"]
                twin["snippet"] = twin["snippet"] or e["snippet"]
            else:
                deduped.append(e)
        for e in deduped:
            e["segments"].sort(key=lambda s: s["t0"])

        results.append(
            {
                "recording": {
                    "id": rec.id,
                    "title": rec.title,
                    "created_at": rec.created_at,
                    "status": rec.status,
                    "duration_s": rec.duration_s,
                },
                "title_match": title_match,
                "chapters": sorted(deduped, key=lambda e: e["t0"]),
            }
        )

    results.extend(await _semantic_matches(request, needle, results, user))
    return {"results": results}


async def _semantic_matches(
    request: Request, needle: str, text_results: list[dict], user: UserCtx
) -> list[dict]:
    """Second search pass: embed the query and rank recording overviews by
    cosine similarity, so related wording finds conversations that share no
    literal words with the query. Failures degrade to text-only results."""
    cfg = (await config_for_user(request, user)).steps.overview
    if not cfg.enabled:
        return []
    try:
        query_vector = await request.app.state.queue.llm.embed(
            cfg.embed_model, cfg.embed_query_prefix + needle
        )
    except Exception:
        return []  # embed model missing/backend down — text results still stand

    from limitlesser.speakers import cosine

    similarities: list[tuple[float, str]] = []
    for row in await request.app.state.db.all_recording_embeddings(
        cfg.embed_model, user_id=user.user_id, all_users=user.all_access
    ):
        similarities.append((cosine(query_vector, json.loads(row["vector"])), row["recording_id"]))
    if not similarities:
        return []

    # Short queries score low in absolute terms even for the right recording,
    # so besides the absolute floor accept scores that clearly dominate the
    # library-wide median ("everything else is noise, this one sticks out").
    values = sorted(s for s, _ in similarities)
    median = values[len(values) // 2]
    seen = {g["recording"]["id"] for g in text_results}
    scored = [
        (similarity, rec_id)
        for similarity, rec_id in similarities
        if rec_id not in seen
        and similarity >= 0.2
        and (similarity >= cfg.min_similarity or similarity >= 2.0 * median)
    ]
    scored.sort(reverse=True)

    groups = []
    for similarity, rec_id in scored[:5]:
        rec = await request.app.state.db.get_recording(rec_id)
        if rec is None:
            continue
        paths = request.app.state.pipeline.paths(rec_id)
        snippet = ""
        candidates = sorted((paths.base / "summary").glob("overview.*.json"))
        if candidates:
            snippet = json.loads(candidates[-1].read_text()).get("summary", "")[:180]
        groups.append(
            {
                "recording": {
                    "id": rec.id,
                    "title": rec.title,
                    "created_at": rec.created_at,
                    "status": rec.status,
                    "duration_s": rec.duration_s,
                },
                "title_match": False,
                "semantic": True,
                "score": round(similarity, 3),
                "snippet": snippet,
                "chapters": [],
            }
        )
    return groups


@router.post("/recordings/{rec_id}/title/generate")
async def generate_title(request: Request, rec_id: str, user: UserCtx = Depends(current_user)):
    """Suggest a fresh title from the best available transcript/summary.
    Nothing is persisted — saving the suggestion is the user's decision."""
    rec = await _recording_or_404(request, rec_id, user)
    paths = request.app.state.pipeline.paths(rec_id)

    digest = ""
    for kind in ("final", "preliminary"):
        candidates = sorted((paths.base / "summary").glob(f"{kind}.*.json"))
        if candidates:
            data = json.loads(candidates[0].read_text())
            digest = "\n".join(f"{t['title']}: {t['one_liner']}" for t in data["topics"])
            break
    if not digest and paths.merged.exists():
        merged = json.loads(paths.merged.read_text())
        digest = " ".join(s["text"] for s in merged["segments"])[:4000]
    if not digest:
        raise HTTPException(409, "no transcript or summary available yet")

    from limitlesser.engines.llm import LlmOutputError, ModelMissingError
    from limitlesser.stages.title import SCHEMA, system_prompt

    cfg = (await request.app.state.queue.config_for_recording(rec_id)).steps.title
    try:
        out = await request.app.state.queue.llm.chat_json(
            cfg.model,
            system_prompt(rec.output_language),
            f"Transcript:\n{digest[:4000]}",
            SCHEMA,
            num_ctx=8192,
            temperature=0.7,  # a bit of variety — the user asked for a new suggestion
        )
    except (ModelMissingError, LlmOutputError) as e:
        raise HTTPException(503, f"title generation unavailable: {e}") from e
    title = str(out.get("title", "")).strip().strip('"').rstrip(".")[:80]
    if not title:
        raise HTTPException(503, "model returned an empty title")
    return {"title": title}


GENERATION_STAGES = ("summarize_prelim", "summarize_final", "overview", "tree_prelim", "tree_final")


class RegenerateBody(BaseModel):
    tree_only: bool = False
    # When set, persisted onto the recording before regenerating — "redo all
    # generated content in my current app language" in one call.
    output_language: OutputLanguage | None = None


@router.post("/recordings/{rec_id}/retry")
async def retry_processing(request: Request, rec_id: str, user: UserCtx = Depends(current_user)):
    """Retry failed processing stages without rebuilding completed work."""
    await _recording_or_404(request, rec_id, user)
    stages = []
    for job in await request.app.state.db.jobs_for_recording(rec_id):
        if job.state == "failed":
            await request.app.state.queue.enqueue(rec_id, job.stage, job.params)
            stages.append(job.stage)
    return {"stages": stages}


@router.post("/recordings/{rec_id}/regenerate")
async def regenerate_summaries(
    request: Request,
    rec_id: str,
    body: RegenerateBody | None = None,
    user: UserCtx = Depends(current_user),
):
    """Rebuild chapters/topics/tree (and title) from the current transcript
    including any user text corrections. tree_only re-derives just the tree."""
    await _recording_or_404(request, rec_id, user)
    paths = request.app.state.pipeline.paths(rec_id)

    if body and body.output_language is not None:
        await request.app.state.db.set_recording_fields(
            rec_id, output_language=body.output_language
        )

    if body and body.tree_only:
        if paths.merged.exists() and sorted((paths.base / "summary").glob("final.*.json")):
            stages = ["tree_final"]
        elif sorted((paths.base / "summary").glob("preliminary.*.json")):
            stages = ["tree_prelim"]
        else:
            raise HTTPException(409, "no summary to build a tree from yet")
    elif paths.merged.exists():
        # The overview (and its search embedding) and the tree go stale with
        # the chapters.
        stages = ["summarize_final", "overview", "tree_final"]
    else:
        stages = ["summarize_prelim", "tree_prelim"]

    # force: regenerate even where a stage would normally keep an existing
    # artifact (overview) / skip a fresh translation (summarize refresh).
    # The tree stages rebuild unconditionally and ignore it.
    for stage in stages:
        await request.app.state.queue.enqueue(rec_id, stage, {"force": True})
    return {"stages": stages}


@router.post("/recordings/{rec_id}/regenerate/cancel")
async def cancel_regeneration(request: Request, rec_id: str, user: UserCtx = Depends(current_user)):
    """Stop an in-flight regeneration: abort the running generation stage and
    drop queued ones. Aborted/queued stages keep their previous artifacts
    (stages publish in one final sync step); stages that already finished
    keep their new content. Only user-triggered jobs (params.force) are
    touched — the initial pipeline's stages must never be cancellable, or a
    recording could be stranded mid-processing."""
    await _recording_or_404(request, rec_id, user)
    queue = request.app.state.queue
    db = request.app.state.db
    cancelled: list[str] = []
    for job in await db.jobs_for_recording(rec_id):
        if job.stage not in GENERATION_STAGES or not job.params.get("force"):
            continue
        if job.state == "running":
            if await queue.abort_job(job.id):
                cancelled.append(job.stage)
                await db.delete_job(job.id)
        elif job.state in ("pending", "blocked"):
            cancelled.append(job.stage)
            await db.delete_job(job.id)
    return {"cancelled": cancelled}


@router.delete("/recordings/{rec_id}")
async def delete_recording(request: Request, rec_id: str, user: UserCtx = Depends(current_user)):
    await _recording_or_404(request, rec_id, user)
    await request.app.state.pipeline.delete_recording(rec_id)
    return {"deleted": rec_id}


class LiveActivityRegistration(BaseModel):
    activity_id: str = Field(min_length=1, max_length=128, pattern=r"^[A-Za-z0-9-]+$")
    token: str = Field(min_length=32, max_length=1024, pattern=r"^[a-fA-F0-9]+$")
    environment: Literal["sandbox", "production"]


@router.post("/recordings/{rec_id}/live-activity")
async def register_live_activity(
    request: Request,
    rec_id: str,
    body: LiveActivityRegistration,
    user: UserCtx = Depends(current_user),
):
    await _recording_or_404(request, rec_id, user)
    service = request.app.state.live_activities
    await service.register(rec_id, **body.model_dump())
    return {"push_enabled": service.configured}
