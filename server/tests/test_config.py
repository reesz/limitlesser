import json
from pathlib import Path

from limitlesser.config import (
    LlmConfig,
    PipelineConfig,
    Settings,
    load_pipeline_config,
    merge_user_steps,
    save_pipeline_config,
)


def test_pipeline_defaults_created(data_dir: Path) -> None:
    path = data_dir / "pipeline.yaml"
    cfg = load_pipeline_config(path)
    assert path.exists()
    assert cfg.llm.backend == "ollama"
    assert cfg.llm.ollama_url == "http://127.0.0.1:11434"
    assert cfg.steps.live.engine == "on_device"
    assert cfg.steps.mac_stream.model == "mlx-community/parakeet-tdt-0.6b-v3"
    assert cfg.steps.polish.model == "qwen3:30b-a3b-instruct-2507-q4_K_M"
    assert cfg.steps.polish.num_ctx == 65536
    assert cfg.steps.polish.batch_seconds == 45
    assert cfg.steps.summarize.model == "qwen3:30b-a3b-instruct-2507-q4_K_M"
    assert cfg.steps.final_asr.engine == "parakeet_mlx"
    assert cfg.steps.final_asr.model == "mlx-community/parakeet-tdt-0.6b-v3"
    assert cfg.steps.diarization.engine == "senko"


def test_pipeline_roundtrip(data_dir: Path) -> None:
    path = data_dir / "pipeline.yaml"
    cfg = load_pipeline_config(path)
    cfg.steps.polish.model = "mistral-small3.2:24b"
    save_pipeline_config(cfg, path)
    reloaded = load_pipeline_config(path)
    assert reloaded == cfg


def test_pipeline_rejects_unknown_engine(data_dir: Path) -> None:
    path = data_dir / "pipeline.yaml"
    cfg = load_pipeline_config(path)
    payload = cfg.model_dump()
    payload["steps"]["final_asr"]["engine"] = "bogus"
    import pytest

    with pytest.raises(ValueError):
        PipelineConfig.model_validate(payload)


def test_settings_env_override(monkeypatch, tmp_path: Path) -> None:
    monkeypatch.setenv("LIMITLESSER_DATA_DIR", str(tmp_path / "elsewhere"))
    settings = Settings()
    assert settings.data_dir == tmp_path / "elsewhere"
    assert settings.port == 8420


def test_merge_user_steps_empty_or_none_is_base_identity() -> None:
    base = PipelineConfig(llm=LlmConfig(ollama_url="http://custom:1234"))
    assert merge_user_steps(base, None) is base
    assert merge_user_steps(base, "") is base
    # identity check above already covers it, but pin the llm block value too
    # in case that ever changes to a copy instead of the same object
    assert merge_user_steps(base, None).llm.ollama_url == "http://custom:1234"


def test_merge_user_steps_applies_overlay_keeps_global_llm() -> None:
    base = PipelineConfig(llm=LlmConfig(ollama_url="http://custom:1234"))
    overlay = json.dumps({"polish": {"enabled": False}, "title": {"model": "user-model"}})
    merged = merge_user_steps(base, overlay)
    assert merged.steps.polish.enabled is False
    assert merged.steps.title.model == "user-model"
    # steps not mentioned in the overlay fall back to StepsConfig defaults
    # (full-replacement semantics, not a deep merge over base.steps)
    assert merged.steps.diarization.link_threshold == 0.85
    # llm block is never touched by a user overlay
    assert merged.llm.ollama_url == "http://custom:1234"


def test_merge_user_steps_invalid_json_falls_back_to_base() -> None:
    base = PipelineConfig()
    assert merge_user_steps(base, "not json") is base
    assert merge_user_steps(base, "42") is base  # valid JSON, wrong shape for StepsConfig
    assert merge_user_steps(base, '{"polish": {"enabled": "not-a-bool"}}') is base


def test_tree_step_defaults_and_roundtrip(tmp_path) -> None:
    from limitlesser.config import load_pipeline_config, save_pipeline_config

    cfg = PipelineConfig()
    assert cfg.steps.tree.enabled is True
    assert cfg.steps.tree.embed_model == "embeddinggemma"
    assert 0.0 < cfg.steps.tree.candidate_threshold < 1.0
    path = tmp_path / "pipeline.yaml"
    save_pipeline_config(cfg, path)
    assert load_pipeline_config(path).steps.tree == cfg.steps.tree


def test_diarization_step_defaults_and_deprecated_threshold(tmp_path, caplog) -> None:
    from limitlesser.config import DiarizationStep, load_pipeline_config

    step = DiarizationStep()
    assert (step.link_threshold, step.suggest_threshold, step.min_voice_seconds, step.seed) == (
        0.85,
        0.75,
        12.0,
        42,
    )
    assert step.rules().window_claim_threshold == 0.70
    path = tmp_path / "pipeline.yaml"
    path.write_text("steps:\n  diarization:\n    engine: senko\n    match_threshold: 0.6\n")
    cfg = load_pipeline_config(path)
    assert cfg.steps.diarization.link_threshold == 0.85
    assert "match_threshold" in caplog.text
