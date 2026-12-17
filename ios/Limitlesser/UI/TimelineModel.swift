import Foundation

/// Pure cache recovery policy for a session whose visible detail snapshot is
/// temporarily missing while SwiftData continues to receive library updates.
enum SessionTimelineRecovery {
    struct Progress: Equatable {
        let status: String
        let jobsDone: Int
        let jobsTotal: Int
    }

    /// Prefer a valid cache revision; a missing or corrupt cache must never
    /// erase details that are already visible.
    static func adopt(
        cachedJSON: Data?,
        expectedRecordingID: String? = nil,
        preserving timeline: TimelineDTO?
    ) -> TimelineDTO? {
        decodedCache(cachedJSON, expectedRecordingID: expectedRecordingID) ?? timeline
    }

    static func decodedCache(
        _ cachedJSON: Data?,
        expectedRecordingID: String? = nil
    ) -> TimelineDTO? {
        guard let cachedJSON else { return nil }
        guard let timeline = try? JSONDecoder().decode(TimelineDTO.self, from: cachedJSON) else {
            return nil
        }
        guard expectedRecordingID == nil || timeline.recording.id == expectedRecordingID else {
            return nil
        }
        return timeline
    }

    /// Library state changes are recovery opportunities only while the view
    /// has no details to present. The caller performs one refresh per change.
    static func shouldRefresh(
        visibleTimeline: TimelineDTO?,
        previousProgress: Progress,
        currentProgress: Progress
    ) -> Bool {
        visibleTimeline == nil && previousProgress != currentProgress
    }
}

/// View-lifetime recovery coordination. It isolates the load-bearing cache
/// handoff and bounds progress-driven recovery work to one in-flight request.
@MainActor
final class SessionTimelineRecoveryController {
    private struct RecoveryRequest {
        let refresh: @MainActor () async -> Void
        let adopt: @MainActor () async -> Bool
        let detailsAreVisible: @MainActor () -> Bool
    }

    private var recoveryTask: Task<Void, Never>?
    private var pendingRecovery: RecoveryRequest?
    private var recoveryGeneration = 0

    var hasRecoveryInFlight: Bool {
        recoveryTask != nil
    }

    /// Returns only a newly decoded cache revision. Invalid cache data leaves
    /// the caller's visible timeline and receipt timestamp untouched.
    func cacheRevisionDidChange(
        cachedJSON: Data?,
        expectedRecordingID: String? = nil
    ) -> TimelineDTO? {
        SessionTimelineRecovery.decodedCache(
            cachedJSON,
            expectedRecordingID: expectedRecordingID
        )
    }

    func progressDidChange(
        visibleTimeline: TimelineDTO?,
        previousProgress: SessionTimelineRecovery.Progress,
        currentProgress: SessionTimelineRecovery.Progress,
        refresh: @escaping @MainActor () async -> Void,
        adopt: @escaping @MainActor () async -> Bool,
        detailsAreVisible: @escaping @MainActor () -> Bool = { false }
    ) {
        guard SessionTimelineRecovery.shouldRefresh(
            visibleTimeline: visibleTimeline,
            previousProgress: previousProgress,
            currentProgress: currentProgress
        )
        else { return }
        let request = RecoveryRequest(
            refresh: refresh,
            adopt: adopt,
            detailsAreVisible: detailsAreVisible
        )
        guard recoveryTask == nil else {
            pendingRecovery = request
            return
        }
        startRecovery(request)
    }

    private func startRecovery(_ initialRequest: RecoveryRequest) {
        recoveryGeneration += 1
        let generation = recoveryGeneration
        recoveryTask = Task { [weak self] in
            var request: RecoveryRequest? = initialRequest
            while let current = request {
                await current.refresh()
                guard !Task.isCancelled,
                      self?.recoveryGeneration == generation
                else { return }
                let adopted = await current.adopt()
                guard !Task.isCancelled,
                      self?.recoveryGeneration == generation
                else { return }
                if adopted || current.detailsAreVisible() {
                    self?.pendingRecovery = nil
                    break
                }
                request = self?.pendingRecovery
                self?.pendingRecovery = nil
            }
            self?.recoveryTask = nil
        }
    }

