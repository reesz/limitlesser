import SwiftData
import SwiftUI

struct RecordView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Query private var recordings: [RecordingEntity]
    @State private var engineChoice: LiveEngineChoice = .macBatch
    // Per-session opt-out: every fresh take starts with live transcription on.
    @State private var liveTranscriptionEnabled = true
    @State private var viewMode: TimelineModel.ProcessingSegment = .transcript
    // After stop, the screen stays up while the Mac pipeline runs: the
    // switcher gains a Progress tab and the live content stays readable.
    @State private var processingRecordingID: String?
    @State private var processingTimeline: TimelineDTO?
    @State private var timelineReceivedAt = Date()
    @State private var pollTask: Task<Void, Never>?
    /// Jumps to the finished recording in the library (set by LibraryView).
    var onOpenRecording: ((String) -> Void)?

    private var coordinator: RecordingCoordinator {
        model.recorder
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                transcript
                controls
            }
            .padding()
            .navigationTitle(recordingTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if coordinator.state == .paused {
                        Button("Close") {
                            if coordinator.closePaused() {
                                dismiss()
                            }
                        }
                    } else {
                        Button(
                            coordinator.state == .recording ? "Minimize" : "Close",
                            systemImage: coordinator.state == .recording ? "chevron.down" : "xmark"
                        ) {
                            dismiss()
                        }
                        .disabled(coordinator.state.isBusy)
                    }
                }
                #if DEBUG
                    ToolbarItem(placement: .primaryAction) {
                        DebugMenu(coordinator: coordinator)
                    }
                #endif
            }
            .task {
                engineChoice = LiveEngineChoice(rawValue: model.serverConfig.liveEngine) ?? .macBatch
                liveTranscriptionEnabled = true
                // Opening while idle means a fresh take — clear the last session.
                model.recorder.resetForNewSession()
            }
            .onDisappear {
                pollTask?.cancel()
            }
        }
    }

    private var recordingTitle: Text {
        if let title = coordinator.workingTitle {
            Text(verbatim: title)
        } else {
            Text("Recording")
        }
    }

    /// While recording: Transcript | Chapters once chapters exist. After
    /// stop, while the Mac pipeline runs: Progress | Transcript | Chapters.
    private var switcherSegments: [TimelineModel.ProcessingSegment] {
        if processingRecordingID != nil {
            return TimelineModel.processingSegments(
                processingDone: false,
                hasLiveTranscript: !coordinator.segments.isEmpty,
                hasChapters: !coordinator.liveTopics.isEmpty
            )
        }
        return coordinator.liveTopics.isEmpty ? [] : [.transcript, .chapters]
    }

    @ViewBuilder private var transcript: some View {
        if processingRecordingID != nil
            || !coordinator.liveTopics.isEmpty || !coordinator.segments.isEmpty {
            VStack(spacing: 8) {
                let segments = switcherSegments
                if segments.count > 1 {
                    Picker("View", selection: $viewMode) {
                        ForEach(segments, id: \.self) { segment in
                            Text(segment.label).tag(segment)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                if viewMode == .progress, processingRecordingID != nil {
                    processingProgress
                } else if viewMode == .chapters, !coordinator.liveTopics.isEmpty {
                    liveChapters(coordinator.liveTopics)
                } else {
                    transcriptScroll(coordinator)
                }
            }
        } else {
            emptyTranscript
        }
    }

    private var processingPlaceholder: SessionPlaceholderPresentation {
        let entity = recordings.first { $0.id == processingRecordingID }
        let upload = entity.map {
            RecordingUploadPresentation.make(
                recording: $0,
                serverReachable: model.sync.serverReachable,
                locale: locale
            )
        }
        return .make(
            recordingStatus: entity?.status,
            pipelineStatus: upload?.statusText,
            technicalDetail: upload?.technicalDetail,
            locale: locale
        )
    }

    private var processingProgress: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let timeline = processingTimeline {
                    let timelineModel = TimelineModel(timeline: timeline, locale: locale)
                    if timelineModel.allDone {
                        doneBanner
                    }
                    if timelineModel.stageRows.isEmpty {
                        SessionPlaceholderRow(presentation: processingPlaceholder)
                    } else {
                        StageProgressRows(
                            rows: timelineModel.stageRows,
                            timelineReceivedAt: timelineReceivedAt,
                            terminalFailure: timelineModel.hasTerminalProcessingFailure
                        )
                    }
                } else {
                    SessionPlaceholderRow(presentation: processingPlaceholder)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }
    }

    private var doneBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Processing complete", systemImage: "checkmark.seal.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.green)
            Button {
                if let id = processingRecordingID {
                    dismiss()
                    onOpenRecording?(id)
                }
            } label: {
                Text("View recording")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.bottom, 4)
    }

    private func startProcessingPoll(_ recordingID: String) {
        pollTask?.cancel()
        pollTask = Task {
            while !Task.isCancelled {
                await model.sync.refreshTimeline(id: recordingID)
                if let cached = model.sync.cachedTimeline(id: recordingID) {
                    processingTimeline = cached
                    timelineReceivedAt = Date()
                    if TimelineModel(timeline: cached).allDone {
                        break
                    }
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func liveChapters(_ topics: [TopicDTO]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(topics) { topic in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(topic.title).font(.subheadline.weight(.semibold))
                            Text(topic.oneLiner).font(.caption).foregroundStyle(.secondary)
                            ForEach(topic.chapters) { chapter in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(TimelineModel.timeText(chapter.t0))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                    Text(chapter.title).font(.footnote)
                                }
                                .id(chapter.id)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.vertical, 4)
            }
            .onChange(of: topics.flatMap(\.chapters).last?.id) { _, last in
                if let last {
                    withAnimation { proxy.scrollTo(last, anchor: .bottom) }
                }
            }
        }
    }

    @ViewBuilder private func transcriptScroll(_ coordinator: RecordingCoordinator) -> some View {
        if !coordinator.segments.isEmpty {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(coordinator.segments) { segment in
                            Text(segment.text)
                                .foregroundStyle(segment.isFinal ? .primary : .secondary)
                                .id(segment.id)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .onChange(of: coordinator.segments.last?.text) {
                    if let last = coordinator.segments.last {
                        withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }
        } else {
            emptyTranscript
        }
    }

    @ViewBuilder private var emptyTranscript: some View {
        if coordinator.state == .paused {
            ContentUnavailableView(
                "Recording paused",
                systemImage: "pause.circle",
                description: Text("You can close this recording and resume it later from the library.")
            )
        } else if coordinator.state == .idle {
            ContentUnavailableView(
                "Ready to record",
                systemImage: "waveform",
                description: Text("The conversation is stored on this iPhone and processed on your Mac.")
            )
        } else if coordinator.liveTranscriptionOff {
            ContentUnavailableView(
                "Recording audio only",
                systemImage: "waveform.slash",
                description: Text(
                    "Live transcription is off — your Mac transcribes this recording after upload."
                )
            )
        } else {
            ContentUnavailableView(
                "Listening…",
                systemImage: "waveform",
                description: Text("Live transcription appears here as you speak.")
            )
        }
    }

    @ViewBuilder private var controls: some View {
        if let error = coordinator.errorMessage {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: String(
                        localized: String.LocalizationValue(error),
                        locale: locale
                    ))
                    if let technicalDetail = coordinator.errorTechnicalDetail {
                        Text(verbatim: technicalDetail)
                            .font(.caption2)
                            .textSelection(.enabled)
                    }
                }
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
            .font(.footnote)
            .foregroundStyle(.orange)
            if model.permissions.microphone == .denied {
                Button("Allow microphone in Settings") {
                    model.permissions.openSystemSettings()
                }
                .font(.footnote)
            }
        }

        if coordinator.state != .idle {
            if coordinator.state == .recording {
                LevelMeter(level: coordinator.level)
            } else if coordinator.state == .paused,
                      !coordinator.segments.isEmpty || !coordinator.liveTopics.isEmpty {
                Label("Paused", systemImage: "pause.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            Text(TimelineModel.timeText(coordinator.elapsed))
                .font(.system(.title2, design: .monospaced))
                .contentTransition(.numericText())
        } else {
            Picker("Live engine", selection: $engineChoice) {
                ForEach(LiveEngineChoice.allCases) { choice in
                    Text(choice.label).tag(choice)
                }
            }
            .pickerStyle(.segmented)
            if engineChoice == .onDevice, !liveTranscriptionEnabled {
                Text("Audio only — your Mac transcribes after upload.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                Text(engineChoice.detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }

        Group {
            if coordinator.state == .paused {
                pausedActions
            } else {
                captureActions
            }
        }
        .padding(.bottom, 8)
        .sensoryFeedback(.selection, trigger: coordinator.state == .paused)
    }

    private var pausedActions: some View {
        HStack(spacing: 14) {
            Button {
                Task { await coordinator.resume() }
            } label: {
                Label("Resume", systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .tint(.red)
            .accessibilityLabel("Resume recording")

            Button {
                Task { await stopRecording() }
            } label: {
                Label("Stop", systemImage: "stop.fill")
            }
            .buttonStyle(.glass)
            .accessibilityLabel("Stop recording")
        }
        .controlSize(.extraLarge)
        .font(.headline)
        .frame(maxWidth: 400, minHeight: 84)
    }

    private var captureActions: some View {
        HStack(spacing: 8) {
            if coordinator.state == .recording {
                Button {
                    Task { await coordinator.pause() }
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "pause.fill").font(.title3)
                        Text("Pause").font(.caption2.weight(.medium))
                    }
                    .padding(.horizontal, 14)
                    .frame(minWidth: 56, minHeight: 56)
                    .glassEffect(.regular, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Pause recording")
                .frame(maxWidth: .infinity)

                recordButton

                HighlightMarkButton(
                    count: coordinator.highlightCount,
                    action: { coordinator.addHighlight() }
                )
                .frame(maxWidth: .infinity)
            } else {
                recordButton
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .trailing) {
                        if coordinator.state == .idle, engineChoice == .onDevice {
                            RecordOnlyToggleButton(
                                recordOnly: !liveTranscriptionEnabled,
                                action: { liveTranscriptionEnabled.toggle() }
                            )
                            .padding(.trailing, 16)
                        }
                    }
            }
        }
    }

    private var recordButton: some View {
        let canStop = coordinator.state.canStop
        return Button {
            Task {
                if canStop {
                    await stopRecording()
                } else {
                    pollTask?.cancel()
                    processingRecordingID = nil
                    processingTimeline = nil
                    viewMode = .transcript
                    await coordinator.start(
                        engineChoice: engineChoice,
                        liveTranscription: liveTranscriptionEnabled
                    )
                }
            }
        } label: {
            ZStack {
                Circle()
                    .stroke(.quaternary, lineWidth: 4)
                    .frame(width: 84, height: 84)
                if coordinator.state.isBusy {
                    ProgressView()
                } else {
                    RoundedRectangle(cornerRadius: canStop ? 8 : 38)
                        .fill(.red)
                        .frame(width: canStop ? 34 : 72, height: canStop ? 34 : 72)
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(canStop ? Text("Stop recording") : Text("Start recording"))
        .disabled(coordinator.state.isBusy)
    }

    private func stopRecording() async {
        let id = coordinator.currentRecordingID
        await coordinator.stop()
        guard coordinator.state == .idle, let id, coordinator.currentRecordingID == id else { return }
        if !coordinator.segments.isEmpty || !coordinator.liveTopics.isEmpty {
            processingRecordingID = id
            viewMode = .progress
            startProcessingPoll(id)
        } else {
            dismiss()
        }
    }
}

/// Idle-state companion to the record button: toggles record-only mode for
/// on-device takes — audio only, transcribed on the Mac after upload.
struct RecordOnlyToggleButton: View {
    let recordOnly: Bool
    let action: () -> Void

    /// Names the current mode, not the action — one word per state.
    private var label: LocalizedStringKey {
        recordOnly ? "Recording" : "Transcript"
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: recordOnly ? "waveform.slash" : "waveform")
                    .font(.title3)
                    .foregroundStyle(recordOnly ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .contentTransition(.symbolEffect(.replace))
                Text(label)
                    .font(.caption2.weight(.medium))
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundStyle(recordOnly ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            }
            .padding(.horizontal, 14)
            .frame(height: 56)
            .glassEffect(.regular, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: recordOnly)
        .accessibilityLabel("Record only")
        .accessibilityAddTraits(recordOnly ? .isSelected : [])
    }
}

/// Marks the current moment while recording: star pops, counter ticks up —
/// the timestamp lands in the session's highlight list.
struct HighlightMarkButton: View {
    let count: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: "star.fill")
                    .font(.title3)
                    .foregroundStyle(.yellow)
                    .symbolEffect(.bounce, value: count)
                if count >= 1 {
                    Text("\(count)")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
            }
            .frame(width: 56, height: 56)
            .glassEffect(.regular, in: Circle())
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.success, trigger: count)
        .accessibilityLabel("Mark highlight")
    }
}

struct LevelMeter: View {
    let level: Float

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 3) {
                let bars = 24
                ForEach(0 ..< bars, id: \.self) { index in
                    let threshold = Float(index) / Float(bars)
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(level > threshold ? Color.red : Color(.quaternarySystemFill))
                        .frame(width: (geo.size.width - CGFloat(bars - 1) * 3) / CGFloat(bars))
                }
            }
        }
        .frame(height: 18)
        .accessibilityHidden(true)
    }
}
