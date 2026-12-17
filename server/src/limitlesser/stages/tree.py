"""Tree stage: branch/loopback/reference graph over the chapters.

Chapters stay the anchor nodes (hybrid model, spec 2026-08-10): one LLM
graph pass sees ALL chapter summaries at once — the whole-conversation view
the windowed summarize stage never has — plus embedding-derived candidate
pairs, then bounded per-chapter split calls. Everything the LLM returns is
validated and repaired in plain code; worst case is a chronological
`degraded` tree, never a missing artifact.
"""

import json
import logging
from datetime import datetime

from limitlesser.engines.llm import LlmClient, LlmOutputError, ModelMissingError
from limitlesser.models import (
    Chapter,
    ConversationTree,
    MergedTranscript,
    Provenance,
    Summary,
    TreeEdge,
    TreeNode,
)
from limitlesser.output_language import OutputLanguage, generated_output_language_instruction
from limitlesser.paths import atomic_write_json, newest_artifact, slugify
from limitlesser.queue import BlockedError, JobContext
from limitlesser.speakers import cosine

log = logging.getLogger(__name__)

PROMPT_VERSION = 7

RETRY_TEMPERATURES = [0.5, 0.8]

GRAPH_OUTPUT_TOKEN_MIN = 4096
GRAPH_OUTPUT_TOKEN_BASE = 2048
GRAPH_OUTPUT_TOKENS_PER_CHAPTER = 64
MAX_GRAPH_REFERENCES = 24
MAX_GRAPH_SPLITS = 5
MAX_CANDIDATE_LINKS = 8
CANDIDATE_LINK_OUTPUT_TOKENS = 2048
LONG_CHAIN_MIN_CHAPTERS = 40
DEGENERATE_CHAIN_ADJACENCY_RATIO = 0.9

SYSTEM_PROMPT = (
    "You analyze the chapter list of ONE conversation and reconstruct its "
    "branching structure: which discussion grew out of which earlier one. "
    "For every chapter return:\n"
    "- parent: the id of the EARLIER chapter this discussion grew out of, or "
    '"root" if it starts a fresh subject. Parent means origin — which earlier '
    "discussion SPAWNED this one — never mere adjacency. Judge every chapter "
    "individually; BOTH extremes are wrong: do not chain every chapter to its "
    "predecessor, and do not attach everything flat to root. If a chapter "
    "demonstrably grows out of a specific earlier chapter — follows up on its "
    "story, answers its question, elaborates or riffs on its idea — that "
    "chapter is the parent, and several chapters may share one parent "
    "(siblings). Reserve root for genuinely fresh subjects with no earlier "
    "seed. A digression's parent is the chapter it interrupted; after a "
    "digression resolves, the next chapter often attaches to an earlier "
    "thread, not to the digression.\n"
    "- continues: if this chapter RESUMES an earlier chapter's discussion "
    "after an interruption — the same thread picking up where it left off — "
    'the id of that earlier chapter, else "".\n'
    "- revisit_of: if this chapter RETURNS to an earlier chapter's topic in a "
    "new context (discussed again with a new purpose, not a seamless "
    'continuation), the id of that earlier chapter, else "".\n'
    "Never set both continues and revisit_of. All ids must point to strictly "
    "earlier chapters. label: for continues/revisit_of, a short explanation "
    '(max 60 chars) of the return; else "".\n'
    "Also return:\n"
    "- references: pairs where chapter src EXPLICITLY calls back to chapter "
    "dst's content — quoting it, reusing its joke, story or conclusion — "
    "while being about something else. Natural topic flow between adjacent "
    "chapters is NOT a reference; when in doubt leave references empty. Each "
    "gets a short label describing the link. Return at most 24 references, "
    "keeping only the clearest links.\n"
    "- splits: ids of chapters that clearly bundle MORE THAN ONE distinct "
    "discussion thread (hidden branch points). Usually empty; at most 5.\n"
    "Candidate pairs listed with the input are chapters with similar content "
    "— consider them for continues/revisit_of/references, but only when the "
    "summaries genuinely support the link. Topic group headings are coherent "
    "summary clusters and a strong structural hint: when a new group begins, "
    "do not inherit the preceding chapter as parent merely because it came "
    "first. Use ONLY the provided text. "
)

