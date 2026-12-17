@testable import Limitlesser
import XCTest

final class ShareDocumentBuilderTests: XCTestCase {
    /// One topic, two chapters, two speakers (one named, one label-only).
    private func makeTimeline(
        mergedSegments: [MergedSegmentDTO]? = nil,
        blocks: [String: PolishBlockDTO] = [:],
        topics: [TopicDTO]? = nil,
        overview: OverviewDTO? = OverviewDTO(summary: "Quick sync.", highlights: ["One", "Two"])
    ) -> TimelineDTO {
        let recording = RecordingDTO(
            id: "rec-1", title: "Standup", createdAt: "2026-08-09T10:00:00+00:00",
            status: "done", durationS: 125, languageHint: "en", liveEngine: "mac_batch",
            jobsDone: nil, jobsTotal: nil, blocked: nil, failed: nil, stages: nil,
            speakers: nil, folderId: nil, folder: nil, folderIcon: nil
        )
        let merged = mergedSegments ?? [
            MergedSegmentDTO(
                id: "m1", t0: 0, t1: 10, speaker: "SPEAKER_00",
                text: "Hello polished.", originalText: "hello raw"
            ),
            MergedSegmentDTO(
                id: "m2", t0: 10, t1: 20, speaker: "SPEAKER_00",
                text: "Still Alex.", originalText: nil
            ),
            MergedSegmentDTO(
                id: "m3", t0: 60, t1: 70, speaker: "SPEAKER_01",
                text: "Bob here.", originalText: "bob raw"
            ),
        ]
        let defaultTopics = [
            TopicDTO(
                id: "t1", title: "Weekly Sync", originalTitle: nil,
                oneLiner: "Weekly status and decisions.", t0: 0, t1: 70,
                chapters: [
                    ChapterDTO(
                        id: "c1", title: "Kickoff", originalTitle: nil, summary: "Opened the meeting.",
                        originalSummary: nil, t0: 0, t1: 60, blockIDs: ["m1", "m2"]
                    ),
                    ChapterDTO(
                        id: "c2", title: "Updates", originalTitle: nil, summary: "Shared team progress.",
                        originalSummary: nil, t0: 60, t1: 70, blockIDs: ["m3"]
                    ),
                ]
            ),
        ]
        return TimelineDTO(
            recording: recording, stages: [], summaryKind: "final",
            topics: topics ?? defaultTopics, blocks: blocks,
            liveSegments: [], mergedSegments: merged,
            speakers: [
                SpeakerAssignmentDTO(
                    label: "SPEAKER_00", speakerId: "sp-a", name: "Alex",
                    similarity: nil, durationS: nil, color: nil
                ),
            ],
            overview: overview, highlights: nil
        )
    }

    func testChapteredTranscriptWithSpeakersAndSummary() {
        let doc = ShareDocumentBuilder.document(timeline: makeTimeline(), options: ShareOptions())
        XCTAssertEqual(doc.title, "Standup")
        XCTAssertTrue(doc.subtitle.hasSuffix("Duration: 2:05"))
        XCTAssertFalse(doc.subtitle.hasPrefix("Duration:"), "date must precede the duration")
        XCTAssertEqual(doc.blocks, [
            .heading(level: 2, text: "Summary"),
            .paragraph(speaker: nil, text: "Quick sync."),
            .heading(level: 2, text: "Key Points"),
            .bullets(["One", "Two"]),
            .heading(level: 2, text: "Weekly Sync"),
            .paragraph(speaker: nil, text: "Weekly status and decisions."),
            .heading(level: 3, text: "Kickoff — 0:00–1:00"),
            .paragraph(speaker: nil, text: "Opened the meeting."),
            .paragraph(speaker: "Alex", text: "Hello polished."),
            .paragraph(speaker: nil, text: "Still Alex."), // same speaker: no repeat
            .heading(level: 3, text: "Updates — 1:00–1:10"),
            .paragraph(speaker: nil, text: "Shared team progress."),
            .paragraph(speaker: "Speaker 1", text: "Bob here."), // unnamed: label fallback
        ])
    }

    func testChaptersOnlyExportsHierarchySummariesWithoutTranscriptMetadata() {
        var options = ShareOptions()
        options.includeTranscript = false
        options.includeSummary = false

        let doc = ShareDocumentBuilder.document(timeline: makeTimeline(), options: options)

        XCTAssertEqual(doc.blocks, [
            .heading(level: 2, text: "Weekly Sync"),
            .paragraph(speaker: nil, text: "Weekly status and decisions."),
            .heading(level: 3, text: "Kickoff"),
            .paragraph(speaker: nil, text: "Opened the meeting."),
            .heading(level: 3, text: "Updates"),
            .paragraph(speaker: nil, text: "Shared team progress."),
        ])
        XCTAssertFalse(doc.blocks.contains { block in
            if case let .paragraph(speaker, text) = block {
                return speaker != nil || text.contains("Hello polished")
            }
            return false
        })
    }

    func testRawVariantUsesOriginalText() {
        var options = ShareOptions()
        options.transcriptVariant = .raw
        options.includeSummary = false
        let doc = ShareDocumentBuilder.document(timeline: makeTimeline(), options: options)
        XCTAssertTrue(doc.blocks.contains(.paragraph(speaker: "Alex", text: "hello raw")))
        // No originalText on m2: falls back to polished text.
        XCTAssertTrue(doc.blocks.contains(.paragraph(speaker: nil, text: "Still Alex.")))
    }

