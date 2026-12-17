import Foundation
@testable import Limitlesser
import PendantBLE
import PendantCapture
import PendantProtocol
import SwiftData
import XCTest

final class PendantCleanupStatusTests: XCTestCase {
    func testFreshStatusClassificationAllowsOnlyCompatibleRangeOrAlreadyCleaned() throws {
        let original = status(oldest: 100, newest: 103, session: 7, free: 97, total: 100)
        let range = try StoragePageRange(resolving: original)

        XCTAssertEqual(
            PendantCleanupFreshStatus.classify(
                status(oldest: 100, newest: 105, session: 7, free: 95, total: 100),
                original: original,
                authorizedRange: range
            ),
            .acknowledge(lastPage: 102)
        )
        XCTAssertEqual(
            PendantCleanupFreshStatus.classify(
                status(oldest: 103, newest: 105, session: 8, free: 98, total: 100),
                original: original,
                authorizedRange: range
            ),
            .alreadyCleaned
        )

        for incompatible in [
            status(oldest: 99, newest: 105, session: 7, free: 94, total: 100),
            status(oldest: 100, newest: 102, session: 7, free: 98, total: 100),
            status(oldest: 100, newest: 105, session: 6, free: 95, total: 100),
            status(oldest: 100, newest: 105, session: 7, free: 95, total: 101),
        ] {
            guard case .incompatible = PendantCleanupFreshStatus.classify(
                incompatible,
                original: original,
                authorizedRange: range
            ) else {
                return XCTFail("expected incompatible status: \(incompatible)")
            }
        }
    }
}

final class PendantBLEOperationGateTests: XCTestCase {
    @MainActor
    func testOnlyOnePendantOperationCanOwnTheSharedGate() throws {
        let gate = PendantBLEOperationGate()
        let first = try gate.acquire()

        XCTAssertThrowsError(try gate.acquire()) { error in
            XCTAssertEqual(error as? PendantBLEOperationGateError, .busy)
        }

        gate.release(first)
        let second = try gate.acquire()
        gate.release(second)
    }

    @MainActor
    func testCaptureSessionAndCleanupUseTheSameInjectedGate() async throws {
        let root = temporaryDirectory("shared-operation-gate")
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "pendant-shared-gate-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let gate = PendantBLEOperationGate()
        let owner = try gate.acquire()
        var importerFactoryCalls = 0
        let session = PendantCaptureSession(
            rootDirectory: root,
            preferences: PendantPreferences(defaults: defaults),
            operationGate: gate,
            importerFactory: { _, _ in
                importerFactoryCalls += 1
                return GateUnexpectedPendantImporter()
            }
        )

        do {
            _ = try await session.importAll { _ in }
            XCTFail("expected shared gate rejection")
        } catch {
            XCTAssertEqual(error as? PendantBLEOperationGateError, .busy)
        }

        XCTAssertEqual(importerFactoryCalls, 0)
        gate.release(owner)
    }
}

final class PendantCleanupJournalTests: XCTestCase {
    func testJournalSynchronouslyAppendsSanitizedEventsOutsideCaptureBundle() async throws {
        let root = temporaryDirectory("cleanup-journal")
        defer { try? FileManager.default.removeItem(at: root) }
        let attemptID = UUID()
        let factory = PendantCleanupJournalFactory(applicationSupportDirectory: root)
        let handle = try factory.makeJournal(attemptID: attemptID)
        let event = BLEJournalEvent(
            sequence: 4,
            kind: .notification,
            monotonicNanoseconds: 8,
            wallMilliseconds: 12,
            peripheralIdentifier: UUID(),
            characteristicUUID: PendantUUIDs.rx,
            payload: Data([0xDE, 0xAD, 0xBE, 0xEF]),
            message: "status",
            metadata: ["result": "success"]
        )

        try await handle.eventSink.journal(event)

        let fileURL = root.appendingPathComponent(handle.relativePath)
        let line = try XCTUnwrap(String(data: Data(contentsOf: fileURL), encoding: .utf8))
        XCTAssertTrue(line.hasSuffix("\n"))
        XCTAssertFalse(line.localizedCaseInsensitiveContains("3q2+7w=="))
        XCTAssertFalse(line.localizedCaseInsensitiveContains("deadbeef"))
        let decoded = try JSONDecoder().decode(
            BLEJournalEvent.self,
            from: Data(line.dropLast().utf8)
        )
        XCTAssertNil(decoded.payload)
        XCTAssertEqual(decoded.sequence, event.sequence)
        XCTAssertFalse(fileURL.path.contains(".pendantcapture/"))
    }
}

