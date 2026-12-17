import XCTest

@testable import MenuBarCore

final class FormatTests: XCTestCase {
    func testRecordingDateParsesNaiveServerTimestampAsLocalTime() {
        // The server stores datetime.now().isoformat() — naive local time,
        // no zone suffix. It must NOT be shifted as if it were UTC.
        let berlin = TimeZone(identifier: "Europe/Berlin")!
        let text = Format.recordingDate(
            "2026-08-29T22:45:58", timeZone: berlin, locale: Locale(identifier: "de_DE"))
        XCTAssertTrue(text.contains("29"), text)
        XCTAssertTrue(text.contains("22:45"), text)
    }

    func testRecordingDateFallsBackToRawPrefix() {
        XCTAssertEqual(Format.recordingDate("garbage", locale: Locale(identifier: "en_US")), "garbage")
    }

    func testDurationSplitsHoursLikeTheApp() {
        XCTAssertEqual(Format.duration(65), "1:05")
        XCTAssertEqual(Format.duration(137 * 60 + 10), "2:17:10")
        XCTAssertEqual(Format.duration(nil), "—")
        XCTAssertEqual(Format.duration(-3), "—")
    }
}