_LEGACY_LABEL_LANGUAGE_RULE = (
    "Language rule: write every label in the language the conversation "
    "itself is spoken in — German conversations get German labels, English "
    "ones English labels."
)


def system_prompt(output_language: OutputLanguage | None) -> str:
    return SYSTEM_PROMPT + generated_output_language_instruction(
        output_language, _LEGACY_LABEL_LANGUAGE_RULE
    )


SCHEMA = {
    "type": "object",
    "properties": {
        "chapters": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "id": {"type": "string"},
                    "parent": {"type": "string"},
                    "continues": {"type": "string"},
                    "revisit_of": {"type": "string"},
                    "label": {"type": "string", "maxLength": 80},
                },
                "required": ["id", "parent", "continues", "revisit_of", "label"],
            },
        },
        "references": {
            "type": "array",
            "maxItems": MAX_GRAPH_REFERENCES,
            "items": {
                "type": "object",
                "properties": {
                    "src": {"type": "string"},
                    "dst": {"type": "string"},
                    "label": {"type": "string", "maxLength": 80},
                },
                "required": ["src", "dst", "label"],
            },
        },
        "splits": {
            "type": "array",
            "maxItems": MAX_GRAPH_SPLITS,
            "items": {"type": "string"},
        },
    },
    "required": ["chapters", "references", "splits"],
}

CANDIDATE_LINK_SYSTEM_PROMPT = (
    "You classify a short list of non-adjacent chapter pairs from ONE "
    "conversation. For every supplied pair return exactly one classification:\n"
    "- continuation: the later chapter seamlessly resumes the earlier "
    "discussion after an interruption;\n"
    "- revisit: the later chapter returns to the earlier topic with a new "
    "purpose or context;\n"
    "- reference: the later chapter explicitly calls back to the earlier "
    "chapter's content while discussing something else;\n"
    "- none: similarity alone; the summaries do not support a conversational "
    "return or callback.\n"
    "Use only the supplied summaries. Do not classify natural topic flow or "
    "mere similarity as a link. Keep the supplied later/earlier ids exactly. "
    "For a real link, add a short explanation (max 60 chars); for none use an "
    "empty label."
)

_LEGACY_CANDIDATE_LINK_LANGUAGE_RULE = (
    "Language rule: write every label in the language the conversation itself is spoken in."
)


def candidate_link_system_prompt(output_language: OutputLanguage | None) -> str:
    return CANDIDATE_LINK_SYSTEM_PROMPT + generated_output_language_instruction(
        output_language, _LEGACY_CANDIDATE_LINK_LANGUAGE_RULE
    )


CANDIDATE_LINK_SCHEMA = {
    "type": "object",
    "properties": {
        "links": {
            "type": "array",
            "maxItems": MAX_CANDIDATE_LINKS,
            "items": {
                "type": "object",
                "properties": {
                    "later": {"type": "string"},
                    "earlier": {"type": "string"},
                    "kind": {
                        "type": "string",
                        "enum": ["continuation", "revisit", "reference", "none"],
                    },
                    "label": {"type": "string", "maxLength": 80},
                },
                "required": ["later", "earlier", "kind", "label"],
            },
        }
    },
    "required": ["links"],
}

SPLIT_SYSTEM_PROMPT = (
    "You split ONE chapter of a conversation transcript into 2-4 sequential "
    "sub-parts, each a coherent discussion thread. For each part return: "
    "title (max 60 chars) and one_liner (max 120 chars); unit_ids — the ids "
    "of the transcript blocks it covers, contiguous, non-overlapping, in "
    "order, together covering ALL provided blocks; grows_from_previous — "
    "true when this part branched out of the PREVIOUS part rather than the "
    "chapter's main thread. If the chapter is really one single thread, "
    "return a single part covering everything. "
)

_LEGACY_SPLIT_LANGUAGE_RULE = (
    "Language rule: write title and one_liner in the language the part is spoken in."
)


def split_system_prompt(output_language: OutputLanguage | None) -> str:
    return SPLIT_SYSTEM_PROMPT + generated_output_language_instruction(
        output_language, _LEGACY_SPLIT_LANGUAGE_RULE
    )


SPLIT_SCHEMA = {
    "type": "object",
    "properties": {
        "parts": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "title": {"type": "string"},
                    "one_liner": {"type": "string"},
                    "unit_ids": {"type": "array", "items": {"type": "string"}},
                    "grows_from_previous": {"type": "boolean"},
                },
                "required": ["title", "one_liner", "unit_ids", "grows_from_previous"],
            },
        }
    },
    "required": ["parts"],
}

