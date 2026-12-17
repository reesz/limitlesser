"""Bearer account-key auth: user resolution + localhost server-admin context."""

import hashlib
from dataclasses import dataclass

from fastapi import HTTPException, Request, WebSocket

LOCAL_HOSTS = frozenset({"127.0.0.1", "::1"})


@dataclass
class UserCtx:
    user_id: int | None  # None = server-admin context (localhost, no key)
    is_admin: bool
    display_name: str = ""

    @property
    def all_access(self) -> bool:
        return self.user_id is None


def hash_key(token: str) -> str:
    return hashlib.sha256(token.encode()).hexdigest()


def _bearer(headers) -> str | None:
    auth = headers.get("authorization") or ""
    if not auth.lower().startswith("bearer "):
        return None
    token = auth[7:].strip()
    if token.startswith("llk_") and len(token) >= 20:
        return token
    return None


def is_local(client) -> bool:
    return client is None or client.host in LOCAL_HOSTS


async def _resolve(app, headers, client) -> UserCtx | None:
    token = _bearer(headers)
    if token:
        row = await app.state.db.get_or_create_user(hash_key(token))
        return UserCtx(
            user_id=row["id"],
            is_admin=bool(row["is_admin"]),
            display_name=row["display_name"],
        )
    if is_local(client):
        return UserCtx(user_id=None, is_admin=True)
    return None


async def current_user(request: Request) -> UserCtx:
    ctx = await _resolve(request.app, request.headers, request.client)
    if ctx is None:
        raise HTTPException(401, "account key required")
    return ctx


async def ws_user(websocket: WebSocket) -> UserCtx | None:
    return await _resolve(websocket.app, websocket.headers, websocket.client)


async def config_for_user(request: Request, user: UserCtx):
    """Server-global llm block + this user's steps overlay. For handlers that
    resolve config from the calling user rather than a single recording's
    owner (e.g. search has no one recording to look up); admin/all-access
    context isn't a user row, so it always gets the unmodified global
    config."""
    from limitlesser.config import merge_user_steps

    base = request.app.state.config.get()
    if user.all_access:
        return base
    row = await request.app.state.db.get_user(user.user_id)
    return merge_user_steps(base, row["steps_json"] if row else None)
