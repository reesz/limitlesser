@testable import Limitlesser
import XCTest

@MainActor
final class PlaybackControllerTests: XCTestCase {
    func testStopResetsSynchronously() throws {
        let controller = PlaybackController()
        try controller.configure(url: XCTUnwrap(URL(string: "http://example.local/audio")), durationHint: 120)
        XCTAssertEqual(controller.duration, 120)

        controller.previewTime = 42
        controller.stop()
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(controller.currentTime, 0)
        XCTAssertNil(controller.previewTime)
    }

    func testHighlightTimePrecedence() throws {
        let controller = PlaybackController()
        try controller.configure(url: XCTUnwrap(URL(string: "http://example.local/audio")), durationHint: 100)

        // idle without scrubbing: nothing highlighted
        XCTAssertNil(controller.highlightTime)

        // scrubbing wins even while idle
        controller.previewTime = 33
        XCTAssertEqual(controller.highlightTime, 33)

        controller.previewTime = nil
        XCTAssertNil(controller.highlightTime)
    }

    func testSeekClampsToValidRange() throws {
        let controller = PlaybackController()
        try controller.configure(url: XCTUnwrap(URL(string: "http://example.local/audio")), durationHint: 60)
        controller.seek(to: -5)
        XCTAssertEqual(controller.currentTime, 0)
        controller.seek(to: 900)
        XCTAssertEqual(controller.currentTime, 60)
    }

    func testPlayAfterPlaybackPositionReachedDurationRestartsFromBeginning() throws {
        let controller = PlaybackController()
        try controller.configure(
            url: XCTUnwrap(URL(string: "file:///nonexistent-test-audio.m4a")),
            durationHint: 60
        )

        controller.playPause()
        controller.seek(to: 60)
        controller.playPause()
        XCTAssertEqual(controller.state, .paused)

        controller.playPause()

        XCTAssertEqual(controller.state, .playing)
        XCTAssertEqual(controller.currentTime, 0)
    }
}
