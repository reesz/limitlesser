import Foundation

extension URLRequest {
    /// Attach the account identity. Every server call goes through this.
    mutating func authorize() {
        setValue("Bearer \(AccountKey.token)", forHTTPHeaderField: "Authorization")
    }
}

enum APIError: Error, LocalizedError {
    case badStatus(Int, String)
    case invalidUploadOffset(Int, UInt64)
    case sourceChangedDuringUpload
    case unreachable(Error)

    var errorDescription: String? {
        switch self {
        case let .badStatus(code, body): String(localized: "Server error \(code): \(body.prefix(200))")
        case let .invalidUploadOffset(offset, size):
            String(localized: "Upload offset \(offset) is outside the \(size)-byte file.")
        case .sourceChangedDuringUpload:
            String(localized: "The audio file changed while it was being uploaded.")
        case let .unreachable(error): String(localized: "Server unreachable: \(error.localizedDescription)")
        }
    }

    var httpStatus: Int? {
        guard case let .badStatus(code, _) = self else { return nil }
        return code
    }

    var technicalDescription: String {
        switch self {
        case let .badStatus(code, body): "Server error \(code): \(body)" // i18n-exempt
        default: localizedDescription
        }
    }
}

/// Thin async REST client for the pipeline server (spec §5.4).
final class APIClient: @unchecked Sendable {
    let config: ServerConfig
    private let session: URLSession

    init(config: ServerConfig, session: URLSession = .shared) {
        self.config = config
        self.session = session
    }

    func registerLiveActivity(recordingID: String, activityID: String, token: String) async throws -> Bool {
        struct Response: Decodable { let push_enabled: Bool }
        let response: Response = try await post(
            "/v1/recordings/\(recordingID)/live-activity",
            body: [
                "activity_id": activityID,
                "token": token,
                "environment": Bundle.main
                    .object(forInfoDictionaryKey: "APNSEnvironment") as? String ?? "sandbox",
            ]
        )
        return response.push_enabled
    }

    // MARK: - Recordings

    func createRecording(
        languageHint: String,
        outputLanguage: String,
        liveEngine: String,
        device: String,
        clientRecordingID: String? = nil,
        title: String? = nil,
        recordedAt: String? = nil
    ) async throws -> RecordingDTO {
        try await post(
            "/v1/recordings",
            body: [
                "language_hint": languageHint,
                "output_language": outputLanguage,
                "live_engine": liveEngine,
                "device": device,
                "client_recording_id": clientRecordingID,
                "title": title,
                "recorded_at": recordedAt,
            ]
        )
    }

    @discardableResult
    func finishRecording(id: String) async throws -> MetaDTO {
        try await post("/v1/recordings/\(id)/finish", body: [:])
    }

    func listRecordings() async throws -> [RecordingDTO] {
        let list: RecordingListDTO = try await get("/v1/recordings")
        return list.recordings
    }

    func speakers() async throws -> [SpeakerDTO] {
        let list: SpeakerListDTO = try await get("/v1/speakers")
        return list.speakers
    }

    func folders() async throws -> [FolderDTO] {
        let list: FolderListDTO = try await get("/v1/folders")
        return list.folders
    }

    @discardableResult
    func createFolder(name: String, icon: String? = nil) async throws -> FolderDTO {
        try await post("/v1/folders", body: ["name": name, "icon": icon])
    }

    func updateFolder(id: String, name: String? = nil, icon: String? = nil) async throws {
        var request = URLRequest(url: config.httpURL(path: "/v1/folders/\(id)"))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: String] = [:]
        if let name {
            body["name"] = name
        }
        if let icon {
            body["icon"] = icon
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        _ = try await data(for: request)
    }

    func deleteFolder(id: String) async throws {
        var request = URLRequest(url: config.httpURL(path: "/v1/folders/\(id)"))
        request.httpMethod = "DELETE"
        _ = try await data(for: request)
    }

    func updateSpeaker(id: String, name: String? = nil, color: String? = nil) async throws {
        var request = URLRequest(url: config.httpURL(path: "/v1/speakers/\(id)"))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: String] = [:]
        if let name {
            body["name"] = name
        }
        if let color {
            body["color"] = color
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        _ = try await data(for: request)
    }