FlatChapter = tuple[str, Chapter]  # (topic_title, chapter)


def flatten_summary(summary: Summary) -> list[FlatChapter]:
    flat = [(t.title, c) for t in summary.topics for c in t.chapters]
    flat.sort(key=lambda tc: (tc[1].t0, tc[1].id))
    return flat


def candidate_pairs(
    vectors: dict[str, list[float]],
    flat: list[FlatChapter],
    threshold: float,
    limit: int,
) -> list[tuple[str, str, float]]:
    """Non-adjacent chapter pairs whose embeddings clear the similarity floor —
    revisit/continuation hints for the graph pass, never constraints."""
    order = {c.id: i for i, (_, c) in enumerate(flat)}
    scored = []
    ids = [c.id for _, c in flat if c.id in vectors]
    for i, a in enumerate(ids):
        for b in ids[i + 1 :]:
            if abs(order[a] - order[b]) <= 1:
                continue
            sim = cosine(vectors[a], vectors[b])
            if sim >= threshold:
                scored.append((a, b, sim))
    scored.sort(key=lambda p: -p[2])
    return scored[:limit]


def _sanitize(flat: list[FlatChapter], graph: dict) -> dict[str, dict]:
    """Per-chapter derivation rows with every invariant repaired: ids known,
    all links strictly backwards in time, continues XOR revisit_of."""
    order = {c.id: i for i, (_, c) in enumerate(flat)}
    rows = {r.get("id"): r for r in graph.get("chapters", []) if r.get("id") in order}
    out: dict[str, dict] = {}
    for i, (_, c) in enumerate(flat):
        r = rows.get(c.id, {})

        def earlier(target: str, i: int = i) -> str:
            return target if target in order and order[target] < i else ""

        parent = earlier(r.get("parent", ""))
        if not parent and r.get("parent") != "root":
            parent = flat[i - 1][1].id if i > 0 else "root"
        elif not parent:
            parent = "root"
        if i == 0:
            parent = "root"
        continues = earlier(r.get("continues", ""))
        revisit = "" if continues else earlier(r.get("revisit_of", ""))
        out[c.id] = {
            "parent": parent,
            "continues": continues,
            "revisit_of": revisit,
            "label": str(r.get("label", ""))[:80],
        }
    return out


def _canonical(rows: dict[str, dict]) -> dict[str, str]:
    """Resolve continuation chains to their earliest chapter. Terminates because
    sanitized `continues` always points strictly earlier in time."""
    canon: dict[str, str] = {}

    def resolve(cid: str) -> str:
        if cid not in canon:
            nxt = rows[cid]["continues"]
            canon[cid] = resolve(nxt) if nxt else cid
        return canon[cid]

    for cid in rows:
        resolve(cid)
    return canon


def _validated_splits(chapter: Chapter, parts: list[dict]) -> list[dict]:
    """Parts must partition the chapter's blocks contiguously, in order."""
    if len(parts) < 2:
        return []
    covered: list[str] = []
    for p in parts:
        ids = list(p.get("block_ids", []))
        if not ids:
            return []
        covered.extend(ids)
    if covered != list(chapter.block_ids):
        return []
    return parts


