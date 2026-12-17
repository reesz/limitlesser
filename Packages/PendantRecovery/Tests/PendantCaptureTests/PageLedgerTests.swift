import Foundation
import XCTest
@testable import PendantCapture

final class PageLedgerTests: XCTestCase {
    func testOnlyDurableContiguousPagesBecomeEligible() throws {
        var ledger = PageLedger(expectedStartIndex: 100)
        try ledger.record(.fixture(index: 100, digestByte: 0xAA, durable: true))
        try ledger.record(.fixture(index: 102, digestByte: 0xCC, durable: true))

        XCTAssertEqual(ledger.durableContiguousWatermark, 100)
        XCTAssertEqual(
            ledger.decision(mode: .safeAutomatic, manualThrough: nil),
            .eligible(upToIndex: 100)
        )

        try ledger.record(.fixture(index: 101, digestByte: 0xBB, durable: false))
        XCTAssertEqual(ledger.durableContiguousWatermark, 100)
        XCTAssertEqual(
            ledger.decision(mode: .safeAutomatic, manualThrough: nil),
            .eligible(upToIndex: 100)
        )

        try ledger.markDurable(PageKey(session: 7, index: 101))
        XCTAssertEqual(ledger.durableContiguousWatermark, 102)
        XCTAssertEqual(
            ledger.decision(mode: .safeAutomatic, manualThrough: nil),
            .eligible(upToIndex: 102)
        )
    }

    func testIntMaximumPageCanBecomeEligibleAndAcknowledgedWithoutOverflow() throws {
        var ledger = PageLedger(expectedStartIndex: Int.max)
        try ledger.record(.fixture(index: Int.max, digestByte: 0xAA, durable: true))

        XCTAssertEqual(ledger.durableContiguousWatermark, Int.max)
        XCTAssertEqual(
            ledger.decision(mode: .safeAutomatic, manualThrough: nil),
            .eligible(upToIndex: Int.max)
        )

        try ledger.markAcknowledged(upToIndex: Int.max)
        XCTAssertEqual(ledger.acknowledgedThrough, Int.max)
        XCTAssertNone(ledger.decision(mode: .safeAutomatic, manualThrough: nil))
    }

    func testUnknownExpectedStartNeverCalculatesAWatermark() throws {
        var ledger = PageLedger(expectedStartIndex: nil)
        try ledger.record(.fixture(index: 100, digestByte: 0xAA, durable: true))

        XCTAssertNil(ledger.durableContiguousWatermark)
        XCTAssertNone(ledger.decision(mode: .safeAutomatic, manualThrough: nil))
        XCTAssertThrowsError(try ledger.markAcknowledged(upToIndex: 100)) {
            XCTAssertEqual(
                $0 as? PageLedgerError,
                .acknowledgementExceedsDurableWatermark(requested: 100, durableThrough: nil)
            )
        }
    }

    func testDisabledAndManualModesRemainConservative() throws {
        var ledger = PageLedger(expectedStartIndex: 100)
        try ledger.record(.fixture(index: 100, digestByte: 0xAA, durable: true))
        try ledger.record(.fixture(index: 101, digestByte: 0xBB, durable: true))
        try ledger.record(.fixture(index: 102, digestByte: 0xCC, durable: true))

        XCTAssertNone(ledger.decision(mode: .disabled, manualThrough: 102))
        XCTAssertNone(ledger.decision(mode: .manual, manualThrough: nil))
        XCTAssertNone(ledger.decision(mode: .manual, manualThrough: 99))
        XCTAssertEqual(
            ledger.decision(mode: .manual, manualThrough: 101),
            .eligible(upToIndex: 101)
        )
        XCTAssertEqual(
            ledger.decision(mode: .manual, manualThrough: 9_999),
            .eligible(upToIndex: 102)
        )
    }

    func testMatchingDuplicateIsIdempotentAndCanOnlyUpgradeDurability() throws {
        var ledger = PageLedger(expectedStartIndex: 100)
        try ledger.record(.fixture(index: 100, digestByte: 0xAA, durable: false))
        try ledger.record(.fixture(index: 100, digestByte: 0xAA, durable: false))

        XCTAssertNil(ledger.durableContiguousWatermark)

        try ledger.record(.fixture(index: 100, digestByte: 0xAA, durable: true))
        try ledger.record(.fixture(index: 100, digestByte: 0xAA, durable: false))

        XCTAssertEqual(ledger.durableContiguousWatermark, 100)
        XCTAssertEqual(
            ledger.recordedTransitions,
            [
                .pageCommit(.fixture(index: 100, digestByte: 0xAA, durable: false)),
                .pageCommit(.fixture(index: 100, digestByte: 0xAA, durable: true)),
            ]
        )
    }

