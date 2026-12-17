import Foundation
import PendantProtocol
import TestSupport
import XCTest
@testable import PendantCapture
#if canImport(Darwin)
import Darwin
#endif

final class CaptureBundleTests: XCTestCase {
    func testBindingIdentitySurvivesPeripheralBindingAndFlashDrainAnchor() async throws {
        let directory = try TemporaryDirectory()
        let bindingID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let peripheralID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(
                expectedOldestPage: nil,
                bindingID: bindingID,
                peripheralIdentifier: nil
            )
        )

        try await writer.appendBLE(
            .fixture(sequence: 0, kind: .discovered, peripheralIdentifier: peripheralID)
        )
        XCTAssertEqual(try decodeManifest(in: writer.bundleURL).metadata.bindingID, bindingID)

        try await writer.prepareFlashDrain(storageState: .fixture(oldest: 100, session: 7))
        XCTAssertEqual(try decodeManifest(in: writer.bundleURL).metadata.bindingID, bindingID)
    }

    func testFirstAuthoritativeJournalEventDurablyBindsPeripheralIdentity() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil, peripheralIdentifier: nil)
        )
        let peripheralID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

        try await writer.appendBLE(
            .fixture(sequence: 0, kind: .discovered, peripheralIdentifier: peripheralID)
        )

        XCTAssertEqual(
            try decodeManifest(in: writer.bundleURL).metadata.peripheralIdentifier,
            peripheralID
        )
    }

    func testPeripheralIdentityBindingIsIdempotentAcrossInterruptedReopen() async throws {
        let directory = try TemporaryDirectory()
        let peripheralID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        var writer: CaptureBundleWriter? = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil, peripheralIdentifier: nil)
        )
        let bundleURL = try XCTUnwrap(writer?.bundleURL)
        try await writer?.appendBLE(
            .fixture(sequence: 0, kind: .discovered, peripheralIdentifier: peripheralID)
        )
        _ = try await writer?.close(.interrupted)
        writer = nil

        let reopened = try CaptureBundleWriter(reopening: bundleURL)
        try await reopened.appendBLE(
            .fixture(sequence: 1, kind: .connected, peripheralIdentifier: peripheralID)
        )

        XCTAssertEqual(
            try decodeManifest(in: bundleURL).metadata.peripheralIdentifier,
            peripheralID
        )
    }

    func testOrdinaryContinuationPublishesOpenManifestBeforeAppendAndSurvivesProcessLoss() async throws {
        let directory = try TemporaryDirectory()
        var initial: CaptureBundleWriter? = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        let bundleURL = try XCTUnwrap(initial?.bundleURL)
        try await initial?.appendBLE(.fixture(sequence: 0, kind: .connected))
        _ = try await initial?.close(.interrupted)
        initial = nil

        var resumed: CaptureBundleWriter? = try CaptureBundleWriter(reopening: bundleURL)
        XCTAssertEqual(try decodeManifest(in: bundleURL).completionState, .open)
        try await resumed?.appendBLE(.fixture(sequence: 1, kind: .notification))
        resumed = nil

        let report = BundleVerifier().verify(bundleURL)
        XCTAssertTrue(report.isValid, "\(report.issues)")
        XCTAssertEqual(report.manifest?.completionState, .open)
        let again = try CaptureBundleWriter(reopening: bundleURL)
        let nextSequence = try await again.nextJournalSequence()
        XCTAssertEqual(nextSequence, 2)
        _ = try await again.close(.recovered)
    }

    func testExactCheckpointReopenPreservesManifestBytes() async throws {
        let directory = try TemporaryDirectory()
        let initial = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        _ = try await initial.close(.interrupted)
        let manifestURL = initial.bundleURL.appendingPathComponent("manifest.json")
        let checkpointManifest = try Data(contentsOf: manifestURL)

        let reopened = try CaptureBundleWriter(
            reopeningVerifiedCheckpoint: initial.bundleURL
        )

        XCTAssertEqual(try Data(contentsOf: manifestURL), checkpointManifest)
        _ = try await reopened.close(.recovered)
    }

    func testOrdinaryContinuationPublicationFailureLeavesVerifiedInterruptedBundleUnchanged() async throws {
        let directory = try TemporaryDirectory()
        let initial = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        _ = try await initial.close(.interrupted)
        let manifestURL = initial.bundleURL.appendingPathComponent("manifest.json")
        let checkpointManifest = try Data(contentsOf: manifestURL)

        XCTAssertThrowsError(
            try CaptureBundleWriter(
                reopening: initial.bundleURL,
                synchronizer: FailingSynchronizer(at: .recoveryManifestPublication)
            )
        ) { error in
            XCTAssertTrue(error is InjectedFailure)
        }

        XCTAssertEqual(try Data(contentsOf: manifestURL), checkpointManifest)
        XCTAssertTrue(BundleVerifier().verify(initial.bundleURL).isValid)
    }

    func testConflictingPeripheralIdentityIsJournaledThenFailsClosed() async throws {
        let directory = try TemporaryDirectory()
        let expectedID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let conflictingID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil, peripheralIdentifier: nil)
        )
        try await writer.appendBLE(
            .fixture(sequence: 0, kind: .discovered, peripheralIdentifier: expectedID)
        )

        await XCTAssertThrowsErrorAsync(
            try await writer.appendBLE(
                .fixture(sequence: 1, kind: .connected, peripheralIdentifier: conflictingID)
            )
        ) { error in
            XCTAssertEqual(
                error as? CaptureBundleError,
                .peripheralIdentityConflict(expected: expectedID, reported: conflictingID)
            )
        }

        let events: [BLEJournalEvent] = try decodeNDJSON(
            from: writer.bundleURL.appendingPathComponent("events.ndjson")
        )
        XCTAssertEqual(events.compactMap(\.peripheralIdentifier), [expectedID, conflictingID])
        XCTAssertEqual(
            try decodeManifest(in: writer.bundleURL).metadata.peripheralIdentifier,
            expectedID
        )
        XCTAssertNone(
            await writer.acknowledgementDecision(
                mode: .safeAutomatic,
                manuallyConfirmedThrough: nil
            )
        )
    }

    func testConflictingIdentityRejectsReopenBeforeAnyRecoveryMutation() async throws {
        let directory = try TemporaryDirectory()
        let expectedID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let conflictingID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil, peripheralIdentifier: expectedID)
        )
        try await writer.appendBLE(
            .fixture(sequence: 0, kind: .connected, peripheralIdentifier: expectedID)
        )
        _ = try await writer.close(.interrupted)
        let eventsURL = writer.bundleURL.appendingPathComponent(CaptureBundleFile.events.rawValue)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var conflictingEvent = try encoder.encode(BLEJournalEvent.fixture(
            sequence: 0,
            kind: .connected,
            peripheralIdentifier: conflictingID
        ))
        conflictingEvent.append(0x0A)
        try conflictingEvent.write(to: eventsURL)
        let pagesURL = writer.bundleURL.appendingPathComponent(CaptureBundleFile.flashPages.rawValue)
        let pagesHandle = try FileHandle(forWritingTo: pagesURL)
        try pagesHandle.seekToEnd()
        try pagesHandle.write(contentsOf: Data([0x50, 0x43, 0x41, 0x50, 0x01]))
        try pagesHandle.close()
        let before = try Dictionary(uniqueKeysWithValues: CaptureBundleFile.allCases.map { file in
            (file, try Data(contentsOf: writer.bundleURL.appendingPathComponent(file.rawValue)))
        })

        XCTAssertThrowsError(try CaptureBundleWriter(reopening: writer.bundleURL)) { error in
            XCTAssertEqual(
                error as? CaptureBundleError,
                .peripheralIdentityConflict(expected: expectedID, reported: conflictingID)
            )
        }
        for file in CaptureBundleFile.allCases {
            XCTAssertEqual(
                try Data(contentsOf: writer.bundleURL.appendingPathComponent(file.rawValue)),
                before[file],
                file.rawValue
            )
        }
    }

    func testFlashDrainPreparationRejectsUnboundPeripheralIdentity() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil, peripheralIdentifier: nil)
        )

        await XCTAssertThrowsErrorAsync(
            try await writer.prepareFlashDrain(
                storageState: .fixture(oldest: 100, session: 7)
            )
        ) { error in
            XCTAssertEqual(error as? CaptureBundleError, .peripheralIdentityNotBound)
        }
    }

    func testInterruptedIdentityPublicationRecoversFromDurableJournalEvidence() async throws {
        let directory = try TemporaryDirectory()
        let peripheralID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        var writer: CaptureBundleWriter? = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil, peripheralIdentifier: nil),
            synchronizer: FailingSynchronizer(at: .peripheralIdentityBinding)
        )
        let bundleURL = try XCTUnwrap(writer?.bundleURL)

        _ = try? await writer?.appendBLE(
            .fixture(sequence: 0, kind: .discovered, peripheralIdentifier: peripheralID)
        )
        XCTAssertNil(try decodeManifest(in: bundleURL).metadata.peripheralIdentifier)
        let durableEvents: [BLEJournalEvent] = try decodeNDJSON(
            from: bundleURL.appendingPathComponent("events.ndjson")
        )
        XCTAssertEqual(durableEvents.compactMap(\.peripheralIdentifier), [peripheralID])
        writer = nil

        let reopened = try CaptureBundleWriter(reopening: bundleURL)

        XCTAssertEqual(
            try decodeManifest(in: bundleURL).metadata.peripheralIdentifier,
            peripheralID
        )
        _ = try await reopened.close(.recovered)
    }

    func testFlashDrainPreparationDurablyAnchorsStorageSessionAndOldestPage() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )

        try await writer.prepareFlashDrain(storageState: .fixture(oldest: 100, session: 7))

        let manifest = try decodeManifest(in: writer.bundleURL)
        XCTAssertEqual(manifest.metadata.expectedOldestPage, 100)
        XCTAssertEqual(manifest.metadata.expectedStorageSession, 7)

        _ = try await writer.persistFlashPage(.fixture(index: 100))
        let decision = await writer.acknowledgementDecision(
            mode: .safeAutomatic,
            manuallyConfirmedThrough: nil
        )
        XCTAssertEqual(decision, .eligible(upToIndex: 100))
    }

    func testHistoricalPageSessionsPersistAndReopenUnderCurrentStorageAnchor() async throws {
        let directory = try TemporaryDirectory()
        var writer: CaptureBundleWriter? = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        let bundleURL = try XCTUnwrap(writer?.bundleURL)
        try await writer?.prepareFlashDrain(
            storageState: .fixture(oldest: 100, session: 7)
        )

        let historicalCommit = try await writer?.persistFlashPage(
            .fixture(index: 100, session: 6)
        )
        let currentCommit = try await writer?.persistFlashPage(
            .fixture(index: 101, session: 7)
        )
        XCTAssertEqual(historicalCommit?.key, PageKey(session: 6, index: 100))
        XCTAssertEqual(currentCommit?.key, PageKey(session: 7, index: 101))
        _ = try await writer?.close(.interrupted)
        writer = nil

        let reopened = try CaptureBundleWriter(reopening: bundleURL)
        let manifest = try decodeManifest(in: bundleURL)
        XCTAssertEqual(manifest.metadata.expectedOldestPage, 100)
        XCTAssertEqual(manifest.metadata.expectedStorageSession, 7)
        _ = try await reopened.close(.recovered)
    }

    func testCurrentStorageAnchorRejectsMissingNegativeAndFuturePageSessions() async throws {
        for invalidSession: Int? in [nil, -1, 8] {
            let directory = try TemporaryDirectory()
            let writer = try CaptureBundleWriter(
                parentDirectory: directory.url,
                metadata: .fixture(expectedOldestPage: nil)
            )
            try await writer.prepareFlashDrain(
                storageState: .fixture(oldest: 100, session: 7)
            )

            await XCTAssertThrowsErrorAsync(
                try await writer.persistFlashPage(
                    .fixture(index: 100, session: invalidSession)
                )
            ) { error in
                XCTAssertEqual(
                    error as? CaptureBundleError,
                    .flashPageStorageSessionMismatch(
                        expected: 7,
                        reported: invalidSession
                    )
                )
            }
        }
    }

    func testFlashDrainPreparationIsIdempotentForSameSessionAndOldestAfterPagesExist() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        let storageState = StorageState.fixture(oldest: 100, session: 7)
        try await writer.prepareFlashDrain(storageState: storageState)
        _ = try await writer.persistFlashPage(.fixture(index: 100))

        try await writer.prepareFlashDrain(storageState: storageState)

        XCTAssertEqual(try decodeManifest(in: writer.bundleURL).metadata.expectedOldestPage, 100)
    }

    func testFirstFlashDrainPreparationRejectsExistingPageOrLedgerState() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        _ = try await writer.persistFlashPage(.fixture(index: 100))

        await XCTAssertThrowsErrorAsync(
            try await writer.prepareFlashDrain(
                storageState: .fixture(oldest: 100, session: 7)
            )
        ) { error in
            XCTAssertEqual(error as? CaptureBundleError, .flashDrainPreparationTooLate)
        }
        let manifest = try decodeManifest(in: writer.bundleURL)
        XCTAssertNil(manifest.metadata.expectedOldestPage)
        XCTAssertNil(manifest.metadata.expectedStorageSession)
    }

    func testSameSessionOldestAdvanceRequiresLocalAcknowledgementCoverage() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        try await writer.prepareFlashDrain(storageState: .fixture(oldest: 100, session: 7))
        _ = try await writer.persistFlashPage(.fixture(index: 100))

        await XCTAssertThrowsErrorAsync(
            try await writer.prepareFlashDrain(
                storageState: .fixture(oldest: 101, session: 7)
            )
        ) { error in
            XCTAssertEqual(
                error as? CaptureBundleError,
                .flashDrainOldestPageConflict(
                    expected: 100,
                    reported: 101,
                    acknowledgedThrough: nil
                )
            )
        }

        try await writer.markAcknowledgementSent(upToIndex: 100)
        try await writer.prepareFlashDrain(storageState: .fixture(oldest: 101, session: 7))
        _ = try await writer.persistFlashPage(.fixture(index: 101))
        let decision = await writer.acknowledgementDecision(
            mode: .safeAutomatic,
            manuallyConfirmedThrough: nil
        )
        XCTAssertEqual(decision, .eligible(upToIndex: 101))
        XCTAssertEqual(try decodeManifest(in: writer.bundleURL).metadata.expectedOldestPage, 100)
    }

    func testSameSessionPreparationRejectsOldestBelowAnchorAndBeyondAcknowledgedSuccessor() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        try await writer.prepareFlashDrain(storageState: .fixture(oldest: 100, session: 7))

        await XCTAssertThrowsErrorAsync(
            try await writer.prepareFlashDrain(
                storageState: .fixture(oldest: 99, session: 7)
            )
        ) { error in
            XCTAssertEqual(
                error as? CaptureBundleError,
                .flashDrainOldestPageConflict(
                    expected: 100,
                    reported: 99,
                    acknowledgedThrough: nil
                )
            )
        }

        _ = try await writer.persistFlashPage(.fixture(index: 100))
        try await writer.markAcknowledgementSent(upToIndex: 100)
        await XCTAssertThrowsErrorAsync(
            try await writer.prepareFlashDrain(
                storageState: .fixture(oldest: 102, session: 7)
            )
        ) { error in
            XCTAssertEqual(
                error as? CaptureBundleError,
                .flashDrainOldestPageConflict(
                    expected: 100,
                    reported: 102,
                    acknowledgedThrough: 100
                )
            )
        }
    }

    func testAcknowledgedIntMaxUsesSaturatingSuccessorForCompatibleAdvance() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        try await writer.prepareFlashDrain(
            storageState: .fixture(
                oldest: Int.max - 1,
                newest: Int.max,
                session: 7
            )
        )
        _ = try await writer.persistFlashPage(.fixture(index: Int.max - 1))
        _ = try await writer.persistFlashPage(.fixture(index: Int.max))
        try await writer.markAcknowledgementSent(upToIndex: Int.max)

        try await writer.prepareFlashDrain(
            storageState: .fixture(oldest: Int.max, newest: Int.max, session: 7)
        )
    }

    func testFlashDrainPreparationRejectsStorageSessionChange() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        try await writer.prepareFlashDrain(storageState: .fixture(oldest: 100, session: 7))

        await XCTAssertThrowsErrorAsync(
            try await writer.prepareFlashDrain(
                storageState: .fixture(oldest: 100, session: 8)
            )
        ) { error in
            XCTAssertEqual(
                error as? CaptureBundleError,
                .flashDrainStorageSessionConflict(expected: 7, reported: 8)
            )
        }
    }

    func testFlashDrainPreparationFailureDoesNotPublishOrEnableAnchor() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil),
            synchronizer: FailingSynchronizer(at: .flashDrainPreparation)
        )

        await XCTAssertThrowsErrorAsync(
            try await writer.prepareFlashDrain(
                storageState: .fixture(oldest: 100, session: 7)
            )
        ) { error in
            XCTAssertTrue(error is InjectedFailure)
        }

        let manifest = try decodeManifest(in: writer.bundleURL)
        XCTAssertNil(manifest.metadata.expectedOldestPage)
        XCTAssertNil(manifest.metadata.expectedStorageSession)
        XCTAssertNone(
            await writer.acknowledgementDecision(
                mode: .safeAutomatic,
                manuallyConfirmedThrough: nil
            )
        )
    }

    func testInterruptedReopenRestoresSessionAnchorAndAllowsCoveredAdvance() async throws {
        let directory = try TemporaryDirectory()
        var writer: CaptureBundleWriter? = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        let bundleURL = try XCTUnwrap(writer?.bundleURL)
        try await writer?.prepareFlashDrain(storageState: .fixture(oldest: 100, session: 7))
        _ = try await writer?.persistFlashPage(.fixture(index: 100))
        try await writer?.markAcknowledgementSent(upToIndex: 100)
        _ = try await writer?.close(.interrupted)
        writer = nil

        let reopened = try CaptureBundleWriter(reopening: bundleURL)
        try await reopened.prepareFlashDrain(storageState: .fixture(oldest: 101, session: 7))
        _ = try await reopened.persistFlashPage(.fixture(index: 101))

        let decision = await reopened.acknowledgementDecision(
            mode: .safeAutomatic,
            manuallyConfirmedThrough: nil
        )
        XCTAssertEqual(decision, .eligible(upToIndex: 101))
        let recovered = try await reopened.close(.recovered)
        XCTAssertEqual(recovered.metadata.expectedOldestPage, 100)
        XCTAssertEqual(recovered.metadata.expectedStorageSession, 7)
    }

    func testWriterRejectsFutureMinorSchemaButAllowsLegacyMinorForMutation() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        _ = try await writer.close(.interrupted)
        let futureVersion = CaptureSchemaVersion(
            major: CaptureSchemaVersion.current.major,
            minor: CaptureSchemaVersion.current.minor + 1
        )
        try rewriteManifest(in: writer.bundleURL) { manifest in
            manifest.copying(schemaVersion: futureVersion)
        }
        let manifestURL = writer.bundleURL.appendingPathComponent("manifest.json")
        var manifestObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL))
                as? [String: Any]
        )
        manifestObject["futureAcknowledgementSafety"] = ["required": true]
        try JSONSerialization.data(
            withJSONObject: manifestObject,
            options: [.prettyPrinted, .sortedKeys]
        ).write(to: manifestURL)
        let tornPage = BinaryRecordCodec.encode(BinaryRecord(
            kind: .flashPage,
            sequence: 1,
            monotonicNanoseconds: 2,
            wallMilliseconds: 3,
            payload: Data([0xAA])
        )).prefix(9)
        try appendDirect(
            Data(tornPage),
            to: writer.bundleURL.appendingPathComponent("flash/pages.bin")
        )
        let before = try Dictionary(uniqueKeysWithValues: CaptureBundleFile.allCases.map { file in
            (
                file.rawValue,
                try Data(contentsOf: writer.bundleURL.appendingPathComponent(file.rawValue))
            )
        })

        XCTAssertThrowsError(try CaptureBundleWriter(reopening: writer.bundleURL)) { error in
            XCTAssertEqual(
                error as? CaptureBundleError,
                .unsupportedSchemaVersion(futureVersion)
            )
        }
        let after = try Dictionary(uniqueKeysWithValues: CaptureBundleFile.allCases.map { file in
            (
                file.rawValue,
                try Data(contentsOf: writer.bundleURL.appendingPathComponent(file.rawValue))
            )
        })
        XCTAssertEqual(after, before)

        try rewriteManifest(in: writer.bundleURL) { manifest in
            manifest.copying(schemaVersion: CaptureSchemaVersion(major: 1, minor: 0))
        }
        let legacy = try CaptureBundleWriter(reopening: writer.bundleURL)
        _ = try await legacy.close(.recovered)
    }

    func testNewBundleCreatesExactProtectedLayoutWithOpenManifest() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: 100)
        )

        let bundleURL = writer.bundleURL
        XCTAssertEqual(bundleURL.pathExtension, "pendantcapture")
        XCTAssertEqual(try relativePaths(in: bundleURL), [
            "audio/",
            "audio/opus.frames",
            "diagnostics/",
            "diagnostics/app.log",
            "events.ndjson",
            "flash/",
            "flash/ledger.ndjson",
            "flash/pages.bin",
            "integrity/",
            "integrity/sha256.json",
            "manifest.json",
            "raw/",
            "raw/notifications.bin",
            "raw/writes.bin",
        ])

        let manifest = try decodeManifest(in: bundleURL)
        XCTAssertEqual(manifest.completionState, .open)
        XCTAssertNil(manifest.closedAt)
        XCTAssertEqual(manifest.metadata.expectedOldestPage, 100)

        for path in ["", "raw", "audio", "flash", "integrity", "diagnostics"] {
            let url = path.isEmpty ? bundleURL : bundleURL.appendingPathComponent(path)
            XCTAssertEqual(try posixPermissions(of: url), 0o500, path)
        }

        #if os(iOS) || os(tvOS) || os(watchOS)
        for path in try relativePaths(in: bundleURL) where !path.hasSuffix("/") {
            let attributes = try FileManager.default.attributesOfItem(
                atPath: bundleURL.appendingPathComponent(path).path
            )
            XCTAssertEqual(
                attributes[.protectionKey] as? FileProtectionType,
                .completeUntilFirstUserAuthentication,
                "missing data protection on \(path)"
            )
        }
        #endif

        _ = try await writer.close(.interrupted)
        for path in ["", "raw", "audio", "flash", "integrity", "diagnostics"] {
            let url = path.isEmpty ? bundleURL : bundleURL.appendingPathComponent(path)
            XCTAssertEqual(try posixPermissions(of: url), 0o700, path)
        }
    }

    func testFailedInitialPublicationLeavesNoVisibleCaptureBundle() throws {
        for barrier in [
            CaptureDurabilityBarrier.openIntegrityInventory,
            .openManifest,
        ] {
            let directory = try TemporaryDirectory()

            XCTAssertThrowsError(
                try CaptureBundleWriter(
                    parentDirectory: directory.url,
                    metadata: .fixture(expectedOldestPage: 100),
                    synchronizer: FailingSynchronizer(at: barrier)
                ),
                "expected injected failure at \(barrier)"
            ) { error in
                XCTAssertTrue(error is InjectedFailure)
            }

            XCTAssertEqual(
                try FileManager.default.contentsOfDirectory(
                    at: directory.url,
                    includingPropertiesForKeys: nil
                ),
                [],
                "failed creation at \(barrier) published incomplete evidence"
            )
        }
    }

    func testReopenRecoversModesAndAppendFlagsPersistedByProcessDeath() async throws {
        #if canImport(Darwin)
        let directory = try TemporaryDirectory()
        var writer: CaptureBundleWriter? = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: 100),
            fileWriter: DiskFullWriter(failingFile: .flashPages, prefixByteCount: 11)
        )
        let bundleURL = try XCTUnwrap(writer?.bundleURL)
        _ = try? await writer?.persistFlashPage(.fixture(index: 100))
        writer = nil

        let appendPaths = [
            "events.ndjson",
            "raw/notifications.bin",
            "raw/writes.bin",
            "audio/opus.frames",
            "flash/pages.bin",
            "flash/ledger.ndjson",
        ]
        for path in appendPaths {
            try addUserAppendFlag(to: bundleURL.appendingPathComponent(path))
        }
        let directoryPaths = ["raw", "audio", "flash", "integrity", "diagnostics"]
        for path in directoryPaths {
            try setPosixPermissions(0o500, on: bundleURL.appendingPathComponent(path))
        }
        try setPosixPermissions(0o500, on: bundleURL)

        let reopened = try CaptureBundleWriter(reopening: bundleURL)

        XCTAssertTrue(
            try Data(contentsOf: bundleURL.appendingPathComponent("flash/pages.bin")).isEmpty
        )
        for path in [""] + directoryPaths {
            let url = path.isEmpty ? bundleURL : bundleURL.appendingPathComponent(path)
            XCTAssertEqual(try posixPermissions(of: url), 0o500, path)
        }
        for path in appendPaths {
            XCTAssertNotEqual(
                try fileFlags(of: bundleURL.appendingPathComponent(path))
                    & UInt32(UF_APPEND),
                0,
                path
            )
        }

        let manifest = try await reopened.close(.recovered)

        XCTAssertEqual(manifest.completionState, .recovered)
        for path in [""] + directoryPaths {
            let url = path.isEmpty ? bundleURL : bundleURL.appendingPathComponent(path)
            XCTAssertEqual(try posixPermissions(of: url), 0o700, path)
        }
        for path in appendPaths {
            XCTAssertEqual(
                try fileFlags(of: bundleURL.appendingPathComponent(path))
                    & UInt32(UF_APPEND),
                0,
                path
            )
        }
        #endif
    }

    func testPageIsEligibleOnlyAfterRawFramesPendingLedgerSynchronizeAndVerify() async throws {
        let directory = try TemporaryDirectory()
        let recorder = RecordingFileWriter()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: 100),
            fileWriter: recorder
        )

        let commit = try await writer.persistFlashPage(.fixture(index: 100))

        XCTAssertTrue(commit.isDurable)
        let decision = await writer.acknowledgementDecision(
            mode: .safeAutomatic,
            manuallyConfirmedThrough: nil
        )
        XCTAssertEqual(decision, .eligible(upToIndex: 100))
        XCTAssertEqual(Array(recorder.files.prefix(3)), [.flashPages, .audioFrames, .flashLedger])
        let transitions = await writer.ledgerTransitions()
        XCTAssertEqual(
            transitions,
            [
                .pageCommit(commit.withDurability(false)),
                .pageCommit(commit),
            ]
        )

        let pages = BinaryRecordCodec.scan(
            try Data(contentsOf: writer.bundleURL.appendingPathComponent("flash/pages.bin"))
        )
        let frames = BinaryRecordCodec.scan(
            try Data(contentsOf: writer.bundleURL.appendingPathComponent("audio/opus.frames"))
        )
        XCTAssertEqual(pages.terminalState, .complete)
        XCTAssertEqual(pages.records.map(\.record.payload), [Data([0x10, 0x20, 0x30, 0x64])])
        XCTAssertEqual(frames.terminalState, .complete)
        XCTAssertEqual(frames.records.map(\.record.payload), [Data([0xF8, 0x01]), Data([0xF8, 0x02])])
    }

    func testDurableDuplicateAfterInterruptedReopenDoesNotMutateAnyDataStream() async throws {
        let directory = try TemporaryDirectory()
        var writer: CaptureBundleWriter? = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: 100)
        )
        let bundleURL = try XCTUnwrap(writer?.bundleURL)
        let originalCommit = try await writer?.persistFlashPage(.fixture(index: 100))
        _ = try await writer?.close(.interrupted)
        writer = nil

        let protectedFiles: [CaptureBundleFile] = [
            .flashPages,
            .audioFrames,
            .flashLedger,
        ]
        let before = try Dictionary(uniqueKeysWithValues: protectedFiles.map { file in
            (file, try Data(contentsOf: bundleURL.appendingPathComponent(file.rawValue)))
        })
        let reopened = try CaptureBundleWriter(reopening: bundleURL)

        let repeatedCommit = try await reopened.persistFlashPage(.fixture(index: 100))

        XCTAssertEqual(repeatedCommit, originalCommit)
        for file in protectedFiles {
            XCTAssertEqual(
                try Data(contentsOf: bundleURL.appendingPathComponent(file.rawValue)),
                before[file],
                file.rawValue
            )
        }
        let pages = BinaryRecordCodec.scan(try XCTUnwrap(before[.flashPages]))
        let frames = BinaryRecordCodec.scan(try XCTUnwrap(before[.audioFrames]))
        XCTAssertEqual(pages.records.count, 1)
        XCTAssertEqual(frames.records.count, 2)
    }

    func testCheckpointBindingAllowsAppendedTransportEvidenceAfterExactPrefixes() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: 100)
        )
        try await writer.appendBLE(.fixture(sequence: 0, kind: .discovered))
        try await writer.prepareFlashDrain(storageState: .fixture(oldest: 100, session: 7))
        _ = try await writer.persistFlashPage(.fixture(
            index: 100,
            opusFrames: [validCheckpointOpusPacket()]
        ))
        _ = try await writer.close(.interrupted)
        let snapshot = BundleVerifier().verificationSnapshot(writer.bundleURL)
        let fingerprint = try XCTUnwrap(snapshot.acknowledgementFingerprint)
        let receipt = try XCTUnwrap(
            snapshot.checkpointReceipt,
            "verification issues: \(snapshot.report.issues)"
        )
        let reopened = try CaptureBundleWriter(
            reopeningVerifiedCheckpoint: writer.bundleURL
        )

        try await reopened.appendBLE(.fixture(sequence: 1, kind: .notification))
        try await reopened.appendBLE(.fixture(sequence: 2, kind: .writeRequested))

        try await reopened.validateAcknowledgementReadiness(
            through: 100,
            peripheralIdentifier: try XCTUnwrap(
                UUID(uuidString: "11111111-2222-3333-4444-555555555555")
            ),
            storageSession: 7,
            checkpointFingerprint: fingerprint,
            checkpointReceipt: receipt
        )
        _ = try await reopened.close(.interrupted)
    }

    func testCheckpointBindingRejectsReceiptFromDifferentMacVerification() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: 100)
        )
        try await writer.appendBLE(.fixture(sequence: 0, kind: .discovered))
        try await writer.prepareFlashDrain(storageState: .fixture(oldest: 100, session: 7))
        _ = try await writer.persistFlashPage(.fixture(
            index: 100,
            opusFrames: [validCheckpointOpusPacket()]
        ))
        _ = try await writer.close(.interrupted)
        let snapshot = BundleVerifier().verificationSnapshot(writer.bundleURL)
        let fingerprint = try XCTUnwrap(snapshot.acknowledgementFingerprint)
        let reopened = try CaptureBundleWriter(
            reopeningVerifiedCheckpoint: writer.bundleURL
        )
        let wrongReceipt = try XCTUnwrap(CaptureCheckpointReceipt(
            rawValue: "pcv1-" + String(repeating: "0", count: 64)
        ))

        await XCTAssertThrowsErrorAsync(
            try await reopened.validateAcknowledgementReadiness(
                through: 100,
                peripheralIdentifier: try XCTUnwrap(
                    UUID(uuidString: "11111111-2222-3333-4444-555555555555")
                ),
                storageSession: 7,
                checkpointFingerprint: fingerprint,
                checkpointReceipt: wrongReceipt
            )
        ) { error in
            XCTAssertEqual(error as? CaptureBundleError, .checkpointReceiptMismatch)
        }
        _ = try await reopened.close(.interrupted)
    }

    func testCheckpointBindingRejectsChangedOriginalEventPrefixAfterAppend() async throws {
        #if canImport(Darwin)
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: 100)
        )
        try await writer.appendBLE(.fixture(sequence: 0, kind: .discovered))
        try await writer.prepareFlashDrain(storageState: .fixture(oldest: 100, session: 7))
        _ = try await writer.persistFlashPage(.fixture(
            index: 100,
            opusFrames: [validCheckpointOpusPacket()]
        ))
        _ = try await writer.close(.interrupted)
        let snapshot = BundleVerifier().verificationSnapshot(writer.bundleURL)
        let fingerprint = try XCTUnwrap(snapshot.acknowledgementFingerprint)
        let receipt = try XCTUnwrap(snapshot.checkpointReceipt)
        let reopened = try CaptureBundleWriter(
            reopeningVerifiedCheckpoint: writer.bundleURL
        )
        try await reopened.appendBLE(.fixture(sequence: 1, kind: .notification))

        let eventsURL = writer.bundleURL.appendingPathComponent(CaptureBundleFile.events.rawValue)
        let current = try Data(contentsOf: eventsURL)
        let originalByteCount = try XCTUnwrap(fingerprint.files[.events]?.byteCount)
        let originalCount = try XCTUnwrap(Int(exactly: originalByteCount))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var changedPrefix = try encoder.encode(BLEJournalEvent(
            sequence: 0,
            kind: .discovered,
            monotonicNanoseconds: 0,
            wallMilliseconds: 1_700_000_000_000,
            characteristicUUID: "00000000-0000-0000-0000-000000000001",
            payload: Data([0, 0xA4])
        ))
        changedPrefix.append(0x0A)
        XCTAssertEqual(changedPrefix.count, originalCount)
        var changed = changedPrefix
        changed.append(current.dropFirst(originalCount))
        try overwriteProtectedFile(changed, at: eventsURL)

        await XCTAssertThrowsErrorAsync(
            try await reopened.validateAcknowledgementReadiness(
                through: 100,
                peripheralIdentifier: try XCTUnwrap(
                    UUID(uuidString: "11111111-2222-3333-4444-555555555555")
                ),
                storageSession: 7,
                checkpointFingerprint: fingerprint,
                checkpointReceipt: receipt
            )
        ) { error in
            XCTAssertEqual(
                error as? CaptureBundleError,
                .checkpointFingerprintMismatch(.events)
            )
        }
        _ = try await reopened.close(.interrupted)
        #endif
    }

    func testCheckpointBindingRejectsCoordinatedPageAndLedgerRewrite() async throws {
        #if canImport(Darwin)
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: 100)
        )
        try await writer.prepareFlashDrain(storageState: .fixture(oldest: 100, session: 7))
        _ = try await writer.persistFlashPage(.fixture(
            index: 100,
            opusFrames: [validCheckpointOpusPacket()]
        ))
        _ = try await writer.close(.interrupted)
        let snapshot = BundleVerifier().verificationSnapshot(writer.bundleURL)
        let originalFingerprint = try XCTUnwrap(snapshot.acknowledgementFingerprint)
        let originalReceipt = try XCTUnwrap(snapshot.checkpointReceipt)

        let pagesURL = writer.bundleURL.appendingPathComponent(CaptureBundleFile.flashPages.rawValue)
        let changedRawPage = Data([0x10, 0x20, 0x31, 0x64])
        let changedPageRecord = BinaryRecordCodec.encode(BinaryRecord(
            kind: .flashPage,
            sequence: 100,
            monotonicNanoseconds: 0,
            wallMilliseconds: 123_456,
            payload: changedRawPage
        ))
        XCTAssertEqual(changedPageRecord.count, try Data(contentsOf: pagesURL).count)
        try overwriteProtectedFile(changedPageRecord, at: pagesURL)

        let ledgerURL = writer.bundleURL.appendingPathComponent(CaptureBundleFile.flashLedger.rawValue)
        let oldLedger: [PageLedgerRecord] = try decodeNDJSON(from: ledgerURL)
        let changedLedger = oldLedger.map { record -> PageLedgerRecord in
            guard case let .pageCommit(commit) = record else { return record }
            return .pageCommit(PageCommit(
                key: commit.key,
                rawDigest: Digest.sha256(changedRawPage),
                pageDigest: Digest.sha256(changedPageRecord),
                frameDigests: commit.frameDigests,
                isDurable: commit.isDurable
            ))
        }
        var ledgerBytes = Data()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for record in changedLedger {
            ledgerBytes.append(try encoder.encode(record))
            ledgerBytes.append(0x0A)
        }
        XCTAssertEqual(ledgerBytes.count, try Data(contentsOf: ledgerURL).count)
        try overwriteProtectedFile(ledgerBytes, at: ledgerURL)

        var changedFiles = originalFingerprint.files
        for file in [CaptureBundleFile.flashPages, .flashLedger] {
            let data = try Data(
                contentsOf: writer.bundleURL.appendingPathComponent(file.rawValue)
            )
            changedFiles[file] = CaptureCheckpointFileFingerprint(
                byteCount: UInt64(data.count),
                sha256: Digest.sha256(data)
            )
        }
        let forgedFingerprint = CaptureCheckpointFingerprint(files: changedFiles)
        let reopened = try CaptureBundleWriter(
            reopeningVerifiedCheckpoint: writer.bundleURL
        )
        let peripheralID = try XCTUnwrap(
            UUID(uuidString: "11111111-2222-3333-4444-555555555555")
        )

        await XCTAssertThrowsErrorAsync(
            try await reopened.validateAcknowledgementReadiness(
                through: 100,
                peripheralIdentifier: peripheralID,
                storageSession: 7,
                checkpointFingerprint: forgedFingerprint,
                checkpointReceipt: originalReceipt
            )
        ) { error in
            XCTAssertEqual(error as? CaptureBundleError, .checkpointReceiptMismatch)
        }
        await XCTAssertThrowsErrorAsync(
            try await reopened.validateAcknowledgementReadiness(
                through: 100,
                peripheralIdentifier: peripheralID,
                storageSession: 7,
                checkpointFingerprint: originalFingerprint,
                checkpointReceipt: originalReceipt
            )
        ) { error in
            XCTAssertEqual(
                error as? CaptureBundleError,
                .checkpointFingerprintMismatch(.flashPages)
            )
        }
        _ = try await reopened.close(.interrupted)
        #endif
    }

    func testDurableDuplicateRevalidatesPhysicalRecordsBeforeReturningCachedCommit() async throws {
        let directory = try TemporaryDirectory()
        var writer: CaptureBundleWriter? = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: 100)
        )
        let bundleURL = try XCTUnwrap(writer?.bundleURL)
        _ = try await writer?.persistFlashPage(.fixture(index: 100))
        _ = try await writer?.close(.interrupted)
        writer = nil
        let reopened = try CaptureBundleWriter(reopening: bundleURL)
        let pagesURL = bundleURL.appendingPathComponent(CaptureBundleFile.flashPages.rawValue)
        let duplicatedPhysicalPage = try Data(contentsOf: pagesURL)
        try appendRespectingFileAppendProtection(duplicatedPhysicalPage, to: pagesURL)
        let protectedFiles: [CaptureBundleFile] = [
            .flashPages,
            .audioFrames,
            .flashLedger,
        ]
        let before = try Dictionary(uniqueKeysWithValues: protectedFiles.map { file in
            (file, try Data(contentsOf: bundleURL.appendingPathComponent(file.rawValue)))
        })

        await XCTAssertThrowsErrorAsync(
            try await reopened.persistFlashPage(.fixture(index: 100))
        ) { error in
            XCTAssertEqual(error as? CaptureBundleError, .invalidLedger)
        }
        for file in protectedFiles {
            XCTAssertEqual(
                try Data(contentsOf: bundleURL.appendingPathComponent(file.rawValue)),
                before[file],
                file.rawValue
            )
        }
    }

    func testEveryPageDurabilityBarrierFailureLeavesNoDurableLedgerCommit() async throws {
        for barrier in CaptureDurabilityBarrier.pageCommitBarriers {
            let directory = try TemporaryDirectory()
            let writer = try CaptureBundleWriter(
                parentDirectory: directory.url,
                metadata: .fixture(expectedOldestPage: 100),
                synchronizer: FailingSynchronizer(at: barrier)
            )

            do {
                _ = try await writer.persistFlashPage(.fixture(index: 100))
                XCTFail("expected injected failure at \(barrier)")
            } catch is InjectedFailure {
                // Expected.
            }

            XCTAssertNone(
                await writer.acknowledgementDecision(
                    mode: .safeAutomatic,
                    manuallyConfirmedThrough: nil
                )
            )
            let transitions = await writer.ledgerTransitions()
            XCTAssertFalse(
                transitions.contains {
                    guard case .pageCommit(let commit) = $0 else { return false }
                    return commit.isDurable
                },
                "in-memory durability advanced after failed \(barrier)"
            )
        }
    }

    func testRereadHashMismatchNeverAppendsDurableLedgerCommit() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: 100),
            fileWriter: CorruptingFileWriter(target: .audioFrames)
        )

        await XCTAssertThrowsErrorAsync(
            try await writer.persistFlashPage(.fixture(index: 100))
        ) { error in
            guard case CaptureBundleError.persistedRangeMismatch(.audioFrames) = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertNone(
            await writer.acknowledgementDecision(
                mode: .safeAutomatic,
                manuallyConfirmedThrough: nil
            )
        )
        let transitions = await writer.ledgerTransitions()
        XCTAssertFalse(transitions.containsDurableCommit)
    }

    func testRestartReplaysPendingCommitWithoutPromotingIt() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: 100),
            synchronizer: FailingSynchronizer(at: .ledgerDurable)
        )
        _ = try? await writer.persistFlashPage(.fixture(index: 100))
        _ = try await writer.close(.interrupted)
        let ledgerURL = writer.bundleURL.appendingPathComponent("flash/ledger.ndjson")
        let ledgerBytes = try Data(contentsOf: ledgerURL)
        let firstNewline = try XCTUnwrap(ledgerBytes.firstIndex(of: 0x0A))
        var pendingAndTornDurable = Data(ledgerBytes[...firstNewline])
        pendingAndTornDurable.append(ledgerBytes[ledgerBytes.index(after: firstNewline)...].prefix(9))
        try pendingAndTornDurable.write(to: ledgerURL)

        let reopened = try CaptureBundleWriter(reopening: writer.bundleURL)

        XCTAssertNone(
            await reopened.acknowledgementDecision(
                mode: .safeAutomatic,
                manuallyConfirmedThrough: nil
            )
        )
        let transitions = await reopened.ledgerTransitions()
        XCTAssertEqual(transitions.count, 1)
        XCTAssertFalse(transitions.containsDurableCommit)
        let warnings = await reopened.recoveryWarnings
        XCTAssertTrue(warnings.contains { $0.file == "flash/ledger.ndjson" })
    }

    func testRestartRejectsDurableLedgerEntryWhoseFrameRangeWasTornAway() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: 100)
        )
        _ = try await writer.persistFlashPage(.fixture(index: 100))
        _ = try await writer.close(.interrupted)
        let framesURL = writer.bundleURL.appendingPathComponent("audio/opus.frames")
        let frames = try Data(contentsOf: framesURL)
        try frames.dropLast(5).write(to: framesURL)

        XCTAssertThrowsError(try CaptureBundleWriter(reopening: writer.bundleURL)) { error in
            XCTAssertEqual(error as? CaptureBundleError, .invalidLedger)
        }
    }

    func testPageFramesRetainOpusKindWithDistinctOnDiskProvenance() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: 100)
        )
        try await writer.appendLiveFrames(
            [Data([0xF8, 0x01]), Data([0xF8, 0x02])],
            sourceSequence: 100
        )
        _ = try await writer.persistFlashPage(.fixture(index: 100))

        let scan = BinaryRecordCodec.scan(
            try Data(contentsOf: writer.bundleURL.appendingPathComponent("audio/opus.frames"))
        )
        XCTAssertEqual(scan.records.map(\.record.kind), Array(repeating: .opusFrame, count: 4))
        XCTAssertEqual(scan.records.prefix(2).map(\.record.flags), [0, 0])
        XCTAssertEqual(Set(scan.records.suffix(2).map(\.record.flags)).count, 1)
        XCTAssertNotEqual(scan.records[2].record.flags, 0)
    }

    func testRecoveryNeverSubstitutesMatchingLiveFramesForRemovedPageFrames() async throws {
        let directory = try TemporaryDirectory()
        let frames = [Data([0xF8, 0x0A]), Data([0xF8, 0x0B])]
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: 100)
        )
        try await writer.appendLiveFrames(frames, sourceSequence: 100)
        _ = try await writer.persistFlashPage(.fixture(index: 100, opusFrames: frames))
        _ = try await writer.close(.interrupted)

        let audioURL = writer.bundleURL.appendingPathComponent("audio/opus.frames")
        let audio = try Data(contentsOf: audioURL)
        let scan = BinaryRecordCodec.scan(audio)
        XCTAssertEqual(scan.terminalState, .complete)
        XCTAssertEqual(scan.records.count, 4)
        let pageFramesStart = scan.records[2].offset
        try Data(audio.prefix(pageFramesStart)).write(to: audioURL)

        XCTAssertThrowsError(try CaptureBundleWriter(reopening: writer.bundleURL)) { error in
            XCTAssertEqual(error as? CaptureBundleError, .invalidLedger)
        }
    }

    func testDiskFullBeforePageWriteLeavesLedgerUncommitted() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: 100),
            fileWriter: DiskFullWriter(failingFile: .flashPages, prefixByteCount: 0)
        )

        await XCTAssertThrowsErrorAsync(
            try await writer.persistFlashPage(.fixture(index: 100))
        ) { error in
            XCTAssertEqual((error as NSError).code, NSFileWriteOutOfSpaceError)
        }
        XCTAssertNone(
            await writer.acknowledgementDecision(
                mode: .safeAutomatic,
                manuallyConfirmedThrough: nil
            )
        )
        let transitions = await writer.ledgerTransitions()
        XCTAssertTrue(transitions.isEmpty)
    }

    func testBLEEventIsDurableBeforeNotificationRawAppendBegins() async throws {
        let directory = try TemporaryDirectory()
        let recorder = RecordingFileWriter()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil),
            synchronizer: FailingSynchronizer(at: .eventJournal),
            fileWriter: recorder
        )

        await XCTAssertThrowsErrorAsync(
            try await writer.appendBLE(.fixture(sequence: 0, kind: .notification))
        ) { error in
            XCTAssertTrue(error is InjectedFailure)
        }

        XCTAssertEqual(recorder.files, [.events])
        XCTAssertTrue(
            try Data(
                contentsOf: writer.bundleURL.appendingPathComponent(
                    CaptureBundleFile.notifications.rawValue
                )
            ).isEmpty
        )
    }

    func testBLEEventIsReadBackVerifiedBeforeNotificationRawAppendBegins() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil),
            fileWriter: CorruptingFileWriter(target: .events)
        )

        await XCTAssertThrowsErrorAsync(
            try await writer.appendBLE(.fixture(sequence: 0, kind: .notification))
        ) { error in
            XCTAssertEqual(
                error as? CaptureBundleError,
                .persistedRangeMismatch(.events)
            )
        }
        XCTAssertTrue(
            try Data(
                contentsOf: writer.bundleURL.appendingPathComponent(
                    CaptureBundleFile.notifications.rawValue
                )
            ).isEmpty
        )
    }

    func testInterruptedCloseReconstructsZeroByteNotificationRawFailure() async throws {
        try await assertRecoverableRawBLEFailure(
            eventKind: .notification,
            rawFile: .notifications,
            prefixByteCount: 0,
            closeBeforeReopen: true
        )
    }

    func testCrashReopenReconstructsPartialNotificationRawFailure() async throws {
        try await assertRecoverableRawBLEFailure(
            eventKind: .notification,
            rawFile: .notifications,
            prefixByteCount: 11,
            closeBeforeReopen: false
        )
    }

    func testInterruptedCloseReconstructsZeroByteWriteRequestedRawFailure() async throws {
        try await assertRecoverableRawBLEFailure(
            eventKind: .writeRequested,
            rawFile: .writes,
            prefixByteCount: 0,
            closeBeforeReopen: true
        )
    }

    func testCrashReopenReconstructsPartialWriteCompletedRawFailure() async throws {
        try await assertRecoverableRawBLEFailure(
            eventKind: .writeCompleted,
            rawFile: .writes,
            prefixByteCount: 11,
            closeBeforeReopen: false
        )
    }

    func testReconstructionPreservesExistingRawPrefixByteForByte() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil),
            fileWriter: DiskFullWriter(
                failingFile: .notifications,
                prefixByteCount: 11,
                failureOccurrence: 2
            )
        )
        try await writer.appendBLE(.fixture(sequence: 0, kind: .notification))
        let notificationsURL = writer.bundleURL.appendingPathComponent(
            CaptureBundleFile.notifications.rawValue
        )
        let durablePrefix = try Data(contentsOf: notificationsURL)
        await XCTAssertThrowsErrorAsync(
            try await writer.appendBLE(.fixture(sequence: 1, kind: .notification))
        ) { error in
            XCTAssertEqual((error as NSError).code, NSFileWriteOutOfSpaceError)
        }
        _ = try await writer.close(.interrupted)
        let before = try fixedFileBytes(in: writer.bundleURL)

        let reopened = try CaptureBundleWriter(reopening: writer.bundleURL)

        let after = try fixedFileBytes(in: writer.bundleURL)
        let repairedNotifications = try XCTUnwrap(after[.notifications])
        XCTAssertEqual(Data(repairedNotifications.prefix(durablePrefix.count)), durablePrefix)
        let scan = BinaryRecordCodec.scan(repairedNotifications)
        XCTAssertEqual(scan.terminalState, .complete)
        XCTAssertEqual(scan.records.map(\.record.sequence), [0, 1])
        for file in CaptureBundleFile.allCases where file != .notifications && file != .manifest {
            XCTAssertEqual(after[file], before[file], file.rawValue)
        }
        XCTAssertEqual(try decodeManifest(in: writer.bundleURL).completionState, .open)
        _ = try await reopened.close(.recovered)
        XCTAssertTrue(BundleVerifier().verify(writer.bundleURL).isValid)
    }

    func testRawBLEReconstructionFailureAtRecoveryBarrierLeavesBytesUnchanged() async throws {
        let directory = try TemporaryDirectory()
        var writer: CaptureBundleWriter? = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil),
            fileWriter: DiskFullWriter(
                failingFile: .notifications,
                prefixByteCount: 0
            )
        )
        let bundleURL = try XCTUnwrap(writer?.bundleURL)
        _ = try? await writer?.appendBLE(.fixture(sequence: 0, kind: .notification))
        writer = nil
        let before = try fixedFileBytes(in: bundleURL)

        XCTAssertThrowsError(
            try CaptureBundleWriter(
                reopening: bundleURL,
                synchronizer: FailingSynchronizer(at: .recoveryRepair)
            )
        ) { error in
            XCTAssertTrue(error is InjectedFailure)
        }
        XCTAssertEqual(try fixedFileBytes(in: bundleURL), before)
    }

    func testReopenRejectsEventSequenceGapBeforeAnyTailRepairMutation() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        _ = try await writer.close(.interrupted)
        let firstEvent = BLEJournalEvent.fixture(sequence: 0, kind: .discovered)
        let gappedEvent = BLEJournalEvent.fixture(sequence: 2, kind: .notification)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var eventBytes = Data()
        for event in [firstEvent, gappedEvent] {
            eventBytes.append(try encoder.encode(event))
            eventBytes.append(0x0A)
        }
        try eventBytes.write(
            to: writer.bundleURL.appendingPathComponent(CaptureBundleFile.events.rawValue)
        )
        try BinaryRecordCodec.encode(BinaryRecord(
            kind: .notification,
            sequence: gappedEvent.sequence,
            monotonicNanoseconds: gappedEvent.monotonicNanoseconds,
            wallMilliseconds: gappedEvent.wallMilliseconds,
            payload: gappedEvent.payload ?? Data()
        )).write(
            to: writer.bundleURL.appendingPathComponent(CaptureBundleFile.notifications.rawValue)
        )
        let tornPage = BinaryRecordCodec.encode(BinaryRecord(
            kind: .flashPage,
            sequence: 7,
            monotonicNanoseconds: 8,
            wallMilliseconds: 9,
            payload: Data([0xAA])
        )).prefix(11)
        try Data(tornPage).write(
            to: writer.bundleURL.appendingPathComponent(CaptureBundleFile.flashPages.rawValue)
        )
        let before = try fixedFileBytes(in: writer.bundleURL)

        XCTAssertThrowsError(try CaptureBundleWriter(reopening: writer.bundleURL)) { error in
            XCTAssertEqual(
                error as? CaptureBundleError,
                .corruptRecord(file: .events, offset: 0)
            )
        }
        XCTAssertEqual(try fixedFileBytes(in: writer.bundleURL), before)
    }

    func testAppendRejectsOversizedRawBLEPayloadBeforeJournalMutation() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        let oversizedByteCount = BinaryRecordCodec.maximumPayloadByteCount + 1
        let event = BLEJournalEvent(
            sequence: 0,
            kind: .notification,
            monotonicNanoseconds: 1,
            wallMilliseconds: 2,
            payload: Data(repeating: 0xAA, count: oversizedByteCount)
        )

        await XCTAssertThrowsErrorAsync(try await writer.appendBLE(event)) { error in
            XCTAssertEqual(
                error as? CaptureBundleError,
                .rawBLEPayloadTooLarge(
                    actual: oversizedByteCount,
                    maximum: BinaryRecordCodec.maximumPayloadByteCount
                )
            )
        }
        XCTAssertTrue(
            try Data(
                contentsOf: writer.bundleURL.appendingPathComponent(
                    CaptureBundleFile.events.rawValue
                )
            ).isEmpty
        )
        XCTAssertTrue(
            try Data(
                contentsOf: writer.bundleURL.appendingPathComponent(
                    CaptureBundleFile.notifications.rawValue
                )
            ).isEmpty
        )
        try await writer.appendBLE(.fixture(sequence: 0, kind: .discovered))
    }

    func testReopenRejectsOversizedRawBLEPayloadBeforeAnyTailRepairMutation() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        _ = try await writer.close(.interrupted)
        let oversizedByteCount = BinaryRecordCodec.maximumPayloadByteCount + 1
        let event = BLEJournalEvent(
            sequence: 0,
            kind: .notification,
            monotonicNanoseconds: 1,
            wallMilliseconds: 2,
            payload: Data(repeating: 0xBB, count: oversizedByteCount)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var eventBytes = try encoder.encode(event)
        eventBytes.append(0x0A)
        try eventBytes.write(
            to: writer.bundleURL.appendingPathComponent(CaptureBundleFile.events.rawValue)
        )
        let tornRawRecord = BinaryRecordCodec.encode(BinaryRecord(
            kind: .notification,
            sequence: 0,
            monotonicNanoseconds: 1,
            wallMilliseconds: 2,
            payload: Data([0xBB])
        )).prefix(11)
        try Data(tornRawRecord).write(
            to: writer.bundleURL.appendingPathComponent(CaptureBundleFile.notifications.rawValue)
        )
        let before = try fixedFileBytes(in: writer.bundleURL)

        XCTAssertThrowsError(try CaptureBundleWriter(reopening: writer.bundleURL)) { error in
            XCTAssertEqual(
                error as? CaptureBundleError,
                .rawBLEPayloadTooLarge(
                    actual: oversizedByteCount,
                    maximum: BinaryRecordCodec.maximumPayloadByteCount
                )
            )
        }
        XCTAssertEqual(try fixedFileBytes(in: writer.bundleURL), before)
    }

    func testReopenRejectsCompleteRawBLEMismatchWithoutMutation() async throws {
        let cases: [(BLEJournalEventKind, CaptureBundleFile)] = [
            (.notification, .notifications),
            (.writeCompleted, .writes),
        ]

        for (eventKind, rawFile) in cases {
            for mutation in RawBLERecoveryMutation.allCases {
                let directory = try TemporaryDirectory()
                let writer = try CaptureBundleWriter(
                    parentDirectory: directory.url,
                    metadata: .fixture(expectedOldestPage: nil)
                )
                try await writer.appendBLE(.fixture(sequence: 0, kind: eventKind))
                _ = try await writer.close(.interrupted)
                let rawURL = writer.bundleURL.appendingPathComponent(rawFile.rawValue)
                let scan = BinaryRecordCodec.scan(try Data(contentsOf: rawURL))
                let original = try XCTUnwrap(scan.records.first?.record)
                try BinaryRecordCodec.encode(mutation.applying(to: original)).write(to: rawURL)
                let before = try fixedFileBytes(in: writer.bundleURL)

                XCTAssertThrowsError(
                    try CaptureBundleWriter(reopening: writer.bundleURL)
                ) { error in
                    guard case CaptureBundleError.corruptRecord(let file, _) = error else {
                        return XCTFail(
                            "unexpected error for \(rawFile.rawValue) \(mutation): \(error)"
                        )
                    }
                    XCTAssertEqual(file, rawFile)
                }
                XCTAssertEqual(try fixedFileBytes(in: writer.bundleURL), before)
            }
        }
    }

    func testReopenRejectsRawBLERecordOrderMismatchWithoutMutation() async throws {
        let cases: [([BLEJournalEventKind], CaptureBundleFile)] = [
            ([.notification, .notification], .notifications),
            ([.writeRequested, .writeCompleted], .writes),
        ]

        for (eventKinds, rawFile) in cases {
            let directory = try TemporaryDirectory()
            let writer = try CaptureBundleWriter(
                parentDirectory: directory.url,
                metadata: .fixture(expectedOldestPage: nil)
            )
            for (sequence, eventKind) in eventKinds.enumerated() {
                try await writer.appendBLE(
                    .fixture(sequence: UInt64(sequence), kind: eventKind)
                )
            }
            _ = try await writer.close(.interrupted)
            let rawURL = writer.bundleURL.appendingPathComponent(rawFile.rawValue)
            let scan = BinaryRecordCodec.scan(try Data(contentsOf: rawURL))
            let records = scan.records.map(\.record)
            let reversed = try XCTUnwrap(records.count == 2 ? Array(records.reversed()) : nil)
            let reversedBytes = reversed.reduce(into: Data()) { bytes, record in
                bytes.append(BinaryRecordCodec.encode(record))
            }
            try reversedBytes.write(to: rawURL)
            let before = try fixedFileBytes(in: writer.bundleURL)

            XCTAssertThrowsError(try CaptureBundleWriter(reopening: writer.bundleURL)) { error in
                guard case CaptureBundleError.corruptRecord(let file, _) = error else {
                    return XCTFail("unexpected error for \(rawFile.rawValue): \(error)")
                }
                XCTAssertEqual(file, rawFile)
            }
            XCTAssertEqual(try fixedFileBytes(in: writer.bundleURL), before)
        }
    }

    func testReopenRejectsOrphanRawBLERecordsWithoutMutation() async throws {
        for rawFile in [CaptureBundleFile.notifications, .writes] {
            let directory = try TemporaryDirectory()
            let writer = try CaptureBundleWriter(
                parentDirectory: directory.url,
                metadata: .fixture(expectedOldestPage: nil)
            )
            try await writer.appendBLE(.fixture(sequence: 0, kind: .discovered))
            _ = try await writer.close(.interrupted)
            let orphan = BinaryRecord(
                kind: rawFile == .notifications ? .notification : .write,
                sequence: 0,
                monotonicNanoseconds: 7,
                wallMilliseconds: 8,
                payload: Data([0xAA])
            )
            try BinaryRecordCodec.encode(orphan).write(
                to: writer.bundleURL.appendingPathComponent(rawFile.rawValue)
            )
            let before = try fixedFileBytes(in: writer.bundleURL)

            XCTAssertThrowsError(try CaptureBundleWriter(reopening: writer.bundleURL)) { error in
                guard case CaptureBundleError.corruptRecord(let file, _) = error else {
                    return XCTFail("unexpected error for \(rawFile.rawValue): \(error)")
                }
                XCTAssertEqual(file, rawFile)
            }
            XCTAssertEqual(try fixedFileBytes(in: writer.bundleURL), before)
        }
    }

    func testReopenRejectsMoreThanOneMissingRawBLECounterpartWithoutMutation() async throws {
        let cases: [([BLEJournalEventKind], CaptureBundleFile)] = [
            ([.notification, .notification], .notifications),
            ([.writeRequested, .writeCompleted], .writes),
        ]

        for (eventKinds, rawFile) in cases {
            let directory = try TemporaryDirectory()
            let writer = try CaptureBundleWriter(
                parentDirectory: directory.url,
                metadata: .fixture(expectedOldestPage: nil)
            )
            try await writer.appendBLE(.fixture(sequence: 0, kind: .discovered))
            for (offset, eventKind) in eventKinds.enumerated() {
                try await writer.appendBLE(
                    .fixture(sequence: UInt64(offset + 1), kind: eventKind)
                )
            }
            _ = try await writer.close(.interrupted)
            try Data().write(
                to: writer.bundleURL.appendingPathComponent(rawFile.rawValue)
            )
            let before = try fixedFileBytes(in: writer.bundleURL)

            XCTAssertThrowsError(try CaptureBundleWriter(reopening: writer.bundleURL)) { error in
                guard case CaptureBundleError.corruptRecord(let file, _) = error else {
                    return XCTFail("unexpected error for \(rawFile.rawValue): \(error)")
                }
                XCTAssertEqual(file, rawFile)
            }
            XCTAssertEqual(try fixedFileBytes(in: writer.bundleURL), before)
        }
    }

    func testReopenRejectsTwoMissingRawBLECounterpartsAcrossStreamsWithoutMutation() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        try await writer.appendBLE(.fixture(sequence: 0, kind: .notification))
        try await writer.appendBLE(.fixture(sequence: 1, kind: .writeRequested))
        _ = try await writer.close(.interrupted)
        try Data().write(
            to: writer.bundleURL.appendingPathComponent(CaptureBundleFile.notifications.rawValue)
        )
        try Data().write(
            to: writer.bundleURL.appendingPathComponent(CaptureBundleFile.writes.rawValue)
        )
        let before = try fixedFileBytes(in: writer.bundleURL)

        XCTAssertThrowsError(try CaptureBundleWriter(reopening: writer.bundleURL))
        XCTAssertEqual(try fixedFileBytes(in: writer.bundleURL), before)
    }

    func testReopenRejectsSingleMissingRawCounterpartBeforeLaterJournalEvent() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        try await writer.appendBLE(.fixture(sequence: 0, kind: .notification))
        try await writer.appendBLE(.fixture(sequence: 1, kind: .disconnected))
        _ = try await writer.close(.interrupted)
        try Data().write(
            to: writer.bundleURL.appendingPathComponent(CaptureBundleFile.notifications.rawValue)
        )
        let before = try fixedFileBytes(in: writer.bundleURL)

        XCTAssertThrowsError(try CaptureBundleWriter(reopening: writer.bundleURL)) { error in
            guard case CaptureBundleError.corruptRecord(let file, _) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertEqual(file, .notifications)
        }
        XCTAssertEqual(try fixedFileBytes(in: writer.bundleURL), before)
    }

    func testPartialPageWriteBecomesRecoverableTornTailAndNeverEligible() async throws {
        let directory = try TemporaryDirectory()
        var writer: CaptureBundleWriter? = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: 100),
            fileWriter: DiskFullWriter(failingFile: .flashPages, prefixByteCount: 11)
        )
        let bundleURL = try XCTUnwrap(writer?.bundleURL)
        _ = try? await writer?.persistFlashPage(.fixture(index: 100))
        writer = nil

        let reopened = try CaptureBundleWriter(reopening: bundleURL)

        XCTAssertEqual(
            try Data(contentsOf: bundleURL.appendingPathComponent("flash/pages.bin")).count,
            0
        )
        let recoveryWarnings = await reopened.recoveryWarnings
        XCTAssertTrue(recoveryWarnings.contains { warning in
            warning.code == "truncated_tail" && warning.file == "flash/pages.bin"
        })
        XCTAssertNone(
            await reopened.acknowledgementDecision(
                mode: .safeAutomatic,
                manuallyConfirmedThrough: nil
            )
        )
    }

    func testPostSwapRecoveryFailureRollsBackCanonicalBytesAndAppendProtection() async throws {
        let directory = try TemporaryDirectory()
        var writer: CaptureBundleWriter? = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: 100),
            fileWriter: DiskFullWriter(failingFile: .flashPages, prefixByteCount: 11)
        )
        let bundleURL = try XCTUnwrap(writer?.bundleURL)
        _ = try? await writer?.persistFlashPage(.fixture(index: 100))
        writer = nil
        let pagesURL = bundleURL.appendingPathComponent("flash/pages.bin")
        let originalTail = try Data(contentsOf: pagesURL)
        XCTAssertFalse(originalTail.isEmpty)

        let storage = try CaptureBundleStorage.open(bundleURL: bundleURL)
        XCTAssertThrowsError(
            try storage.truncate(
                .flashPages,
                at: 0,
                synchronizer: FailingSynchronizer(
                    at: .recoveryReplacementPublication
                ),
                barrier: .recoveryRepair
            )
        )

        XCTAssertEqual(try Data(contentsOf: pagesURL), originalTail)
        #if canImport(Darwin)
        XCTAssertNotEqual(try fileFlags(of: pagesURL) & UInt32(UF_APPEND), 0)
        #endif
        XCTAssertFalse(try relativePaths(in: bundleURL).contains { $0.contains(".tmp") })
        storage.release()

        let reopened = try CaptureBundleWriter(reopening: bundleURL)
        XCTAssertNone(
            await reopened.acknowledgementDecision(
                mode: .safeAutomatic,
                manuallyConfirmedThrough: nil
            )
        )
        _ = try await reopened.close(.recovered)
    }

    func testTruncatedEventTailRecoversAtLastValidOffsetAndContinuesAtHighestSequencePlusOne() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        try await writer.appendBLE(.fixture(sequence: 40, kind: .discovered))
        try await writer.appendBLE(.fixture(sequence: 41, kind: .notification))
        _ = try await writer.close(.interrupted)
        let eventsURL = writer.bundleURL.appendingPathComponent("events.ndjson")
        try appendDirect(Data("{\"sequence\":999".utf8), to: eventsURL)

        let reopened = try CaptureBundleWriter(reopening: writer.bundleURL)
        let recoveryWarnings = await reopened.recoveryWarnings
        XCTAssertTrue(recoveryWarnings.contains { warning in
            warning.code == "truncated_tail" && warning.file == "events.ndjson"
        })
        let recoveredNextSequence = try await reopened.nextJournalSequence()
        XCTAssertEqual(recoveredNextSequence, 42)
        await XCTAssertThrowsErrorAsync(
            try await reopened.appendBLE(.fixture(sequence: 41, kind: .discovered))
        ) { error in
            XCTAssertEqual(
                error as? CaptureBundleError,
                .nonMonotonicEventSequence(expected: 42, actual: 41)
            )
        }
        try await reopened.appendBLE(.fixture(sequence: 42, kind: .writeRequested))

        let events: [BLEJournalEvent] = try decodeNDJSON(from: eventsURL)
        XCTAssertEqual(events.map(\.sequence), [40, 41, 42])
    }

    func testNewBundleReportsZeroAsItsInitialJournalSequence() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )

        let nextSequence = try await writer.nextJournalSequence()

        XCTAssertEqual(nextSequence, 0)
    }

    func testRecoveredMaximumJournalSequenceFailsClosed() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        try await writer.appendBLE(BLEJournalEvent(
            sequence: UInt64.max,
            kind: .discovered,
            monotonicNanoseconds: 1,
            wallMilliseconds: 1
        ))
        _ = try await writer.close(.interrupted)
        let reopened = try CaptureBundleWriter(reopening: writer.bundleURL)

        await XCTAssertThrowsErrorAsync(
            try await reopened.nextJournalSequence()
        ) { error in
            XCTAssertEqual(error as? CaptureBundleError, .eventSequenceExhausted)
        }
    }

    func testCompleteMalformedJournalRecordIsCorruptionNotRecoverableTail() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        try await writer.appendBLE(.fixture(sequence: 7, kind: .discovered))
        _ = try await writer.close(.interrupted)
        let eventsURL = writer.bundleURL.appendingPathComponent("events.ndjson")
        try Data("not-json\n".utf8).write(to: eventsURL)

        XCTAssertThrowsError(try CaptureBundleWriter(reopening: writer.bundleURL)) { error in
            guard case CaptureBundleError.corruptRecord(let file, _) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertEqual(file, .events)
        }
    }

    func testCompleteBlankJournalLineIsCorruption() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        _ = try await writer.close(.interrupted)
        try Data("\n".utf8).write(
            to: writer.bundleURL.appendingPathComponent("events.ndjson")
        )

        XCTAssertThrowsError(try CaptureBundleWriter(reopening: writer.bundleURL))
    }

    func testReopenRejectsSymlinkedBundleRoot() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        _ = try await writer.close(.interrupted)
        let alias = directory.url.appendingPathComponent("alias.pendantcapture")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: writer.bundleURL)

        XCTAssertThrowsError(try CaptureBundleWriter(reopening: alias))
    }

    func testReopenRejectsSymlinkedInternalFileWithoutChangingExternalSentinel() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        _ = try await writer.close(.interrupted)

        let completeRecord = BinaryRecordCodec.encode(BinaryRecord(
            kind: .flashPage,
            sequence: 1,
            monotonicNanoseconds: 2,
            wallMilliseconds: 3,
            payload: Data([0xAA, 0xBB])
        ))
        let sentinelBytes = Data(completeRecord.dropLast(5))
        let sentinelURL = directory.url.appendingPathComponent("external-sentinel.bin")
        try sentinelBytes.write(to: sentinelURL)
        let pagesURL = writer.bundleURL.appendingPathComponent("flash/pages.bin")
        try FileManager.default.removeItem(at: pagesURL)
        try FileManager.default.createSymbolicLink(at: pagesURL, withDestinationURL: sentinelURL)

        XCTAssertThrowsError(try CaptureBundleWriter(reopening: writer.bundleURL))
        XCTAssertEqual(try Data(contentsOf: sentinelURL), sentinelBytes)
    }

    func testReopenRejectsSymlinkedInternalDirectoryWithoutChangingExternalSentinel() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        _ = try await writer.close(.interrupted)

        let completeRecord = BinaryRecordCodec.encode(BinaryRecord(
            kind: .notification,
            sequence: 1,
            monotonicNanoseconds: 2,
            wallMilliseconds: 3,
            payload: Data([0xCC])
        ))
        let sentinelBytes = Data(completeRecord.dropLast(3))
        let externalRaw = directory.url.appendingPathComponent("external-raw", isDirectory: true)
        try FileManager.default.createDirectory(at: externalRaw, withIntermediateDirectories: false)
        let sentinelURL = externalRaw.appendingPathComponent("notifications.bin")
        try sentinelBytes.write(to: sentinelURL)
        try Data().write(to: externalRaw.appendingPathComponent("writes.bin"))
        let rawURL = writer.bundleURL.appendingPathComponent("raw", isDirectory: true)
        try FileManager.default.removeItem(at: rawURL)
        try FileManager.default.createSymbolicLink(at: rawURL, withDestinationURL: externalRaw)

        XCTAssertThrowsError(try CaptureBundleWriter(reopening: writer.bundleURL))
        XCTAssertEqual(try Data(contentsOf: sentinelURL), sentinelBytes)
    }

    func testBundleHasOneExclusiveWriterUntilCloseReleasesLease() async throws {
        let directory = try TemporaryDirectory()
        let first = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )

        XCTAssertThrowsError(try CaptureBundleWriter(reopening: first.bundleURL))

        _ = try await first.close(.interrupted)
        let second = try CaptureBundleWriter(reopening: first.bundleURL)
        let recovered = try await second.close(.recovered)
        XCTAssertEqual(recovered.completionState, .recovered)
    }

    func testOpenWriterRemainsAnchoredWhenBundleRootPathIsReplacedByExternalSymlink() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        let originalURL = writer.bundleURL
        let anchoredURL = directory.url.appendingPathComponent(
            "anchored.pendantcapture",
            isDirectory: true
        )
        let externalURL = directory.url.appendingPathComponent(
            "external.pendantcapture",
            isDirectory: true
        )
        try FileManager.default.moveItem(at: originalURL, to: anchoredURL)
        try FileManager.default.createDirectory(
            at: externalURL,
            withIntermediateDirectories: false
        )
        let sentinelURL = externalURL.appendingPathComponent("events.ndjson")
        let sentinel = Data("external-sentinel\n".utf8)
        try sentinel.write(to: sentinelURL)
        try FileManager.default.createSymbolicLink(
            at: originalURL,
            withDestinationURL: externalURL
        )

        try await writer.appendBLE(.fixture(sequence: 0, kind: .discovered))
        let manifest = try await writer.close(.interrupted)

        XCTAssertEqual(manifest.completionState, .interrupted)
        XCTAssertEqual(try Data(contentsOf: sentinelURL), sentinel)
        let anchoredEvents: [BLEJournalEvent] = try decodeNDJSON(
            from: anchoredURL.appendingPathComponent("events.ndjson")
        )
        XCTAssertEqual(anchoredEvents.map(\.sequence), [0])
        XCTAssertEqual(try decodeManifest(in: anchoredURL), manifest)
    }

    func testReplacingEventsPathCannotBypassLiveWritersRootLease() async throws {
        let directory = try TemporaryDirectory()
        let first = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        let eventsURL = first.bundleURL.appendingPathComponent("events.ndjson")
        let displacedURL = first.bundleURL.appendingPathComponent("displaced-events.ndjson")
        XCTAssertThrowsError(
            try FileManager.default.moveItem(at: eventsURL, to: displacedURL)
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: eventsURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: displacedURL.path))

        XCTAssertThrowsError(try CaptureBundleWriter(reopening: first.bundleURL)) { error in
            XCTAssertEqual(error as? CaptureBundleError, .bundleInUse)
        }
        try await first.appendBLE(.fixture(sequence: 0, kind: .discovered))
        _ = try await first.close(.interrupted)
        let events: [BLEJournalEvent] = try decodeNDJSON(from: eventsURL)
        XCTAssertEqual(events.map(\.sequence), [0])
    }

    func testRecoveryRepairRemainsAnchoredWhenFlashDirectoryIsSwappedAtCheckpoint() async throws {
        let directory = try TemporaryDirectory()
        var writer: CaptureBundleWriter? = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        let bundleURL = try XCTUnwrap(writer?.bundleURL)
        _ = try await writer?.close(.interrupted)
        writer = nil

        let notificationTail = Data(BinaryRecordCodec.encode(BinaryRecord(
            kind: .notification,
            sequence: 1,
            monotonicNanoseconds: 2,
            wallMilliseconds: 3,
            payload: Data([0xAA])
        )).dropLast(3))
        try notificationTail.write(
            to: bundleURL.appendingPathComponent("raw/notifications.bin")
        )
        let pageTail = Data(BinaryRecordCodec.encode(BinaryRecord(
            kind: .flashPage,
            sequence: 4,
            monotonicNanoseconds: 5,
            wallMilliseconds: 6,
            payload: Data([0xBB, 0xCC])
        )).dropLast(4))
        try pageTail.write(to: bundleURL.appendingPathComponent("flash/pages.bin"))

        let originalFlash = bundleURL.appendingPathComponent("flash", isDirectory: true)
        let anchoredFlash = bundleURL.appendingPathComponent(
            "anchored-flash",
            isDirectory: true
        )
        let externalFlash = directory.url.appendingPathComponent(
            "external-flash",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: externalFlash, withIntermediateDirectories: false)
        let sentinelURL = externalFlash.appendingPathComponent("pages.bin")
        try pageTail.write(to: sentinelURL)
        try Data().write(to: externalFlash.appendingPathComponent("ledger.ndjson"))
        let synchronizer = BarrierDirectorySwapSynchronizer(
            barrier: .recoveryRepair,
            originalDirectory: originalFlash,
            anchoredDirectory: anchoredFlash,
            externalDirectory: externalFlash
        )

        XCTAssertThrowsError(
            try CaptureBundleWriter(
                reopening: bundleURL,
                synchronizer: synchronizer
            )
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: anchoredFlash.path))
        XCTAssertEqual(try Data(contentsOf: sentinelURL), pageTail)
        XCTAssertEqual(
            try Data(contentsOf: originalFlash.appendingPathComponent("pages.bin")),
            pageTail
        )
        XCTAssertEqual(try decodeManifest(in: bundleURL).completionState, .interrupted)

        let reopened = try CaptureBundleWriter(reopening: bundleURL)
        XCTAssertTrue(try Data(contentsOf: originalFlash.appendingPathComponent("pages.bin")).isEmpty)
        let warnings = await reopened.recoveryWarnings
        XCTAssertTrue(warnings.contains { $0.file == "flash/pages.bin" })
        _ = try await reopened.close(.recovered)
    }

    func testCleanCloseAtomicallyReplacesInventoryInsidePinnedDirectoryAfterSwap() async throws {
        let directory = try TemporaryDirectory()
        let bundleParent = directory.url
        let externalIntegrity = directory.url.appendingPathComponent(
            "external-integrity",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: externalIntegrity,
            withIntermediateDirectories: false
        )
        let sentinelURL = externalIntegrity.appendingPathComponent("sha256.json")
        let sentinel = Data("external-sentinel".utf8)
        try sentinel.write(to: sentinelURL)
        let synchronizer = BarrierDirectorySwapSynchronizer(
            barrier: .integrityInventory,
            originalDirectory: bundleParent,
            anchoredDirectory: bundleParent,
            externalDirectory: externalIntegrity
        )
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil),
            synchronizer: synchronizer
        )
        let originalIntegrity = writer.bundleURL.appendingPathComponent(
            "integrity",
            isDirectory: true
        )
        let anchoredIntegrity = writer.bundleURL.appendingPathComponent(
            "anchored-integrity",
            isDirectory: true
        )
        synchronizer.configure(
            originalDirectory: originalIntegrity,
            anchoredDirectory: anchoredIntegrity
        )
        try await writer.appendBLE(.fixture(sequence: 0, kind: .discovered))

        await XCTAssertThrowsErrorAsync(try await writer.close(.clean))
        XCTAssertEqual(try Data(contentsOf: sentinelURL), sentinel)
        XCTAssertFalse(FileManager.default.fileExists(atPath: anchoredIntegrity.path))
        XCTAssertEqual(try decodeManifest(in: writer.bundleURL).completionState, .open)
        let canonicalInventory = try JSONDecoder().decode(
            CaptureDigestInventory.self,
            from: Data(
                contentsOf: originalIntegrity.appendingPathComponent("sha256.json")
            )
        )
        XCTAssertTrue(canonicalInventory.files.isEmpty)
    }

    func testHardLinkedFixedFileIsRejectedBeforeAppendMutation() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        let eventsURL = writer.bundleURL.appendingPathComponent("events.ndjson")
        let aliasURL = directory.url.appendingPathComponent("events-hardlink.ndjson")
        XCTAssertThrowsError(
            try FileManager.default.linkItem(at: eventsURL, to: aliasURL)
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: aliasURL.path))

        try await writer.appendBLE(.fixture(sequence: 0, kind: .discovered))
        _ = try await writer.close(.interrupted)
        let events: [BLEJournalEvent] = try decodeNDJSON(from: eventsURL)
        XCTAssertEqual(events.map(\.sequence), [0])
    }

    func testHardlinkAttemptBetweenValidationAndPageWriteCannotCreateMutableAlias() async throws {
        let directory = try TemporaryDirectory()
        let fileWriter = HardlinkBeforeWriteFileWriter(target: .flashPages)
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: 100),
            fileWriter: fileWriter
        )
        let pagesURL = writer.bundleURL.appendingPathComponent("flash/pages.bin")
        let aliasURL = directory.url.appendingPathComponent("pages-alias.bin")
        fileWriter.configure(sourceURL: pagesURL, aliasURL: aliasURL)

        await XCTAssertThrowsErrorAsync(
            try await writer.persistFlashPage(.fixture(index: 100))
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: aliasURL.path))
        XCTAssertTrue(try Data(contentsOf: pagesURL).isEmpty)
        XCTAssertNone(
            await writer.acknowledgementDecision(
                mode: .safeAutomatic,
                manuallyConfirmedThrough: nil
            )
        )
        let transitions = await writer.ledgerTransitions()
        XCTAssertFalse(transitions.containsDurableCommit)
    }

    func testBundleLeaseReleasesWhenUnclosedWriterIsDeallocated() async throws {
        let directory = try TemporaryDirectory()
        var first: CaptureBundleWriter? = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        let bundleURL = try XCTUnwrap(first?.bundleURL)

        first = nil

        let second = try CaptureBundleWriter(reopening: bundleURL)
        _ = try await second.close(.interrupted)
    }

    func testActorSerializesConcurrentFrameAppendsWithoutTornRecords() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )

        try await withThrowingTaskGroup(of: Void.self) { group in
            for sequence in 0 ..< 32 {
                group.addTask {
                    try await writer.appendLiveFrames(
                        [Data([0xF8, UInt8(sequence)])],
                        sourceSequence: UInt64(sequence)
                    )
                }
            }
            try await group.waitForAll()
        }

        let scan = BinaryRecordCodec.scan(
            try Data(contentsOf: writer.bundleURL.appendingPathComponent("audio/opus.frames"))
        )
        XCTAssertEqual(scan.terminalState, .complete)
        XCTAssertEqual(scan.records.count, 32)
        XCTAssertEqual(Set(scan.records.map(\.record.payload)).count, 32)
    }

    func testCleanCloseSynchronizesInventoryAndAtomicallyReplacesManifest() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: 100)
        )
        try await writer.appendBLE(.fixture(sequence: 1, kind: .notification))
        _ = try await writer.persistFlashPage(.fixture(index: 100))

        let manifest = try await writer.close(.clean)

        XCTAssertEqual(manifest.completionState, .clean)
        XCTAssertNotNil(manifest.closedAt)
        XCTAssertEqual(try decodeManifest(in: writer.bundleURL), manifest)
        XCTAssertFalse(manifest.files.isEmpty)
        XCTAssertFalse(manifest.digests.isEmpty)
        let inventory = try JSONDecoder().decode(
            CaptureDigestInventory.self,
            from: Data(contentsOf: writer.bundleURL.appendingPathComponent("integrity/sha256.json"))
        )
        XCTAssertEqual(inventory.files, manifest.digests)
        for digest in inventory.files {
            XCTAssertEqual(
                try Digest.sha256(contentsOf: writer.bundleURL.appendingPathComponent(digest.path)).hexString,
                digest.sha256
            )
        }
    }

    func testAppendProtectionRemainsArmedThroughManifestPublication() async throws {
        let directory = try TemporaryDirectory()
        let synchronizer = AppendFlagCheckingSynchronizer()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil),
            synchronizer: synchronizer
        )
        synchronizer.configure(
            targetURL: writer.bundleURL.appendingPathComponent("events.ndjson")
        )
        try await writer.appendBLE(.fixture(sequence: 0, kind: .discovered))

        let manifest = try await writer.close(.clean)

        XCTAssertEqual(manifest.completionState, .clean)
        XCTAssertTrue(synchronizer.observedProtectedPublication)
    }

    func testInterruptedCloseRecordsInterruptedStateWithoutClaimingDigestCompletion() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        try await writer.appendBLE(.fixture(sequence: 0, kind: .disconnected))

        let manifest = try await writer.close(.interrupted)

        XCTAssertEqual(manifest.completionState, .interrupted)
        XCTAssertTrue(manifest.digests.isEmpty)
        XCTAssertEqual(try decodeManifest(in: writer.bundleURL), manifest)
    }

    func testFailedClosingManifestBarrierLeavesOriginalOpenManifestIntact() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil),
            synchronizer: FailingSynchronizer(at: .closingManifest)
        )
        try await writer.appendBLE(.fixture(sequence: 0, kind: .discovered))

        await XCTAssertThrowsErrorAsync(try await writer.close(.clean)) { error in
            XCTAssertTrue(error is InjectedFailure)
        }

        XCTAssertEqual(try decodeManifest(in: writer.bundleURL).completionState, .open)
    }

    func testInterruptedCloseRetriesAfterOneShotMidLoopBarrierFailure() async throws {
        let directory = try TemporaryDirectory()
        let synchronizer = FailOnceSynchronizer(barrier: .closingData, occurrence: 3)
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil),
            synchronizer: synchronizer
        )
        try await writer.appendBLE(.fixture(sequence: 0, kind: .notification))

        await XCTAssertThrowsErrorAsync(try await writer.close(.interrupted)) { error in
            XCTAssertTrue(error is InjectedFailure)
        }
        let manifest = try await writer.close(.interrupted)

        XCTAssertEqual(manifest.completionState, .interrupted)
        XCTAssertEqual(try decodeManifest(in: writer.bundleURL), manifest)
    }

    func testActiveAppendProtectionPreventsMalformedEventOverwriteBeforeCleanClose() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        try await writer.appendBLE(.fixture(sequence: 0, kind: .discovered))
        XCTAssertThrowsError(
            try Data("not-json\n".utf8).write(
                to: writer.bundleURL.appendingPathComponent("events.ndjson")
            )
        )

        let manifest = try await writer.close(.clean)
        XCTAssertEqual(manifest.completionState, .clean)
    }

    func testActiveAppendProtectionPreventsChecksumOverwriteBeforeCleanClose() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil)
        )
        try await writer.appendBLE(.fixture(sequence: 0, kind: .notification))
        let notificationsURL = writer.bundleURL.appendingPathComponent("raw/notifications.bin")
        var notifications = try Data(contentsOf: notificationsURL)
        notifications[notifications.index(before: notifications.endIndex)] ^= 0xFF
        XCTAssertThrowsError(try notifications.write(to: notificationsURL))

        let manifest = try await writer.close(.clean)
        XCTAssertEqual(manifest.completionState, .clean)
    }

    private func assertRecoverableRawBLEFailure(
        eventKind: BLEJournalEventKind,
        rawFile: CaptureBundleFile,
        prefixByteCount: Int,
        closeBeforeReopen: Bool
    ) async throws {
        let directory = try TemporaryDirectory()
        let event = BLEJournalEvent.fixture(sequence: 0, kind: eventKind)
        var writer: CaptureBundleWriter? = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: nil),
            fileWriter: DiskFullWriter(
                failingFile: rawFile,
                prefixByteCount: prefixByteCount
            )
        )
        let bundleURL = try XCTUnwrap(writer?.bundleURL)

        await XCTAssertThrowsErrorAsync(try await writer?.appendBLE(event)) { error in
            XCTAssertEqual((error as NSError).code, NSFileWriteOutOfSpaceError)
        }
        if closeBeforeReopen {
            let manifest = try await writer?.close(.interrupted)
            XCTAssertEqual(manifest?.completionState, .interrupted)
        }
        writer = nil
        let before = try fixedFileBytes(in: bundleURL)

        let reopened = try CaptureBundleWriter(reopening: bundleURL)

        let expectedRecord = BinaryRecord(
            kind: rawFile == .notifications ? .notification : .write,
            sequence: event.sequence,
            monotonicNanoseconds: event.monotonicNanoseconds,
            wallMilliseconds: event.wallMilliseconds,
            payload: event.payload ?? Data()
        )
        let expectedRawBytes = BinaryRecordCodec.encode(expectedRecord)
        let after = try fixedFileBytes(in: bundleURL)
        XCTAssertEqual(after[rawFile], expectedRawBytes)
        for file in CaptureBundleFile.allCases where file != rawFile && file != .manifest {
            XCTAssertEqual(after[file], before[file], file.rawValue)
        }
        let warnings = await reopened.recoveryWarnings
        XCTAssertTrue(warnings.contains { warning in
            warning.code == "reconstructed_raw_ble_record"
                && warning.file == rawFile.rawValue
        })
        if prefixByteCount > 0 {
            XCTAssertTrue(warnings.contains { warning in
                warning.code == "truncated_tail" && warning.file == rawFile.rawValue
            })
        }
        let nextSequence = try await reopened.nextJournalSequence()
        XCTAssertEqual(nextSequence, 1)

        let manifest = try await reopened.close(.recovered)
        XCTAssertTrue(manifest.warnings.contains { warning in
            warning.code == "reconstructed_raw_ble_record"
                && warning.file == rawFile.rawValue
        })
        let report = BundleVerifier().verify(bundleURL)
        XCTAssertTrue(report.isValid)
        XCTAssertTrue(report.issues.filter { $0.severity == .error }.isEmpty)
    }

    func testTerminalVerificationFailureCannotBeMislabelledAsCleanClose() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: .fixture(expectedOldestPage: 100),
            fileWriter: CorruptingFileWriter(target: .audioFrames)
        )
        _ = try? await writer.persistFlashPage(.fixture(index: 100))

        await XCTAssertThrowsErrorAsync(try await writer.close(.clean)) { error in
            XCTAssertEqual(error as? CaptureBundleError, .uncleanCaptureCannotCloseClean)
        }
        XCTAssertEqual(try decodeManifest(in: writer.bundleURL).completionState, .open)
        let interrupted = try await writer.close(.interrupted)
        XCTAssertEqual(interrupted.completionState, .interrupted)
    }
}

