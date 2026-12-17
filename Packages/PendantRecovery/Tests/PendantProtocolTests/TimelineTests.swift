import XCTest
@testable import PendantProtocol

final class TimelineTests: XCTestCase {
    func testRobustFitRejectsSingleOutlier() throws {
        let anchors = [
            ClockAnchor(deviceMilliseconds: 1_000, wallMilliseconds: 11_000, monotonicNanoseconds: 1),
            ClockAnchor(deviceMilliseconds: 2_000, wallMilliseconds: 12_001, monotonicNanoseconds: 2),
            ClockAnchor(deviceMilliseconds: 3_000, wallMilliseconds: 99_000, monotonicNanoseconds: 3),
            ClockAnchor(deviceMilliseconds: 4_000, wallMilliseconds: 14_003, monotonicNanoseconds: 4),
        ]

        let model = try ClockModel.fit(anchors)

        XCTAssertEqual(model.correctedWallMilliseconds(for: 5_000), 15_004, accuracy: 3)
    }

    func testRobustFitRejectsSingleEndpointOutlier() throws {
        let model = try ClockModel.fit([
            ClockAnchor(deviceMilliseconds: 0, wallMilliseconds: 10_000, monotonicNanoseconds: 1),
            ClockAnchor(deviceMilliseconds: 1_000, wallMilliseconds: 11_000, monotonicNanoseconds: 2),
            ClockAnchor(deviceMilliseconds: 2_000, wallMilliseconds: 12_000, monotonicNanoseconds: 3),
            ClockAnchor(deviceMilliseconds: 3_000, wallMilliseconds: 1_000_000, monotonicNanoseconds: 4),
        ])

        XCTAssertEqual(model.slope, 1, accuracy: 0.000_001)
        XCTAssertEqual(model.correctedWallMilliseconds(for: 4_000), 14_000, accuracy: 0.000_001)
    }

    func testRobustFitDoesNotOverflowAtInt64WallClockExtremes() throws {
        let model = try ClockModel.fit([
            ClockAnchor(deviceMilliseconds: 0, wallMilliseconds: .min, monotonicNanoseconds: 1),
            ClockAnchor(deviceMilliseconds: 1, wallMilliseconds: .max, monotonicNanoseconds: 2),
        ])

        XCTAssertEqual(model.slope, 18_446_744_073_709_551_616)
        XCTAssertEqual(model.intercept, -9_223_372_036_854_775_808)
    }

    func testRobustFitPreservesAdjacentInt64ExtremeDifferences() throws {
        let adjacentDeviceModel = try ClockModel.fit([
            ClockAnchor(deviceMilliseconds: .max - 1, wallMilliseconds: 10_000, monotonicNanoseconds: 1),
            ClockAnchor(deviceMilliseconds: .max, wallMilliseconds: 10_001, monotonicNanoseconds: 2),
        ])
        let adjacentWallModel = try ClockModel.fit([
            ClockAnchor(deviceMilliseconds: 0, wallMilliseconds: .max - 1, monotonicNanoseconds: 1),
            ClockAnchor(deviceMilliseconds: 1, wallMilliseconds: .max, monotonicNanoseconds: 2),
        ])

        XCTAssertEqual(adjacentDeviceModel.slope, 1)
        XCTAssertEqual(adjacentWallModel.slope, 1)
    }

    func testRobustFitHandlesSpanningInt64DeviceAndWallExtremes() throws {
        let model = try ClockModel.fit([
            ClockAnchor(deviceMilliseconds: .min, wallMilliseconds: .min, monotonicNanoseconds: 1),
            ClockAnchor(deviceMilliseconds: .max, wallMilliseconds: .max, monotonicNanoseconds: 2),
        ])

        XCTAssertEqual(model.slope, 1)
    }

    func testBackwardDeviceJumpStartsANewEpochAndRecordsRollback() {
        let first = ClockAnchor(
            deviceMilliseconds: 10_000,
            wallMilliseconds: 1_704_067_210_000,
            monotonicNanoseconds: 1
        )
        let rollback = ClockAnchor(
            deviceMilliseconds: 2_000,
            wallMilliseconds: 1_704_067_212_000,
            monotonicNanoseconds: 2
        )

        let timeline = Timeline(anchors: [first, rollback])

        XCTAssertEqual(timeline.epochs.map(\.anchors), [[first], [rollback]])
        XCTAssertEqual(timeline.discontinuities.map(\.kind), [.deviceRollback])
    }

