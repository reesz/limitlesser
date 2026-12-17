import Foundation
import TestSupport
import XCTest
@testable import PendantProtocol

final class FragmentReassemblerTests: XCTestCase {
    func testDecodePreservesFullMessageIndexAndEnvelopeFields() throws {
        let notification = Data([
            0x08, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01,
            0x10, 0x01,
            0x18, 0x02,
            0x22, 0x03, 0xAA, 0xBB, 0xCC,
        ])

        XCTAssertEqual(
            try BLEFragment.decode(notification, limits: .init()),
            BLEFragment(messageIndex: .max, sequence: 1, fragmentCount: 2, payload: Data([0xAA, 0xBB, 0xCC]))
        )
    }

    func testDecodeDefaultsElidedSequenceToZero() throws {
        let notification = Data([
            0x08, 0x05,
            0x18, 0x01,
            0x22, 0x03, 0xAA, 0xBB, 0xCC,
        ])

        XCTAssertEqual(
            try BLEFragment.decode(notification, limits: .init()),
            BLEFragment(messageIndex: 5, sequence: 0, fragmentCount: 1, payload: Data([0xAA, 0xBB, 0xCC]))
        )
    }

    func testDecodeRejectsMissingDuplicateAndWrongWireTypeFields() {
        XCTAssertThrowsError(try BLEFragment.decode(Data([0x08, 0x01, 0x10, 0x00, 0x18, 0x01]), limits: .init()))
        XCTAssertThrowsError(try BLEFragment.decode(Data([0x08, 0x01, 0x08, 0x01, 0x10, 0x00, 0x18, 0x01, 0x22, 0x00]), limits: .init()))
        XCTAssertThrowsError(try BLEFragment.decode(Data([0x0A, 0x01, 0x01, 0x10, 0x00, 0x18, 0x01, 0x22, 0x00]), limits: .init()))
    }

    func testDecodeRejectsNotificationAboveAssemblyLimitBeforeParsing() {
        let notification = Data([0x08, 0x01, 0x10, 0x00, 0x18, 0x01, 0x22, 0x00])

        XCTAssertThrowsError(try BLEFragment.decode(
            notification,
            limits: .init(maximumAssemblyBytes: notification.count - 1)
        )) {
            XCTAssertEqual($0 as? WireCodecError, .assemblyTooLarge)
        }
    }

    func testCompletesOutOfOrderAndRejectsConflictingDuplicate() throws {
        let payload = Data((0 ..< 900).map { UInt8($0 % 251) })
        let fragments = FixtureBuilder.fragments(messageIndex: 11, payload: payload, cuts: [400, 800])
        var reassembler = FragmentReassembler(limits: .init())

        XCTAssertEqual(try reassembler.ingest(fragments[1]), .waiting(received: 1, expected: 3))
        XCTAssertEqual(try reassembler.ingest(fragments[0]), .waiting(received: 2, expected: 3))
        XCTAssertEqual(try reassembler.ingest(fragments[2]), .complete(messageIndex: 11, payload: payload))
        XCTAssertThrowsError(try reassembler.ingest(FixtureBuilder.conflictingDuplicate(of: fragments[0]))) {
            XCTAssertEqual($0 as? FragmentReassemblyError, .conflictingDuplicate)
        }
    }

    func testAcceptsIdenticalDuplicateWithoutChangingProgress() throws {
        let fragments = FixtureBuilder.fragments(messageIndex: 8, payload: Data([1, 2, 3, 4]), cuts: [2])
        var reassembler = FragmentReassembler()

        XCTAssertEqual(try reassembler.ingest(fragments[0]), .waiting(received: 1, expected: 2))
        XCTAssertEqual(try reassembler.ingest(fragments[0]), .duplicate)
        XCTAssertEqual(try reassembler.ingest(fragments[1]), .complete(messageIndex: 8, payload: Data([1, 2, 3, 4])))
        XCTAssertEqual(try reassembler.ingest(fragments[1]), .duplicate)
    }

    func testRecentCompletedReplayIsDuplicateAndRecentConflictIsRejected() throws {
        var reassembler = FragmentReassembler(limits: .init(maximumFragments: 3))
        let olderFirst = BLEFragment(messageIndex: 20, sequence: 0, fragmentCount: 2, payload: Data([1]))
        let olderSecond = BLEFragment(messageIndex: 20, sequence: 1, fragmentCount: 2, payload: Data([2]))

        XCTAssertEqual(try reassembler.ingest(olderFirst), .waiting(received: 1, expected: 2))
        XCTAssertEqual(try reassembler.ingest(olderSecond), .complete(messageIndex: 20, payload: Data([1, 2])))
        XCTAssertEqual(try reassembler.ingest(olderFirst), .duplicate)
        XCTAssertThrowsError(try reassembler.ingest(FixtureBuilder.conflictingDuplicate(of: olderFirst))) {
            XCTAssertEqual($0 as? FragmentReassemblyError, .conflictingDuplicate)
        }
    }