private struct InjectedFailure: Error {}
private struct MissingAppendProtection: Error {}

private enum RawBLERecoveryMutation: CaseIterable {
    case kind
    case sequence
    case monotonicNanoseconds
    case wallMilliseconds
    case payload

    func applying(to record: BinaryRecord) -> BinaryRecord {
        BinaryRecord(
            kind: self == .kind
                ? (record.kind == .notification ? .write : .notification)
                : record.kind,
            flags: record.flags,
            sequence: self == .sequence ? record.sequence + 1 : record.sequence,
            monotonicNanoseconds: self == .monotonicNanoseconds
                ? record.monotonicNanoseconds + 1
                : record.monotonicNanoseconds,
            wallMilliseconds: self == .wallMilliseconds
                ? record.wallMilliseconds + 1
                : record.wallMilliseconds,
            payload: self == .payload ? record.payload + Data([0xFF]) : record.payload
        )
    }
}

private func fixedFileBytes(in bundleURL: URL) throws -> [CaptureBundleFile: Data] {
    try Dictionary(uniqueKeysWithValues: CaptureBundleFile.allCases.map { file in
        (
            file,
            try Data(contentsOf: bundleURL.appendingPathComponent(file.rawValue))
        )
    })
}

private struct FailingSynchronizer: FileSynchronizer {
    let barrier: CaptureDurabilityBarrier