final class PendantCleanupCoordinatorTests: XCTestCase {
    @MainActor
    func testEligibleReceiptReconcilesOnlyCompatibleOverlappingReceipts() async throws {
        let fixture = try makeCleanupFixture()
        defer { try? FileManager.default.removeItem(at: fixture.applicationSupport) }
        let overlappingCaptureID = UUID()
        let otherPeripheralCaptureID = UUID()
        let changedCapacityCaptureID = UUID()
        let context = ModelContext(fixture.container)
        func insertReceipt(
            _ captureID: UUID,
            _ peripheral: UUID,
            _ original: StorageState
        ) throws {
            try context.insert(PendantImportReceiptEntity(
                captureID: captureID,
                bundleRelativePath: "PendantCaptures/\(captureID).pendantcapture",
                peripheralIdentifier: peripheral,
                storageState: original,
                resolvedPageRange: StoragePageRange(resolving: original),
                completionState: .clean,
                orderedSourceKeys: fixture.sourceKeys
            ))
        }
        let overlappingStatus = status(
            oldest: 100,
            newest: 102,
            session: 7,
            free: 98,
            total: 100
        )
        try insertReceipt(overlappingCaptureID, fixture.peripheral, overlappingStatus)
        try insertReceipt(otherPeripheralCaptureID, UUID(), overlappingStatus)
        try insertReceipt(
            changedCapacityCaptureID,
            fixture.peripheral,
            status(oldest: 100, newest: 102, session: 7, free: 99, total: 101)
        )
        try context.save()
        XCTAssertTrue(try fixture.store.isEligibleForCleanup(captureID: overlappingCaptureID))
        XCTAssertTrue(try fixture.store.isEligibleForCleanup(captureID: otherPeripheralCaptureID))
        XCTAssertTrue(try fixture.store.isEligibleForCleanup(captureID: changedCapacityCaptureID))
        let transport = FakePendantCleanupTransport(statuses: [
            fixture.originalStatus,
            status(oldest: 103, newest: 104, session: 7, free: 99, total: 100),
        ])
        let coordinator = makeCoordinator(fixture: fixture, transport: transport)

        await coordinator.cleanup(receiptID: fixture.captureID)

        XCTAssertEqual(transport.acknowledgedLastPages, [102])
        let receipt = try XCTUnwrap(fixture.store.snapshot(captureID: fixture.captureID))
        XCTAssertEqual(receipt.cleanupDisposition, .cleaned)
        XCTAssertEqual(receipt.lastObservedStorageState?.oldestFlashPage, 103)
        XCTAssertNotNil(receipt.cleanupCompletedAt)
        XCTAssertNotNil(receipt.cleanupAttemptID)
        XCTAssertNotNil(receipt.cleanupJournalRelativePath)
        let overlapping = try XCTUnwrap(fixture.store.snapshot(
            captureID: overlappingCaptureID
        ))
        XCTAssertEqual(overlapping.cleanupDisposition, .cleaned)
        XCTAssertEqual(overlapping.lastObservedStorageState?.oldestFlashPage, 103)
        XCTAssertNotNil(overlapping.cleanupCompletedAt)
        XCTAssertEqual(
            try fixture.store.snapshot(captureID: otherPeripheralCaptureID)?.cleanupDisposition,
            .eligible
        )
        XCTAssertEqual(
            try fixture.store.snapshot(captureID: changedCapacityCaptureID)?.cleanupDisposition,
            .eligible
        )
    }

