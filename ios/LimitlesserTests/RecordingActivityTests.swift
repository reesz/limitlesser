@testable import Limitlesser
import XCTest

final class RecordingActivityTests: XCTestCase {
    func testOldRecordingStateStillDecodes() throws {
        let data = Data(#"{"title":"Example","chapterCount":2}"#.utf8)
        let state = try JSONDecoder().decode(RecordingActivityAttributes.ContentState.self, from: data)
        XCTAssertFalse(state.isProcessing)
        XCTAssertEqual(state.chapterCount, 2)
    }

    func testPushStatePreservesParallelStagesAndProgress() throws {
        let data = Data(
            #"{"title":"Example","chapterCount":1,"phase":"processing","durationSeconds":123,"stages":[{"id":"transcode","state":"done"},{"id":"final_asr","state":"running","estimatedSeconds":63},{"id":"diarize","state":"blocked"}]}"#
                .utf8
        )
        let state = try JSONDecoder().decode(RecordingActivityAttributes.ContentState.self, from: data)
        XCTAssertTrue(state.isProcessing)
        XCTAssertEqual(state.completedSteps, 1)
        XCTAssertEqual(state.progress, 1.0 / 3.0, accuracy: 0.001)
        XCTAssertEqual(state.durationText, "2:03")
        XCTAssertEqual(state.stages?.count, 3)
        XCTAssertFalse(state.isTerminal)
        XCTAssertEqual(state.stages?[1].estimatedSeconds, 63)
        XCTAssertNotNil(state.stages?[1].estimateText)
        XCTAssertNil(state.stages?[0].estimateText)
    }

    func testInvalidEstimatesDoNotBecomeVisibleDurations() {
        for estimate in [Double.nan, .infinity, -1, 0] {
            let stage = RecordingActivityAttributes.ProcessingStage(
                id: "final_asr", state: "running", estimatedSeconds: estimate
            )
            XCTAssertNil(stage.estimateText)
        }
    }

    func testPreparationQueuedAndFinalizingHaveDistinctMessages() {
        var state = RecordingActivityAttributes.ContentState(title: "", phase: "processing")
        XCTAssertEqual(state.statusText, String(localized: "Preparing recording"))
        state.stages = [.init(id: "transcode", state: "pending")]
        XCTAssertEqual(state.statusText, String(localized: "Queued for processing"))
        state.stages = [.init(id: "transcode", state: "done")]
        XCTAssertEqual(state.statusText, String(localized: "Finalizing recording"))
        state.stages = [.init(id: "transcode", state: "blocked")]
        XCTAssertEqual(state.statusText, String(localized: "Processing blocked"))
        state.stages = [.init(id: "transcode", state: "failed")]
        XCTAssertEqual(state.statusText, String(localized: "Processing failed"))
    }

    func testNoStepsDoesNotMeanComplete() {
        let state = RecordingActivityAttributes.ContentState(title: "", phase: "processing")
        XCTAssertEqual(state.progress, 0)
        XCTAssertFalse(state.isTerminal)
    }
}

@MainActor
final class ActivityUpdateQueueTests: XCTestCase {
    func testRotationWaitsForOldRequestAndCoalescesToNewestToken() async {
        let queue = ActivityUpdateQueue()
        var calls: [String] = []
        var release: CheckedContinuation<Void, Never>?
        let first = Task {
            await queue.submit(id: "activity") {
                calls.append("old")
                await withCheckedContinuation { release = $0 }
            }
        }
        while release == nil {
            await Task.yield()
        }
        await queue.submit(id: "activity") { calls.append("intermediate") }
        await queue.submit(id: "activity") { calls.append("newest") }
        XCTAssertEqual(calls, ["old"])
        release?.resume()
        await first.value
        XCTAssertEqual(calls, ["old", "newest"])
    }

    func testSeparateRecordingsDoNotBlockEachOther() async {
        let queue = ActivityUpdateQueue()
        var release: CheckedContinuation<Void, Never>?
        var secondSent = false
        let first = Task {
            await queue.submit(id: "first") {
                await withCheckedContinuation { release = $0 }
            }
        }
        while release == nil {
            await Task.yield()
        }
        await queue.submit(id: "second") { secondSent = true }
        XCTAssertTrue(secondSent)
        release?.resume()
        await first.value
    }
}