    init(at barrier: CaptureDurabilityBarrier) {
        self.barrier = barrier
    }

    func synchronize(_ handle: FileHandle, at barrier: CaptureDurabilityBarrier) throws {
        if barrier == self.barrier {
            throw InjectedFailure()
        }
        try SystemFileSynchronizer().synchronize(handle, at: barrier)
    }
}

private final class FailOnceSynchronizer: FileSynchronizer, @unchecked Sendable {
    private let barrier: CaptureDurabilityBarrier
    private let occurrence: Int
    private let lock = NSLock()
    private var seen = 0
    private var didFail = false

    init(barrier: CaptureDurabilityBarrier, occurrence: Int) {
        self.barrier = barrier
        self.occurrence = occurrence
    }

    func synchronize(_ handle: FileHandle, at barrier: CaptureDurabilityBarrier) throws {
        let shouldFail = lock.withLock { () -> Bool in
            guard barrier == self.barrier else { return false }
            seen += 1
            guard seen == occurrence, !didFail else { return false }
            didFail = true
            return true
        }
        if shouldFail { throw InjectedFailure() }
        try SystemFileSynchronizer().synchronize(handle, at: barrier)
    }
}

private final class AppendFlagCheckingSynchronizer: FileSynchronizer, @unchecked Sendable {
    private let lock = NSLock()
    private var targetURL: URL?
    private var didObserveProtectedPublication = false