    @MainActor
    func testPostAcknowledgementQueryFailureRemainsAwaitingConfirmation() async throws {
        let fixture = try makeCleanupFixture()
        defer { try? FileManager.default.removeItem(at: fixture.applicationSupport) }
        let transport = FakePendantCleanupTransport(
            statuses: [fixture.originalStatus],
            queryFailureAtCall: 2
        )
        let coordinator = makeCoordinator(fixture: fixture, transport: transport)

        await coordinator.cleanup(receiptID: fixture.captureID)

        XCTAssertEqual(transport.acknowledgedLastPages, [102])
        let receipt = try XCTUnwrap(fixture.store.snapshot(captureID: fixture.captureID))
        XCTAssertEqual(receipt.cleanupDisposition, .awaitingConfirmation)
        XCTAssertEqual(receipt.cleanupFailureStage, "confirmation")
        XCTAssertTrue(receipt.cleanupFailureMessage?.contains("CleanupTestError.queryFailed") == true)
        XCTAssertTrue(receipt.cleanupFailureMessage?.contains("injected query failure") == true)
        XCTAssertNotNil(receipt.cleanupFailureAt)
    }

    @MainActor
    func testIncompatibleFreshStatusAndBackendRecheckNeverSend() async throws {
        let incompatibleFixture = try makeCleanupFixture()
        defer { try? FileManager.default.removeItem(at: incompatibleFixture.applicationSupport) }
        let incompatibleTransport = FakePendantCleanupTransport(statuses: [
            status(oldest: 99, newest: 103, session: 7, free: 96, total: 100),
        ])
        let incompatibleCoordinator = makeCoordinator(
            fixture: incompatibleFixture,
            transport: incompatibleTransport
        )

        await incompatibleCoordinator.cleanup(receiptID: incompatibleFixture.captureID)

        XCTAssertTrue(incompatibleTransport.acknowledgedLastPages.isEmpty)
        XCTAssertEqual(
            try incompatibleFixture.store.snapshot(captureID: incompatibleFixture.captureID)?
                .cleanupDisposition,
            .outcomeUncertain
        )

        let raceFixture = try makeCleanupFixture()
        defer { try? FileManager.default.removeItem(at: raceFixture.applicationSupport) }
        let raceTransport = FakePendantCleanupTransport(statuses: [raceFixture.originalStatus])
        raceTransport.afterQuery = {
            let context = ModelContext(raceFixture.container)
            for source in try context.fetch(FetchDescriptor<PendantSourceEntity>()) {
                context.delete(source)
            }
            try context.save()
        }
        let raceCoordinator = makeCoordinator(fixture: raceFixture, transport: raceTransport)

        await raceCoordinator.cleanup(receiptID: raceFixture.captureID)

        XCTAssertTrue(raceTransport.acknowledgedLastPages.isEmpty)
        let raceReceipt = try XCTUnwrap(raceFixture.store.snapshot(captureID: raceFixture.captureID))
        XCTAssertEqual(raceReceipt.cleanupDisposition, .failed)
        XCTAssertEqual(raceReceipt.cleanupFailureStage, "backendRecheck")
    }

