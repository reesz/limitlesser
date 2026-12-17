import Foundation

// Codable mirrors of the server's artifact schemas (server/src/limitlesser/models.py).
// Field names are the wire contract — change only together with the server.

/// The signed-in account, resolved server-side from the bearer key.
struct MeDTO: Codable, Sendable {
    let id: Int?
    let displayName: String
    let isAdmin: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
        case isAdmin = "is_admin"
    }
}

struct LiveSegmentDTO: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let t0: Double
    let t1: Double
    var text: String
    var isFinal: Bool
    var conf: Double?
    let engine: String
    let ts: String

    enum CodingKeys: String, CodingKey {
        case id, t0, t1, text, conf, engine, ts
        case isFinal = "final"
    }
}

struct PolishBlockDTO: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let t0: Double
    let t1: Double
    var text: String
    var originalText: String?
    let sourceSegmentIDs: [String]
    let model: String
    /// Display-only fields for merged-transcript pseudo blocks (never on the
    /// wire): the speaker's name and label color, rendered bold in front.
    var speakerName: String?
    var speakerHex: String?
    /// Raw current label and (when overridden) the generated label — carried
    /// so paragraph menus can reassign/reset without a segment lookup.
    var speakerRawLabel: String?
    var speakerOriginalLabel: String?

    enum CodingKeys: String, CodingKey {
        case id, t0, t1, text, model
        case originalText = "original_text"
        case sourceSegmentIDs = "source_segment_ids"
    }
}

struct ChapterDTO: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var title: String
    var originalTitle: String?
    var summary: String
    var originalSummary: String?
    let t0: Double
    let t1: Double
    let blockIDs: [String]

    enum CodingKeys: String, CodingKey {
        case id, title, summary, t0, t1
        case originalTitle = "original_title"
        case originalSummary = "original_summary"
        case blockIDs = "block_ids"
    }
}

struct TopicDTO: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var title: String
    var originalTitle: String?
    var oneLiner: String
    var originalOneLiner: String?
    let t0: Double
    let t1: Double
    var chapters: [ChapterDTO]

    enum CodingKeys: String, CodingKey {
        case id, title, t0, t1, chapters
        case originalTitle = "original_title"
        case oneLiner = "one_liner"
        case originalOneLiner = "original_one_liner"
    }
}

struct MergedSegmentDTO: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let t0: Double
    let t1: Double
    var speaker: String
    var originalSpeaker: String?
    var text: String
    var originalText: String?

    enum CodingKeys: String, CodingKey {
        case id, t0, t1, speaker, text
        case originalSpeaker = "original_speaker"
        case originalText = "original_text"
    }
}

struct StageStatusDTO: Codable, Equatable, Sendable, Identifiable {
    let stage: String
    let state: String
    let etaS: Double?
    /// Seconds this stage has been running (running state only) — drives the
    /// time-based progress ring against etaS.
    var runningS: Double?
    /// True for user-triggered (re)generation jobs — the settings sheet's
    /// busy/stop affordance keys on this, never on the initial pipeline.
    var forced: Bool?
    let error: String?
    let blockedReason: String?

    var id: String {
        stage
    }

    enum CodingKeys: String, CodingKey {
        case stage, state, error
        case etaS = "eta_s"
        case runningS = "running_s"
        case blockedReason = "blocked_reason"
    }
}

/// A detected voice in one recording, possibly linked to a recurring speaker.
struct SpeakerAssignmentDTO: Codable, Identifiable, Equatable, Sendable {
    let label: String
    let speakerId: String?
    let name: String?
    let similarity: Double?
    let durationS: Double?
    var color: String?
    /// Speaker identity v2: a match too weak to link is offered for confirmation.
    var suggestedSpeakerId: String?
    var suggestedName: String?
    var suggestedSimilarity: Double?
    var agreement: Double?
    /// "human" (named/assigned by the user), "auto" (linked by the rules),
    /// "claim" (split out of a merged cluster), or nil when unassigned.
    var origin: String?
    var state: String?
    /// Speech density from the merge stage and the server's "Noise?" hint.
    var paragraphs: Int?
    var wordsPerSecond: Double?
    var fragmentShare: Double?
    var suspectNoise: Bool?
    var noiseKept: Int?

    var id: String {
        label
    }

    var isSuggested: Bool {
        speakerId == nil && suggestedSpeakerId != nil
    }

