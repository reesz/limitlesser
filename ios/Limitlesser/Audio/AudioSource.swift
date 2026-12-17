import AVFoundation
import Foundation

/// Abstraction over "where audio buffers come from" so the simulated microphone
/// (debug builds / simulator E2E) exercises the exact same downstream path.
/// `prepare()` must run before `format` is read: on a real device the input
/// node reports a 0 Hz format until the audio session is active (CoreAudio
/// -10868 when that bogus format reaches AVAudioFile/AVAudioConverter).
protocol AudioSource: AnyObject {
    var format: AVAudioFormat { get }
    func prepare() throws
    func start(bufferHandler: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) throws
    func stop()
}

/// Real microphone via AVAudioEngine input tap.
final class MicSource: AudioSource {
    private let engine = AVAudioEngine()
    private let preferBluetooth: Bool
    private var tapInstalled = false

    /// - Parameter preferBluetooth: route input through a connected headset
    ///   (8–16 kHz telephone quality — fine for solo notes). Off by default:
    ///   the built-in mic array is the right capture device for conversations
    ///   even when AirPods are connected.
    init(preferBluetooth: Bool = false) {
        self.preferBluetooth = preferBluetooth
    }

    var format: AVAudioFormat {
        engine.inputNode.outputFormat(forBus: 0)
    }

    func prepare() throws {
        let session = AVAudioSession.sharedInstance()
        let options: AVAudioSession.CategoryOptions = preferBluetooth ? [.allowBluetoothHFP] : []
        try session.setCategory(.playAndRecord, mode: .spokenAudio, options: options)
        try session.setActive(true)
        if !preferBluetooth,
           let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
            try? session.setPreferredInput(builtIn)
        }
        let observed = engine.inputNode.outputFormat(forBus: 0)
        guard observed.sampleRate > 0, observed.channelCount > 0 else {
            throw NSError(
                domain: "MicSource", code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Microphone unavailable (no input format — is mic access allowed?)", // i18n-exempt: technical detail
                ]
            )
        }
    }

    func start(bufferHandler: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) throws {
        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, time in
            bufferHandler(buffer, time)
        }
        tapInstalled = true
        try engine.start()
    }

    func stop() {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// Debug source: plays a bundled fixture file through the real pipeline at
/// (accelerated) real-time pace. Used on the simulator, where SpeechTranscriber
/// and often the mic are unavailable.
final class FileSource: AudioSource {
    private let fileURL: URL
    private let pace: Double
    private var task: Task<Void, Never>?
    let format: AVAudioFormat

    init(fileURL: URL, pace: Double = 1.0) throws {
        self.fileURL = fileURL
        self.pace = pace
        let file = try AVAudioFile(forReading: fileURL)
        format = file.processingFormat
    }

    func prepare() throws {}

    func start(bufferHandler: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) throws {
        let file = try AVAudioFile(forReading: fileURL)
        let chunkFrames = AVAudioFrameCount(file.processingFormat.sampleRate / 2) // 500 ms
        let sampleRate = file.processingFormat.sampleRate
        let pace = pace
        task = Task.detached(priority: .userInitiated) {
            var framePosition: AVAudioFramePosition = 0
            while !Task.isCancelled, framePosition < file.length {
                guard let buffer = AVAudioPCMBuffer(
                    pcmFormat: file.processingFormat, frameCapacity: chunkFrames
                ) else { break }
                do {
                    try file.read(into: buffer, frameCount: chunkFrames)
                } catch {
                    break
                }
                if buffer.frameLength == 0 {
                    break
                }
                let when = AVAudioTime(sampleTime: framePosition, atRate: sampleRate)
                bufferHandler(buffer, when)
                framePosition += AVAudioFramePosition(buffer.frameLength)
                let seconds = Double(buffer.frameLength) / sampleRate / pace
                try? await Task.sleep(for: .seconds(seconds))
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}