    @MainActor
    func testEvidenceMismatchWrongConnectionAndJournalFailureSendNothing() async throws {
        let evidenceFixture = try makeCleanupFixture()
        defer { try? FileManager.default.removeItem(at: evidenceFixture.applicationSupport) }
        let evidenceTransport = FakePendantCleanupTransport(statuses: [evidenceFixture.originalStatus])
        let evidenceCoordinator = makeCoordinator(
            fixture: evidenceFixture,
            transport: evidenceTransport,
            authorizedOrderedSourceKeys: [String(repeating: "f", count: 64)]
        )
        await evidenceCoordinator.cleanup(receiptID: evidenceFixture.captureID)
        XCTAssertTrue(evidenceTransport.acknowledgedLastPages.isEmpty)
        XCTAssertEqual(
            try evidenceFixture.store.snapshot(captureID: evidenceFixture.captureID)?
                .cleanupFailureStage,
            "verification"
        )

        let connectionFixture = try makeCleanupFixture()
        defer { try? FileManager.default.removeItem(at: connectionFixture.applicationSupport) }
        let connectionTransport = FakePendantCleanupTransport(
            statuses: [],
            connectError: CleanupTestError.noResponseWrite
        )
        let connectionCoordinator = makeCoordinator(
            fixture: connectionFixture,
            transport: connectionTransport
        )
        await connectionCoordinator.cleanup(receiptID: connectionFixture.captureID)
        XCTAssertTrue(connectionTransport.acknowledgedLastPages.isEmpty)
        XCTAssertEqual(
            try connectionFixture.store.snapshot(captureID: connectionFixture.captureID)?
                .cleanupFailureStage,
            "connection"
        )

        let wrongDeviceFixture = try makeCleanupFixture()
        defer { try? FileManager.default.removeItem(at: wrongDeviceFixture.applicationSupport) }
        let wrongDeviceTransport = FakePendantCleanupTransport(
            statuses: [],
            connectError: PendantCleanupCoordinatorError.wrongPeripheral
        )
        let wrongDeviceCoordinator = makeCoordinator(
            fixture: wrongDeviceFixture,
            transport: wrongDeviceTransport
        )
        await wrongDeviceCoordinator.cleanup(receiptID: wrongDeviceFixture.captureID)
        XCTAssertTrue(wrongDeviceTransport.acknowledgedLastPages.isEmpty)
        XCTAssertEqual(
            try wrongDeviceFixture.store.snapshot(captureID: wrongDeviceFixture.captureID)?
                .cleanupFailureStage,
            "connection"
        )

        let journalFixture = try makeCleanupFixture()
        defer { try? FileManager.default.removeItem(at: journalFixture.applicationSupport) }
        let journalTransport = FakePendantCleanupTransport(statuses: [journalFixture.originalStatus])
        let journalCoordinator = makeCoordinator(
            fixture: journalFixture,
            transport: journalTransport,
            journalError: CleanupTestError.journalFailed
        )
        await journalCoordinator.cleanup(receiptID: journalFixture.captureID)
        XCTAssertFalse(journalTransport.didConnect)
        XCTAssertTrue(journalTransport.acknowledgedLastPages.isEmpty)
        XCTAssertEqual(
            try journalFixture.store.snapshot(captureID: journalFixture.captureID)?
                .cleanupFailureStage,
            "journal"
        )

        let persistenceFixture = try makeCleanupFixture()
        defer { try? FileManager.default.removeItem(at: persistenceFixture.applicationSupport) }
        let persistenceTransport = FakePendantCleanupTransport(
            statuses: [persistenceFixture.originalStatus]
        )
        let persistenceCoordinator = makeCoordinator(
            fixture: persistenceFixture,
            transport: persistenceTransport,
            journalRelativePath: "PendantCleanupAttempts/not-the-attempt.ndjson"
        )
        await persistenceCoordinator.cleanup(receiptID: persistenceFixture.captureID)
        XCTAssertFalse(persistenceTransport.didConnect)
        XCTAssertTrue(persistenceTransport.acknowledgedLastPages.isEmpty)
        XCTAssertEqual(
            try persistenceFixture.store.snapshot(captureID: persistenceFixture.captureID)?
                .cleanupFailureStage,
            "journal"
        )
        XCTAssertTrue(
            try persistenceFixture.store.snapshot(captureID: persistenceFixture.captureID)?
                .cleanupFailureMessage?.contains("invalidBundleLocation") == true
        )
    }

