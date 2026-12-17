import Foundation
@testable import Limitlesser
@testable import PendantBLE
import PendantCapture
import PendantProtocol
import SwiftData
import XCTest

final class PendantPreferencesTests: XCTestCase {
    @MainActor
    func testEnablingAutomaticCleanupTriggersOneSweep() throws {
        let preferences = try PendantPreferences(defaults: makeDefaults())
        var triggerCount = 0
        preferences.automaticCleanupEnabledHandler = { triggerCount += 1 }

        preferences.setAutomaticCleanupEnabled(false)
        preferences.setAutomaticCleanupEnabled(true)
        preferences.setAutomaticCleanupEnabled(true)

        XCTAssertEqual(triggerCount, 1)
    }

    @MainActor
    func testAutomaticCleanupDefaultsOffAndPersistsWithoutChangingImportHistory() throws {
        let defaults = try makeDefaults()
        let peripheral = try XCTUnwrap(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        let importedAt = Date(timeIntervalSince1970: 1_786_272_000)
        let preferences = PendantPreferences(defaults: defaults)

        XCTAssertFalse(preferences.automaticCleanupEnabled)
        preferences.rememberVerifiedPeripheral(peripheral)
        preferences.recordSuccessfulImport(imported: 2, alreadyImported: 3, at: importedAt)
        preferences.setAutomaticCleanupEnabled(true)

        let reloaded = PendantPreferences(defaults: defaults)
        XCTAssertTrue(reloaded.automaticCleanupEnabled)
        XCTAssertEqual(reloaded.knownPeripheralIdentifier, peripheral)
        XCTAssertEqual(reloaded.lastSuccessfulImportAt, importedAt)
        XCTAssertEqual(reloaded.lastImportedCount, 2)
        XCTAssertEqual(reloaded.lastAlreadyImportedCount, 3)
    }

    @MainActor
    func testPersistsKnownPeripheralAndLastSuccessfulImport() throws {
        let defaults = try makeDefaults()
        let peripheral = try XCTUnwrap(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        let importedAt = Date(timeIntervalSince1970: 1_786_272_000)

        let preferences = PendantPreferences(defaults: defaults)
        preferences.rememberVerifiedPeripheral(peripheral)
        preferences.recordSuccessfulImport(
            imported: 2,
            alreadyImported: 3,
            at: importedAt
        )

        let reloaded = PendantPreferences(defaults: defaults)
        XCTAssertEqual(reloaded.knownPeripheralIdentifier, peripheral)
        XCTAssertEqual(reloaded.lastSuccessfulImportAt, importedAt)
        XCTAssertEqual(reloaded.lastImportedCount, 2)
        XCTAssertEqual(reloaded.lastAlreadyImportedCount, 3)
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "pendant-preferences-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }
}

final class PendantActiveImportSidecarTests: XCTestCase {
    func testFailureHistoryIgnoresUnsupportedSidecarVersion() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let captureID = try XCTUnwrap(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        let active = PendantActiveImport(
            bundleName: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.pendantcapture",
            captureID: captureID,
            lastFailure: PendantImportTechnicalFailure(error: URLError(.timedOut))
        )
        let encoded = try JSONEncoder().encode(active)
        var payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        payload["version"] = PendantActiveImport.currentVersion + 1
        let unsupported = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try unsupported.write(to: root.appendingPathComponent("active-import.json"))

        let failure = await PendantActiveImportSidecarStore(rootDirectory: root).failureHistoryEntry()

        XCTAssertNil(failure)
    }

    func testFailureHistoryKeepsValidEntryWhenArchiveIsCorruptAndFoldsActiveFailure() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let captureID = try XCTUnwrap(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        let bundleName = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.pendantcapture"
        let timestamp = Date(timeIntervalSince1970: 1_786_272_000.123)
        let active = PendantActiveImport(
            bundleName: bundleName,
            captureID: captureID,
            lastFailure: PendantImportTechnicalFailure(
                error: URLError(.timedOut),
                timestamp: timestamp
            )
        )
        let entry = try PendantImportFailureHistoryEntry(
            active: active,
            failure: XCTUnwrap(active.lastFailure)
        )
        let history = PendantImportFailureHistoryStore(rootDirectory: root)
        let sidecar = PendantActiveImportSidecarStore(rootDirectory: root)
        let bundleURL = root.appendingPathComponent(bundleName, isDirectory: true)
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        try await history.append(entry)
        try Data("not JSON".utf8).write(
            to: root.appendingPathComponent("ImportFailureHistory/corrupt.json")
        )
        try await sidecar.save(active)

        let archived = await history.historyEntries()
        let activeEntry = await sidecar.failureHistoryEntry()
        let retainedURL = await history.retainedBundleURL(for: entry)
        var failureSnapshots = archived.map { PendantImportFailureHistorySnapshot(entry: $0) }
        if let activeEntry {
            failureSnapshots.append(PendantImportFailureHistorySnapshot(entry: activeEntry))
        }
        let merged = PendantImportHistoryRow.make(receipts: [], failures: failureSnapshots)

        XCTAssertEqual(archived, [entry])
        XCTAssertEqual(activeEntry, entry)
        XCTAssertEqual(retainedURL, bundleURL)
        XCTAssertEqual(merged.count, 1)
    }

    func testFailureHistoryAppendSkipsCorruptExistingArchiveEntry() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let captureID = try XCTUnwrap(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        let bundleName = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.pendantcapture"
        let entry = PendantImportFailureHistoryEntry(
            active: PendantActiveImport(bundleName: bundleName, captureID: captureID),
            failure: PendantImportTechnicalFailure(error: URLError(.timedOut))
        )
        let historyDirectory = root.appendingPathComponent("ImportFailureHistory", isDirectory: true)
        try FileManager.default.createDirectory(at: historyDirectory, withIntermediateDirectories: true)
        try Data("corrupt archive".utf8).write(to: historyDirectory.appendingPathComponent("bad.json"))
        let history = PendantImportFailureHistoryStore(rootDirectory: root)

        try await history.append(entry)

        let entries = await history.historyEntries()
        XCTAssertEqual(entries, [entry])
    }

    func testFailureHistoryDoesNotResolveTraversalOrMissingBundle() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let captureID = try XCTUnwrap(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        let failure = PendantImportTechnicalFailure(error: URLError(.timedOut))
        let invalid = PendantImportFailureHistoryEntry(
            active: PendantActiveImport(
                bundleName: "../aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.pendantcapture",
                captureID: captureID
            ),
            failure: failure
        )
        let missing = PendantImportFailureHistoryEntry(
            active: PendantActiveImport(
                bundleName: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.pendantcapture",
                captureID: captureID
            ),
            failure: failure
        )
        let history = PendantImportFailureHistoryStore(rootDirectory: root)
        let invalidURL = await history.retainedBundleURL(for: invalid)
        let missingURL = await history.retainedBundleURL(for: missing)

        XCTAssertNil(invalidURL)
        XCTAssertNil(missingURL)
    }

    func testFailureHistoryDoesNotResolveCaptureBundleSymlinkOutsideRoot() async throws {
        let root = temporaryDirectory()
        let outsideRoot = temporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outsideRoot)
        }
        let captureID = try XCTUnwrap(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        let bundleName = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.pendantcapture"
        let outsideBundle = outsideRoot.appendingPathComponent(bundleName, isDirectory: true)
        try FileManager.default.createDirectory(at: outsideBundle, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent(bundleName),
            withDestinationURL: outsideBundle
        )
        let entry = PendantImportFailureHistoryEntry(
            active: PendantActiveImport(bundleName: bundleName, captureID: captureID),
            failure: PendantImportTechnicalFailure(error: URLError(.timedOut))
        )

        let resolved = await PendantImportFailureHistoryStore(rootDirectory: root)
            .retainedBundleURL(for: entry)

        XCTAssertNil(resolved)
    }

    func testRejectsBundleNamesOutsideDirectCaptureChild() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PendantActiveImportSidecarStore(rootDirectory: root)
        let captureID = try XCTUnwrap(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        let invalidNames = [
            "../\(captureID.uuidString.lowercased()).pendantcapture",
            "/tmp/\(captureID.uuidString.lowercased()).pendantcapture",
            "not-a-uuid.pendantcapture",
            "\(captureID.uuidString.lowercased()).txt",
        ]

        for name in invalidNames {
            do {
                try await store.save(PendantActiveImport(
                    bundleName: name,
                    captureID: captureID
                ))
                XCTFail("expected invalid bundle name \(name)")
            } catch {
                XCTAssertEqual(
                    error as? PendantActiveImportError,
                    .invalidBundleName,
                    "unexpected error for \(name)"
                )
            }
        }
    }

    func testClearingSidecarPreservesCaptureBundle() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PendantActiveImportSidecarStore(rootDirectory: root)
        let captureID = try XCTUnwrap(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        let active = PendantActiveImport(
            bundleName: "\(captureID.uuidString.lowercased()).pendantcapture",
            captureID: captureID
        )
        let bundleURL = try await store.bundleURL(for: active)
        try FileManager.default.createDirectory(
            at: bundleURL,
            withIntermediateDirectories: true
        )
        try await store.save(active)

        try await store.clear()

        let reloaded = try await store.load()
        XCTAssertNil(reloaded)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundleURL.path))
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(
            "limitlesser-sidecar-tests-\(UUID().uuidString)",
            isDirectory: true
        )
    }
}

final class PendantCaptureStoreTests: XCTestCase {
    @MainActor
    func testInterruptedCaptureReopensSameBundleAndSequence() async throws {
        let fixture = try await makeInterruptedCapture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let resumedStore = PendantCaptureStore(
            rootDirectory: fixture.root,
            metadata: fixture.metadata
        )

        let activation = try await resumedStore.activate()

        XCTAssertEqual(activation.bundleURL, fixture.bundleURL)
        XCTAssertEqual(activation.captureID, fixture.captureID)
        XCTAssertEqual(activation.nextJournalSequence, 1)
        _ = try await resumedStore.close(.interrupted)
        let active = try await PendantActiveImportSidecarStore(
            rootDirectory: fixture.root
        ).load()
        XCTAssertEqual(active?.captureID, fixture.captureID)
    }

    @MainActor
    func testInterruptedActivationRecoversEventBoundPeripheralAfterLostMetadataWrites() async throws {
        let fixture = try await makeInterruptedCapture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try rewriteManifestPeripheralToNil(in: fixture.bundleURL)
        try await rewriteSidecar(for: fixture, peripheralIdentifier: nil)
        let resumedStore = PendantCaptureStore(
            rootDirectory: fixture.root,
            metadata: fixture.metadata
        )

        let activation = try await resumedStore.activate()

        XCTAssertEqual(activation.boundPeripheralIdentifier, fixture.peripheral)
        _ = try await resumedStore.close(.interrupted)
    }

    @MainActor
    func testCleanCaptureResumesLocallyWithoutConstructingBluetoothImporter() async throws {
        let fixture = try await makeCleanCapture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let defaults = try makeDefaults()
        let preferences = PendantPreferences(defaults: defaults)
        var factoryCalls = 0
        let session = PendantCaptureSession(
            rootDirectory: fixture.root,
            preferences: preferences,
            importerFactory: { _, _ in
                factoryCalls += 1
                return UnexpectedPendantImporter()
            }
        )
        var progress: [PendantCaptureSessionProgress] = []

        let hasResume = try await session.prepareForLaunch()
        XCTAssertTrue(hasResume)
        let batch = try await session.importAll { progress.append($0) }

        XCTAssertEqual(factoryCalls, 0)
        XCTAssertEqual(batch.bundleURL, fixture.bundleURL)
        XCTAssertEqual(batch.peripheralIdentifier, fixture.peripheral)
        XCTAssertEqual(batch.opaqueDiagnostics, expectedOpaqueDiagnostics)
        XCTAssertEqual(batch.recordings.count, 1)
        XCTAssertEqual(batch.recordings.first?.packetCount, 2)
        XCTAssertEqual(batch.recordings.first?.durationMilliseconds, 40)
        XCTAssertTrue(progress.contains(.verifying))
        let retainedSidecar = try await PendantActiveImportSidecarStore(
            rootDirectory: fixture.root
        ).load()
        XCTAssertNotNil(retainedSidecar)
    }

