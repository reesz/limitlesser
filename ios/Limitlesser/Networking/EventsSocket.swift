import Foundation

typealias EventsSocketReceiveResult = Result<URLSessionWebSocketTask.Message, any Error>

protocol EventsSocketTask: AnyObject, Sendable {
    func resume()
    func receive(completionHandler: @escaping @Sendable (EventsSocketReceiveResult) -> Void)
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
}

extension URLSessionWebSocketTask: EventsSocketTask {}

/// Down-only WebSocket for the server's global job/recording event feed.
@MainActor
final class EventsSocket: NSObject {
    private let url: URL
    private let taskFactory: @Sendable (URLRequest) -> any EventsSocketTask
    private var task: (any EventsSocketTask)?
    var onEvent: (@MainActor ([String: Any]) -> Void)?
    /// Fired when the socket dies so the owner can drop and reconnect it —
    /// without this the sync engine held a dead socket forever.
    var onClose: (@MainActor () -> Void)?

    init(
        url: URL,
        taskFactory: @escaping @Sendable (URLRequest) -> any EventsSocketTask = {
            URLSession.shared.webSocketTask(with: $0)
        }
    ) {
        self.url = url
        self.taskFactory = taskFactory
    }

    func connect() {
        var request = URLRequest(url: url)
        request.authorize()
        let task = taskFactory(request)
        self.task = task
        task.resume()
        receiveLoop(task)
    }

    func close() {
        let currentTask = task
        task = nil
        currentTask?.cancel(with: .goingAway, reason: nil)
    }

    private func receiveLoop(_ task: any EventsSocketTask) {
        task.receive { [weak self] result in
            switch result {
            case let .success(message):
                Task { @MainActor [weak self] in
                    self?.handle(message, from: task)
                }
            case .failure:
                Task { @MainActor [weak self] in
                    self?.handleFailure(from: task)
                }
            }
        }
    }

    private func handle(_ message: URLSessionWebSocketTask.Message, from task: any EventsSocketTask) {
        guard self.task === task else { return }
        if case let .string(text) = message,
           let data = text.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            onEvent?(object)
        }
        guard self.task === task else { return }
        receiveLoop(task)
    }

    private func handleFailure(from task: any EventsSocketTask) {
        guard self.task === task else { return }
        self.task = nil
        onClose?()
    }
}