    @MainActor
    func testResumeQueriesBeforeResendAndStatusCheckNeverSends() async throws {
        let resumed = try makeCleanupFixture()
        defer { try? FileManager.default.removeItem(at: resumed.applicationSupport) }
        try resumed.store.updateDisposition(
            captureID: resumed.captureID,
            to: .awaitingConfirmation
        )
        let resumeTransport = FakePendantCleanupTransport(statuses: [
            status(oldest: 103, newest: 104, session: 7, free: 99, total: 100),
        ])
        let resumeCoordinator = makeCoordinator(fixture: resumed, transport: resumeTransport)

        await resumeCoordinator.resumePendingCleanups()

        XCTAssertTrue(resumeTransport.acknowledgedLastPages.isEmpty)
        XCTAssertEqual(
            try resumed.store.snapshot(captureID: resumed.captureID)?.cleanupDisposition,
            .cleaned
        )

        let checked = try makeCleanupFixture()
        defer { try? FileManager.default.removeItem(at: checked.applicationSupport) }
        let checkTransport = FakePendantCleanupTransport(statuses: [checked.originalStatus])
        let checkCoordinator = makeCoordinator(fixture: checked, transport: checkTransport)

        await checkCoordinator.checkCleanupStatus(receiptID: checked.captureID)

        XCTAssertTrue(checkTransport.acknowledgedLastPages.isEmpty)
        XCTAssertEqual(
            try checked.store.snapshot(captureID: checked.captureID)?.cleanupDisposition,
            .eligible
        )
    }

    @MainActor
    func testCrashResumeQueriesBeforeOneIdempotentResend() async throws {
        let fixture = try makeCleanupFixture()
        defer { try? FileManager.default.removeItem(at: fixture.applicationSupport) }
        try fixture.store.updateDisposition(
            captureID: fixture.captureID,
            to: .awaitingConfirmation
        )
        let transport = FakePendantCleanupTransport(statuses: [
            fixture.originalStatus,
            status(oldest: 103, newest: 104, session: 7, free: 99, total: 100),
        ])
        let coordinator = makeCoordinator(fixture: fixture, transport: transport)

        await coordinator.resumePendingCleanups()

        XCTAssertEqual(transport.operations, ["connect", "query", "ack", "query", "disconnect"])
        XCTAssertEqual(transport.acknowledgedLastPages, [102])
        XCTAssertEqual(
            try fixture.store.snapshot(captureID: fixture.captureID)?.cleanupDisposition,
            .cleaned
        )
    }

    @MainActor
    func testCrashResumePreflightFailurePreservesPriorAcknowledgementUncertainty() async throws {
        let fixture = try makeCleanupFixture()
        defer { try? FileManager.default.removeItem(at: fixture.applicationSupport) }
        try fixture.store.updateDisposition(
            captureID: fixture.captureID,
            to: .awaitingConfirmation
        )
        let transport = FakePendantCleanupTransport(statuses: [])
        let coordinator = makeCoordinator(
            fixture: fixture,
            transport: transport,
            authorizedOrderedSourceKeys: [String(repeating: "f", count: 64)]
        )

        await coordinator.resumePendingCleanups()

        XCTAssertFalse(transport.didConnect)
        XCTAssertTrue(transport.acknowledgedLastPages.isEmpty)
        let receipt = try XCTUnwrap(fixture.store.snapshot(captureID: fixture.captureID))
        XCTAssertEqual(receipt.cleanupDisposition, .outcomeUncertain)
        XCTAssertEqual(receipt.cleanupFailureStage, "verification")
    }

    @MainActor
    func testVersionOneReconciliationRequiresExactVerifiedCurrentKeys() async throws {
        let fixture = try makeCleanupFixture()
        defer { try? FileManager.default.removeItem(at: fixture.applicationSupport) }
        let correctedSourceKeys = [String(repeating: "c", count: 64)]
        try persistGroupingRepair(
            fixture: fixture,
            correctedSourceKeys: correctedSourceKeys
        )
        let transport = FakePendantCleanupTransport(statuses: [
            fixture.originalStatus,
            status(oldest: 103, newest: 104, session: 7, free: 99, total: 100),
        ])
        let coordinator = makeCoordinator(
            fixture: fixture,
            transport: transport,
            receiptGroupingVersion: .completedVADChunksV1,
            authorizedCurrentOrderedSourceKeys: correctedSourceKeys
        )

        await coordinator.cleanup(receiptID: fixture.captureID)

        XCTAssertEqual(transport.acknowledgedLastPages, [102])
        let receipt = try XCTUnwrap(fixture.store.snapshot(captureID: fixture.captureID))
        XCTAssertEqual(receipt.cleanupDisposition, .cleaned)
        XCTAssertEqual(receipt.orderedSourceKeys, fixture.sourceKeys)
        XCTAssertEqual(receipt.reconciliationVersion, 1)
        XCTAssertEqual(receipt.reconciliationState, .awaitingAcceptance)
        XCTAssertEqual(receipt.correctedSourceKeys, correctedSourceKeys)
    }

