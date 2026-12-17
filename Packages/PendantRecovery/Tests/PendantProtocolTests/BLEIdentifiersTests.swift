import XCTest
@testable import PendantProtocol

final class BLEIdentifiersTests: XCTestCase {
    func testLimitlessUUIDsArePinned() {
        XCTAssertEqual(PendantUUIDs.service.lowercased(), "632de001-604c-446b-a80f-7963e950f3fb")
        XCTAssertEqual(PendantUUIDs.tx.lowercased(), "632de002-604c-446b-a80f-7963e950f3fb")
        XCTAssertEqual(PendantUUIDs.rx.lowercased(), "632de003-604c-446b-a80f-7963e950f3fb")
    }
}
