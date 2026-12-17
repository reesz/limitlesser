import Foundation

enum SessionFrame: Equatable, Sendable {
    case liveSegment(LiveSegmentDTO)
    case polishBlock(PolishBlockDTO)
    case job(stage: String, state: String, detail: String?)
    case stopped
    case error(String)
}

enum SessionFrameCodec {
    static func decode(_ text: String) -> SessionFrame? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else { return nil }
        let decoder = JSONDecoder()
        switch type {
        case "live_segment":
            guard let payload = object["segment"],
                  let raw = try? JSONSerialization.data(withJSONObject: payload),
                  let segment = try? decoder.decode(LiveSegmentDTO.self, from: raw) else { return nil }
            return .liveSegment(segment)
        case "polish_block":
            guard let payload = object["block"],
                  let raw = try? JSONSerialization.data(withJSONObject: payload),
                  let block = try? decoder.decode(PolishBlockDTO.self, from: raw) else { return nil }
            return .polishBlock(block)
        case "job":
            return .job(
                stage: object["stage"] as? String ?? "?",
                state: object["state"] as? String ?? "?",
                detail: object["detail"] as? String
            )
        case "stopped":
            return .stopped
        case "error":
            return .error(object["message"] as? String ?? "unknown error") // i18n-exempt: technical detail
        default:
            return nil
        }
    }

    static func encodeStart(
        liveEngine: String, languageHint: String, part: Int = 0, offset: TimeInterval = 0
    ) -> String {
        encode([
            "type": "start", "live_engine": liveEngine, "language_hint": languageHint,
            "part": part, "offset_s": offset,
        ])
    }

    static func encodePause() -> String {
        encode(["type": "pause"])
    }

    static func encodeStop() -> String {
        encode(["type": "stop"])
    }

    static func encodeLiveSegment(_ segment: LiveSegmentDTO) -> String? {
        guard let raw = try? JSONEncoder().encode(segment),
              let object = try? JSONSerialization.jsonObject(with: raw) else { return nil }
        return encode(["type": "live_segment", "segment": object])
    }

    private static func encode(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

/// Per-recording session WebSocket: binary PCM up, JSON frames both ways.
final class SessionSocket: @unchecked Sendable {
    private let url: URL
    private var task: URLSessionWebSocketTask?
    private let framesContinuation: AsyncStream<SessionFrame>.Continuation
    let frames: AsyncStream<SessionFrame>
    /// Side channel for the mid-recording generated title (Live Activity):
    /// `frames` has a single consumer (the live engine), so this arrives
    /// separately regardless of which engine is active.
    var onRecordingTitle: (@Sendable (String) -> Void)?
    /// Live preliminary chapters, regenerated server-side as the recording grows.
    var onChapters: (@Sendable ([TopicDTO]) -> Void)?

    init(url: URL) {
        self.url = url
        (frames, framesContinuation) = AsyncStream.makeStream(of: SessionFrame.self)
    }

    func connect() {
        var request = URLRequest(url: url)
        request.authorize()
        let task = URLSession.shared.webSocketTask(with: request)
        self.task = task
        task.resume()
        receiveLoop()
    }

    func close() {
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        framesContinuation.finish()
    }

    func send(text: String) async {
        try? await task?.send(.string(text))
    }

    func send(binary: Data) async {
        try? await task?.send(.data(binary))
    }

    private func receiveLoop() {
        task?.receive { [weak self] result in
            guard let self, task != nil else { return }
            switch result {
            case let .success(message):
                if case let .string(text) = message {
                    if let data = text.data(using: .utf8),
                       let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       object["type"] as? String == "recording_title",
                       let title = object["title"] as? String {
                        onRecordingTitle?(title)
                    } else if let data = text.data(using: .utf8),
                              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                              object["type"] as? String == "chapters",
                              let topicsJSON = object["topics"],
                              let raw = try? JSONSerialization.data(withJSONObject: topicsJSON),
                              let topics = try? JSONDecoder().decode([TopicDTO].self, from: raw) {
                        onChapters?(topics)
                    } else if let frame = SessionFrameCodec.decode(text) {
                        framesContinuation.yield(frame)
                    }
                }
                receiveLoop()
            case .failure:
                framesContinuation.finish()
                task = nil
            }
        }
    }
}