    @MainActor
    func testGroupingRepairPreviewRejectsSameRangeWithDifferentFullStorageEvidence()
        async throws {
        let capturedStorageState = StorageState(
            oldestFlashPage: 100,
            newestFlashPage: 103,
            currentStorageSession: 7,
            freeCapturePages: 97,
            totalCapturePages: 100
        )
        let receiptStorageState = StorageState(
            oldestFlashPage: 100,
            newestFlashPage: 103,
            currentStorageSession: 7,
            freeCapturePages: 98,
            totalCapturePages: 101
        )
        XCTAssertEqual(
            try StoragePageRange(resolving: capturedStorageState),
            try StoragePageRange(resolving: receiptStorageState)
        )
        let fixture = try await makeCleanCapture(
            storageState: capturedStorageState,
            pages: groupingRepairFlashPages()
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let capture = try BundleVerifier().verifiedFlashCapture(fixture.bundleURL)
        let originalRecordings = try RecordingSessionExtractor().extract(
            capture,
            grouping: .completedVADChunksV1
        )
        let correctedRecordings = try RecordingSessionExtractor().extract(
            capture,
            grouping: .physicalSessionsV2
        )
        XCTAssertEqual(originalRecordings.count, 3)
        XCTAssertEqual(correctedRecordings.count, 1)
        let encoded = try originalRecordings.map {
            try PendantRecordingAudioEncoder().encode($0)
        }
        let container = try StoreSupport.container(inMemory: true)
        let receiptStore = try PendantImportReceiptStore(
            container: container,
            applicationSupportDirectory: fixture.root
        )
        try receiptStore.upsert(
            batch: PendantEncodedImportBatch(
                bundleURL: fixture.bundleURL,
                peripheralIdentifier: fixture.peripheral,
                opaqueDiagnostics: capture.opaqueDiagnostics,
                recordings: encoded,
                captureID: fixture.captureID,
                storageState: receiptStorageState,
                resolvedPageRange: StoragePageRange(resolving: receiptStorageState),
                completionState: .clean
            ),
            submissionComplete: true
        )
        let context = ModelContext(container)
        for (index, sourceKey) in originalRecordings.map(\.sourceKey).enumerated() {
            let recordingID = "accepted-\(index)"
            context.insert(RecordingEntity(
                id: recordingID,
                title: "Imported Pendant recording",
                createdAt: "2026-08-10T12:00:00Z",
                status: "ready"
            ))
            let source = PendantSourceEntity(
                sourceKey: sourceKey,
                recordingID: recordingID
            )
            source.backendAcceptedAt = Date(timeIntervalSince1970: 1_786_372_000)
            context.insert(source)
        }
        try context.save()
        let sync = try SyncEngine(api: APIClient(config: ServerConfig(defaults: makeDefaults())))
        let coordinator = PendantImportReconciliationCoordinator(
            receiptStore: receiptStore,
            sync: sync
        )

        let preview = await coordinator.preview(captureID: fixture.captureID.uuidString)

        XCTAssertNil(preview)
    }

    @MainActor
    func testCompleteInterruptedCaptureIsPromotedToVerifiedCleanWithoutChangingEvidence() async throws {
        let fixture = try await makeInterruptedCapture(
            storageState: onePageStorageState(),
            pages: [flashPage()]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let evidenceFiles: [CaptureBundleFile] = [
            .events,
            .notifications,
            .writes,
            .audioFrames,
            .flashPages,
            .flashLedger,
            .diagnosticsLog,
        ]
        let evidenceBytes = try Dictionary(uniqueKeysWithValues: evidenceFiles.map { file in
            try (file, Data(contentsOf: fixture.bundleURL.appendingPathComponent(file.rawValue)))
        })
        var factoryCalls = 0
        let session = try PendantCaptureSession(
            rootDirectory: fixture.root,
            preferences: PendantPreferences(defaults: makeDefaults()),
            importerFactory: { _, _ in
                factoryCalls += 1
                return UnexpectedPendantImporter()
            }
        )

        let batch = try await session.importAll { _ in }

        XCTAssertEqual(factoryCalls, 0)
        XCTAssertEqual(batch.recordings.count, 1)
        XCTAssertEqual(batch.completionState, .clean)
        let promotedManifest = try manifest(at: fixture.bundleURL)
        XCTAssertEqual(promotedManifest.completionState, .clean)
        XCTAssertTrue(promotedManifest.warnings.isEmpty)
        for (file, bytes) in evidenceBytes {
            XCTAssertEqual(
                try Data(contentsOf: fixture.bundleURL.appendingPathComponent(file.rawValue)),
                bytes,
                "promotion changed durable evidence in \(file.rawValue)"
            )
        }
        _ = try BundleVerifier().verifiedPendantCleanupAuthorization(
            fixture.bundleURL,
            originalStorageState: onePageStorageState(),
            expectedOrderedSourceKeys: batch.recordings.map(\.sourceKey)
        )
    }

    @MainActor
    func testCompleteInterruptedDiagnosticOnlyCapturePromotesAndReturnsEmptyBatch() async throws {
        var diagnosticField = WireWriter()
        try diagnosticField.appendFixed32(
            fieldNumber: 77,
            value: Data([0xDE, 0xAD, 0xBE, 0xEF])
        )
        var rawPage = WireWriter()
        try rawPage.appendVarint(fieldNumber: 1, value: 123_456)
        try rawPage.appendBytes(fieldNumber: 3, value: diagnosticField.data)
        let fixture = try await makeInterruptedCapture(
            storageState: onePageStorageState(),
            pages: [FlashPage(
                index: 100,
                session: 7,
                sequence: 1,
                timestampMilliseconds: 123_456,
                markers: .init(),
                rawData: rawPage.data,
                opusFrames: [],
                classification: .diagnostic
            )]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = try PendantCaptureSession(
            rootDirectory: fixture.root,
            preferences: PendantPreferences(defaults: makeDefaults()),
            importerFactory: { _, _ in UnexpectedPendantImporter() }
        )

        let batch = try await session.importAll { _ in }

        XCTAssertEqual(batch.completionState, .clean)
        XCTAssertTrue(batch.recordings.isEmpty)
        XCTAssertEqual(try manifest(at: fixture.bundleURL).completionState, .clean)
    }

    @MainActor
    func testFinalizationFailureRecoversCompleteLocalCopyInSameCallAndKeepsFailureHistory() async throws {
        for stage in [
            PendantImportFinalizationStage.stoppingTransport,
            .sealingCapture,
        ] {
            let fixture = try await makeInterruptedCapture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let storageState = StorageState(
                oldestFlashPage: 100,
                newestFlashPage: 101,
                currentStorageSession: 7,
                freeCapturePages: 99,
                totalCapturePages: 100
            )
            let batch = try PendantEncodedImportBatch(
                bundleURL: fixture.bundleURL,
                peripheralIdentifier: fixture.peripheral,
                opaqueDiagnostics: .empty,
                recordings: [],
                captureID: fixture.captureID,
                storageState: storageState,
                resolvedPageRange: StoragePageRange(resolving: storageState),
                completionState: .clean
            )
            let processor = FinalizationRecoveryLocalProcessor(batch: batch)
            let technicalError = PendantTechnicalError(
                typeName: "ShutdownFailure",
                domain: "tests.finalization",
                code: 74,
                localizedMessage: "shutdown bookkeeping failed",
                reflectedMessage: "ShutdownFailure.bookkeeping"
            )
            let importer = FinalizationFailingPendantImporter(
                stage: stage,
                error: technicalError
            )
            let historyStore = PendantImportFailureHistoryStore(rootDirectory: fixture.root)
            let session = try PendantCaptureSession(
                rootDirectory: fixture.root,
                preferences: PendantPreferences(defaults: makeDefaults()),
                failureHistoryStore: historyStore,
                localProcessor: processor,
                importerFactory: { _, _ in importer }
            )

            let recovered = try await session.importAll { _ in }
            try await session.finishSubmission()
            let recoveryCount = await processor.recoveryCount
            let retainedSidecar = try await PendantActiveImportSidecarStore(
                rootDirectory: fixture.root
            ).load()

            XCTAssertEqual(recovered.captureID, fixture.captureID)
            XCTAssertEqual(recovered.completionState, .clean)
            XCTAssertEqual(importer.importCount, 1)
            XCTAssertEqual(recoveryCount, 2)
            XCTAssertNil(retainedSidecar)
            let history = try await historyStore.entries()
            XCTAssertEqual(history.count, 1)
            XCTAssertEqual(history[0].captureID, fixture.captureID)
            XCTAssertEqual(history[0].bundleName, fixture.bundleURL.lastPathComponent)
            XCTAssertEqual(history[0].stage, stage)
            XCTAssertEqual(history[0].typeName, "ShutdownFailure")
            XCTAssertEqual(history[0].domain, "tests.finalization")
            XCTAssertEqual(history[0].code, 74)
            XCTAssertEqual(history[0].localizedMessage, "shutdown bookkeeping failed")
            XCTAssertEqual(history[0].reflectedMessage, "ShutdownFailure.bookkeeping")
        }
    }

    @MainActor
    func testSubmissionKeepsSidecarWhenPermanentFailureHistoryCannotBeWritten() async throws {
        let fixture = try await makeInterruptedCapture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = try PendantCaptureSession(
            rootDirectory: fixture.root,
            preferences: PendantPreferences(defaults: makeDefaults()),
            failureHistoryStore: FailingPendantImportFailureHistoryStore(),
            importerFactory: { _, _ in UnexpectedPendantImporter() }
        )
        let failure = PendantImportTechnicalFailure(
            error: NonDestructivePendantImportError.finalizationFailed(
                stage: .stoppingTransport,
                error: PendantTechnicalError(
                    typeName: "StopFailure",
                    domain: "tests.history",
                    code: 5,
                    localizedMessage: "history unavailable",
                    reflectedMessage: "StopFailure.historyUnavailable"
                )
            ),
            timestamp: Date(timeIntervalSince1970: 1_786_272_000)
        )
        await session.recordTechnicalFailure(failure)

        do {
            try await session.finishSubmission()
            XCTFail("expected permanent history write failure")
        } catch {
            XCTAssertEqual(error as? PendantImportTestError, .stopped)
        }

        let retained = try await PendantActiveImportSidecarStore(
            rootDirectory: fixture.root
        ).load()
        XCTAssertEqual(retained?.lastFailure, failure)
    }

    @MainActor
    func testCoordinatorDoesNotOverwriteUnarchivedImportFailure() async throws {
        let fixture = try await makeCleanCapture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = try PendantCaptureSession(
            rootDirectory: fixture.root,
            preferences: PendantPreferences(defaults: makeDefaults()),
            failureHistoryStore: FailingPendantImportFailureHistoryStore(),
            importerFactory: { _, _ in UnexpectedPendantImporter() }
        )
        let originalFailure = PendantImportTechnicalFailure(
            error: NonDestructivePendantImportError.finalizationFailed(
                stage: .stoppingTransport,
                error: PendantTechnicalError(
                    typeName: "OriginalStopFailure",
                    domain: "tests.history",
                    code: 74,
                    localizedMessage: "original transport stop failed",
                    reflectedMessage: "OriginalStopFailure.transport"
                )
            ),
            timestamp: Date(timeIntervalSince1970: 1_786_272_000)
        )
        await session.recordTechnicalFailure(originalFailure)
        let coordinator = try PendantImportCoordinator(
            session: session,
            registrar: AlwaysRegisteringPendantRegistrar(),
            preferences: PendantPreferences(defaults: makeDefaults())
        )

        await coordinator.importRecordings()

        guard case .failed = coordinator.state else {
            return XCTFail("expected failure-history persistence to stop submission finalization")
        }
        let retained = try await PendantActiveImportSidecarStore(
            rootDirectory: fixture.root
        ).load()
        XCTAssertEqual(retained?.lastFailure, originalFailure)
    }

    @MainActor
    func testExplicitImportAdoptsGhostReceiptAndRecoversWithoutBluetooth() async throws {
        let fixture = try await makeGhostReceiptFixture()
        defer { try? FileManager.default.removeItem(at: fixture.capture.root) }
        var importerFactoryCalls = 0
        let session = try PendantCaptureSession(
            rootDirectory: fixture.capture.root,
            preferences: PendantPreferences(defaults: makeDefaults()),
            importerFactory: { _, _ in
                importerFactoryCalls += 1
                return UnexpectedPendantImporter()
            }
        )
        let registrar = CountingPendantRegistrar()
        let coordinator = try PendantImportCoordinator(
            session: session,
            registrar: registrar,
            preferences: PendantPreferences(defaults: makeDefaults()),
            receiptStore: fixture.receiptStore
        )

        await coordinator.prepareForLaunch()
        XCTAssertTrue(coordinator.hasResumableImport)
        await coordinator.importRecordings()

        XCTAssertEqual(importerFactoryCalls, 0)
        XCTAssertEqual(registrar.registrationCount, fixture.batch.recordings.count)
        XCTAssertEqual(
            try fixture.receiptStore.snapshot(captureID: fixture.capture.captureID)?.completionState,
            .clean
        )
        XCTAssertEqual(try manifest(at: fixture.capture.bundleURL).completionState, .clean)
        _ = try BundleVerifier().verifiedPendantCleanupAuthorization(
            fixture.capture.bundleURL,
            originalStorageState: fixture.batch.storageState,
            expectedOrderedSourceKeys: fixture.batch.recordings.map(\.sourceKey)
        )
        XCTAssertEqual(
            coordinator.state,
            .completed(
                imported: fixture.batch.recordings.count,
                alreadyImported: 0,
                opaqueDiagnostics: fixture.batch.opaqueDiagnostics
            )
        )
    }

    @MainActor
    func testReceiptOnlyPromotesEvidenceIdenticalInterruptedBatchToClean() async throws {
        let fixture = try await makeGhostReceiptFixture()
        defer { try? FileManager.default.removeItem(at: fixture.capture.root) }
        let original = try XCTUnwrap(fixture.batch.recordings.first)
        let changedSourceKey = original.sourceKey == String(repeating: "0", count: 64)
            ? String(repeating: "1", count: 64)
            : String(repeating: "0", count: 64)
        let changedRecording = EncodedPendantRecording(
            sourceKey: changedSourceKey,
            oggOpus: original.oggOpus,
            audioSHA256: original.audioSHA256,
            packetCount: original.packetCount,
            durationMilliseconds: original.durationMilliseconds,
            recordedAtMilliseconds: original.recordedAtMilliseconds
        )
        let mismatched = try PendantEncodedImportBatch(
            bundleURL: fixture.batch.bundleURL,
            peripheralIdentifier: fixture.batch.peripheralIdentifier,
            opaqueDiagnostics: fixture.batch.opaqueDiagnostics,
            recordings: [changedRecording],
            captureID: fixture.batch.captureID,
            storageState: fixture.batch.storageState,
            resolvedPageRange: fixture.batch.resolvedPageRange,
            completionState: .clean
        )

        XCTAssertThrowsError(try fixture.receiptStore.upsert(batch: mismatched)) { error in
            XCTAssertEqual(error as? PendantImportReceiptError, .evidenceMismatch)
        }
        XCTAssertEqual(
            try fixture.receiptStore.snapshot(captureID: fixture.capture.captureID)?.completionState,
            .interrupted
        )

        let promoted = try PendantEncodedImportBatch(
            bundleURL: fixture.batch.bundleURL,
            peripheralIdentifier: fixture.batch.peripheralIdentifier,
            opaqueDiagnostics: fixture.batch.opaqueDiagnostics,
            recordings: fixture.batch.recordings,
            captureID: fixture.batch.captureID,
            storageState: fixture.batch.storageState,
            resolvedPageRange: fixture.batch.resolvedPageRange,
            completionState: .clean
        )
        try fixture.receiptStore.upsert(batch: promoted)
        XCTAssertEqual(
            try fixture.receiptStore.snapshot(captureID: fixture.capture.captureID)?.completionState,
            .clean
        )
    }

    @MainActor
    func testCleanedGhostReceiptIsNotAdopted() async throws {
        let fixture = try await makeGhostReceiptFixture()
        defer { try? FileManager.default.removeItem(at: fixture.capture.root) }
        try fixture.receiptStore.updateDisposition(
            captureID: fixture.capture.captureID,
            to: .cleaned
        )
        var importerFactoryCalls = 0
        let session = try PendantCaptureSession(
            rootDirectory: fixture.capture.root,
            preferences: PendantPreferences(defaults: makeDefaults()),
            importerFactory: { _, _ in
                importerFactoryCalls += 1
                return StoppingPendantImporter()
            }
        )
        let coordinator = try PendantImportCoordinator(
            session: session,
            registrar: CountingPendantRegistrar(),
            preferences: PendantPreferences(defaults: makeDefaults()),
            receiptStore: fixture.receiptStore
        )

        await coordinator.prepareForLaunch()
        XCTAssertFalse(coordinator.hasResumableImport)
        await coordinator.importRecordings()

        XCTAssertEqual(importerFactoryCalls, 1)
        guard case .failed = coordinator.state else {
            return XCTFail("expected a new-copy attempt instead of cleaned receipt adoption")
        }
    }

    @MainActor
    func testStartFreshBypassesGhostReceiptAdoption() async throws {
        let fixture = try await makeGhostReceiptFixture()
        defer { try? FileManager.default.removeItem(at: fixture.capture.root) }
        var importerFactoryCalls = 0
        let session = try PendantCaptureSession(
            rootDirectory: fixture.capture.root,
            preferences: PendantPreferences(defaults: makeDefaults()),
            importerFactory: { _, _ in
                importerFactoryCalls += 1
                return StoppingPendantImporter()
            }
        )
        let coordinator = try PendantImportCoordinator(
            session: session,
            registrar: CountingPendantRegistrar(),
            preferences: PendantPreferences(defaults: makeDefaults()),
            receiptStore: fixture.receiptStore
        )

        await coordinator.prepareForLaunch()
        XCTAssertTrue(coordinator.hasResumableImport)
        await coordinator.startFreshCopy()

        XCTAssertEqual(importerFactoryCalls, 1)
        guard case .failed = coordinator.state else {
            return XCTFail("expected Start Fresh to bypass retained receipt adoption")
        }
    }

    @MainActor
    func testInterruptedCaptureMissingStorageStateFailsWithoutBluetooth() async throws {
        let fixture = try await makeInterruptedCapture(
            storageState: onePageStorageState(),
            pages: [flashPage()]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let sidecar = PendantActiveImportSidecarStore(rootDirectory: fixture.root)
        let loadedSidecar = try await sidecar.load()
        let saved = try XCTUnwrap(loadedSidecar)
        try await sidecar.save(PendantActiveImport(
            bundleName: saved.bundleName,
            captureID: saved.captureID,
            peripheralIdentifier: saved.peripheralIdentifier
        ))
        var factoryCalls = 0
        let session = try PendantCaptureSession(
            rootDirectory: fixture.root,
            preferences: PendantPreferences(defaults: makeDefaults()),
            importerFactory: { _, _ in
                factoryCalls += 1
                return UnexpectedPendantImporter()
            }
        )

        do {
            _ = try await session.importAll { _ in }
            XCTFail("expected missing storage state")
        } catch {
            XCTAssertEqual(error as? PendantCaptureSessionError, .missingStorageState)
        }

        XCTAssertEqual(factoryCalls, 0)
    }

    @MainActor
    func testInterruptedCaptureMissingTargetPageConstructsBluetoothImporter() async throws {
        let fixture = try await makeInterruptedCapture(
            storageState: onePageStorageState(),
            pages: []
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let manifestBytes = try Data(
            contentsOf: fixture.bundleURL.appendingPathComponent(CaptureBundleFile.manifest.rawValue)
        )
        var factoryCalls = 0
        let session = try PendantCaptureSession(
            rootDirectory: fixture.root,
            preferences: PendantPreferences(defaults: makeDefaults()),
            importerFactory: { _, _ in
                factoryCalls += 1
                return StoppingPendantImporter()
            }
        )

        do {
            _ = try await session.importAll { _ in }
            XCTFail("expected Bluetooth importer to stop")
        } catch {
            XCTAssertEqual(error as? PendantImportTestError, .stopped)
        }

        XCTAssertEqual(factoryCalls, 1)
        XCTAssertEqual(
            try Data(
                contentsOf: fixture.bundleURL.appendingPathComponent(
                    CaptureBundleFile.manifest.rawValue
                )
            ),
            manifestBytes
        )
    }

    @MainActor
    func testBluetoothCompletionCarriesExactBundleAndSameVerifiedOpaqueSummary() async throws {
        let fixture = try await makeCleanCapture()
        let sessionRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
            "limitlesser-bluetooth-session-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        defer {
            try? FileManager.default.removeItem(at: fixture.root)
            try? FileManager.default.removeItem(at: sessionRoot)
        }
        let capture = try BundleVerifier().verifiedFlashCapture(fixture.bundleURL)
        let storageState = onePageStorageState()
        let packageBatch = try NonDestructivePendantImportBatch(
            bundleURL: fixture.bundleURL,
            captureID: fixture.captureID,
            peripheralIdentifier: fixture.peripheral,
            storageState: storageState,
            resolvedPageRange: StoragePageRange(resolving: storageState),
            recordings: RecordingSessionExtractor().extract(capture),
            opaqueDiagnostics: capture.opaqueDiagnostics
        )
        let importer = SuccessfulPendantImporter(batch: packageBatch)
        let session = try PendantCaptureSession(
            rootDirectory: sessionRoot,
            preferences: PendantPreferences(defaults: makeDefaults()),
            importerFactory: { _, _ in importer }
        )

        let batch = try await session.importAll { _ in }

        XCTAssertEqual(batch.bundleURL, fixture.bundleURL)
        XCTAssertEqual(batch.opaqueDiagnostics, expectedOpaqueDiagnostics)
        XCTAssertEqual(batch.recordings.count, 1)
    }

    @MainActor
    func testCleanCaptureAcrossHistoricalStorageSessionsResumesLocally() async throws {
        let storage = StorageState(
            oldestFlashPage: 100,
            newestFlashPage: 102,
            currentStorageSession: 7,
            freeCapturePages: 98,
            totalCapturePages: 100
        )
        let fixture = try await makeCleanCapture(
            storageState: storage,
            pages: [
                flashPage(index: 100, session: 6, sequence: 1, fill: 0x06),
                flashPage(index: 101, session: 7, sequence: 2, fill: 0x07),
            ]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = try PendantCaptureSession(
            rootDirectory: fixture.root,
            preferences: PendantPreferences(defaults: makeDefaults()),
            importerFactory: { _, _ in UnexpectedPendantImporter() }
        )

        let batch = try await session.importAll { _ in }

        XCTAssertEqual(batch.peripheralIdentifier, fixture.peripheral)
        XCTAssertEqual(batch.recordings.map(\.packetCount), [1, 1])
        XCTAssertEqual(batch.recordings.map(\.durationMilliseconds), [20, 20])
        XCTAssertEqual(Set(batch.recordings.map(\.sourceKey)).count, 2)
        XCTAssertTrue(batch.recordings.allSatisfy { $0.sourceKey.count == 64 })
    }

    @MainActor
    func testInterruptedFirstUseResumeUsesSidecarPeripheralForBluetooth() async throws {
        let fixture = try await makeInterruptedCapture(
            storageState: onePageStorageState(),
            pages: []
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let preferences = try PendantPreferences(defaults: makeDefaults())
        var receivedIdentifier: UUID?
        let session = PendantCaptureSession(
            rootDirectory: fixture.root,
            preferences: preferences,
            importerFactory: { _, identifier in
                receivedIdentifier = identifier
                return StoppingPendantImporter()
            }
        )

        do {
            _ = try await session.importAll { _ in }
            XCTFail("expected test importer to stop")
        } catch {
            XCTAssertEqual(error as? PendantImportTestError, .stopped)
        }

        XCTAssertNil(preferences.knownPeripheralIdentifier)
        XCTAssertEqual(receivedIdentifier, fixture.peripheral)
    }

    @MainActor
    func testInterruptedResumeRejectsConflictingSavedPeripheralBeforeBluetooth() async throws {
        let fixture = try await makeInterruptedCapture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let preferences = try PendantPreferences(defaults: makeDefaults())
        let conflictingPeripheral = try XCTUnwrap(
            UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")
        )
        preferences.rememberVerifiedPeripheral(conflictingPeripheral)
        var factoryCalls = 0
        let session = PendantCaptureSession(
            rootDirectory: fixture.root,
            preferences: preferences,
            importerFactory: { _, _ in
                factoryCalls += 1
                return StoppingPendantImporter()
            }
        )

        do {
            _ = try await session.importAll { _ in }
            XCTFail("expected peripheral conflict")
        } catch {
            XCTAssertEqual(
                error as? PendantCaptureSessionError,
                .localCaptureIdentityMismatch
            )
        }

        XCTAssertEqual(factoryCalls, 0)
    }

    @MainActor
    func testCleanLocalResumeRejectsVerifiedManifestPreferenceConflict() async throws {
        let fixture = try await makeCleanCapture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try await rewriteSidecar(for: fixture, peripheralIdentifier: nil)
        let conflictingPeripheral = try XCTUnwrap(
            UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")
        )
        let preferences = try PendantPreferences(defaults: makeDefaults())
        preferences.rememberVerifiedPeripheral(conflictingPeripheral)
        let session = PendantCaptureSession(
            rootDirectory: fixture.root,
            preferences: preferences,
            importerFactory: { _, _ in UnexpectedPendantImporter() }
        )

        do {
            _ = try await session.importAll { _ in }
            XCTFail("expected clean manifest identity conflict")
        } catch {
            XCTAssertEqual(
                error as? PendantCaptureSessionError,
                .localCaptureIdentityMismatch
            )
        }
    }

    @MainActor
    func testCleanLocalImportRejectsSecondDirectImport() async throws {
        let fixture = try await makeActiveImportFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let processor = BlockingPendantLocalProcessor(batch: testEncodedBatch(
            bundleURL: fixture.root.appendingPathComponent("blocking.pendantcapture"),
            peripheralIdentifier: fixture.peripheral,
            opaqueDiagnostics: .empty,
            recordings: []
        ))
        let session = try PendantCaptureSession(
            rootDirectory: fixture.root,
            preferences: PendantPreferences(defaults: makeDefaults()),
            localProcessor: processor,
            importerFactory: { _, _ in UnexpectedPendantImporter() }
        )
        let firstImport = Task { try await session.importAll { _ in } }
        await processor.waitUntilRecoveryStarted()

        do {
            _ = try await session.importAll { _ in }
            XCTFail("expected concurrent import rejection")
        } catch {
            XCTAssertEqual(
                error as? NonDestructivePendantImportError,
                .alreadyImporting
            )
        }

        await processor.completeRecovery()
        _ = try await firstImport.value
    }

    @MainActor
    func testCleanLocalImportBlocksSidecarClearsUntilOperationFinishes() async throws {
        let fixture = try await makeActiveImportFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let processor = BlockingPendantLocalProcessor(batch: testEncodedBatch(
            bundleURL: fixture.root.appendingPathComponent("blocking.pendantcapture"),
            peripheralIdentifier: fixture.peripheral,
            opaqueDiagnostics: .empty,
            recordings: []
        ))
        let session = try PendantCaptureSession(
            rootDirectory: fixture.root,
            preferences: PendantPreferences(defaults: makeDefaults()),
            localProcessor: processor,
            importerFactory: { _, _ in UnexpectedPendantImporter() }
        )
        let firstImport = Task { try await session.importAll { _ in } }
        await processor.waitUntilRecoveryStarted()

        for clear in [session.finishSubmission, session.startFreshCopy] {
            do {
                try await clear()
                XCTFail("expected sidecar clear rejection")
            } catch {
                XCTAssertEqual(
                    error as? NonDestructivePendantImportError,
                    .alreadyImporting
                )
            }
        }
        let retainedAfterRejectedClears = try await PendantActiveImportSidecarStore(
            rootDirectory: fixture.root
        ).load()
        XCTAssertNotNil(retainedAfterRejectedClears)

        await processor.completeRecovery()
        _ = try await firstImport.value
    }

    @MainActor
    func testSidecarClearBlocksDirectImportUntilClearFinishes() async throws {
        let fixture = try await makeActiveImportFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let blockingStore = BlockingClearSidecarStore(
            delegate: PendantActiveImportSidecarStore(rootDirectory: fixture.root)
        )
        let session = try PendantCaptureSession(
            rootDirectory: fixture.root,
            preferences: PendantPreferences(defaults: makeDefaults()),
            sidecarStore: blockingStore,
            importerFactory: { _, _ in UnexpectedPendantImporter() }
        )
        let clearTask = Task { try await session.startFreshCopy() }
        await blockingStore.waitUntilClearStarted()

        do {
            _ = try await session.importAll { _ in }
            XCTFail("expected import rejection during sidecar clear")
        } catch {
            XCTAssertEqual(
                error as? NonDestructivePendantImportError,
                .alreadyImporting
            )
        }

        await blockingStore.completeClear()
        try await clearTask.value
    }

    @MainActor
    func testDirectSessionCancelDuringLocalProcessingPreservesSidecar() async throws {
        let fixture = try await makeActiveImportFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let processor = BlockingPendantLocalProcessor(batch: testEncodedBatch(
            bundleURL: fixture.root.appendingPathComponent("blocking.pendantcapture"),
            peripheralIdentifier: fixture.peripheral,
            opaqueDiagnostics: .empty,
            recordings: []
        ))
        let session = try PendantCaptureSession(
            rootDirectory: fixture.root,
            preferences: PendantPreferences(defaults: makeDefaults()),
            localProcessor: processor,
            importerFactory: { _, _ in UnexpectedPendantImporter() }
        )
        let importTask = Task { try await session.importAll { _ in } }
        await processor.waitUntilRecoveryStarted()

        session.cancel()
        await processor.completeRecovery()

        do {
            _ = try await importTask.value
            XCTFail("expected cancelled local import")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let retainedAfterCancel = try await PendantActiveImportSidecarStore(
            rootDirectory: fixture.root
        ).load()
        XCTAssertNotNil(retainedAfterCancel)
    }

    @MainActor
    func testCancellationAfterLocalValidationPreventsLaterProcessing() async throws {
        let fixture = try await makeActiveImportFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let processor = PostValidationCancellationProcessor()
        let session = try PendantCaptureSession(
            rootDirectory: fixture.root,
            preferences: PendantPreferences(defaults: makeDefaults()),
            localProcessor: processor,
            importerFactory: { _, _ in UnexpectedPendantImporter() }
        )
        let importTask = Task { try await session.importAll { _ in } }
        await processor.waitUntilValidated()

        session.cancel()
        await processor.continueAfterCancellation()

        do {
            _ = try await importTask.value
            XCTFail("expected cancelled import")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let didProcessAfterValidation = await processor.didProcessAfterValidation
        XCTAssertFalse(didProcessAfterValidation)
    }

    @MainActor
    func testButtonEvidenceExporterRequiresCleanCaptureWithVerifiedCandidates() async throws {
        let cleanCapture = try await makeCleanCapture()
        defer { try? FileManager.default.removeItem(at: cleanCapture.root) }

        XCTAssertNil(try PendantButtonEvidenceReportExporter.verifiedReport(from: cleanCapture.bundleURL))

        let interruptedCapture = try await makeInterruptedCapture()
        defer { try? FileManager.default.removeItem(at: interruptedCapture.root) }

        XCTAssertNil(
            try PendantButtonEvidenceReportExporter.verifiedReport(from: interruptedCapture.bundleURL)
        )

        let candidateCapture = try await makeCleanCapture(
            storageState: onePageStorageState(),
            pages: [buttonEvidenceFlashPage()]
        )
        defer { try? FileManager.default.removeItem(at: candidateCapture.root) }

        XCTAssertNotNil(
            try PendantButtonEvidenceReportExporter.verifiedReport(from: candidateCapture.bundleURL)
        )
    }

    private struct CaptureFixture {
        let root: URL
        let bundleURL: URL
        let captureID: UUID
        let peripheral: UUID
        let metadata: CaptureMetadata
    }

    private struct BaseCaptureFixture {
        let root: URL
        let peripheral: UUID
        let metadata: CaptureMetadata
    }

    private struct GhostReceiptFixture {
        let capture: CaptureFixture
        let batch: PendantEncodedImportBatch
        let receiptStore: PendantImportReceiptStore
    }

    @MainActor
    private func makeGhostReceiptFixture() async throws -> GhostReceiptFixture {
        let storageState = onePageStorageState()
        let capture = try await makeInterruptedCapture(
            storageState: storageState,
            pages: [flashPage()]
        )
        let verified = try BundleVerifier().verifiedFlashCapture(capture.bundleURL)
        let encoded = try RecordingSessionExtractor().extract(verified).map {
            try PendantRecordingAudioEncoder().encode($0)
        }
        let batch = try PendantEncodedImportBatch(
            bundleURL: capture.bundleURL,
            peripheralIdentifier: capture.peripheral,
            opaqueDiagnostics: verified.opaqueDiagnostics,
            recordings: encoded,
            captureID: capture.captureID,
            storageState: storageState,
            resolvedPageRange: StoragePageRange(resolving: storageState),
            completionState: .interrupted
        )
        let receiptStore = try PendantImportReceiptStore(
            container: StoreSupport.container(inMemory: true),
            applicationSupportDirectory: capture.root
        )
        try receiptStore.upsert(batch: batch)
        try await PendantActiveImportSidecarStore(rootDirectory: capture.root).clear()
        return GhostReceiptFixture(
            capture: capture,
            batch: batch,
            receiptStore: receiptStore
        )
    }

    @MainActor
    private func makeInterruptedCapture() async throws -> CaptureFixture {
        let fixture = baseFixture()
        let store = PendantCaptureStore(
            rootDirectory: fixture.root,
            metadata: fixture.metadata
        )
        let activation = try await store.activate()
        try await store.journal(journalEvent(
            sequence: 0,
            peripheral: fixture.peripheral
        ))
        _ = try await store.close(.interrupted)
        return CaptureFixture(
            root: fixture.root,
            bundleURL: activation.bundleURL,
            captureID: activation.captureID,
            peripheral: fixture.peripheral,
            metadata: fixture.metadata
        )
    }

    @MainActor
    private func makeInterruptedCapture(
        storageState: StorageState,
        pages: [FlashPage]
    ) async throws -> CaptureFixture {
        let fixture = baseFixture()
        let store = PendantCaptureStore(
            rootDirectory: fixture.root,
            metadata: fixture.metadata
        )
        let activation = try await store.activate()
        try await store.journal(journalEvent(
            sequence: 0,
            peripheral: fixture.peripheral
        ))
        try await store.journal(storageNotificationEvent(
            sequence: 1,
            peripheral: fixture.peripheral,
            storageState: storageState
        ))
        try await store.prepareFlashDrain(storageState: storageState)
        for page in pages {
            _ = try await store.persist(page: page)
        }
        _ = try await store.close(.interrupted)
        return CaptureFixture(
            root: fixture.root,
            bundleURL: activation.bundleURL,
            captureID: activation.captureID,
            peripheral: fixture.peripheral,
            metadata: fixture.metadata
        )
    }

    private func manifest(at bundleURL: URL) throws -> CaptureManifest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(
            CaptureManifest.self,
            from: Data(contentsOf: bundleURL.appendingPathComponent("manifest.json"))
        )
    }

    @MainActor
    private func makeCleanCapture() async throws -> CaptureFixture {
        var opaqueFields = WireWriter()
        try opaqueFields.appendFixed32(
            fieldNumber: 77,
            value: Data([0xDE, 0xAD, 0xBE, 0xEF])
        )
        return try await makeCleanCapture(
            storageState: onePageStorageState(),
            pages: [flashPage(wrapperExtraFields: opaqueFields.data)]
        )
    }

    @MainActor
    private func makeCleanCapture(
        storageState: StorageState,
        pages: [FlashPage]
    ) async throws -> CaptureFixture {
        let fixture = baseFixture()
        let store = PendantCaptureStore(
            rootDirectory: fixture.root,
            metadata: fixture.metadata
        )
        let activation = try await store.activate()
        try await store.journal(journalEvent(
            sequence: 0,
            peripheral: fixture.peripheral
        ))
        try await store.journal(storageNotificationEvent(
            sequence: 1,
            peripheral: fixture.peripheral,
            storageState: storageState
        ))
        try await store.prepareFlashDrain(storageState: storageState)
        for page in pages {
            _ = try await store.persist(page: page)
        }
        _ = try await store.close(.clean)
        return CaptureFixture(
            root: fixture.root,
            bundleURL: activation.bundleURL,
            captureID: activation.captureID,
            peripheral: fixture.peripheral,
            metadata: fixture.metadata
        )
    }

    private func baseFixture() -> BaseCaptureFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "limitlesser-capture-store-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        let peripheral = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        return BaseCaptureFixture(
            root: root,
            peripheral: peripheral,
            metadata: CaptureMetadata(
                applicationBuild: "tests",
                platformVersion: "test-os",
                peripheralIdentifier: nil,
                protocolAssumptions: ["non-destructive import"]
            )
        )
    }

    @MainActor
    private func rewriteSidecar(
        for fixture: CaptureFixture,
        peripheralIdentifier: UUID?
    ) async throws {
        let store = PendantActiveImportSidecarStore(rootDirectory: fixture.root)
        let loaded = try await store.load()
        let saved = try XCTUnwrap(loaded)
        try await store.save(PendantActiveImport(
            bundleName: saved.bundleName,
            captureID: saved.captureID,
            peripheralIdentifier: peripheralIdentifier,
            storageState: saved.storageState
        ))
    }

    private func rewriteManifestPeripheralToNil(in bundleURL: URL) throws {
        let manifestURL = bundleURL.appendingPathComponent("manifest.json")
        let data = try Data(contentsOf: manifestURL)
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var metadata = object["metadata"] as? [String: Any] else {
            return XCTFail("expected manifest object")
        }
        metadata.removeValue(forKey: "peripheralIdentifier")
        object["metadata"] = metadata
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            .write(to: manifestURL, options: .atomic)
    }

    private func journalEvent(sequence: UInt64, peripheral: UUID) -> BLEJournalEvent {
        BLEJournalEvent(
            sequence: sequence,
            kind: .connected,
            monotonicNanoseconds: sequence + 1,
            wallMilliseconds: 1_786_272_000_000 + Int64(sequence),
            peripheralIdentifier: peripheral
        )
    }

    private func storageNotificationEvent(
        sequence: UInt64,
        peripheral: UUID,
        storageState: StorageState
    ) throws -> BLEJournalEvent {
        var state = WireWriter()
        try state.appendVarint(fieldNumber: 1, value: UInt64(storageState.oldestFlashPage))
        try state.appendVarint(fieldNumber: 2, value: UInt64(storageState.newestFlashPage))
        try state.appendVarint(fieldNumber: 3, value: UInt64(storageState.currentStorageSession))
        try state.appendVarint(fieldNumber: 4, value: UInt64(storageState.freeCapturePages))
        try state.appendVarint(fieldNumber: 5, value: UInt64(storageState.totalCapturePages))
        var deviceStatus = WireWriter()
        try deviceStatus.appendBytes(fieldNumber: 5, value: state.data)
        var payload = WireWriter()
        try payload.appendBytes(fieldNumber: 5, value: deviceStatus.data)
        var fragment = WireWriter()
        try fragment.appendVarint(fieldNumber: 1, value: sequence + 1)
        try fragment.appendVarint(fieldNumber: 3, value: 1)
        try fragment.appendBytes(fieldNumber: 4, value: payload.data)
        return BLEJournalEvent(
            sequence: sequence,
            kind: .notification,
            monotonicNanoseconds: sequence + 1,
            wallMilliseconds: 1_786_272_000_000 + Int64(sequence),
            peripheralIdentifier: peripheral,
            characteristicUUID: PendantUUIDs.rx,
            payload: fragment.data
        )
    }

    private func onePageStorageState() -> StorageState {
        StorageState(
            oldestFlashPage: 100,
            newestFlashPage: 101,
            currentStorageSession: 7,
            freeCapturePages: 99,
            totalCapturePages: 100
        )
    }

    private func flashPage(wrapperExtraFields: Data = Data()) throws -> FlashPage {
        let frames = [validOpusPacket(fill: 0x01), validOpusPacket(fill: 0x02)]
        return try flashPage(
            index: 100,
            session: 7,
            sequence: 1,
            timestampMilliseconds: 123_456,
            frames: frames,
            wrapperExtraFields: wrapperExtraFields
        )
    }

    private func buttonEvidenceFlashPage() throws -> FlashPage {
        var envelope = WireWriter()
        try envelope.appendVarint(fieldNumber: 1, value: 2)
        var wrapperExtraFields = WireWriter()
        try wrapperExtraFields.appendBytes(fieldNumber: 3, value: envelope.data)
        return try flashPage(wrapperExtraFields: wrapperExtraFields.data)
    }

    private func groupingRepairFlashPages() throws -> [FlashPage] {
        try [
            groupingRepairFlashPage(
                index: 100,
                frames: [0x01, 0x02],
                physicalToggleOrdinal: 17
            ),
            groupingRepairFlashPage(
                index: 101,
                frames: [0x03, 0x04]
            ),
            groupingRepairFlashPage(
                index: 102,
                frames: [0x05, 0x06],
                physicalToggleOrdinal: 18
            ),
        ]
    }

    private func groupingRepairFlashPage(
        index: Int,
        frames: [UInt8],
        physicalToggleOrdinal: UInt64? = nil
    ) throws -> FlashPage {
        let timestamp = UInt64(1_786_391_070_000 + (index - 100) * 1000)
        var page = WireWriter()
        try page.appendVarint(fieldNumber: 1, value: timestamp)
        try page.appendVarint(fieldNumber: 2, value: 1)

        if let physicalToggleOrdinal, !physicalToggleOrdinal.isMultiple(of: 2) {
            try page.appendBytes(
                fieldNumber: 3,
                value: physicalToggleWrapper(ordinal: physicalToggleOrdinal)
            )
        }

        if let physicalToggleOrdinal,
           physicalToggleOrdinal.isMultiple(of: 2),
           let trailingFrame = frames.last {
            try page.appendBytes(
                fieldNumber: 3,
                value: recordingWrapper(frames: Array(frames.dropLast()), includeStop: false)
            )
            try page.appendBytes(
                fieldNumber: 3,
                value: physicalToggleWrapper(ordinal: physicalToggleOrdinal)
            )
            try page.appendBytes(
                fieldNumber: 3,
                value: recordingWrapper(frames: [trailingFrame], includeStart: false)
            )
        } else {
            try page.appendBytes(
                fieldNumber: 3,
                value: recordingWrapper(frames: frames)
            )
        }

        let parsed = try PendantPayloadDecoder.persistedFlashPage(
            from: page.data,
            index: index,
            session: 7,
            sequence: index,
            profile: .nonDestructiveImport
        )
        return FlashPage(
            index: index,
            session: 7,
            sequence: index,
            timestampMilliseconds: parsed.timestampMilliseconds,
            markers: parsed.markers,
            rawData: page.data,
            opusFrames: parsed.opusFrames,
            classification: parsed.classification
        )
    }

    private func recordingWrapper(
        frames: [UInt8],
        includeStart: Bool = true,
        includeStop: Bool = true
    ) throws -> Data {
        var audio = WireWriter()
        if includeStart {
            try audio.appendVarint(fieldNumber: 8, value: 1)
        }
        for frame in frames {
            try audio.appendBytes(fieldNumber: 4, value: validOpusPacket(fill: frame))
        }
        if includeStop {
            try audio.appendVarint(fieldNumber: 9, value: 1)
        }
        var wrapper = WireWriter()
        try wrapper.appendVarint(fieldNumber: 1, value: 1)
        try wrapper.appendBytes(fieldNumber: 2, value: audio.data)
        return wrapper.data
    }

    private func physicalToggleWrapper(ordinal: UInt64) throws -> Data {
        var toggle = WireWriter()
        try toggle.appendVarint(fieldNumber: 1, value: 2)
        try toggle.appendVarint(fieldNumber: 2, value: 1)
        try toggle.appendVarint(fieldNumber: 3, value: 2)
        try toggle.appendVarint(fieldNumber: 4, value: ordinal)
        try toggle.appendVarint(fieldNumber: 6, value: 1_000_000 + ordinal)
        try toggle.appendVarint(fieldNumber: 8, value: 800)

        var wrapper = WireWriter()
        try wrapper.appendVarint(fieldNumber: 1, value: ordinal)
        try wrapper.appendBytes(fieldNumber: 3, value: toggle.data)
        return wrapper.data
    }

    private func flashPage(
        index: Int,
        session: Int,
        sequence: Int,
        fill: UInt8
    ) throws -> FlashPage {
        try flashPage(
            index: index,
            session: session,
            sequence: sequence,
            timestampMilliseconds: 123_456 + Int64(index - 100) * 20,
            frames: [validOpusPacket(fill: fill)]
        )
    }

    private func flashPage(
        index: Int,
        session: Int,
        sequence: Int,
        timestampMilliseconds: Int64,
        frames: [Data],
        wrapperExtraFields: Data = Data()
    ) throws -> FlashPage {
        try FlashPage(
            index: index,
            session: session,
            sequence: sequence,
            timestampMilliseconds: timestampMilliseconds,
            markers: .init(),
            rawData: encodedFlashPage(
                timestamp: UInt64(timestampMilliseconds),
                frames: frames,
                wrapperExtraFields: wrapperExtraFields
            ),
            opusFrames: frames,
            classification: .audio
        )
    }

    private func validOpusPacket(fill: UInt8) -> Data {
        Data([0xF8]) + Data(repeating: fill, count: 39)
    }

    private func encodedFlashPage(
        timestamp: UInt64,
        frames: [Data],
        wrapperExtraFields: Data
    ) throws -> Data {
        var frameContainer = WireWriter()
        for frame in frames {
            try frameContainer.appendBytes(fieldNumber: 1, value: frame)
        }

        var sessionStatus = WireWriter()
        try sessionStatus.appendVarint(fieldNumber: 1, value: 0)
        try sessionStatus.appendVarint(fieldNumber: 2, value: 0)
        var wrapper = WireWriter()
        try wrapper.appendBytes(fieldNumber: 12, value: sessionStatus.data)

        var recordingMarkers = WireWriter()
        try recordingMarkers.appendVarint(fieldNumber: 8, value: 0)
        try recordingMarkers.appendVarint(fieldNumber: 9, value: 0)
        var audio = frameContainer.data
        audio.append(recordingMarkers.data)
        var audioField = WireWriter()
        try audioField.appendBytes(fieldNumber: 2, value: audio)
        var wrapperData = wrapper.data
        wrapperData.append(audioField.data)
        wrapperData.append(wrapperExtraFields)

        var page = WireWriter()
        try page.appendVarint(fieldNumber: 1, value: timestamp)
        try page.appendBytes(fieldNumber: 3, value: wrapperData)
        return page.data
    }

    private var expectedOpaqueDiagnostics: OpaqueDiagnosticsSummary {
        OpaqueDiagnosticsSummary(
            pageCount: 1,
            recordCount: 1,
            signatures: [
                .init(fieldNumber: 77, wireType: 5, occurrenceCount: 1),
            ]
        )
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "pendant-session-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }
}

@MainActor
private final class UnexpectedPendantImporter: PendantNonDestructiveImporting {
    var progressHandler:
        (@MainActor @Sendable (NonDestructivePendantImportProgress) -> Void)?

    func importAll() async throws -> NonDestructivePendantImportBatch {
        XCTFail("Bluetooth importer must not be constructed for a clean local resume")
        throw CancellationError()
    }

    func cancel() {}
}

private enum PendantImportTestError: Error, Equatable {
    case stopped
}

@MainActor
private final class StoppingPendantImporter: PendantNonDestructiveImporting {
    var progressHandler:
        (@MainActor @Sendable (NonDestructivePendantImportProgress) -> Void)?

    func importAll() async throws -> NonDestructivePendantImportBatch {
        throw PendantImportTestError.stopped
    }

    func cancel() {}
}

@MainActor
private final class FinalizationFailingPendantImporter: PendantNonDestructiveImporting {
    var progressHandler:
        (@MainActor @Sendable (NonDestructivePendantImportProgress) -> Void)?
    private let stage: PendantImportFinalizationStage
    private let error: PendantTechnicalError
    private(set) var importCount = 0

    init(
        stage: PendantImportFinalizationStage = .sealingCapture,
        error: PendantTechnicalError
    ) {
        self.stage = stage
        self.error = error
    }

    func importAll() async throws -> NonDestructivePendantImportBatch {
        importCount += 1
        throw NonDestructivePendantImportError.finalizationFailed(
            stage: stage,
            error: error
        )
    }

    func cancel() {}
}

private actor FinalizationRecoveryLocalProcessor: PendantLocalCaptureProcessing {
    private let batch: PendantEncodedImportBatch
    private(set) var recoveryCount = 0

    init(batch: PendantEncodedImportBatch) {
        self.batch = batch
    }

    func recoverAvailableCapture(
        at _: URL,
        active _: PendantActiveImport,
        expectedPeripheralIdentifier _: UUID?,
        cancellationCheck _: @escaping @Sendable () async throws -> Void
    ) async throws -> PendantEncodedImportBatch? {
        recoveryCount += 1
        return recoveryCount == 1 ? nil : batch
    }

    func encode(_: [VerifiedPendantRecording]) async throws -> [EncodedPendantRecording] {
        throw PendantImportTestError.stopped
    }
}

private actor FailingPendantImportFailureHistoryStore: PendantImportFailureHistoryStoring {
    func append(_: PendantImportFailureHistoryEntry) async throws {
        throw PendantImportTestError.stopped
    }
}

@MainActor
private final class SuccessfulPendantImporter: PendantNonDestructiveImporting {
    var progressHandler:
        (@MainActor @Sendable (NonDestructivePendantImportProgress) -> Void)?
    private let batch: NonDestructivePendantImportBatch

    init(batch: NonDestructivePendantImportBatch) {
        self.batch = batch
    }

    func importAll() async throws -> NonDestructivePendantImportBatch {
        batch
    }

    func cancel() {}
}

final class PendantImportCoordinatorTests: XCTestCase {
    @MainActor
    func testPersistsExactBatchReceiptBeforeClearingSubmissionSidecar() async throws {
        let applicationSupport = FileManager.default.temporaryDirectory.appendingPathComponent(
            "limitlesser-receipt-coordinator-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: applicationSupport) }
        let captureID = try XCTUnwrap(
            UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")
        )
        let bundleURL = applicationSupport
            .appendingPathComponent("PendantCaptures", isDirectory: true)
            .appendingPathComponent("\(captureID.uuidString.lowercased()).pendantcapture")
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        let storageState = StorageState(
            oldestFlashPage: 100,
            newestFlashPage: 102,
            currentStorageSession: 7,
            freeCapturePages: 98,
            totalCapturePages: 100
        )
        let batch = try PendantEncodedImportBatch(
            bundleURL: bundleURL,
            peripheralIdentifier: XCTUnwrap(
                UUID(uuidString: "11111111-2222-3333-4444-555555555555")
            ),
            opaqueDiagnostics: .empty,
            recordings: [encoded(fill: "a"), encoded(fill: "b")],
            captureID: captureID,
            storageState: storageState,
            resolvedPageRange: StoragePageRange(resolving: storageState),
            completionState: .clean
        )
        let receiptStore = try PendantImportReceiptStore(
            container: StoreSupport.container(inMemory: true),
            applicationSupportDirectory: applicationSupport
        )
        var receiptTriggerCount = 0
        var highlightBackfillTriggerCount = 0
        let session = RepeatingPendantCaptureSession(
            batch: batch,
            finishObserver: {
                XCTAssertNotNil(try? receiptStore.receipt(captureID: captureID))
                XCTAssertEqual(highlightBackfillTriggerCount, 1)
            }
        )
        let coordinator = try PendantImportCoordinator(
            session: session,
            registrar: AlwaysRegisteringPendantRegistrar(),
            preferences: PendantPreferences(defaults: makeDefaults()),
            receiptStore: receiptStore,
            highlightBackfillTrigger: { highlightBackfillTriggerCount += 1 },
            automaticCleanupTrigger: { receiptTriggerCount += 1 }
        )

        await coordinator.importRecordings()

        let receipt = try XCTUnwrap(receiptStore.receipt(captureID: captureID))
        XCTAssertEqual(receipt.bundleRelativePath, bundleURL.pathComponents.suffix(2).joined(separator: "/"))
        XCTAssertEqual(receipt.storageOldestFlashPage, 100)
        XCTAssertEqual(receipt.storageNewestFlashPage, 102)
        XCTAssertEqual(receipt.storageCurrentSession, 7)
        XCTAssertEqual(receipt.storageFreeCapturePages, 98)
        XCTAssertEqual(receipt.storageTotalCapturePages, 100)
        XCTAssertEqual(receipt.rangeFirstPage, 100)
        XCTAssertEqual(receipt.rangeLastPage, 101)
        XCTAssertEqual(receipt.rangeCount, 2)
        XCTAssertEqual(receipt.completionState, CaptureCompletionState.clean.rawValue)
        XCTAssertEqual(receipt.orderedSourceKeys, batch.recordings.map(\.sourceKey))
        XCTAssertEqual(receipt.cleanupDisposition, .retained)
        XCTAssertEqual(session.finishCount, 1)
        XCTAssertEqual(highlightBackfillTriggerCount, 2)
        XCTAssertEqual(receiptTriggerCount, 1)
        XCTAssertEqual(coordinator.lastCompletedCaptureID, captureID)
    }

    @MainActor
    func testFinalizationFailurePersistsTechnicalEvidenceInActiveImportSidecar() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "limitlesser-finalization-failure-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let peripheral = try XCTUnwrap(
            UUID(uuidString: "11111111-2222-3333-4444-555555555555")
        )
        let writer = try CaptureBundleWriter(
            parentDirectory: root,
            metadata: CaptureMetadata(
                applicationBuild: "tests",
                platformVersion: "test-os",
                peripheralIdentifier: peripheral,
                expectedOldestPage: 100,
                expectedStorageSession: 7,
                protocolAssumptions: ["non-destructive import"]
            )
        )
        let identity = await writer.identity()
        _ = try await writer.close(.interrupted)
        let sidecar = PendantActiveImportSidecarStore(rootDirectory: root)
        try await sidecar.save(PendantActiveImport(
            bundleName: writer.bundleURL.lastPathComponent,
            captureID: identity.captureID,
            peripheralIdentifier: peripheral,
            storageState: StorageState(
                oldestFlashPage: 100,
                newestFlashPage: 101,
                currentStorageSession: 7,
                freeCapturePages: 99,
                totalCapturePages: 100
            )
        ))
        let technicalError = PendantTechnicalError(
            typeName: "ExampleFailure",
            domain: "tests.finalization",
            code: 42,
            localizedMessage: "could not seal",
            reflectedMessage: "ExampleFailure.couldNotSeal"
        )
        let session = try PendantCaptureSession(
            rootDirectory: root,
            preferences: PendantPreferences(defaults: makeDefaults()),
            importerFactory: { _, _ in
                FinalizationFailingPendantImporter(error: technicalError)
            }
        )
        let coordinator = try PendantImportCoordinator(
            session: session,
            registrar: AlwaysRegisteringPendantRegistrar(),
            preferences: PendantPreferences(defaults: makeDefaults())
        )
        let before = Date()

        await coordinator.importRecordings()

        let retainedSidecar = try await sidecar.load()
        let retained = try XCTUnwrap(retainedSidecar)
        let failure = try XCTUnwrap(retained.lastFailure)
        XCTAssertEqual(failure.stage, .sealingCapture)
        XCTAssertGreaterThanOrEqual(failure.timestamp, before)
        XCTAssertEqual(failure.typeName, "ExampleFailure")
        XCTAssertEqual(failure.domain, "tests.finalization")
        XCTAssertEqual(failure.code, 42)
        XCTAssertEqual(failure.localizedMessage, "could not seal")
        XCTAssertEqual(failure.reflectedMessage, "ExampleFailure.couldNotSeal")
        XCTAssertEqual(
            coordinator.state,
            .failed(
                message: "Limitlesser could not finish sealing the local copy. The downloaded copy was preserved; try again.",
                canResume: true,
                canStartFresh: true
            )
        )
    }

    @MainActor
    func testPartialSubmissionRetainsResumeAndRetryDeduplicatesCompletedRecording() async throws {
        let defaults = try makeDefaults()
        let preferences = PendantPreferences(defaults: defaults)
        let peripheral = try XCTUnwrap(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        let bundleURL = URL(fileURLWithPath: "/tmp/partial-retry.pendantcapture")
        let opaqueDiagnostics = OpaqueDiagnosticsSummary(
            pageCount: 12,
            recordCount: 37,
            signatures: [
                .init(fieldNumber: 77, wireType: 5, occurrenceCount: 37),
            ]
        )
        let batch = testEncodedBatch(
            bundleURL: bundleURL,
            peripheralIdentifier: peripheral,
            opaqueDiagnostics: opaqueDiagnostics,
            recordings: [encoded(fill: "a"), encoded(fill: "b")]
        )
        let registrar = RetryDeduplicatingRegistrar(failFirstSource: String(repeating: "b", count: 64))
        let session = RepeatingPendantCaptureSession(
            batch: batch,
            finishObserver: {
                XCTAssertEqual(registrar.registeredSourceCount, 2)
            }
        )
        let coordinator = PendantImportCoordinator(
            session: session,
            registrar: registrar,
            preferences: preferences
        )

        await coordinator.prepareForLaunch()
        await coordinator.importRecordings()

        guard case let .failed(_, canResume, canStartFresh) = coordinator.state else {
            return XCTFail("expected failed state after partial registration")
        }
        XCTAssertTrue(canResume)
        XCTAssertTrue(canStartFresh)
        XCTAssertEqual(session.finishCount, 0)
        XCTAssertEqual(preferences.knownPeripheralIdentifier, peripheral)
        XCTAssertNil(coordinator.lastCompletedCaptureBundleURL)

        await coordinator.importRecordings()

        XCTAssertEqual(
            coordinator.state,
            .completed(
                imported: 1,
                alreadyImported: 1,
                opaqueDiagnostics: opaqueDiagnostics
            )
        )
        XCTAssertEqual(session.finishCount, 1)
        XCTAssertFalse(coordinator.hasResumableImport)
        XCTAssertEqual(coordinator.lastCompletedCaptureBundleURL, bundleURL)
        XCTAssertEqual(preferences.lastImportedCount, 1)
        XCTAssertEqual(preferences.lastAlreadyImportedCount, 1)
    }

    @MainActor
    func testAdmittingAnotherImportOrFreshCopyClearsPreviousShareTarget() async throws {
        let bundleURL = URL(fileURLWithPath: "/tmp/completed-share-target.pendantcapture")
        let batch = testEncodedBatch(
            bundleURL: bundleURL,
            peripheralIdentifier: UUID(),
            opaqueDiagnostics: OpaqueDiagnosticsSummary(
                pageCount: 1,
                recordCount: 1,
                signatures: [.init(fieldNumber: 77, wireType: 5, occurrenceCount: 1)]
            ),
            recordings: []
        )
        let session = RepeatingPendantCaptureSession(batch: batch)
        let coordinator = try PendantImportCoordinator(
            session: session,
            registrar: AlwaysRegisteringPendantRegistrar(),
            preferences: PendantPreferences(defaults: makeDefaults())
        )

        await coordinator.importRecordings()
        XCTAssertEqual(coordinator.lastCompletedCaptureBundleURL, bundleURL)

        session.importObserver = { count in
            if count == 2 {
                XCTAssertNil(coordinator.lastCompletedCaptureBundleURL)
            }
        }
        await coordinator.importRecordings()
        XCTAssertEqual(coordinator.lastCompletedCaptureBundleURL, bundleURL)

        session.startFreshObserver = {
            XCTAssertNil(coordinator.lastCompletedCaptureBundleURL)
        }
        await coordinator.startFreshCopy()
        XCTAssertEqual(coordinator.lastCompletedCaptureBundleURL, bundleURL)
    }

    @MainActor
    func testRegularImportAdmissionImmediatelyReplacesPriorCompletion() async throws {
        let batch = diagnosticBatch(path: "/tmp/regular-admission.pendantcapture")
        let session = AdmissionSuspendingPendantCaptureSession(batch: batch)
        let coordinator = try PendantImportCoordinator(
            session: session,
            registrar: AlwaysRegisteringPendantRegistrar(),
            preferences: PendantPreferences(defaults: makeDefaults())
        )
        await coordinator.importRecordings()
        XCTAssertEqual(coordinator.lastCompletedCaptureBundleURL, batch.bundleURL)

        session.suspendNextImport()
        let nextImport = Task { await coordinator.importRecordings() }
        await session.waitUntilImportSuspended()

        assertActiveAdmissionWithoutShare(coordinator)

        session.completeSuspendedImport(with: .success(batch))
        await nextImport.value
        XCTAssertEqual(coordinator.lastCompletedCaptureBundleURL, batch.bundleURL)
    }

    @MainActor
    func testFreshImportAdmissionImmediatelyReplacesPriorCompletion() async throws {
        let batch = diagnosticBatch(path: "/tmp/fresh-admission.pendantcapture")
        let session = AdmissionSuspendingPendantCaptureSession(batch: batch)
        let coordinator = try PendantImportCoordinator(
            session: session,
            registrar: AlwaysRegisteringPendantRegistrar(),
            preferences: PendantPreferences(defaults: makeDefaults())
        )
        await coordinator.importRecordings()
        XCTAssertEqual(coordinator.lastCompletedCaptureBundleURL, batch.bundleURL)

        session.suspendNextFreshCopy()
        let freshImport = Task { await coordinator.startFreshCopy() }
        await session.waitUntilFreshCopySuspended()

        assertActiveAdmissionWithoutShare(coordinator)

        session.completeSuspendedFreshCopy(with: .success(()))
        await freshImport.value
        XCTAssertEqual(coordinator.lastCompletedCaptureBundleURL, batch.bundleURL)
    }

    @MainActor
    func testFailureBeforeFirstProgressDoesNotRestorePriorCompletion() async throws {
        let batch = diagnosticBatch(path: "/tmp/failed-admission.pendantcapture")
        let session = AdmissionSuspendingPendantCaptureSession(batch: batch)
        let coordinator = try PendantImportCoordinator(
            session: session,
            registrar: AlwaysRegisteringPendantRegistrar(),
            preferences: PendantPreferences(defaults: makeDefaults())
        )
        await coordinator.importRecordings()

        session.suspendNextImport()
        let failedImport = Task { await coordinator.importRecordings() }
        await session.waitUntilImportSuspended()
        assertActiveAdmissionWithoutShare(coordinator)
        session.completeSuspendedImport(with: .failure(PendantImportTestError.stopped))
        await failedImport.value

        guard case .failed = coordinator.state else {
            return XCTFail("expected failed state")
        }
        XCTAssertFalse(coordinator.isBusy)
        XCTAssertNil(coordinator.lastCompletedCaptureBundleURL)
        let presentation = presentation(for: coordinator)
        XCTAssertEqual(presentation.tone, .warning)
    }

    @MainActor
    func testOneTaskAdmissionAndCancelLeaveImportResumable() async throws {
        let defaults = try makeDefaults()
        let preferences = PendantPreferences(defaults: defaults)
        let session = SuspendingPendantCaptureSession()
        let coordinator = PendantImportCoordinator(
            session: session,
            registrar: AlwaysRegisteringPendantRegistrar(),
            preferences: preferences
        )

        let first = Task { await coordinator.importRecordings() }
        await session.waitUntilStarted()
        let second = Task { await coordinator.importRecordings() }
        await second.value

        XCTAssertEqual(session.importCount, 1)
        coordinator.cancel()
        await first.value

        XCTAssertEqual(session.cancelCount, 1)
        XCTAssertTrue(coordinator.hasResumableImport)
        guard case let .failed(_, canResume, _) = coordinator.state else {
            return XCTFail("expected cancellation to become a resumable failure")
        }
        XCTAssertTrue(canResume)
    }

    @MainActor
    func testStartFreshCopyPreservesOldBundleThroughSessionBoundary() async throws {
        let defaults = try makeDefaults()
        let preferences = PendantPreferences(defaults: defaults)
        let session = RepeatingPendantCaptureSession(batch: testEncodedBatch(
            bundleURL: URL(fileURLWithPath: "/tmp/fresh-copy.pendantcapture"),
            peripheralIdentifier: UUID(),
            opaqueDiagnostics: .empty,
            recordings: []
        ))
        let coordinator = PendantImportCoordinator(
            session: session,
            registrar: AlwaysRegisteringPendantRegistrar(),
            preferences: preferences
        )
        await coordinator.prepareForLaunch()

        await coordinator.startFreshCopy()

        XCTAssertEqual(session.startFreshCount, 1)
        XCTAssertEqual(session.importCount, 1)
        XCTAssertEqual(
            coordinator.state,
            .completed(imported: 0, alreadyImported: 0, opaqueDiagnostics: .empty)
        )
    }

    @MainActor
    func testStaleLaunchPreparationCannotMakeCompletedImportResumable() async throws {
        let preferences = try PendantPreferences(defaults: makeDefaults())
        let session = SuspendedPreparationSession(batch: testEncodedBatch(
            bundleURL: URL(fileURLWithPath: "/tmp/stale-preparation.pendantcapture"),
            peripheralIdentifier: UUID(),
            opaqueDiagnostics: .empty,
            recordings: []
        ))
        let coordinator = PendantImportCoordinator(
            session: session,
            registrar: AlwaysRegisteringPendantRegistrar(),
            preferences: preferences
        )
        let preparation = Task { await coordinator.prepareForLaunch() }
        await session.waitUntilPreparationStarted()

        await coordinator.importRecordings()
        session.completePreparation(with: .success(true))
        await preparation.value

        XCTAssertEqual(
            coordinator.state,
            .completed(imported: 0, alreadyImported: 0, opaqueDiagnostics: .empty)
        )
        XCTAssertFalse(coordinator.hasResumableImport)
    }

    @MainActor
    func testStaleLaunchPreparationErrorCannotReplaceCompletedImport() async throws {
        let preferences = try PendantPreferences(defaults: makeDefaults())
        let session = SuspendedPreparationSession(batch: testEncodedBatch(
            bundleURL: URL(fileURLWithPath: "/tmp/stale-error.pendantcapture"),
            peripheralIdentifier: UUID(),
            opaqueDiagnostics: .empty,
            recordings: []
        ))
        let coordinator = PendantImportCoordinator(
            session: session,
            registrar: AlwaysRegisteringPendantRegistrar(),
            preferences: preferences
        )
        let preparation = Task { await coordinator.prepareForLaunch() }
        await session.waitUntilPreparationStarted()

        await coordinator.importRecordings()
        session.completePreparation(with: .failure(PendantImportTestError.stopped))
        await preparation.value

        XCTAssertEqual(
            coordinator.state,
            .completed(imported: 0, alreadyImported: 0, opaqueDiagnostics: .empty)
        )
        XCTAssertFalse(coordinator.hasResumableImport)
    }

    @MainActor
    func testCancelDuringLocalProcessingSkipsRegistrationAndKeepsResume() async throws {
        let fixture = try await makeActiveImportFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let preferences = try PendantPreferences(defaults: makeDefaults())
        let recording = EncodedPendantRecording(
            sourceKey: String(repeating: "a", count: 64),
            oggOpus: Data("ogg".utf8),
            audioSHA256: String(repeating: "b", count: 64),
            packetCount: 1,
            durationMilliseconds: 20,
            recordedAtMilliseconds: 0
        )
        let processor = BlockingPendantLocalProcessor(batch: testEncodedBatch(
            bundleURL: fixture.root.appendingPathComponent("blocking.pendantcapture"),
            peripheralIdentifier: fixture.peripheral,
            opaqueDiagnostics: .empty,
            recordings: [recording]
        ))
        let session = PendantCaptureSession(
            rootDirectory: fixture.root,
            preferences: preferences,
            localProcessor: processor,
            importerFactory: { _, _ in UnexpectedPendantImporter() }
        )
        let registrar = CountingPendantRegistrar()
        let coordinator = PendantImportCoordinator(
            session: session,
            registrar: registrar,
            preferences: preferences
        )
        let importTask = Task { await coordinator.importRecordings() }
        await processor.waitUntilRecoveryStarted()

        coordinator.cancel()
        await processor.completeRecovery()
        await importTask.value

        XCTAssertEqual(registrar.registrationCount, 0)
        XCTAssertTrue(coordinator.hasResumableImport)
        guard case let .failed(_, canResume, _) = coordinator.state else {
            return XCTFail("expected resumable cancellation")
        }
        XCTAssertTrue(canResume)
        let retainedAfterCancel = try await PendantActiveImportSidecarStore(
            rootDirectory: fixture.root
        ).load()
        XCTAssertNotNil(retainedAfterCancel)
    }

    private func encoded(fill: Character) -> EncodedPendantRecording {
        EncodedPendantRecording(
            sourceKey: String(repeating: String(fill), count: 64),
            oggOpus: Data("ogg-\(fill)".utf8),
            audioSHA256: String(repeating: "c", count: 64),
            packetCount: 1,
            durationMilliseconds: 20,
            recordedAtMilliseconds: 0
        )
    }

    private func diagnosticBatch(path: String) -> PendantEncodedImportBatch {
        testEncodedBatch(
            bundleURL: URL(fileURLWithPath: path),
            peripheralIdentifier: UUID(),
            opaqueDiagnostics: OpaqueDiagnosticsSummary(
                pageCount: 1,
                recordCount: 1,
                signatures: [.init(fieldNumber: 77, wireType: 5, occurrenceCount: 1)]
            ),
            recordings: []
        )
    }

    @MainActor
    private func assertActiveAdmissionWithoutShare(
        _ coordinator: PendantImportCoordinator,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(coordinator.state, .connecting, file: file, line: line)
        XCTAssertTrue(coordinator.isBusy, file: file, line: line)
        XCTAssertNil(coordinator.lastCompletedCaptureBundleURL, file: file, line: line)
        let presentation = presentation(for: coordinator)
        XCTAssertEqual(presentation.tone, .active, file: file, line: line)
        XCTAssertEqual(presentation.primaryAction, .cancel, file: file, line: line)
        XCTAssertEqual(presentation.primaryActionTitle, "Cancel", file: file, line: line)
    }

    @MainActor
    private func presentation(
        for coordinator: PendantImportCoordinator
    ) -> PendantImportPresentation {
        PendantImportPresentation.make(
            state: coordinator.state,
            hasResumableImport: coordinator.hasResumableImport,
            isAvailable: coordinator.isAvailable,
            unavailableReason: coordinator.unavailableReason,
            isBusy: coordinator.isBusy,
            completedCaptureBundleURL: coordinator.lastCompletedCaptureBundleURL
        )
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "pendant-coordinator-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }
}

final class AppModelPendantTests: XCTestCase {
    private enum TestError: Error {
        case persistentStoreFailed
    }

    @MainActor
    func testPersistentStoreFallbackDisablesPendantImport() throws {
        let defaults = try XCTUnwrap(UserDefaults(
            suiteName: "pendant-app-model-tests-\(UUID().uuidString)"
        ))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "limitlesser-app-model-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let model = AppModel(
            defaults: defaults,
            persistentContainerFactory: { throw TestError.persistentStoreFailed },
            fallbackContainerFactory: { try StoreSupport.container(inMemory: true) },
            pendantCaptureRoot: root
        )

        XCTAssertFalse(model.persistentStoreAvailable)
        XCTAssertFalse(model.pendantImport.isAvailable)
        XCTAssertNotNil(model.pendantImport.unavailableReason)
    }
}

final class PendantImportErrorPresentationTests: XCTestCase {
    func testDifferentPeripheralUsesPlainIdentityMessage() throws {
        let message = try PendantImportErrorPresentation.message(for:
            NonDestructivePendantImportError.unexpectedPeripheralIdentifier(
                expected: XCTUnwrap(UUID(uuidString: "11111111-2222-3333-4444-555555555555")),
                actual: XCTUnwrap(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
            ))

        XCTAssertEqual(
            message,
            "A different Pendant connected. Move the saved Pendant closer and try again."
        )
    }

    func testTransportAndStorageFailuresUseActionableMessages() {
        XCTAssertEqual(
            PendantImportErrorPresentation.message(for:
                NonDestructivePendantImportError.transportFailed(.unrecoverableDisconnect)),
            "The Pendant connection was lost. Bring it close to this iPhone and try again."
        )
        XCTAssertEqual(
            PendantImportErrorPresentation.message(for:
                NonDestructivePendantImportError.drainStopped(.invalidStorageRange)),
            "The Pendant reported an unsafe storage range, so nothing was imported."
        )
        XCTAssertEqual(
            PendantImportErrorPresentation.message(for:
                NonDestructivePendantImportError.recordModeNotRestored),
            "Limitlesser could not finish returning the Pendant to storage mode. Keep it nearby and try the import again. Nothing was deleted."
        )
    }

    func testVerificationAndDurableStoreFailuresAvoidTechnicalErrorText() {
        XCTAssertEqual(
            PendantImportErrorPresentation.message(for:
                VerifiedFlashCaptureError.inconsistentDurableReplay),
            "The downloaded copy did not pass verification. It was preserved, but no audio was imported."
        )
        XCTAssertEqual(
            PendantImportErrorPresentation.message(for:
                PendantActiveImportError.invalidBundleName),
            "Limitlesser could not safely reopen the saved copy. Make a fresh copy; the earlier bundle will be preserved."
        )
        XCTAssertEqual(
            PendantImportErrorPresentation.message(for: URLError(.notConnectedToInternet)),
            "Limitlesser could not finish adding the copied recordings. Please try again."
        )
    }
}

@MainActor
private final class RepeatingPendantCaptureSession: PendantCaptureSessionProtocol {
    let batch: PendantEncodedImportBatch
    var importCount = 0
    var finishCount = 0
    var startFreshCount = 0
    var importObserver: ((Int) -> Void)?
    var startFreshObserver: (() -> Void)?
    private let finishObserver: (() -> Void)?
    private var resumable = true

    init(
        batch: PendantEncodedImportBatch,
        finishObserver: (() -> Void)? = nil
    ) {
        self.batch = batch
        self.finishObserver = finishObserver
    }

    func prepareForLaunch() async throws -> Bool {
        resumable
    }

    func importAll(
        progress: @escaping @MainActor @Sendable (PendantCaptureSessionProgress) -> Void
    ) async throws -> PendantEncodedImportBatch {
        importCount += 1
        importObserver?(importCount)
        progress(.connecting)
        progress(.checking)
        progress(.verifying)
        return batch
    }

    func cancel() {}

    func finishSubmission() async throws {
        finishObserver?()
        finishCount += 1
        resumable = false
    }

    func startFreshCopy() async throws {
        startFreshObserver?()
        startFreshCount += 1
        resumable = false
    }
}

@MainActor
private final class AdmissionSuspendingPendantCaptureSession: PendantCaptureSessionProtocol {
    private let batch: PendantEncodedImportBatch
    private var shouldSuspendImport = false
    private var shouldSuspendFreshCopy = false
    private var importIsSuspended = false
    private var freshCopyIsSuspended = false
    private var importContinuation:
        CheckedContinuation<PendantEncodedImportBatch, any Error>?
    private var freshCopyContinuation: CheckedContinuation<Void, any Error>?
    private var importWaiters: [CheckedContinuation<Void, Never>] = []
    private var freshCopyWaiters: [CheckedContinuation<Void, Never>] = []

    init(batch: PendantEncodedImportBatch) {
        self.batch = batch
    }

    func prepareForLaunch() async throws -> Bool {
        false
    }

    func importAll(
        progress: @escaping @MainActor @Sendable (PendantCaptureSessionProgress) -> Void
    ) async throws -> PendantEncodedImportBatch {
        if shouldSuspendImport {
            shouldSuspendImport = false
            importIsSuspended = true
            let waiters = importWaiters
            importWaiters.removeAll()
            waiters.forEach { $0.resume() }
            return try await withCheckedThrowingContinuation {
                importContinuation = $0
            }
        }
        progress(.connecting)
        progress(.verifying)
        return batch
    }

    func cancel() {}

    func finishSubmission() async throws {}

    func startFreshCopy() async throws {
        guard shouldSuspendFreshCopy else { return }
        shouldSuspendFreshCopy = false
        freshCopyIsSuspended = true
        let waiters = freshCopyWaiters
        freshCopyWaiters.removeAll()
        waiters.forEach { $0.resume() }
        try await withCheckedThrowingContinuation {
            freshCopyContinuation = $0
        }
    }

    func suspendNextImport() {
        shouldSuspendImport = true
    }

    func suspendNextFreshCopy() {
        shouldSuspendFreshCopy = true
    }

    func waitUntilImportSuspended() async {
        if importIsSuspended {
            return
        }
        await withCheckedContinuation { importWaiters.append($0) }
    }

    func waitUntilFreshCopySuspended() async {
        if freshCopyIsSuspended {
            return
        }
        await withCheckedContinuation { freshCopyWaiters.append($0) }
    }

    func completeSuspendedImport(
        with result: Result<PendantEncodedImportBatch, any Error>
    ) {
        importIsSuspended = false
        let pending = importContinuation
        importContinuation = nil
        pending?.resume(with: result)
    }

    func completeSuspendedFreshCopy(with result: Result<Void, any Error>) {
        freshCopyIsSuspended = false
        let pending = freshCopyContinuation
        freshCopyContinuation = nil
        pending?.resume(with: result)
    }
}

@MainActor
private final class SuspendingPendantCaptureSession: PendantCaptureSessionProtocol {
    private var continuation: CheckedContinuation<PendantEncodedImportBatch, any Error>?
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    var importCount = 0
    var cancelCount = 0

    func prepareForLaunch() async throws -> Bool {
        true
    }

    func importAll(
        progress: @escaping @MainActor @Sendable (PendantCaptureSessionProgress) -> Void
    ) async throws -> PendantEncodedImportBatch {
        importCount += 1
        progress(.connecting)
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func waitUntilStarted() async {
        if importCount > 0 {
            return
        }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func cancel() {
        cancelCount += 1
        let pending = continuation
        continuation = nil
        pending?.resume(throwing: CancellationError())
    }

    func finishSubmission() async throws {}
    func startFreshCopy() async throws {}
}

@MainActor
private final class SuspendedPreparationSession:
    PendantCaptureSessionProtocol {
    private let batch: PendantEncodedImportBatch
    private var preparationContinuation: CheckedContinuation<Bool, any Error>?
    private var preparationWaiters: [CheckedContinuation<Void, Never>] = []

    init(batch: PendantEncodedImportBatch) {
        self.batch = batch
    }

    func prepareForLaunch() async throws -> Bool {
        let waiters = preparationWaiters
        preparationWaiters.removeAll()
        waiters.forEach { $0.resume() }
        return try await withCheckedThrowingContinuation {
            preparationContinuation = $0
        }
    }

    func waitUntilPreparationStarted() async {
        if preparationContinuation != nil {
            return
        }
        await withCheckedContinuation { preparationWaiters.append($0) }
    }

    func completePreparation(with result: Result<Bool, any Error>) {
        let pending = preparationContinuation
        preparationContinuation = nil
        pending?.resume(with: result)
    }

    func importAll(
        progress: @escaping @MainActor @Sendable (PendantCaptureSessionProgress) -> Void
    ) async throws -> PendantEncodedImportBatch {
        progress(.connecting)
        progress(.verifying)
        return batch
    }

    func cancel() {}
    func finishSubmission() async throws {}
    func startFreshCopy() async throws {}
}

@MainActor
private final class RetryDeduplicatingRegistrar: PendantRecordingRegistering {
    private let failFirstSource: String
    private var didFail = false
    private var registeredSources = Set<String>()

    var registeredSourceCount: Int {
        registeredSources.count
    }

    init(failFirstSource: String) {
        self.failFirstSource = failFirstSource
    }

    func registerPendantRecording(
        _ recording: EncodedPendantRecording
    ) async throws -> PendantRecordingRegistrationResult {
        if recording.sourceKey == failFirstSource, !didFail {
            didFail = true
            throw URLError(.cannotWriteToFile)
        }
        if !registeredSources.insert(recording.sourceKey).inserted {
            return .alreadyRegistered(recordingID: "existing-\(recording.sourceKey.prefix(4))")
        }
        return .registered(recordingID: "new-\(recording.sourceKey.prefix(4))")
    }
}

@MainActor
private final class AlwaysRegisteringPendantRegistrar: PendantRecordingRegistering {
    func registerPendantRecording(
        _ recording: EncodedPendantRecording
    ) async throws -> PendantRecordingRegistrationResult {
        .registered(recordingID: "new-\(recording.sourceKey.prefix(4))")
    }
}

@MainActor
private final class CountingPendantRegistrar: PendantRecordingRegistering {
    private(set) var registrationCount = 0

    func registerPendantRecording(
        _ recording: EncodedPendantRecording
    ) async throws -> PendantRecordingRegistrationResult {
        registrationCount += 1
        return .registered(recordingID: "new-\(recording.sourceKey.prefix(4))")
    }
}

private struct ActiveImportFixture: Sendable {
    let root: URL
    let peripheral: UUID
}

private func testEncodedBatch(
    bundleURL: URL,
    peripheralIdentifier: UUID,
    opaqueDiagnostics: OpaqueDiagnosticsSummary,
    recordings: [EncodedPendantRecording]
) -> PendantEncodedImportBatch {
    let storageState = StorageState(
        oldestFlashPage: 0,
        newestFlashPage: 0,
        currentStorageSession: 0,
        freeCapturePages: 0,
        totalCapturePages: 0
    )
    guard let range = try? StoragePageRange(resolving: storageState) else {
        preconditionFailure("The empty test storage state must resolve")
    }
    return PendantEncodedImportBatch(
        bundleURL: bundleURL,
        peripheralIdentifier: peripheralIdentifier,
        opaqueDiagnostics: opaqueDiagnostics,
        recordings: recordings,
        captureID: UUID(),
        storageState: storageState,
        resolvedPageRange: range,
        completionState: .clean
    )
}

private func makeActiveImportFixture() async throws -> ActiveImportFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "limitlesser-active-import-tests-\(UUID().uuidString)",
        isDirectory: true
    )
    let peripheral = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    let captureID = UUID()
    let active = PendantActiveImport(
        bundleName: "\(captureID.uuidString.lowercased()).pendantcapture",
        captureID: captureID,
        peripheralIdentifier: peripheral
    )
    let store = PendantActiveImportSidecarStore(rootDirectory: root)
    let bundleURL = try await store.bundleURL(for: active)
    try FileManager.default.createDirectory(
        at: bundleURL,
        withIntermediateDirectories: true
    )
    try await store.save(active)
    return ActiveImportFixture(root: root, peripheral: peripheral)
}

private actor BlockingPendantLocalProcessor: PendantLocalCaptureProcessing {
    private let batch: PendantEncodedImportBatch
    private var recoveryContinuation:
        CheckedContinuation<PendantEncodedImportBatch, any Error>?
    private var recoveryWaiters: [CheckedContinuation<Void, Never>] = []

    init(batch: PendantEncodedImportBatch) {
        self.batch = batch
    }

    func recoverAvailableCapture(
        at _: URL,
        active _: PendantActiveImport,
        expectedPeripheralIdentifier _: UUID?,
        cancellationCheck _: @escaping @Sendable () async throws -> Void
    ) async throws -> PendantEncodedImportBatch? {
        let waiters = recoveryWaiters
        recoveryWaiters.removeAll()
        waiters.forEach { $0.resume() }
        return try await withCheckedThrowingContinuation {
            recoveryContinuation = $0
        }
    }

    func encode(
        _: [VerifiedPendantRecording]
    ) async throws -> [EncodedPendantRecording] {
        throw PendantImportTestError.stopped
    }

    func waitUntilRecoveryStarted() async {
        if recoveryContinuation != nil {
            return
        }
        await withCheckedContinuation { recoveryWaiters.append($0) }
    }

    func completeRecovery() {
        let pending = recoveryContinuation
        recoveryContinuation = nil
        pending?.resume(returning: batch)
    }
}

private actor PostValidationCancellationProcessor: PendantLocalCaptureProcessing {
    private var continuation: CheckedContinuation<Void, Never>?
    private var validationWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var didProcessAfterValidation = false

    func recoverAvailableCapture(
        at _: URL,
        active _: PendantActiveImport,
        expectedPeripheralIdentifier _: UUID?,
        cancellationCheck: @escaping @Sendable () async throws -> Void
    ) async throws -> PendantEncodedImportBatch? {
        let waiters = validationWaiters
        validationWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { continuation = $0 }
        try await cancellationCheck()
        try Task.checkCancellation()
        didProcessAfterValidation = true
        return nil
    }

    func encode(_: [VerifiedPendantRecording]) async throws -> [EncodedPendantRecording] {
        []
    }

    func waitUntilValidated() async {
        if continuation != nil {
            return
        }
        await withCheckedContinuation { validationWaiters.append($0) }
    }

    func continueAfterCancellation() {
        let pending = continuation
        continuation = nil
        pending?.resume()
    }
}

private actor BlockingClearSidecarStore: PendantActiveImportStoring {
    private let delegate: PendantActiveImportSidecarStore
    private var clearContinuation: CheckedContinuation<Void, Never>?
    private var clearWaiters: [CheckedContinuation<Void, Never>] = []

    init(delegate: PendantActiveImportSidecarStore) {
        self.delegate = delegate
    }

    func load() async throws -> PendantActiveImport? {
        try await delegate.load()
    }

    func save(_ active: PendantActiveImport) async throws {
        try await delegate.save(active)
    }

    func clear() async throws {
        let waiters = clearWaiters
        clearWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { clearContinuation = $0 }
        try await delegate.clear()
    }

    func bundleURL(for active: PendantActiveImport) async throws -> URL {
        try await delegate.bundleURL(for: active)
    }

    func waitUntilClearStarted() async {
        if clearContinuation != nil {
            return
        }
        await withCheckedContinuation { clearWaiters.append($0) }
    }

    func completeClear() {
        let pending = clearContinuation
        clearContinuation = nil
        pending?.resume()
    }
}