    func testAnyDigestConflictHaltsAcknowledgement() throws {
        let conflicts: [(PageCommit, PageCommit)] = [
            (
                .fixture(index: 100, rawDigestByte: 0x10, pageDigestByte: 0x20, frameDigestBytes: [0x30]),
                .fixture(index: 100, rawDigestByte: 0x11, pageDigestByte: 0x20, frameDigestBytes: [0x30])
            ),
            (
                .fixture(index: 100, rawDigestByte: 0x10, pageDigestByte: 0x20, frameDigestBytes: [0x30]),
                .fixture(index: 100, rawDigestByte: 0x10, pageDigestByte: 0x21, frameDigestBytes: [0x30])
            ),
            (
                .fixture(index: 100, rawDigestByte: 0x10, pageDigestByte: 0x20, frameDigestBytes: [0x30]),
                .fixture(index: 100, rawDigestByte: 0x10, pageDigestByte: 0x20, frameDigestBytes: [0x31])
            ),
        ]

        for (original, conflicting) in conflicts {
            var ledger = PageLedger(expectedStartIndex: 100)
            try ledger.record(original)

            XCTAssertThrowsError(try ledger.record(conflicting)) {
                XCTAssertEqual($0 as? PageLedgerError, .conflictingDuplicate)
            }
            XCTAssertNone(ledger.decision(mode: .safeAutomatic, manualThrough: nil))
            XCTAssertThrowsError(try ledger.markAcknowledged(upToIndex: 100)) {
                XCTAssertEqual($0 as? PageLedgerError, .conflictingDuplicate)
            }
        }
    }

    func testFrameDigestOrderIsPartOfDuplicateIdentity() throws {
        var ledger = PageLedger(expectedStartIndex: 100)
        try ledger.record(
            .fixture(
                index: 100,
                rawDigestByte: 0x10,
                pageDigestByte: 0x20,
                frameDigestBytes: [0x30, 0x31]
            )
        )

        XCTAssertThrowsError(
            try ledger.record(
                .fixture(
                    index: 100,
                    rawDigestByte: 0x10,
                    pageDigestByte: 0x20,
                    frameDigestBytes: [0x31, 0x30]
                )
            )
        ) {
            XCTAssertEqual($0 as? PageLedgerError, .conflictingDuplicate)
        }
        XCTAssertNone(ledger.decision(mode: .safeAutomatic, manualThrough: nil))
    }

    func testInMemoryConflictBlocksEveryLedgerOperation() throws {
        var ledger = PageLedger(expectedStartIndex: 100)
        try ledger.record(.fixture(index: 100, digestByte: 0xAA, durable: true))
        XCTAssertThrowsError(
            try ledger.record(.fixture(index: 100, digestByte: 0xBB, durable: true))
        ) {
            XCTAssertEqual($0 as? PageLedgerError, .conflictingDuplicate)
        }

        XCTAssertThrowsError(
            try ledger.record(.fixture(index: 101, digestByte: 0xCC, durable: true))
        ) {
            XCTAssertEqual($0 as? PageLedgerError, .conflictingDuplicate)
        }
        XCTAssertThrowsError(try ledger.markDurable(PageKey(session: 7, index: 100))) {
            XCTAssertEqual($0 as? PageLedgerError, .conflictingDuplicate)
        }
        XCTAssertNone(ledger.decision(mode: .safeAutomatic, manualThrough: nil))
        XCTAssertThrowsError(try ledger.markAcknowledged(upToIndex: 100)) {
            XCTAssertEqual($0 as? PageLedgerError, .conflictingDuplicate)
        }
    }

    func testSessionAndIndexTogetherDefineIdentity() throws {
        var ledger = PageLedger(expectedStartIndex: 100)
        try ledger.record(.fixture(session: 7, index: 100, digestByte: 0xAA, durable: true))

        XCTAssertThrowsError(
            try ledger.record(.fixture(session: 8, index: 100, digestByte: 0xAA, durable: true))
        ) {
            XCTAssertEqual(
                $0 as? PageLedgerError,
                .conflictingPageIdentity(index: 100, existingSession: 7, incomingSession: 8)
            )
        }
        XCTAssertNone(ledger.decision(mode: .safeAutomatic, manualThrough: nil))
    }