    @MainActor
    func testVersionOneReconciliationRejectsStaleCorrectedKeysBeforeConnecting() async throws {
        let fixture = try makeCleanupFixture()
        defer { try? FileManager.default.removeItem(at: fixture.applicationSupport) }
        let correctedSourceKeys = [String(repeating: "c", count: 64)]
        try persistGroupingRepair(
            fixture: fixture,
            correctedSourceKeys: correctedSourceKeys
        )
        var staleSourceKeys = correctedSourceKeys
        staleSourceKeys[0] = String(repeating: "f", count: 64)
        let transport = FakePendantCleanupTransport(statuses: [fixture.originalStatus])
        let coordinator = makeCoordinator(
            fixture: fixture,
            transport: transport,
            receiptGroupingVersion: .completedVADChunksV1,
            authorizedCurrentOrderedSourceKeys: staleSourceKeys
        )

        await coordinator.cleanup(receiptID: fixture.captureID)

        XCTAssertFalse(transport.didConnect)
        XCTAssertTrue(transport.acknowledgedLastPages.isEmpty)
        let receipt = try XCTUnwrap(fixture.store.snapshot(captureID: fixture.captureID))
        XCTAssertEqual(receipt.cleanupDisposition, .failed)
        XCTAssertEqual(receipt.cleanupFailureStage, "verification")
        XCTAssertEqual(receipt.orderedSourceKeys, fixture.sourceKeys)
    }

    @MainActor
    func testAutomaticCleanupHonorsToggleAndRunsEachEligibleReceiptOnce() async throws {
        let fixture = try makeCleanupFixture()
        defer { try? FileManager.default.removeItem(at: fixture.applicationSupport) }
        let transport = FakePendantCleanupTransport(statuses: [
            fixture.originalStatus,
            status(oldest: 103, newest: 104, session: 7, free: 99, total: 100),
        ])
        let coordinator = makeCoordinator(fixture: fixture, transport: transport)

        await coordinator.startEligibleAutomaticCleanups()
        XCTAssertFalse(transport.didConnect)

        fixture.preferences.setAutomaticCleanupEnabled(true)
        await coordinator.startEligibleAutomaticCleanups()
        await coordinator.startEligibleAutomaticCleanups()

        XCTAssertEqual(transport.acknowledgedLastPages, [102])
    }
}

private enum CleanupTestError: Error, LocalizedError {
    case noResponseWrite
    case journalFailed
    case queryFailed

    var errorDescription: String? {
        switch self {
        case .noResponseWrite: "injected missing response write"
        case .journalFailed: "injected journal failure"
        case .queryFailed: "injected query failure"
        }
    }
}

@MainActor
private final class GateUnexpectedPendantImporter: PendantNonDestructiveImporting {
    var progressHandler:
        (@MainActor @Sendable (NonDestructivePendantImportProgress) -> Void)?

    func importAll() async throws -> NonDestructivePendantImportBatch {
        XCTFail("the shared gate must reject before constructing or running an importer")
        throw CleanupTestError.noResponseWrite
    }

    func cancel() {}
}

