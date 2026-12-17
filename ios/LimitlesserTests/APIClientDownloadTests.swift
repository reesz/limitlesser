@testable import Limitlesser
import XCTest

final class MockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?

    override static func canInit(with _: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func stopLoading() {}

    override func startLoading() {
        guard let handler = Self.handler, let url = request.url else { return }
        let (status, data) = handler(request)
        let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: nil,
            headerFields: ["Content-Length": String(data.count)]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class APIClientDownloadTests: XCTestCase {
    private func makeClient() -> APIClient {
        let suite = UserDefaults(suiteName: "download-tests")!
        suite.removePersistentDomain(forName: "download-tests")
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockURLProtocol.self]
        return APIClient(
            config: ServerConfig(defaults: suite),
            session: URLSession(configuration: sessionConfig)
        )
    }

    func testDownloadWritesFileAndFinishesProgress() async throws {
        let payload = Data((0 ..< 200_000).map { UInt8($0 % 256) })
        MockURLProtocol.handler = { _ in (200, payload) }
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("dl-test.bin")
        defer { try? FileManager.default.removeItem(at: destination) }

        let box = ProgressBox()
        try await makeClient().downloadFile(path: "/v1/recordings/x/audio", to: destination) {
            box.record($0)
        }
        XCTAssertEqual(try Data(contentsOf: destination), payload)
        XCTAssertEqual(box.last, 1.0)
    }

    func testDownloadThrowsOnBadStatus() async {
        MockURLProtocol.handler = { _ in (404, Data()) }
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("dl-test-404.bin")
        do {
            try await makeClient().downloadFile(path: "/v1/nope", to: destination) { _ in }
            XCTFail("expected badStatus")
        } catch let APIError.badStatus(code, _) {
            XCTAssertEqual(code, 404)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }
}

final class APIClientUploadTests: XCTestCase {
    private func makeClient(
        handler: @escaping (URLRequest) -> (Int, Data)
    ) -> APIClient {
        let suiteName = "upload-tests-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        suite.removePersistentDomain(forName: suiteName)
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = handler
        return APIClient(
            config: ServerConfig(defaults: suite),
            session: URLSession(configuration: sessionConfig)
        )
    }

    private func makeClient(recorder: UploadRequestRecorder) -> APIClient {
        makeClient { request in recorder.respond(to: request) }
    }

    func testOggUploadUsesBoundedSequentialRequestsAndCompletesOnlyTheLast() async throws {
        let chunkSize = 4 * 1024 * 1024
        var payload = Data(repeating: 0x11, count: 11)
        payload.append(Data(repeating: 0x5A, count: chunkSize + 41))
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("upload-\(UUID().uuidString).ogg")
        try payload.write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }

        let recorder = UploadRequestRecorder()
        let received = try await makeClient(recorder: recorder).uploadAudio(
            id: "recording", fileURL: source, offset: 11, complete: true
        )

        XCTAssertEqual(received, payload.count)
        let requests = recorder.requests
        XCTAssertEqual(requests.map(\.offset), [11, 11 + chunkSize])
        XCTAssertEqual(requests.map(\.body.count), [chunkSize, 41])
        XCTAssertEqual(requests.map(\.contentType), ["audio/ogg", "audio/ogg"])
        XCTAssertEqual(requests.map(\.uploadComplete), [nil, "true"])
        XCTAssertGreaterThanOrEqual(requests[1].timeoutInterval, 30 * 60)
        XCTAssertEqual(requests[0].body.first, 0x5A)
        XCTAssertEqual(requests[1].body, Data(repeating: 0x5A, count: 41))
    }

    func testM4AUploadKeepsMediaTypeAndRetriesFromTheCallersExactOffset() async throws {
        let payload = Data([0, 1, 2, 3, 4, 5, 6])
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("upload-\(UUID().uuidString).m4a")
        try payload.write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }

        let recorder = UploadRequestRecorder()
        let client = makeClient(recorder: recorder)
        let firstReceived = try await client.uploadAudio(
            id: "recording", fileURL: source, offset: 3, complete: true
        )
        let retriedReceived = try await client.uploadAudio(
            id: "recording", fileURL: source, offset: 3, complete: true
        )
        XCTAssertEqual(firstReceived, payload.count)
        XCTAssertEqual(retriedReceived, payload.count)

        let requests = recorder.requests
        XCTAssertEqual(requests.map(\.offset), [3, 3])
        XCTAssertEqual(requests.map(\.body), [Data([3, 4, 5, 6]), Data([3, 4, 5, 6])])
        XCTAssertEqual(requests.map(\.contentType), ["audio/mp4", "audio/mp4"])
        XCTAssertEqual(requests.map(\.uploadComplete), ["true", "true"])
    }

    func testUploadRejectsOffsetPastEndWithoutSendingARequest() async {
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("upload-\(UUID().uuidString).m4a")
        try? Data([0, 1, 2]).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let recorder = UploadRequestRecorder()

        do {
            _ = try await makeClient(recorder: recorder).uploadAudio(
                id: "recording", fileURL: source, offset: 4, complete: true
            )
            XCTFail("expected an invalid offset error")
        } catch {}

        XCTAssertEqual(recorder.requests.count, 0)
    }

    func testUploadStopsBeforeEmptyRequestWhenSourceShrinks() async {
        let chunkSize = 4 * 1024 * 1024
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("upload-\(UUID().uuidString).ogg")
        try? Data(repeating: 0x5A, count: chunkSize + 41).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let recorder = ShrinkingUploadRequestRecorder(source: source)

        do {
            _ = try await makeClient { request in recorder.respond(to: request) }.uploadAudio(
                id: "recording", fileURL: source, offset: 0, complete: true
            )
            XCTFail("expected a changed source error")
        } catch {}

        XCTAssertEqual(recorder.requestCount, 1)
    }
}