    func testSingleFragmentMessageIndexReuseBeginsNewMessage() throws {
        var reassembler = FragmentReassembler(
            completedSingleFragmentConflictPolicy: .acceptAsNewMessage
        )
        let first = BLEFragment(messageIndex: 7, sequence: 0, fragmentCount: 1, payload: Data([1]))
        let reused = BLEFragment(messageIndex: 7, sequence: 0, fragmentCount: 1, payload: Data([2]))

        XCTAssertEqual(try reassembler.ingest(first), .complete(messageIndex: 7, payload: Data([1])))
        XCTAssertEqual(try reassembler.ingest(first), .duplicate)
        XCTAssertEqual(try reassembler.ingest(reused), .complete(messageIndex: 7, payload: Data([2])))
    }

    func testDefaultRejectsSingleFragmentMessageIndexReuse() throws {
        var reassembler = FragmentReassembler()
        let first = BLEFragment(messageIndex: 8, sequence: 0, fragmentCount: 1, payload: Data([1]))
        let conflicting = BLEFragment(messageIndex: 8, sequence: 0, fragmentCount: 1, payload: Data([2]))

        XCTAssertEqual(try reassembler.ingest(first), .complete(messageIndex: 8, payload: Data([1])))
        XCTAssertThrowsError(try reassembler.ingest(conflicting)) {
            XCTAssertEqual($0 as? FragmentReassemblyError, .conflictingDuplicate)
        }
    }

    func testCompletedReplayWindowEvictsOldestAndAllowsLowerIndexAgain() throws {
        var reassembler = FragmentReassembler(limits: .init(maximumFragments: 2))
        let oldest = BLEFragment(messageIndex: 20, sequence: 0, fragmentCount: 1, payload: Data([1]))

        XCTAssertEqual(try reassembler.ingest(oldest), .complete(messageIndex: 20, payload: Data([1])))
        XCTAssertEqual(
            try reassembler.ingest(BLEFragment(messageIndex: 21, sequence: 0, fragmentCount: 1, payload: Data([2]))),
            .complete(messageIndex: 21, payload: Data([2]))
        )
        XCTAssertEqual(
            try reassembler.ingest(BLEFragment(messageIndex: 22, sequence: 0, fragmentCount: 1, payload: Data([3]))),
            .complete(messageIndex: 22, payload: Data([3]))
        )
        XCTAssertEqual(try reassembler.ingest(oldest), .complete(messageIndex: 20, payload: Data([1])))
    }

    func testCompletedReplayWindowAlsoEvictsByByteBudget() throws {
        var reassembler = FragmentReassembler(limits: .init(
            maximumFragments: 10,
            maximumAssemblyBytes: 3
        ))
        let oldest = BLEFragment(
            messageIndex: 30,
            sequence: 0,
            fragmentCount: 1,
            payload: Data([1, 1])
        )
        let newer = BLEFragment(
            messageIndex: 31,
            sequence: 0,
            fragmentCount: 1,
            payload: Data([2, 2])
        )

        XCTAssertEqual(try reassembler.ingest(oldest), .complete(messageIndex: 30, payload: Data([1, 1])))
        XCTAssertEqual(try reassembler.ingest(newer), .complete(messageIndex: 31, payload: Data([2, 2])))
        XCTAssertEqual(try reassembler.ingest(oldest), .complete(messageIndex: 30, payload: Data([1, 1])))
    }

    func testDiscardIncompleteAlsoClearsCompletedReplayState() throws {
        var reassembler = FragmentReassembler()
        let original = BLEFragment(messageIndex: 50, sequence: 0, fragmentCount: 1, payload: Data([1]))
        let resetIndex = BLEFragment(messageIndex: 50, sequence: 0, fragmentCount: 1, payload: Data([2]))

        XCTAssertEqual(try reassembler.ingest(original), .complete(messageIndex: 50, payload: Data([1])))
        XCTAssertEqual(reassembler.discardIncomplete(), [])
        XCTAssertEqual(try reassembler.ingest(resetIndex), .complete(messageIndex: 50, payload: Data([2])))
    }

    func testRejectsInvalidSequenceAndFragmentCounts() {
        var reassembler = FragmentReassembler(limits: .init(maximumFragments: 2))

        for fragment in [
            BLEFragment(messageIndex: 1, sequence: -1, fragmentCount: 1, payload: Data()),
            BLEFragment(messageIndex: 1, sequence: 1, fragmentCount: 1, payload: Data()),
            BLEFragment(messageIndex: 1, sequence: 0, fragmentCount: 0, payload: Data()),
            BLEFragment(messageIndex: 1, sequence: 0, fragmentCount: 3, payload: Data()),
        ] {
            XCTAssertThrowsError(try reassembler.ingest(fragment))
        }
    }