    func cancelRecovery() {
        recoveryGeneration += 1
        pendingRecovery = nil
        recoveryTask?.cancel()
        recoveryTask = nil
    }
}

/// The lifecycle surface used directly by `SessionView`'s cache, progress,
/// and disappearance handlers. It keeps the view's state updates in closures
/// while owning the recovery work that must not outlive the view.
@MainActor
final class SessionTimelineRecoveryLifecycle {
    struct ProgressCallbacks {
        let expectedRecordingID: String?
        let cachedJSON: @MainActor () -> Data?
        let detailsAreVisible: @MainActor () -> Bool
        let refresh: @MainActor () async -> Void
        let adopt: @MainActor (TimelineDTO) async -> Void

        init(
            expectedRecordingID: String? = nil,
            cachedJSON: @escaping @MainActor () -> Data?,
            detailsAreVisible: @escaping @MainActor () -> Bool = { false },
            refresh: @escaping @MainActor () async -> Void,
            adopt: @escaping @MainActor (TimelineDTO) async -> Void
        ) {
            self.expectedRecordingID = expectedRecordingID
            self.cachedJSON = cachedJSON
            self.detailsAreVisible = detailsAreVisible
            self.refresh = refresh
            self.adopt = adopt
        }
    }

    private let controller = SessionTimelineRecoveryController()
    private var cacheAdoptionTask: Task<Void, Never>?
    private var cacheAdoptionGeneration = 0

    func cacheRevisionDidChange(
        cachedJSON: Data?,
        expectedRecordingID: String? = nil,
        adopt: @escaping @MainActor (TimelineDTO) async -> Void
    ) {
        cacheAdoptionGeneration += 1
        cacheAdoptionTask?.cancel()
        cacheAdoptionTask = nil
        guard let cached = controller.cacheRevisionDidChange(
            cachedJSON: cachedJSON,
            expectedRecordingID: expectedRecordingID
        ) else { return }
        let generation = cacheAdoptionGeneration
        cacheAdoptionTask = Task { [weak self] in
            guard !Task.isCancelled,
                  self?.cacheAdoptionGeneration == generation
            else { return }
            await adopt(cached)
            guard !Task.isCancelled,
                  self?.cacheAdoptionGeneration == generation
            else { return }
            self?.cacheAdoptionTask = nil
        }
    }

    func progressDidChange(
        visibleTimeline: TimelineDTO?,
        previousProgress: SessionTimelineRecovery.Progress,
        currentProgress: SessionTimelineRecovery.Progress,
        callbacks: ProgressCallbacks
    ) {
        controller.progressDidChange(
            visibleTimeline: visibleTimeline,
            previousProgress: previousProgress,
            currentProgress: currentProgress,
            refresh: callbacks.refresh
        ) { [weak self] in
            guard let cached = self?.controller.cacheRevisionDidChange(
                cachedJSON: callbacks.cachedJSON(),
                expectedRecordingID: callbacks.expectedRecordingID
            ) else { return false }
            await callbacks.adopt(cached)
            return true
        } detailsAreVisible: {
            callbacks.detailsAreVisible()
        }
    }

    func disappeared() {
        cacheAdoptionGeneration += 1
        cacheAdoptionTask?.cancel()
        cacheAdoptionTask = nil
        controller.cancelRecovery()
    }
}

/// Truthful fallback while a recording exists locally but its server timeline
/// is not available yet (for example, while queued Pendant audio is uploading).
struct SessionPlaceholderPresentation: Equatable {
    enum Kind: Equatable {
        case pending
        case failure
        case unavailable
    }

