"""Auth: bearer account keys, localhost admin context, first-claim."""

from starlette.testclient import TestClient

from conftest import as_user, local
from test_api import wait_done, wav_bytes


def test_remote_without_key_gets_401(client: TestClient) -> None:
    r = client.get("/v1/recordings", headers={"Authorization": ""})
    assert r.status_code == 401


def test_bad_bearer_gets_401(client: TestClient) -> None:
    r = client.get("/v1/recordings", headers={"Authorization": "Bearer nope"})
    assert r.status_code == 401


def test_health_needs_no_key(client: TestClient) -> None:
    r = client.get("/v1/health", headers={"Authorization": ""})
    assert r.status_code == 200


def test_me_autocreates_and_first_claims(client: TestClient) -> None:
    me = client.get("/v1/me").json()  # fixture default user = first ever
    assert me["is_admin"] is True
    other = client.get("/v1/me", headers=as_user("bbb")).json()
    assert other["is_admin"] is False
    assert other["id"] != me["id"]


def test_me_display_name_roundtrip(client: TestClient) -> None:
    r = client.patch("/v1/me", json={"display_name": "Pat"})
    assert r.status_code == 200
    assert client.get("/v1/me").json()["display_name"] == "Pat"


def test_localhost_without_key_is_admin_context(client: TestClient) -> None:
    lc = local(client)
    me = lc.get("/v1/me").json()
    assert me["id"] is None and me["is_admin"] is True
    # admin context has no profile row to update
    assert lc.patch("/v1/me", json={"display_name": "x"}).status_code == 400


def test_recordings_are_isolated(client: TestClient) -> None:
    r = client.post("/v1/recordings", json={"language_hint": "de", "live_engine": "mac_batch"})
    rec_id = r.json()["id"]

    b = as_user("bbb")
    assert client.get("/v1/recordings", headers=b).json()["recordings"] == []
    assert client.get(f"/v1/recordings/{rec_id}", headers=b).status_code == 404
    assert client.delete(f"/v1/recordings/{rec_id}", headers=b).status_code == 404
    assert client.get(f"/v1/recordings/{rec_id}/timeline", headers=b).status_code == 404
    assert client.get(f"/v1/recordings/{rec_id}/audio", headers=b).status_code == 404
    assert client.get(f"/v1/recordings/{rec_id}/export.zip", headers=b).status_code == 404
    assert client.post(f"/v1/recordings/{rec_id}/finish", headers=b).status_code == 404
    # owner still sees it
    assert [x["id"] for x in client.get("/v1/recordings").json()["recordings"]] == [rec_id]
    # admin context sees everything
    assert len(local(client).get("/v1/recordings").json()["recordings"]) == 1


def test_folders_are_isolated(client: TestClient) -> None:
    fid = client.post("/v1/folders", json={"name": "Work"}).json()["id"]
    b = as_user("bbb")
    assert client.get("/v1/folders", headers=b).json()["folders"] == []
    assert client.put(f"/v1/folders/{fid}", json={"name": "X"}, headers=b).status_code == 404
    assert client.delete(f"/v1/folders/{fid}", headers=b).status_code == 404
    assert client.get("/v1/folders").json()["folders"][0]["name"] == "Work"


def test_search_is_scoped(client: TestClient) -> None:
    import io

    r = client.post(
        "/v1/ingest",
        files={"file": ("t.wav", io.BytesIO(wav_bytes()), "audio/wav")},
        data={"language_hint": "de"},
    )
    rec_id = r.json()["recording_id"]
    wait_done(client, rec_id)
    assert client.get("/v1/search", params={"q": "Testthema"}).json()["results"]
    assert (
        client.get("/v1/search", params={"q": "Testthema"}, headers=as_user("bbb")).json()[
            "results"
        ]
        == []
    )