    var isNoise: Bool {
        state == "noise"
    }

    /// Nothing of this voice is left in the transcript (every paragraph
    /// silenced or handed to someone else): not shown anywhere.
    var isEmpty: Bool {
        state == "empty"
    }

    enum CodingKeys: String, CodingKey {
        case label, name, similarity, color, agreement, origin, state, paragraphs
        case speakerId = "speaker_id"
        case durationS = "duration_s"
        case suggestedSpeakerId = "suggested_speaker_id"
        case suggestedName = "suggested_name"
        case suggestedSimilarity = "suggested_similarity"
        case wordsPerSecond = "words_per_second"
        case fragmentShare = "fragment_share"
        case suspectNoise = "suspect_noise"
        case noiseKept = "noise_kept"
    }
}

/// A recurring speaker from the server-side registry.
struct SpeakerDTO: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let recordings: Int?
    let totalS: Double?
    var color: String?

    enum CodingKeys: String, CodingKey {
        case id, name, recordings, color
        case totalS = "total_s"
    }
}

struct SpeakerListDTO: Codable, Sendable {
    let speakers: [SpeakerDTO]
}

struct RecordingDTO: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var title: String
    let createdAt: String
    var status: String
    var durationS: Double?
    let languageHint: String?
    var outputLanguage: String?
    let liveEngine: String?
    var jobsDone: Int?
    var jobsTotal: Int?
    var blocked: Bool?
    var failed: Bool?
    var stages: [StageStatusDTO]?
    var speakers: [SpeakerAssignmentDTO]?
    var folderId: String?
    var folder: String?
    var folderIcon: String?

    enum CodingKeys: String, CodingKey {
        case id, title, status, blocked, failed, stages, speakers, folder
        case createdAt = "created_at"
        case durationS = "duration_s"
        case languageHint = "language_hint"
        case outputLanguage = "output_language"
        case liveEngine = "live_engine"
        case jobsDone = "jobs_done"
        case jobsTotal = "jobs_total"
        case folderId = "folder_id"
        case folderIcon = "folder_icon"
    }
}

/// A library folder — recordings carry at most one.
struct FolderDTO: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let recordings: Int?
    var icon: String?
}

struct FolderListDTO: Codable, Sendable {
    let folders: [FolderDTO]
}

struct RecordingListDTO: Codable, Sendable {
    let recordings: [RecordingDTO]
}

/// General conversation summary: short gist plus the most important points.
struct OverviewDTO: Codable, Equatable, Sendable {
    let summary: String
    var originalSummary: String?
    let highlights: [String]
    var highlightItems: [OverviewHighlightDTO]?

    /// Rich key points; falls back to plain highlights from an older server.
    var keyPoints: [OverviewHighlightDTO] {
        highlightItems ?? highlights.enumerated().map {
            OverviewHighlightDTO(id: "kp-\($0.offset + 1)", text: $0.element)
        }
    }

    enum CodingKeys: String, CodingKey {
        case summary, highlights
        case originalSummary = "original_summary"
        case highlightItems = "highlight_items"
    }
}

/// One overview key point; deleted ones stay listed so they can be restored.
struct OverviewHighlightDTO: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var text: String
    var originalText: String?
    var deleted: Bool?

    enum CodingKeys: String, CodingKey {
        case id, text, deleted
        case originalText = "original_text"
    }
}

/// A moment marked during recording — just a timestamp; the chapter/line it
/// falls into is resolved against whatever structure exists right now.
struct HighlightDTO: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let t: Double
    let clientHighlightID: String?

    enum CodingKeys: String, CodingKey {
        case id, t
        case clientHighlightID = "client_highlight_id"
    }
}

/// One node of the conversation tree. Chapter nodes mirror chapters (title
/// resolved through them so edits flow in); >1 ref/span when a continuation
/// was merged back into its origin.
struct TreeNodeDTO: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let kind: NodeKind
    let refChapterIDs: [String]
    let title: String
    let oneLiner: String
    let spans: [[Double]]
    let blockIDs: [String]

    enum NodeKind: String, Codable, Sendable {
        case root, chapter, subchapter
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, title, spans
        case refChapterIDs = "ref_chapter_ids"
        case oneLiner = "one_liner"
        case blockIDs = "block_ids"
    }
}