@MainActor
private final class FakePendantCleanupTransport: PendantCleanupTransport {
    private var statuses: [StorageState]
    private let queryFailureAtCall: Int?
    private let connectError: (any Error)?
    private(set) var queryCount = 0
    private(set) var didConnect = false
    private(set) var acknowledgedLastPages: [Int] = []
    private(set) var operations: [String] = []
    var afterQuery: (@MainActor () throws -> Void)?

    init(
        statuses: [StorageState],
        queryFailureAtCall: Int? = nil,
        connectError: (any Error)? = nil
    ) {
        self.statuses = statuses
        self.queryFailureAtCall = queryFailureAtCall
        self.connectError = connectError
    }

    func connect() async throws {
        if let connectError {
            throw connectError
        }
        didConnect = true
        operations.append("connect")
    }

    func requestStorageStatus() async throws -> StorageState {
        operations.append("query")
        queryCount += 1
        if queryFailureAtCall == queryCount {
            throw CleanupTestError.queryFailed
        }
        // An unexpected extra query must fail the test, not crash the host.
        guard !statuses.isEmpty else {
            XCTFail("transport queried more often than the test seeded")
            throw CleanupTestError.queryFailed
        }
        let value = statuses.removeFirst()
        try afterQuery?()
        afterQuery = nil
        return value
    }

    func acknowledgeProcessedPages(
        authorizedBy authorization: PendantCleanupAuthorization
    ) async throws {
        operations.append("ack")
        try acknowledgedLastPages.append(XCTUnwrap(authorization.resolvedPageRange.lastPage))
    }

    func disconnect() async {
        operations.append("disconnect")
    }
}

private struct CleanupFixture {
    let applicationSupport: URL
    let container: ModelContainer
    let store: PendantImportReceiptStore
    let preferences: PendantPreferences
    let captureID: UUID
    let peripheral: UUID
    let originalStatus: StorageState
    let sourceKeys: [String]
}

@MainActor
private func makeCleanupFixture() throws -> CleanupFixture {
    let applicationSupport = temporaryDirectory("cleanup-coordinator")
    let captureID = UUID()
    let peripheral = UUID()
    let bundleURL = applicationSupport
        .appendingPathComponent("PendantCaptures", isDirectory: true)
        .appendingPathComponent("\(captureID.uuidString.lowercased()).pendantcapture")
    try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
    let original = status(oldest: 100, newest: 103, session: 7, free: 97, total: 100)
    let sourceKeys = [String(repeating: "a", count: 64), String(repeating: "b", count: 64)]
    let recordings = sourceKeys.map { key in
        EncodedPendantRecording(
            sourceKey: key,
            oggOpus: Data("ogg".utf8),
            audioSHA256: String(repeating: "e", count: 64),
            packetCount: 1,
            durationMilliseconds: 20,
            recordedAtMilliseconds: 1_765_454_400_000
        )
    }
    let batch = try PendantEncodedImportBatch(
        bundleURL: bundleURL,
        peripheralIdentifier: peripheral,
        opaqueDiagnostics: .empty,
        recordings: recordings,
        captureID: captureID,
        storageState: original,
        resolvedPageRange: StoragePageRange(resolving: original),
        completionState: .clean
    )
    let container = try StoreSupport.container(inMemory: true)
    let store = PendantImportReceiptStore(
        container: container,
        applicationSupportDirectory: applicationSupport
    )
    try store.upsert(batch: batch)
    let context = ModelContext(container)
    for (index, key) in sourceKeys.enumerated() {
        let recording = RecordingEntity(
            id: "server-\(index)",
            title: "Accepted \(index)",
            createdAt: "2025-12-11T12:00:00",
            status: "processing"
        )
        context.insert(recording)
        let source = PendantSourceEntity(sourceKey: key, recordingID: recording.id)
        source.backendAcceptedAt = Date()
        context.insert(source)
    }
    try context.save()
    XCTAssertTrue(try store.isEligibleForCleanup(captureID: captureID))
    let suite = "pendant-cleanup-tests-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defaults.removePersistentDomain(forName: suite)
    return CleanupFixture(
        applicationSupport: applicationSupport,
        container: container,
        store: store,
        preferences: PendantPreferences(defaults: defaults),
        captureID: captureID,
        peripheral: peripheral,
        originalStatus: original,
        sourceKeys: sourceKeys
    )
}

