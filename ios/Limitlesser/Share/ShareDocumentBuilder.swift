import Foundation

/// Builds the shareable document from a cached timeline (pure, unit-tested).
enum ShareDocumentBuilder {
    private struct Paragraph {
        let id: String
        let t0: Double
        let speaker: String?
        let text: String
    }

    static func document(timeline: TimelineDTO, options: ShareOptions) -> ShareDocument {
        var blocks: [ShareDocument.Block] = []
        if options.includeSummary, let overview = timeline.overview, !overview.summary.isEmpty {
            blocks.append(.heading(level: 2, text: "Summary"))
            blocks.append(.paragraph(speaker: nil, text: overview.summary))
            if !overview.highlights.isEmpty {
                blocks.append(.heading(level: 2, text: "Key Points"))
                blocks.append(.bullets(overview.highlights))
            }
        }
        if options.includeChapters {
            let transcriptParagraphs = options.includeTranscript
                ? paragraphs(timeline: timeline, variant: options.transcriptVariant)
                : nil
            if timeline.topics.isEmpty, options.includeTranscript {
                blocks.append(contentsOf: flatTranscriptBlocks(
                    timeline: timeline, options: options
                ))
            } else {
                blocks.append(contentsOf: chapterBlocks(
                    timeline: timeline, paragraphs: transcriptParagraphs
                ))
            }
        } else if options.includeTranscript {
            blocks.append(contentsOf: flatTranscriptBlocks(timeline: timeline, options: options))
        }
        return ShareDocument(
            title: timeline.recording.title.isEmpty ? "Recording" : timeline.recording.title,
            subtitle: subtitle(recording: timeline.recording),
            blocks: blocks
        )
    }

    static func durationText(_ seconds: Double) -> String {
        let total = Int(seconds)
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    static func subtitle(recording: RecordingDTO) -> String {
        // Same parser the library rows use — server dates carry no timezone.
        var parts: [String] = [RecordingRow.displayDate(recording.createdAt)]
        if let duration = recording.durationS, duration > 0 {
            parts.append("Duration: \(durationText(duration))")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Transcript

    private static func flatTranscriptBlocks(
        timeline: TimelineDTO, options: ShareOptions
    ) -> [ShareDocument.Block] {
        let paragraphs = paragraphs(timeline: timeline, variant: options.transcriptVariant)
        guard !paragraphs.isEmpty else { return [] }
        return [.heading(level: 2, text: "Transcript")] + paragraphBlocks(paragraphs)
    }

    private static func chapterBlocks(
        timeline: TimelineDTO, paragraphs: [Paragraph]?
    ) -> [ShareDocument.Block] {
        // A paragraph belongs to the chapter listing its id; ids no chapter
        // claims fall back to the chapter covering their start time.
        let claimed = Set(timeline.topics.flatMap(\.chapters).flatMap(\.blockIDs))
        var blocks: [ShareDocument.Block] = []
        for topic in timeline.topics {
            blocks.append(.heading(level: 2, text: topic.title))
            let oneLiner = topic.oneLiner.trimmingCharacters(in: .whitespacesAndNewlines)
            if !oneLiner.isEmpty {
                blocks.append(.paragraph(speaker: nil, text: oneLiner))
            }
            for chapter in topic.chapters {
                var title = chapter.title
                if paragraphs != nil {
                    let range = "\(durationText(chapter.t0))–\(durationText(chapter.t1))"
                    title += " — \(range)"
                }
                blocks.append(.heading(level: 3, text: title))
                let summary = chapter.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                if !summary.isEmpty {
                    blocks.append(.paragraph(speaker: nil, text: summary))
                }
                if let paragraphs {
                    let inChapter = paragraphs.filter { paragraph in
                        chapter.blockIDs.contains(paragraph.id)
                            || (!claimed.contains(paragraph.id)
                                && paragraph.t0 >= chapter.t0 && paragraph.t0 < chapter.t1)
                    }
                    blocks.append(contentsOf: paragraphBlocks(inChapter))
                }
            }
        }
        return blocks
    }

    private static func paragraphs(
        timeline: TimelineDTO, variant: ShareOptions.TranscriptVariant
    ) -> [Paragraph] {
        func chosen(_ text: String, _ original: String?) -> String {
            variant == .raw ? (original ?? text) : text
        }
        let model = TimelineModel(timeline: timeline)
        if !timeline.mergedSegments.isEmpty {
            return timeline.mergedSegments.map { segment in
                Paragraph(
                    id: segment.id, t0: segment.t0,
                    speaker: model.speakerLabel(segment.speaker),
                    text: chosen(segment.text, segment.originalText)
                )
            }
        }
        if !timeline.blocks.isEmpty {
            return timeline.blocks.values.sorted { $0.t0 < $1.t0 }.map { block in
                Paragraph(
                    id: block.id, t0: block.t0, speaker: nil,
                    text: chosen(block.text, block.originalText)
                )
            }
        }
        return timeline.liveSegments.map { segment in
            Paragraph(id: segment.id, t0: segment.t0, speaker: nil, text: segment.text)
        }
    }

    /// Consecutive same-speaker paragraphs carry the name only once.
    private static func paragraphBlocks(_ paragraphs: [Paragraph]) -> [ShareDocument.Block] {
        var blocks: [ShareDocument.Block] = []
        var lastSpeaker: String?
        for paragraph in paragraphs {
            let trimmed = paragraph.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let speaker = paragraph.speaker == lastSpeaker ? nil : paragraph.speaker
            blocks.append(.paragraph(speaker: speaker, text: trimmed))
            lastSpeaker = paragraph.speaker ?? lastSpeaker
        }
        return blocks
    }
}
