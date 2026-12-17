"""Developer export: full artifact bundle as one zip."""

import io
import zipfile

from starlette.testclient import TestClient

from test_api import wait_done, wav_bytes


def test_export_zip_contains_artifacts(client: TestClient) -> None:
    rec_id = client.post(
        "/v1/recordings", json={"language_hint": "de", "live_engine": "mac_batch"}
    ).json()["id"]
    client.put(
        f"/v1/recordings/{rec_id}/audio",
        content=wav_bytes(),
        headers={"X-Upload-Complete": "true"},
    )
    wait_done(client, rec_id)

    r = client.get(f"/v1/recordings/{rec_id}/export.zip")
    assert r.status_code == 200
    assert r.headers["content-type"] == "application/zip"
    assert rec_id in r.headers.get("content-disposition", "")

    zf = zipfile.ZipFile(io.BytesIO(r.content))
    assert zf.testzip() is None
    names = zf.namelist()
    assert f"{rec_id}/meta.json" in names
    assert f"{rec_id}/audio/recording.m4a" in names
    assert any(n.startswith(f"{rec_id}/merged/") for n in names)
    assert any(n.startswith(f"{rec_id}/summary/") for n in names)


def test_export_zip_unknown_recording(client: TestClient) -> None:
    assert client.get("/v1/recordings/nope/export.zip").status_code == 404
