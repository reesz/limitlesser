---
title: Server generated content
summary: Speech recognition, speakers, LLM-derived content, search, folders, and highlights.
status: current
tags:
  - server
  - generated-content
  - models
---

# Server generated content

## Behavior

**Current:** Final speech recognition supports Parakeet MLX and MLX Whisper. Parakeet processes long audio in bounded chunks with overlap to limit memory. Final output includes timed words. Live Mac processing supports streaming and batch Parakeet modes; app on-device live text can also be uploaded.

**Current:** Speaker separation uses Senko. The merge stage assigns each word to a diarization segment and groups consecutive words, splitting on speaker change or a gap over two seconds. Every window's voice embedding is kept beside the diarization; voices are identified against the per-user registry of confirmed samples, and a `relabel` job re-identifies a recording from those windows without re-running the model.

**Not implemented:** The engine catalog advertises `pyannote`, and it can be selected in configuration, but it never performs diarization. Without `HF_TOKEN` it blocks with setup guidance; with a token it still blocks as not implemented. Use Senko for implemented diarization.

**Current:** LLM stages support Ollama and LM Studio transports. Polishing cleans final live segments without translating them. It is incremental and uses short rolling context. Title precedence is `none < preliminary < final < user`. A preliminary title may be replaced by a final title, but a user-edited title wins and generated stages do not overwrite it.

**Current:** Preliminary chapters come from polished live blocks. Final chapters come from merged final transcript. Long final input is split into bounded windows. When malformed or repetitive model output is detected, the server retries twice with settings that allow more varied output, which can break repetition loops. It can skip a window rather than publishing invalid structure.

**Current:** Overview produces a recording-level summary and key points, stores an embedding, and supports semantic search alongside text search. Conversation maps are generated from chapters, validated, and can be published as degraded when a full valid graph cannot be built. Tree generation has a bounded number of model-assisted splits.

**Current:** Generated output language guides titles, chapters, summaries, and maps. It is distinct from speech language; polish preserves spoken language. Folders are per-user, one per recording at most. Highlights store a timestamp, so their current context is resolved from the assembled timeline.

## Limits and unknowns

**Limit:** Model output is derived interpretation. It can be incomplete, degraded, unavailable when its backend or model is missing, or changed by regeneration.

**Limit:** Semantic search needs the configured embedding model and stored overview embeddings. A failure leaves text search available.

## Related pages

- [Generated content](../concepts/generated-content.md)
- [Transcripts](../concepts/transcripts.md)
- [Speakers](../concepts/speakers.md)
- [Folders](../concepts/folders.md)
- [Highlights](../concepts/highlights.md)
- [Languages](../concepts/languages.md)
- [ADR 0009: Separate language controls](../decisions/0009-separate-language-controls.md)
- [ADR 0010: Edits as overlays](../decisions/0010-edits-as-overlays.md)
- [ADR 0011: Model-proposed, code-validated maps](../decisions/0011-model-proposed-code-validated-maps.md)
- [ADR 0012: Per-user speaker fingerprints](../decisions/0012-per-user-speaker-fingerprints.md)

## Source map

- [ASR engines](../../server/src/limitlesser/engines/registry.py)
- [Bounded Parakeet transcription](../../server/src/limitlesser/engines/parakeet.py)
- [Diarization engines](../../server/src/limitlesser/engines/senko_engine.py)
- [LLM transports](../../server/src/limitlesser/engines/llm.py)
- [Title precedence](../../server/src/limitlesser/stages/title.py)
- [Summary generation stage](../../server/src/limitlesser/stages/summarize.py)
- [Conversation-map stage](../../server/src/limitlesser/stages/tree.py)
- [Speaker registry](../../server/src/limitlesser/speakers.py)