def assemble_tree(
    flat: list[FlatChapter],
    graph: dict,
    splits: dict[str, list[dict]],
    recording_title: str,
    kind: str,
    provenance: Provenance,
) -> ConversationTree:
    rows = _sanitize(flat, graph)
    canon = _canonical(rows)
    chapters = {c.id: c for _, c in flat}

    # Nodes for canonical chapters, chronological ids tn-1..tn-N.
    members: dict[str, list[str]] = {}
    for _, c in flat:
        members.setdefault(canon[c.id], []).append(c.id)
    node_id: dict[str, str] = {}
    nodes = [TreeNode(id="tn-root", kind="root", title=recording_title)]
    for n, (_, c) in enumerate((tc for tc in flat if canon[tc[1].id] == tc[1].id), start=1):
        node_id[c.id] = f"tn-{n}"
        mids = members[c.id]
        nodes.append(
            TreeNode(
                id=f"tn-{n}",
                kind="chapter",
                ref_chapter_ids=mids,
                title=c.title,
                spans=[[chapters[m].t0, chapters[m].t1] for m in mids],
            )
        )

    def node_of(cid: str) -> str:
        return node_id[canon[cid]]

    edges: list[TreeEdge] = []
    for _, c in flat:
        if canon[c.id] != c.id:
            continue  # merged member: no own edges
        parent = rows[c.id]["parent"]
        src = "tn-root" if parent == "root" else node_of(parent)
        edges.append(TreeEdge(src=src, dst=node_id[c.id], kind="branch"))
        revisit = rows[c.id]["revisit_of"]
        if revisit:
            edges.append(
                TreeEdge(
                    src=node_id[c.id],
                    dst=node_of(revisit),
                    kind="loopback",
                    label=rows[c.id]["label"],
                )
            )

    order = {c.id: i for i, (_, c) in enumerate(flat)}
    seen: set[tuple[str, str]] = set()
    for ref in graph.get("references", []):
        s, d = ref.get("src", ""), ref.get("dst", "")
        if s not in canon or d not in canon or node_of(s) == node_of(d):
            continue
        # Adjacent chapters are natural conversation flow, not a callback.
        if abs(order[s] - order[d]) <= 1:
            continue
        # A callback can only point backwards in time — repair, don't drop.
        if order[s] < order[d]:
            s, d = d, s
        key = (node_of(s), node_of(d))
        if key in seen:
            continue
        seen.add(key)
        edges.append(
            TreeEdge(src=key[0], dst=key[1], kind="reference", label=str(ref.get("label", ""))[:80])
        )

    for cid, parts in splits.items():
        if cid not in canon or canon[cid] != cid or len(members[cid]) > 1:
            continue  # merged nodes are ambiguous to split — skip
        parts = _validated_splits(chapters[cid], parts)
        prev_id = ""
        for m, p in enumerate(parts, start=1):
            sid = f"{node_id[cid]}-{m}"
            nodes.append(
                TreeNode(
                    id=sid,
                    kind="subchapter",
                    title=str(p["title"])[:80],
                    one_liner=str(p.get("one_liner", ""))[:140],
                    spans=[[float(p["t0"]), float(p["t1"])]],
                    block_ids=list(p["block_ids"]),
                )
            )
            src = prev_id if (p.get("grows_from_previous") and prev_id) else node_id[cid]
            edges.append(TreeEdge(src=src, dst=sid, kind="branch"))
            prev_id = sid

    return ConversationTree(
        kind=kind,  # type: ignore[arg-type]
        nodes=nodes,
        edges=edges,
        provenance=provenance,
    )


def fallback_tree(
    flat: list[FlatChapter], recording_title: str, kind: str, provenance: Provenance
) -> ConversationTree:
    """Chronological chain — honest 'no structure detected' rendering."""
    nodes = [TreeNode(id="tn-root", kind="root", title=recording_title)]
    edges: list[TreeEdge] = []
    prev = "tn-root"
    for n, (_, c) in enumerate(flat, start=1):
        nodes.append(
            TreeNode(
                id=f"tn-{n}",
                kind="chapter",
                ref_chapter_ids=[c.id],
                title=c.title,
                spans=[[c.t0, c.t1]],
            )
        )
        edges.append(TreeEdge(src=prev, dst=f"tn-{n}", kind="branch"))
        prev = f"tn-{n}"
    return ConversationTree(
        kind=kind,  # type: ignore[arg-type]
        nodes=nodes,
        edges=edges,
        degraded=True,
        provenance=provenance,
    )


# -- stage handlers -----------------------------------------------------------


def _load_summary(ctx: JobContext, kind: str) -> Summary | None:
    chosen = newest_artifact((ctx.paths.base / "summary").glob(f"{kind}.*.json"))
    if chosen is None:
        return None
    return Summary.model_validate(json.loads(chosen.read_text()))


def _recording_title(ctx: JobContext) -> str:
    if ctx.paths.meta.exists():
        return json.loads(ctx.paths.meta.read_text()).get("title", "") or "Recording"
    return "Recording"


def _graph_user_content(flat: list[FlatChapter], candidates: list[tuple[str, str, float]]) -> str:
    lines: list[str] = []
    previous_topic = None
    for topic, c in flat:
        if topic != previous_topic:
            lines.append(f"\nTopic group: {topic}")
            previous_topic = topic
        lines.append(f"[{c.id}] ({c.t0:.0f}s–{c.t1:.0f}s) {c.title} — {c.summary}")
    text = "Chapters grouped by summary topic:\n" + "\n".join(lines)
    if candidates:
        text += "\n\nCandidate similar pairs:\n" + "\n".join(
            f"- {a} ↔ {b} (similarity {sim:.2f})" for a, b, sim in candidates
        )
    return text


