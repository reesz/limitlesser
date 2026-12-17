import XCTest

@testable import MenuBarCore

final class ServerStatsTests: XCTestCase {
    func testDecodesServerPayload() throws {
        let json = """
            {
              "users": 33,
              "recordings": 5,
              "jobs": {
                "running": [
                  {"id": 7, "recording_id": "20260812-100000-aaaaaa", "recording_title": "Morning sync", "stage": "tree_final", "started_at": "2026-08-12T10:00:05"}
                ],
                "queued": [
                  {"id": 8, "recording_id": "20260812-100000-aaaaaa", "recording_title": "Morning sync", "stage": "summarize", "started_at": null}
                ],
                "blocked": 0,
                "failed": 1
              }
            }
            """
        let stats = try ServerStats.decode(Data(json.utf8))
        XCTAssertEqual(stats.users, 33)
        XCTAssertEqual(stats.recordings, 5)
        XCTAssertEqual(stats.jobs.running.count, 1)
        XCTAssertEqual(stats.jobs.running[0].id, 7)
        XCTAssertEqual(stats.jobs.running[0].recordingTitle, "Morning sync")
        XCTAssertEqual(stats.jobs.running[0].stage, "tree_final")
        XCTAssertEqual(stats.jobs.running[0].startedAt, "2026-08-12T10:00:05")
        XCTAssertEqual(stats.jobs.queued[0].stage, "summarize")
        XCTAssertNil(stats.jobs.queued[0].startedAt)
        XCTAssertEqual(stats.jobs.blocked, 0)
        XCTAssertEqual(stats.jobs.failed, 1)
    }
}
