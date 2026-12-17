import Foundation

/// Owns the server connection: stats fetching plus a WebSocket on /v1/events
/// that turns pushed job/recording events into debounced stats re-fetches.
@MainActor
public final class ServerMonitor: ObservableObject {
    public enum Connection: Equatable {
        case connecting
        case live
        case unreachable
        /// Stats endpoint returned 403 — admin surfaces are localhost-only.
        case forbidden
    }

    @Published public private(set) var stats: ServerStats?
    @Published public private(set) var recordingGroups: [RecordingGroup] = []
    @Published public private(set) var users: [ServerUsers.User] = []
    @Published public private(set) var connection: Connection = .connecting
    @Published public private(set) var lastUpdated: Date?
    @Published public private(set) var baseURLString: String

    private var socketTask: URLSessionWebSocketTask?
    private var socketLoop: Task<Void, Never>?
    private var refreshDebounce: Task<Void, Never>?
    private var safetyTimer: Task<Void, Never>?
    private var reconnectDelay: TimeInterval = 2
    private var started = false

    private static let defaultsKey = "serverBaseURL"
    public static let defaultBaseURL = "http://localhost:8420"

    public init() {
        baseURLString =
            UserDefaults.standard.string(forKey: Self.defaultsKey) ?? Self.defaultBaseURL
    }

    public var baseURL: URL? { URL(string: baseURLString) }

