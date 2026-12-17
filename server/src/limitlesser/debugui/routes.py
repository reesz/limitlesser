"""Debug web UI: dashboard, recording browser, comparison, config, logs."""

import json
from pathlib import Path

import yaml
from fastapi import APIRouter, Form, HTTPException, Request
from fastapi.responses import (
    HTMLResponse,
    JSONResponse,
    PlainTextResponse,
    RedirectResponse,
    Response,
)
from fastapi.templating import Jinja2Templates
from pydantic import ValidationError

from limitlesser.config import PipelineConfig

TEMPLATES = Jinja2Templates(directory=str(Path(__file__).parent / "templates"))

router = APIRouter(prefix="/debug", default_response_class=HTMLResponse)


async def _jobs_context(request: Request) -> dict:
    jobs = await request.app.state.db.list_jobs(limit=50)
    rows = []
    for j in jobs:
        etas = await request.app.state.queue.eta(j.recording_id)
        eta = etas.get(j.stage)
        rows.append(
            {
                "id": j.id,
                "recording_id": j.recording_id,
                "stage": j.stage,
                "state": j.state,
                "attempts": j.attempts,
                "error": j.error,
                "blocked_reason": j.blocked_reason,
                "eta": f"{eta:.0f} s" if eta else None,
            }
        )
    return {"jobs": rows}


async def _user_names(db) -> dict[int, str | None]:
    """id -> display_name (None when unset); the caller picks the fallback."""
    return {u["id"]: u["display_name"] or None for u in await db.list_users()}


async def _recordings_context(request: Request) -> dict:
    rows = await request.app.state.db.list_recordings(all_users=True)
    names = await _user_names(request.app.state.db)
    out = []
    for r in rows:
        jobs = await request.app.state.db.jobs_for_recording(r.id)
        out.append(
            {
                "id": r.id,
                "title": r.title,
                "status": r.status,
                "duration_s": r.duration_s,
                "live_engine": r.live_engine,
                "jobs_done": sum(1 for j in jobs if j.state == "done"),
                "jobs_total": len(jobs),
                "blocked": any(j.state == "blocked" for j in jobs),
                "failed": any(j.state == "failed" for j in jobs),
                "owner": (names.get(r.user_id) or f"User {r.user_id}")
                if r.user_id is not None
                else "—",
            }
        )
    return {"recordings": out}


@router.get("/recordings.json")
async def recordings_json(request: Request):
    """All recordings with their owner, for the menu bar app's list.
    Callers are localhost-guarded like every /debug surface."""
    db = request.app.state.db
    names = await _user_names(db)
    rows = await db.list_recordings(all_users=True)
    return JSONResponse(
        {
            "recordings": [
                {
                    "id": r.id,
                    "title": r.title,
                    "created_at": r.created_at,
                    "status": r.status,
                    "duration_s": r.duration_s,
                    "user_id": r.user_id,
                    "user_name": names.get(r.user_id) if r.user_id is not None else None,
                }
                for r in rows
            ]
        }
    )


@router.get("")
async def dashboard(request: Request):
    cfg = request.app.state.config.get()
    llm = await request.app.state.queue.llm.health(
        sorted({cfg.steps.polish.model, cfg.steps.summarize.model})
    )
    ctx = {
        "llm": llm,
        "data_dir": str(request.app.state.settings.data_dir),
        **await _jobs_context(request),
        **await _recordings_context(request),
    }
    return TEMPLATES.TemplateResponse(request, "dashboard.html", ctx)


@router.get("/partial/jobs")
async def partial_jobs(request: Request):
    return TEMPLATES.TemplateResponse(request, "_jobs.html", await _jobs_context(request))


@router.get("/partial/recordings")
async def partial_recordings(request: Request):
    return TEMPLATES.TemplateResponse(
        request, "_recordings.html", await _recordings_context(request)
    )


@router.post("/jobs/{job_id}/retry")
async def retry_job(request: Request, job_id: int):
    await request.app.state.queue.retry_job(job_id)
    return TEMPLATES.TemplateResponse(request, "_jobs.html", await _jobs_context(request))


@router.post("/jobs/{job_id}/cancel")
async def cancel_job(request: Request, job_id: int):
    await request.app.state.queue.cancel_job(job_id)
    return TEMPLATES.TemplateResponse(request, "_jobs.html", await _jobs_context(request))