    let title: String
    let message: String
    let technicalDetail: String?
    let kind: Kind

    static func make(
        recordingStatus: String?,
        pipelineStatus: String?,
        technicalDetail: String?,
        locale: Locale = .autoupdatingCurrent
    ) -> SessionPlaceholderPresentation {
        switch recordingStatus {
        case "awaiting_upload":
            .init(
                title: pipelineStatus ?? String(localized: "Waiting to upload", locale: locale),
                message: String(
                    localized: "Waiting to upload before processing can begin.", locale: locale
                ),
                technicalDetail: technicalDetail,
                kind: .pending
            )
        case "uploading", "recording":
            .init(
                title: pipelineStatus ?? String(localized: "Uploading", locale: locale),
                message: String(
                    localized: "Processing steps will appear after the upload finishes.", locale: locale
                ),
                technicalDetail: technicalDetail,
                kind: .pending
            )
        case "processing":
            .init(
                title: pipelineStatus ?? String(localized: "Processing on Mac", locale: locale),
                message: String(
                    localized: "Waiting for processing details from your Mac.", locale: locale
                ),
                technicalDetail: technicalDetail,
                kind: .pending
            )
        case "upload_error", "error":
            .init(
                title: pipelineStatus ?? String(localized: "Recording failed", locale: locale),
                message: String(
                    localized: "The recording cannot continue until this error is resolved.",
                    locale: locale
                ),
                technicalDetail: technicalDetail,
                kind: .failure
            )
        case "ready":
            .init(
                title: String(localized: "Details unavailable", locale: locale),
                message: String(
                    localized: "The recording is ready, but its details could not be loaded.",
                    locale: locale
                ),
                technicalDetail: technicalDetail,
                kind: .unavailable
            )
        default:
            .init(
                title: pipelineStatus ?? String(localized: "Recording unavailable", locale: locale),
                message: String(
                    localized: "The recording’s current processing state could not be loaded.",
                    locale: locale
                ),
                technicalDetail: technicalDetail,
                kind: .unavailable
            )
        }
    }
}

/// Pure presentation logic for the session drill-down (unit-tested).
struct TimelineModel {
    let timeline: TimelineDTO
    let locale: Locale

    init(timeline: TimelineDTO, locale: Locale = .autoupdatingCurrent) {
        self.timeline = timeline
        self.locale = locale
    }

    struct SpeakerGroup: Identifiable, Equatable {
        let id: String
        let labels: [String]
        let speakerId: String?
        let name: String?
        let similarity: Double?
        let durationS: Double?
        let color: String?
        var suggestedSpeakerId: String?
        var suggestedName: String?
        var suggestedSimilarity: Double?
        var origin: String?
        var state: String?
        var suspectNoise: Bool = false

        var primaryLabel: String {
            labels[0]
        }

        var isNoise: Bool {
            state == "noise"
        }

        var representative: SpeakerAssignmentDTO {
            SpeakerAssignmentDTO(
                label: primaryLabel,
                speakerId: speakerId,
                name: name,
                similarity: similarity,
                durationS: durationS,
                color: color,
                suggestedSpeakerId: suggestedSpeakerId,
                suggestedName: suggestedName,
                suggestedSimilarity: suggestedSimilarity,
                agreement: nil,
                origin: origin,
                state: state
                    ??
                    (speakerId != nil ? "linked" :
                        (suggestedSpeakerId != nil ? "suggested" : "unassigned")),
                suspectNoise: suspectNoise
            )
        }
    }

    struct StageRow: Identifiable, Equatable {
        let stage: String
        let state: String
        let etaText: String?
        let detail: String?
        /// Estimated total stage duration + how long it has run — the
        /// time-based progress ring for running stages.
        var etaS: Double?
        var runningS: Double?
        var id: String {
            stage
        }
    }

