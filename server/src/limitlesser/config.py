"""Runtime settings and the per-step pipeline configuration registry."""

import json
import logging
from pathlib import Path
from typing import Literal

import yaml
from pydantic import BaseModel
from pydantic_settings import BaseSettings, SettingsConfigDict

from limitlesser.paths import atomic_write_text

log = logging.getLogger(__name__)

DEFAULT_LLM_MODEL = "qwen3:30b-a3b-instruct-2507-q4_K_M"
DEFAULT_ASR_MODEL = "mlx-community/parakeet-tdt-0.6b-v3"

# Default data home: <repo>/data, right next to server/ (this file lives at
# server/src/limitlesser/config.py). Override with LIMITLESSER_DATA_DIR.
DEFAULT_DATA_DIR = Path(__file__).resolve().parents[3] / "data"


class Settings(BaseSettings):
    model_config = SettingsConfigDict(env_prefix="LIMITLESSER_")

    data_dir: Path = DEFAULT_DATA_DIR
    host: str = "0.0.0.0"
    port: int = 8420
    bonjour: bool = True
    apns_key_path: Path | None = None
    apns_key_id: str = ""
    apns_team_id: str = ""
    apns_bundle_id: str = "org.example.limitlesser"

    def model_post_init(self, __context) -> None:
        self.data_dir = self.data_dir.expanduser()


class LlmConfig(BaseModel):
    backend: Literal["ollama", "lmstudio"] = "ollama"
    ollama_url: str = "http://127.0.0.1:11434"
    lmstudio_url: str = "http://127.0.0.1:1234/v1"


class LiveStep(BaseModel):
    engine: Literal["on_device", "mac_stream", "mac_batch"] = "on_device"


class MacStreamStep(BaseModel):
    model: str = DEFAULT_ASR_MODEL


class MacBatchStep(BaseModel):
    """Batched near-live mode: full-quality ASR every batch_seconds snippet."""

    model: str = DEFAULT_ASR_MODEL
    batch_seconds: int = 15


class PolishStep(BaseModel):
    enabled: bool = True
    model: str = DEFAULT_LLM_MODEL
    num_ctx: int = 65536
    temperature: float = 0.1
    batch_seconds: int = 45


class SummarizeStep(BaseModel):
    model: str = DEFAULT_LLM_MODEL
    num_ctx: int = 65536
    temperature: float = 0.1
    # How finely the conversation is cut into chapters/topics; span targets
    # scale with recording length so short recordings still get real chapters.
    granularity: Literal["fine", "medium", "coarse"] = "medium"


class TitleStep(BaseModel):
    """Auto-generated recording title: working title from the first polished
    live text, replaced by a final title from the full transcript."""

    enabled: bool = True
    model: str = DEFAULT_LLM_MODEL


class FinalAsrStep(BaseModel):
    engine: Literal["parakeet_mlx", "mlx_whisper"] = "parakeet_mlx"
    model: str = DEFAULT_ASR_MODEL


class OverviewStep(BaseModel):
    """One general conversation summary per finished recording (gist +
    highlights), embedded for semantic search over the whole library."""

    enabled: bool = True
    model: str = DEFAULT_LLM_MODEL
    # Multilingual embedding model (German/English/mixed conversations).
    embed_model: str = "embeddinggemma"
    # embeddinggemma is trained with task prefixes — they sharpen the gap
    # between related and unrelated matches. Blank both for other models.
    embed_query_prefix: str = "task: search result | query: "
    embed_document_prefix: str = "title: none | text: "
    # Absolute cosine score that always counts as related; weaker scores can
    # still qualify by clearly dominating the rest of the library.
    min_similarity: float = 0.4


class TreeStep(BaseModel):
    """Conversation tree: branch/loopback/reference graph over the chapters
    (mind-map in the app). One graph pass over all chapter summaries — the
    whole-conversation view the windowed summarize stage never has —
    grounded by embedding-derived candidate revisit pairs."""

    enabled: bool = True
    model: str = DEFAULT_LLM_MODEL
    num_ctx: int = 65536
    # Long conversations need substantially more than the shared 4096-token
    # default to return one schema row per chapter. The tree stage scales up
    # to this ceiling based on chapter count.
    max_output_tokens: int = 24576
    # Low: the graph pass should be a judgment, not a sample — retries rise.
    temperature: float = 0.1
    embed_model: str = "embeddinggemma"
    embed_document_prefix: str = "title: none | text: "
    # Cosine floor for suggesting two chapters as a revisit candidate pair.
    candidate_threshold: float = 0.7
    max_candidates: int = 8
    # Upper bound on per-chapter sub-node split calls per recording.
    max_splits: int = 5


class DiarizationStep(BaseModel):
    engine: Literal["senko", "pyannote"] = "senko"
    # Recurring-speaker identification (docs/concepts/speakers.md). Scores are cosine
    # similarities of CAM++ window embeddings, max over the owner's confirmed
    # samples. A voice links only when its centroid AND most of its windows
    # agree; weaker matches are suggestions the user confirms or rejects.
    link_threshold: float = 0.85
    suggest_threshold: float = 0.75
    window_agree_threshold: float = 0.65
    agreement_threshold: float = 0.70
    window_claim_threshold: float = 0.70
    min_voice_seconds: float = 12.0
    # Within-recording cluster merge (senko's mer_cos) and clustering seed.
    merge_cos: float = 0.875
    seed: int = 42

    def rules(self):
        from limitlesser.speaker_rules import RuleConfig

        return RuleConfig(
            link_threshold=self.link_threshold,
            suggest_threshold=self.suggest_threshold,
            window_agree_threshold=self.window_agree_threshold,
            agreement_threshold=self.agreement_threshold,
            window_claim_threshold=self.window_claim_threshold,
            min_voice_seconds=self.min_voice_seconds,
        )


class StepsConfig(BaseModel):
    live: LiveStep = LiveStep()
    mac_stream: MacStreamStep = MacStreamStep()
    mac_batch: MacBatchStep = MacBatchStep()
    title: TitleStep = TitleStep()
    polish: PolishStep = PolishStep()
    summarize: SummarizeStep = SummarizeStep()
    final_asr: FinalAsrStep = FinalAsrStep()
    diarization: DiarizationStep = DiarizationStep()
    overview: OverviewStep = OverviewStep()
    tree: TreeStep = TreeStep()


class PipelineConfig(BaseModel):
    llm: LlmConfig = LlmConfig()
    steps: StepsConfig = StepsConfig()


def merge_user_steps(base: PipelineConfig, steps_json: str | None) -> PipelineConfig:
    """Server-global llm block + the user's own steps overlay (full replacement)."""
    if not steps_json:
        return base
    try:
        steps = StepsConfig.model_validate(json.loads(steps_json))
    except (ValueError, TypeError):
        return base
    return PipelineConfig(llm=base.llm, steps=steps)


def load_pipeline_config(path: Path) -> PipelineConfig:
    """Load pipeline.yaml, creating it with defaults on first run."""
    if not path.exists():
        cfg = PipelineConfig()
        save_pipeline_config(cfg, path)
        return cfg
    raw = yaml.safe_load(path.read_text()) or {}
    if "match_threshold" in ((raw.get("steps") or {}).get("diarization") or {}):
        log.warning(
            "steps.diarization.match_threshold is no longer used (speaker identity v2 uses"
            " link_threshold / suggest_threshold); remove it from %s",
            path,
        )
    return PipelineConfig.model_validate(raw)


def save_pipeline_config(cfg: PipelineConfig, path: Path) -> None:
    atomic_write_text(path, yaml.safe_dump(cfg.model_dump(), sort_keys=False))
