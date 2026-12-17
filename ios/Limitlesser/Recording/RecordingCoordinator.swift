import ActivityKit
import AVFoundation
import Foundation
import Observation
import SwiftData
import UIKit

/// One open recording at a time. A paused take owns closed audio files and can
/// be put away independently of the server's library mirror.
@Observable @MainActor
final class RecordingCoordinator {
    enum State: Equatable {
        case idle, starting, recording, pausing, paused, stopping

        var isBusy: Bool {
            self == .starting || self == .pausing || self == .stopping
        }

        var canStop: Bool {
            self == .recording || self == .paused
        }
    }

    private(set) var state: State = .idle
    private(set) var elapsed: TimeInterval = 0
    private(set) var level: Float = 0
    private(set) var errorMessage: String?
    private(set) var errorTechnicalDetail: String?
    private var session: RecordingSession?
    private var draftSaved = false
    var currentRecordingID: String? {
        session?.id
    }

    var highlightCount: Int {
        session?.highlightCount ?? 0
    }

    var workingTitle: String? {
        session?.title
    }

    var liveTranscriptionOff: Bool {
        session?.liveEngine == "none"
    }

    var liveTopics: [TopicDTO] {
        session?.topics ?? []
    }

    var segments: [LiveSegmentDTO] {
        session?.segments ?? []
    }

    var audioSourceOverride: AudioSource?

    private let api: APIClient
    private let sync: SyncEngine
    private let config: ServerConfig
    private let liveEngineFactory: ((Locale) -> LiveTranscriptionEngine)?

    private var capture: AudioCaptureController?
    private var engine: LiveTranscriptionEngine?
    private var socket: SessionSocket?
    private var levelTask: Task<Void, Never>?
    private var resultsTask: Task<Void, Never>?
    var processingActivities: ProcessingActivityController?
    private var liveActivity: Activity<RecordingActivityAttributes>?

    init(
        api: APIClient,
        sync: SyncEngine,
        config: ServerConfig,
        liveEngineFactory: ((Locale) -> LiveTranscriptionEngine)? = nil
    ) {
        self.api = api
        self.sync = sync
        self.config = config
        self.liveEngineFactory = liveEngineFactory
    }

    func start(engineChoice: LiveEngineChoice, liveTranscription: Bool = true) async {
        guard state == .idle else { return }
        resetForNewSession()
        state = .starting
        guard await microphoneAllowed() else {
            state = .idle
            return
        }

        let recordOnly = engineChoice == .onDevice && !liveTranscription
        let liveLocale = config.textOutputLanguage.resolvedLocaleIdentifier()
        let outputLanguage = config.generatedOutputLanguage.resolved()
        let languageHint = config.languageHint
        let liveEngine = recordOnly ? "none" : engineChoice.rawValue
        let serverKey = config.activeServerKey
        var remote: RecordingDTO?
        if sync.serverReachable {
            remote = try? await api.createRecording(
                languageHint: languageHint, outputLanguage: outputLanguage,
                liveEngine: liveEngine, device: UIDevice.current.model
            )
        }
        let fallback = remote == nil && engineChoice.needsServer
        if fallback {
            setError(
                String(localized: "Server unreachable — recording locally with on-device transcription.")
            )
        }
        session = RecordingSession(
            id: remote?.id ?? "local-\(UUID().uuidString.prefix(8))",
            startedAt: Date(),
            serverKey: remote == nil ? nil : serverKey,
            languageHint: languageHint,
            outputLanguage: outputLanguage,
            localeIdentifier: liveLocale,
            liveEngine: fallback ? LiveEngineChoice.onDevice.rawValue : liveEngine
        )
        if await !startPart() {
            if let remote {
                try? await api.deleteRecording(id: remote.id)
            }
            session = nil
            state = .idle
        }
    }

    func pause() async {
        guard state == .recording else { return }
        state = .pausing
        await finishPart(pausing: true)
        saveDraft()
        await endLiveActivity()
        state = .paused
    }

    /// The saved checkpoint remains intact until a newer pause or a successful stop.
    func resume() async {
        guard state == .paused else { return }
        state = .starting
        clearError()
        guard await microphoneAllowed(), await startPart() else {
            state = .paused
            return
        }
    }

    func closePaused() -> Bool {
        guard state == .paused else { return false }
        if !draftSaved {
            saveDraft()
        }
        guard draftSaved else { return false }
        state = .idle
        resetForNewSession()
        return true
    }

    func openPaused(_ draft: PausedRecordingEntity) -> Bool {
        guard state == .idle else { return false }
        resetForNewSession()
        do {
            let restored = try JSONDecoder().decode(RecordingSession.self, from: draft.snapshot)
            guard restored.id == draft.id else { throw CocoaError(.fileReadCorruptFile) }
            session = restored
            elapsed = restored.durationS
            draftSaved = true
            state = .paused
            return true
        } catch {
            setError(
                String(localized: "Could not open the paused recording."),
                technicalDetail: error.localizedDescription
            )
            return false
        }
    }