    var stageRows: [StageRow] {
        timeline.stages.map { stage in
            let noSpeakersDetected = stage.stage == "diarize"
                && stage.state == "done"
                && (timeline.speakers?.isEmpty ?? true)
            return StageRow(
                stage: Self.stageLabel(stage.stage, locale: locale),
                state: noSpeakersDetected ? "warning" : stage.state,
                etaText: stage.state == "done" ? nil : stage.etaS.map {
                    Self.etaText($0, locale: locale)
                },
                detail: noSpeakersDetected
                    ? String(localized: "No speakers detected", locale: locale)
                    : stage.blockedReason ?? stage.error,
                etaS: stage.etaS,
                runningS: stage.runningS
            )
        }
    }

    private static func stageLabel(_ stage: String, locale: Locale) -> String {
        switch stage {
        case "transcode": String(localized: "Prepare audio", locale: locale)
        case "final_asr": String(localized: "Full transcription", locale: locale)
        case "diarize": String(localized: "Speaker detection", locale: locale)
        case "merge": String(localized: "Combine speakers", locale: locale)
        case "summarize_final": String(localized: "Final summary", locale: locale)
        case "polish": String(localized: "Clean up live text", locale: locale)
        case "summarize_prelim": String(localized: "Preliminary summary", locale: locale)
        case "tree_final": String(localized: "Conversation map", locale: locale)
        case "tree_prelim": String(localized: "Preliminary map", locale: locale)
        case "overview": String(localized: "Overview & highlights", locale: locale)
        default: stage
        }
    }

    var allDone: Bool {
        !timeline.stages.isEmpty && timeline.stages.allSatisfy { $0.state == "done" }
    }

    /// One tab of the switcher shown while the pipeline is still working:
    /// stage progress plus whichever preliminary content already exists.
    enum ProcessingSegment: Hashable {
        case progress
        case transcript
        case chapters
    }

    /// Empty means the switcher is hidden — processing is finished, or there
    /// is nothing preliminary to flip to (record-only takes).
    static func processingSegments(
        processingDone: Bool,
        hasLiveTranscript: Bool,
        hasChapters: Bool
    ) -> [ProcessingSegment] {
        guard !processingDone, hasLiveTranscript || hasChapters else { return [] }
        var segments: [ProcessingSegment] = [.progress]
        if hasLiveTranscript {
            segments.append(.transcript)
        }
        if hasChapters {
            segments.append(.chapters)
        }
        return segments
    }

    var processingSegments: [ProcessingSegment] {
        Self.processingSegments(
            processingDone: allDone,
            hasLiveTranscript: !timeline.liveSegments.isEmpty,
            hasChapters: !timeline.topics.isEmpty
        )
    }

    var hasBlockedOrFailed: Bool {
        timeline.stages.contains { $0.state == "blocked" || $0.state == "failed" }
    }

    var hasTerminalProcessingFailure: Bool {
        timeline.recording.status == "error"
            || timeline.stages.contains { $0.state == "failed" }
    }

    var hasSpeakerDetectionWarning: Bool {
        stageRows.contains { $0.state == "warning" }
    }

    var isFinalSummary: Bool {
        timeline.summaryKind == "final"
    }

    var recordedAt: Date? {
        Self.recordedAtDate(timeline.recording.createdAt)
    }