def _candidate_link_user_content(
    flat: list[FlatChapter], candidates: list[tuple[str, str, float]]
) -> str:
    chapters = {c.id: c for _, c in flat}
    blocks = []
    for earlier, later, similarity in candidates[:MAX_CANDIDATE_LINKS]:
        a, b = chapters[earlier], chapters[later]
        blocks.append(
            f"Pair (similarity {similarity:.2f}):\n"
            f"Earlier [{a.id}] {a.title} — {a.summary}\n"
            f"Later [{b.id}] {b.title} — {b.summary}"
        )
    return "\n\n".join(blocks)


def _graph_output_tokens(chapter_count: int, cap: int) -> int:
    """Budget enough JSON for every chapter without relaxing the global
    runaway-generation guard used by shorter LLM calls."""
    scaled = GRAPH_OUTPUT_TOKEN_BASE + chapter_count * GRAPH_OUTPUT_TOKENS_PER_CHAPTER
    return min(cap, max(GRAPH_OUTPUT_TOKEN_MIN, scaled))


def _repair_topic_boundaries(flat: list[FlatChapter], graph: dict) -> dict:
    """Turn a valid-but-degenerate long chain into topic-rooted branches.

    Topic clusters come from the preceding summary stage. They are only used
    as a safety net when the LLM attached at least 90% of chapters to their
    immediate predecessor; meaningful non-linear graphs remain untouched.
    Explicit continuation/revisit links across a boundary also remain intact.
    """
    if len(flat) < LONG_CHAIN_MIN_CHAPTERS:
        return graph

    rows = {entry.get("id"): entry for entry in graph.get("chapters", [])}
    adjacent = sum(
        rows.get(c.id, {}).get("parent") == flat[i - 1][1].id
        for i, (_, c) in enumerate(flat)
        if i > 0
    )
    adjacency_ratio = adjacent / (len(flat) - 1)
    if adjacency_ratio < DEGENERATE_CHAIN_ADJACENCY_RATIO:
        return graph

    boundaries = [c.id for i, (topic, c) in enumerate(flat) if i > 0 and topic != flat[i - 1][0]]
    if not boundaries:
        return graph

    copied = {**graph, "chapters": [dict(entry) for entry in graph["chapters"]]}
    copied_rows = {entry.get("id"): entry for entry in copied["chapters"]}
    changed = 0
    for cid in boundaries:
        entry = copied_rows[cid]
        if entry.get("continues") or entry.get("revisit_of") or entry.get("parent") == "root":
            continue
        entry["parent"] = "root"
        changed += 1

    if not changed:
        return graph
    log.info(
        "tree graph was %.0f%% adjacent; rooted %d topic boundaries to repair the long chain",
        adjacency_ratio * 100,
        changed,
    )
    return copied


def _graph_shape_ok(value: object, expected_chapter_ids: set[str] | None = None) -> bool:
    """Ollama's schema constraint should guarantee this shape, but a valid-
    JSON-wrong-shape reply must degrade to the chronological fallback, not
    crash assembly and fail the job."""
    if not isinstance(value, dict):
        return False
    for key in ("chapters", "references"):
        entries = value.get(key, [])
        if not isinstance(entries, list) or not all(isinstance(e, dict) for e in entries):
            return False
    if not isinstance(value.get("splits", []), list):
        return False
    if expected_chapter_ids is not None:
        chapter_ids = [entry.get("id") for entry in value.get("chapters", [])]
        complete = len(chapter_ids) == len(expected_chapter_ids)
        complete = complete and set(chapter_ids) == expected_chapter_ids
        if not complete:
            return False
    return True