@router.get("/recordings/{rec_id}")
async def recording_page(request: Request, rec_id: str):
    rec = await request.app.state.db.get_recording(rec_id)
    if rec is None:
        raise HTTPException(404)
    paths = request.app.state.pipeline.paths(rec_id)
    jobs = await request.app.state.db.jobs_for_recording(rec_id)
    etas = await request.app.state.queue.eta(rec_id)
    stages = [
        {
            "stage": j.stage,
            "state": j.state,
            "eta_s": etas.get(j.stage),
            "error": j.error,
            "blocked_reason": j.blocked_reason,
        }
        for j in jobs
    ]
    artifacts = []
    if paths.base.exists():
        for f in sorted(paths.base.rglob("*")):
            if f.is_file() and not f.name.startswith("."):
                artifacts.append(
                    {"rel": str(f.relative_to(paths.base)), "size": f"{f.stat().st_size:,} B"}
                )
    return TEMPLATES.TemplateResponse(
        request, "recording.html", {"rec": rec, "stages": stages, "artifacts": artifacts}
    )


@router.get("/recordings/{rec_id}/timeline")
async def timeline_page(request: Request, rec_id: str):
    """The recording as the app shows it: chapters plus the paragraph
    transcript with resolved speaker names and edits applied."""
    try:
        tl = await request.app.state.pipeline.timeline(rec_id)
    except KeyError:
        raise HTTPException(404) from None
    speaker_names = {s["label"]: s["name"] for s in tl["speakers"] if s.get("name")}
    paragraphs = [
        {
            "t0": seg.get("t0"),
            "speaker": speaker_names.get(seg.get("speaker"), seg.get("speaker") or ""),
            "text": seg.get("text", ""),
        }
        for seg in tl["merged_segments"]
    ]
    return TEMPLATES.TemplateResponse(
        request,
        "timeline.html",
        {
            "rec": tl["recording"],
            "topics": tl["topics"],
            "paragraphs": paragraphs,
            "overview": tl.get("overview"),
        },
    )


@router.post("/recordings/{rec_id}/rerun/{stage}")
async def rerun_stage(request: Request, rec_id: str, stage: str, model: str = Form("")):
    params = {"model": model} if model.strip() else None
    await request.app.state.queue.enqueue(rec_id, stage, params)
    return Response(status_code=204)


@router.get("/recordings/{rec_id}/artifact/{rel:path}")
async def artifact_page(request: Request, rec_id: str, rel: str, raw: int = 0):
    paths = request.app.state.pipeline.paths(rec_id)
    target = (paths.base / rel).resolve()
    if not str(target).startswith(str(paths.base.resolve())) or not target.is_file():
        raise HTTPException(404)
    if raw:
        media = "application/octet-stream"
        if target.suffix in (".json", ".jsonl"):
            media = "application/json" if target.suffix == ".json" else "application/jsonl"
            return PlainTextResponse(target.read_text(), media_type=media)
        return Response(target.read_bytes(), media_type=media)

    ctx: dict = {"rel": rel, "segments": None, "topics": None, "pretty": None, "has_speaker": False}
    if target.suffix == ".jsonl":
        segs = [json.loads(line) for line in target.read_text().splitlines() if line.strip()]
        ctx["segments"] = segs
    elif target.suffix == ".json":
        data = json.loads(target.read_text())
        if isinstance(data, dict) and "topics" in data:
            ctx["topics"] = data["topics"]
        elif isinstance(data, dict) and "segments" in data:
            segs = data["segments"]
            ctx["segments"] = segs
            ctx["has_speaker"] = bool(segs and "speaker" in segs[0])
        else:
            ctx["pretty"] = json.dumps(data, indent=2, ensure_ascii=False)
    else:
        ctx["pretty"] = f"(binary file, {target.stat().st_size:,} bytes — use raw)"
    return TEMPLATES.TemplateResponse(request, "artifact.html", ctx)


