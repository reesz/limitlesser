import XCTest

@testable import MenuBarCore

final class ServerEndpointsTests: XCTestCase {
    func testURLBuilding() throws {
        let base = try XCTUnwrap(URL(string: "http://localhost:8420"))
        XCTAssertEqual(
            ServerEndpoints.statsURL(base: base).absoluteString,
            "http://localhost:8420/debug/stats.json")
        XCTAssertEqual(
            ServerEndpoints.debugUIURL(base: base).absoluteString,
            "http://localhost:8420/debug")
        XCTAssertEqual(
            ServerEndpoints.eventsURL(base: base)?.absoluteString,
            "ws://localhost:8420/v1/events")
        XCTAssertEqual(
            ServerEndpoints.recordingsURL(base: base).absoluteString,
            "http://localhost:8420/debug/recordings.json")
        XCTAssertEqual(
            ServerEndpoints.usersURL(base: base).absoluteString,
            "http://localhost:8420/debug/users.json")
        XCTAssertEqual(
            ServerEndpoints.timelineURL(base: base, recordingID: "20260830-1-a").absoluteString,
            "http://localhost:8420/debug/recordings/20260830-1-a/timeline")
        XCTAssertEqual(
            ServerEndpoints.ingestURL(base: base).absoluteString,
            "http://localhost:8420/v1/ingest")
        XCTAssertEqual(
            ServerEndpoints.recordingOwnerURL(base: base, recordingID: "r-1").absoluteString,
            "http://localhost:8420/debug/recordings/r-1/owner")
        XCTAssertEqual(
            ServerEndpoints.deleteRecordingURL(base: base, recordingID: "r-1").absoluteString,
            "http://localhost:8420/v1/recordings/r-1")
        XCTAssertEqual(
            ServerEndpoints.renameUserURL(base: base, userID: 4).absoluteString,
            "http://localhost:8420/debug/users/4/rename")
        XCTAssertEqual(
            ServerEndpoints.deleteUserURL(base: base, userID: 4).absoluteString,
            "http://localhost:8420/debug/users/4/delete")
        XCTAssertEqual(
            ServerEndpoints.deleteEmptyUsersURL(base: base).absoluteString,
            "http://localhost:8420/debug/users/delete_empty")
    }

    func testEventsURLMapsHTTPSToWSS() throws {
        let base = try XCTUnwrap(URL(string: "https://example.local:9000"))
        XCTAssertEqual(
            ServerEndpoints.eventsURL(base: base)?.absoluteString,
            "wss://example.local:9000/v1/events")
    }
}