@MainActor
private func makeCoordinator(
    fixture: CleanupFixture,
    transport: FakePendantCleanupTransport,
    authorizedOrderedSourceKeys: [String]? = nil,
    receiptGroupingVersion: PendantRecordingGroupingVersion = .physicalSessionsV2,
    authorizedCurrentOrderedSourceKeys: [String]? = nil,
    journalError: (any Error)? = nil,
    journalRelativePath: String? = nil
) -> PendantCleanupCoordinator {
    PendantCleanupCoordinator(
        receiptStore: fixture.store,
        preferences: fixture.preferences,
        operationGate: PendantBLEOperationGate(),
        authorizationProvider: { _, original, expectedOrderedSourceKeys in
            try PendantCleanupAuthorization.testing(
                captureID: fixture.captureID,
                peripheralIdentifier: fixture.peripheral,
                originalStorageState: original,
                resolvedPageRange: StoragePageRange(resolving: original),
                orderedSourceKeys: authorizedOrderedSourceKeys ?? expectedOrderedSourceKeys,
                receiptGroupingVersion: receiptGroupingVersion,
                currentOrderedSourceKeys: authorizedCurrentOrderedSourceKeys
                    ?? authorizedOrderedSourceKeys
                    ?? expectedOrderedSourceKeys
            )
        },
        journalProvider: { attemptID in
            if let journalError {
                throw journalError
            }
            let handle = try PendantCleanupJournalFactory(
                applicationSupportDirectory: fixture.applicationSupport
            ).makeJournal(attemptID: attemptID)
            return PendantCleanupJournalHandle(
                eventSink: handle.eventSink,
                relativePath: journalRelativePath ?? handle.relativePath
            )
        },
        transportProvider: { _, _ in transport }
    )
}

@MainActor
private func persistGroupingRepair(
    fixture: CleanupFixture,
    correctedSourceKeys: [String]
) throws {
    let context = ModelContext(fixture.container)
    let captureID = fixture.captureID.uuidString.lowercased()
    let receipt = try XCTUnwrap(context.fetch(FetchDescriptor<PendantImportReceiptEntity>(
        predicate: #Predicate { $0.captureID == captureID }
    )).first)
    receipt.reconciliationVersion = 1
    receipt.reconciliationState = .awaitingAcceptance
    receipt.correctedSourceKeys = correctedSourceKeys
    let corrected = Set(correctedSourceKeys)
    receipt.supersededSourceKeys = receipt.orderedSourceKeys.filter { !corrected.contains($0) }
    receipt.correctedRecordedAtMilliseconds = correctedSourceKeys.indices.map {
        1_786_372_000_000 + Int64($0)
    }
    receipt.correctedDurationMilliseconds = correctedSourceKeys.indices.map { _ in 1000 }
    receipt.submissionCompletedAt = Date(timeIntervalSince1970: 1_786_372_100)
    for (index, sourceKey) in correctedSourceKeys.enumerated() {
        let recording = RecordingEntity(
            id: "corrected-\(index)",
            title: "Corrected \(index)",
            createdAt: "2026-08-11T00:00:00Z",
            status: "processing"
        )
        context.insert(recording)
        let source = PendantSourceEntity(sourceKey: sourceKey, recordingID: recording.id)
        source.backendAcceptedAt = Date()
        context.insert(source)
    }
    try context.save()
}

private func status(
    oldest: Int,
    newest: Int,
    session: Int,
    free: Int,
    total: Int
) -> StorageState {
    StorageState(
        oldestFlashPage: oldest,
        newestFlashPage: newest,
        currentStorageSession: session,
        freeCapturePages: free,
        totalCapturePages: total
    )
}

private func temporaryDirectory(_ prefix: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(
        "limitlesser-\(prefix)-\(UUID().uuidString)",
        isDirectory: true
    )
}
