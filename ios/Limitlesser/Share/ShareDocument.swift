import Foundation

/// What the user picked in the share sheet's content section.
struct ShareOptions: Equatable, Sendable {
    enum TranscriptVariant: String, Equatable, Sendable {
        case raw, polished
    }

    var includeTranscript = true
    var transcriptVariant: TranscriptVariant = .polished
    var includeChapters = true
    var includeSummary = true

    var includesAnyText: Bool {
        includeTranscript || includeChapters || includeSummary
    }
}

struct ShareContentAvailability: Equatable, Sendable {
    let hasTranscript: Bool
    let hasChapters: Bool
    let hasSummary: Bool

    init(timeline: TimelineDTO) {
        hasTranscript = !timeline.mergedSegments.isEmpty
            || !timeline.blocks.isEmpty
            || !timeline.liveSegments.isEmpty
        hasChapters = !timeline.topics.isEmpty
        hasSummary = !(timeline.overview?.summary.isEmpty ?? true)
    }

    func canShare(options: ShareOptions) -> Bool {
        (options.includeTranscript && hasTranscript)
            || (options.includeChapters && hasChapters)
            || (options.includeSummary && hasSummary)
    }
}

/// Renderer-agnostic share content: what to say, not how to format it.
struct ShareDocument: Equatable {
    enum Block: Equatable {
        case heading(level: Int, text: String)
        case paragraph(speaker: String?, text: String)
        case bullets([String])
    }

    var title: String
    var subtitle: String
    var blocks: [Block]
}