    func testReconnectBoundaryStartsANewEpoch() {
        let first = ClockAnchor(
            deviceMilliseconds: 10_000,
            wallMilliseconds: 1_704_067_210_000,
            monotonicNanoseconds: 100
        )
        let afterReconnect = ClockAnchor(
            deviceMilliseconds: 11_000,
            wallMilliseconds: 1_704_067_211_000,
            monotonicNanoseconds: 200
        )

        let timeline = Timeline(
            anchors: [first, afterReconnect],
            reconnectBoundaries: [200]
        )

        XCTAssertEqual(timeline.epochs.map(\.anchors), [[first], [afterReconnect]])
        XCTAssertEqual(timeline.discontinuities.map(\.kind), [.reconnect])
    }

    func testPre2020WallClockEpochIsInvalidWithoutChangingRawAnchor() {
        let invalid = ClockAnchor(
            deviceMilliseconds: 10_000,
            wallMilliseconds: 1_577_836_799_999,
            monotonicNanoseconds: 100
        )
        let valid = ClockAnchor(
            deviceMilliseconds: 11_000,
            wallMilliseconds: 1_704_067_211_000,
            monotonicNanoseconds: 200
        )

        let timeline = Timeline(anchors: [invalid, valid])

        XCTAssertEqual(timeline.epochs.map(\.isValid), [false, true])
        XCTAssertEqual(timeline.epochs.map(\.anchors), [[invalid], [valid]])
        XCTAssertEqual(timeline.discontinuities.map(\.kind), [.invalidEpoch])
        XCTAssertEqual(timeline.epochs[0].anchors[0].wallMilliseconds, 1_577_836_799_999)
    }

    func test2020WallClockBoundaryIsValid() {
        let boundary = ClockAnchor(
            deviceMilliseconds: 10_000,
            wallMilliseconds: 1_577_836_800_000,
            monotonicNanoseconds: 1
        )

        let timeline = Timeline(anchors: [boundary])

        XCTAssertEqual(timeline.epochs.map(\.isValid), [true])
        XCTAssertEqual(timeline.discontinuities, [])
    }

    func testGapGreaterThan120SecondsRecordsDiscontinuityWithoutSplittingEpoch() {
        let first = ClockAnchor(
            deviceMilliseconds: 10_000,
            wallMilliseconds: 1_704_067_210_000,
            monotonicNanoseconds: 1_000
        )
        let later = ClockAnchor(
            deviceMilliseconds: 131_000,
            wallMilliseconds: 1_704_067_331_000,
            monotonicNanoseconds: 120_000_001_001
        )

        let timeline = Timeline(anchors: [first, later])

        XCTAssertEqual(timeline.epochs.map(\.anchors), [[first, later]])
        XCTAssertEqual(timeline.discontinuities.map(\.kind), [.longCaptureGap])
    }

    func testLongCaptureGapUsesStrict120SecondBoundary() {
        let first = ClockAnchor(
            deviceMilliseconds: 10_000,
            wallMilliseconds: 1_704_067_210_000,
            monotonicNanoseconds: 0
        )
        let exactly120Seconds = ClockAnchor(
            deviceMilliseconds: 130_000,
            wallMilliseconds: 1_704_067_330_000,
            monotonicNanoseconds: 120_000_000_000
        )
        let oneNanosecondOver = ClockAnchor(
            deviceMilliseconds: 130_000,
            wallMilliseconds: 1_704_067_330_000,
            monotonicNanoseconds: 120_000_000_001
        )

        XCTAssertEqual(Timeline(anchors: [first, exactly120Seconds]).discontinuities, [])
        XCTAssertEqual(
            Timeline(anchors: [first, oneNanosecondOver]).discontinuities.map(\.kind),
            [.longCaptureGap]
        )
    }
}
