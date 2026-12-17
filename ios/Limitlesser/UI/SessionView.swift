import SwiftData
import SwiftUI
import UIKit

struct SessionViewRecoveryCallbacks {
    let refresh: @MainActor () async -> Void
    let adopted: @MainActor (TimelineDTO) -> Void
    let progressObserved: @MainActor () -> Void
    let initialCacheAdoptionCompleted: @MainActor (Bool) -> Void
    let pullRefreshCompleted: @MainActor () -> Void

    init(
        refresh: @escaping @MainActor () async -> Void,
        adopted: @escaping @MainActor (TimelineDTO) -> Void,
        progressObserved: @escaping @MainActor () -> Void = {},
        initialCacheAdoptionCompleted: @escaping @MainActor (Bool) -> Void = { _ in },
        pullRefreshCompleted: @escaping @MainActor () -> Void = {}
    ) {
        self.refresh = refresh
        self.adopted = adopted
        self.progressObserved = progressObserved
        self.initialCacheAdoptionCompleted = initialCacheAdoptionCompleted
        self.pullRefreshCompleted = pullRefreshCompleted
    }
}

struct SessionView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Query private var recordings: [RecordingEntity]
    let recordingID: String
    var focus: SessionFocus?
    private let serverKey: String?
    private let recoveryCallbacks: SessionViewRecoveryCallbacks?
    @State private var timeline: TimelineDTO?
    @State private var focusApplied = false
    @State private var focusScrollTarget: String?
    @State private var editTarget: EditTarget?
    @State private var showRegeneratePrompt = false
    @State private var playback = PlaybackController()
    @State private var expandedTopics: Set<String> = []
    @State private var expandedChapters: Set<String> = []
    @State private var knownSpeakers: [SpeakerDTO] = []
    struct SpeakerNaming: Identifiable {
        let group: TimelineModel.SpeakerGroup
        let createNew: Bool
        var id: String {
            "\(group.id)|\(createNew)"
        }
    }

    @State private var namingSpeakerGroup: SpeakerNaming?
    @State private var reassigningBlock: PolishBlockDTO?
    @State private var keyPointsExpanded = false
    @State private var showRecordingSettings = false
    @State private var showShare = false
    @State private var showMap = false
    @State private var timelineReceivedAt = Date()
    /// While the pipeline runs, the list is split into Progress | Transcript
    /// | Chapters; Progress is where the user lands right after stopping.
    @State private var processingSegment: TimelineModel.ProcessingSegment = .progress
    /// Meta-row duration: `2:17:10` (hours) or `137:10` (running minutes).
    /// Only matters for recordings of an hour or more; tapping the clock
    /// chip flips it and the choice sticks across sessions.
    @AppStorage("session.durationInHours") private var durationInHours = true
    @State private var confirmDelete = false
    @State private var deleting = false
    @State private var retrying = false
    @State private var retryFailure: RecordingDeletionFailure?
    @State private var deletionFailure: RecordingDeletionFailure?
    @State private var refreshTask: Task<Void, Never>?
    @State private var recoveryLifecycle = SessionTimelineRecoveryLifecycle()

    init(
        recordingID: String,
        focus: SessionFocus? = nil,
        serverKey: String? = nil,
        recoveryCallbacks: SessionViewRecoveryCallbacks? = nil
    ) {
        self.recordingID = recordingID
        self.focus = focus
        self.serverKey = serverKey
        self.recoveryCallbacks = recoveryCallbacks
    }

    var body: some View {
        Group {
            if let timeline {
                content(TimelineModel(timeline: timeline, locale: locale))
            } else {
                placeholderContent
            }
        }
        .navigationTitle(
            timeline?.recording.title
                ?? localRecording?.title
                ?? String(localized: "Session", locale: locale)
        )
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            if let timeline, (timeline.recording.durationS ?? 0) > 0 {
                PlayerBar(playback: playback, title: timeline.recording.title)
            }
        }
        .toolbar {
            if timeline != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button("Map", systemImage: "point.3.connected.trianglepath.dotted") {
                        showMap = true
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Share", systemImage: "square.and.arrow.up") {
                        showShare = true
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Recording settings", systemImage: "slider.horizontal.3") {
                        showRecordingSettings = true
                    }
                }
            }
        }
        .fullScreenCover(isPresented: $showMap) {
            NavigationStack {
                ConversationMapView(recordingID: recordingID, playback: playback) { chapterID in
                    openChapter(chapterID)
                }
            }
        }
        .sheet(isPresented: $showShare) {
            ShareSheetView(recordingID: recordingID)
        }
        .sheet(isPresented: $showRecordingSettings) {
            if let timeline {
                RecordingSettingsSheet(
                    recordingID: recordingID,
                    currentTitle: timeline.recording.title,
                    currentFolderID: timeline.recording.folderId,
                    currentFolderName: timeline.recording.folder,
                    currentOutputLanguage: timeline.recording.outputLanguage,
                    regenerationBusy: timeline.stages.contains { stage in
                        [
                            "summarize_final",
                            "overview",
                            "tree_final",
                            "summarize_prelim",
                            "tree_prelim",
                        ].contains(stage.stage)
                            && (stage.state == "pending" || stage.state == "running")
                            && stage.forced == true
                    },
                    onSaveTitle: { value in
                        await submit(
                            target: EditTarget(
                                type: "recording", id: recordingID, field: "title",
                                current: timeline.recording.title, original: nil
                            ),
                            value: value
                        )
                    },
                    onChanged: {
                        await model.sync.refreshTimeline(id: recordingID)
                        await adoptCachedTimelineFromStore()
                    }
                )
            }
        }
        .sheet(item: $namingSpeakerGroup) { naming in
            let group = naming.group
            let voice = group.representative
            SpeakerNameSheet(
                voice: voice,
                displayLabel: group.name
                    ?? timeline.map { TimelineModel(timeline: $0).speakerLabel(group.primaryLabel) }
                    ?? group.primaryLabel,
                samples: timeline.map {
                    TimelineModel(timeline: $0).voiceSamples(for: group.labels, count: 6)
                } ?? [],
                knownSpeakers: knownSpeakers,
                playback: playback,
                createNew: naming.createNew,
                onSubmitName: { newName in
                    await submit(
                        target: EditTarget(
                            type: "speaker", id: voice.label,
                            field: naming.createNew ? "new_name" : "name",
                            current: voice.name ?? "", original: nil
                        ),
                        value: newName
                    )
                },
                onAssign: { speaker in
                    await assign(speaker, to: group)
                },
                reassignSheet: timeline.map { tl in
                    { segment in
                        AnyView(reassignSheet(for: TimelineModel(timeline: tl).block(for: segment)))
                    }
                },
                onSnippetNoise: { segment in
                    Task { await markSnippetNoise(segmentID: segment.id, currentLabel: segment.speaker) }
                },
                onNotASpeaker: voice.name == nil
                    ? { Task { await markVoiceNoise(group, noise: true) } }
                    : nil
            )
        }
        .sheet(item: $reassigningBlock) { block in
            reassignSheet(for: block)
        }
        .sheet(item: $editTarget) { target in
            EditSheet(
                target: target,
                onGenerate: target.type == "recording" && target.field == "title"
                    ? { try? await model.api.generateTitle(id: recordingID) }
                    : nil
            ) { value in
                await submit(target: target, value: value)
            }
        }
        .confirmationDialog(
            "Correction saved. Rebuild the chapters from the corrected text?",
            isPresented: $showRegeneratePrompt,
            titleVisibility: .visible
        ) {
            Button("Regenerate chapters") {
                Task {
                    try? await model.api.regenerate(id: recordingID)
                    await model.sync.refreshTimeline(id: recordingID)
                    await adoptCachedTimelineFromStore()
                }
            }
            Button("Keep current chapters", role: .cancel) {}
        } message: {
            Text(
                "Titles and summaries of all chapters covering this recording are generated again from the corrected transcript. Your correction is kept either way."
            )
        }
        .confirmationDialog(
            "Delete this recording?",
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Recording", role: .destructive) {
                Task { await deleteRecording() }
            }
        } message: {
            Text(
                "The recording and any local audio are removed from this iPhone. If it was uploaded, it is also removed from your Mac."
            )
        }
        .alert(item: $deletionFailure) { failure in
            Alert(
                title: Text("Couldn’t Delete Recording"),
                message: Text(failure.message),
                dismissButton: .default(Text("OK"))
            )
        }
        .alert(item: $retryFailure) { failure in
            Alert(
                title: Text("Couldn’t Retry Processing"),
                message: Text(failure.message),
                dismissButton: .default(Text("OK"))
            )
        }
        .onChange(of: localRecording?.timelineFetchedAt) { _, _ in
            recoveryLifecycle.cacheRevisionDidChange(
                cachedJSON: localRecording?.timelineJSON,
                expectedRecordingID: recordingID
            ) { cached in
                guard await adoptCachedTimeline(cached) else { return }
                recoveryCallbacks?.adopted(cached)
            }
        }
        .onChange(of: recoveryProgress) { previous, current in
            guard let previous, let current else { return }
            defer { recoveryCallbacks?.progressObserved() }
            recoveryLifecycle.progressDidChange(
                visibleTimeline: timeline,
                previousProgress: previous,
                currentProgress: current,
                callbacks: .init(
                    expectedRecordingID: recordingID,
                    cachedJSON: { localRecording?.timelineJSON },
                    detailsAreVisible: { timeline != nil },
                    refresh: {
                        if let recoveryCallbacks {
                            await recoveryCallbacks.refresh()
                        } else {
                            await model.sync.refreshTimeline(id: recordingID)
                        }
                    },
                    adopt: { cached in
                        guard await adoptCachedTimeline(cached) else { return }
                        recoveryCallbacks?.adopted(cached)
                    }
                )
            )
        }
        // Deliberately NOT `.task`: the library replaces this view via
        // `.id(selection)`, and the outgoing view's structured-task teardown
        // can cancel the incoming view's freshly started task — every detail
        // after the first then died with one cancelled fetch and no retry.
        // An unstructured task owned by THIS view instance is immune; each
        // instance cancels only its own loop.
        .onAppear {
            guard refreshTask == nil else { return }
            refreshTask = Task { await refreshLoop() }
        }
        .onDisappear {
            refreshTask?.cancel()
            refreshTask = nil
            recoveryLifecycle.disappeared()
        }
    }

    private var localRecording: RecordingEntity? {
        let activeServerKey = serverKey ?? model.serverConfig.activeServerKey
        return recordings.first {
            $0.id == recordingID
                && RecordingServerScope.includes(
                    recordingServerKey: $0.serverKey,
                    isLocalOnly: $0.isLocalOnly,
                    activeServerKey: activeServerKey
                )
        }
    }

    private var recoveryProgress: SessionTimelineRecovery.Progress? {
        localRecording.map {
            .init(status: $0.status, jobsDone: $0.jobsDone, jobsTotal: $0.jobsTotal)
        }
    }

    private var placeholderPresentation: SessionPlaceholderPresentation {
        let fetchDetail = model.sync.timelineFetchErrors[recordingID]
            .map { "timeline \(recordingID): \($0)" } // i18n-exempt: debug instrumentation
        guard let localRecording else {
            return .make(
                recordingStatus: nil,
                pipelineStatus: nil,
                technicalDetail: fetchDetail
            )
        }
        let upload = RecordingUploadPresentation.make(
            recording: localRecording,
            serverReachable: model.sync.serverReachable,
            locale: locale
        )
        return .make(
            recordingStatus: localRecording.status,
            pipelineStatus: upload.statusText,
            technicalDetail: upload.technicalDetail ?? fetchDetail,
            locale: locale
        )
    }

    private var placeholderContent: some View {
        let presentation = placeholderPresentation
        return List {
            Section(presentation.kind == .failure ? "Error" : "Processing") {
                SessionPlaceholderRow(presentation: presentation)
            }
            if presentation.kind == .failure {
                Section {
                    failureActions
                }
            }
        }
    }

    private func content(_ timelineModel: TimelineModel) -> some View {
        ScrollViewReader { proxy in
            list(timelineModel)
                .safeAreaInset(edge: .top, spacing: 0) {
                    let segments = timelineModel.processingSegments
                    if !segments.isEmpty {
                        Picker("View", selection: $processingSegment) {
                            ForEach(segments, id: \.self) { segment in
                                Text(segment.label).tag(segment)
                            }
                        }
                        .pickerStyle(.segmented)
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                        .background(.bar)
                    }
                }
                .onChange(of: scrollTarget(timelineModel)) { _, target in
                    guard let target else { return }
                    withAnimation(.snappy) {
                        proxy.scrollTo(target, anchor: .center)
                    }
                }
                .onChange(of: focusScrollTarget) { _, target in
                    guard let target else { return }
                    withAnimation(.snappy) {
                        proxy.scrollTo(target, anchor: .center)
                    }
                }
        }
    }

    /// Landing from a search result: expand down to the chapter (and its
    /// transcript when a timestamp was tapped) and park the scrubber at t0 —
    /// playback stays paused so the user starts it from there.
    private func applyFocusIfNeeded() async {
        guard let focus, !focusApplied, let timeline else { return }
        focusApplied = true
        let model = TimelineModel(timeline: timeline)
        // Focus targets live in the topic outline — leave the Progress tab.
        processingSegment = .chapters
        let selection = model.selection(at: focus.t0)
        if let topicID = selection.topicID {
            expandedTopics.insert(topicID)
        }
        if focus.deep, let chapterID = selection.chapterID {
            expandedChapters.insert(chapterID)
        }
        playback.seek(to: focus.t0)
        // Give the freshly expanded rows a beat to exist before scrolling.
        try? await Task.sleep(for: .milliseconds(350))
        focusScrollTarget = selection.chapterID.map { "chapter-\($0)" }
            ?? selection.topicID.map { "topic-\($0)" }
    }

    /// Landing from the conversation map: expand down to the chapter and
    /// center it — same mechanics as landing from a search result.
    private func openChapter(_ chapterID: String) {
        guard let timeline else { return }
        if let topic = timeline.topics.first(where: { $0.chapters.contains { $0.id == chapterID } }) {
            expandedTopics.insert(topic.id)
        }
        expandedChapters.insert(chapterID)
        Task {
            // Give the pop transition + freshly expanded rows a beat to exist.
            try? await Task.sleep(for: .milliseconds(350))
            focusScrollTarget = "chapter-\(chapterID)"
        }
    }

    /// Chapter row when its topic is expanded, topic row otherwise —
    /// keeps the currently playing chapter visible while playing/scrubbing.
    private func scrollTarget(_ timelineModel: TimelineModel) -> String? {
        guard let time = playback.highlightTime else { return nil }
        let selection = timelineModel.selection(at: time)
        guard let topicID = selection.topicID else { return nil }
        if expandedTopics.contains(topicID), let chapterID = selection.chapterID {
            return "chapter-\(chapterID)"
        }
        return "topic-\(topicID)"
    }

    private func list(_ timelineModel: TimelineModel) -> some View {
        List {
            let placeholder = placeholderPresentation
            let terminalProcessingFailure = timelineModel.hasTerminalProcessingFailure
                || placeholder.kind == .failure
            // nil = no switcher: everything renders in one list as before.
            let segments = timelineModel.processingSegments
            let active: TimelineModel.ProcessingSegment? = segments.isEmpty
                ? nil
                : (segments.contains(processingSegment) ? processingSegment : .progress)
            let durationSeconds: Double? = timelineModel.timeline.recording.durationS
                .flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            let durationText: String? = durationSeconds.map {
                TimelineModel.durationText($0, inHours: durationInHours)
            }
            let durationToggles = durationSeconds.map(TimelineModel.durationHasHours) ?? false
            let speakerCount = timelineModel.speakerGroups.count
            let chapterCount = timelineModel.timeline.topics.reduce(0) { $0 + $1.chapters.count }
            if active == nil || active == .progress,
               timelineModel.recordedAt != nil || durationText != nil {
                Section {
                    HStack(spacing: 10) {
                        if let recordedAt = timelineModel.recordedAt {
                            HStack(spacing: 5) {
                                Image(systemName: "calendar")
                                Text(Self.recordedAtText(recordedAt, locale: locale))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                            }
                            .layoutPriority(1)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Recorded at")
                            .accessibilityValue(
                                Text(Self.recordedAtText(recordedAt, locale: locale))
                            )
                            .accessibilityIdentifier("session.recordedAt")
                        }

                        Spacer(minLength: 0)

                        if let durationText {
                            Button {
                                durationInHours.toggle()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "clock")
                                    Text(durationText)
                                        .monospacedDigit()
                                        .contentTransition(.numericText())
                                }
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .allowsHitTesting(durationToggles)
                            .animation(.snappy, value: durationInHours)
                            .fixedSize(horizontal: true, vertical: false)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Duration")
                            .accessibilityValue(Text(verbatim: durationText))
                            .accessibilityHint(
                                durationToggles ? Text("Switches between hours and minutes") :
                                    Text(verbatim: "")
                            )
                            .accessibilityIdentifier("session.duration")
                        }

                        HStack(spacing: 4) {
                            Image(systemName: "person.2")
                            Text("\(speakerCount)")
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Speakers")
                        .accessibilityValue(Text("\(speakerCount) speakers"))

                        HStack(spacing: 4) {
                            Image(systemName: "list.bullet.rectangle")
                            Text("\(chapterCount)")
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Chapters")
                        .accessibilityValue(Text("\(chapterCount) chapters"))
                    }
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                }
            }

            if active == nil || active == .progress,
               !timelineModel.allDone || timelineModel.hasSpeakerDetectionWarning
               || terminalProcessingFailure {
                let missingSteps = timelineModel.stageRows.isEmpty
                Section(
                    timelineModel.hasBlockedOrFailed || terminalProcessingFailure
                        ? "Error" : "Processing"
                ) {
                    if missingSteps {
                        SessionPlaceholderRow(presentation: placeholder)
                    } else {
                        StageProgressRows(
                            rows: timelineModel.stageRows,
                            timelineReceivedAt: timelineReceivedAt,
                            terminalFailure: terminalProcessingFailure
                        )
                    }
                }
            }

            if active == nil || active == .chapters,
               let overview = timelineModel.timeline.overview, !overview.summary.isEmpty {
                Section("Summary") {
                    Text(overview.summary)
                        .font(.callout)
                        .contextMenu {
                            Button("Copy Summary", systemImage: "doc.on.doc") {
                                UIPasteboard.general.string = overview.summary
                            }
                            Button("Edit summary", systemImage: "pencil") {
                                editTarget = EditTarget(
                                    type: "overview", id: recordingID, field: "summary",
                                    current: overview.summary, original: overview.originalSummary
                                )
                            }
                        }
                    let visible = overview.keyPoints.filter { $0.deleted != true }
                    let deleted = overview.keyPoints.filter { $0.deleted == true }
                    if !visible.isEmpty || !deleted.isEmpty {
                        DisclosureGroup(isExpanded: $keyPointsExpanded) {
                            ForEach(visible) { item in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Image(systemName: "pencil.line")
                                        .font(.caption2)
                                        .foregroundStyle(.white)
                                    Text(item.text)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                                .contextMenu {
                                    Button("Edit key point", systemImage: "pencil") {
                                        editTarget = EditTarget(
                                            type: "key_point", id: item.id, field: "text",
                                            current: item.text, original: item.originalText
                                        )
                                    }
                                    Button("Delete key point", systemImage: "trash", role: .destructive) {
                                        Task {
                                            await submit(
                                                target: EditTarget(
                                                    type: "key_point", id: item.id, field: "text",
                                                    current: item.text, original: item.originalText
                                                ),
                                                value: ""
                                            )
                                        }
                                    }
                                }
                            }
                        } label: {
                            Label {
                                Text("Key points (\(visible.count))")
                                    .font(.subheadline.weight(.semibold))
                            } icon: {
                                Image(systemName: "sparkle.text.clipboard")
                                    .foregroundStyle(.tint)
                            }
                            .contextMenu {
                                if !deleted.isEmpty {
                                    Button(
                                        "Restore deleted key points",
                                        systemImage: "arrow.uturn.backward"
                                    ) {
                                        Task {
                                            for item in deleted {
                                                guard let original = item.originalText else { continue }
                                                await submit(
                                                    target: EditTarget(
                                                        type: "key_point", id: item.id, field: "text",
                                                        current: "", original: original
                                                    ),
                                                    value: original
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            let highlightItems = timelineModel.highlightItems
            if active == nil || active == .chapters, !highlightItems.isEmpty {
                Section("Highlights") {
                    ForEach(highlightItems) { item in
                        Button {
                            jump(to: item.t, in: timelineModel)
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Image(systemName: "star.fill")
                                    .font(.caption)
                                    .foregroundStyle(.yellow)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(TimelineModel.timeText(item.t))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                        if let chapter = item.chapterTitle {
                                            Text(chapter)
                                                .font(.footnote.weight(.medium))
                                                .lineLimit(1)
                                        }
                                    }
                                    if let line = item.lineText {
                                        Text(line)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .swipeActions {
                            Button(role: .destructive) {
                                Task {
                                    try? await model.sync.deleteHighlight(
                                        recordingID: recordingID,
                                        highlight: HighlightDTO(
                                            id: item.id,
                                            t: item.t,
                                            clientHighlightID: item.clientHighlightID
                                        )
                                    )
                                    await model.sync.refreshTimeline(id: recordingID)
                                    await adoptCachedTimelineFromStore()
                                }
                            } label: {
                                Label("Remove", systemImage: "star.slash")
                            }
                        }
                    }
                }
            }

            if active == nil || active == .chapters,
               !timelineModel.timeline.topics.isEmpty {
                Section {
                    ForEach(timelineModel.timeline.topics) { topic in
                        TopicOutline(
                            model: timelineModel, topic: topic,
                            selection: playback.highlightTime.map { timelineModel.selection(at: $0) },
                            isExpanded: Binding(
                                get: { expandedTopics.contains(topic.id) },
                                set: { expanded in
                                    if expanded {
                                        expandedTopics.insert(topic.id)
                                    } else {
                                        expandedTopics.remove(topic.id)
                                    }
                                }
                            ),
                            isChapterExpanded: { chapterID in
                                Binding(
                                    get: { expandedChapters.contains(chapterID) },
                                    set: { expanded in
                                        if expanded {
                                            expandedChapters.insert(chapterID)
                                        } else {
                                            expandedChapters.remove(chapterID)
                                        }
                                    }
                                )
                            },
                            onEdit: { editTarget = $0 },
                            onReassign: { reassigningBlock = $0 },
                            onResetSpeaker: { block in Task { await resetSpeaker(block) } },
                            onMarkNoise: { block in
                                Task {
                                    await markSnippetNoise(
                                        segmentID: block.id, currentLabel: block.speakerRawLabel
                                    )
                                }
                            },
                            onPlayFrom: { playback.playFrom($0) },
                            highlights: makeHighlightActions()
                        )
                        .id("topic-\(topic.id)")
                    }
                } header: {
                    HStack {
                        Text("Topics")
                        Spacer()
                        Text(timelineModel.isFinalSummary ? "Final" : "Preliminary")
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                timelineModel.isFinalSummary
                                    ? Color.green.opacity(0.15) : Color.orange.opacity(0.15),
                                in: Capsule()
                            )
                    }
                }
            } else if timelineModel.allDone {
                ContentUnavailableView(
                    "No summary available", systemImage: "text.badge.xmark",
                    description: Text("The conversation was too short to summarize.")
                )
            }

            let speakerGroups = timelineModel.speakerGroups
            if active == nil || active == .chapters, !speakerGroups.isEmpty {
                Section("Speakers") {
                    ForEach(speakerGroups) { group in
                        let voice = group.representative
                        if group.isNoise {
                            NoiseVoiceRow(
                                voice: voice,
                                onRestore: { Task { await markVoiceNoise(group, noise: false) } }
                            )
                        } else {
                            SpeakerVoiceRow(
                                voice: voice,
                                displayName: group.name
                                    ?? timelineModel.speakerLabel(group.primaryLabel),
                                knownSpeakers: knownSpeakers,
                                onRename: {
                                    namingSpeakerGroup = SpeakerNaming(group: group, createNew: false)
                                },
                                onNewSpeaker: {
                                    namingSpeakerGroup = SpeakerNaming(group: group, createNew: true)
                                },
                                onAssign: { speaker in
                                    Task {
                                        await assign(speaker, to: group)
                                    }
                                },
                                onConfirmSuggestion: {
                                    guard let id = group.suggestedSpeakerId else { return }
                                    Task {
                                        await confirmSuggestion(id, for: group)
                                    }
                                },
                                onRejectSuggestion: {
                                    guard let id = group.suggestedSpeakerId else { return }
                                    Task {
                                        await rejectSuggestion(id, for: group)
                                    }
                                },
                                onMarkNoise: { Task { await markVoiceNoise(group, noise: true) } },
                                onKeepVoice: { Task { await keepVoice(group) } }
                            )
                        }
                    }
                }
            }

            if active == .transcript
                || (active == nil && timelineModel.timeline.topics.isEmpty
                    && !timelineModel.timeline.liveSegments.isEmpty) {
                Section("Live transcript") {
                    ForEach(timelineModel.timeline.liveSegments) { segment in
                        transcriptRow(time: segment.t0, text: segment.text)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                editTarget = EditTarget(
                                    type: "segment", id: segment.id, field: "text",
                                    current: segment.text, original: nil
                                )
                            }
                    }
                }
            }

            if active == nil || active == .progress,
               timelineModel.hasBlockedOrFailed || terminalProcessingFailure {
                Section {
                    failureActions
                }
            }
        }
        .refreshable {
            await model.sync.refreshTimeline(id: recordingID)
            await adoptCachedTimelineFromStore()
            recoveryCallbacks?.pullRefreshCompleted()
        }
    }

    private var failureActions: some View {
        VStack(spacing: 12) {
            Button {
                Task { await retryFailureAction() }
            } label: {
                HStack {
                    if retrying {
                        ProgressView().controlSize(.small)
                    }
                    Label("Retry", systemImage: "arrow.clockwise")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(retrying || deleting)

            Button(role: .destructive) {
                confirmDelete = true
            } label: {
                HStack {
                    if deleting {
                        ProgressView().controlSize(.small)
                    }
                    Label("Delete Recording", systemImage: "trash")
                }
                .frame(maxWidth: .infinity)
                .foregroundStyle(.red)
            }
            .buttonStyle(.bordered)
            .tint(.red)
            .disabled(deleting || retrying)
        }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
    }

    private func retryFailureAction() async {
        guard !retrying else { return }
        retrying = true
        defer { retrying = false }
        if let recording = localRecording {
            let upload = RecordingUploadPresentation.make(
                recording: recording, serverReachable: model.sync.serverReachable, locale: locale
            )
            if recording.isLocalOnly || upload.canRetry {
                await model.sync.retryUpload(recordingID: recordingID)
                await model.sync.refreshLibrary()
                return
            }
        }
        do {
            try await model.api.retryProcessing(id: recordingID)
            await model.sync.refreshLibrary()
            await model.sync.refreshTimeline(id: recordingID)
            await adoptCachedTimelineFromStore()
        } catch {
            retryFailure = RecordingDeletionFailure(message: error.localizedDescription)
        }
    }

    private static func recordedAtText(_ date: Date, locale: Locale) -> String {
        // One line, always: this year shows the weekday and drops the year;
        // older recordings show the year and drop the weekday instead.
        let currentYear = Calendar.current.isDate(date, equalTo: .now, toGranularity: .year)
        let dayFormat = currentYear
            ? Date.FormatStyle.dateTime.weekday(.abbreviated).day().month(.abbreviated)
            .locale(locale)
            : Date.FormatStyle.dateTime.day().month(.abbreviated).year().locale(locale)
        let day = date.formatted(dayFormat)
        let time = date.formatted(.dateTime.hour().minute().locale(locale))
        return "\(day), \(time)"
    }

    private func transcriptRow(time: Double, text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(TimelineModel.timeText(time))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Text(text)
        }
    }

    private func refreshLoop() async {
        let initialCacheAdopted = await adoptCachedTimelineFromStore()
        recoveryCallbacks?.initialCacheAdoptionCompleted(initialCacheAdopted)
        while !Task.isCancelled {
            await model.sync.refreshTimeline(id: recordingID)
            await adoptCachedTimelineFromStore()
            knownSpeakers = await (try? model.api.speakers()) ?? knownSpeakers
            let done = timeline.map { TimelineModel(timeline: $0).allDone } ?? false
            try? await Task.sleep(for: .seconds(done ? 15 : 3))
        }
    }

    @discardableResult
    private func adoptCachedTimeline(_ cached: TimelineDTO?) async -> Bool {
        guard let cached, cached.recording.id == recordingID else { return false }
        timeline = cached
        timelineReceivedAt = Date()
        playback.configure(
            url: model.serverConfig.httpURL(path: "/v1/recordings/\(recordingID)/audio"),
            durationHint: cached.recording.durationS
        )
        await applyFocusIfNeeded()
        return true
    }

    @discardableResult
    private func adoptCachedTimelineFromStore() async -> Bool {
        guard localRecording != nil else { return false }
        return await adoptCachedTimeline(model.sync.cachedTimeline(id: recordingID))
    }

    private func makeHighlightActions() -> HighlightActions {
        HighlightActions(
            add: { t in
                Task {
                    await model.sync.submitHighlight(recordingID: recordingID, t: t)
                    await model.sync.refreshTimeline(id: recordingID)
                    await adoptCachedTimelineFromStore()
                }
            },
            removeBetween: { t0, t1 in
                Task {
                    let marks = timeline?.highlights ?? []
                    for mark in marks where mark.t >= t0 && mark.t <= t1 {
                        try? await model.sync.deleteHighlight(
                            recordingID: recordingID,
                            highlight: mark
                        )
                    }
                    await model.sync.refreshTimeline(id: recordingID)
                    await adoptCachedTimelineFromStore()
                }
            }
        )
    }

    /// Open a highlight in context: expand down to its chapter, park the
    /// scrubber at the marked moment (paused, ready to play).
    private func jump(to t: Double, in timelineModel: TimelineModel) {
        let selected = timelineModel.selection(at: t)
        if let topicID = selected.topicID {
            expandedTopics.insert(topicID)
        }
        if let chapterID = selected.chapterID {
            expandedChapters.insert(chapterID)
        }
        playback.seek(to: t)
        Task {
            try? await Task.sleep(for: .milliseconds(350))
            focusScrollTarget = selected.chapterID.map { "chapter-\($0)" }
                ?? selected.topicID.map { "topic-\($0)" }
        }
    }

    private func submit(target: EditTarget, value: String) async {
        await model.sync.submitEdit(
            recordingID: recordingID,
            edit: EditDTO(targetType: target.type, targetID: target.id, field: target.field, value: value)
        )
        await adoptCachedTimelineFromStore()
        // Corrections to detected text may invalidate generated chapters — offer a rebuild.
        if target.field == "text", target.type == "segment" || target.type == "block" {
            showRegeneratePrompt = true
        }
    }

    @ViewBuilder
    private func reassignSheet(for block: PolishBlockDTO) -> some View {
        if let timeline {
            let timelineModel = TimelineModel(timeline: timeline)
            ReassignSpeakerSheet(
                block: block,
                groups: timelineModel.speakerGroups,
                groupName: { $0.name ?? timelineModel.speakerLabel($0.primaryLabel) },
                knownSpeakers: knownSpeakers,
                onPickLabel: { label in await reassign(block: block, toLabel: label) },
                onPickSpeaker: { speaker in await reassign(block: block, to: speaker) },
                onCreate: { name in await reassign(block: block, creatingSpeakerNamed: name) }
            )
        }
    }

    private func reassign(block: PolishBlockDTO, toLabel label: String) async {
        await submit(
            target: EditTarget(
                type: "segment", id: block.id, field: "speaker",
                current: block.speakerRawLabel ?? "", original: block.speakerOriginalLabel
            ),
            value: label
        )
    }

    private func reassign(block: PolishBlockDTO, to speaker: SpeakerDTO) async {
        let label = "manual-\(speaker.id)"
        await submit(
            target: EditTarget(
                type: "speaker", id: label, field: "speaker_id", current: "", original: nil
            ),
            value: speaker.id
        )
        await reassign(block: block, toLabel: label)
    }

    private func reassign(block: PolishBlockDTO, creatingSpeakerNamed name: String) async {
        let label = "manual-\(UUID().uuidString.prefix(8).lowercased())"
        await submit(
            target: EditTarget(
                type: "speaker", id: label, field: "new_name", current: "", original: nil
            ),
            value: name
        )
        await reassign(block: block, toLabel: label)
    }

    private func resetSpeaker(_ block: PolishBlockDTO) async {
        guard let original = block.speakerOriginalLabel else { return }
        await reassign(block: block, toLabel: original)
    }

    private func assign(_ speaker: SpeakerDTO, to group: TimelineModel.SpeakerGroup) async {
        for label in group.labels {
            await model.sync.submitEdit(
                recordingID: recordingID,
                edit: EditDTO(
                    targetType: "speaker", targetID: label,
                    field: "speaker_id", value: speaker.id
                )
            )
        }
        await adoptCachedTimelineFromStore()
    }

    /// "Maybe Pat?" → yes: the same edit as assigning; the server records a
    /// confirmed voice sample and re-identifies the other recordings.
    private func confirmSuggestion(_ speakerID: String, for group: TimelineModel.SpeakerGroup) async {
        for label in group.labels {
            await model.sync.submitEdit(
                recordingID: recordingID,
                edit: EditDTO(
                    targetType: "speaker", targetID: label,
                    field: "speaker_id", value: speakerID
                )
            )
        }
        await adoptCachedTimelineFromStore()
    }

    /// Silence / not a speaker, for a whole voice (or back again).
    private func markVoiceNoise(_ group: TimelineModel.SpeakerGroup, noise: Bool) async {
        for label in group.labels {
            await model.sync.submitEdit(
                recordingID: recordingID,
                edit: EditDTO(
                    targetType: "speaker", targetID: label,
                    field: "noise", value: noise ? "1" : "0"
                )
            )
        }
        await adoptCachedTimelineFromStore()
    }

    /// "Noise?" → no, keep it as a voice: the hint stops for this voice.
    private func keepVoice(_ group: TimelineModel.SpeakerGroup) async {
        for label in group.labels {
            await model.sync.submitEdit(
                recordingID: recordingID,
                edit: EditDTO(
                    targetType: "speaker", targetID: label,
                    field: "noise_kept", value: "1"
                )
            )
        }
        await adoptCachedTimelineFromStore()
    }

    /// One paragraph is silence / not a speaker: it keeps its place, its
    /// windows stop counting as anyone's voice.
    private func markSnippetNoise(segmentID: String, currentLabel: String?) async {
        await submit(
            target: EditTarget(
                type: "segment", id: segmentID, field: "speaker",
                current: currentLabel ?? "", original: nil
            ),
            value: TimelineModel.noiseLabel
        )
    }

    /// "Maybe Pat?" → no: remembered per voice, never suggested again.
    private func rejectSuggestion(_ speakerID: String, for group: TimelineModel.SpeakerGroup) async {
        for label in group.labels {
            await model.sync.submitEdit(
                recordingID: recordingID,
                edit: EditDTO(
                    targetType: "speaker", targetID: label,
                    field: "reject", value: speakerID
                )
            )
        }
        await adoptCachedTimelineFromStore()
    }

    private func deleteRecording() async {
        deleting = true
        let outcome = await RecordingDeletionOutcome.perform {
            try await model.sync.deleteRecording(id: recordingID)
        }
        deleting = false
        if outcome.shouldDismiss {
            dismiss()
        } else {
            deletionFailure = outcome.failure
        }
    }
}

/// One detected voice, Find My-style: circular photo (local-only) with the
/// label color as a badge dot, bold name, details below.
/// Tap to name it; the name then follows this voice into other recordings.
struct SpeakerVoiceRow: View {
    @Environment(AppModel.self) private var app
    let voice: SpeakerAssignmentDTO
    let displayName: String
    let knownSpeakers: [SpeakerDTO]
    let onRename: () -> Void
    let onNewSpeaker: () -> Void
    let onAssign: (SpeakerDTO) -> Void
    var onConfirmSuggestion: () -> Void = {}
    var onRejectSuggestion: () -> Void = {}
    var onMarkNoise: () -> Void = {}
    var onKeepVoice: () -> Void = {}

    var body: some View {
        Button(action: onRename) {
            HStack(spacing: 12) {
                SpeakerAvatarView(
                    image: app.avatars.image(for: voice.speakerId),
                    dotColor: voice.name == nil
                        ? nil
                        : SpeakerPalette.color(explicit: voice.color, speakerID: voice.speakerId),
                    size: 46
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(displayName)
                        .font(.body.weight(.semibold))
                    HStack(spacing: 4) {
                        if let duration = voice.durationS, duration > 0 {
                            Text(TimelineModel.timeText(duration))
                        }
                        if voice.name != nil, voice.origin != "human" {
                            Text("· recognized")
                        }
                        if voice.name == nil, !voice.isSuggested {
                            Text("· tap to name")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                if voice.name == nil, voice.suspectNoise == true {
                    // Mostly fragments at a low word rate: silence and stray
                    // syllables, or a mix nobody can name. Outranks a
                    // suggestion — confirming that would pollute a sample.
                    VStack(alignment: .trailing, spacing: 4) {
                        Text("Not a speaker?")
                            .font(.caption.weight(.semibold))
                        HStack(spacing: 8) {
                            Button("Confirm", action: onMarkNoise)
                                .buttonStyle(.borderedProminent)
                                .controlSize(.mini)
                            Button("Keep", action: onKeepVoice)
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
                    }
                } else if voice.isSuggested, let suggested = voice.suggestedName {
                    VStack(alignment: .trailing, spacing: 4) {
                        Text("Maybe \(suggested)?")
                            .font(.caption.weight(.semibold))
                        HStack(spacing: 8) {
                            Button("Confirm", action: onConfirmSuggestion)
                                .buttonStyle(.borderedProminent)
                                .controlSize(.mini)
                            Button("Not them", action: onRejectSuggestion)
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
                    }
                } else {
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if voice.name == nil {
                Button("Name speaker…", systemImage: "pencil", action: onRename)
            } else {
                Button("Rename “\(voice.name ?? "")”", systemImage: "pencil", action: onRename)
                Button("New speaker…", systemImage: "person.badge.plus", action: onNewSpeaker)
            }
            Button("Not a speaker", systemImage: "speaker.slash", action: onMarkNoise)
            let others = knownSpeakers.filter { $0.id != voice.speakerId }
            if !others.isEmpty {
                Section("This is…") {
                    ForEach(others) { speaker in
                        Button(speaker.name, systemImage: "person.crop.circle") {
                            onAssign(speaker)
                        }
                    }
                }
            }
        }
    }
}

/// A voice the user marked as silence / not a speaker: collapsed, restorable.
struct NoiseVoiceRow: View {
    let voice: SpeakerAssignmentDTO
    let onRestore: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "speaker.slash")
                .font(.title3)
                .foregroundStyle(.tertiary)
                .frame(width: 46)
            VStack(alignment: .leading, spacing: 2) {
                Text("Not a speaker")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let duration = voice.durationS, duration > 0 {
                    Text(TimelineModel.timeText(duration))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .layoutPriority(1)
            Spacer()
            Button(action: onRestore) {
                Image(systemName: "arrow.uturn.backward")
                    .font(.body)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel("Restore voice")
        }
        .contextMenu {
            Button("Restore voice", systemImage: "arrow.uturn.backward", action: onRestore)
        }
    }
}

/// Add/remove highlight marks from row long-press menus.
struct HighlightActions {
    let add: (Double) -> Void
    let removeBetween: (Double, Double) -> Void
}

/// Accent wash marking the row the playhead is currently inside.
struct PlayingHighlight: ViewModifier {
    let isCurrent: Bool

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                isCurrent ? Color.accentColor.opacity(0.12) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8)
            )
            .padding(.horizontal, -8)
            .padding(.vertical, -4)
    }
}

struct TopicOutline: View {
    let model: TimelineModel
    let topic: TopicDTO
    let selection: TimelineModel.PlayheadSelection?
    @Binding var isExpanded: Bool
    let isChapterExpanded: (String) -> Binding<Bool>
    let onEdit: (EditTarget) -> Void
    let onReassign: (PolishBlockDTO) -> Void
    let onResetSpeaker: (PolishBlockDTO) -> Void
    var onMarkNoise: (PolishBlockDTO) -> Void = { _ in }
    let onPlayFrom: (Double) -> Void
    let highlights: HighlightActions

    private var isCurrent: Bool {
        selection?.topicID == topic.id
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            ForEach(topic.chapters) { chapter in
                ChapterOutline(
                    model: model, chapter: chapter, selection: selection,
                    isExpanded: isChapterExpanded(chapter.id),
                    onEdit: onEdit, onReassign: onReassign, onResetSpeaker: onResetSpeaker,
                    onMarkNoise: onMarkNoise,
                    onPlayFrom: onPlayFrom, highlights: highlights
                )
                .id("chapter-\(chapter.id)")
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(topic.title).font(.headline)
                    if model.hasHighlight(between: topic.t0, and: topic.t1) {
                        Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow)
                    }
                    if topic.originalTitle != nil {
                        Image(systemName: "pencil").font(.caption2).foregroundStyle(.secondary)
                    }
                    if isCurrent {
                        Image(systemName: "waveform")
                            .font(.caption)
                            .foregroundStyle(.tint)
                            .symbolEffect(.variableColor.iterative, isActive: true)
                    }
                }
                Text(topic.oneLiner).font(.subheadline).foregroundStyle(.secondary)
                Text("\(TimelineModel.timeText(topic.t0)) – \(TimelineModel.timeText(topic.t1))")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            .modifier(PlayingHighlight(isCurrent: isCurrent))
            .contextMenu {
                Button("Play from here", systemImage: "play.circle") {
                    onPlayFrom(topic.t0)
                }
                if model.hasHighlight(between: topic.t0, and: topic.t1) {
                    Button("Remove highlights", systemImage: "star.slash") {
                        highlights.removeBetween(topic.t0, topic.t1)
                    }
                } else {
                    Button("Highlight", systemImage: "star") {
                        highlights.add(topic.t0)
                    }
                }
                Button("Edit title", systemImage: "pencil") {
                    onEdit(EditTarget(
                        type: "topic", id: topic.id, field: "title",
                        current: topic.title, original: topic.originalTitle
                    ))
                }
                Button("Edit one-liner", systemImage: "text.quote") {
                    onEdit(EditTarget(
                        type: "topic", id: topic.id, field: "one_liner",
                        current: topic.oneLiner, original: topic.originalOneLiner
                    ))
                }
            }
        }
    }
}

struct ChapterOutline: View {
    let model: TimelineModel
    let chapter: ChapterDTO
    let selection: TimelineModel.PlayheadSelection?
    @Binding var isExpanded: Bool
    let onEdit: (EditTarget) -> Void
    let onReassign: (PolishBlockDTO) -> Void
    let onResetSpeaker: (PolishBlockDTO) -> Void
    var onMarkNoise: (PolishBlockDTO) -> Void = { _ in }
    let onPlayFrom: (Double) -> Void
    let highlights: HighlightActions

    private var isCurrent: Bool {
        selection?.chapterID == chapter.id
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            ForEach(model.blocks(for: chapter)) { block in
                BlockOutline(
                    model: model, block: block, selection: selection,
                    onEdit: onEdit, onReassign: onReassign, onResetSpeaker: onResetSpeaker,
                    onMarkNoise: onMarkNoise,
                    onPlayFrom: onPlayFrom, highlights: highlights
                )
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(chapter.title).font(.subheadline.weight(.medium))
                    if model.hasHighlight(between: chapter.t0, and: chapter.t1) {
                        Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow)
                    }
                    if chapter.originalTitle != nil {
                        Image(systemName: "pencil").font(.caption2).foregroundStyle(.secondary)
                    }
                    if isCurrent {
                        Image(systemName: "waveform")
                            .font(.caption2)
                            .foregroundStyle(.tint)
                            .symbolEffect(.variableColor.iterative, isActive: true)
                    }
                }
                Text(chapter.summary).font(.footnote).foregroundStyle(.secondary)
            }
            .modifier(PlayingHighlight(isCurrent: isCurrent))
            .contextMenu {
                Button("Play from here", systemImage: "play.circle") {
                    onPlayFrom(chapter.t0)
                }
                if model.hasHighlight(between: chapter.t0, and: chapter.t1) {
                    Button("Remove highlights", systemImage: "star.slash") {
                        highlights.removeBetween(chapter.t0, chapter.t1)
                    }
                } else {
                    Button("Highlight chapter", systemImage: "star") {
                        highlights.add(chapter.t0)
                    }
                }
                Button("Edit title", systemImage: "pencil") {
                    onEdit(EditTarget(
                        type: "chapter", id: chapter.id, field: "title",
                        current: chapter.title, original: chapter.originalTitle
                    ))
                }
                Button("Edit summary", systemImage: "text.quote") {
                    onEdit(EditTarget(
                        type: "chapter", id: chapter.id, field: "summary",
                        current: chapter.summary, original: chapter.originalSummary
                    ))
                }
            }
        }
    }
}

struct BlockOutline: View {
    let model: TimelineModel
    let block: PolishBlockDTO
    let selection: TimelineModel.PlayheadSelection?
    let onEdit: (EditTarget) -> Void
    let onReassign: (PolishBlockDTO) -> Void
    let onResetSpeaker: (PolishBlockDTO) -> Void
    var onMarkNoise: (PolishBlockDTO) -> Void = { _ in }
    let onPlayFrom: (Double) -> Void
    let highlights: HighlightActions

    private var isCurrent: Bool {
        selection?.blockID == block.id
    }

    var body: some View {
        // Merged-transcript rows (speaker + timestamp) have no deeper level —
        // tapping them edits the detected text directly.
        if model.liveSegments(for: block).isEmpty {
            labelRow
                .contentShape(Rectangle())
                .onTapGesture { openEditor() }
        } else {
            DisclosureGroup {
                ForEach(model.liveSegments(for: block)) { segment in
                    let segmentCurrent = selection?.segmentID == segment.id && isCurrent
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(TimelineModel.timeText(segment.t0))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                        Text(segment.text).font(.caption).foregroundStyle(.secondary)
                        if model.hasHighlight(between: segment.t0, and: segment.t1) {
                            Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow)
                        }
                    }
                    .modifier(PlayingHighlight(isCurrent: segmentCurrent))
                    .contentShape(Rectangle())
                    .onTapGesture {
                        onEdit(EditTarget(
                            type: "segment", id: segment.id, field: "text",
                            current: segment.text, original: nil
                        ))
                    }
                    .contextMenu {
                        Button("Play from here", systemImage: "play.circle") {
                            onPlayFrom(segment.t0)
                        }
                        if model.hasHighlight(between: segment.t0, and: segment.t1) {
                            Button("Remove highlight", systemImage: "star.slash") {
                                highlights.removeBetween(segment.t0, segment.t1)
                            }
                        } else {
                            Button("Highlight line", systemImage: "star") {
                                highlights.add(segment.t0)
                            }
                        }
                        Button("Edit text", systemImage: "pencil") {
                            onEdit(EditTarget(
                                type: "segment", id: segment.id, field: "text",
                                current: segment.text, original: nil
                            ))
                        }
                    }
                }
            } label: {
                labelRow
            }
        }
    }

    private var labelRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(TimelineModel.timeText(block.t0))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            blockText.font(.callout)
            if model.hasHighlight(between: block.t0, and: block.t1) {
                Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow)
            }
            if block.originalText != nil {
                Image(systemName: "pencil").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .modifier(PlayingHighlight(isCurrent: isCurrent))
        .contextMenu {
            Button("Play from here", systemImage: "play.circle") {
                onPlayFrom(block.t0)
            }
            if model.hasHighlight(between: block.t0, and: block.t1) {
                Button("Remove highlight", systemImage: "star.slash") {
                    highlights.removeBetween(block.t0, block.t1)
                }
            } else {
                Button("Highlight line", systemImage: "star") {
                    highlights.add(block.t0)
                }
            }
            Button("Edit text", systemImage: "pencil") {
                openEditor()
            }
            if block.speakerRawLabel != nil {
                Button("Reassign speaker…", systemImage: "person.crop.circle.badge.questionmark") {
                    onReassign(block)
                }
                if block.speakerRawLabel != TimelineModel.noiseLabel {
                    Button("Silence / not a speaker", systemImage: "speaker.slash") {
                        onMarkNoise(block)
                    }
                }
                if block.speakerOriginalLabel != nil {
                    Button("Reset speaker", systemImage: "arrow.uturn.backward") {
                        onResetSpeaker(block)
                    }
                }
            }
        }
    }

    /// "Alex: …" with the name bold in the speaker's label color.
    private var blockText: Text {
        guard let speaker = block.speakerName else {
            return Text(block.text)
        }
        let color = block.speakerHex.flatMap { Color(hexString: $0) }
        return Text(speaker).bold().foregroundStyle(color ?? Color.primary)
            + Text(": ").foregroundStyle(Color.secondary)
            + Text(block.text)
    }

    private func openEditor() {
        onEdit(EditTarget(
            type: block.model.isEmpty ? "segment" : "block",
            id: block.id, field: "text",
            current: block.text, original: block.originalText
        ))
    }
}