async def _graph_pass(
    llm: LlmClient,
    model: str,
    num_ctx: int,
    temperature: float,
    user: str,
    output_language: OutputLanguage | None,
    max_output_tokens: int,
    expected_chapter_ids: set[str],
) -> dict | None:
    for temp in [temperature, *RETRY_TEMPERATURES]:
        try:
            out = await llm.chat_json(
                model,
                system_prompt(output_language),
                user,
                SCHEMA,
                num_ctx=num_ctx,
                temperature=temp,
                max_output_tokens=max_output_tokens,
            )
        except LlmOutputError as e:
            log.warning("tree graph pass degenerated at temp %.1f: %s", temp, e)
            continue
        if _graph_shape_ok(out, expected_chapter_ids):
            return out
        log.warning("tree graph pass returned a malformed or incomplete shape at temp %.1f", temp)
    return None


async def _candidate_link_pass(
    llm: LlmClient,
    model: str,
    num_ctx: int,
    flat: list[FlatChapter],
    candidates: list[tuple[str, str, float]],
    output_language: OutputLanguage | None,
) -> list[dict]:
    try:
        out = await llm.chat_json(
            model,
            candidate_link_system_prompt(output_language),
            _candidate_link_user_content(flat, candidates),
            CANDIDATE_LINK_SCHEMA,
            num_ctx=num_ctx,
            temperature=0.1,
            max_output_tokens=CANDIDATE_LINK_OUTPUT_TOKENS,
        )
    except (LlmOutputError, ModelMissingError) as e:
        log.warning("tree candidate-link pass degenerated: %s", e)
        return []
    if not isinstance(out, dict) or not isinstance(out.get("links"), list):
        log.warning("tree candidate-link pass returned a malformed shape")
        return []
    return [link for link in out["links"] if isinstance(link, dict)]


def _apply_candidate_links(
    graph: dict,
    candidates: list[tuple[str, str, float]],
    links: list[dict],
) -> dict:
    expected = {(later, earlier) for earlier, later, _ in candidates[:MAX_CANDIDATE_LINKS]}
    copied = {
        **graph,
        "chapters": [dict(entry) for entry in graph["chapters"]],
        "references": [dict(entry) for entry in graph.get("references", [])],
    }
    rows = {entry.get("id"): entry for entry in copied["chapters"]}
    for link in links:
        later, earlier = link.get("later"), link.get("earlier")
        kind = link.get("kind")
        if (later, earlier) not in expected or later not in rows:
            continue
        label = str(link.get("label", ""))[:80]
        if kind == "continuation":
            rows[later]["continues"] = earlier
            rows[later]["revisit_of"] = ""
            rows[later]["label"] = label
        elif kind == "revisit":
            rows[later]["continues"] = ""
            rows[later]["revisit_of"] = earlier
            rows[later]["label"] = label
        elif kind == "reference":
            copied["references"].append({"src": later, "dst": earlier, "label": label})
    return copied


def _segment_texts(ctx: JobContext) -> dict[str, tuple[float, float, str]]:
    if not ctx.paths.merged.exists():
        return {}
    merged = MergedTranscript.model_validate(json.loads(ctx.paths.merged.read_text()))
    return {s.id: (s.t0, s.t1, f"{s.speaker}: {s.text}") for s in merged.segments}


async def _split_pass(
    llm: LlmClient,
    model: str,
    num_ctx: int,
    chapter: Chapter,
    segments: dict[str, tuple[float, float, str]],
    output_language: OutputLanguage | None,
) -> list[dict]:
    known = [(bid, *segments[bid]) for bid in chapter.block_ids if bid in segments]
    if len(known) < 2:
        return []
    user = f"Chapter: {chapter.title}\nBlocks:\n" + "\n".join(
        f"[{bid}] ({t0:.0f}s–{t1:.0f}s) {text}" for bid, t0, t1, text in known
    )
    try:
        out = await llm.chat_json(
            model,
            split_system_prompt(output_language),
            user,
            SPLIT_SCHEMA,
            num_ctx=num_ctx,
            temperature=0.2,
        )
    except LlmOutputError as e:
        log.warning("tree split pass for %s degenerated: %s", chapter.id, e)
        return []
    if not isinstance(out, dict) or not isinstance(out.get("parts", []), list):
        log.warning("tree split pass for %s returned a malformed shape", chapter.id)
        return []
    spans = {bid: (t0, t1) for bid, t0, t1, _ in known}
    parts = []
    for p in out.get("parts", []):
        if not isinstance(p, dict) or not isinstance(p.get("unit_ids", []), list):
            return []
        ids = [u for u in p.get("unit_ids", []) if u in spans]
        if not ids:
            return []
        parts.append(
            {
                "title": p.get("title", ""),
                "one_liner": p.get("one_liner", ""),
                "block_ids": ids,
                "t0": min(spans[u][0] for u in ids),
                "t1": max(spans[u][1] for u in ids),
                "grows_from_previous": bool(p.get("grows_from_previous")),
            }
        )
    return parts


