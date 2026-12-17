import PendantProtocol
import XCTest

final class StoragePageRangeTests: XCTestCase {
    func testOwnedDeviceStatusesResolveExclusiveNextPageCursor() throws {
        let fixtures = [
            (oldest: 96576, newest: 98025, free: 93783, last: 98024, count: 1449),
            (oldest: 96576, newest: 98032, free: 93776, last: 98031, count: 1456),
            (oldest: 96576, newest: 98202, free: 93606, last: 98201, count: 1626),
        ]

        for fixture in fixtures {
            let range = try StoragePageRange(resolving: StorageState(
                oldestFlashPage: fixture.oldest,
                newestFlashPage: fixture.newest,
                currentStorageSession: 4670,
                freeCapturePages: fixture.free,
                totalCapturePages: 95232
            ))

            XCTAssertEqual(range.firstPage, fixture.oldest)
            XCTAssertEqual(range.lastPage, fixture.last)
            XCTAssertEqual(range.count, fixture.count)
            XCTAssertTrue(range.contains(fixture.last))
            XCTAssertFalse(range.contains(fixture.newest))
        }
    }

    func testEqualCursorWithNoUsedPagesResolvesEmpty() throws {
        let range = try StoragePageRange(resolving: StorageState(
            oldestFlashPage: 96576,
            newestFlashPage: 96576,
            currentStorageSession: 4670,
            freeCapturePages: 95232,
            totalCapturePages: 95232
        ))

        XCTAssertEqual(range.firstPage, 96576)
        XCTAssertNil(range.lastPage)
        XCTAssertEqual(range.count, 0)
        XCTAssertTrue(range.isEmpty)
        XCTAssertFalse(range.contains(96576))
    }

    func testOnePageExclusiveCursorResolvesActualPage() throws {
        let range = try StoragePageRange(resolving: StorageState(
            oldestFlashPage: 100,
            newestFlashPage: 101,
            currentStorageSession: 7,
            freeCapturePages: 9,
            totalCapturePages: 10
        ))

        XCTAssertEqual(range.lastPage, 100)
        XCTAssertEqual(range.count, 1)
        XCTAssertTrue(range.contains(100))
        XCTAssertFalse(range.contains(101))
    }

    func testUniquelyConsistentInclusiveEndpointRemainsSupported() throws {
        let range = try StoragePageRange(resolving: StorageState(
            oldestFlashPage: 100,
            newestFlashPage: 102,
            currentStorageSession: 7,
            freeCapturePages: 7,
            totalCapturePages: 10
        ))

        XCTAssertEqual(range.lastPage, 102)
        XCTAssertEqual(range.count, 3)
        XCTAssertTrue(range.contains(100))
        XCTAssertTrue(range.contains(102))
        XCTAssertFalse(range.contains(103))
    }

    func testInconsistentAccountingAndCursorShapesAreRejected() {
        let invalidStates = [
            StorageState(
                oldestFlashPage: 100,
                newestFlashPage: 103,
                currentStorageSession: 7,
                freeCapturePages: 8,
                totalCapturePages: 10
            ),
            StorageState(
                oldestFlashPage: 100,
                newestFlashPage: 101,
                currentStorageSession: 7,
                freeCapturePages: 10,
                totalCapturePages: 10
            ),
            StorageState(
                oldestFlashPage: 101,
                newestFlashPage: 100,
                currentStorageSession: 7,
                freeCapturePages: 9,
                totalCapturePages: 10
            ),
            StorageState(
                oldestFlashPage: 100,
                newestFlashPage: 100,
                currentStorageSession: 7,
                freeCapturePages: 0,
                totalCapturePages: Int.max
            ),
        ]

        for state in invalidStates {
            XCTAssertThrowsError(try StoragePageRange(resolving: state))
        }
    }

    func testNegativeFieldsAndFreePagesAboveTotalAreRejected() {
        let invalidStates = [
            StorageState(
                oldestFlashPage: -1,
                newestFlashPage: 0,
                currentStorageSession: 0,
                freeCapturePages: 0,
                totalCapturePages: 0
            ),
            StorageState(
                oldestFlashPage: 0,
                newestFlashPage: -1,
                currentStorageSession: 0,
                freeCapturePages: 0,
                totalCapturePages: 0
            ),
            StorageState(
                oldestFlashPage: 0,
                newestFlashPage: 0,
                currentStorageSession: -1,
                freeCapturePages: 0,
                totalCapturePages: 0
            ),
            StorageState(
                oldestFlashPage: 0,
                newestFlashPage: 0,
                currentStorageSession: 0,
                freeCapturePages: -1,
                totalCapturePages: 0
            ),
            StorageState(
                oldestFlashPage: 0,
                newestFlashPage: 0,
                currentStorageSession: 0,
                freeCapturePages: 0,
                totalCapturePages: -1
            ),
            StorageState(
                oldestFlashPage: 0,
                newestFlashPage: 0,
                currentStorageSession: 0,
                freeCapturePages: 2,
                totalCapturePages: 1
            ),
        ]

        for state in invalidStates {
            XCTAssertThrowsError(try StoragePageRange(resolving: state))
        }
    }

    func testExtremeRangesDoNotOverflow() throws {
        let inclusive = try StoragePageRange(resolving: StorageState(
            oldestFlashPage: Int.max,
            newestFlashPage: Int.max,
            currentStorageSession: Int.max,
            freeCapturePages: 0,
            totalCapturePages: 1
        ))
        XCTAssertEqual(inclusive.lastPage, Int.max)
        XCTAssertEqual(inclusive.count, 1)

        let largestRepresentableExclusive = try StoragePageRange(resolving: StorageState(
            oldestFlashPage: 0,
            newestFlashPage: Int.max,
            currentStorageSession: Int.max,
            freeCapturePages: 0,
            totalCapturePages: Int.max
        ))
        XCTAssertEqual(largestRepresentableExclusive.firstPage, 0)
        XCTAssertEqual(largestRepresentableExclusive.lastPage, Int.max - 1)
        XCTAssertEqual(largestRepresentableExclusive.count, Int.max)
        XCTAssertFalse(largestRepresentableExclusive.contains(Int.max))
    }
}