    func testFlatTranscriptWhenChaptersOff() {
        var options = ShareOptions()
        options.includeChapters = false
        options.includeSummary = false
        let doc = ShareDocumentBuilder.document(timeline: makeTimeline(), options: options)
        XCTAssertEqual(doc.blocks.first, .heading(level: 2, text: "Transcript"))
        XCTAssertFalse(doc.blocks.contains { block in
            if case .heading(3, _) = block {
                return true
            }
            return false
        })
    }

    func testSummaryOnly() {
        var options = ShareOptions()
        options.includeTranscript = false
        options.includeChapters = false
        let doc = ShareDocumentBuilder.document(timeline: makeTimeline(), options: options)
        XCTAssertEqual(doc.blocks.count, 4)
        XCTAssertEqual(doc.blocks.first, .heading(level: 2, text: "Summary"))
    }

    func testPolishBlockFallbackWithoutMergedSegments() {
        let blocks = [
            "b1": PolishBlockDTO(
                id: "b1", t0: 0, t1: 10, text: "Block one.", originalText: nil,
                sourceSegmentIDs: [], model: "m", speakerName: nil, speakerHex: nil
            ),
        ]
        var options = ShareOptions()
        options.includeSummary = false
        options.includeChapters = false
        let doc = ShareDocumentBuilder.document(
            timeline: makeTimeline(mergedSegments: [], blocks: blocks, topics: []),
            options: options
        )
        XCTAssertTrue(doc.blocks.contains(.paragraph(speaker: nil, text: "Block one.")))
    }

    func testBlankTopicAndChapterSummariesAreOmittedWhileHeadingsRemain() {
        let topics = [
            TopicDTO(
                id: "t1", title: "Weekly Sync", originalTitle: nil, oneLiner: " \n ", t0: 0, t1: 70,
                chapters: [
                    ChapterDTO(
                        id: "c1", title: "Kickoff", originalTitle: nil, summary: " ",
                        originalSummary: nil, t0: 0, t1: 60, blockIDs: []
                    ),
                ]
            ),
        ]
        var options = ShareOptions()
        options.includeTranscript = false
        options.includeSummary = false

        let doc = ShareDocumentBuilder.document(timeline: makeTimeline(topics: topics), options: options)

        XCTAssertEqual(doc.blocks, [
            .heading(level: 2, text: "Weekly Sync"),
            .heading(level: 3, text: "Kickoff"),
        ])
    }

    func testChaptersFallsBackToFlatTranscriptWhenTopicsAreMissing() {
        var options = ShareOptions()
        options.includeSummary = false

        let doc = ShareDocumentBuilder.document(timeline: makeTimeline(topics: []), options: options)

        XCTAssertEqual(doc.blocks.first, .heading(level: 2, text: "Transcript"))
    }

    func testChapterSelectionParticipatesInTextAndDataAvailability() {
        var options = ShareOptions()
        options.includeTranscript = false
        options.includeSummary = false
        XCTAssertTrue(options.includesAnyText)
        XCTAssertTrue(ShareContentAvailability(timeline: makeTimeline()).canShare(options: options))
    }

    func testChaptersAloneCannotShareWhenTopicsAreMissing() {
        var options = ShareOptions()
        options.includeTranscript = false
        options.includeSummary = false

        XCTAssertFalse(ShareContentAvailability(timeline: makeTimeline(topics: []))
            .canShare(options: options))
    }

    func testAudioTransitionRestoresCompleteOptionsIncludingChapters() {
        var original = ShareOptions()
        original.includeTranscript = false
        original.includeChapters = false
        original.includeSummary = true
        original.transcriptVariant = .raw

        let audioEnabled = ShareOptionsTransition.audio(
            enabled: true, options: original, stashedOptions: nil
        )
        XCTAssertEqual(audioEnabled.options, ShareOptions(
            includeTranscript: false, transcriptVariant: .raw,
            includeChapters: false, includeSummary: false
        ))
        XCTAssertEqual(audioEnabled.stashedOptions, original)

        let audioDisabled = ShareOptionsTransition.audio(
            enabled: false,
            options: audioEnabled.options,
            stashedOptions: audioEnabled.stashedOptions
        )
        XCTAssertEqual(audioDisabled.options, original)
        XCTAssertNil(audioDisabled.stashedOptions)
        XCTAssertFalse(audioDisabled.options.includeChapters)
    }

    func testDeveloperZipTransitionRestoresCompleteOptionsIncludingChapters() {
        var original = ShareOptions()
        original.includeTranscript = false
        original.includeChapters = false
        original.includeSummary = true
        original.transcriptVariant = .raw

        let zipEnabled = ShareOptionsTransition.developerZip(
            enabled: true, options: original, stashedOptions: nil
        )
        XCTAssertEqual(zipEnabled.options, ShareOptions())
        XCTAssertEqual(zipEnabled.stashedOptions, original)

        let zipDisabled = ShareOptionsTransition.developerZip(
            enabled: false,
            options: zipEnabled.options,
            stashedOptions: zipEnabled.stashedOptions
        )
        XCTAssertEqual(zipDisabled.options, original)
        XCTAssertNil(zipDisabled.stashedOptions)
        XCTAssertFalse(zipDisabled.options.includeChapters)
    }

    func testDurationText() {
        XCTAssertEqual(ShareDocumentBuilder.durationText(65), "1:05")
        XCTAssertEqual(ShareDocumentBuilder.durationText(3665), "1:01:05")
    }
}