    @discardableResult
    func addHighlight(
        id: String,
        t: Double,
        clientHighlightID: String? = nil
    ) async throws -> HighlightDTO {
        var request = URLRequest(url: config.httpURL(path: "/v1/recordings/\(id)/highlights"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["t": t]
        if let clientHighlightID {
            body["client_highlight_id"] = clientHighlightID
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let payload = try await data(for: request)
        return try JSONDecoder().decode(HighlightDTO.self, from: payload)
    }

    func deleteHighlight(id: String, highlightID: String) async throws {
        var request = URLRequest(
            url: config.httpURL(path: "/v1/recordings/\(id)/highlights/\(highlightID)")
        )
        request.httpMethod = "DELETE"
        _ = try await data(for: request)
    }

    func deleteHighlight(id: String, clientHighlightID: String) async throws {
        var request = URLRequest(
            url: config.httpURL(path: "/v1/recordings/\(id)/highlights/\(clientHighlightID)")
        )
        request.httpMethod = "DELETE"
        _ = try await data(for: request)
    }

    func updateHighlight(
        id: String,
        clientHighlightID: String,
        expectedTimeMilliseconds: Int64,
        timeMilliseconds: Int64
    ) async throws -> HighlightDTO {
        var request = URLRequest(
            url: config.httpURL(path: "/v1/recordings/\(id)/highlights/\(clientHighlightID)")
        )
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "expected_t": Double(expectedTimeMilliseconds) / 1000,
            "t": Double(timeMilliseconds) / 1000,
        ])
        let payload = try await data(for: request)
        return try JSONDecoder().decode(HighlightDTO.self, from: payload)
    }

    func recording(id: String) async throws -> RecordingDTO {
        try await get("/v1/recordings/\(id)")
    }

    func timeline(id: String) async throws -> TimelineDTO {
        try await get("/v1/recordings/\(id)/timeline")
    }

    func deleteRecording(id: String) async throws {
        var request = URLRequest(url: config.httpURL(path: "/v1/recordings/\(id)"))
        request.httpMethod = "DELETE"
        _ = try await data(for: request)
    }

    func search(query: String) async throws -> [SearchGroupDTO] {
        var components = URLComponents(
            url: config.httpURL(path: "/v1/search"), resolvingAgainstBaseURL: false
        )!
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        let payload = try await data(for: URLRequest(url: components.url!))
        return try JSONDecoder().decode(SearchResultsDTO.self, from: payload).results
    }

    /// A fresh title suggestion from the full summary (not persisted).
    func generateTitle(id: String) async throws -> String {
        var request = URLRequest(url: config.httpURL(path: "/v1/recordings/\(id)/title/generate"))
        request.httpMethod = "POST"
        let payload = try await data(for: request)
        struct Suggestion: Codable { let title: String }
        return try JSONDecoder().decode(Suggestion.self, from: payload).title
    }

    func retryProcessing(id: String) async throws {
        var request = URLRequest(url: config.httpURL(path: "/v1/recordings/\(id)/retry"))
        request.httpMethod = "POST"
        _ = try await data(for: request)
    }

    /// Rebuild chapters/topics/tree (and title) from the corrected transcript;
    /// treeOnly re-derives just the conversation tree from existing chapters;
    /// outputLanguage persists a new generated-content language first.
    func regenerate(id: String, treeOnly: Bool = false, outputLanguage: String? = nil) async throws {
        var request = URLRequest(url: config.httpURL(path: "/v1/recordings/\(id)/regenerate"))
        request.httpMethod = "POST"
        var body: [String: Any] = [:]
        if treeOnly {
            body["tree_only"] = true
        }
        if let outputLanguage {
            body["output_language"] = outputLanguage
        }
        if !body.isEmpty {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        _ = try await data(for: request)
    }

    /// Stop an in-flight regeneration; stages that had not finished keep
    /// their previous content.
    func cancelRegeneration(id: String) async throws {
        var request = URLRequest(
            url: config.httpURL(path: "/v1/recordings/\(id)/regenerate/cancel")
        )
        request.httpMethod = "POST"
        _ = try await data(for: request)
    }

    func postEdit(id: String, edit: EditDTO) async throws {
        var request = URLRequest(url: config.httpURL(path: "/v1/recordings/\(id)/edits"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(edit)
        _ = try await data(for: request)
    }

    /// Upload an audio file chunk; returns total bytes the server now has.
    /// The progress handler runs only after the Mac accepts an individual chunk.
    func uploadAudio(
        id: String,
        fileURL: URL,
        offset: Int,
        complete: Bool,
        progress: @escaping @MainActor @Sendable (_ confirmedBytes: Int, _ totalBytes: Int) throws
            -> Void = { _, _ in }
    ) async throws -> Int {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        guard offset >= 0, UInt64(offset) <= fileSize else {
            throw APIError.invalidUploadOffset(offset, fileSize)
        }
        try handle.seek(toOffset: UInt64(offset))
        struct Received: Codable { let received: Int }

        let contentType = fileURL.pathExtension.lowercased() == "ogg" ? "audio/ogg" : "audio/mp4"
        let maximumChunkSize = 4 * 1024 * 1024
        var requestOffset = offset
        var serverTotal = offset

        repeat {
            let remaining = fileSize > UInt64(requestOffset)
                ? fileSize - UInt64(requestOffset)
                : 0
            let readCount = min(maximumChunkSize, Int(remaining))
            let chunk = readCount > 0
                ? try handle.read(upToCount: readCount) ?? Data()
                : Data()
            guard remaining == 0 || !chunk.isEmpty else {
                throw APIError.sourceChangedDuringUpload
            }
            let nextOffset = requestOffset + chunk.count

            var request = URLRequest(url: config.httpURL(path: "/v1/recordings/\(id)/audio")
                .appending(queryItems: [
                    URLQueryItem(name: "offset", value: String(requestOffset)),
                ]))
            request.httpMethod = "PUT"
            request.httpBody = chunk
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            if complete, UInt64(nextOffset) >= fileSize {
                request.setValue("true", forHTTPHeaderField: "X-Upload-Complete")
                if contentType == "audio/ogg" {
                    request.timeoutInterval = 30 * 60
                }
            }
            let payload = try await data(for: request)
            serverTotal = try JSONDecoder().decode(Received.self, from: payload).received
            try await progress(serverTotal, Int(fileSize))
            requestOffset = nextOffset
        } while UInt64(requestOffset) < fileSize

        return serverTotal
    }

    /// Upload live transcript lines recorded while offline (jsonl body).
    func uploadLiveTranscript(id: String, segments: [LiveSegmentDTO]) async throws {
        let encoder = JSONEncoder()
        let lines = try segments.map { try String(decoding: encoder.encode($0), as: UTF8.self) }
        var request = URLRequest(url: config.httpURL(path: "/v1/recordings/\(id)/live"))
        request.httpMethod = "POST"
        request.httpBody = Data(lines.joined(separator: "\n").utf8)
        _ = try await data(for: request)
    }

    // MARK: - Account

    func me() async throws -> MeDTO {
        try await get("/v1/me")
    }

    func updateMe(displayName: String) async throws {
        var request = URLRequest(url: config.httpURL(path: "/v1/me"))
        request.httpMethod = "PATCH"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["display_name": displayName])
        _ = try await data(for: request)
    }

    // MARK: - Config / engines / health

    func engines() async throws -> EnginesDTO {
        try await get("/v1/engines")
    }

    func getConfig() async throws -> PipelineConfigDTO {
        try await get("/v1/config")
    }

    func putConfig(_ config: PipelineConfigDTO) async throws {
        var request = URLRequest(url: self.config.httpURL(path: "/v1/config"))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(config)
        _ = try await data(for: request)
    }

    func health() async -> Bool {
        await health(at: config.baseURL)
    }

    /// Probe a specific server candidate (used for primary/fallback selection).
    func health(at serverURL: URL) async -> Bool {
        var components = URLComponents(url: serverURL, resolvingAgainstBaseURL: false)!
        components.path = "/v1/health"
        guard let url = components.url else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 3
        guard let payload = try? await data(for: request) else { return false }
        struct Health: Codable { let ok: Bool }
        return (try? JSONDecoder().decode(Health.self, from: payload))?.ok ?? false
    }

    /// Stream a server file to disk, reporting progress 0…1 (1.0 on finish).
    func downloadFile(
        path: String, to destination: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        var request = URLRequest(url: config.httpURL(path: path))
        request.authorize()
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            throw APIError.unreachable(error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw APIError.badStatus(0, "no http response") // i18n-exempt
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            throw APIError.badStatus(http.statusCode, "download failed") // i18n-exempt
        }

        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        let expected = response.expectedContentLength
        var buffer = Data()
        buffer.reserveCapacity(128 * 1024)
        var written: Int64 = 0
        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 128 * 1024 {
                try handle.write(contentsOf: buffer)
                written += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                if expected > 0 {
                    progress(min(1, Double(written) / Double(expected)))
                }
            }
        }
        try handle.write(contentsOf: buffer)
        progress(1)
    }

    // MARK: - Internals

    private func get<T: Decodable>(_ path: String) async throws -> T {
        let payload = try await data(for: URLRequest(url: config.httpURL(path: path)))
        return try JSONDecoder().decode(T.self, from: payload)
    }

    private func post<T: Decodable>(_ path: String, body: [String: String?]) async throws -> T {
        var request = URLRequest(url: config.httpURL(path: path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body.compactMapValues { $0 })
        let payload = try await data(for: request)
        return try JSONDecoder().decode(T.self, from: payload)
    }

    private func data(for request: URLRequest) async throws -> Data {
        var request = request
        request.authorize()
        let (payload, response): (Data, URLResponse)
        do {
            (payload, response) = try await session.data(for: request)
        } catch {
            throw APIError.unreachable(error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw APIError.badStatus(0, "no http response") // i18n-exempt
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            throw APIError.badStatus(http.statusCode, String(decoding: payload, as: UTF8.self))
        }
        return payload
    }
}
