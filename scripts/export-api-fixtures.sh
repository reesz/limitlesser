#!/usr/bin/env bash
# Export canonical API responses (fake engines, real API layer) as JSON fixtures
# for the iOS DTO tests — keeps Swift Codable models honest against the server.
set -euo pipefail
cd "$(dirname "$0")/../server"

uv run python - <<'PY'
import io, json, sys, tempfile, time
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, "tests")
from starlette.testclient import TestClient

from fakes import FakeAsr, FakeDiarEngine, FakeLiveSession, FakeLlm, write_test_wav
from limitlesser.api.app import create_app
from limitlesser.config import Settings

with patch("limitlesser.stages.final_asr.get_asr_engine", lambda n: FakeAsr()), \
     patch("limitlesser.stages.diarize.get_diarization_engine", lambda n: FakeDiarEngine()), \
     patch("limitlesser.engines.registry.open_live_session", lambda c, e: FakeLiveSession()), \
     patch("limitlesser.api.app.LlmClient", lambda c: FakeLlm()):
    tmp = Path(tempfile.mkdtemp())
    app = create_app(Settings(data_dir=tmp, bonjour=False))
    with TestClient(app) as client:
        # Fixtures represent what an authenticated app sees, so exercise the
        # per-user-scoped code paths as a bearer user (not the localhost
        # server-admin context, which bypasses scoping entirely).
        client.headers["Authorization"] = "Bearer llk_fixture-user-aaaaaaaaaaaa"
        wav = tmp / "x.wav"
        write_test_wav(wav)
        r = client.post(
            "/v1/ingest",
            files={"file": ("test.wav", io.BytesIO(wav.read_bytes()), "audio/wav")},
            data={"simulate_live": "true"},
        )
        rid = r.json()["recording_id"]
        for _ in range(150):
            rec = client.get(f"/v1/recordings/{rid}").json()
            if rec["stages"] and all(s["state"] == "done" for s in rec["stages"]):
                break
            time.sleep(0.1)
        tl = client.get(f"/v1/recordings/{rid}/timeline").json()
        chapter_id = tl["topics"][0]["chapters"][0]["id"]
        client.post(
            f"/v1/recordings/{rid}/edits",
            json={"target_type": "chapter", "target_id": chapter_id,
                  "field": "title", "value": "Edited Title"},
        )
        out = Path("../ios/LimitlesserTests/Fixtures")
        out.mkdir(parents=True, exist_ok=True)
        (out / "timeline.json").write_text(
            json.dumps(client.get(f"/v1/recordings/{rid}/timeline").json(), indent=2)
        )
        (out / "recordings.json").write_text(
            json.dumps(client.get("/v1/recordings").json(), indent=2)
        )
        (out / "recording.json").write_text(json.dumps(rec, indent=2))
        (out / "engines.json").write_text(
            json.dumps(client.get("/v1/engines").json(), indent=2)
        )
        print("exported to", out.resolve())
PY