    private func saveDraft() {
        guard let session else { return }
        do {
            try sync.savePausedRecording(session)
            draftSaved = true
        } catch {
            setError(
                String(localized: "Could not save the paused recording. Try closing it again."),
                technicalDetail: error.localizedDescription
            )
        }
    }

    func addHighlight() {
        guard state == .recording, let recordingID = currentRecordingID, let capture else { return }
        let t = (session?.durationS ?? 0) + capture.duration
        session?.highlightCount += 1
        Task { await sync.submitHighlight(recordingID: recordingID, t: t) }
    }

    func resetForNewSession() {
        guard state == .idle else { return }
        session = nil
        draftSaved = false
        clearError()
        elapsed = 0
        level = 0
    }

    func stop() async {
        guard state.canStop else { return }
        state = .stopping
        clearError()
        if capture != nil {
            await finishPart(pausing: false)
        }
        guard let session else {
            state = .idle
            return
        }
        let parts = session.audioURLs(in: sync.audioDirectory)
        // A multi-part export can take time. Save the last run before starting it.
        if parts.count > 1, !draftSaved {
            saveDraft()
        }
        var audio: URL?
        do {
            audio = try await RecordingAudio.join(parts)
            let size = try audio?.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let uploadAudio = size > 4096
            try sync.finishRecording(session, audio: audio, uploadAudio: uploadAudio)
            if !uploadAudio {
                setError(String(localized: "No audio was captured — recording not uploaded."))
            }
        } catch {
            if parts.count > 1, let audio {
                try? FileManager.default.removeItem(at: audio)
            }
            if !draftSaved {
                saveDraft()
            }
            setError(
                String(localized: "Could not finish the recording. Tap Stop to try again."),
                technicalDetail: error.localizedDescription
            )
            await endLiveActivity()
            state = .paused
            return
        }
        for part in parts where part != audio {
            try? FileManager.default.removeItem(at: part)
        }
        await beginProcessingActivity()
        elapsed = 0
        state = .idle
        await sync.tick()
    }

    // MARK: - One uninterrupted run of the microphone

    private func microphoneAllowed() async -> Bool {
        if audioSourceOverride != nil {
            return true
        }
        guard await AVAudioApplication.requestRecordPermission() else {
            setError(
                String(localized: "Microphone access denied — allow it in Settings → Privacy → Microphone.")
            )
            return false
        }
        return true
    }

    private func startPart() async -> Bool {
        guard let session else { return false }
        let source = audioSourceOverride ?? MicSource(preferBluetooth: config.micSource == "bluetooth")
        let file = session.partURL(session.partCount, in: sync.audioDirectory)
        let capture = AudioCaptureController(source: source, fileURL: file)
        do {
            try capture.start()
        } catch {
            _ = capture.stop()
            try? FileManager.default.removeItem(at: file)
            setError(
                String(localized: "Recording could not start."),
                technicalDetail: error.localizedDescription
            )
            return false
        }

        self.capture = capture
        draftSaved = false
        let offset = session.durationS
        state = .recording
        levelTask = Task { [weak self] in
            for await value in capture.levels {
                guard let self, self.capture === capture else { return }
                level = value
                elapsed = offset + capture.duration
            }
        }
        startLiveActivity()

        let choice = LiveEngineChoice(rawValue: session.liveEngine)
        let locale = Locale(identifier: session.localeIdentifier)
        if let choice {
            if !session.localOnly {
                connectSocket(recordingID: session.id)
            }
            let engine: LiveTranscriptionEngine = switch choice {
            case .onDevice:
                liveEngineFactory?(locale) ?? OnDeviceEngine(locale: locale)
            case .macStream, .macBatch:
                MacStreamEngine(engineName: choice.rawValue, languageHint: session.languageHint)
            }
            let context = LiveContext(
                recordingID: session.id, locale: locale, pcm16k: capture.pcm16k,
                rawBuffers: capture.rawBuffers, socket: socket, part: session.partCount,
                offset: session.durationS
            )
            do {
                try await engine.start(context: context)
            } catch {
                if self.capture === capture {
                    setError(
                        String(localized: "Live transcription unavailable."),
                        technicalDetail: error.localizedDescription
                    )
                }
            }
            // A model download or socket handshake can outlast this microphone run.
            guard self.capture === capture else {
                await engine.pause()
                return true
            }
            self.engine = engine
            observeResults(engine, context: context, choice: choice)
        }
        return true
    }

    private func finishPart(pausing: Bool) async {
        guard let capture else { return }
        // Release the microphone before waiting for recognition or network I/O.
        let url = capture.stop()
        self.capture = nil
        levelTask?.cancel()
        levelTask = nil
        level = 0
        if capture.duration > 0 {
            session?.durationS += capture.duration
            session?.partCount += 1
        } else {
            try? FileManager.default.removeItem(at: url)
        }
        elapsed = session?.durationS ?? 0
        if pausing {
            await engine?.pause()
        } else {
            await engine?.stop()
        }
        // Both engines close their results stream after emitting the last finals.
        await resultsTask?.value
        resultsTask = nil
        socket?.close()
        socket = nil
        engine = nil
    }

