import AVFoundation
import Foundation
import SwiftUI

struct LiveContext {
    let recordingID: String
    let locale: Locale
    /// s16le mono 16 kHz chunks (mac engines).
    let pcm16k: AsyncStream<Data>?
    /// Raw buffers in capture format (on-device engine).
    let rawBuffers: AsyncStream<AudioBufferBox>?
    /// Open session socket when the server is reachable (nil while offline).
    let socket: SessionSocket?
    var part: Int = 0
    var offset: TimeInterval = 0
}

enum LiveEngineChoice: String, CaseIterable, Identifiable {
    case onDevice = "on_device"
    case macStream = "mac_stream"
    case macBatch = "mac_batch"

    var id: String {
        rawValue
    }

    var label: LocalizedStringKey {
        switch self {
        case .onDevice: "On-device"
        case .macStream: "Mac · streaming"
        case .macBatch: "Mac · batched"
        }
    }

    var detail: LocalizedStringKey {
        switch self {
        case .onDevice: "Apple speech model on this device. Works offline."
        case .macStream: "Streams to your Mac for near-instant text."
        case .macBatch: "Your Mac transcribes clean 15 s batches."
        }
    }

    var needsServer: Bool {
        self != .onDevice
    }
}

/// A live transcription engine yields volatile and final segments while recording.
/// Engines are internally synchronized (their mutable state is confined to the
/// tasks they own), hence Sendable.
protocol LiveTranscriptionEngine: AnyObject, Sendable {
    var results: AsyncStream<LiveSegmentDTO> { get }
    func start(context: LiveContext) async throws
    func pause() async
    func stop() async
}

extension LiveTranscriptionEngine {
    /// On-device recognition is scoped to one continuous run of the microphone.
    func pause() async {
        await stop()
    }
}