    func testSessionMayChangeAcrossDistinctPageIndexes() throws {
        var ledger = PageLedger(expectedStartIndex: 100)
        try ledger.record(.fixture(session: 7, index: 100, digestByte: 0xAA, durable: true))
        try ledger.record(.fixture(session: 8, index: 101, digestByte: 0xBB, durable: true))

        XCTAssertEqual(ledger.durableContiguousWatermark, 101)
    }

    func testRestartReplaysSameIndexDifferentSessionConflictAsATerminalHalt() throws {
        var original = PageLedger(expectedStartIndex: 100)
        try original.record(.fixture(session: 7, index: 100, digestByte: 0xAA, durable: true))
        XCTAssertThrowsError(
            try original.record(.fixture(session: 8, index: 100, digestByte: 0xAA, durable: true))
        ) {
            XCTAssertEqual(
                $0 as? PageLedgerError,
                .conflictingPageIdentity(index: 100, existingSession: 7, incomingSession: 8)
            )
        }

        var restored = try PageLedger(
            expectedStartIndex: 100,
            recordedTransitions: try codableRoundTrip(original.recordedTransitions)
        )

        XCTAssertNil(restored.durableContiguousWatermark)
        XCTAssertNone(restored.decision(mode: .safeAutomatic, manualThrough: nil))
        XCTAssertThrowsError(try restored.markAcknowledged(upToIndex: 100)) {
            XCTAssertEqual(
                $0 as? PageLedgerError,
                .conflictingPageIdentity(index: 100, existingSession: 7, incomingSession: 8)
            )
        }
    }

    func testRestartReconstructsOnlyRecordedDurableStateAndAcknowledgedWatermark() throws {
        let persistedLedgerRecords = try JSONDecoder().decode(
            [PageLedgerRecord].self,
            from: JSONEncoder().encode([
                PageLedgerRecord.pageCommit(.fixture(index: 100, digestByte: 0xAA, durable: true)),
                PageLedgerRecord.pageCommit(.fixture(index: 101, digestByte: 0xBB, durable: false)),
                PageLedgerRecord.pageCommit(.fixture(index: 102, digestByte: 0xCC, durable: true)),
                PageLedgerRecord.acknowledgedThrough(100),
            ])
        )
        var ledger = try PageLedger(
            expectedStartIndex: 100,
            recordedTransitions: persistedLedgerRecords
        )

        XCTAssertEqual(ledger.durableContiguousWatermark, 100)
        XCTAssertEqual(ledger.acknowledgedThrough, 100)
        XCTAssertNone(ledger.decision(mode: .safeAutomatic, manualThrough: nil))

        try ledger.markDurable(PageKey(session: 7, index: 101))
        XCTAssertEqual(
            ledger.decision(mode: .safeAutomatic, manualThrough: nil),
            .eligible(upToIndex: 102)
        )
    }

    func testRestartReplaysARecordedConflictAsATerminalHalt() throws {
        var original = PageLedger(expectedStartIndex: 100)
        try original.record(.fixture(index: 100, digestByte: 0xAA, durable: true))
        XCTAssertThrowsError(
            try original.record(.fixture(index: 100, digestByte: 0xBB, durable: true))
        )
        let persistedTransitions = try JSONDecoder().decode(
            [PageLedgerRecord].self,
            from: JSONEncoder().encode(original.recordedTransitions)
        )

        var restored = try PageLedger(
            expectedStartIndex: 100,
            recordedTransitions: persistedTransitions
        )

        XCTAssertNil(restored.durableContiguousWatermark)
        XCTAssertNone(restored.decision(mode: .safeAutomatic, manualThrough: nil))
        XCTAssertThrowsError(try restored.markAcknowledged(upToIndex: 100)) {
            XCTAssertEqual($0 as? PageLedgerError, .conflictingDuplicate)
        }
    }

    func testRestartRejectsAcknowledgementBeforeAnyPageCommit() throws {
        let transitions = try codableRoundTrip([
            PageLedgerRecord.acknowledgedThrough(100),
        ])

        XCTAssertThrowsError(
            try PageLedger(expectedStartIndex: 100, recordedTransitions: transitions)
        ) {
            XCTAssertEqual(
                $0 as? PageLedgerError,
                .acknowledgementExceedsDurableWatermark(requested: 100, durableThrough: nil)
            )
        }
    }