    var observedProtectedPublication: Bool {
        lock.withLock { didObserveProtectedPublication }
    }

    func configure(targetURL: URL) {
        lock.withLock { self.targetURL = targetURL }
    }

    func synchronize(_ handle: FileHandle, at barrier: CaptureDurabilityBarrier) throws {
        try SystemFileSynchronizer().synchronize(handle, at: barrier)
        guard barrier == .closingManifest else { return }
        guard let targetURL = lock.withLock({ targetURL }) else {
            throw MissingAppendProtection()
        }
        #if canImport(Darwin)
        guard try fileFlags(of: targetURL) & UInt32(UF_APPEND) != 0 else {
            throw MissingAppendProtection()
        }
        #endif
        lock.withLock { didObserveProtectedPublication = true }
    }
}

private final class BarrierDirectorySwapSynchronizer: FileSynchronizer, @unchecked Sendable {
    private let barrier: CaptureDurabilityBarrier
    private let externalDirectory: URL
    private let lock = NSLock()
    private var originalDirectory: URL
    private var anchoredDirectory: URL
    private var didSwap = false

    init(
        barrier: CaptureDurabilityBarrier,
        originalDirectory: URL,
        anchoredDirectory: URL,
        externalDirectory: URL
    ) {
        self.barrier = barrier
        self.originalDirectory = originalDirectory
        self.anchoredDirectory = anchoredDirectory
        self.externalDirectory = externalDirectory
    }