/// Thread-safe progress recorder (progress closure is @Sendable).
private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []

    func record(_ value: Double) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    var last: Double? {
        lock.lock()
        defer { lock.unlock() }
        return values.last
    }
}

private struct CapturedUploadRequest: Sendable {
    let offset: Int
    let body: Data
    let contentType: String?
    let uploadComplete: String?
    let timeoutInterval: TimeInterval
}

private final class UploadRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var captured: [CapturedUploadRequest] = []

    func respond(to request: URLRequest) -> (Int, Data) {
        let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
        let offset = Int(components?.queryItems?.first { $0.name == "offset" }?.value ?? "")!
        let body = uploadBody(of: request)
        let capturedRequest = CapturedUploadRequest(
            offset: offset,
            body: body,
            contentType: request.value(forHTTPHeaderField: "Content-Type"),
            uploadComplete: request.value(forHTTPHeaderField: "X-Upload-Complete"),
            timeoutInterval: request.timeoutInterval
        )
        lock.lock()
        captured.append(capturedRequest)
        lock.unlock()
        let response = Data("{\"received\":\(offset + body.count)}".utf8)
        return (200, response)
    }

    var requests: [CapturedUploadRequest] {
        lock.lock()
        defer { lock.unlock() }
        return captured
    }
}

private final class ShrinkingUploadRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let source: URL
    private var count = 0

    init(source: URL) {
        self.source = source
    }

    func respond(to request: URLRequest) -> (Int, Data) {
        let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
        let offset = Int(components?.queryItems?.first { $0.name == "offset" }?.value ?? "")!
        let body = uploadBody(of: request)
        lock.lock()
        count += 1
        let currentCount = count
        lock.unlock()
        if currentCount == 1, let handle = try? FileHandle(forWritingTo: source) {
            try? handle.truncate(atOffset: UInt64(offset + body.count))
            try? handle.close()
        }
        if body.isEmpty {
            return (500, Data("unexpected empty request".utf8))
        }
        return (200, Data("{\"received\":\(offset + body.count)}".utf8))
    }

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private func uploadBody(of request: URLRequest) -> Data {
    if let body = request.httpBody {
        return body
    }
    guard let stream = request.httpBodyStream else {
        return Data()
    }
    stream.open()
    defer { stream.close() }
    var body = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
        let count = stream.read(&buffer, maxLength: buffer.count)
        guard count > 0 else { break }
        body.append(buffer, count: count)
    }
    return body
}