    func testRestartDoesNotPreApplyDurableCommitAfterEarlierAcknowledgement() throws {
        let transitions = try codableRoundTrip([
            PageLedgerRecord.acknowledgedThrough(100),
            PageLedgerRecord.pageCommit(.fixture(index: 100, digestByte: 0xAA, durable: true)),
        ])

        XCTAssertThrowsError(
            try PageLedger(expectedStartIndex: 100, recordedTransitions: transitions)
        ) {
            XCTAssertEqual(
                $0 as? PageLedgerError,
                .acknowledgementExceedsDurableWatermark(requested: 100, durableThrough: nil)
            )
        }
    }

    func testRestartRejectsAcknowledgementBeforePageBecomesDurable() throws {
        let transitions = try codableRoundTrip([
            PageLedgerRecord.pageCommit(.fixture(index: 100, digestByte: 0xAA, durable: false)),
            PageLedgerRecord.acknowledgedThrough(100),
        ])

        XCTAssertThrowsError(
            try PageLedger(expectedStartIndex: 100, recordedTransitions: transitions)
        ) {
            XCTAssertEqual(
                $0 as? PageLedgerError,
                .acknowledgementExceedsDurableWatermark(requested: 100, durableThrough: nil)
            )
        }
    }

    func testRestartDoesNotPreApplyDurabilityUpgradeAfterEarlierAcknowledgement() throws {
        let transitions = try codableRoundTrip([
            PageLedgerRecord.pageCommit(.fixture(index: 100, digestByte: 0xAA, durable: false)),
            PageLedgerRecord.acknowledgedThrough(100),
            PageLedgerRecord.pageCommit(.fixture(index: 100, digestByte: 0xAA, durable: true)),
        ])

        XCTAssertThrowsError(
            try PageLedger(expectedStartIndex: 100, recordedTransitions: transitions)
        ) {
            XCTAssertEqual(
                $0 as? PageLedgerError,
                .acknowledgementExceedsDurableWatermark(requested: 100, durableThrough: nil)
            )
        }
    }

    func testRestartRejectsAcknowledgementBeyondGap() throws {
        let transitions = try codableRoundTrip([
            PageLedgerRecord.pageCommit(.fixture(index: 100, digestByte: 0xAA, durable: true)),
            PageLedgerRecord.pageCommit(.fixture(index: 102, digestByte: 0xCC, durable: true)),
            PageLedgerRecord.acknowledgedThrough(102),
        ])

        XCTAssertThrowsError(
            try PageLedger(expectedStartIndex: 100, recordedTransitions: transitions)
        ) {
            XCTAssertEqual(
                $0 as? PageLedgerError,
                .acknowledgementExceedsDurableWatermark(requested: 102, durableThrough: 100)
            )
        }
    }

    func testRestartRejectsPageRecordsAfterTerminalConflict() throws {
        let transitions = try codableRoundTrip([
            PageLedgerRecord.pageCommit(.fixture(index: 100, digestByte: 0xAA, durable: true)),
            PageLedgerRecord.halted(.conflictingDuplicate),
            PageLedgerRecord.pageCommit(.fixture(index: 101, digestByte: 0xBB, durable: true)),
        ])

        XCTAssertThrowsError(
            try PageLedger(expectedStartIndex: 100, recordedTransitions: transitions)
        ) {
            XCTAssertEqual($0 as? PageLedgerError, .conflictingDuplicate)
        }
    }

    func testAcknowledgedWatermarkIsMonotonicAndSuppressesRepeatedDecisions() throws {
        var ledger = PageLedger(expectedStartIndex: 100)
        try ledger.record(.fixture(index: 100, digestByte: 0xAA, durable: true))
        try ledger.record(.fixture(index: 101, digestByte: 0xBB, durable: true))

        try ledger.markAcknowledged(upToIndex: 100)
        try ledger.markAcknowledged(upToIndex: 100)
        XCTAssertEqual(ledger.acknowledgedThrough, 100)
        XCTAssertEqual(
            ledger.decision(mode: .safeAutomatic, manualThrough: nil),
            .eligible(upToIndex: 101)
        )

        XCTAssertThrowsError(try ledger.markAcknowledged(upToIndex: 99)) {
            XCTAssertEqual(
                $0 as? PageLedgerError,
                .acknowledgementRegression(previous: 100, requested: 99)
            )
        }
        XCTAssertEqual(ledger.acknowledgedThrough, 100)

        try ledger.markAcknowledged(upToIndex: 101)
        XCTAssertNone(ledger.decision(mode: .safeAutomatic, manualThrough: nil))
    }