    func configure(originalDirectory: URL, anchoredDirectory: URL) {
        lock.withLock {
            self.originalDirectory = originalDirectory
            self.anchoredDirectory = anchoredDirectory
        }
    }

    func synchronize(_ handle: FileHandle, at observedBarrier: CaptureDurabilityBarrier) throws {
        try SystemFileSynchronizer().synchronize(handle, at: observedBarrier)
        let swap = lock.withLock { () -> (URL, URL)? in
            guard observedBarrier == barrier, !didSwap else { return nil }
            didSwap = true
            return (originalDirectory, anchoredDirectory)
        }
        guard let (originalDirectory, anchoredDirectory) = swap else { return }
        try FileManager.default.moveItem(at: originalDirectory, to: anchoredDirectory)
        try FileManager.default.createSymbolicLink(
            at: originalDirectory,
            withDestinationURL: externalDirectory
        )
    }
}

private final class RecordingFileWriter: CaptureFileWriter, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedFiles: [CaptureBundleFile] = []

    var files: [CaptureBundleFile] {
        lock.withLock { recordedFiles }
    }

    func append(_ data: Data, to handle: FileHandle, file: CaptureBundleFile) throws {
        lock.withLock { recordedFiles.append(file) }
        try handle.write(contentsOf: data)
    }
}

