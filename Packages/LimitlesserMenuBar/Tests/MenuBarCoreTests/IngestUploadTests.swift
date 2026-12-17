import XCTest

@testable import MenuBarCore

final class IngestUploadTests: XCTestCase {
    func testMultipartBodyCarriesFileOwnerAndLanguage() throws {
        let audio = Data([0x52, 0x49, 0x46, 0x46, 0x00, 0x01])
        let body = IngestUpload.multipartBody(
            fileName: "meeting.m4a", fileData: audio, userID: 2, languageHint: "en",
            boundary: "XBOUNDX")
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("--XBOUNDX\r\n"))
        XCTAssertTrue(text.contains("name=\"user_id\"\r\n\r\n2\r\n"))
        XCTAssertTrue(text.contains("name=\"language_hint\"\r\n\r\nen\r\n"))
        XCTAssertTrue(
            text.contains(
                "name=\"file\"; filename=\"meeting.m4a\"\r\nContent-Type: application/octet-stream"
            ))
        XCTAssertTrue(body.range(of: audio) != nil)
        XCTAssertTrue(text.hasSuffix("--XBOUNDX--\r\n"))
    }

    func testMultipartBodyWithoutOwnerOmitsUserID() {
        let body = IngestUpload.multipartBody(
            fileName: "a.wav", fileData: Data([1]), userID: nil, languageHint: "de",
            boundary: "B")
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("user_id"))
    }

    func testURLRequestShape() throws {
        let base = try XCTUnwrap(URL(string: "http://localhost:8420"))
        let req = IngestUpload.request(
            base: base, fileName: "a.wav", fileData: Data([1]), userID: 5, languageHint: "de",
            boundary: "B")
        XCTAssertEqual(req.url?.absoluteString, "http://localhost:8420/v1/ingest")
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(
            req.value(forHTTPHeaderField: "Content-Type"), "multipart/form-data; boundary=B")
        XCTAssertNotNil(req.httpBody)
    }
}
