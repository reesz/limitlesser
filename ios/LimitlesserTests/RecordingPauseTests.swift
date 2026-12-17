import AVFoundation
@testable import Limitlesser
import SwiftData
import XCTest

@MainActor
final class RecordingPauseTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let source = ToneSource()
    private var config: ServerConfig!
    private var api: APIClient!
    private var sync: SyncEngine!
    private var container: ModelContainer!

    override func setUp() async throws {
        config = try ServerConfig(defaults: XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        api = APIClient(config: config)
        sync = SyncEngine(api: api, audioDirectory: directory)
        sync.simulateOffline = true
        container = try StoreSupport.container(inMemory: true)
        await sync.start(container: container)
    }

    override func tearDown() async throws {
        sync?.stop()
        // Release SwiftData's SQLite connections before removing the temporary store.
        sync = nil
        container = nil
        await Task.yield()
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeRecorder() -> RecordingCoordinator {
        let recorder = RecordingCoordinator(
            api: api, sync: sync, config: config, liveEngineFactory: { _ in FinalizingEngine() }
        )
        recorder.audioSourceOverride = source
        return recorder
    }

    func testHighlightFollowsCapturedSamplesInsteadOfWallTime() async throws {
        let recorder = makeRecorder()
        await recorder.start(engineChoice: .onDevice, liveTranscription: false)
        try source.emit(seconds: 2)
        recorder.addHighlight()
        await Task.yield()
        await recorder.stop()
        let items = try ModelContext(container).fetch(FetchDescriptor<OutboxItemEntity>())
        let highlight = try XCTUnwrap(items.first { $0.kind == "highlight" })
        let payload = try JSONDecoder().decode(SyncEngine.HighlightPayload.self, from: highlight.payload)
        XCTAssertEqual(payload.t, 2, accuracy: 0.001)
    }

    func testPauseIsAvailableAsSoonAsTheMicrophoneStarts() async throws {
        let engine = DelayedEngine()
        let recorder = RecordingCoordinator(
            api: api, sync: sync, config: config, liveEngineFactory: { _ in engine }
        )
        recorder.audioSourceOverride = source
        let start = Task { await recorder.start(engineChoice: .onDevice) }
        for await _ in engine.starting.stream {
            break
        }
        try source.emit(seconds: 1)
        await recorder.pause()
        engine.release.continuation.finish()
        await start.value
        XCTAssertEqual(recorder.state, .paused)
        XCTAssertEqual(recorder.elapsed, 1, accuracy: 0.001)
        await recorder.stop()
    }

    func testCloseReopenAndResumeJoinsOnlyRecordedAudioInOrder() async throws {
        config.generatedOutputLanguage = .english
        let first = makeRecorder()
        await first.start(engineChoice: .onDevice, liveTranscription: false)
        let id = try XCTUnwrap(first.currentRecordingID)
        try source.emit(seconds: 1)
        first.addHighlight()
        await first.pause()
        XCTAssertEqual(first.state, .paused)
        XCTAssertEqual(first.elapsed, 1, accuracy: 0.001)
        XCTAssertEqual(first.level, 0)
        first.addHighlight()
        try source.emit(seconds: 4)
        XCTAssertEqual(first.highlightCount, 1)
        XCTAssertTrue(first.closePaused())
        XCTAssertEqual(first.state, .idle)
        XCTAssertNil(first.currentRecordingID)

        config.generatedOutputLanguage = .german
        let context = ModelContext(container)
        let draft = try XCTUnwrap(context.fetch(FetchDescriptor<PausedRecordingEntity>()).first)
        XCTAssertEqual(draft.id, id)
        XCTAssertEqual(draft.durationS, 1, accuracy: 0.001)
        XCTAssertTrue(try context.fetch(FetchDescriptor<RecordingEntity>()).isEmpty)
        XCTAssertEqual(try context.fetch(FetchDescriptor<OutboxItemEntity>()).map(\.kind), ["highlight"])

        let reopened = makeRecorder()
        XCTAssertTrue(reopened.openPaused(draft))
        reopened.resetForNewSession()
        XCTAssertEqual(reopened.state, .paused)
        XCTAssertTrue(reopened.liveTranscriptionOff)
        XCTAssertEqual(reopened.highlightCount, 1)
        try source.emit(seconds: 3)
        source.format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        await reopened.resume()
        XCTAssertEqual(reopened.state, .recording)
        XCTAssertEqual(reopened.currentRecordingID, id)
        try source.emit(seconds: 2, frequency: 880)
        reopened.addHighlight()
        await reopened.stop()
        XCTAssertEqual(reopened.state, .idle, reopened.errorTechnicalDetail ?? "")

        let saved = ModelContext(container)
        XCTAssertTrue(try saved.fetch(FetchDescriptor<PausedRecordingEntity>()).isEmpty)
        let recordings = try saved.fetch(FetchDescriptor<RecordingEntity>())
        XCTAssertEqual(recordings.map(\.id), [id])
        XCTAssertEqual(recordings.first?.liveEngine, "none")
        let items = try saved.fetch(FetchDescriptor<OutboxItemEntity>())
        XCTAssertEqual(items.map(\.kind).sorted(), ["audio", "create", "finish", "highlight", "highlight"])
        let times = try items.filter { $0.kind == "highlight" }.map {
            try JSONDecoder().decode(SyncEngine.HighlightPayload.self, from: $0.payload).t
        }
        XCTAssertEqual(times.sorted(), [1, 3])
        let create = try XCTUnwrap(items.first { $0.kind == "create" })
        let payload = try JSONSerialization.jsonObject(with: create.payload) as? [String: String]
        XCTAssertEqual(payload?["output_language"], "en")
        let audioPath = try XCTUnwrap(recordings.first?.localAudioPath)
        let audio = try AVAudioFile(forReading: directory.appendingPathComponent(audioPath))
        let rate = audio.processingFormat.sampleRate
        XCTAssertEqual(Double(audio.length) / rate, 3, accuracy: 0.08)
        // Count positive zero crossings in a half-second window in each part.
        for (start, expected) in [(0.25, 220), (1.25, 440)] {
            audio.framePosition = Int64(start * rate)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(
                pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(rate / 2)
            ))
            try audio.read(into: buffer)
            let data = try XCTUnwrap(buffer.floatChannelData?[0])
            let crossings = (1 ..< Int(buffer.frameLength)).filter { data[$0 - 1] < 0 && data[$0] >= 0 }
            XCTAssertEqual(crossings.count, expected, accuracy: 3)
        }
    }

    func testRepeatedPausesDrainFinalTextAndStopWhilePaused() async throws {
        let recorder = makeRecorder()
        await recorder.start(engineChoice: .onDevice)
        try source.emit(seconds: 1)
        await recorder.pause()
        XCTAssertEqual(recorder.segments.map(\.t0), [0])
        await recorder.resume()
        try source.emit(seconds: 1)
        await recorder.pause()
        XCTAssertTrue(recorder.closePaused())
        let draft = try XCTUnwrap(ModelContext(container).fetch(FetchDescriptor<PausedRecordingEntity>())
            .first)
        XCTAssertTrue(recorder.openPaused(draft))
        XCTAssertEqual(recorder.elapsed, 2, accuracy: 0.001)
        XCTAssertEqual(recorder.segments.map(\.t0), [0, 1])
        XCTAssertEqual(Set(recorder.segments.map(\.id)).count, 2)
        await recorder.stop()
        await recorder.stop()
        let saved = ModelContext(container)
        XCTAssertTrue(try saved.fetch(FetchDescriptor<PausedRecordingEntity>()).isEmpty)
        let items = try saved.fetch(FetchDescriptor<OutboxItemEntity>())
        XCTAssertEqual(items.map(\.kind).sorted(), ["audio", "create", "finish", "live"])
        let live = try XCTUnwrap(items.first { $0.kind == "live" })
        let segments = try JSONDecoder().decode([LiveSegmentDTO].self, from: live.payload)
        XCTAssertEqual(segments.map(\.t1), [0.8, 1.8])
    }

    func testFailedResumeKeepsPausedAudioAndAllowsRetry() async throws {
        let recorder = makeRecorder()
        await recorder.start(engineChoice: .onDevice, liveTranscription: false)
        let id = recorder.currentRecordingID
        try source.emit(seconds: 1)
        await recorder.pause()
        source.failStart = true
        await recorder.resume()
        XCTAssertEqual(recorder.state, .paused)
        XCTAssertEqual(recorder.currentRecordingID, id)
        XCTAssertNotNil(recorder.errorMessage)
        source.failStart = false
        await recorder.resume()
        XCTAssertNil(recorder.errorMessage)
        try source.emit(seconds: 1)
        await recorder.pause()
        XCTAssertEqual(recorder.elapsed, 2, accuracy: 0.001)
        await recorder.stop()
        XCTAssertEqual(recorder.state, .idle)
    }

    func testIndependentDraftsSurviveReopeningTheStore() async throws {
        let url = directory.appendingPathComponent("recordings.store")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func reopenStore() async throws {
            sync.stop()
            sync = SyncEngine(api: api, audioDirectory: directory)
            sync.simulateOffline = true
            container = try StoreSupport.container(storeURL: url)
            await sync.start(container: container)
        }

        try await reopenStore()
        var ids: [String] = []
        do {
            let recorder = makeRecorder()
            for seconds in 1 ... 2 {
                await recorder.start(engineChoice: .onDevice, liveTranscription: false)
                try ids.append(XCTUnwrap(recorder.currentRecordingID))
                try source.emit(seconds: seconds)
                await recorder.pause()
                XCTAssertTrue(recorder.closePaused())
            }
        }
        try await reopenStore()
        let drafts = try ModelContext(container).fetch(FetchDescriptor<PausedRecordingEntity>(
            sortBy: [SortDescriptor(\.durationS)]
        ))
        XCTAssertEqual(drafts.map(\.id), ids)
        let recorder = makeRecorder()
        XCTAssertTrue(try recorder.openPaused(XCTUnwrap(drafts.first)))
        await recorder.resume()
        XCTAssertFalse(try recorder.openPaused(XCTUnwrap(drafts.last)))
        try source.emit(seconds: 1)
        await recorder.stop()
        let context = ModelContext(container)
        XCTAssertEqual(try context.fetch(FetchDescriptor<PausedRecordingEntity>()).map(\.id), [ids[1]])
        XCTAssertEqual(try context.fetch(FetchDescriptor<RecordingEntity>()).map(\.id), [ids[0]])
    }

    func testMissingPartPreventsPartialUploadAndPreservesTheDraftForRetry() async throws {
        let recorder = makeRecorder()
        await recorder.start(engineChoice: .onDevice, liveTranscription: false)
        try source.emit(seconds: 1)
        await recorder.pause()
        let first = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ).first)
        await recorder.resume()
        try source.emit(seconds: 1)
        let moved = directory.appendingPathComponent("temporarily-unavailable")
        try FileManager.default.moveItem(at: first, to: moved)
        await recorder.stop()
        XCTAssertEqual(recorder.state, .paused)
        XCTAssertNotNil(recorder.errorMessage)
        XCTAssertTrue(try ModelContext(container).fetch(FetchDescriptor<OutboxItemEntity>()).isEmpty)
        XCTAssertTrue(recorder.closePaused())
        try FileManager.default.moveItem(at: moved, to: first)
        let draft = try XCTUnwrap(ModelContext(container).fetch(FetchDescriptor<PausedRecordingEntity>())
            .first)
        XCTAssertTrue(recorder.openPaused(draft))
        XCTAssertEqual(recorder.elapsed, 2, accuracy: 0.001)
        await recorder.stop()
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
    }
}

