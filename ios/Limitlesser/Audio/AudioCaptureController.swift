import AVFoundation
import Foundation

/// AVAudioPCMBuffer is not Sendable; buffers are handed over strictly
/// one-producer → one-consumer, so the box is safe by construction.
final class AudioBufferBox: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer

    init(_ buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }
}

/// One audio source, two outputs: an incrementally written m4a (source of truth)
/// and a 16 kHz mono PCM stream for whichever live engine is active.
final class AudioCaptureController: @unchecked Sendable {
    private let source: AudioSource
    private let fileURL: URL
    private var audioFile: AVAudioFile?
    private var converter: PCMConverter?
    // The tap and the main actor can overlap when stopping or marking a highlight.
    private let fileLock = NSLock()
    private var writtenFrames: AVAudioFramePosition = 0
    private var sampleRate: Double = 1

    var duration: TimeInterval {
        fileLock.withLock { Double(writtenFrames) / sampleRate }
    }

    private let levelsContinuation: AsyncStream<Float>.Continuation
    let levels: AsyncStream<Float>
    private let pcmContinuation: AsyncStream<Data>.Continuation
    let pcm16k: AsyncStream<Data>
    private let buffersContinuation: AsyncStream<AudioBufferBox>.Continuation
    /// Raw buffers in source format — consumed by the on-device SpeechAnalyzer engine.
    let rawBuffers: AsyncStream<AudioBufferBox>

    init(source: AudioSource, fileURL: URL) {
        self.source = source
        self.fileURL = fileURL
        (levels, levelsContinuation) = AsyncStream.makeStream(
            of: Float.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        (pcm16k, pcmContinuation) = AsyncStream.makeStream(
            of: Data.self,
            bufferingPolicy: .bufferingNewest(64)
        )
        (rawBuffers, buffersContinuation) = AsyncStream.makeStream(
            of: AudioBufferBox.self,
            bufferingPolicy: .bufferingNewest(64)
        )
    }

    func start() throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try source.prepare() // must precede reading `format` (device reports 0 Hz before activation)
        let format = source.format
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(
                domain: "AudioCaptureController", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "audio source reported an invalid format"] // i18n-exempt
            )
        }
        // Channel count must match the incoming buffers exactly, or
        // ExtAudioFileWrite fails with -50 (caught by PCMConverterTests).
        // Quality preset instead of a fixed bitrate: a hardcoded 96 kbps is
        // rejected by the AAC codec ('!dat', kAudioCodecUnsupportedFormatError)
        // for low-rate input routes; the preset is valid at every sample rate.
        do {
            audioFile = try AVAudioFile(
                forWriting: fileURL,
                settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: format.sampleRate,
                    AVNumberOfChannelsKey: format.channelCount,
                    AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
                ]
            )
        } catch {
            throw NSError(
                domain: "AudioCaptureController", code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "could not create recording file for input format " // i18n-exempt: technical detail
                        + "\(Int(format.sampleRate)) Hz/\(format.channelCount)ch: "
                        + error.localizedDescription,
                ]
            )
        }
        sampleRate = format.sampleRate
        converter = PCMConverter(inputFormat: format)

        try source.start { [weak self] buffer, _ in
            self?.handle(buffer: buffer)
        }
    }

    func stop() -> URL {
        source.stop()
        fileLock.withLock { audioFile = nil } // closes/flushes the file
        levelsContinuation.finish()
        pcmContinuation.finish()
        buffersContinuation.finish()
        return fileURL
    }

    private func handle(buffer: AVAudioPCMBuffer) {
        let written = fileLock.withLock {
            guard let audioFile, (try? audioFile.write(from: buffer)) != nil else { return false }
            writtenFrames += AVAudioFramePosition(buffer.frameLength)
            return true
        }
        guard written else { return }
        buffersContinuation.yield(AudioBufferBox(buffer))
        if let data = converter?.convert(buffer) {
            pcmContinuation.yield(data)
        }
        levelsContinuation.yield(Self.rmsLevel(buffer))
    }

    static func rmsLevel(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        let count = Int(buffer.frameLength)
        var sum: Float = 0
        for i in 0 ..< count {
            let sample = data[0][i]
            sum += sample * sample
        }
        return min(1.0, sqrt(sum / Float(count)) * 6)
    }
}