@router.get("/recordings/{rec_id}/compare")
async def compare_page(request: Request, rec_id: str, stage: str = "final"):
    paths = request.app.state.pipeline.paths(rec_id)
    globs = {
        "live": ("live", "*.jsonl"),
        "polish": ("polish", "*.jsonl"),
        "final": ("final", "*.json"),
        "summary_preliminary": ("summary", "preliminary.*.json"),
        "summary_final": ("summary", "final.*.json"),
    }
    if stage not in globs:
        raise HTTPException(422, f"stage must be one of {sorted(globs)}")
    subdir, pattern = globs[stage]
    variants = []
    for f in sorted((paths.base / subdir).glob(pattern)):
        provenance = ""
        if f.suffix == ".jsonl":
            segs = [json.loads(line) for line in f.read_text().splitlines() if line.strip()]
            text = "\n".join(f"[{s['t0']:.0f}s] {s['text']}" for s in segs)
        else:
            data = json.loads(f.read_text())
            prov = data.get("provenance", {})
            provenance = " · ".join(
                f"{k}={v}"
                for k, v in prov.items()
                if v and k in ("engine", "model", "rtf", "wall_s")
            )
            if "topics" in data:
                text = "\n\n".join(
                    f"■ {t['title']} — {t['one_liner']}\n"
                    + "\n".join(f"  · {c['title']}: {c['summary']}" for c in t["chapters"])
                    for t in data["topics"]
                )
            else:
                text = "\n".join(
                    f"[{s['t0']:.0f}s] {s.get('speaker', '')} {s['text']}".strip()
                    for s in data.get("segments", [])
                )
        variants.append({"name": f.name, "text": text, "provenance": provenance})
    return TEMPLATES.TemplateResponse(
        request, "compare.html", {"rec_id": rec_id, "stage": stage, "variants": variants}
    )


@router.get("/config")
async def config_page(request: Request):
    cfg = request.app.state.config.get()
    return TEMPLATES.TemplateResponse(
        request,
        "config.html",
        {
            "yaml_text": yaml.safe_dump(cfg.model_dump(), sort_keys=False),
            "error": None,
            "saved": False,
        },
    )


@router.post("/config")
async def config_save(request: Request, yaml_text: str = Form(...)):
    try:
        cfg = PipelineConfig.model_validate(yaml.safe_load(yaml_text) or {})
    except (yaml.YAMLError, ValidationError) as e:
        return TEMPLATES.TemplateResponse(
            request,
            "config.html",
            {"yaml_text": yaml_text, "error": str(e)[:2000], "saved": False},
            status_code=422,
        )
    request.app.state.config.put(cfg)
    request.app.state.queue.llm.cfg = cfg.llm
    return TEMPLATES.TemplateResponse(
        request,
        "config.html",
        {
            "yaml_text": yaml.safe_dump(cfg.model_dump(), sort_keys=False),
            "error": None,
            "saved": True,
        },
    )


@router.get("/users.json")
async def users_json(request: Request):
    return JSONResponse({"users": await request.app.state.db.list_users()})


async def _stats_payload(db) -> dict:
    """Aggregate counts for the menu bar app. Callers guard localhost access."""
    cache: dict[str, object] = {}

    async def job_json(j) -> dict:
        if j.recording_id not in cache:
            cache[j.recording_id] = await db.get_recording(j.recording_id)
        rec = cache[j.recording_id]
        return {
            "id": j.id,
            "recording_id": j.recording_id,
            "recording_title": rec.title if rec and rec.title else j.recording_id,
            "stage": j.stage,
            "started_at": j.started_at,
        }

    counts = await db.job_state_counts()
    return {
        "users": len(await db.list_users()),
        "recordings": await db.count_recordings(),
        "jobs": {
            "running": [await job_json(j) for j in await db.list_jobs(state="running")],
            "queued": [await job_json(j) for j in await db.list_jobs(state="pending")],
            "blocked": counts.get("blocked", 0),
            "failed": counts.get("failed", 0),
        },
    }


@router.get("/stats.json")
async def stats_json(request: Request):
    return JSONResponse(await _stats_payload(request.app.state.db))


@router.get("/users")
async def users_page(request: Request):
    users = await request.app.state.db.list_users()
    return TEMPLATES.TemplateResponse(request, "users.html", {"users": users})


@router.post("/recordings/{rec_id}/owner")
async def reassign_recording_owner(request: Request, rec_id: str, user_id: int = Form()):
    """Hand one recording to another user (the menu bar's fix for a wrong
    ingest attribution). Voice links and samples of the previous owner are
    stripped and a relabel re-identifies under the new owner."""
    from limitlesser import speakers as speaker_registry
    from limitlesser.api.recordings import _propagator

    db = request.app.state.db
    if await db.get_recording(rec_id) is None:
        raise HTTPException(404, f"recording {rec_id} not found")
    if await db.get_user(user_id) is None:
        raise HTTPException(404, f"user {user_id} not found")
    await request.app.state.queue.quiesce_stage(rec_id, "relabel")
    cfg = await request.app.state.queue.config_for_recording(rec_id)
    await speaker_registry.move_recording(
        db, rec_id, user_id, propagate=_propagator(request, cfg.steps.diarization.engine)
    )
    request.app.state.events.publish({"type": "speakers", "recording_id": rec_id})
    return JSONResponse({"recording_id": rec_id, "user_id": user_id})


