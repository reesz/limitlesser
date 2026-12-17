"""Dev/test ingest: register an audio file as a finished session, phone-free."""

import shutil
import tempfile
from pathlib import Path
from typing import Annotated

from fastapi import APIRouter, Depends, Form, HTTPException, Request, UploadFile

from limitlesser.api.auth import UserCtx, current_user
from limitlesser.audio import AudioError
from limitlesser.output_language import OutputLanguage

router = APIRouter(prefix="/v1")


@router.post("/ingest")
async def ingest(
    request: Request,
    file: UploadFile,
    language_hint: str = Form("de"),
    output_language: Annotated[OutputLanguage | None, Form()] = None,
    simulate_live: bool = Form(False),
    live_engine: str = Form("mac_batch"),
    user_id: int | None = Form(None),
    user: UserCtx = Depends(current_user),
):
    if user.all_access:
        if user_id is not None:
            if await request.app.state.db.get_user(user_id) is None:
                raise HTTPException(422, f"user {user_id} not found")
            owner = user_id
        else:
            # No explicit override from an admin-context (localhost) caller:
            # land on the admin user once one exists, so the recording isn't
            # invisible to everyone but admin after the first user claims.
            # Before any admin exists it stays NULL-owned (legacy pool,
            # claimed by the first user like all other legacy rows).
            admin = await request.app.state.db.get_admin_user()
            owner = admin["id"] if admin else None
    else:
        owner = user.user_id
    suffix = Path(file.filename or "audio.bin").suffix or ".bin"
    with tempfile.NamedTemporaryFile(suffix=suffix, delete=False) as tmp:
        shutil.copyfileobj(file.file, tmp)
        tmp_path = Path(tmp.name)
    try:
        rec_id = await request.app.state.pipeline.ingest(
            tmp_path,
            language_hint=language_hint,
            simulate_live=simulate_live,
            live_engine=live_engine,
            title=f"Ingest {file.filename}" if file.filename else None,
            user_id=owner,
            output_language=output_language,
        )
    except AudioError as e:
        raise HTTPException(422, f"uploaded audio is not decodable: {e}") from e
    finally:
        tmp_path.unlink(missing_ok=True)
    return {"recording_id": rec_id}