private final class DiskFullWriter: CaptureFileWriter, @unchecked Sendable {
    private let failingFile: CaptureBundleFile
    private let prefixByteCount: Int
    private let failureOccurrence: Int
    private let lock = NSLock()
    private var observedOccurrences = 0

    init(
        failingFile: CaptureBundleFile,
        prefixByteCount: Int,
        failureOccurrence: Int = 1
    ) {
        self.failingFile = failingFile
        self.prefixByteCount = prefixByteCount
        self.failureOccurrence = failureOccurrence
    }

    func append(_ data: Data, to handle: FileHandle, file: CaptureBundleFile) throws {
        guard file == failingFile else {
            try handle.write(contentsOf: data)
            return
        }
        let shouldFail = lock.withLock { () -> Bool in
            observedOccurrences += 1
            return observedOccurrences == failureOccurrence
        }
        guard shouldFail else {
            try handle.write(contentsOf: data)
            return
        }
        if prefixByteCount > 0 {
            try handle.write(contentsOf: data.prefix(prefixByteCount))
        }
        throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)
    }
}

private struct CorruptingFileWriter: CaptureFileWriter {
    let target: CaptureBundleFile

    func append(_ data: Data, to handle: FileHandle, file: CaptureBundleFile) throws {
        guard file == target, !data.isEmpty else {
            try handle.write(contentsOf: data)
            return
        }
        var corrupted = data
        corrupted[corrupted.startIndex] ^= 0xFF
        try handle.write(contentsOf: corrupted)
    }
}