@router.post("/users/delete_empty")
async def delete_empty_users(request: Request):
    """Drop every user that never became anyone: zero recordings and the
    display name still at its default. Admins are always kept."""
    db = request.app.state.db
    deleted: list[int] = []
    for user in await db.list_users():
        if user["recordings"] == 0 and not user["display_name"] and not user["is_admin"]:
            await db.delete_user(user["id"])
            deleted.append(user["id"])
    return JSONResponse({"deleted": deleted})


@router.post("/users/{user_id}/rename")
async def rename_user(request: Request, user_id: int, name: str = Form()):
    name = name.strip()
    if not name:
        raise HTTPException(422, "name must not be empty")
    db = request.app.state.db
    if await db.get_user(user_id) is None:
        raise HTTPException(404, f"user {user_id} not found")
    await db.set_user_fields(user_id, display_name=name)
    return JSONResponse({"user_id": user_id, "display_name": name})


@router.post("/users/{user_id}/delete")
async def delete_user(request: Request, user_id: int):
    db = request.app.state.db
    user = await db.get_user(user_id)
    if user is None:
        raise HTTPException(404, f"user {user_id} not found")
    owned = next((u["recordings"] for u in await db.list_users() if u["id"] == user_id), 0)
    if owned:
        raise HTTPException(
            409, f"user {user_id} still owns {owned} recordings — reassign or delete them first"
        )
    await db.delete_user(user_id)
    return JSONResponse({"deleted": user_id})


@router.post("/users/reassign")
async def users_reassign(request: Request, from_user_id: int = Form(), to_user_id: int = Form()):
    from limitlesser.db import SpeakerCollisionError

    try:
        await request.app.state.db.reassign_user_data(from_user_id, to_user_id)
    except ValueError as e:
        raise HTTPException(404, str(e)) from e
    except SpeakerCollisionError as e:
        raise HTTPException(409, str(e)) from e
    return RedirectResponse("/debug/users", status_code=303)


def _tail(path: Path, lines: int, grep: str) -> str:
    if not path.exists():
        return "(no log file yet)"
    content = path.read_text(errors="replace").splitlines()
    if grep:
        content = [line for line in content if grep.lower() in line.lower()]
    return "\n".join(content[-lines:])


@router.get("/logs")
async def logs_page(request: Request, lines: int = 200, grep: str = ""):
    log_file = request.app.state.settings.data_dir / "logs" / "server.log"
    return TEMPLATES.TemplateResponse(
        request,
        "logs.html",
        {"content": _tail(log_file, lines, grep), "lines": lines, "grep": grep},
    )


@router.get("/partial/logs")
async def partial_logs(request: Request, lines: int = 200, grep: str = ""):
    log_file = request.app.state.settings.data_dir / "logs" / "server.log"
    return HTMLResponse(f"<pre>{_tail(log_file, lines, grep)}</pre>")


@router.get("/recordings/{rec_id}/tree")
async def recording_tree(request: Request, rec_id: str):
    """Server-rendered tree SVG — the prompt-iteration loop needs no app."""
    pipeline = request.app.state.pipeline
    tree = pipeline._load_tree(pipeline.paths(rec_id))  # noqa: SLF001 — debug-only view
    if tree is None:
        raise HTTPException(404, "no tree artifact yet")
    nodes = {n["id"]: n for n in tree["nodes"]}
    children: dict[str, list[str]] = {}
    for e in tree["edges"]:
        if e["kind"] == "branch":
            children.setdefault(e["src"], []).append(e["dst"])
    # simple spine layout: DFS order down the page, depth = cross axis
    depth = {"tn-root": 0}
    order: list[str] = []

    def walk(nid: str) -> None:
        order.append(nid)
        for c in children.get(nid, []):
            depth[c] = depth[nid] + 1
            walk(c)

    walk("tn-root")
    for nid in nodes:  # orphans (malformed edges) still render
        if nid not in depth:
            depth[nid] = 1
            order.append(nid)
    pos = {nid: (40 + depth[nid] * 180, 40 + i * 56) for i, nid in enumerate(order)}
    return TEMPLATES.TemplateResponse(
        request,
        "tree.html",
        {
            "rec_id": rec_id,
            "tree": tree,
            "nodes": nodes,
            "pos": pos,
            "height": 80 + len(order) * 56,
        },
    )