    func testAcknowledgedPageIsNotOfferedAgainInManualOrDisabledMode() throws {
        var ledger = PageLedger(expectedStartIndex: 100)
        try ledger.record(.fixture(index: 100, digestByte: 0xAA, durable: true))
        try ledger.record(.fixture(index: 101, digestByte: 0xBB, durable: true))
        try ledger.markAcknowledged(upToIndex: 101)

        XCTAssertNone(ledger.decision(mode: .safeAutomatic, manualThrough: nil))
        XCTAssertNone(ledger.decision(mode: .manual, manualThrough: nil))
        XCTAssertNone(ledger.decision(mode: .manual, manualThrough: 101))
        XCTAssertNone(ledger.decision(mode: .manual, manualThrough: 100))
        XCTAssertNone(ledger.decision(mode: .manual, manualThrough: 99))
        XCTAssertNone(ledger.decision(mode: .disabled, manualThrough: 9_999))
    }

    func testCannotAcknowledgeBeyondDurableContiguousWatermark() throws {
        var ledger = PageLedger(expectedStartIndex: 100)
        try ledger.record(.fixture(index: 100, digestByte: 0xAA, durable: true))
        try ledger.record(.fixture(index: 101, digestByte: 0xBB, durable: false))
        try ledger.record(.fixture(index: 102, digestByte: 0xCC, durable: true))

        XCTAssertThrowsError(try ledger.markAcknowledged(upToIndex: 101)) {
            XCTAssertEqual(
                $0 as? PageLedgerError,
                .acknowledgementExceedsDurableWatermark(requested: 101, durableThrough: 100)
            )
        }
        XCTAssertNil(ledger.acknowledgedThrough)
        XCTAssertEqual(
            ledger.decision(mode: .safeAutomatic, manualThrough: nil),
            .eligible(upToIndex: 100)
        )
    }

    func testCannotRecordAcknowledgementBeforeExpectedStart() throws {
        var ledger = PageLedger(expectedStartIndex: 100)
        try ledger.record(.fixture(index: 100, digestByte: 0xAA, durable: true))

        XCTAssertThrowsError(try ledger.markAcknowledged(upToIndex: 99)) {
            XCTAssertEqual(
                $0 as? PageLedgerError,
                .acknowledgementPrecedesExpectedStart(requested: 99, expectedStart: 100)
            )
        }
        XCTAssertNil(ledger.acknowledgedThrough)
    }

    func testMarkDurableRequiresTheExactRecordedPageKey() throws {
        var ledger = PageLedger(expectedStartIndex: 100)
        try ledger.record(.fixture(session: 7, index: 100, digestByte: 0xAA, durable: false))

        XCTAssertThrowsError(try ledger.markDurable(PageKey(session: 8, index: 100))) {
            XCTAssertEqual(
                $0 as? PageLedgerError,
                .pageNotRecorded(PageKey(session: 8, index: 100))
            )
        }
        XCTAssertNil(ledger.durableContiguousWatermark)
    }
}

private func codableRoundTrip(_ transitions: [PageLedgerRecord]) throws -> [PageLedgerRecord] {
    try JSONDecoder().decode(
        [PageLedgerRecord].self,
        from: JSONEncoder().encode(transitions)
    )
}

private extension PageCommit {
    static func fixture(
        session: Int? = 7,
        index: Int,
        digestByte: UInt8,
        durable: Bool = true
    ) -> Self {
        fixture(
            session: session,
            index: index,
            rawDigestByte: digestByte,
            pageDigestByte: digestByte,
            frameDigestBytes: [digestByte],
            durable: durable
        )
    }

    static func fixture(
        session: Int? = 7,
        index: Int,
        rawDigestByte: UInt8,
        pageDigestByte: UInt8,
        frameDigestBytes: [UInt8],
        durable: Bool = true
    ) -> Self {
        Self(
            key: PageKey(session: session, index: index),
            rawDigest: SHA256Digest(bytes: Data(repeating: rawDigestByte, count: 32))!,
            pageDigest: SHA256Digest(bytes: Data(repeating: pageDigestByte, count: 32))!,
            frameDigests: frameDigestBytes.map {
                SHA256Digest(bytes: Data(repeating: $0, count: 32))!
            },
            isDurable: durable
        )
    }
}

private extension XCTestCase {
    func XCTAssertNone(
        _ decision: AcknowledgementDecision,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case .none = decision else {
            return XCTFail("expected no acknowledgement, got \(decision)", file: file, line: line)
        }
    }
}