private final class HardlinkBeforeWriteFileWriter: CaptureFileWriter, @unchecked Sendable {
    private let target: CaptureBundleFile
    private let lock = NSLock()
    private var sourceURL: URL?
    private var aliasURL: URL?

    init(target: CaptureBundleFile) {
        self.target = target
    }

    func configure(sourceURL: URL, aliasURL: URL) {
        lock.withLock {
            self.sourceURL = sourceURL
            self.aliasURL = aliasURL
        }
    }

    func append(_ data: Data, to handle: FileHandle, file: CaptureBundleFile) throws {
        if file == target {
            let locations = lock.withLock { (sourceURL, aliasURL) }
            guard let sourceURL = locations.0, let aliasURL = locations.1 else {
                throw InjectedFailure()
            }
            try FileManager.default.linkItem(at: sourceURL, to: aliasURL)
        }
        try handle.write(contentsOf: data)
    }
}

private func validCheckpointOpusPacket() -> Data {
    Data([0xF8]) + Data(repeating: 0x33, count: 39)
}

private extension CaptureMetadata {
    static func fixture(
        expectedOldestPage: Int?,
        bindingID: UUID? = nil,
        peripheralIdentifier: UUID? = UUID(
            uuidString: "11111111-2222-3333-4444-555555555555"
        )!
    ) -> Self {
        return Self(
            applicationBuild: "tests",
            platformVersion: "test-os",
            bindingID: bindingID,
            peripheralIdentifier: peripheralIdentifier,
            expectedOldestPage: expectedOldestPage,
            protocolAssumptions: ["synthetic fixture"]
        )
    }
}

