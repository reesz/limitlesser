import Foundation

/// Live engine that ships PCM to the Mac (mac_stream or mac_batch — the server
/// decides how to transcribe based on the start frame's engine name).
final class MacStreamEngine: LiveTranscriptionEngine, @unchecked Sendable {
    private let engineName: String
    private let languageHint: String
    private let resultsContinuation: AsyncStream<LiveSegmentDTO>.Continuation
    let results: AsyncStream<LiveSegmentDTO>

    private var socket: SessionSocket?
    private var pumpTask: Task<Void, Never>?
    private var receiveTask: Task<Void, Never>?

    init(engineName: String, languageHint: String) {
        self.engineName = engineName
        self.languageHint = languageHint
        (results, resultsContinuation) = AsyncStream.makeStream(of: LiveSegmentDTO.self)
    }

    func start(context: LiveContext) async throws {
        guard let socket = context.socket else {
            throw NSError(
                domain: "MacStreamEngine", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Mac live engines need a server connection"] // i18n-exempt
            )
        }
        guard let pcm = context.pcm16k else {
            throw NSError(
                domain: "MacStreamEngine", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "no PCM stream"] // i18n-exempt
            )
        }
        self.socket = socket
        await socket.send(
            text: SessionFrameCodec.encodeStart(
                liveEngine: engineName, languageHint: languageHint, part: context.part, offset: context.offset
            )
        )

        receiveTask = Task { [weak self] in
            for await frame in socket.frames {
                if frame == .stopped {
                    break
                }
                if case let .liveSegment(segment) = frame {
                    self?.resultsContinuation.yield(segment)
                }
            }
        }

        pumpTask = Task { [weak self] in
            for await chunk in pcm {
                guard let self else { return }
                await self.socket?.send(binary: chunk)
            }
        }
    }

    func pause() async {
        await finish(with: SessionFrameCodec.encodePause())
    }

    func stop() async {
        await finish(with: SessionFrameCodec.encodeStop())
    }

    private func finish(with control: String) async {
        // Capture has closed the PCM stream. Send the remaining chunks before
        // asking for final text, then wait for the acknowledgement or a timeout.
        let timeout = Task { [receiveTask, socket] in
            try await Task.sleep(for: .seconds(3))
            receiveTask?.cancel()
            socket?.close()
        }
        defer { timeout.cancel() }
        await pumpTask?.value
        await socket?.send(text: control)
        await receiveTask?.value
        resultsContinuation.finish()
    }
}
