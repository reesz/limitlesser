import AVFoundation
import Foundation
import Speech

/// Live transcription with iOS 26's SpeechAnalyzer/SpeechTranscriber —
/// the manual AVAudioConverter → AnalyzerInput pipeline that works on an
/// iOS 26 deployment target (the convenience glue classes are iOS 27+).
final class OnDeviceEngine: LiveTranscriptionEngine, @unchecked Sendable {
    enum Availability: Equatable {
        case available
        case needsDownload
        case unsupportedLocale
        case simulatorUnsupported
    }

    private let resultsContinuation: AsyncStream<LiveSegmentDTO>.Continuation
    let results: AsyncStream<LiveSegmentDTO>

    private var analyzer: SpeechAnalyzer?
    private var transcriber: SpeechTranscriber?
    private var inputBuilder: AsyncStream<AnalyzerInput>.Continuation?
    private var pumpTask: Task<Void, Never>?
    private var resultsTask: Task<Void, Never>?
    private var lastSampleTime: CMTime?
    private var assembler: SegmentAssembler

    init(locale: Locale) {
        assembler = SegmentAssembler(engineTag: "on_device:\(locale.identifier)")
        (results, resultsContinuation) = AsyncStream.makeStream(of: LiveSegmentDTO.self)
        self.locale = locale
    }

    private let locale: Locale

    static func availability(locale: Locale) async -> Availability {
        #if targetEnvironment(simulator)
            return .simulatorUnsupported
        #else
            guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
                return .unsupportedLocale
            }
            let installed = await SpeechTranscriber.installedLocales
            return installed.contains { $0.identifier(.bcp47) == supported.identifier(.bcp47) }
                ? .available
                : .needsDownload
        #endif
    }

    func start(context: LiveContext) async throws {
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange, .transcriptionConfidence]
        )
        self.transcriber = transcriber

        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.analyzer = analyzer

        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber]
        ) else {
            throw NSError(
                domain: "OnDeviceEngine", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "no analyzer audio format available"] // i18n-exempt
            )
        }

        let (inputSequence, inputBuilder) = AsyncStream.makeStream(of: AnalyzerInput.self)
        self.inputBuilder = inputBuilder

        resultsTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    self?.handle(result: result)
                }
            } catch {
                // Analyzer failures degrade the live transcript only; audio keeps recording.
            }
        }

        guard let rawBuffers = context.rawBuffers else {
            throw NSError(
                domain: "OnDeviceEngine", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "on-device engine needs raw audio buffers"] // i18n-exempt
            )
        }

        nonisolated(unsafe) let format = analyzerFormat
        pumpTask = Task.detached(priority: .userInitiated) { [weak self] in
            nonisolated(unsafe) var converter: AVAudioConverter?
            for await box in rawBuffers {
                guard let self else { return }
                let buffer = box.buffer
                if converter == nil {
                    converter = AVAudioConverter(from: buffer.format, to: format)
                }
                guard let converter,
                      let converted = Self.convert(buffer: buffer, with: converter, to: format)
                else { continue }
                inputBuilder.yield(AnalyzerInput(buffer: converted))
                noteSampleTime(of: converted)
            }
            inputBuilder.finish()
        }

        try await analyzer.start(inputSequence: inputSequence)
    }

    func stop() async {
        await pumpTask?.value
        inputBuilder?.finish()
        if let analyzer {
            if let lastSampleTime {
                try? await analyzer.finalizeAndFinish(through: lastSampleTime)
            } else {
                await analyzer.cancelAndFinishNow()
            }
        }
        resultsTask?.cancel()
        resultsContinuation.finish()
    }

    // MARK: - Internals

    private func noteSampleTime(of buffer: AVAudioPCMBuffer) {
        let frames = Double(buffer.frameLength)
        let rate = buffer.format.sampleRate
        let increment = CMTime(seconds: frames / rate, preferredTimescale: 600)
        lastSampleTime = lastSampleTime.map { CMTimeAdd($0, increment) } ?? increment
    }

    private func handle(result: SpeechTranscriber.Result) {
        let text = String(result.text.characters)
        guard !text.isEmpty else { return }
        let range = result.range
        let t0 = range.start.seconds
        let t1 = range.end.seconds
        let segment: LiveSegmentDTO = if result.isFinal {
            assembler.finalize(text: text, t0: t0, t1: t1, conf: nil)
        } else {
            assembler.volatileUpdate(text: text, t0: t0, t1: t1, conf: nil)
        }
        resultsContinuation.yield(segment)
    }

    private static func convert(
        buffer: AVAudioPCMBuffer, with converter: AVAudioConverter, to format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            return nil
        }
        var fed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, outStatus in
            if fed {
                outStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return buffer
        }
        return status == .error || out.frameLength == 0 ? nil : out
    }
}

private extension CMTime {
    var seconds: Double {
        CMTimeGetSeconds(self)
    }
}