    /// Idempotent — safe to call from every onAppear.
    public func start() {
        guard !started else { return }
        started = true
        connectSocket()
        Task { await refresh() }
        safetyTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                await self?.refresh()
            }
        }
    }

    public func setBaseURL(_ string: String) {
        baseURLString = string
        UserDefaults.standard.set(string, forKey: Self.defaultsKey)
        teardownSocket()
        reconnectDelay = 2
        connection = .connecting
        connectSocket()
        Task { await refresh() }
    }

    public func refresh() async {
        guard let base = baseURL else {
            connection = .unreachable
            return
        }
        do {
            let (data, response) = try await URLSession.shared.data(
                from: ServerEndpoints.statsURL(base: base))
            guard let http = response as? HTTPURLResponse else {
                connection = .unreachable
                return
            }
            if http.statusCode == 403 {
                connection = .forbidden
                return
            }
            guard http.statusCode == 200 else {
                connection = .unreachable
                return
            }
            stats = try ServerStats.decode(data)
            lastUpdated = Date()
            connection = socketTask == nil ? .connecting : .live
        } catch {
            connection = .unreachable
        }
        await refreshRecordings()
    }

    private func refreshRecordings() async {
        guard let base = baseURL else { return }
        // Best effort — the stats fetch above already set the connection state.
        guard
            let (data, response) = try? await URLSession.shared.data(
                from: ServerEndpoints.recordingsURL(base: base)),
            (response as? HTTPURLResponse)?.statusCode == 200,
            let list = try? ServerRecordings.decode(data)
        else { return }
        recordingGroups = list.grouped()
        users = await fetchUsers()
    }

    /// Users for the "who owns this recording?" prompt. Empty on any failure —
    /// the prompt shows a retry hint instead.
    public func fetchUsers() async -> [ServerUsers.User] {
        guard let base = baseURL,
            let (data, response) = try? await URLSession.shared.data(
                from: ServerEndpoints.usersURL(base: base)),
            (response as? HTTPURLResponse)?.statusCode == 200,
            let users = try? ServerUsers.decode(data)
        else { return [] }
        return users.users
    }

    public struct IngestResult: Equatable, Sendable {
        public let fileName: String
        public let ok: Bool
        public let detail: String
        public let recordingID: String?

        public init(fileName: String, ok: Bool, detail: String, recordingID: String?) {
            self.fileName = fileName
            self.ok = ok
            self.detail = detail
            self.recordingID = recordingID
        }
    }

    // MARK: - Admin operations (localhost-only debug surfaces)

    public nonisolated static func formBody(_ fields: [String: String]) -> Data {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._"))
        let pairs = fields.sorted { $0.key < $1.key }.map { key, value in
            let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(key)=\(encoded)"
        }
        return Data(pairs.joined(separator: "&").utf8)
    }

    /// POST/DELETE an admin operation. Returns nil on success, otherwise a
    /// short error description; on success the lists are refreshed.
    private func adminRequest(
        _ url: URL, method: String = "POST", form: [String: String] = [:]
    ) async -> String? {
        var request = URLRequest(url: url)
        request.httpMethod = method
        if !form.isEmpty {
            request.setValue(
                "application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Self.formBody(form)
        }
        do {
            let (body, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            if (200..<300).contains(status) {
                await refresh()
                return nil
            }
            let detail = String(decoding: body.prefix(300), as: UTF8.self)
            return "HTTP \(status): \(detail)"
        } catch {
            return error.localizedDescription
        }
    }

    public func reassignRecording(_ recordingID: String, to userID: Int) async -> String? {
        guard let base = baseURL else { return "no server URL" }
        return await adminRequest(
            ServerEndpoints.recordingOwnerURL(base: base, recordingID: recordingID),
            form: ["user_id": "\(userID)"])
    }

    public func deleteRecording(_ recordingID: String) async -> String? {
        guard let base = baseURL else { return "no server URL" }
        return await adminRequest(
            ServerEndpoints.deleteRecordingURL(base: base, recordingID: recordingID),
            method: "DELETE")
    }

    public func renameUser(_ userID: Int, to name: String) async -> String? {
        guard let base = baseURL else { return "no server URL" }
        return await adminRequest(
            ServerEndpoints.renameUserURL(base: base, userID: userID), form: ["name": name])
    }

    public func deleteEmptyUsers() async -> String? {
        guard let base = baseURL else { return "no server URL" }
        return await adminRequest(ServerEndpoints.deleteEmptyUsersURL(base: base))
    }

    public func deleteUser(_ userID: Int) async -> String? {
        guard let base = baseURL else { return "no server URL" }
        return await adminRequest(ServerEndpoints.deleteUserURL(base: base, userID: userID))
    }

    /// Ingest uploads get their own session: the default 60 s request
    /// timeout is too tight for big files on slow links.
    private nonisolated static let ingestSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 3600
        return URLSession(configuration: config)
    }()

    /// Sends one dropped file into the pipeline, attributed to `userID`.
    public func ingestOne(
        file: IngestFile, userID: Int, languageHint: String
    ) async -> IngestResult {
        guard let base = baseURL else {
            return IngestResult(
                fileName: file.name, ok: false, detail: "no server URL", recordingID: nil)
        }
        let result = await Self.performIngest(
            base: base, file: file, userID: userID, languageHint: languageHint)
        scheduleRefresh()
        return result
    }

    /// Reads the file and talks to the server off the main actor — a large
    /// dropped file must not stall the UI.
    private nonisolated static func performIngest(
        base: URL, file: IngestFile, userID: Int, languageHint: String
    ) async -> IngestResult {
        do {
            let data = try Data(contentsOf: file.url)
            let request = IngestUpload.request(
                base: base, fileName: file.name, fileData: data, userID: userID,
                languageHint: languageHint)
            let (body, response) = try await ingestSession.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            if status == 200 {
                let payload = try? JSONDecoder().decode([String: String].self, from: body)
                return IngestResult(
                    fileName: file.name, ok: true, detail: "uploaded",
                    recordingID: payload?["recording_id"])
            }
            let detail = String(decoding: body.prefix(200), as: UTF8.self)
            return IngestResult(
                fileName: file.name, ok: false, detail: "HTTP \(status) \(detail)",
                recordingID: nil)
        } catch {
            return IngestResult(
                fileName: file.name, ok: false, detail: error.localizedDescription,
                recordingID: nil)
        }
    }

    private func connectSocket() {
        guard let base = baseURL, let url = ServerEndpoints.eventsURL(base: base) else {
            connection = .unreachable
            return
        }
        let task = URLSession.shared.webSocketTask(with: url)
        socketTask = task
        task.resume()
        socketLoop = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    _ = try await task.receive()
                    self?.scheduleRefresh()
                } catch {
                    self?.socketDied(task)
                    return
                }
            }
        }
    }

    private func scheduleRefresh() {
        refreshDebounce?.cancel()
        refreshDebounce = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await self?.refresh()
        }
    }

    private func socketDied(_ task: URLSessionWebSocketTask) {
        guard task === socketTask else { return }  // superseded by setBaseURL
        socketTask = nil
        connection = .unreachable
        let delay = reconnectDelay
        reconnectDelay = min(reconnectDelay * 2, 30)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, self.socketTask == nil else { return }
            self.connectSocket()
        }
    }

    private func teardownSocket() {
        socketLoop?.cancel()
        socketLoop = nil
        socketTask?.cancel(with: .goingAway, reason: nil)
        socketTask = nil
    }
}