private extension BLEJournalEvent {
    static func fixture(
        sequence: UInt64,
        kind: BLEJournalEventKind,
        peripheralIdentifier: UUID? = nil
    ) -> Self {
        Self(
            sequence: sequence,
            kind: kind,
            monotonicNanoseconds: sequence * 1_000,
            wallMilliseconds: 1_700_000_000_000 + Int64(sequence),
            peripheralIdentifier: peripheralIdentifier,
            characteristicUUID: "00000000-0000-0000-0000-000000000001",
            payload: Data([UInt8(truncatingIfNeeded: sequence), 0xA5])
        )
    }
}

private extension FlashPage {
    static func fixture(
        index: Int,
        session: Int? = 7,
        opusFrames: [Data] = [Data([0xF8, 0x01]), Data([0xF8, 0x02])]
    ) -> Self {
        Self(
            index: index,
            session: session,
            sequence: 9,
            timestampMilliseconds: 123_456,
            markers: .init(didStartSession: true),
            rawData: Data([0x10, 0x20, 0x30, UInt8(truncatingIfNeeded: index)]),
            opusFrames: opusFrames,
            classification: .audio
        )
    }
}

private extension StorageState {
    static func fixture(oldest: Int, newest: Int? = nil, session: Int) -> Self {
        let inferredNewest: Int
        if let newest {
            inferredNewest = newest
        } else {
            let (candidate, overflow) = oldest.addingReportingOverflow(10)
            inferredNewest = overflow ? Int.max : candidate
        }
        return Self(
            oldestFlashPage: oldest,
            newestFlashPage: inferredNewest,
            currentStorageSession: session,
            freeCapturePages: 20,
            totalCapturePages: 100
        )
    }
}

private extension PageCommit {
    func withDurability(_ isDurable: Bool) -> Self {
        Self(
            key: key,
            rawDigest: rawDigest,
            pageDigest: pageDigest,
            frameDigests: frameDigests,
            isDurable: isDurable
        )
    }
}

private extension Array where Element == PageLedgerRecord {
    var containsDurableCommit: Bool {
        contains {
            guard case .pageCommit(let commit) = $0 else { return false }
            return commit.isDurable
        }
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

    func XCTAssertThrowsErrorAsync<T>(
        _ expression: @autoclosure () async throws -> T,
        _ verify: (Error) -> Void = { _ in },
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await expression()
            XCTFail("expected expression to throw", file: file, line: line)
        } catch {
            verify(error)
        }
    }
}

private func relativePaths(in root: URL) throws -> [String] {
    let canonicalRoot = root.resolvingSymlinksInPath()
    let keys: [URLResourceKey] = [.isDirectoryKey]
    let enumerator = FileManager.default.enumerator(
        at: canonicalRoot,
        includingPropertiesForKeys: keys,
        options: []
    )!
    return try enumerator.compactMap { element -> String? in
        guard let url = element as? URL else { return nil }
        let values = try url.resourceValues(forKeys: Set(keys))
        let relative = String(
            url.resolvingSymlinksInPath().path.dropFirst(canonicalRoot.path.count + 1)
        )
        return relative + (values.isDirectory == true ? "/" : "")
    }.sorted()
}

private func decodeManifest(in bundleURL: URL) throws -> CaptureManifest {
    try JSONDecoder.captureBundle.decode(
        CaptureManifest.self,
        from: Data(contentsOf: bundleURL.appendingPathComponent("manifest.json"))
    )
}

private func rewriteManifest(
    in bundleURL: URL,
    transform: (CaptureManifest) -> CaptureManifest
) throws {
    let manifestURL = bundleURL.appendingPathComponent("manifest.json")
    let manifest = try decodeManifest(in: bundleURL)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(transform(manifest)).write(to: manifestURL)
}

private extension CaptureManifest {
    func copying(schemaVersion: CaptureSchemaVersion) -> Self {
        Self(
            schemaVersion: schemaVersion,
            captureID: captureID,
            completionState: completionState,
            createdAt: createdAt,
            closedAt: closedAt,
            metadata: metadata,
            codec: codec,
            modes: modes,
            clocks: clocks,
            warnings: warnings,
            counts: counts,
            files: files,
            digests: digests,
            parserVersion: parserVersion
        )
    }
}

private func posixPermissions(of url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue & 0o777
}

#if canImport(Darwin)
private func appendRespectingFileAppendProtection(_ data: Data, to url: URL) throws {
    let descriptor = url.path.withCString { open($0, O_WRONLY | O_APPEND) }
    guard descriptor >= 0 else { throw posixError() }
    defer { close(descriptor) }
    var written = 0
    try data.withUnsafeBytes { bytes in
        guard let base = bytes.baseAddress else { return }
        while written < bytes.count {
            let result = Darwin.write(
                descriptor,
                base.advanced(by: written),
                bytes.count - written
            )
            guard result > 0 else { throw posixError() }
            written += result
        }
    }
    guard fsync(descriptor) == 0 else { throw posixError() }
}

private func overwriteProtectedFile(_ data: Data, at url: URL) throws {
    let descriptor = url.path.withCString { open($0, O_WRONLY | O_APPEND) }
    guard descriptor >= 0 else { throw posixError() }
    defer { close(descriptor) }
    var status = stat()
    guard fstat(descriptor, &status) == 0,
          UInt64(data.count) == UInt64(status.st_size) else {
        throw posixError()
    }
    let originalFlags = status.st_flags
    guard fchflags(descriptor, originalFlags & ~UInt32(UF_APPEND)) == 0 else {
        throw posixError()
    }
    defer { _ = fchflags(descriptor, originalFlags) }
    let descriptorFlags = fcntl(descriptor, F_GETFL)
    guard descriptorFlags >= 0,
          fcntl(descriptor, F_SETFL, descriptorFlags & ~O_APPEND) == 0 else {
        throw posixError()
    }
    defer { _ = fcntl(descriptor, F_SETFL, descriptorFlags) }
    var written = 0
    try data.withUnsafeBytes { bytes in
        guard let base = bytes.baseAddress else { return }
        while written < bytes.count {
            let result = pwrite(
                descriptor,
                base.advanced(by: written),
                bytes.count - written,
                off_t(written)
            )
            guard result > 0 else { throw posixError() }
            written += result
        }
    }
    guard fsync(descriptor) == 0 else { throw posixError() }
    guard fchflags(descriptor, originalFlags) == 0 else { throw posixError() }
}

private func setPosixPermissions(_ permissions: mode_t, on url: URL) throws {
    let result = url.path.withCString { chmod($0, permissions) }
    guard result == 0 else { throw posixError() }
}

private func addUserAppendFlag(to url: URL) throws {
    let flags = try fileFlags(of: url) | UInt32(UF_APPEND)
    let result = url.path.withCString { chflags($0, flags) }
    guard result == 0 else { throw posixError() }
}

private func fileFlags(of url: URL) throws -> UInt32 {
    var status = stat()
    let result = url.path.withCString { lstat($0, &status) }
    guard result == 0 else { throw posixError() }
    return status.st_flags
}

private func posixError() -> Error {
    NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
}
#endif

private func decodeNDJSON<T: Decodable>(from url: URL) throws -> [T] {
    try Data(contentsOf: url)
        .split(separator: 0x0A, omittingEmptySubsequences: true)
        .map { try JSONDecoder.captureBundle.decode(T.self, from: Data($0)) }
}

private func appendDirect(_ data: Data, to url: URL) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: data)
    try handle.synchronize()
}

private extension JSONDecoder {
    static var captureBundle: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