/// A microphone with deterministic time and frequency. The app still has to write, close,
/// join and decode real AAC audio, even when the input route changes between parts.
private final class ToneSource: AudioSource {
    var format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
    var failStart = false
    private var handler: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)?

    func prepare() throws {}

    func start(bufferHandler: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) throws {
        if failStart {
            throw CocoaError(.fileWriteUnknown)
        }
        handler = bufferHandler
    }

    func stop() {
        handler = nil
    }

    func emit(seconds: Int, frequency: Double = 440) throws {
        let frames = AVAudioFrameCount(format.sampleRate / 10)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0 ..< Int(frames) {
            samples[i] = Float(sin(Double(i) * 2 * .pi * frequency / format.sampleRate)) * 0.5
        }
        for i in 0 ..< seconds * 10 {
            handler?(buffer, AVAudioTime(sampleTime: Int64(i * Int(frames)), atRate: format.sampleRate))
        }
    }
}

private final class DelayedEngine: LiveTranscriptionEngine, Sendable {
    let starting = AsyncStream.makeStream(of: Void.self)
    let release = AsyncStream.makeStream(of: Void.self)
    let results = AsyncStream<LiveSegmentDTO> { $0.finish() }

    func start(context _: LiveContext) async throws {
        starting.continuation.yield()
        for await _ in release.stream {}
    }

    func stop() async {}
}

private final class FinalizingEngine: LiveTranscriptionEngine, Sendable {
    private let stream = AsyncStream.makeStream(of: LiveSegmentDTO.self)
    var results: AsyncStream<LiveSegmentDTO> {
        stream.stream
    }

    func start(context _: LiveContext) async throws {}

    func stop() async {
        stream.continuation.yield(LiveSegmentDTO(
            id: "ls-0000", t0: 0, t1: 0.8, text: "spoken", isFinal: true, conf: nil,
            engine: "on_device:en-US", ts: "t"
        ))
        stream.continuation.finish()
    }
}
