"""LLM access for polish/summarize stages — Ollama (native API) or LM Studio.

Ollama uses its native /api/chat rather than the OpenAI shim because only the
native API reliably honors num_ctx per request (the 2048-token default would
silently truncate long transcripts) and enforces JSON schemas via `format`.
"""

import json
import re

import httpx
from pydantic import BaseModel

from limitlesser.config import LlmConfig

THINK_RE = re.compile(r"<think>.*?</think>", re.DOTALL)


class ModelMissingError(Exception):
    def __init__(self, model: str, backend: str):
        super().__init__(f"model '{model}' not available on {backend}")
        self.model = model
        self.backend = backend


class LlmOutputError(Exception):
    """The model produced unusable output (e.g. truncated/degenerate JSON)."""


class LlmHealth(BaseModel):
    ok: bool
    backend: str
    available_models: list[str] = []
    missing_models: list[str] = []
    error: str | None = None


def _strip_think(text: str) -> str:
    return THINK_RE.sub("", text).strip()


class LlmClient:
    def __init__(self, cfg: LlmConfig, transport: httpx.AsyncBaseTransport | None = None):
        self.cfg = cfg
        # Generous read timeout: a long summary window on a contended GPU can
        # take many minutes; the job queue's retry ceiling is the real guard.
        self._client = httpx.AsyncClient(
            transport=transport, timeout=httpx.Timeout(10.0, read=1800.0, write=60.0)
        )

    async def aclose(self) -> None:
        await self._client.aclose()

    # -- public -------------------------------------------------------------

    async def chat_text(
        self, model: str, system: str, user: str, num_ctx: int, temperature: float = 0.1
    ) -> str:
        return await self._chat(model, system, user, None, num_ctx, temperature)

    async def chat_json(
        self,
        model: str,
        system: str,
        user: str,
        schema: dict,
        num_ctx: int,
        temperature: float = 0.1,
        max_output_tokens: int | None = None,
    ) -> dict:
        raw = await self._chat(
            model,
            system,
            user,
            schema,
            num_ctx,
            temperature,
            max_output_tokens=max_output_tokens,
        )
        try:
            return json.loads(_strip_think(raw))
        except json.JSONDecodeError as e:
            raise LlmOutputError(
                f"model returned invalid JSON ({e}; {len(raw)} chars — likely a "
                "truncated runaway generation)"
            ) from e

    async def list_models(self) -> list[str]:
        if self.cfg.backend == "ollama":
            r = await self._client.get(f"{self.cfg.ollama_url}/api/tags")
            r.raise_for_status()
            return [m["name"] for m in r.json().get("models", [])]
        r = await self._client.get(f"{self.cfg.lmstudio_url}/models")
        r.raise_for_status()
        return [m["id"] for m in r.json().get("data", [])]

    async def health(self, required_models: list[str]) -> LlmHealth:
        try:
            available = await self.list_models()
        except Exception as e:  # noqa: BLE001 — any transport failure means "backend down"
            return LlmHealth(ok=False, backend=self.cfg.backend, error=f"{type(e).__name__}: {e}")
        missing = [m for m in required_models if m not in available]
        return LlmHealth(
            ok=not missing,
            backend=self.cfg.backend,
            available_models=available,
            missing_models=missing,
        )

    async def embed(self, model: str, text: str) -> list[float]:
        """Text → embedding vector (semantic search over recording overviews)."""
        if self.cfg.backend == "ollama":
            r = await self._client.post(
                f"{self.cfg.ollama_url}/api/embed", json={"model": model, "input": text}
            )
            if r.status_code == 404:
                raise ModelMissingError(model, "ollama")
            r.raise_for_status()
            return r.json()["embeddings"][0]

        r = await self._client.post(
            f"{self.cfg.lmstudio_url}/embeddings", json={"model": model, "input": text}
        )
        if r.status_code == 404:
            raise ModelMissingError(model, "lmstudio")
        r.raise_for_status()
        return r.json()["data"][0]["embedding"]

    # -- internals ----------------------------------------------------------

    async def _chat(
        self,
        model: str,
        system: str,
        user: str,
        schema: dict | None,
        num_ctx: int,
        temperature: float,
        max_output_tokens: int | None = None,
    ) -> str:
        messages = [
            {"role": "system", "content": system},
            {"role": "user", "content": user},
        ]
        if self.cfg.backend == "ollama":
            payload: dict = {
                "model": model,
                "messages": messages,
                "stream": False,
                # num_predict bounds runaway generations (schema-constrained
                # repetition loops otherwise run until the context fills).
                "options": {
                    "num_ctx": num_ctx,
                    "temperature": temperature,
                    "num_predict": max_output_tokens or 4096,
                },
            }
            if schema is not None:
                payload["format"] = schema
            r = await self._client.post(f"{self.cfg.ollama_url}/api/chat", json=payload)
            if r.status_code == 404:
                raise ModelMissingError(model, "ollama")
            r.raise_for_status()
            return r.json()["message"]["content"]

        payload = {"model": model, "messages": messages, "temperature": temperature}
        if max_output_tokens is not None:
            payload["max_tokens"] = max_output_tokens
        if schema is not None:
            payload["response_format"] = {
                "type": "json_schema",
                "json_schema": {"name": "output", "strict": True, "schema": schema},
            }
        r = await self._client.post(f"{self.cfg.lmstudio_url}/chat/completions", json=payload)
        if r.status_code == 404:
            raise ModelMissingError(model, "lmstudio")
        r.raise_for_status()
        return r.json()["choices"][0]["message"]["content"]