def test_speakers_are_isolated(client: TestClient) -> None:
    import io

    r = client.post(
        "/v1/ingest",
        files={"file": ("t.wav", io.BytesIO(wav_bytes()), "audio/wav")},
        data={"language_hint": "de"},
    )
    rec_id = r.json()["recording_id"]
    wait_done(client, rec_id)
    # name a detected voice as user A -> enrolls in A's registry
    labels = client.get(f"/v1/recordings/{rec_id}/speakers").json()["speakers"]
    assert labels
    client.post(
        f"/v1/recordings/{rec_id}/edits",
        json={
            "target_type": "speaker",
            "target_id": labels[0]["label"],
            "field": "name",
            "value": "Alex",
        },
    )
    assert [s["name"] for s in client.get("/v1/speakers").json()["speakers"]] == ["Alex"]
    b = as_user("bbb")
    assert client.get("/v1/speakers", headers=b).json()["speakers"] == []
    sp_id = client.get("/v1/speakers").json()["speakers"][0]["id"]
    assert client.put(f"/v1/speakers/{sp_id}", json={"name": "X"}, headers=b).status_code == 404
    assert client.delete(f"/v1/speakers/{sp_id}", headers=b).status_code == 404
    # same name in B's world is a separate registry speaker (per-user uniqueness)
    # (covered implicitly: B sees no "Alex" to collide with)


def test_admin_surfaces_are_localhost_only(client: TestClient) -> None:
    assert client.get("/debug").status_code == 403  # remote, even with a key
    assert client.post("/mcp/", json={}).status_code == 403
    assert local(client).get("/debug").status_code == 200


def test_debug_users_reassign(client: TestClient) -> None:
    r = client.post("/v1/recordings", json={"language_hint": "de", "live_engine": "mac_batch"})
    rec_id = r.json()["id"]
    client.get("/v1/me", headers=as_user("bbb"))  # materialize user B
    lc = local(client)
    assert lc.get("/debug/users").status_code == 200
    ids = sorted(u["id"] for u in lc.get("/debug/users.json").json()["users"])
    a_id, b_id = ids[0], ids[1]
    lc.post("/debug/users/reassign", data={"from_user_id": a_id, "to_user_id": b_id})
    assert client.get(f"/v1/recordings/{rec_id}").status_code == 404
    assert client.get(f"/v1/recordings/{rec_id}", headers=as_user("bbb")).status_code == 200


def test_debug_users_reassign_unknown_user_is_404(client: TestClient) -> None:
    me = client.get("/v1/me").json()
    lc = local(client)
    r = lc.post(
        "/debug/users/reassign",
        data={"from_user_id": me["id"], "to_user_id": 999999},
        follow_redirects=False,
    )
    assert r.status_code == 404
    r = lc.post(
        "/debug/users/reassign",
        data={"from_user_id": 999999, "to_user_id": me["id"]},
        follow_redirects=False,
    )
    assert r.status_code == 404


def test_debug_users_reassign_speaker_collision_is_409(client: TestClient) -> None:
    import io

    from test_api import wait_done, wav_bytes

    lc = local(client)  # admin context sees/edits every user's recordings

    rec_a = client.post(
        "/v1/ingest",
        files={"file": ("t.wav", io.BytesIO(wav_bytes()), "audio/wav")},
        data={"language_hint": "de"},
    ).json()["recording_id"]
    wait_done(client, rec_a)
    label_a = client.get(f"/v1/recordings/{rec_a}/speakers").json()["speakers"][0]["label"]
    client.post(
        f"/v1/recordings/{rec_a}/edits",
        json={"target_type": "speaker", "target_id": label_a, "field": "name", "value": "Alex"},
    )

    b = as_user("bbb")
    rec_b = client.post(
        "/v1/ingest",
        files={"file": ("t2.wav", io.BytesIO(wav_bytes()), "audio/wav")},
        data={"language_hint": "de"},
        headers=b,
    ).json()["recording_id"]
    wait_done(lc, rec_b)
    label_b = lc.get(f"/v1/recordings/{rec_b}/speakers", headers=b).json()["speakers"][0]["label"]
    client.post(
        f"/v1/recordings/{rec_b}/edits",
        json={"target_type": "speaker", "target_id": label_b, "field": "name", "value": "Alex"},
        headers=b,
    )  # user B also has a speaker "Alex" — collision on reassign A -> B

    a_id = client.get("/v1/me").json()["id"]
    b_id = client.get("/v1/me", headers=b).json()["id"]
    r = lc.post(
        "/debug/users/reassign",
        data={"from_user_id": a_id, "to_user_id": b_id},
        follow_redirects=False,
    )
    assert r.status_code == 409
    assert "Alex" in r.text
    # full rollback: recording A is still A's, untouched by the failed move
    assert client.get(f"/v1/recordings/{rec_a}").status_code == 200


