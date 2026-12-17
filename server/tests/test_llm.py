import json

import httpx
import pytest

from limitlesser.config import DEFAULT_LLM_MODEL, LlmConfig
from limitlesser.engines.llm import LlmClient, ModelMissingError

SCHEMA = {
    "type": "object",
    "properties": {"answer": {"type": "string"}},
    "required": ["answer"],
}


def ollama_cfg() -> LlmConfig:
    return LlmConfig(backend="ollama", ollama_url="http://testserver")


def lmstudio_cfg() -> LlmConfig:
    return LlmConfig(backend="lmstudio", lmstudio_url="http://testserver/v1")


async def test_ollama_chat_json_passes_num_ctx_and_schema() -> None:
    captured = {}

    def handler(request: httpx.Request) -> httpx.Response:
        captured.update(json.loads(request.content))
        captured["url"] = str(request.url)
        return httpx.Response(200, json={"message": {"content": '{"answer": "ok"}'}})

    client = LlmClient(ollama_cfg(), transport=httpx.MockTransport(handler))
    out = await client.chat_json("m", "sys", "usr", SCHEMA, num_ctx=65536, temperature=0.0)
    assert out == {"answer": "ok"}
    assert captured["url"].endswith("/api/chat")
    assert captured["options"] == {"num_ctx": 65536, "temperature": 0.0, "num_predict": 4096}
    assert captured["format"] == SCHEMA
    assert captured["stream"] is False


async def test_ollama_chat_json_honors_custom_output_budget() -> None:
    captured = {}

    def handler(request: httpx.Request) -> httpx.Response:
        captured.update(json.loads(request.content))
        return httpx.Response(200, json={"message": {"content": '{"answer": "ok"}'}})

    client = LlmClient(ollama_cfg(), transport=httpx.MockTransport(handler))
    out = await client.chat_json(
        "m",
        "sys",
        "usr",
        SCHEMA,
        num_ctx=32768,
        max_output_tokens=12288,
    )

    assert out == {"answer": "ok"}
    assert captured["options"]["num_predict"] == 12288


async def test_ollama_strips_think_blocks() -> None:
    def handler(request: httpx.Request) -> httpx.Response:
        return httpx.Response(
            200,
            json={"message": {"content": '<think>hmm reasoning</think>{"answer": "clean"}'}},
        )

    client = LlmClient(ollama_cfg(), transport=httpx.MockTransport(handler))
    out = await client.chat_json("m", "s", "u", SCHEMA, num_ctx=1024)
    assert out == {"answer": "clean"}


async def test_ollama_missing_model_raises() -> None:
    def handler(request: httpx.Request) -> httpx.Response:
        return httpx.Response(404, json={"error": "model 'x' not found"})

    client = LlmClient(ollama_cfg(), transport=httpx.MockTransport(handler))
    with pytest.raises(ModelMissingError):
        await client.chat_text("x", "s", "u", num_ctx=1024)


async def test_lmstudio_response_format() -> None:
    captured = {}

    def handler(request: httpx.Request) -> httpx.Response:
        captured.update(json.loads(request.content))
        captured["url"] = str(request.url)
        return httpx.Response(200, json={"choices": [{"message": {"content": '{"answer": "lm"}'}}]})

    client = LlmClient(lmstudio_cfg(), transport=httpx.MockTransport(handler))
    out = await client.chat_json("m", "s", "u", SCHEMA, num_ctx=4096)
    assert out == {"answer": "lm"}
    assert captured["url"].endswith("/chat/completions")
    assert captured["response_format"]["json_schema"]["schema"] == SCHEMA


async def test_lmstudio_chat_json_honors_custom_output_budget() -> None:
    captured = {}

    def handler(request: httpx.Request) -> httpx.Response:
        captured.update(json.loads(request.content))
        return httpx.Response(200, json={"choices": [{"message": {"content": '{"answer": "lm"}'}}]})

    client = LlmClient(lmstudio_cfg(), transport=httpx.MockTransport(handler))
    out = await client.chat_json(
        "m",
        "s",
        "u",
        SCHEMA,
        num_ctx=32768,
        max_output_tokens=12288,
    )

    assert out == {"answer": "lm"}
    assert captured["max_tokens"] == 12288


async def test_health_reports_missing_models() -> None:
    def handler(request: httpx.Request) -> httpx.Response:
        return httpx.Response(200, json={"models": [{"name": "present:latest"}]})

    client = LlmClient(ollama_cfg(), transport=httpx.MockTransport(handler))
    health = await client.health(["present:latest", "absent:latest"])
    assert health.ok is False
    assert health.missing_models == ["absent:latest"]

    health2 = await client.health(["present:latest"])
    assert health2.ok is True


async def test_health_backend_down() -> None:
    def handler(request: httpx.Request) -> httpx.Response:
        raise httpx.ConnectError("refused")

    client = LlmClient(ollama_cfg(), transport=httpx.MockTransport(handler))
    health = await client.health([])
    assert health.ok is False
    assert "ConnectError" in health.error


@pytest.mark.slow
async def test_live_ollama_chat_json() -> None:
    client = LlmClient(LlmConfig())
    health = await client.health([DEFAULT_LLM_MODEL])
    assert health.ok, f"ollama not ready: {health}"
    out = await client.chat_json(
        DEFAULT_LLM_MODEL,
        "Answer strictly as JSON matching the schema.",
        "Set answer to exactly the string 'ok'.",
        SCHEMA,
        num_ctx=4096,
        temperature=0.0,
    )
    assert out["answer"].lower().strip() == "ok"
