import XCTest

@testable import MenuBarCore

final class IngestActivityTests: XCTestCase {
    private func job(_ id: Int, _ rec: String, _ stage: String) -> ServerStats.Job {
        let json = """
            {"id": \(id), "recording_id": "\(rec)", "recording_title": "t", "stage": "\(stage)", "started_at": null}
            """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try! decoder.decode(ServerStats.Job.self, from: Data(json.utf8))
    }

    private func jobs(running: [ServerStats.Job], queued: [ServerStats.Job]) -> ServerStats.Jobs {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try! encoder.encode(["running": running, "queued": queued])
        var dict = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        dict["blocked"] = 0
        dict["failed"] = 0
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try! decoder.decode(
            ServerStats.Jobs.self, from: JSONSerialization.data(withJSONObject: dict))
    }

    private func group(_ id: String, status: String) -> RecordingGroup {
        RecordingGroup(
            id: "u", label: "U",
            recordings: [
                RecordingSummary(
                    id: id, title: "t", createdAt: "2026-08-31T10:00:00", status: status,
                    durationS: nil, userId: 1, userName: nil)
            ])
    }

    func testRunningStageWinsAndCountsQueued() {
        let all = jobs(
            running: [job(1, "rec-1", "transcode")],
            queued: [job(2, "rec-1", "polish"), job(3, "rec-1", "summarize"), job(4, "other", "x")])
        XCTAssertEqual(
            IngestActivity.summary(recordingID: "rec-1", jobs: all, recordings: []),
            "transcode running · 2 queued")
    }

    func testQueuedOnly() {
        let all = jobs(running: [], queued: [job(2, "rec-1", "polish")])
        XCTAssertEqual(
            IngestActivity.summary(recordingID: "rec-1", jobs: all, recordings: []),
            "1 job queued")
    }

    func testFallsBackToRecordingStatus() {
        let none = jobs(running: [], queued: [])
        XCTAssertEqual(
            IngestActivity.summary(
                recordingID: "rec-1", jobs: none, recordings: [group("rec-1", status: "ready")]),
            "done")
        XCTAssertEqual(
            IngestActivity.summary(
                recordingID: "rec-1", jobs: none, recordings: [group("rec-1", status: "error")]),
            "failed")
        XCTAssertEqual(
            IngestActivity.summary(recordingID: "rec-1", jobs: nil, recordings: []),
            "queued")
    }
}