def test_config_is_per_user(client: TestClient) -> None:
    base = client.get("/v1/config").json()
    changed = {
        **base,
        "steps": {**base["steps"], "polish": {**base["steps"]["polish"], "enabled": False}},
    }
    client.put("/v1/config", json=changed)
    assert client.get("/v1/config").json()["steps"]["polish"]["enabled"] is False
    # other users and the global config are untouched
    assert (
        client.get("/v1/config", headers=as_user("bbb")).json()["steps"]["polish"]["enabled"]
        is True
    )
    assert local(client).get("/v1/config").json()["steps"]["polish"]["enabled"] is True
    # non-admin PUT must not touch the global llm block
    hacked = {**changed, "llm": {**base["llm"], "ollama_url": "http://evil:1"}}
    client.put("/v1/config", json=hacked)
    assert local(client).get("/v1/config").json()["llm"]["ollama_url"] == base["llm"]["ollama_url"]


def test_admin_ingest_user_override(client: TestClient) -> None:
    import io

    me_b = client.get("/v1/me", headers=as_user("bbb")).json()
    r = local(client).post(
        "/v1/ingest",
        files={"file": ("t.wav", io.BytesIO(wav_bytes()), "audio/wav")},
        data={"language_hint": "de", "user_id": str(me_b["id"])},
    )
    rec_id = r.json()["recording_id"]
    assert client.get(f"/v1/recordings/{rec_id}", headers=as_user("bbb")).status_code == 200


def test_admin_ingest_no_override_lands_on_admin_once_one_exists(client: TestClient) -> None:
    import io

    admin_me = client.get("/v1/me").json()  # fixture default user = first ever = admin
    assert admin_me["is_admin"] is True

    r = local(client).post(
        "/v1/ingest",
        files={"file": ("t.wav", io.BytesIO(wav_bytes()), "audio/wav")},
        data={"language_hint": "de", "simulate_live": "false"},
    )
    assert r.status_code == 200
    rec_id = r.json()["recording_id"]
    # visible to the admin user via bearer, invisible to anyone else
    assert client.get(f"/v1/recordings/{rec_id}").status_code == 200
    assert client.get(f"/v1/recordings/{rec_id}", headers=as_user("bbb")).status_code == 404


def test_admin_ingest_bogus_user_override_is_422(client: TestClient) -> None:
    import io

    r = local(client).post(
        "/v1/ingest",
        files={"file": ("t.wav", io.BytesIO(wav_bytes()), "audio/wav")},
        data={"language_hint": "de", "simulate_live": "false", "user_id": "999999"},
    )
    assert r.status_code == 422


def test_bearer_user_ingest_unaffected_by_admin_default_owner(client: TestClient) -> None:
    import io

    # a regular bearer request always owns its own ingest — never the admin,
    # and a user_id override is an admin-only knob, silently ignored here
    # (even a bogus one must not turn into a validation error for a bearer
    # caller who never asked for an override)
    r = client.post(
        "/v1/ingest",
        files={"file": ("t.wav", io.BytesIO(wav_bytes()), "audio/wav")},
        data={"language_hint": "de", "simulate_live": "false", "user_id": "999999"},
    )
    assert r.status_code == 200
    rec_id = r.json()["recording_id"]
    assert client.get(f"/v1/recordings/{rec_id}").status_code == 200
    assert client.get(f"/v1/recordings/{rec_id}", headers=as_user("bbb")).status_code == 404