struct TreeEdgeDTO: Codable, Identifiable, Equatable, Sendable {
    let src: String
    let dst: String
    let kind: EdgeKind
    let label: String

    enum EdgeKind: String, Codable, Sendable {
        case branch, loopback, reference
    }

    var id: String {
        "\(src)->\(dst)/\(kind.rawValue)"
    }

    enum CodingKeys: String, CodingKey {
        case src, dst, kind, label
    }
}

/// Branch/loopback/reference graph over one recording's chapters.
struct TreeDTO: Codable, Equatable, Sendable {
    let kind: String
    let degraded: Bool
    let nodes: [TreeNodeDTO]
    let edges: [TreeEdgeDTO]
}

struct TimelineDTO: Codable, Sendable {
    let recording: RecordingDTO
    let stages: [StageStatusDTO]
    let summaryKind: String?
    let topics: [TopicDTO]
    let blocks: [String: PolishBlockDTO]
    let liveSegments: [LiveSegmentDTO]
    var mergedSegments: [MergedSegmentDTO]
    var speakers: [SpeakerAssignmentDTO]?
    var overview: OverviewDTO?
    var highlights: [HighlightDTO]?
    var tree: TreeDTO?

    enum CodingKeys: String, CodingKey {
        case recording, stages, topics, blocks, speakers, overview, highlights, tree
        case summaryKind = "summary_kind"
        case liveSegments = "live_segments"
        case mergedSegments = "merged_segments"
    }
}

struct EditDTO: Codable, Sendable {
    let targetType: String
    let targetID: String
    let field: String
    let value: String

    enum CodingKeys: String, CodingKey {
        case field, value
        case targetType = "target_type"
        case targetID = "target_id"
    }
}

struct MetaDTO: Codable, Sendable {
    let id: String
    let status: String
}

struct SearchSegmentDTO: Codable, Identifiable, Sendable {
    let id: String
    let t0: Double
    let speaker: String?
    let snippet: String
}

struct SearchChapterDTO: Codable, Identifiable, Sendable {
    let id: String
    let title: String
    let t0: Double
    let t1: Double
    let matched: Bool
    let snippet: String?
    let segments: [SearchSegmentDTO]
}

struct SearchGroupDTO: Codable, Identifiable, Sendable {
    let recording: RecordingDTO
    let titleMatch: Bool
    let chapters: [SearchChapterDTO]
    /// Set on results from the embedding pass: related by meaning, not text.
    var semantic: Bool?
    var score: Double?
    var snippet: String?

    var id: String {
        recording.id
    }

    enum CodingKeys: String, CodingKey {
        case recording, chapters, semantic, score, snippet
        case titleMatch = "title_match"
    }
}

struct SearchResultsDTO: Codable, Sendable {
    let results: [SearchGroupDTO]
}

struct LlmHealthDTO: Codable, Sendable {
    let ok: Bool
    let backend: String
    let availableModels: [String]?
    let missingModels: [String]?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case ok, backend, error
        case availableModels = "available_models"
        case missingModels = "missing_models"
    }
}

struct EnginesDTO: Codable, Sendable {
    let live: [String]
    let asr: [String]
    let diarization: [String]
    let asrModels: [String]
    let llm: LlmHealthDTO

    enum CodingKeys: String, CodingKey {
        case live, asr, diarization, llm
        case asrModels = "asr_models"
    }
}

/// Pipeline config: keep loosely typed so new server fields never break the app.
struct PipelineConfigDTO: Codable, Sendable {
    var raw: JSONValue

    init(from decoder: Decoder) throws {
        raw = try JSONValue(from: decoder)
    }

    func encode(to encoder: Encoder) throws {
        try raw.encode(to: encoder)
    }

    subscript(path: String...) -> JSONValue? {
        var current: JSONValue? = raw
        for key in path {
            guard case let .object(dict) = current else { return nil }
            current = dict[key]
        }
        return current
    }
}

indirect enum JSONValue: Codable, Equatable, Sendable {
    case object([String: JSONValue])
    case array([JSONValue])
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            self = try .array(container.decode([JSONValue].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        }
    }

    var stringValue: String? {
        if case let .string(s) = self {
            s
        } else {
            nil
        }
    }

    var boolValue: Bool? {
        if case let .bool(b) = self {
            b
        } else {
            nil
        }
    }

    var numberValue: Double? {
        if case let .number(n) = self {
            n
        } else {
            nil
        }
    }
}