    /// Server timestamps can be offset-bearing ISO-8601 or legacy local wall time.
    static func recordedAtDate(_ value: String, localTimeZone: TimeZone = .current) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: value) {
            return date
        }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: value) {
            return date
        }

        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX")
        local.calendar = Calendar(identifier: .gregorian)
        local.timeZone = localTimeZone
        for format in [
            "yyyy-MM-dd'T'HH:mm:ss.SSSSSS",
            "yyyy-MM-dd'T'HH:mm:ss.SSS",
            "yyyy-MM-dd'T'HH:mm:ss",
        ] {
            local.dateFormat = format
            if let date = local.date(from: value) {
                return date
            }
        }
        return nil
    }

    /// A merged paragraph as a display block: the speaker's current name (or
    /// label) and colour in front, raw/original labels carried for reassignment.
    func block(for segment: MergedSegmentDTO) -> PolishBlockDTO {
        var block = PolishBlockDTO(
            id: segment.id, t0: segment.t0, t1: segment.t1,
            text: segment.text,
            originalText: nil, sourceSegmentIDs: [], model: ""
        )
        // A paragraph marked as silence, or one of a voice marked "not a
        // speaker", keeps its text but no speaker in front.
        let voiceIsNoise = (timeline.speakers ?? []).contains {
            $0.label == segment.speaker && $0.isNoise
        }
        block.speakerName = segment.speaker == Self.noiseLabel || voiceIsNoise
            ? nil : speakerLabel(segment.speaker)
        block.speakerHex = speakerHex(segment.speaker)
        block.speakerRawLabel = segment.speaker
        block.speakerOriginalLabel = segment.originalSpeaker
        return block
    }

    /// Reserved paragraph "speaker" for silence / not a speaker.
    static let noiseLabel = "noise"

    /// Blocks for a chapter, resolved against polish blocks or live/merged segments.
    func blocks(for chapter: ChapterDTO) -> [PolishBlockDTO] {
        chapter.blockIDs.compactMap { id in
            if let block = timeline.blocks[id] {
                return block
            }
            if let segment = timeline.mergedSegments.first(where: { $0.id == id }) {
                return block(for: segment)
            }
            if let live = timeline.liveSegments.first(where: { $0.id == id }) {
                return PolishBlockDTO(
                    id: live.id, t0: live.t0, t1: live.t1, text: live.text,
                    originalText: nil, sourceSegmentIDs: [], model: ""
                )
            }
            return nil
        }
    }

    /// Raw live segments overlapping a block's time range (deepest drill-down level).
    func liveSegments(for block: PolishBlockDTO) -> [LiveSegmentDTO] {
        if !block.sourceSegmentIDs.isEmpty {
            return timeline.liveSegments.filter { block.sourceSegmentIDs.contains($0.id) }
        }
        return timeline.liveSegments.filter { $0.t1 > block.t0 && $0.t0 < block.t1 }
    }

    // MARK: - Highlights

    var highlightTimes: [Double] {
        (timeline.highlights ?? []).map(\.t)
    }

    func hasHighlight(between t0: Double, and t1: Double) -> Bool {
        highlightTimes.contains { $0 >= t0 && $0 <= t1 }
    }

    /// A marked moment resolved to what covers it right now.
    struct HighlightItem: Identifiable, Equatable {
        let id: String
        let t: Double
        let clientHighlightID: String?
        let chapterTitle: String?
        let lineText: String?
    }

    var highlightItems: [HighlightItem] {
        (timeline.highlights ?? []).map { highlight in
            let selected = selection(at: highlight.t)
            let chapter = timeline.topics
                .flatMap(\.chapters)
                .first { $0.id == selected.chapterID }
            let line = Self.lastStarted(timeline.mergedSegments, at: highlight.t, t0: \.t0)?.text
                ?? Self.lastStarted(timeline.liveSegments, at: highlight.t, t0: \.t0)?.text
            return HighlightItem(
                id: highlight.id, t: highlight.t, clientHighlightID: highlight.clientHighlightID,
                chapterTitle: chapter?.title, lineText: line
            )
        }
    }

    /// At least three words at a speaking rate: a snippet worth listening to.
    static func isSpeechSample(_ segment: MergedSegmentDTO) -> Bool {
        let words = segment.text.split(whereSeparator: \.isWhitespace).count
        let seconds = max(segment.t1 - segment.t0, 0.001)
        return words >= 3 && Double(words) / seconds >= 1.0
    }

    /// A few listenable excerpts of one detected voice, spread across the
    /// recording (longest utterance per section) — for naming by ear.
    func voiceSamples(for label: String, count: Int = 3) -> [MergedSegmentDTO] {
        voiceSamples(for: [label], count: count)
    }

    func voiceSamples(for labels: [String], count: Int = 3) -> [MergedSegmentDTO] {
        guard count > 0 else { return [] }
        let labelSet = Set(labels)
        let spoken = timeline.mergedSegments.filter { labelSet.contains($0.speaker) }
        // Fragments ("um", "So") say nothing about a voice: prefer snippets
        // with a few words at a speaking rate; fall back when there are none.
        let dense = spoken.filter(Self.isSpeechSample)
        let pool = dense.isEmpty ? spoken : dense
        let candidates = pool.filter { $0.t1 - $0.t0 >= 1.5 }
        guard !candidates.isEmpty else { return Array(pool.prefix(count)) }

        // Preserve at least one sample per grouped diarization label when possible.
        var picks = labels.compactMap { label in
            let utterances = pool.filter { $0.speaker == label }
            return (utterances.filter { $0.t1 - $0.t0 >= 1.5 }.max {
                ($0.t1 - $0.t0) < ($1.t1 - $1.t0)
            }) ?? utterances.max {
                ($0.t1 - $0.t0) < ($1.t1 - $1.t0)
            }
        }
        if picks.count >= count {
            return Array(picks.prefix(count)).sorted { $0.t0 < $1.t0 }
        }

        let total = max(timeline.recording.durationS ?? candidates.last?.t1 ?? 1, 1)
        let span = total / Double(count)
        for section in 0 ..< count {
            let lower = Double(section) * span
            let upper = lower + span
            // A pre-seeded per-label pick already represents this section.
            if picks.contains(where: { $0.t0 >= lower && $0.t0 < upper }) {
                continue
            }
            let best = candidates
                .filter { $0.t0 >= lower && $0.t0 < upper && !picks.contains($0) }
                .max { ($0.t1 - $0.t0) < ($1.t1 - $1.t0) }
            if let best {
                picks.append(best)
            }
        }
        if picks.count < count {
            let remaining = candidates
                .filter { !picks.contains($0) }
                .sorted { ($0.t1 - $0.t0) > ($1.t1 - $1.t0) }
            picks.append(contentsOf: remaining.prefix(count - picks.count))
        }
        // Pre-seeds sit first, so the per-label guarantee survives the clamp.
        return Array(picks.prefix(count)).sorted { $0.t0 < $1.t0 }
    }

    /// Multiple diarization labels may resolve to the same recurring person.
    /// Keep unnamed labels separate, but collapse linked labels by registry id.
    var speakerGroups: [SpeakerGroup] {
        var orderedKeys: [String] = []
        var grouped: [String: [SpeakerAssignmentDTO]] = [:]
        for voice in timeline.speakers ?? [] {
            // Nothing of this voice is left in the transcript: not a row.
            if voice.isEmpty {
                continue
            }
            let key = voice.speakerId.map { "speaker:\($0)" } ?? "label:\(voice.label)"
            if grouped[key] == nil {
                orderedKeys.append(key)
            }
            grouped[key, default: []].append(voice)
        }

        return orderedKeys.compactMap { key in
            guard let voices = grouped[key], let first = voices.first else { return nil }
            let durations = voices.compactMap(\.durationS)
            let duration = durations.isEmpty ? nil : durations.reduce(0, +)
            let weighted = voices.compactMap { voice -> (Double, Double)? in
                guard let similarity = voice.similarity else { return nil }
                return (similarity, max(voice.durationS ?? 0, 0))
            }
            let weight = weighted.reduce(0) { $0 + $1.1 }
            let similarity: Double?
            if weight > 0 {
                similarity = weighted.reduce(0) { $0 + $1.0 * $1.1 } / weight
            } else {
                let values = weighted.map(\.0)
                similarity = values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
            }
            return SpeakerGroup(
                id: key,
                labels: voices.map(\.label),
                speakerId: first.speakerId,
                name: voices.compactMap(\.name).first,
                similarity: similarity,
                durationS: duration,
                color: voices.compactMap(\.color).first,
                suggestedSpeakerId: first.suggestedSpeakerId,
                suggestedName: voices.compactMap(\.suggestedName).first,
                suggestedSimilarity: first.suggestedSimilarity,
                origin: first.origin,
                state: first.state,
                suspectNoise: voices.contains { $0.suspectNoise == true }
            )
        }
    }

    /// Recurring-speaker names by diarization label, e.g. "SPEAKER_01" → "Alex".
    var speakerNames: [String: String] {
        Dictionary(
            (timeline.speakers ?? []).compactMap { s in s.name.map { (s.label, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// Label color for a diarization label: the registry choice, or the
    /// deterministic palette pick; nil while the voice is unnamed.
    func speakerHex(_ label: String) -> String? {
        guard let assignment = (timeline.speakers ?? []).first(where: { $0.label == label }),
              let speakerID = assignment.speakerId else { return nil }
        return assignment.color ?? SpeakerPalette.defaultHex(for: speakerID)
    }

    func speakerLabel(_ raw: String) -> String {
        if let name = speakerNames[raw] {
            return name
        }
        if raw == Self.noiseLabel {
            return String(localized: "Silence", locale: locale)
        }
        return raw.replacingOccurrences(of: "SPEAKER_0", with: "Speaker ")
            .replacingOccurrences(of: "SPEAKER_", with: "Speaker ")
    }

    // MARK: - Playhead selection

    /// What the playhead points at. Selection is "last item that started at or
    /// before the time" — so gaps (silence, uncategorized stretches) keep the
    /// previous chapter highlighted instead of nothing.
    struct PlayheadSelection: Equatable {
        var topicID: String?
        var chapterID: String?
        var blockID: String?
        var segmentID: String?
    }

    static func lastStarted<T>(_ items: [T], at time: Double, t0: (T) -> Double) -> T? {
        items.last { t0($0) <= time } ?? items.first
    }

    func selection(at time: Double) -> PlayheadSelection {
        var selection = PlayheadSelection()
        guard let topic = Self.lastStarted(timeline.topics, at: time, t0: { $0.t0 }) else {
            return selection
        }
        selection.topicID = topic.id
        guard let chapter = Self.lastStarted(topic.chapters, at: time, t0: { $0.t0 }) else {
            return selection
        }
        selection.chapterID = chapter.id
        if let block = Self.lastStarted(blocks(for: chapter), at: time, t0: { $0.t0 }) {
            selection.blockID = block.id
            if let segment = Self.lastStarted(liveSegments(for: block), at: time, t0: { $0.t0 }) {
                selection.segmentID = segment.id
            }
        }
        return selection
    }

    static func etaText(_ seconds: Double, locale: Locale = .autoupdatingCurrent) -> String {
        if seconds < 90 {
            return String(localized: "~\(Int(seconds.rounded())) s", locale: locale)
        }
        return String(localized: "~\(Int((seconds / 60).rounded())) min", locale: locale)
    }

    static func timeText(_ seconds: Double) -> String {
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// `h:mm:ss` once a duration reaches an hour, `m:ss` below that.
    static func hourText(_ seconds: Double) -> String {
        let total = Int(seconds)
        guard total >= 3600 else { return timeText(seconds) }
        return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    /// True when the duration is long enough for the hours/minutes toggle
    /// to make a difference.
    static func durationHasHours(_ seconds: Double) -> Bool {
        Int(seconds) >= 3600
    }

    /// Duration for the session meta row: running minutes (`137:10`) or
    /// split into hours (`2:17:10`), per the user's display preference.
    static func durationText(_ seconds: Double, inHours: Bool) -> String {
        inHours ? hourText(seconds) : timeText(seconds)
    }
}
