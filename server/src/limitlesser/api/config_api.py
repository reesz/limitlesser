"""Pipeline config registry API, engine catalog, health."""

import json

from fastapi import APIRouter, Depends, HTTPException, Request
from pydantic import ValidationError

from limitlesser.api.auth import UserCtx, config_for_user, current_user
from limitlesser.config import PipelineConfig, merge_user_steps

router = APIRouter(prefix="/v1")


@router.get("/config")
async def get_config(request: Request, user: UserCtx = Depends(current_user)):
    return (await config_for_user(request, user)).model_dump()


@router.put("/config")
async def put_config(request: Request, user: UserCtx = Depends(current_user)):
    body = await request.json()
    try:
        cfg = PipelineConfig.model_validate(body)
    except ValidationError as e:
        raise HTTPException(422, e.errors()) from e
    if user.all_access:
        request.app.state.config.put(cfg)
        request.app.state.queue.llm.cfg = cfg.llm
        return cfg.model_dump()
    await request.app.state.db.set_user_fields(
        user.user_id, steps_json=json.dumps(cfg.steps.model_dump())
    )
    return merge_user_steps(
        request.app.state.config.get(), json.dumps(cfg.steps.model_dump())
    ).model_dump()


@router.get("/engines")
async def engines(request: Request, user: UserCtx = Depends(current_user)):
    cfg = request.app.state.config.get()
    llm_health = await request.app.state.queue.llm.health(
        sorted({cfg.steps.polish.model, cfg.steps.summarize.model})
    )
    return {
        "live": ["on_device", "mac_stream", "mac_batch"],
        "asr": ["parakeet_mlx", "mlx_whisper"],
        "diarization": ["senko", "pyannote"],
        "asr_models": [
            "mlx-community/parakeet-tdt-0.6b-v3",
            "mlx-community/whisper-large-v3-turbo",
        ],
        "llm": llm_health.model_dump(),
    }


@router.get("/health")
async def health(request: Request):
    cfg = request.app.state.config.get()
    llm_health = await request.app.state.queue.llm.health(
        sorted({cfg.steps.polish.model, cfg.steps.summarize.model})
    )
    return {
        "ok": True,
        "llm": llm_health.model_dump(),
        "data_dir": str(request.app.state.settings.data_dir),
    }
