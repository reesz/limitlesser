@testable import Limitlesser
import XCTest

final class PendantHighlightAPITests: XCTestCase {
    func testLegacyHighlightDecodesWithoutClientID() throws {
        let highlight = try JSONDecoder().decode(
            HighlightDTO.self,
            from: Data(#"{"id":"hl-legacy","t":12.5}"#.utf8)
        )

        XCTAssertEqual(highlight.id, "hl-legacy")
        XCTAssertEqual(highlight.t, 12.5)
        XCTAssertNil(highlight.clientHighlightID)
    }

    func testImportedHighlightCreateSendsClientIDAndDecodesResponse() async throws {
        let clientID = "ph-" + String(repeating: "a", count: 64)
        let recorder = HighlightRequestRecorder(response: Data(
            #"{"id":"hl-server","t":1.235,"client_highlight_id":"\#(clientID)"}"#.utf8
        ))

        let highlight = try await makeClient(recorder: recorder).addHighlight(
            id: "recording-a",
            t: 1.235,
            clientHighlightID: clientID
        )

        XCTAssertEqual(highlight.clientHighlightID, clientID)
        let request = try XCTUnwrap(recorder.request)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/v1/recordings/recording-a/highlights")
        XCTAssertEqual(try jsonBody(request)["t"] as? Double, 1.235)
        XCTAssertEqual(try jsonBody(request)["client_highlight_id"] as? String, clientID)
    }

    func testManualHighlightCreateKeepsLegacyPayload() async throws {
        let recorder = HighlightRequestRecorder(response: Data(#"{"id":"hl-manual","t":4.5}"#.utf8))

        _ = try await makeClient(recorder: recorder).addHighlight(id: "recording-a", t: 4.5)

        let body = try jsonBody(XCTUnwrap(recorder.request))
        XCTAssertEqual(body["t"] as? Double, 4.5)
        XCTAssertNil(body["client_highlight_id"])
    }

    func testClientIDDeleteUsesStableIdentifier() async throws {
        let clientID = "ph-" + String(repeating: "b", count: 64)
        let recorder = HighlightRequestRecorder(response: Data(#"{"deleted":"ok"}"#.utf8))

        try await makeClient(recorder: recorder).deleteHighlight(
            id: "recording-b",
            clientHighlightID: clientID
        )

        let request = try XCTUnwrap(recorder.request)
        XCTAssertEqual(request.httpMethod, "DELETE")
        XCTAssertEqual(
            request.url?.path,
            "/v1/recordings/recording-b/highlights/\(clientID)"
        )
        XCTAssertNil(request.httpBody)
    }

    func testExpectedPriorUpdateConvertsIntegerMillisecondsToSeconds() async throws {
        let clientID = "ph-" + String(repeating: "c", count: 64)
        let recorder = HighlightRequestRecorder(response: Data(
            #"{"id":"hl-server","t":5.678,"client_highlight_id":"\#(clientID)"}"#.utf8
        ))

        let highlight = try await makeClient(recorder: recorder).updateHighlight(
            id: "recording-c",
            clientHighlightID: clientID,
            expectedTimeMilliseconds: 1234,
            timeMilliseconds: 5678
        )

        XCTAssertEqual(highlight.t, 5.678)
        let request = try XCTUnwrap(recorder.request)
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(
            request.url?.path,
            "/v1/recordings/recording-c/highlights/\(clientID)"
        )
        let body = try jsonBody(request)
        XCTAssertEqual(body["expected_t"] as? Double, 1.234)
        XCTAssertEqual(body["t"] as? Double, 5.678)
    }

    private func makeClient(recorder: HighlightRequestRecorder) -> APIClient {
        let suiteName = "pendant-highlight-api-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HighlightURLProtocol.self]
        HighlightURLProtocol.handler = { request in recorder.respond(to: request) }
        return APIClient(
            config: ServerConfig(defaults: defaults),
            session: URLSession(configuration: configuration)
        )
    }

    private func jsonBody(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(
            JSONSerialization.jsonObject(with: requestBody(request)) as? [String: Any]
        )
    }

    private func requestBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            return Data()
        }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            body.append(buffer, count: count)
        }
        return body
    }
}

private final class HighlightURLProtocol: URLProtocol {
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
            url: url,
            statusCode: status,
            httpVersion: nil,
            headerFields: ["Content-Length": String(data.count)]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class HighlightRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let response: Data
    private var capturedRequest: URLRequest?

    init(response: Data) {
        self.response = response
    }

    func respond(to request: URLRequest) -> (Int, Data) {
        lock.lock()
        capturedRequest = request
        lock.unlock()
        return (200, response)
    }

    var request: URLRequest? {
        lock.lock()
        defer { lock.unlock() }
        return capturedRequest
    }
}