async def _run(ctx: JobContext, kind: str) -> None:
    cfg = ctx.config.steps.tree
    if not cfg.enabled:
        log.info("tree_%s %s: disabled, skipping", kind, ctx.recording_id)
        return
    model = ctx.params.get("model", cfg.model)
    llm: LlmClient = ctx.params.get("llm", ctx.queue.llm)
    rec = await ctx.db.get_recording(ctx.recording_id)
    output_language: OutputLanguage | None = rec.output_language if rec else None

    summary = _load_summary(ctx, kind)
    flat = flatten_summary(summary) if summary else []
    if not flat:
        log.info("tree_%s %s: no chapters yet, skipping", kind, ctx.recording_id)
        return

    start = datetime.now()
    candidates: list[tuple[str, str, float]] = []
    if kind == "final":
        try:
            vectors = {
                c.id: await llm.embed(
                    cfg.embed_model, cfg.embed_document_prefix + f"{c.title}\n{c.summary}"[:2000]
                )
                for _, c in flat
            }
            await ctx.db.replace_chapter_embeddings(ctx.recording_id, cfg.embed_model, vectors)
            candidates = candidate_pairs(vectors, flat, cfg.candidate_threshold, cfg.max_candidates)
        except ModelMissingError as e:
            # Embeddings are hints + future cross-recording links — never fatal.
            log.warning("tree_final %s: embed model missing (%s), continuing", ctx.recording_id, e)
        except Exception:  # noqa: BLE001 — hint machinery must not kill the tree
            log.exception("tree_final %s: embedding pass failed, continuing", ctx.recording_id)

    try:
        graph = await _graph_pass(
            llm,
            model,
            cfg.num_ctx,
            cfg.temperature,
            _graph_user_content(flat, candidates),
            output_language,
            _graph_output_tokens(len(flat), cfg.max_output_tokens),
            {c.id for _, c in flat},
        )
    except ModelMissingError as e:
        raise BlockedError(f"{e} — run scripts/pull-models.sh") from e

    provenance = Provenance(engine="llm", model=model, prompt_version=PROMPT_VERSION)
    if output_language is not None:
        provenance.params["output_language"] = output_language
    if graph is None:
        tree = fallback_tree(flat, _recording_title(ctx), kind, provenance)
    else:
        graph = _repair_topic_boundaries(flat, graph)
        if kind == "final" and candidates:
            links = await _candidate_link_pass(
                llm, model, cfg.num_ctx, flat, candidates, output_language
            )
            graph = _apply_candidate_links(graph, candidates, links)
        splits: dict[str, list[dict]] = {}
        if kind == "final":
            segments = _segment_texts(ctx)
            chapters = {c.id: c for _, c in flat}
            for cid in list(dict.fromkeys(graph.get("splits", [])))[: cfg.max_splits]:
                if cid not in chapters:
                    continue
                try:
                    parts = await _split_pass(
                        llm, model, cfg.num_ctx, chapters[cid], segments, output_language
                    )
                except ModelMissingError as e:
                    raise BlockedError(f"{e} — run scripts/pull-models.sh") from e
                if len(parts) >= 2:
                    splits[cid] = parts
        tree = assemble_tree(flat, graph, splits, _recording_title(ctx), kind, provenance)

    wall = (datetime.now() - start).total_seconds()
    tree.provenance.wall_s = round(wall, 3)
    tree.provenance.finished_at = datetime.now().isoformat(timespec="seconds")

    audio_s = max(c.t1 for _, c in flat) - min(c.t0 for _, c in flat)
    if audio_s > 0:
        await ctx.queue.record_rtf(ctx, engine="llm", model=model, wall_s=wall, audio_s=audio_s)

    # Publish last, in one sync step: a user cancel can only interrupt an
    # await, so an aborted run leaves the previous tree untouched.
    atomic_write_json(ctx.paths.tree(kind, slugify(model)), tree.model_dump())


async def run_preliminary(ctx: JobContext) -> None:
    await _run(ctx, "preliminary")


async def run_final(ctx: JobContext) -> None:
    await _run(ctx, "final")