    func testRejectsInconsistentFragmentCountWithoutDamagingAssembly() throws {
        var reassembler = FragmentReassembler()
        let first = BLEFragment(messageIndex: 7, sequence: 0, fragmentCount: 2, payload: Data([1]))
        let inconsistent = BLEFragment(messageIndex: 7, sequence: 1, fragmentCount: 3, payload: Data([2]))
        let second = BLEFragment(messageIndex: 7, sequence: 1, fragmentCount: 2, payload: Data([2]))

        XCTAssertEqual(try reassembler.ingest(first), .waiting(received: 1, expected: 2))
        XCTAssertThrowsError(try reassembler.ingest(inconsistent)) {
            XCTAssertEqual($0 as? FragmentReassemblyError, .inconsistentFragmentCount)
        }
        XCTAssertEqual(try reassembler.ingest(second), .complete(messageIndex: 7, payload: Data([1, 2])))
    }

    func testEnforcesAssemblyByteLimitBeforeInsertion() throws {
        var reassembler = FragmentReassembler(limits: .init(maximumAssemblyBytes: 3))
        let first = BLEFragment(messageIndex: 9, sequence: 0, fragmentCount: 2, payload: Data([1, 2]))
        let tooLarge = BLEFragment(messageIndex: 9, sequence: 1, fragmentCount: 2, payload: Data([3, 4]))
        let fitting = BLEFragment(messageIndex: 9, sequence: 1, fragmentCount: 2, payload: Data([3]))

        XCTAssertEqual(try reassembler.ingest(first), .waiting(received: 1, expected: 2))
        XCTAssertThrowsError(try reassembler.ingest(tooLarge)) {
            XCTAssertEqual($0 as? FragmentReassemblyError, .assemblyTooLarge)
        }
        XCTAssertEqual(try reassembler.ingest(fitting), .complete(messageIndex: 9, payload: Data([1, 2, 3])))
    }

    func testEnforcesGlobalPendingByteBudgetAcrossMessageIndexes() throws {
        var reassembler = FragmentReassembler(limits: .init(maximumAssemblyBytes: 3))
        let first = BLEFragment(messageIndex: 10, sequence: 0, fragmentCount: 2, payload: Data([1, 2]))
        let competing = BLEFragment(messageIndex: 11, sequence: 0, fragmentCount: 2, payload: Data([3, 4]))
        let completion = BLEFragment(messageIndex: 10, sequence: 1, fragmentCount: 2, payload: Data([3]))

        XCTAssertEqual(try reassembler.ingest(first), .waiting(received: 1, expected: 2))
        XCTAssertThrowsError(try reassembler.ingest(competing)) {
            XCTAssertEqual($0 as? FragmentReassemblyError, .assemblyTooLarge)
        }
        XCTAssertEqual(try reassembler.ingest(completion), .complete(messageIndex: 10, payload: Data([1, 2, 3])))
    }

    func testBoundsNumberOfEmptyIncompleteAssemblies() throws {
        var reassembler = FragmentReassembler(limits: .init(maximumFragments: 2))

        _ = try reassembler.ingest(BLEFragment(messageIndex: 12, sequence: 0, fragmentCount: 2, payload: Data()))
        _ = try reassembler.ingest(BLEFragment(messageIndex: 13, sequence: 0, fragmentCount: 2, payload: Data()))
        XCTAssertThrowsError(try reassembler.ingest(
            BLEFragment(messageIndex: 14, sequence: 0, fragmentCount: 2, payload: Data())
        )) {
            XCTAssertEqual($0 as? FragmentReassemblyError, .tooManyAssemblies)
        }
    }

    func testBoundsAggregatePendingFragmentEntriesEvenWhenPayloadsAreEmpty() throws {
        var reassembler = FragmentReassembler(limits: .init(maximumFragments: 3))

        _ = try reassembler.ingest(BLEFragment(messageIndex: 15, sequence: 0, fragmentCount: 3, payload: Data()))
        _ = try reassembler.ingest(BLEFragment(messageIndex: 15, sequence: 1, fragmentCount: 3, payload: Data()))
        _ = try reassembler.ingest(BLEFragment(messageIndex: 16, sequence: 0, fragmentCount: 3, payload: Data()))
        XCTAssertThrowsError(try reassembler.ingest(
            BLEFragment(messageIndex: 16, sequence: 1, fragmentCount: 3, payload: Data())
        )) {
            XCTAssertEqual($0 as? FragmentReassemblyError, .tooManyPendingFragments)
        }
    }

    func testDiscardIncompleteReturnsFullSortedIndexesAndClearsThem() throws {
        var reassembler = FragmentReassembler()
        let high = UInt64(Int.max) + 41

        _ = try reassembler.ingest(BLEFragment(messageIndex: high, sequence: 0, fragmentCount: 2, payload: Data([1])))
        _ = try reassembler.ingest(BLEFragment(messageIndex: 2, sequence: 1, fragmentCount: 3, payload: Data([2])))

        XCTAssertEqual(reassembler.discardIncomplete(), [2, high])
        XCTAssertEqual(reassembler.discardIncomplete(), [])
    }
}