    private func connectSocket(recordingID: String) {
        let socket = SessionSocket(url: config.wsURL(path: "/v1/recordings/\(recordingID)/session"))
        socket.onRecordingTitle = { [weak self, weak socket] title in
            Task { @MainActor [weak self, weak socket] in
                guard let self, let socket, self.socket === socket else { return }
                session?.title = title
                applyTitleLocally(title)
                await pushLiveActivityState()
            }
        }
        socket.onChapters = { [weak self, weak socket] topics in
            Task { @MainActor [weak self, weak socket] in
                guard let self, let socket, self.socket === socket else { return }
                session?.topics = topics
                await pushLiveActivityState()
            }
        }
        self.socket = socket
        socket.connect()
    }

    private func observeResults(
        _ engine: LiveTranscriptionEngine, context: LiveContext, choice: LiveEngineChoice
    ) {
        resultsTask = Task { [weak self] in
            for await result in engine.results {
                guard let self else { return }
                // Updated Macs already apply the offset before storing and returning
                // the segment. Local engines and older Macs restart from zero.
                let prefix = "p\(context.part)-"
                let segment: LiveSegmentDTO = if context.part > 0, !result.id.hasPrefix(prefix) {
                    LiveSegmentDTO(
                        id: prefix + result.id, t0: context.offset + result.t0,
                        t1: context.offset + result.t1,
                        text: result.text, isFinal: result.isFinal, conf: result.conf,
                        engine: result.engine, ts: result.ts
                    )
                } else {
                    result
                }
                mergeSegment(segment)
                if choice == .onDevice, segment.isFinal,
                   let text = SessionFrameCodec.encodeLiveSegment(segment) {
                    await context.socket?.send(text: text)
                }
            }
        }
    }

    private func mergeSegment(_ segment: LiveSegmentDTO) {
        if let index = segments.firstIndex(where: { $0.id == segment.id }) {
            if !segments[index].isFinal {
                session?.segments[index] = segment
            }
        } else {
            session?.segments.append(segment)
            session?.segments.sort { $0.t0 < $1.t0 }
        }
    }

    private func applyTitleLocally(_ title: String) {
        guard let recordingID = currentRecordingID, let context = sync.context else { return }
        let descriptor = FetchDescriptor<RecordingEntity>(
            predicate: #Predicate { $0.id == recordingID }
        )
        if let entity = try? context.fetch(descriptor).first {
            entity.title = title
            try? context.save()
        }
    }

    private func clearError() {
        errorMessage = nil
        errorTechnicalDetail = nil
    }

    private func setError(_ message: String, technicalDetail: String? = nil) {
        errorMessage = message
        errorTechnicalDetail = technicalDetail
    }

    // MARK: - Live Activity (lock screen / Dynamic Island)

    private var activityState: RecordingActivityAttributes.ContentState {
        let chapters = liveTopics.flatMap(\.chapters)
        return .init(
            title: workingTitle ?? "",
            chapterTitle: chapters.last?.title,
            chapterCount: chapters.count
        )
    }

    private func startLiveActivity(processing: Bool = false) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let attributes = RecordingActivityAttributes(
            startedAt: Date().addingTimeInterval(-elapsed),
            recordingID: currentRecordingID
        )
        let content = processing ? processingContent : .init(state: activityState, staleDate: nil)
        liveActivity = try? Activity.request(
            attributes: attributes, content: content, pushType: .token
        )
        if let liveActivity {
            processingActivities?.observe(liveActivity)
        }
    }

    private var processingContent: ActivityContent<RecordingActivityAttributes.ContentState> {
        var content = activityState
        content.phase = "processing"
        content.durationSeconds = max(0, Int(elapsed))
        return .init(state: content, staleDate: Date().addingTimeInterval(180))
    }

    private func beginProcessingActivity() async {
        if let liveActivity {
            nonisolated(unsafe) let activity = liveActivity
            self.liveActivity = nil
            await activity.update(processingContent)
        } else {
            // Stopping a paused take has no running timer to transition.
            startLiveActivity(processing: true)
            liveActivity = nil
        }
    }

    private func pushLiveActivityState() async {
        guard let liveActivity else { return }
        nonisolated(unsafe) let activity = liveActivity
        await activity.update(.init(state: activityState, staleDate: nil))
    }

    private func endLiveActivity() async {
        guard let liveActivity else { return }
        nonisolated(unsafe) let activity = liveActivity
        self.liveActivity = nil
        await activity.end(.init(state: activityState, staleDate: nil), dismissalPolicy: .immediate)
    }
}
