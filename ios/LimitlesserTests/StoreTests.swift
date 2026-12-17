import AVFoundation
import Foundation
@testable import Limitlesser
import PendantCapture
import PendantProtocol
import SwiftData
import UIKit
import XCTest

final class StoreTests: XCTestCase {
    @MainActor
    func testGroupingRepairJournalPreservesOriginalSourcesBeforeRegistration() throws {
        let sourceKeys = (0 ..< 9).map { index in
            String(format: "%064x", index + 1)
        }
        let fixture = try makeReceiptFixture(sourceKeys: sourceKeys)
        defer { try? FileManager.default.removeItem(at: fixture.applicationSupport) }
        try persistAcceptedOriginalSubmission(fixture: fixture)
        let corrected = [
            sourceKeys[0],
            String(format: "%064x", 10),
            String(format: "%064x", 11),
        ]
        let correctedRecordedAtMilliseconds: [Int64] = [
            1_700_000_111_000,
            1_700_000_222_000,
            1_700_000_333_000,
        ]
        let correctedDurationMilliseconds: [Int64] = [111, 222, 333]

        try PendantImportReceiptStore.beginGroupingRepair(
            captureID: fixture.batch.captureID,
            correctedSourceKeys: corrected,
            correctedRecordedAtMilliseconds: correctedRecordedAtMilliseconds,
            correctedDurationMilliseconds: correctedDurationMilliseconds,
            in: ModelContext(fixture.container)
        )

        let stored = try XCTUnwrap(fixture.store.receipt(captureID: fixture.batch.captureID))
        XCTAssertEqual(stored.orderedSourceKeys.count, 9)
        XCTAssertEqual(stored.correctedSourceKeys.count, 3)
        XCTAssertEqual(stored.supersededSourceKeys.count, 8)
        XCTAssertEqual(stored.reconciliationState, .registering)
        let snapshot = try XCTUnwrap(fixture.store.snapshot(captureID: fixture.batch.captureID))
        XCTAssertEqual(snapshot.reconciliationVersion, 1)
        XCTAssertEqual(snapshot.reconciliationState, .registering)
        XCTAssertEqual(snapshot.correctedSourceKeys, corrected)
        XCTAssertEqual(snapshot.correctedRecordedAtMilliseconds, correctedRecordedAtMilliseconds)
        XCTAssertEqual(snapshot.correctedDurationMilliseconds, correctedDurationMilliseconds)
    }

    @MainActor
    func testGroupingRepairEligibilityUsesAcceptedCorrectedSourcesAfterLegacyRetirement()
        throws {
        let originalSourceKeys = (0 ..< 9).map { index in
            String(format: "%064x", index + 1)
        }
        let correctedSourceKeys = (20 ..< 23).map { index in
            String(format: "%064x", index)
        }
        let fixture = try makeReceiptFixture(sourceKeys: originalSourceKeys)
        defer { try? FileManager.default.removeItem(at: fixture.applicationSupport) }
        try persistAcceptedOriginalSubmission(fixture: fixture)
        let context = ModelContext(fixture.container)
        try PendantImportReceiptStore.beginGroupingRepair(
            captureID: fixture.batch.captureID,
            correctedSourceKeys: correctedSourceKeys,
            correctedRecordedAtMilliseconds: [1, 2, 3],
            correctedDurationMilliseconds: [1, 2, 3],
            in: context
        )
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

        XCTAssertTrue(try fixture.store.isBackendAccepted(captureID: fixture.batch.captureID))
        XCTAssertTrue(try fixture.store.isEligibleForCleanup(captureID: fixture.batch.captureID))
        let receipt = try XCTUnwrap(fixture.store.receipt(captureID: fixture.batch.captureID))
        XCTAssertEqual(receipt.orderedSourceKeys, originalSourceKeys)
        XCTAssertEqual(receipt.correctedSourceKeys, correctedSourceKeys)
    }

    @MainActor
    func testFailedGroupingRepairWaitsForExplicitRetry() throws {
        let sourceKeys = (0 ..< 9).map { index in
            String(format: "%064x", index + 1)
        }
        let fixture = try makeReceiptFixture(sourceKeys: sourceKeys)
        defer { try? FileManager.default.removeItem(at: fixture.applicationSupport) }
        try persistAcceptedOriginalSubmission(fixture: fixture)
        let correctedSourceKeys = [sourceKeys[0], sourceKeys[3], sourceKeys[6]]
        let context = ModelContext(fixture.container)
        try PendantImportReceiptStore.beginGroupingRepair(
            captureID: fixture.batch.captureID,
            correctedSourceKeys: correctedSourceKeys,
            correctedRecordedAtMilliseconds: [1, 2, 3],
            correctedDurationMilliseconds: [1, 2, 3],
            in: context
        )
        try PendantImportReceiptStore.updateGroupingRepair(
            captureID: fixture.batch.captureID,
            state: .failed,
            failureMessage: "registration failed",
            in: context
        )

        XCTAssertEqual(try PendantImportReceiptStore.pendingGroupingRepairs(in: context), [])
        let receipt = try XCTUnwrap(fixture.store.receipt(captureID: fixture.batch.captureID))
        XCTAssertEqual(receipt.reconciliationState, .failed)
        XCTAssertEqual(receipt.reconciliationFailureMessage, "registration failed")
    }

    @MainActor
    func testMalformedGroupingRepairJournalIsRejectedAtSnapshotAndUpdateTrustBoundaries() throws {
        let originalSourceKeys = (0 ..< 9).map { index in
            String(format: "%064x", index + 1)
        }
        let correctedSourceKeys = [
            originalSourceKeys[0],
            originalSourceKeys[3],
            originalSourceKeys[6],
        ]
        let fixture = try makeReceiptFixture(sourceKeys: originalSourceKeys)
        defer { try? FileManager.default.removeItem(at: fixture.applicationSupport) }
        try persistAcceptedOriginalSubmission(fixture: fixture)
        let context = ModelContext(fixture.container)
        try PendantImportReceiptStore.beginGroupingRepair(
            captureID: fixture.batch.captureID,
            correctedSourceKeys: correctedSourceKeys,
            correctedRecordedAtMilliseconds: [1, 2, 3],
            correctedDurationMilliseconds: [4, 5, 6],
            in: context
        )
        let captureID = fixture.batch.captureID.uuidString.lowercased()
        let receipt = try XCTUnwrap(context.fetch(FetchDescriptor<PendantImportReceiptEntity>(
            predicate: #Predicate { $0.captureID == captureID }
        )).first)
        receipt.supersededSourceKeys = [originalSourceKeys[1]]
        try context.save()

        XCTAssertThrowsError(
            try fixture.store.snapshot(captureID: fixture.batch.captureID)
        ) { error in
            XCTAssertEqual(error as? PendantImportReceiptError, .evidenceMismatch)
        }
        XCTAssertThrowsError(
            try PendantImportReceiptStore.updateGroupingRepair(
                captureID: fixture.batch.captureID,
                state: .awaitingAcceptance,
                in: context
            )
        ) { error in
            XCTAssertEqual(error as? PendantImportReceiptError, .evidenceMismatch)
        }
        XCTAssertEqual(receipt.reconciliationState, .registering)
    }

    @MainActor
    func testGroupingRepairRequiresCompletedSubmissionWithoutOriginalUploadWork() throws {
        let sourceKeys = [
            String(repeating: "a", count: 64),
            String(repeating: "b", count: 64),
        ]
        let correctedSourceKey = String(repeating: "c", count: 64)
        let incompleteFixture = try makeReceiptFixture(sourceKeys: sourceKeys)
        defer { try? FileManager.default.removeItem(at: incompleteFixture.applicationSupport) }
        try persistAcceptedOriginalSubmission(
            fixture: incompleteFixture,
            submissionComplete: false
        )
        XCTAssertThrowsError(
            try PendantImportReceiptStore.beginGroupingRepair(
                captureID: incompleteFixture.batch.captureID,
                correctedSourceKeys: [correctedSourceKey],
                correctedRecordedAtMilliseconds: [1],
                correctedDurationMilliseconds: [2],
                in: ModelContext(incompleteFixture.container)
            )
        ) { error in
            XCTAssertEqual(error as? PendantImportReceiptError, .evidenceMismatch)
        }

        let queuedFixture = try makeReceiptFixture(sourceKeys: sourceKeys)
        defer { try? FileManager.default.removeItem(at: queuedFixture.applicationSupport) }
        let originalRecordingIDs = try persistAcceptedOriginalSubmission(fixture: queuedFixture)
        let queuedContext = ModelContext(queuedFixture.container)
        try queuedContext.insert(OutboxItemEntity(
            kind: "finish",
            recordingID: XCTUnwrap(originalRecordingIDs.first)
        ))
        try queuedContext.save()

        XCTAssertThrowsError(
            try PendantImportReceiptStore.beginGroupingRepair(
                captureID: queuedFixture.batch.captureID,
                correctedSourceKeys: [correctedSourceKey],
                correctedRecordedAtMilliseconds: [1],
                correctedDurationMilliseconds: [2],
                in: queuedContext
            )
        ) { error in
            XCTAssertEqual(error as? PendantImportReceiptError, .evidenceMismatch)
        }
        let queuedReceipt = try XCTUnwrap(
            queuedFixture.store.receipt(captureID: queuedFixture.batch.captureID)
        )
        XCTAssertNil(queuedReceipt.reconciliationVersion)
        XCTAssertNil(queuedReceipt.reconciliationState)
    }

    @MainActor
    func testGroupingRepairDoesNotRecreateRecordingDeletedByUser() throws {
        let sourceKeys = [
            String(repeating: "a", count: 64),
            String(repeating: "b", count: 64),
        ]
        let fixture = try makeReceiptFixture(sourceKeys: sourceKeys)
        defer { try? FileManager.default.removeItem(at: fixture.applicationSupport) }
        try persistAcceptedOriginalSubmission(fixture: fixture)
        let context = ModelContext(fixture.container)
        try PendantImportReceiptStore.markDeletedSourceKeys([sourceKeys[0]], in: context)
        // The store deliberately leaves saving to the caller's transaction;
        // the fixture's accessors read through fresh contexts.
        try context.save()

        XCTAssertTrue(try fixture.store.isBackendAccepted(captureID: fixture.batch.captureID))
        XCTAssertFalse(try fixture.store.isReadyForGroupingRepair(captureID: fixture.batch.captureID))
        XCTAssertThrowsError(
            try PendantImportReceiptStore.beginGroupingRepair(
                captureID: fixture.batch.captureID,
                correctedSourceKeys: [String(repeating: "c", count: 64)],
                correctedRecordedAtMilliseconds: [1],
                correctedDurationMilliseconds: [2],
                in: context
            )
        )
        let receipt = try XCTUnwrap(fixture.store.receipt(captureID: fixture.batch.captureID))
        XCTAssertEqual(receipt.deletedSourceKeys, [sourceKeys[0]])
        XCTAssertNil(receipt.reconciliationVersion)
        XCTAssertNil(receipt.reconciliationState)
    }

    @MainActor
    func testReceiptEligibilityRequiresCleanUniqueServerAcceptedSourcesAndNoUploadWork()
        throws {
        let fixture = try makeReceiptFixture(sourceKeys: [
            String(repeating: "a", count: 64),
            String(repeating: "b", count: 64),
        ])
        defer { try? FileManager.default.removeItem(at: fixture.applicationSupport) }
        try fixture.store.upsert(batch: fixture.batch)
        try fixture.store.upsert(batch: fixture.batch)

        var receipt = try XCTUnwrap(fixture.store.receipt(captureID: fixture.batch.captureID))
        XCTAssertEqual(
            try ModelContext(fixture.container).fetchCount(
                FetchDescriptor<PendantImportReceiptEntity>()
            ),
            1
        )
        XCTAssertEqual(receipt.captureID, fixture.batch.captureID.uuidString.lowercased())
        XCTAssertEqual(receipt.peripheralIdentifier, fixture.batch.peripheralIdentifier.uuidString)
        XCTAssertEqual(
            receipt.bundleRelativePath,
            "PendantCaptures/\(fixture.batch.bundleURL.lastPathComponent)"
        )
        XCTAssertEqual(receipt.orderedSourceKeys, fixture.batch.recordings.map(\.sourceKey))
        XCTAssertEqual(receipt.cleanupDisposition, .retained)
        XCTAssertFalse(try fixture.store.isEligibleForCleanup(captureID: fixture.batch.captureID))

        let context = ModelContext(fixture.container)
        for (index, sourceKey) in fixture.batch.recordings.map(\.sourceKey).enumerated() {
            let recordingID = "server-\(index)"
            let recording = RecordingEntity(
                id: recordingID,
                title: "Pendant \(index)",
                createdAt: "2025-12-11T12:00:00",
                status: "processing"
            )
            context.insert(recording)
            let source = PendantSourceEntity(sourceKey: sourceKey, recordingID: recordingID)
            source.backendAcceptedAt = Date(timeIntervalSince1970: 100 + Double(index))
            context.insert(source)
        }
        context.insert(OutboxItemEntity(kind: "finish", recordingID: "server-1"))
        try context.save()

        XCTAssertFalse(try fixture.store.isEligibleForCleanup(captureID: fixture.batch.captureID))
        let queued = try XCTUnwrap(context.fetch(FetchDescriptor<OutboxItemEntity>()).first)
        context.delete(queued)
        try context.save()

        XCTAssertTrue(try fixture.store.isEligibleForCleanup(captureID: fixture.batch.captureID))
        XCTAssertTrue(try fixture.store.isBackendAccepted(captureID: fixture.batch.captureID))
        receipt = try XCTUnwrap(fixture.store.receipt(captureID: fixture.batch.captureID))
        XCTAssertEqual(receipt.cleanupDisposition, .eligible)
        let snapshot = try XCTUnwrap(fixture.store.snapshot(captureID: fixture.batch.captureID))
        XCTAssertEqual(snapshot.captureID, fixture.batch.captureID)
        XCTAssertEqual(snapshot.storageState, fixture.batch.storageState)
        XCTAssertEqual(snapshot.rangeFirstPage, fixture.batch.resolvedPageRange.firstPage)
        XCTAssertEqual(snapshot.rangeLastPage, fixture.batch.resolvedPageRange.lastPage)
        XCTAssertEqual(snapshot.rangeCount, fixture.batch.resolvedPageRange.count)
        XCTAssertEqual(snapshot.cleanupDisposition, .eligible)
        XCTAssertTrue(snapshot.backendAccepted)

        let missingContext = ModelContext(fixture.container)
        let missingID = "server-1"
        let missingRecording = try XCTUnwrap(missingContext.fetch(FetchDescriptor<RecordingEntity>(
            predicate: #Predicate { $0.id == missingID }
        )).first)
        missingContext.delete(missingRecording)
        try missingContext.save()
        XCTAssertFalse(try fixture.store.isEligibleForCleanup(captureID: fixture.batch.captureID))
        XCTAssertFalse(try fixture.store.isBackendAccepted(captureID: fixture.batch.captureID))
        XCTAssertEqual(
            try fixture.store.receipt(captureID: fixture.batch.captureID)?.cleanupDisposition,
            .retained
        )
    }

    @MainActor
    func testReceiptRejectsBundleOutsideApplicationSupport() throws {
        let fixture = try makeReceiptFixture(sourceKeys: [String(repeating: "f", count: 64)])
        defer { try? FileManager.default.removeItem(at: fixture.applicationSupport) }
        let outside = PendantEncodedImportBatch(
            bundleURL: FileManager.default.temporaryDirectory.appendingPathComponent(
                "outside.pendantcapture"
            ),
            peripheralIdentifier: fixture.batch.peripheralIdentifier,
            opaqueDiagnostics: .empty,
            recordings: fixture.batch.recordings,
            captureID: fixture.batch.captureID,
            storageState: fixture.batch.storageState,
            resolvedPageRange: fixture.batch.resolvedPageRange,
            completionState: fixture.batch.completionState
        )

        XCTAssertThrowsError(try fixture.store.upsert(batch: outside)) { error in
            XCTAssertEqual(error as? PendantImportReceiptError, .invalidBundleLocation)
        }
        XCTAssertEqual(
            try ModelContext(fixture.container).fetchCount(
                FetchDescriptor<PendantImportReceiptEntity>()
            ),
            0
        )
    }

    @MainActor
    func testInterruptedDuplicateAndEmptyReceiptsRemainIneligible() throws {
        let key = String(repeating: "c", count: 64)
        let interrupted = try makeReceiptFixture(
            sourceKeys: [key],
            completionState: .interrupted
        )
        defer { try? FileManager.default.removeItem(at: interrupted.applicationSupport) }
        try interrupted.store.upsert(batch: interrupted.batch)
        let context = ModelContext(interrupted.container)
        let recording = RecordingEntity(
            id: "server-interrupted",
            title: "Interrupted",
            createdAt: "2025-12-11T12:00:00",
            status: "processing"
        )
        context.insert(recording)
        let source = PendantSourceEntity(sourceKey: key, recordingID: recording.id)
        source.backendAcceptedAt = Date()
        context.insert(source)
        try context.save()
        XCTAssertFalse(try interrupted.store.isEligibleForCleanup(captureID: interrupted.batch.captureID))

        let duplicate = try makeReceiptFixture(sourceKeys: [key, key])
        defer { try? FileManager.default.removeItem(at: duplicate.applicationSupport) }
        try duplicate.store.upsert(batch: duplicate.batch)
        XCTAssertFalse(try duplicate.store.isEligibleForCleanup(captureID: duplicate.batch.captureID))

        let empty = try makeReceiptFixture(sourceKeys: [])
        defer { try? FileManager.default.removeItem(at: empty.applicationSupport) }
        try empty.store.upsert(batch: empty.batch)
        XCTAssertFalse(try empty.store.isEligibleForCleanup(captureID: empty.batch.captureID))
    }

    @MainActor
    func testSubmittedDiagnosticOnlyReceiptBecomesEligibleWithoutBackendRows() throws {
        let fixture = try makeReceiptFixture(sourceKeys: [])
        defer { try? FileManager.default.removeItem(at: fixture.applicationSupport) }
        let batch = PendantEncodedImportBatch(
            bundleURL: fixture.batch.bundleURL,
            peripheralIdentifier: fixture.batch.peripheralIdentifier,
            opaqueDiagnostics: OpaqueDiagnosticsSummary(
                pageCount: 3,
                recordCount: 7,
                signatures: [.init(fieldNumber: 77, wireType: 5, occurrenceCount: 7)]
            ),
            recordings: [],
            captureID: fixture.batch.captureID,
            storageState: fixture.batch.storageState,
            resolvedPageRange: fixture.batch.resolvedPageRange,
            completionState: .clean
        )

        try fixture.store.upsert(batch: batch, submissionComplete: true)

        let context = ModelContext(fixture.container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantSourceEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        let snapshot = try XCTUnwrap(fixture.store.snapshot(captureID: batch.captureID))
        XCTAssertTrue(snapshot.backendAccepted)
        XCTAssertEqual(snapshot.cleanupDisposition, .eligible)
    }

    @MainActor
    func testEligibilityReconciliationDoesNotOverwriteCleanupProgressOrFailures() throws {
        let fixture = try makeReceiptFixture(sourceKeys: [String(repeating: "9", count: 64)])
        defer { try? FileManager.default.removeItem(at: fixture.applicationSupport) }
        try fixture.store.upsert(batch: fixture.batch)
        let context = ModelContext(fixture.container)
        let recording = RecordingEntity(
            id: "server-advanced-state",
            title: "Accepted",
            createdAt: "2025-12-11T12:00:00",
            status: "processing"
        )
        context.insert(recording)
        let source = PendantSourceEntity(
            sourceKey: fixture.batch.recordings[0].sourceKey,
            recordingID: recording.id
        )
        source.backendAcceptedAt = Date()
        context.insert(source)
        try context.save()
        XCTAssertTrue(try fixture.store.isEligibleForCleanup(captureID: fixture.batch.captureID))

        for disposition in PendantCleanupDisposition.allCases where
            disposition != .retained && disposition != .eligible {
            try fixture.store.updateDisposition(
                captureID: fixture.batch.captureID,
                to: disposition,
                failureStage: disposition == .failed ? "confirmation" : nil,
                failureMessage: disposition == .failed ? "status timed out" : nil
            )
            XCTAssertEqual(
                try fixture.store.receipt(captureID: fixture.batch.captureID)?.cleanupDisposition,
                disposition
            )
        }
    }

    @MainActor
    func testSuccessfulFinishAtomicallyMarksPendantSourceAcceptedAndReceiptEligible()
        async throws {
        let fixture = try makeReceiptFixture(sourceKeys: [String(repeating: "d", count: 64)])
        defer { try? FileManager.default.removeItem(at: fixture.applicationSupport) }
        try fixture.store.upsert(batch: fixture.batch)
        let context = ModelContext(fixture.container)
        let recording = RecordingEntity(
            id: "server-finish",
            title: "Finish",
            createdAt: "2025-12-11T12:00:00",
            status: "uploading"
        )
        context.insert(recording)
        context.insert(PendantSourceEntity(
            sourceKey: fixture.batch.recordings[0].sourceKey,
            recordingID: recording.id
        ))
        context.insert(OutboxItemEntity(kind: "finish", recordingID: recording.id))
        try context.save()
        let recorder = UploadLifecycleRequestRecorder()
        let sync = SyncEngine(api: makeAPIClient(recorder: recorder))
        var cleanupTriggerCount = 0
        sync.pendantCleanupEligibilityHandler = { cleanupTriggerCount += 1 }
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }

        await sync.flushOutbox()

        let reopened = ModelContext(fixture.container)
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        XCTAssertNotNil(try reopened.fetch(FetchDescriptor<PendantSourceEntity>()).first?.backendAcceptedAt)
        XCTAssertEqual(
            try fixture.store.receipt(captureID: fixture.batch.captureID)?.cleanupDisposition,
            .eligible
        )
        XCTAssertEqual(cleanupTriggerCount, 1)
    }

    @MainActor
    func testRegisterPendantRecordingWritesAudioAndOrdinaryOutbox() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let config = makeServerConfig(generatedOutputLanguage: .german)
        let sync = SyncEngine(
            api: APIClient(config: config),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer { sync.stop() }

        let result = try await sync.registerPendantRecording(fixture.encoded)

        guard case let .registered(recordingID) = result else {
            return XCTFail("expected a newly registered recording")
        }
        let expectedFilename = "pendant-\(fixture.encoded.sourceKey).ogg"
        XCTAssertEqual(
            try Data(contentsOf: fixture.audioDirectory.appendingPathComponent(expectedFilename)),
            fixture.encoded.oggOpus
        )

        let context = ModelContext(fixture.container)
        let sources = try context.fetch(FetchDescriptor<PendantSourceEntity>())
        XCTAssertEqual(sources.count, 1)
        XCTAssertEqual(sources.first?.sourceKey, fixture.encoded.sourceKey)
        XCTAssertEqual(sources.first?.recordingID, recordingID)

        let recordings = try context.fetch(FetchDescriptor<RecordingEntity>())
        XCTAssertEqual(recordings.count, 1)
        XCTAssertEqual(recordings.first?.id, recordingID)
        XCTAssertEqual(recordings.first?.status, "awaiting_upload")
        XCTAssertEqual(recordings.first?.durationS, 1.234)
        XCTAssertEqual(recordings.first?.liveEngine, "none")
        XCTAssertTrue(recordings.first?.isLocalOnly == true)
        XCTAssertEqual(recordings.first?.localAudioPath, expectedFilename)

        let outbox = try context.fetch(FetchDescriptor<OutboxItemEntity>())
            .sorted { $0.createdAt < $1.createdAt }
        XCTAssertEqual(outbox.map(\.kind), ["create", "audio", "finish"])
        XCTAssertEqual(Set(outbox.map(\.recordingID)), [recordingID])
        XCTAssertTrue(outbox.dropFirst().allSatisfy(\.payload.isEmpty))
        let createPayload = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: outbox[0].payload) as? [String: String]
        )
        XCTAssertEqual(createPayload, [
            "device": "Limitless Pendant",
            "output_language": "de",
            "recorded_at": "2023-11-14T22:13:20Z",
        ])
    }

    @MainActor
    func testRegisterPendantRecordingUsesOriginalTimestampForCreatedAtAndTitle() async throws {
        let fixture = try makePendantFixture(recordedAtMilliseconds: 1_765_456_496_000)
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let sync = SyncEngine(api: makeAPIClient(), audioDirectory: fixture.audioDirectory)
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer { sync.stop() }

        _ = try await sync.registerPendantRecording(fixture.encoded)

        let context = ModelContext(fixture.container)
        let recording = try XCTUnwrap(context.fetch(FetchDescriptor<RecordingEntity>()).first)
        XCTAssertEqual(recording.createdAt, "2025-12-11T12:34:56Z")
        XCTAssertEqual(recording.title, "Pendant recording 2025-12-11 12:34")
    }

    @MainActor
    func testRegisterPendantRecordingSkipsKnownSourceBeforeInspectingAudio() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let sync = SyncEngine(api: makeAPIClient(), audioDirectory: fixture.audioDirectory)
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer { sync.stop() }
        let first = try await sync.registerPendantRecording(fixture.encoded)
        guard case let .registered(recordingID) = first else {
            return XCTFail("expected first registration")
        }
        let conflictingAudio = Data("a different recording".utf8)
        let repeatedSource = EncodedPendantRecording(
            sourceKey: fixture.encoded.sourceKey,
            oggOpus: conflictingAudio,
            audioSHA256: "deliberately-invalid",
            packetCount: 99,
            durationMilliseconds: 9999,
            recordedAtMilliseconds: fixture.encoded.recordedAtMilliseconds
        )

        let repeatedResult = try await sync.registerPendantRecording(repeatedSource)
        XCTAssertEqual(repeatedResult, .alreadyRegistered(recordingID: recordingID))

        let context = ModelContext(fixture.container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantSourceEntity>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 3)
        let destination = fixture.audioDirectory.appendingPathComponent(
            "pendant-\(fixture.encoded.sourceKey).ogg"
        )
        XCTAssertEqual(try Data(contentsOf: destination), fixture.encoded.oggOpus)
    }

    @MainActor
    func testRegisterPendantRecordingRepairsUnfinishedOrphanSource() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let sync = SyncEngine(api: makeAPIClient(), audioDirectory: fixture.audioDirectory)
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer { sync.stop() }
        let context = ModelContext(fixture.container)
        let staleRecordingID = "deleted-before-backend-acceptance"
        context.insert(PendantSourceEntity(
            sourceKey: fixture.encoded.sourceKey,
            recordingID: staleRecordingID
        ))
        try context.save()

        let result = try await sync.registerPendantRecording(fixture.encoded)

        guard case let .registered(recordingID) = result else {
            return XCTFail("unfinished orphan source should be replaced")
        }
        XCTAssertNotEqual(recordingID, staleRecordingID)
        let verificationContext = ModelContext(fixture.container)
        let source = try XCTUnwrap(
            verificationContext.fetch(FetchDescriptor<PendantSourceEntity>()).first
        )
        XCTAssertEqual(source.recordingID, recordingID)
        XCTAssertNil(source.backendAcceptedAt)
        XCTAssertEqual(
            try verificationContext.fetchCount(FetchDescriptor<RecordingEntity>()),
            1
        )
        XCTAssertEqual(
            try verificationContext.fetchCount(FetchDescriptor<OutboxItemEntity>()),
            3
        )
    }

    @MainActor
    func testRegisterPendantRecordingRepairsAcceptedOrphanSource() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let sync = SyncEngine(api: makeAPIClient(), audioDirectory: fixture.audioDirectory)
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer { sync.stop() }
        let context = ModelContext(fixture.container)
        let acceptedRecordingID = "accepted-deleted-recording"
        let source = PendantSourceEntity(
            sourceKey: fixture.encoded.sourceKey,
            recordingID: acceptedRecordingID
        )
        source.backendAcceptedAt = Date(timeIntervalSince1970: 1_786_372_000)
        context.insert(source)
        try context.save()
        let result = try await sync.registerPendantRecording(fixture.encoded)

        guard case let .registered(recordingID) = result else {
            return XCTFail("accepted orphan source should be replaced")
        }
        XCTAssertNotEqual(recordingID, acceptedRecordingID)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantSourceEntity>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 3)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: fixture.audioDirectory.appendingPathComponent(
                "pendant-\(fixture.encoded.sourceKey).ogg"
            ).path
        ))
    }

    @MainActor
    func testRegisterPendantRecordingRepairsSourceAndQueuedOutboxWhenRecordingIsMissing()
        async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let sync = SyncEngine(api: makeAPIClient(), audioDirectory: fixture.audioDirectory)
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer { sync.stop() }
        let context = ModelContext(fixture.container)
        let staleRecordingID = "missing-recording"
        context.insert(PendantSourceEntity(
            sourceKey: fixture.encoded.sourceKey,
            recordingID: staleRecordingID
        ))
        for kind in ["create", "edit", "highlight"] {
            context.insert(OutboxItemEntity(kind: kind, recordingID: staleRecordingID))
        }
        try context.save()

        let result = try await sync.registerPendantRecording(fixture.encoded)

        guard case let .registered(recordingID) = result else {
            return XCTFail("stale queued work should be replaced")
        }
        XCTAssertNotEqual(recordingID, staleRecordingID)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantSourceEntity>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>()), 1)
        let queued = try context.fetch(FetchDescriptor<OutboxItemEntity>())
        XCTAssertEqual(Set(queued.map(\.recordingID)), [recordingID])
        XCTAssertEqual(Set(queued.map(\.kind)), ["create", "audio", "finish"])
    }

    @MainActor
    func testRegisterPendantRecordingRechecksSourceAfterAsyncAudioPublication() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let publisher = SuspendingPendantAudioPublisher()
        let sync = SyncEngine(
            api: makeAPIClient(),
            audioDirectory: fixture.audioDirectory,
            pendantAudioPublisher: publisher
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer { sync.stop() }

        let registration = Task {
            try await sync.registerPendantRecording(fixture.encoded)
        }
        await publisher.waitUntilPublicationStarts()
        let context = ModelContext(fixture.container)
        context.insert(RecordingEntity(
            id: "winner-recording",
            title: "Concurrent winner",
            createdAt: "2026-08-09T12:00:00",
            status: "awaiting_upload",
            isLocalOnly: true
        ))
        context.insert(PendantSourceEntity(
            sourceKey: fixture.encoded.sourceKey,
            recordingID: "winner-recording"
        ))
        context.insert(OutboxItemEntity(kind: "create", recordingID: "winner-recording"))
        try context.save()
        await publisher.completePublication(
            relativePath: "pendant-\(fixture.encoded.sourceKey).ogg"
        )

        let result = try await registration.value
        XCTAssertEqual(result, .alreadyRegistered(recordingID: "winner-recording"))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantSourceEntity>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 1)
    }

    @MainActor
    func testRegisterPendantRecordingReusesMatchingOrphan() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let destination = fixture.audioDirectory.appendingPathComponent(
            "pendant-\(fixture.encoded.sourceKey).ogg"
        )
        try fixture.encoded.oggOpus.write(to: destination)
        let sync = SyncEngine(api: makeAPIClient(), audioDirectory: fixture.audioDirectory)
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer { sync.stop() }

        guard case .registered = try await sync.registerPendantRecording(fixture.encoded) else {
            return XCTFail("matching orphan should be registered")
        }

        XCTAssertEqual(try Data(contentsOf: destination), fixture.encoded.oggOpus)
        let context = ModelContext(fixture.container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantSourceEntity>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 3)
    }

    @MainActor
    func testRegisterPendantRecordingRejectsMismatchedOrphanWithoutRows() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let destination = fixture.audioDirectory.appendingPathComponent(
            "pendant-\(fixture.encoded.sourceKey).ogg"
        )
        let orphan = Data("unrelated orphan".utf8)
        try orphan.write(to: destination)
        let sync = SyncEngine(api: makeAPIClient(), audioDirectory: fixture.audioDirectory)
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer { sync.stop() }

        do {
            _ = try await sync.registerPendantRecording(fixture.encoded)
            XCTFail("mismatched orphan should fail closed")
        } catch {
            XCTAssertEqual(
                error as? PendantRecordingRegistrationError,
                .existingAudioMismatch
            )
        }

        XCTAssertEqual(try Data(contentsOf: destination), orphan)
        let context = ModelContext(fixture.container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantSourceEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
    }

    @MainActor
    func testRegisterPendantRecordingRejectsNonCanonicalSourceKey() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let sync = SyncEngine(api: makeAPIClient(), audioDirectory: fixture.audioDirectory)
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer { sync.stop() }
        let uppercaseKey = EncodedPendantRecording(
            sourceKey: fixture.encoded.sourceKey.uppercased(),
            oggOpus: fixture.encoded.oggOpus,
            audioSHA256: fixture.encoded.audioSHA256,
            packetCount: fixture.encoded.packetCount,
            durationMilliseconds: fixture.encoded.durationMilliseconds,
            recordedAtMilliseconds: fixture.encoded.recordedAtMilliseconds
        )

        do {
            _ = try await sync.registerPendantRecording(uppercaseKey)
            XCTFail("noncanonical source key should be rejected")
        } catch {
            XCTAssertEqual(
                error as? PendantRecordingRegistrationError,
                .invalidSourceKey
            )
        }

        XCTAssertTrue(try FileManager.default.contentsOfDirectory(
            atPath: fixture.audioDirectory.path
        ).isEmpty)
        let context = ModelContext(fixture.container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantSourceEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
    }

    @MainActor
    func testRegisterPendantRecordingRejectsAudioDigestMismatch() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let sync = SyncEngine(api: makeAPIClient(), audioDirectory: fixture.audioDirectory)
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer { sync.stop() }
        let wrongDigest = EncodedPendantRecording(
            sourceKey: fixture.encoded.sourceKey,
            oggOpus: fixture.encoded.oggOpus,
            audioSHA256: String(repeating: "b", count: 64),
            packetCount: fixture.encoded.packetCount,
            durationMilliseconds: fixture.encoded.durationMilliseconds,
            recordedAtMilliseconds: fixture.encoded.recordedAtMilliseconds
        )

        do {
            _ = try await sync.registerPendantRecording(wrongDigest)
            XCTFail("audio digest mismatch should be rejected")
        } catch {
            XCTAssertEqual(
                error as? PendantRecordingRegistrationError,
                .audioDigestMismatch
            )
        }

        XCTAssertTrue(try FileManager.default.contentsOfDirectory(
            atPath: fixture.audioDirectory.path
        ).isEmpty)
        let context = ModelContext(fixture.container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantSourceEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
    }

    @MainActor
    func testPendantCreateOutboxUsesQueuedDeviceName() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = CreateRequestRecorder()
        let config = makeServerConfig(generatedOutputLanguage: .german)
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder, config: config),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        guard case let .registered(recordingID) = try await sync.registerPendantRecording(
            fixture.encoded
        ) else {
            return XCTFail("expected a newly registered recording")
        }

        await sync.flushOutbox()

        XCTAssertEqual(recorder.lastCreateBody?["device"] as? String, "Limitless Pendant")
        XCTAssertEqual(recorder.lastCreateBody?["live_engine"] as? String, "none")
        XCTAssertEqual(recorder.lastCreateBody?["output_language"] as? String, "de")
        XCTAssertEqual(
            recorder.lastCreateBody?["recorded_at"] as? String,
            "2023-11-14T22:13:20Z"
        )
        XCTAssertEqual(
            recorder.lastCreateBody?["client_recording_id"] as? String,
            recordingID
        )
        XCTAssertEqual(
            recorder.lastCreateBody?["title"] as? String,
            "Pendant recording 2023-11-14 22:13"
        )
    }

    @MainActor
    func testPendantCreateOutboxCreatesAndAssignsPendantFolder() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = PendantFolderRequestRecorder(folders: [])
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        guard case .registered = try await sync.registerPendantRecording(fixture.encoded) else {
            return XCTFail("expected a newly registered recording")
        }

        await sync.flushOutbox()

        XCTAssertEqual(
            recorder.requestPaths.prefix(4),
            [
                "POST /v1/recordings",
                "GET /v1/folders",
                "POST /v1/folders",
                "POST /v1/recordings/server-pendant-id/edits",
            ]
        )
        XCTAssertEqual(recorder.createdFolderName, "Pendant")
        XCTAssertEqual(recorder.assignedFolderID, "folder-pendant")

        let context = ModelContext(fixture.container)
        let recording = try XCTUnwrap(
            context.fetch(FetchDescriptor<RecordingEntity>()).first
        )
        XCTAssertEqual(recording.id, "server-pendant-id")
        XCTAssertFalse(recording.isLocalOnly)
        XCTAssertEqual(recording.folderID, "folder-pendant")
        XCTAssertEqual(recording.folderName, "Pendant")
        XCTAssertNil(recording.folderIcon)
    }

    @MainActor
    func testPendantCreateOutboxReusesCaseInsensitiveFolderDeterministically() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = PendantFolderRequestRecorder(folders: [
            ["id": "folder-z", "name": "PENDANT", "recordings": 1],
            ["id": "folder-a", "name": "pendant", "recordings": 2],
        ])
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        guard case .registered = try await sync.registerPendantRecording(fixture.encoded) else {
            return XCTFail("expected a newly registered recording")
        }

        await sync.flushOutbox()

        XCTAssertNil(recorder.createdFolderName)
        XCTAssertEqual(recorder.assignedFolderID, "folder-a")
        let recording = try XCTUnwrap(
            ModelContext(fixture.container).fetch(FetchDescriptor<RecordingEntity>()).first
        )
        XCTAssertEqual(recording.folderID, "folder-a")
        XCTAssertEqual(recording.folderName, "pendant")
    }

    @MainActor
    func testPendantFolderAssignmentFailureRetainsLocalCreateForRetry() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = PendantFolderRequestRecorder(
            folders: [["id": "folder-pendant", "name": "Pendant", "recordings": 0]],
            editStatus: 503
        )
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        guard case let .registered(localID) = try await sync.registerPendantRecording(
            fixture.encoded
        ) else {
            return XCTFail("expected a newly registered recording")
        }

        await sync.flushOutbox()

        let context = ModelContext(fixture.container)
        let recording = try XCTUnwrap(context.fetch(FetchDescriptor<RecordingEntity>(
            predicate: #Predicate { $0.id == localID }
        )).first)
        XCTAssertTrue(recording.isLocalOnly)
        XCTAssertNil(recording.folderID)
        let createItem = try XCTUnwrap(context.fetch(FetchDescriptor<OutboxItemEntity>())
            .first(where: { $0.kind == "create" }))
        XCTAssertEqual(createItem.recordingID, localID)
        XCTAssertEqual(createItem.attempts, 1)
    }

    @MainActor
    func testRecordingStartFreezesOutputLanguageWhenOnlineCreateFallsBackToOffline() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = CreateRequestRecorder(responseStatuses: [503])
        let config = makeServerConfig(generatedOutputLanguage: .english)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = { request in
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/v1/health"):
                (200, Data(#"{"ok":true}"#.utf8))
            case ("GET", "/v1/recordings"):
                (200, Data(#"{"recordings":[]}"#.utf8))
            default:
                recorder.respond(to: request)
            }
        }
        let api = APIClient(
            config: config,
            session: URLSession(configuration: configuration)
        )
        let sync = SyncEngine(api: api, audioDirectory: fixture.audioDirectory)
        await sync.start(container: fixture.container)
        await sync.tick()
        sync.stop()
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        XCTAssertTrue(sync.serverReachable)
        let coordinator = RecordingCoordinator(api: api, sync: sync, config: config)
        coordinator.audioSourceOverride = TestIdleAudioSource()

        await coordinator.start(engineChoice: .onDevice)
        let localID = try XCTUnwrap(coordinator.currentRecordingID)
        defer {
            try? FileManager.default.removeItem(
                at: StoreSupport.audioDirectory().appendingPathComponent("\(localID).m4a")
            )
        }
        config.generatedOutputLanguage = .german
        await coordinator.stop()

        let createItem = try XCTUnwrap(
            ModelContext(fixture.container).fetch(FetchDescriptor<OutboxItemEntity>())
                .first(where: { $0.kind == "create" })
        )
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: createItem.payload) as? [String: String]
        )
        XCTAssertEqual(payload["output_language"], "en")
        XCTAssertEqual(recorder.lastCreateBody?["output_language"] as? String, "en")
    }

    @MainActor
    func testOrdinaryQueuedCreateKeepsOutputLanguageSnapshotAfterPreferenceChanges() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = CreateRequestRecorder()
        let config = makeServerConfig(generatedOutputLanguage: .english)
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder, config: config),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        let context = ModelContext(fixture.container)
        let localID = "local-output-language-snapshot"
        context.insert(RecordingEntity(
            id: localID,
            title: "Ordinary recording",
            createdAt: "2026-08-11T12:00:00",
            status: "awaiting_upload",
            liveEngine: "on_device",
            isLocalOnly: true
        ))
        try context.save()

        sync.enqueueRecordingCreate(
            recordingID: localID,
            outputLanguage: config.generatedOutputLanguage.resolved(
                preferredLanguages: ["en-US"]
            )
        )
        config.generatedOutputLanguage = .german
        await sync.flushOutbox()

        XCTAssertEqual(recorder.lastCreateBody?["output_language"] as? String, "en")
    }

    @MainActor
    func testLegacyEmptyCreatePayloadFreezesFallbackBeforeFailedPost() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = CreateRequestRecorder(responseStatuses: [503, 200])
        let config = makeServerConfig(generatedOutputLanguage: .german)
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder, config: config),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        let context = ModelContext(fixture.container)
        let localID = "local-legacy-empty-output-language"
        context.insert(RecordingEntity(
            id: localID,
            title: "Legacy ordinary recording",
            createdAt: "2026-08-11T12:00:00",
            status: "awaiting_upload",
            liveEngine: "on_device",
            isLocalOnly: true
        ))
        context.insert(OutboxItemEntity(kind: "create", recordingID: localID))
        try context.save()

        await sync.flushOutbox()

        let frozenItem = try XCTUnwrap(
            ModelContext(fixture.container).fetch(FetchDescriptor<OutboxItemEntity>())
                .first(where: { $0.kind == "create" })
        )
        let frozenPayload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: frozenItem.payload) as? [String: String]
        )
        XCTAssertEqual(frozenPayload["output_language"], "de")

        config.generatedOutputLanguage = .english
        await sync.flushOutbox()

        XCTAssertEqual(recorder.lastCreateBody?["output_language"] as? String, "de")
    }

    @MainActor
    func testOrdinaryEmptyCreatePayloadFallsBackToCurrentDeviceName() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = CreateRequestRecorder()
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        let context = ModelContext(fixture.container)
        let localID = "local-ordinary"
        context.insert(RecordingEntity(
            id: localID,
            title: "Ordinary recording",
            createdAt: "2026-08-09T12:00:00",
            status: "awaiting_upload",
            liveEngine: "on_device",
            isLocalOnly: true
        ))
        context.insert(OutboxItemEntity(kind: "create", recordingID: localID))
        try context.save()

        await sync.flushOutbox()

        XCTAssertEqual(recorder.lastCreateBody?["device"] as? String, UIDevice.current.name)
        XCTAssertEqual(recorder.lastCreateBody?["live_engine"] as? String, "on_device")
        XCTAssertNil(recorder.lastCreateBody?["recorded_at"])
    }

    @MainActor
    func testLegacyDeviceOnlyCreatePayloadFreezesFallbackBeforeFailedPost() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = CreateRequestRecorder(responseStatuses: [503, 200])
        let config = makeServerConfig(generatedOutputLanguage: .german)
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder, config: config),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        let context = ModelContext(fixture.container)
        let localID = "local-legacy-pendant"
        context.insert(RecordingEntity(
            id: localID,
            title: "Legacy Pendant recording",
            createdAt: "2025-12-11T12:34:56",
            status: "awaiting_upload",
            liveEngine: "none",
            isLocalOnly: true
        ))
        context.insert(OutboxItemEntity(
            kind: "create",
            recordingID: localID,
            payload: Data(#"{"device":"Limitless Pendant"}"#.utf8)
        ))
        try context.save()

        await sync.flushOutbox()

        let frozenItem = try XCTUnwrap(
            ModelContext(fixture.container).fetch(FetchDescriptor<OutboxItemEntity>())
                .first(where: { $0.kind == "create" })
        )
        let frozenPayload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: frozenItem.payload) as? [String: String]
        )
        XCTAssertEqual(frozenPayload["device"], "Limitless Pendant")
        XCTAssertEqual(frozenPayload["output_language"], "de")

        config.generatedOutputLanguage = .english
        await sync.flushOutbox()

        XCTAssertEqual(recorder.lastCreateBody?["device"] as? String, "Limitless Pendant")
        XCTAssertEqual(recorder.lastCreateBody?["output_language"] as? String, "de")
        XCTAssertNil(recorder.lastCreateBody?["recorded_at"])
    }

    @MainActor
    func testOverlappingTicksAreSingleFlightAndCoalesceOneFollowUp() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = OverlappingTickRequestRecorder()
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        sync.stop()
        defer {
            sync.stop()
            OverlappingTickURLProtocol.handler = nil
        }
        let context = ModelContext(fixture.container)
        context.insert(RecordingEntity(
            id: "local-overlap",
            title: "Ordinary recording",
            createdAt: "2026-08-09T12:00:00",
            status: "awaiting_upload",
            liveEngine: "on_device",
            isLocalOnly: true
        ))
        context.insert(OutboxItemEntity(kind: "create", recordingID: "local-overlap"))
        try context.save()

        // Turning networking back on starts the first tick. Its create response
        // is held until a duplicate create arrives or the controlled timeout ends.
        sync.simulateOffline = false
        await fulfillment(of: [recorder.firstCreateStarted], timeout: 2)
        let overlappingTick = Task { await sync.tick() }

        await overlappingTick.value
        await fulfillment(of: [recorder.twoLibraryRefreshes], timeout: 3)

        XCTAssertEqual(recorder.createRequestCount, 1)
        XCTAssertEqual(recorder.libraryRequestCount, 2)
    }

    @MainActor
    func testCreateRemapUpdatesPendantSourceRecordingID() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        // Pendant creates assign the "Pendant" folder inside the same
        // transaction as the remap, so the stub must serve the folder
        // endpoints too or the whole create rolls back for retry.
        let recorder = PendantFolderRequestRecorder(
            folders: [["id": "folder-pendant", "name": "Pendant", "recordings": 0]]
        )
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        guard case let .registered(localID) = try await sync.registerPendantRecording(fixture.encoded) else {
            return XCTFail("expected a local registration")
        }

        await sync.flushOutbox()

        let context = ModelContext(fixture.container)
        let source = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantSourceEntity>()).first
        )
        XCTAssertNotEqual(source.recordingID, localID)
        XCTAssertEqual(source.recordingID, CreateRequestRecorder.serverRecordingID)
        let recording = try XCTUnwrap(
            context.fetch(FetchDescriptor<RecordingEntity>()).first
        )
        XCTAssertEqual(recording.id, CreateRequestRecorder.serverRecordingID)
        XCTAssertFalse(recording.isLocalOnly)
        let queued = try context.fetch(FetchDescriptor<OutboxItemEntity>())
        XCTAssertEqual(Set(queued.map(\.recordingID)), [CreateRequestRecorder.serverRecordingID])
    }

    @MainActor
    func testPendantSourceDoesNotCascadeWhenRecordingEntityIsDeletedDirectly() throws {
        let container = try StoreSupport.container(inMemory: true)
        let context = ModelContext(container)
        let recording = RecordingEntity(
            id: "recording-id",
            title: "Pendant recording",
            createdAt: "2026-08-09T12:00:00",
            status: "processing"
        )
        let source = PendantSourceEntity(
            sourceKey: String(repeating: "a", count: 64),
            recordingID: recording.id
        )
        context.insert(recording)
        context.insert(source)
        try context.save()

        context.delete(recording)
        try context.save()

        XCTAssertTrue(try context.fetch(FetchDescriptor<RecordingEntity>()).isEmpty)
        let sources = try context.fetch(FetchDescriptor<PendantSourceEntity>())
        XCTAssertEqual(sources.count, 1)
        XCTAssertEqual(sources.first?.recordingID, "recording-id")
    }

    @MainActor
    func testDeleteLocalOnlyRecordingRemovesQueueSourceAndOwnedAudioWithoutNetwork() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = UploadLifecycleRequestRecorder()
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        let context = ModelContext(fixture.container)
        let recordingID = "local-delete-me"
        let relativePath = "local-delete-me.m4a"
        try Data("test audio".utf8).write(
            to: fixture.audioDirectory.appendingPathComponent(relativePath)
        )
        let recording = RecordingEntity(
            id: recordingID,
            title: "Local recording",
            createdAt: "2026-08-09T12:00:00",
            status: "awaiting_upload",
            isLocalOnly: true
        )
        recording.localAudioPath = relativePath
        context.insert(recording)
        let sourceKey = String(repeating: "c", count: 64)
        context.insert(PendantSourceEntity(
            sourceKey: sourceKey,
            recordingID: recordingID
        ))
        for kind in ["create", "audio", "finish"] {
            context.insert(OutboxItemEntity(kind: kind, recordingID: recordingID))
        }
        try context.insert(makePendantReceipt(sourceKey: sourceKey))
        try context.save()

        try await sync.deleteRecording(id: recordingID)

        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantSourceEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.audioDirectory.appendingPathComponent(relativePath).path
        ))
        XCTAssertEqual(recorder.requestPaths, [])
        let receipts = try context.fetch(FetchDescriptor<PendantImportReceiptEntity>())
        let sources = try context.fetch(FetchDescriptor<PendantSourceEntity>())
        let recordings = try context.fetch(FetchDescriptor<RecordingEntity>())
        XCTAssertEqual(receipts.first?.deletedSourceKeys, [sourceKey])
        let pipeline = try XCTUnwrap(PendantImportPipelineSnapshot.make(
            receipt: receipts.first,
            sources: sources,
            recordings: recordings
        ))
        XCTAssertEqual(pipeline.waitingCount, 0)
        XCTAssertEqual(pipeline.readyCount, 1)
        XCTAssertFalse(pipeline.hasUnfinishedCopyWork)

        let history = try PendantImportHistorySnapshot.make(
            receipt: XCTUnwrap(receipts.first),
            sources: sources,
            recordings: recordings
        )
        XCTAssertEqual(history.recordings.first?.availability, .deleted)
        XCTAssertEqual(history.uploadSummary, "Complete")

        // A completed cleanup also repairs status for a deletion made by an older build.
        let legacyReceipt = try XCTUnwrap(receipts.first)
        legacyReceipt.deletedSourceKeys = []
        legacyReceipt.cleanupDisposition = .cleaned
        try context.save()
        let legacyPipeline = try XCTUnwrap(PendantImportPipelineSnapshot.make(
            receipt: legacyReceipt,
            sources: [],
            recordings: []
        ))
        XCTAssertEqual(legacyPipeline.waitingCount, 0)
        XCTAssertEqual(legacyPipeline.readyCount, 1)
        XCTAssertEqual(
            PendantImportHistorySnapshot.make(
                receipt: legacyReceipt,
                sources: [],
                recordings: []
            ).uploadSummary,
            "Complete"
        )
    }

    @MainActor
    func testDeleteUnfinishedServerRecordingCallsRemoteAndRemovesPendantSource() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = UploadLifecycleRequestRecorder()
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        let context = ModelContext(fixture.container)
        let recordingID = "server-delete-me"
        let recording = RecordingEntity(
            id: recordingID,
            title: "Uploaded Pendant recording",
            createdAt: "2026-08-09T12:00:00",
            status: "processing"
        )
        context.insert(recording)
        let sourceKey = String(repeating: "d", count: 64)
        context.insert(PendantSourceEntity(
            sourceKey: sourceKey,
            recordingID: recordingID
        ))
        context.insert(OutboxItemEntity(kind: "finish", recordingID: recordingID))
        let receipt = try makePendantReceipt(sourceKey: sourceKey)
        receipt.submissionCompletedAt = Date(timeIntervalSince1970: 1_786_372_000)
        context.insert(receipt)
        try context.save()

        try await sync.deleteRecording(id: recordingID)

        XCTAssertEqual(recorder.requestPaths, ["DELETE /v1/recordings/server-delete-me"])
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantSourceEntity>()), 0)
        let persistedReceipt = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantImportReceiptEntity>()).first
        )
        let history = PendantImportHistorySnapshot.make(
            receipt: persistedReceipt,
            sources: [],
            recordings: []
        )
        XCTAssertEqual(history.recordings.first?.availability, .deleted)
        XCTAssertEqual(history.uploadSummary, "Complete")
    }

    @MainActor
    func testDeleteBackendAcceptedServerRecordingRemovesPendantSource() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = UploadLifecycleRequestRecorder()
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        let context = ModelContext(fixture.container)
        let recordingID = "server-delete-accepted"
        context.insert(RecordingEntity(
            id: recordingID,
            title: "Uploaded Pendant recording",
            createdAt: "2026-08-09T12:00:00",
            status: "processing"
        ))
        let source = PendantSourceEntity(
            sourceKey: String(repeating: "e", count: 64),
            recordingID: recordingID
        )
        source.backendAcceptedAt = Date(timeIntervalSince1970: 1_786_372_000)
        context.insert(source)
        try context.save()

        try await sync.deleteRecording(id: recordingID)

        XCTAssertEqual(
            recorder.requestPaths,
            ["DELETE /v1/recordings/server-delete-accepted"]
        )
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantSourceEntity>()), 0)
    }

    @MainActor
    func testDeleteRejectsRecordingProtectedByActiveGroupingRepair() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = ReconciliationDeleteRecorder(status: 200)
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }

        let sourceKey = String(repeating: "f", count: 64)
        let correctedSourceKey = String(repeating: "d", count: 64)
        let recordingID = "split-protected-by-repair"
        let context = ModelContext(fixture.container)
        context.insert(RecordingEntity(
            id: recordingID,
            title: "Split Pendant recording",
            createdAt: "2026-08-09T12:00:00",
            status: "ready"
        ))
        let source = PendantSourceEntity(sourceKey: sourceKey, recordingID: recordingID)
        source.backendAcceptedAt = Date(timeIntervalSince1970: 1_786_372_000)
        context.insert(source)
        try insertAuthorizedReconciliationRetirement(
            supersededSourceKey: sourceKey,
            correctedSourceKey: correctedSourceKey,
            correctedRecordingID: "corrected-protected-by-repair",
            in: context
        )
        try context.save()

        do {
            try await sync.deleteRecording(id: recordingID)
            XCTFail("active grouping repair must block ordinary deletion")
        } catch {
            XCTAssertEqual(error as? RecordingDeletionError, .groupingRepairInProgress)
        }
        XCTAssertEqual(recorder.requestPaths, [])
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>()), 2)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantSourceEntity>()), 2)
    }

    @MainActor
    func testReconciliationRetirementTreatsRemote404AsAlreadyRetiredWithoutChangingReceipt() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = ReconciliationDeleteRecorder(status: 404)
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }

        let sourceKey = String(repeating: "f", count: 64)
        let correctedSourceKey = String(repeating: "d", count: 64)
        let correctedRecordingID = "corrected-server-recording"
        let recordingID = "split-server-recording"
        let relativePath = "split-server-recording.ogg"
        let audioURL = fixture.audioDirectory.appendingPathComponent(relativePath)
        try Data("superseded audio".utf8).write(to: audioURL)
        let context = ModelContext(fixture.container)
        let recording = RecordingEntity(
            id: recordingID,
            title: "Split Pendant recording",
            createdAt: "2026-08-09T12:00:00",
            status: "ready"
        )
        recording.localAudioPath = relativePath
        context.insert(recording)
        let source = PendantSourceEntity(sourceKey: sourceKey, recordingID: recordingID)
        source.backendAcceptedAt = Date(timeIntervalSince1970: 1_786_372_000)
        context.insert(source)
        let receipt = try insertAuthorizedReconciliationRetirement(
            supersededSourceKey: sourceKey,
            correctedSourceKey: correctedSourceKey,
            correctedRecordingID: correctedRecordingID,
            in: context
        )
        for kind in ["create", "audio", "finish"] {
            context.insert(OutboxItemEntity(kind: kind, recordingID: recordingID))
        }
        try context.save()

        try await sync.retirePendantRecordingForReconciliation(sourceKey: sourceKey)
        try await sync.retirePendantRecordingForReconciliation(sourceKey: sourceKey)

        XCTAssertEqual(recorder.requestPaths, ["DELETE /v1/recordings/\(recordingID)"])
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<RecordingEntity>()).map(\.id),
            [correctedRecordingID]
        )
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<PendantSourceEntity>()).map(\.sourceKey),
            [correctedSourceKey]
        )
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
        let captureID = receipt.captureID
        let persistedReceipt = try XCTUnwrap(context.fetch(
            FetchDescriptor<PendantImportReceiptEntity>(
                predicate: #Predicate { $0.captureID == captureID }
            )
        ).first)
        XCTAssertEqual(persistedReceipt.orderedSourceKeys, [sourceKey, correctedSourceKey])
        XCTAssertEqual(persistedReceipt.correctedSourceKeys, [correctedSourceKey])
        XCTAssertEqual(persistedReceipt.supersededSourceKeys, [sourceKey])
        XCTAssertEqual(persistedReceipt.deletedSourceKeys, [])
        XCTAssertEqual(persistedReceipt.reconciliationState, .retiringSuperseded)
    }

    @MainActor
    func testReconciliationRetirementPreservesLocalStateWhenRemoteDeleteFails() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = ReconciliationDeleteRecorder(status: 503)
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }

        let sourceKey = String(repeating: "e", count: 64)
        let correctedSourceKey = String(repeating: "c", count: 64)
        let correctedRecordingID = "corrected-delete-failed"
        let recordingID = "split-delete-failed"
        let relativePath = "split-delete-failed.ogg"
        let audioURL = fixture.audioDirectory.appendingPathComponent(relativePath)
        try Data("retain audio".utf8).write(to: audioURL)
        let context = ModelContext(fixture.container)
        let recording = RecordingEntity(
            id: recordingID,
            title: "Split Pendant recording",
            createdAt: "2026-08-09T12:00:00",
            status: "ready"
        )
        recording.localAudioPath = relativePath
        context.insert(recording)
        let source = PendantSourceEntity(sourceKey: sourceKey, recordingID: recordingID)
        source.backendAcceptedAt = Date(timeIntervalSince1970: 1_786_372_000)
        context.insert(source)
        let receipt = try insertAuthorizedReconciliationRetirement(
            supersededSourceKey: sourceKey,
            correctedSourceKey: correctedSourceKey,
            correctedRecordingID: correctedRecordingID,
            in: context
        )
        context.insert(OutboxItemEntity(kind: "finish", recordingID: recordingID))
        let markerKey = "ph-" + String(repeating: "9", count: 64)
        let marker = PendantHighlightMarkerEntity(
            markerKey: markerKey,
            sourceKey: sourceKey,
            recordingID: recordingID,
            timeMilliseconds: 1234,
            projectionRaw: PendantHighlightProjection.leadingSeam.rawValue
        )
        marker.stateRaw = PendantHighlightMarkerState.moving.rawValue
        marker.serverHighlightID = "server-highlight-before-failure"
        marker.lastTechnicalError = "preserve reconciliation marker error"
        marker.updatedAt = Date(timeIntervalSince1970: 1111)
        marker.moveOldRecordingID = recordingID
        marker.moveTargetRecordingID = correctedRecordingID
        marker.moveOldTimeMilliseconds = 1234
        marker.moveTargetTimeMilliseconds = 5678
        marker.moveStepRaw = PendantHighlightMoveStep.oldDeleted.rawValue
        context.insert(marker)
        let markerWork = OutboxItemEntity(
            kind: "highlight_move",
            recordingID: correctedRecordingID,
            payload: Data(markerKey.utf8)
        )
        markerWork.id = "reconciliation-marker-work"
        markerWork.createdAt = Date(timeIntervalSince1970: 2222)
        markerWork.attempts = 4
        context.insert(markerWork)
        try context.save()

        do {
            try await sync.retirePendantRecordingForReconciliation(sourceKey: sourceKey)
            XCTFail("server failure should remain retryable")
        } catch {
            XCTAssertEqual((error as? APIError)?.httpStatus, 503)
        }

        XCTAssertEqual(recorder.requestPaths, ["DELETE /v1/recordings/\(recordingID)"])
        XCTAssertEqual(
            try Set(context.fetch(FetchDescriptor<RecordingEntity>()).map(\.id)),
            Set([recordingID, correctedRecordingID])
        )
        XCTAssertEqual(
            try Set(context.fetch(FetchDescriptor<PendantSourceEntity>()).map(\.sourceKey)),
            Set([sourceKey, correctedSourceKey])
        )
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 2)
        let restoredMarker = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantHighlightMarkerEntity>()).first
        )
        XCTAssertEqual(restoredMarker.recordingID, recordingID)
        XCTAssertEqual(restoredMarker.timeMilliseconds, 1234)
        XCTAssertEqual(restoredMarker.projectionRaw, "leading_seam")
        XCTAssertEqual(restoredMarker.stateRaw, "moving")
        XCTAssertEqual(restoredMarker.serverHighlightID, "server-highlight-before-failure")
        XCTAssertEqual(restoredMarker.lastTechnicalError, "preserve reconciliation marker error")
        XCTAssertEqual(restoredMarker.updatedAt, Date(timeIntervalSince1970: 1111))
        XCTAssertEqual(restoredMarker.moveOldRecordingID, recordingID)
        XCTAssertEqual(restoredMarker.moveTargetRecordingID, correctedRecordingID)
        XCTAssertEqual(restoredMarker.moveOldTimeMilliseconds, 1234)
        XCTAssertEqual(restoredMarker.moveTargetTimeMilliseconds, 5678)
        XCTAssertEqual(restoredMarker.moveStepRaw, "old_deleted")
        let restoredMarkerWork = try XCTUnwrap(
            context.fetch(FetchDescriptor<OutboxItemEntity>()).first {
                $0.id == "reconciliation-marker-work"
            }
        )
        XCTAssertEqual(restoredMarkerWork.kind, "highlight_move")
        XCTAssertEqual(restoredMarkerWork.recordingID, correctedRecordingID)
        XCTAssertEqual(restoredMarkerWork.payload, Data(markerKey.utf8))
        XCTAssertEqual(restoredMarkerWork.createdAt, Date(timeIntervalSince1970: 2222))
        XCTAssertEqual(restoredMarkerWork.attempts, 4)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
        let captureID = receipt.captureID
        let persistedReceipt = try XCTUnwrap(context.fetch(
            FetchDescriptor<PendantImportReceiptEntity>(
                predicate: #Predicate { $0.captureID == captureID }
            )
        ).first)
        XCTAssertEqual(persistedReceipt.orderedSourceKeys, [sourceKey, correctedSourceKey])
        XCTAssertEqual(persistedReceipt.correctedSourceKeys, [correctedSourceKey])
        XCTAssertEqual(persistedReceipt.supersededSourceKeys, [sourceKey])
        XCTAssertEqual(persistedReceipt.deletedSourceKeys, [])
        XCTAssertEqual(persistedReceipt.reconciliationState, .retiringSuperseded)
    }

    @MainActor
    func testRefreshCannotRestoreMarkerAfterSuccessfulReconciliationRetirement()
        async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let sourceKey = String(repeating: "8", count: 64)
        let correctedSourceKey = String(repeating: "7", count: 64)
        let correctedRecordingID = "corrected-versioned-retirement"
        let recordingID = "split-versioned-retirement"
        let markerKey = "ph-" + String(repeating: "6", count: 64)
        let recorder = ReconciliationConcurrencyRecorder(
            holdHighlightDelete: true,
            libraryRecordingID: correctedRecordingID,
            highlightClientID: markerKey
        )
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            OverlappingTickURLProtocol.handler = nil
        }
        let seed = ModelContext(fixture.container)
        seed.insert(RecordingEntity(
            id: recordingID,
            title: "Split Pendant recording",
            createdAt: "2026-08-09T12:00:00",
            status: "ready"
        ))
        let source = PendantSourceEntity(sourceKey: sourceKey, recordingID: recordingID)
        source.backendAcceptedAt = Date(timeIntervalSince1970: 1_786_372_000)
        seed.insert(source)
        try insertAuthorizedReconciliationRetirement(
            supersededSourceKey: sourceKey,
            correctedSourceKey: correctedSourceKey,
            correctedRecordingID: correctedRecordingID,
            in: seed
        )
        let marker = PendantHighlightMarkerEntity(
            markerKey: markerKey,
            sourceKey: sourceKey,
            recordingID: recordingID,
            timeMilliseconds: 1234,
            projectionRaw: PendantHighlightProjection.exactAudioPosition.rawValue
        )
        marker.stateRaw = PendantHighlightMarkerState.submitted.rawValue
        marker.serverHighlightID = "server-highlight-versioned-retirement"
        seed.insert(marker)
        try seed.save()

        let retirement = Task {
            try await sync.retirePendantRecordingForReconciliation(sourceKey: sourceKey)
        }
        try await waitUntil { recorder.hasHeldHighlightDelete }
        let refresh = Task { await sync.refreshLibrary() }
        try await waitUntil { recorder.hasObservedRecordingsList }
        try await waitUntil {
            let context = ModelContext(fixture.container)
            let id = recordingID
            return try context.fetchCount(FetchDescriptor<RecordingEntity>(
                predicate: #Predicate { $0.id == id }
            )) == 0
        }

        recorder.releaseHeldHighlightDelete()
        try await retirement.value
        await refresh.value

        let reopened = ModelContext(fixture.container)
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<PendantHighlightMarkerEntity>()), 0)
        XCTAssertEqual(
            try reopened.fetch(FetchDescriptor<OutboxItemEntity>()).filter {
                $0.payload == Data(markerKey.utf8)
            }.count,
            0
        )
    }

    @MainActor
    func testReconciliationOwnerReleaseCoversAliasAddedByInFlightRemap() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let sourceKey = String(repeating: "5", count: 64)
        let correctedSourceKey = String(repeating: "4", count: 64)
        let correctedRecordingID = "corrected-live-owner-remap"
        let localRecordingID = "local-live-owner-remap"
        let serverRecordingID = "server-live-owner-remap"
        let markerKey = "ph-" + String(repeating: "3", count: 64)
        let holdingRecordingID = "aaa-hold-live-owner-remap"
        let holdingMarkerKey = "ph-" + String(repeating: "2", count: 64)
        let recorder = ReconciliationConcurrencyRecorder(
            holdRecordingCreate: true,
            holdRecordingDelete: true,
            holdHighlightCreateRecordingID: holdingRecordingID,
            createdRecordingID: serverRecordingID,
            highlightClientID: markerKey,
            heldHighlightCreateClientID: holdingMarkerKey
        )
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            OverlappingTickURLProtocol.handler = nil
        }
        let seed = ModelContext(fixture.container)
        let localRecording = RecordingEntity(
            id: localRecordingID,
            title: "Local split recording",
            createdAt: "2026-08-09T12:00:00",
            status: "ready"
        )
        seed.insert(localRecording)
        let source = PendantSourceEntity(sourceKey: sourceKey, recordingID: localRecordingID)
        source.backendAcceptedAt = Date(timeIntervalSince1970: 1_786_372_000)
        seed.insert(source)
        try insertAuthorizedReconciliationRetirement(
            supersededSourceKey: sourceKey,
            correctedSourceKey: correctedSourceKey,
            correctedRecordingID: correctedRecordingID,
            in: seed
        )
        localRecording.status = "awaiting_upload"
        localRecording.liveEngine = "none"
        localRecording.isLocalOnly = true
        seed.insert(OutboxItemEntity(kind: "create", recordingID: localRecordingID))
        try seed.save()

        let flush = Task { await sync.flushOutbox() }
        try await waitUntil { recorder.hasHeldRecordingCreate }
        let retirement = Task {
            try await sync.retirePendantRecordingForReconciliation(sourceKey: sourceKey)
        }
        try await waitUntil { recorder.hasHeldRecordingDelete }

        recorder.releaseHeldRecordingCreate()
        await flush.value
        let enqueue = ModelContext(fixture.container)
        enqueue.insert(RecordingEntity(
            id: holdingRecordingID,
            title: "Hold flush",
            createdAt: "2026-08-09T12:00:02",
            status: "ready"
        ))
        let holdingMarker = PendantHighlightMarkerEntity(
            markerKey: holdingMarkerKey,
            sourceKey: String(repeating: "1", count: 64),
            recordingID: holdingRecordingID,
            timeMilliseconds: 1111,
            projectionRaw: PendantHighlightProjection.exactAudioPosition.rawValue
        )
        enqueue.insert(holdingMarker)
        enqueue.insert(OutboxItemEntity(
            kind: "highlight_create",
            recordingID: holdingRecordingID,
            payload: Data(holdingMarkerKey.utf8)
        ))
        let marker = PendantHighlightMarkerEntity(
            markerKey: markerKey,
            sourceKey: sourceKey,
            recordingID: serverRecordingID,
            timeMilliseconds: 4321,
            projectionRaw: PendantHighlightProjection.exactAudioPosition.rawValue
        )
        enqueue.insert(marker)
        enqueue.insert(OutboxItemEntity(
            kind: "highlight_create",
            recordingID: serverRecordingID,
            payload: Data(markerKey.utf8)
        ))
        try enqueue.save()

        let holdingFlush = Task { await sync.flushOutbox() }
        try await waitUntil { recorder.hasHeldHighlightCreate }
        XCTAssertFalse(recorder.requestPaths.contains(
            "POST /v1/recordings/\(serverRecordingID)/highlights"
        ))

        recorder.releaseHeldRecordingDelete()
        try await retirement.value
        recorder.releaseHeldHighlightCreate()
        await holdingFlush.value
        await sync.flushOutbox()

        XCTAssertTrue(recorder.requestPaths.contains(
            "POST /v1/recordings/\(serverRecordingID)/highlights"
        ))
        let reopened = ModelContext(fixture.container)
        XCTAssertEqual(
            try reopened.fetch(FetchDescriptor<PendantHighlightMarkerEntity>()).first {
                $0.markerKey == markerKey
            }?.stateRaw,
            PendantHighlightMarkerState.submitted.rawValue
        )
    }

    @MainActor
    func testReconciliationRetirementRejectsNonRetiringSourceWithoutRequestOrMutation()
        async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = ReconciliationDeleteRecorder(status: 200)
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }

        let sourceKey = String(repeating: "b", count: 64)
        let recordingID = "non-retiring-recording"
        let relativePath = "non-retiring-recording.ogg"
        let audioURL = fixture.audioDirectory.appendingPathComponent(relativePath)
        try Data("keep unauthorized audio".utf8).write(to: audioURL)
        let context = ModelContext(fixture.container)
        let recording = RecordingEntity(
            id: recordingID,
            title: "Ordinary Pendant recording",
            createdAt: "2026-08-09T12:00:00",
            status: "ready"
        )
        recording.localAudioPath = relativePath
        context.insert(recording)
        context.insert(PendantSourceEntity(sourceKey: sourceKey, recordingID: recordingID))
        context.insert(OutboxItemEntity(kind: "finish", recordingID: recordingID))
        try context.insert(makePendantReceipt(sourceKey: sourceKey))
        try context.save()

        do {
            try await sync.retirePendantRecordingForReconciliation(sourceKey: sourceKey)
            XCTFail("a source without a persisted retiring journal must be rejected")
        } catch {}

        XCTAssertEqual(recorder.requestPaths, [])
        XCTAssertEqual(try context.fetch(FetchDescriptor<RecordingEntity>()).map(\.id), [recordingID])
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<PendantSourceEntity>()).map(\.sourceKey),
            [sourceKey]
        )
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
        let persistedReceipt = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantImportReceiptEntity>()).first
        )
        XCTAssertEqual(persistedReceipt.orderedSourceKeys, [sourceKey])
        XCTAssertEqual(persistedReceipt.deletedSourceKeys, [])
        XCTAssertNil(persistedReceipt.reconciliationState)
    }

    @MainActor
    func testCreateFailurePersistsTechnicalErrorBlocksItsLaterStagesButNotOtherRecordings()
        async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = UploadLifecycleRequestRecorder(failingCreateID: "local-fail")
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        let context = ModelContext(fixture.container)
        for recordingID in ["local-fail", "local-success"] {
            context.insert(RecordingEntity(
                id: recordingID,
                title: recordingID,
                createdAt: "2026-08-09T12:00:00",
                status: "awaiting_upload",
                liveEngine: "none",
                isLocalOnly: true
            ))
            context.insert(OutboxItemEntity(kind: "create", recordingID: recordingID))
        }
        context.insert(OutboxItemEntity(kind: "audio", recordingID: "local-fail"))
        context.insert(OutboxItemEntity(kind: "finish", recordingID: "local-fail"))
        try context.save()

        await sync.flushOutbox()

        let failed = try XCTUnwrap(context.fetch(FetchDescriptor<RecordingEntity>(
            predicate: #Predicate { $0.id == "local-fail" }
        )).first)
        XCTAssertEqual(failed.status, "upload_error")
        XCTAssertEqual(failed.lastUploadStage, "create")
        XCTAssertEqual(failed.lastUploadHTTPStatus, 401)
        XCTAssertEqual(
            failed.lastUploadError,
            #"Server error 401: {"detail":"account key required"}"#
        )
        XCTAssertNotNil(failed.lastUploadAttemptAt)

        let failedQueue = try context.fetch(FetchDescriptor<OutboxItemEntity>(
            predicate: #Predicate { $0.recordingID == "local-fail" }
        ))
        XCTAssertEqual(Set(failedQueue.map(\.kind)), ["create", "audio", "finish"])
        XCTAssertEqual(failedQueue.first(where: { $0.kind == "create" })?.attempts, 1)
        XCTAssertTrue(failedQueue.filter { $0.kind != "create" }.allSatisfy { $0.attempts == 0 })
        XCTAssertFalse(recorder.requestPaths.contains { $0.contains("local-fail/audio") })
        XCTAssertFalse(recorder.requestPaths.contains { $0.contains("local-fail/finish") })

        let successful = try XCTUnwrap(context.fetch(FetchDescriptor<RecordingEntity>(
            predicate: #Predicate { $0.id == "local-success" }
        )).first)
        XCTAssertFalse(successful.isLocalOnly)
        XCTAssertFalse(try context.fetch(FetchDescriptor<OutboxItemEntity>()).contains {
            $0.recordingID == "local-success"
        })

        let requestCount = recorder.requestPaths.count
        await sync.retryUpload(recordingID: "local-fail")
        XCTAssertEqual(recorder.requestPaths.count, requestCount)
        XCTAssertEqual(failed.status, "upload_error")
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 3)
    }

    @MainActor
    func testDeleteWaitsForInFlightCreateRemapThenRemovesTheCreatedServerRow() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recordingID = "local-delete-during-create"
        let serverRecordingID = "server-delete-during-create"
        let recorder = InFlightCreateDeletionRecorder(
            recordingID: recordingID,
            createdRecordingID: serverRecordingID
        )
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            OverlappingTickURLProtocol.handler = nil
        }
        let context = ModelContext(fixture.container)
        context.insert(RecordingEntity(
            id: recordingID,
            title: "Pendant recording",
            createdAt: "2026-08-09T12:00:00",
            status: "awaiting_upload",
            liveEngine: "none",
            isLocalOnly: true
        ))
        context.insert(PendantSourceEntity(
            sourceKey: String(repeating: "e", count: 64),
            recordingID: recordingID
        ))
        context.insert(OutboxItemEntity(kind: "create", recordingID: recordingID))
        try context.save()

        let upload = Task { await sync.flushOutbox() }
        await fulfillment(of: [recorder.createStarted], timeout: 2)
        let deletion = Task { try await sync.deleteRecording(id: recordingID) }
        await Task.yield()
        recorder.releaseCreate()
        try await deletion.value
        await upload.value

        XCTAssertEqual(
            recorder.requestPaths,
            [
                "POST /v1/recordings",
                "DELETE /v1/recordings/\(serverRecordingID)",
            ]
        )
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantSourceEntity>()), 0)
    }

    @MainActor
    func testMissingOrTruncatedAudioStaysQueuedAndDoesNotFallThroughToFinish() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = UploadLifecycleRequestRecorder()
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        let context = ModelContext(fixture.container)
        let missing = RecordingEntity(
            id: "server-missing-audio",
            title: "Missing audio",
            createdAt: "2026-08-09T12:00:00",
            status: "awaiting_upload"
        )
        missing.localAudioPath = "missing.m4a"
        let truncated = RecordingEntity(
            id: "server-truncated-audio",
            title: "Truncated audio",
            createdAt: "2026-08-09T12:00:00",
            status: "awaiting_upload"
        )
        truncated.localAudioPath = "truncated.m4a"
        truncated.uploadedBytes = 20
        try Data("short".utf8).write(
            to: fixture.audioDirectory.appendingPathComponent("truncated.m4a")
        )
        for recording in [missing, truncated] {
            context.insert(recording)
            context.insert(OutboxItemEntity(kind: "audio", recordingID: recording.id))
            context.insert(OutboxItemEntity(kind: "finish", recordingID: recording.id))
        }
        try context.save()

        await sync.flushOutbox()

        let verificationContext = ModelContext(fixture.container)
        for original in [missing, truncated] {
            let recordingID = original.id
            let recording = try XCTUnwrap(verificationContext.fetch(
                FetchDescriptor<RecordingEntity>(
                    predicate: #Predicate { $0.id == recordingID }
                )
            ).first)
            XCTAssertEqual(recording.status, "upload_error")
            XCTAssertEqual(recording.lastUploadStage, "audio")
            XCTAssertNotNil(recording.lastUploadError)
            let queued = try verificationContext.fetch(FetchDescriptor<OutboxItemEntity>(
                predicate: #Predicate { $0.recordingID == recordingID }
            ))
            XCTAssertEqual(Set(queued.map(\.kind)), ["audio", "finish"])
            XCTAssertEqual(queued.first(where: { $0.kind == "audio" })?.attempts, 1)
            XCTAssertEqual(queued.first(where: { $0.kind == "finish" })?.attempts, 0)
        }
        XCTAssertEqual(recorder.requestPaths, [])
    }

    @MainActor
    func testFailedHeadItemsDoNotStarveWorkBeyondOneHundredQueuedItems() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = UploadLifecycleRequestRecorder(failingCreateID: "a-local-fail")
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        let context = ModelContext(fixture.container)
        context.insert(RecordingEntity(
            id: "a-local-fail",
            title: "Fails",
            createdAt: "2026-08-09T12:00:00",
            status: "awaiting_upload",
            liveEngine: "none",
            isLocalOnly: true
        ))
        for index in 0 ..< 100 {
            let item = OutboxItemEntity(kind: "create", recordingID: "a-local-fail")
            item.createdAt = Date(timeIntervalSince1970: TimeInterval(index))
            context.insert(item)
        }
        let success = RecordingEntity(
            id: "z-local-success",
            title: "Succeeds",
            createdAt: "2026-08-09T12:00:00",
            status: "awaiting_upload",
            liveEngine: "none",
            isLocalOnly: true
        )
        context.insert(success)
        let successItem = OutboxItemEntity(kind: "create", recordingID: success.id)
        successItem.createdAt = Date(timeIntervalSince1970: 1000)
        context.insert(successItem)
        try context.save()

        await sync.flushOutbox()

        let verificationContext = ModelContext(fixture.container)
        let successful = try XCTUnwrap(verificationContext.fetch(FetchDescriptor<RecordingEntity>(
            predicate: #Predicate { $0.id == "z-local-success" }
        )).first)
        XCTAssertFalse(successful.isLocalOnly)
        XCTAssertFalse(try verificationContext.fetch(FetchDescriptor<OutboxItemEntity>()).contains {
            $0.recordingID == success.id
        })
    }

    @MainActor
    func testMalformedNonemptyCreatePayloadStaysQueuedWithoutNetworkFallback() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = UploadLifecycleRequestRecorder()
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        let context = ModelContext(fixture.container)
        context.insert(RecordingEntity(
            id: "local-malformed",
            title: "Malformed",
            createdAt: "2026-08-09T12:00:00",
            status: "awaiting_upload",
            isLocalOnly: true
        ))
        context.insert(OutboxItemEntity(
            kind: "create",
            recordingID: "local-malformed",
            payload: Data("not-json".utf8)
        ))
        try context.save()

        await sync.flushOutbox()

        let verificationContext = ModelContext(fixture.container)
        let item = try XCTUnwrap(
            verificationContext.fetch(FetchDescriptor<OutboxItemEntity>()).first
        )
        XCTAssertEqual(item.attempts, 1)
        let recording = try XCTUnwrap(
            verificationContext.fetch(FetchDescriptor<RecordingEntity>()).first
        )
        XCTAssertEqual(recording.status, "upload_error")
        XCTAssertEqual(recording.lastUploadStage, "create")
        XCTAssertEqual(recorder.requestPaths, [])
    }

    @MainActor
    func testIncompleteAudioResponseStaysQueuedAndDoesNotFinish() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = UploadLifecycleRequestRecorder(audioReceivedOverride: 1)
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        let audio = Data("complete local audio".utf8)
        try audio.write(to: fixture.audioDirectory.appendingPathComponent("incomplete.m4a"))
        let context = ModelContext(fixture.container)
        let recording = RecordingEntity(
            id: "server-incomplete-audio",
            title: "Incomplete response",
            createdAt: "2026-08-09T12:00:00",
            status: "awaiting_upload"
        )
        recording.localAudioPath = "incomplete.m4a"
        context.insert(recording)
        context.insert(OutboxItemEntity(kind: "audio", recordingID: recording.id))
        context.insert(OutboxItemEntity(kind: "finish", recordingID: recording.id))
        try context.save()

        await sync.flushOutbox()

        let verificationContext = ModelContext(fixture.container)
        let stored = try XCTUnwrap(
            verificationContext.fetch(FetchDescriptor<RecordingEntity>()).first
        )
        XCTAssertEqual(stored.status, "upload_error")
        XCTAssertEqual(stored.lastUploadStage, "audio")
        // The server confirmed 1 byte; the retry resumes from that offset.
        XCTAssertEqual(stored.uploadedBytes, 1)
        XCTAssertEqual(
            try Set(verificationContext.fetch(FetchDescriptor<OutboxItemEntity>()).map(\.kind)),
            ["audio", "finish"]
        )
        XCTAssertFalse(recorder.requestPaths.contains { $0.hasSuffix("/finish") })
    }

    @MainActor
    func testRetryRunsCreateAudioFinishAndStoresProcessingStatus() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recordingID = "local-retry"
        let recorder = UploadLifecycleRequestRecorder(failingCreateID: recordingID)
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        sync.simulateOffline = false
        await sync.tick()
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        let audio = Data(repeating: 7, count: 8192)
        try audio.write(to: fixture.audioDirectory.appendingPathComponent("retry.m4a"))
        let context = ModelContext(fixture.container)
        let recording = RecordingEntity(
            id: recordingID,
            title: "Retry recording",
            createdAt: "2026-08-09T12:00:00",
            status: "awaiting_upload",
            liveEngine: "none",
            isLocalOnly: true
        )
        recording.localAudioPath = "retry.m4a"
        context.insert(recording)
        for kind in ["create", "audio", "finish"] {
            context.insert(OutboxItemEntity(kind: kind, recordingID: recordingID))
        }
        try context.save()
        await sync.flushOutbox()
        XCTAssertEqual(
            try ModelContext(fixture.container).fetch(
                FetchDescriptor<RecordingEntity>()
            ).first?.status,
            "upload_error"
        )

        recorder.allowCreate(recordingID)
        await sync.retryUpload(recordingID: recordingID)

        let verificationContext = ModelContext(fixture.container)
        let retried = try XCTUnwrap(
            verificationContext.fetch(FetchDescriptor<RecordingEntity>()).first
        )
        XCTAssertFalse(retried.isLocalOnly)
        XCTAssertEqual(retried.status, "processing")
        XCTAssertNil(retried.lastUploadError)
        XCTAssertEqual(retried.uploadedBytes, audio.count)
        XCTAssertEqual(try verificationContext.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        XCTAssertTrue(recorder.requestPaths.contains { $0.hasSuffix("/audio") })
        XCTAssertTrue(recorder.requestPaths.contains { $0.hasSuffix("/finish") })
    }

    @MainActor
    func testBatchRetryRunsOneSyncCycleForTwoPersistentFailures() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recordingIDs = ["local-batch-fail-one", "local-batch-fail-two"]
        let recorder = UploadLifecycleRequestRecorder(
            failingCreateIDs: Set(recordingIDs)
        )
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        sync.simulateOffline = false
        await sync.tick()
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        let context = ModelContext(fixture.container)
        for recordingID in recordingIDs {
            context.insert(RecordingEntity(
                id: recordingID,
                title: recordingID,
                createdAt: "2026-08-09T12:00:00",
                status: "upload_error",
                liveEngine: "none",
                isLocalOnly: true
            ))
            context.insert(OutboxItemEntity(kind: "create", recordingID: recordingID))
        }
        try context.save()
        let requestsBeforeRetry = recorder.requestPaths

        await sync.retryUploads(recordingIDs: recordingIDs)

        let retryRequests = recorder.requestPaths.dropFirst(requestsBeforeRetry.count)
        XCTAssertEqual(
            retryRequests.filter { $0 == "POST /v1/recordings" }.count,
            recordingIDs.count
        )
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 2)
    }

    @MainActor
    func testDeleteIntentSkipsAQueuedCreatePrefetchedBehindAnotherRequest() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let heldID = "a-local-held"
        let deletedID = "b-local-delete"
        let recorder = InFlightCreateDeletionRecorder(recordingID: heldID)
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            OverlappingTickURLProtocol.handler = nil
        }
        let context = ModelContext(fixture.container)
        for recordingID in [heldID, deletedID] {
            context.insert(RecordingEntity(
                id: recordingID,
                title: recordingID,
                createdAt: "2026-08-09T12:00:00",
                status: "awaiting_upload",
                isLocalOnly: true
            ))
            context.insert(OutboxItemEntity(kind: "create", recordingID: recordingID))
        }
        try context.save()

        let upload = Task { await sync.flushOutbox() }
        await fulfillment(of: [recorder.createStarted], timeout: 2)
        try await sync.deleteRecording(id: deletedID)
        recorder.releaseCreate()
        await upload.value

        XCTAssertEqual(recorder.createRecordingIDs, [heldID])
        let verificationContext = ModelContext(fixture.container)
        XCTAssertNil(try verificationContext.fetch(FetchDescriptor<RecordingEntity>(
            predicate: #Predicate { $0.id == deletedID }
        )).first)
    }

    @MainActor
    func testRemoteDeleteStillClearsQueueAndAudioIfRefreshRemovedTheEntity() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recordingID = "server-delete-refresh-race"
        let recorder = InFlightDeleteRecorder()
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            OverlappingTickURLProtocol.handler = nil
        }
        let audioURL = fixture.audioDirectory.appendingPathComponent("delete-race.m4a")
        try Data("local audio".utf8).write(to: audioURL)
        let context = ModelContext(fixture.container)
        let recording = RecordingEntity(
            id: recordingID,
            title: "Delete race",
            createdAt: "2026-08-09T12:00:00",
            status: "processing"
        )
        recording.localAudioPath = "delete-race.m4a"
        context.insert(recording)
        context.insert(OutboxItemEntity(kind: "finish", recordingID: recordingID))
        try context.save()

        let deletion = Task { try await sync.deleteRecording(id: recordingID) }
        await fulfillment(of: [recorder.deleteStarted], timeout: 2)
        let refreshContext = ModelContext(fixture.container)
        let refreshedEntity = try XCTUnwrap(
            refreshContext.fetch(FetchDescriptor<RecordingEntity>()).first
        )
        refreshContext.delete(refreshedEntity)
        try refreshContext.save()
        recorder.releaseDelete()
        try await deletion.value

        let verificationContext = ModelContext(fixture.container)
        XCTAssertEqual(try verificationContext.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
    }

    @MainActor
    func testStaleLibraryRefreshCannotReinsertSuccessfullyDeletedServerRecording() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recordingID = "server-delete-stale-refresh"
        let recorder = StaleRefreshDeletionRecorder(recordingID: recordingID)
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        sync.stop()
        defer {
            sync.stop()
            OverlappingTickURLProtocol.handler = nil
        }
        let context = ModelContext(fixture.container)
        context.insert(RecordingEntity(
            id: recordingID,
            title: "Delete stale refresh",
            createdAt: "2026-08-09T12:00:00",
            status: "processing"
        ))
        try context.save()

        let refresh = Task { await sync.refreshLibrary() }
        await fulfillment(of: [recorder.listStarted], timeout: 2)
        try await sync.deleteRecording(id: recordingID)
        XCTAssertEqual(
            try ModelContext(fixture.container).fetchCount(FetchDescriptor<RecordingEntity>()),
            0
        )

        recorder.releaseStaleList()
        await refresh.value

        XCTAssertEqual(
            try ModelContext(fixture.container).fetchCount(FetchDescriptor<RecordingEntity>()),
            0
        )
    }

    @MainActor
    func testFailedServerDeleteIsNotSuppressedFromLaterLibraryRefresh() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recordingID = "server-delete-failed"
        let recorder = StaleRefreshDeletionRecorder(
            recordingID: recordingID,
            deleteStatus: 503
        )
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder),
            audioDirectory: fixture.audioDirectory
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        sync.stop()
        defer {
            sync.stop()
            OverlappingTickURLProtocol.handler = nil
        }
        let context = ModelContext(fixture.container)
        context.insert(RecordingEntity(
            id: recordingID,
            title: "Delete should fail",
            createdAt: "2026-08-09T12:00:00",
            status: "processing"
        ))
        context.insert(PendantSourceEntity(
            sourceKey: String(repeating: "f", count: 64),
            recordingID: recordingID
        ))
        try context.save()

        do {
            try await sync.deleteRecording(id: recordingID)
            XCTFail("server failure should be surfaced")
        } catch {
            XCTAssertEqual(
                (error as? APIError)?.technicalDescription,
                #"Server error 503: {"detail":"delete unavailable"}"#
            )
        }

        let refresh = Task { await sync.refreshLibrary() }
        await fulfillment(of: [recorder.listStarted], timeout: 2)
        recorder.releaseStaleList()
        await refresh.value

        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantSourceEntity>()), 1)
    }

    @MainActor
    func testTimelineRefreshRejectsSupersededReversedCompletion() async throws {
        let container = try StoreSupport.container(inMemory: true)
        let config = makeServerConfig()
        try config.setPrimary(XCTUnwrap(URL(string: "http://first.local:8420")))
        let recorder = ControlledRefreshRequestRecorder()
        let sync = SyncEngine(api: makeAPIClient(recorder: recorder, config: config))
        sync.simulateOffline = true
        await sync.start(container: container)
        sync.stop()
        defer {
            sync.stop()
            OverlappingTickURLProtocol.handler = nil
        }
        let recordingID = "timeline-generation"
        let context = ModelContext(container)
        let entity = RecordingEntity(
            id: recordingID,
            title: "Seed",
            createdAt: "2026-08-14T20:00:00Z",
            status: "processing"
        )
        entity.serverKey = config.activeServerKey
        context.insert(entity)
        try context.save()

        let first = Task { await sync.refreshTimeline(id: recordingID) }
        await fulfillment(of: [recorder.firstStarted], timeout: 2)
        let second = Task { await sync.refreshTimeline(id: recordingID) }
        await fulfillment(of: [recorder.secondStarted], timeout: 2)

        recorder.release(
            request: 1,
            data: ControlledRefreshRequestRecorder.timelinePayload(
                recordingID: recordingID,
                title: "Newest timeline"
            )
        )
        await second.value
        recorder.release(
            request: 0,
            data: ControlledRefreshRequestRecorder.timelinePayload(
                recordingID: recordingID,
                title: "Stale timeline"
            )
        )
        await first.value

        let stored = try XCTUnwrap(
            ModelContext(container).fetch(FetchDescriptor<RecordingEntity>()).first
        )
        let timeline = try XCTUnwrap(stored.timelineJSON)
        XCTAssertEqual(
            try JSONDecoder().decode(TimelineDTO.self, from: timeline).recording.title,
            "Newest timeline"
        )
    }

    @MainActor
    func testTimelineRefreshRejectsMismatchedRecordingResponse() async throws {
        let container = try StoreSupport.container(inMemory: true)
        let config = makeServerConfig()
        try config.setPrimary(XCTUnwrap(URL(string: "http://first.local:8420")))
        let recorder = ControlledRefreshRequestRecorder()
        let sync = SyncEngine(api: makeAPIClient(recorder: recorder, config: config))
        sync.simulateOffline = true
        await sync.start(container: container)
        sync.stop()
        defer {
            sync.stop()
            OverlappingTickURLProtocol.handler = nil
        }
        let recordingID = "expected-timeline"
        let context = ModelContext(container)
        let entity = RecordingEntity(
            id: recordingID,
            title: "Seed",
            createdAt: "2026-08-14T20:00:00Z",
            status: "processing"
        )
        entity.serverKey = config.activeServerKey
        context.insert(entity)
        try context.save()

        let refresh = Task { await sync.refreshTimeline(id: recordingID) }
        await fulfillment(of: [recorder.firstStarted], timeout: 2)
        recorder.release(
            request: 0,
            data: ControlledRefreshRequestRecorder.timelinePayload(
                recordingID: "different-timeline",
                title: "Wrong response"
            )
        )
        await refresh.value

        let stored = try XCTUnwrap(
            ModelContext(container).fetch(FetchDescriptor<RecordingEntity>()).first
        )
        XCTAssertEqual(stored.title, "Seed")
        XCTAssertNil(stored.timelineJSON)
    }

    @MainActor
    func testTimelineRefreshRejectsResponseAfterServerSwitch() async throws {
        let container = try StoreSupport.container(inMemory: true)
        let config = makeServerConfig()
        try config.setPrimary(XCTUnwrap(URL(string: "http://first.local:8420")))
        let firstServerKey = config.activeServerKey
        let recorder = ControlledRefreshRequestRecorder()
        let sync = SyncEngine(api: makeAPIClient(recorder: recorder, config: config))
        sync.simulateOffline = true
        await sync.start(container: container)
        sync.stop()
        defer {
            sync.stop()
            OverlappingTickURLProtocol.handler = nil
        }
        let recordingID = "timeline-server-switch"
        let context = ModelContext(container)
        let entity = RecordingEntity(
            id: recordingID,
            title: "Seed",
            createdAt: "2026-08-14T20:00:00Z",
            status: "processing"
        )
        entity.serverKey = firstServerKey
        context.insert(entity)
        try context.save()

        let refresh = Task { await sync.refreshTimeline(id: recordingID) }
        await fulfillment(of: [recorder.firstStarted], timeout: 2)
        try config.setPrimary(XCTUnwrap(URL(string: "http://second.local:8420")))
        recorder.release(
            request: 0,
            data: ControlledRefreshRequestRecorder.timelinePayload(
                recordingID: recordingID,
                title: "Stale first-server timeline"
            )
        )
        await refresh.value

        let stored = try XCTUnwrap(
            ModelContext(container).fetch(FetchDescriptor<RecordingEntity>()).first
        )
        XCTAssertEqual(stored.title, "Seed")
        XCTAssertEqual(stored.serverKey, firstServerKey)
        XCTAssertNil(stored.timelineJSON)
    }

    @MainActor
    func testLibraryRefreshRejectsResponseAfterServerSwitch() async throws {
        let container = try StoreSupport.container(inMemory: true)
        let config = makeServerConfig()
        try config.setPrimary(XCTUnwrap(URL(string: "http://first.local:8420")))
        let recorder = ControlledRefreshRequestRecorder()
        let sync = SyncEngine(api: makeAPIClient(recorder: recorder, config: config))
        sync.simulateOffline = true
        await sync.start(container: container)
        sync.stop()
        defer {
            sync.stop()
            OverlappingTickURLProtocol.handler = nil
        }

        let refresh = Task { await sync.refreshLibrary() }
        await fulfillment(of: [recorder.firstStarted], timeout: 2)
        try config.setPrimary(XCTUnwrap(URL(string: "http://second.local:8420")))
        recorder.release(
            request: 0,
            data: Data(
                #"{"recordings":[{"id":"stale-first","title":"Stale first server","created_at":"2026-08-14T20:00:00Z","status":"ready"}]}"#
                    .utf8
            )
        )
        await refresh.value

        XCTAssertEqual(
            try ModelContext(container).fetchCount(FetchDescriptor<RecordingEntity>()),
            0
        )
    }

    @MainActor
    func testPendantSourceKeyIsUnique() throws {
        let container = try StoreSupport.container(inMemory: true)
        let context = ModelContext(container)
        let sourceKey = String(repeating: "a", count: 64)
        context.insert(PendantSourceEntity(sourceKey: sourceKey, recordingID: "first"))
        try context.save()
        context.insert(PendantSourceEntity(sourceKey: sourceKey, recordingID: "second"))
        try context.save()

        let sources = try context.fetch(FetchDescriptor<PendantSourceEntity>())
        XCTAssertEqual(sources.count, 1)
        XCTAssertEqual(sources.first?.sourceKey, sourceKey)
    }

    @MainActor
    func testStoreMigratesLegacyTwoModelDiskSchemaToPendantSchema() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "limitlesser-store-migration-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("Limitlesser.store")

        try autoreleasepool {
            let legacySchema = Schema([RecordingEntity.self, OutboxItemEntity.self])
            let legacyConfiguration = ModelConfiguration(
                schema: legacySchema,
                url: storeURL
            )
            let legacyContainer = try ModelContainer(
                for: legacySchema,
                configurations: [legacyConfiguration]
            )
            let legacyContext = ModelContext(legacyContainer)
            legacyContext.insert(RecordingEntity(
                id: "legacy-recording",
                title: "Before migration",
                createdAt: "2026-08-09T12:00:00",
                status: "processing"
            ))
            legacyContext.insert(OutboxItemEntity(
                kind: "finish",
                recordingID: "legacy-recording"
            ))
            try legacyContext.save()
        }

        let migratedContainer = try StoreSupport.container(storeURL: storeURL)
        let migratedContext = ModelContext(migratedContainer)
        XCTAssertEqual(
            try migratedContext.fetch(FetchDescriptor<RecordingEntity>()).map(\.id),
            ["legacy-recording"]
        )
        XCTAssertEqual(
            try migratedContext.fetch(FetchDescriptor<OutboxItemEntity>()).map(\.kind),
            ["finish"]
        )
        XCTAssertEqual(
            try migratedContext.fetchCount(FetchDescriptor<PendantSourceEntity>()),
            0
        )
        migratedContext.insert(PendantSourceEntity(
            sourceKey: String(repeating: "b", count: 64),
            recordingID: "legacy-recording"
        ))
        try migratedContext.save()
        XCTAssertEqual(
            try migratedContext.fetchCount(FetchDescriptor<PendantSourceEntity>()),
            1
        )
    }

    @MainActor
    func testStoreReopensExistingThreeModelDiskSchemaWithReceiptModel() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "limitlesser-receipt-store-migration-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("Limitlesser.store")

        try autoreleasepool {
            let oldSchema = Schema([
                RecordingEntity.self,
                OutboxItemEntity.self,
                PendantSourceEntity.self,
            ])
            let oldConfiguration = ModelConfiguration(schema: oldSchema, url: storeURL)
            let oldContainer = try ModelContainer(
                for: oldSchema,
                configurations: [oldConfiguration]
            )
            let context = ModelContext(oldContainer)
            context.insert(RecordingEntity(
                id: "existing-recording",
                title: "Existing",
                createdAt: "2025-12-11T12:00:00",
                status: "processing"
            ))
            context.insert(OutboxItemEntity(kind: "finish", recordingID: "existing-recording"))
            context.insert(PendantSourceEntity(
                sourceKey: String(repeating: "a", count: 64),
                recordingID: "existing-recording"
            ))
            try context.save()
        }

        let reopened = try StoreSupport.container(storeURL: storeURL)
        let context = ModelContext(reopened)
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<RecordingEntity>()).map(\.id),
            ["existing-recording"]
        )
        XCTAssertEqual(try context.fetch(FetchDescriptor<OutboxItemEntity>()).map(\.kind), ["finish"])
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<PendantSourceEntity>()).map(\.recordingID),
            ["existing-recording"]
        )
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantImportReceiptEntity>()), 0)
    }

    @MainActor
    func testRecordingEntityApplyAndOutboxOrdering() throws {
        let container = try StoreSupport.container(inMemory: true)
        let context = ModelContext(container)

        let entity = RecordingEntity(
            id: "local-abc", title: "t", createdAt: "2026-08-08T12:00:00",
            status: "awaiting_upload", isLocalOnly: true
        )
        context.insert(entity)

        let dto = RecordingDTO(
            id: "local-abc", title: "Server Title", createdAt: "2025-12-11T12:34:56Z",
            status: "processing", durationS: 12.5, languageHint: "de", liveEngine: "mac_batch",
            jobsDone: 3, jobsTotal: 7, blocked: false, failed: false, stages: nil
        )
        entity.apply(dto)
        XCTAssertEqual(entity.title, "Server Title")
        XCTAssertEqual(entity.createdAt, "2025-12-11T12:34:56Z")
        XCTAssertEqual(entity.jobsDone, 3)
        XCTAssertFalse(entity.isLocalOnly)

        for kind in ["finish", "audio", "create", "live"] {
            context.insert(OutboxItemEntity(kind: kind, recordingID: "local-abc"))
        }
        try context.save()

        let items = try context.fetch(FetchDescriptor<OutboxItemEntity>())
        XCTAssertEqual(items.count, 4)
        let priority = ["create": 0, "audio": 1, "live": 2, "finish": 3, "edit": 4]
        let sorted = items.sorted { (priority[$0.kind] ?? 9) < (priority[$1.kind] ?? 9) }
        XCTAssertEqual(sorted.map(\.kind), ["create", "audio", "live", "finish"])
    }

    private struct PendantFixture {
        let container: ModelContainer
        let audioDirectory: URL
        let encoded: EncodedPendantRecording
    }

    private struct ReceiptFixture {
        let container: ModelContainer
        let applicationSupport: URL
        let store: PendantImportReceiptStore
        let batch: PendantEncodedImportBatch
    }

    @MainActor
    private func makeReceiptFixture(
        sourceKeys: [String],
        completionState: CaptureCompletionState = .clean
    ) throws -> ReceiptFixture {
        let applicationSupport = FileManager.default.temporaryDirectory.appendingPathComponent(
            "limitlesser-receipt-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        let captureID = UUID()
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
        let container = try StoreSupport.container(inMemory: true)
        let recordings = sourceKeys.map { sourceKey in
            EncodedPendantRecording(
                sourceKey: sourceKey,
                oggOpus: Data("ogg".utf8),
                audioSHA256: String(repeating: "e", count: 64),
                packetCount: 1,
                durationMilliseconds: 20,
                recordedAtMilliseconds: 1_765_454_400_000
            )
        }
        let batch = try PendantEncodedImportBatch(
            bundleURL: bundleURL,
            peripheralIdentifier: UUID(),
            opaqueDiagnostics: .empty,
            recordings: recordings,
            captureID: captureID,
            storageState: storageState,
            resolvedPageRange: StoragePageRange(resolving: storageState),
            completionState: completionState
        )
        return ReceiptFixture(
            container: container,
            applicationSupport: applicationSupport,
            store: PendantImportReceiptStore(
                container: container,
                applicationSupportDirectory: applicationSupport
            ),
            batch: batch
        )
    }

    @MainActor
    @discardableResult
    private func persistAcceptedOriginalSubmission(
        fixture: ReceiptFixture,
        submissionComplete: Bool = true
    ) throws -> [String] {
        try fixture.store.upsert(
            batch: fixture.batch,
            submissionComplete: submissionComplete
        )
        let context = ModelContext(fixture.container)
        let recordingIDs = fixture.batch.recordings.indices.map { index in
            "accepted-original-\(fixture.batch.captureID.uuidString.lowercased())-\(index)"
        }
        for (index, recording) in fixture.batch.recordings.enumerated() {
            let entity = RecordingEntity(
                id: recordingIDs[index],
                title: "Accepted original \(index)",
                createdAt: "2026-08-09T12:00:00Z",
                status: "processing"
            )
            context.insert(entity)
            let source = PendantSourceEntity(
                sourceKey: recording.sourceKey,
                recordingID: entity.id
            )
            source.backendAcceptedAt = Date(timeIntervalSince1970: 1_786_372_000)
            context.insert(source)
        }
        try context.save()
        return recordingIDs
    }

    // MARK: - Record-only recording + auto-upload attempt cap

    @MainActor
    func testRecordOnlyOfflineQueuesUploadChainWithoutLiveWork() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = CreateRequestRecorder()
        let config = makeServerConfig(generatedOutputLanguage: .english)
        let api = makeAPIClient(recorder: recorder, config: config)
        let sync = SyncEngine(api: api, audioDirectory: fixture.audioDirectory)
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        let coordinator = RecordingCoordinator(api: api, sync: sync, config: config)
        coordinator.audioSourceOverride = TestIdleAudioSource()

        await coordinator.start(engineChoice: .onDevice, liveTranscription: false)
        XCTAssertTrue(coordinator.liveTranscriptionOff)
        let localID = try XCTUnwrap(coordinator.currentRecordingID)
        defer {
            try? FileManager.default.removeItem(
                at: StoreSupport.audioDirectory().appendingPathComponent("\(localID).m4a")
            )
        }
        await coordinator.stop()

        let context = ModelContext(fixture.container)
        let entity = try XCTUnwrap(context.fetch(FetchDescriptor<RecordingEntity>(
            predicate: #Predicate { $0.id == localID }
        )).first)
        XCTAssertEqual(entity.liveEngine, "none")
        XCTAssertTrue(entity.isLocalOnly)
        XCTAssertEqual(entity.status, "awaiting_upload")
        let kinds = try context.fetch(FetchDescriptor<OutboxItemEntity>()).map(\.kind)
        // The idle test source captures no audio, so no "audio" item is queued.
        XCTAssertTrue(kinds.contains("create"))
        XCTAssertTrue(kinds.contains("finish"))
        XCTAssertFalse(kinds.contains("live"))
    }

    @MainActor
    func testRecordOnlyOnlineCreateSendsLiveEngineNone() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = CreateRequestRecorder()
        let config = makeServerConfig(generatedOutputLanguage: .english)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = { request in
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/v1/health"):
                (200, Data(#"{"ok":true}"#.utf8))
            case ("GET", "/v1/recordings"):
                (200, Data(#"{"recordings":[]}"#.utf8))
            default:
                recorder.respond(to: request)
            }
        }
        let api = APIClient(
            config: config,
            session: URLSession(configuration: configuration)
        )
        let sync = SyncEngine(api: api, audioDirectory: fixture.audioDirectory)
        await sync.start(container: fixture.container)
        await sync.tick()
        sync.stop()
        defer { MockURLProtocol.handler = nil }
        XCTAssertTrue(sync.serverReachable)
        let coordinator = RecordingCoordinator(api: api, sync: sync, config: config)
        coordinator.audioSourceOverride = TestIdleAudioSource()

        await coordinator.start(engineChoice: .onDevice, liveTranscription: false)
        let recordingID = try XCTUnwrap(coordinator.currentRecordingID)
        defer {
            try? FileManager.default.removeItem(
                at: StoreSupport.audioDirectory().appendingPathComponent("\(recordingID).m4a")
            )
        }
        await coordinator.stop()

        XCTAssertEqual(recordingID, CreateRequestRecorder.serverRecordingID)
        XCTAssertEqual(recorder.lastCreateBody?["live_engine"] as? String, "none")
    }

    @MainActor
    func testUnreachableCyclesPauseUploadAfterCapAndManualRetryResumes() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = CreateRequestRecorder()
        let config = makeServerConfig(generatedOutputLanguage: .english)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = { request in
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/v1/health"):
                (200, Data(#"{"ok":true}"#.utf8))
            case ("GET", "/v1/recordings"):
                (200, Data(#"{"recordings":[]}"#.utf8))
            default:
                recorder.respond(to: request)
            }
        }
        let api = APIClient(
            config: config,
            session: URLSession(configuration: configuration)
        )
        let sync = SyncEngine(api: api, audioDirectory: fixture.audioDirectory)
        sync.autoUploadCountInterval = 0
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        let localID = "local-pause-cap"
        let context = ModelContext(fixture.container)
        context.insert(RecordingEntity(
            id: localID,
            title: "Offline recording",
            createdAt: "2026-08-22T10:00:00",
            status: "awaiting_upload",
            liveEngine: "none",
            isLocalOnly: true
        ))
        context.insert(OutboxItemEntity(kind: "create", recordingID: localID))
        try context.save()

        for _ in 0 ..< SyncEngine.maxAutoUploadAttempts {
            await sync.tick()
        }

        let paused = try XCTUnwrap(ModelContext(fixture.container).fetch(
            FetchDescriptor<RecordingEntity>(predicate: #Predicate { $0.id == localID })
        ).first)
        XCTAssertTrue(paused.uploadPaused)
        XCTAssertEqual(paused.uploadAutoAttempts, SyncEngine.maxAutoUploadAttempts)
        XCTAssertNil(recorder.lastCreateBody)

        // Back online: the paused chain stays parked until the manual tap.
        sync.simulateOffline = false
        await sync.tick()
        XCTAssertNil(recorder.lastCreateBody)

        await sync.retryUploads(recordingIDs: [localID])

        XCTAssertEqual(
            recorder.lastCreateBody?["client_recording_id"] as? String,
            localID
        )
        XCTAssertEqual(
            try ModelContext(fixture.container).fetchCount(FetchDescriptor<OutboxItemEntity>()),
            0
        )
    }

    @MainActor
    func testSuccessfulChainItemResetsAutoUploadCounter() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = CreateRequestRecorder()
        let config = makeServerConfig(generatedOutputLanguage: .english)
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder, config: config),
            audioDirectory: fixture.audioDirectory
        )
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        let localID = "local-reset-counter"
        let context = ModelContext(fixture.container)
        let entity = RecordingEntity(
            id: localID,
            title: "Recovering recording",
            createdAt: "2026-08-22T10:00:00",
            status: "awaiting_upload",
            liveEngine: "none",
            isLocalOnly: true
        )
        entity.uploadAutoAttempts = 2
        context.insert(entity)
        context.insert(OutboxItemEntity(kind: "create", recordingID: localID))
        try context.save()

        await sync.flushOutbox()

        let serverID = CreateRequestRecorder.serverRecordingID
        let recovered = try XCTUnwrap(ModelContext(fixture.container).fetch(
            FetchDescriptor<RecordingEntity>(predicate: #Predicate { $0.id == serverID })
        ).first)
        XCTAssertEqual(recovered.uploadAutoAttempts, 0)
        XCTAssertFalse(recovered.uploadPaused)
    }

    @MainActor
    func testReachableChainFailuresCountButEditFailuresNeverPause() async throws {
        let fixture = try makePendantFixture()
        defer { try? FileManager.default.removeItem(at: fixture.audioDirectory) }
        let recorder = CreateRequestRecorder(responseStatuses: [503])
        let config = makeServerConfig(generatedOutputLanguage: .english)
        let sync = SyncEngine(
            api: makeAPIClient(recorder: recorder, config: config),
            audioDirectory: fixture.audioDirectory
        )
        sync.autoUploadCountInterval = 0
        await sync.start(container: fixture.container)
        defer {
            sync.stop()
            MockURLProtocol.handler = nil
        }
        let context = ModelContext(fixture.container)
        context.insert(RecordingEntity(
            id: "local-chain-failure",
            title: "Chain recording",
            createdAt: "2026-08-22T10:00:00",
            status: "awaiting_upload",
            liveEngine: "none",
            isLocalOnly: true
        ))
        context.insert(RecordingEntity(
            id: "rec-edit-only",
            title: "Synced recording",
            createdAt: "2026-08-22T09:00:00",
            status: "ready",
            isLocalOnly: false
        ))
        context.insert(OutboxItemEntity(kind: "create", recordingID: "local-chain-failure"))
        try context.insert(OutboxItemEntity(
            kind: "edit",
            recordingID: "rec-edit-only",
            payload: JSONEncoder().encode(EditDTO(
                targetType: "recording",
                targetID: "rec-edit-only",
                field: "title",
                value: "Renamed"
            ))
        ))
        try context.save()

        for _ in 0 ..< SyncEngine.maxAutoUploadAttempts {
            await sync.flushOutbox()
        }

        let fresh = ModelContext(fixture.container)
        let chain = try XCTUnwrap(fresh.fetch(FetchDescriptor<RecordingEntity>(
            predicate: #Predicate { $0.id == "local-chain-failure" }
        )).first)
        XCTAssertTrue(chain.uploadPaused)
        XCTAssertEqual(chain.uploadAutoAttempts, SyncEngine.maxAutoUploadAttempts)
        let editOnly = try XCTUnwrap(fresh.fetch(FetchDescriptor<RecordingEntity>(
            predicate: #Predicate { $0.id == "rec-edit-only" }
        )).first)
        XCTAssertFalse(editOnly.uploadPaused)
        XCTAssertEqual(editOnly.uploadAutoAttempts, 0)
    }

    private func makePendantFixture(
        recordedAtMilliseconds: Int64 = 1_700_000_000_000
    ) throws -> PendantFixture {
        let audioDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "limitlesser-pendant-registration-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: audioDirectory,
            withIntermediateDirectories: false
        )
        let audio = Data("deterministic ogg fixture".utf8)
        return try PendantFixture(
            container: StoreSupport.container(inMemory: true),
            audioDirectory: audioDirectory,
            encoded: EncodedPendantRecording(
                sourceKey: String(repeating: "a", count: 64),
                oggOpus: audio,
                audioSHA256: Digest.sha256(audio).hexString,
                packetCount: 12,
                durationMilliseconds: 1234,
                recordedAtMilliseconds: recordedAtMilliseconds
            )
        )
    }

    @MainActor
    private func makePendantReceipt(
        sourceKey: String
    ) throws -> PendantImportReceiptEntity {
        let storageState = StorageState(
            oldestFlashPage: 100,
            newestFlashPage: 101,
            currentStorageSession: 7,
            freeCapturePages: 99,
            totalCapturePages: 100
        )
        let receipt = try PendantImportReceiptEntity(
            captureID: UUID(),
            bundleRelativePath: "PendantCaptures/history.pendantcapture",
            peripheralIdentifier: UUID(),
            storageState: storageState,
            resolvedPageRange: StoragePageRange(resolving: storageState),
            completionState: .clean,
            orderedSourceKeys: [sourceKey],
            now: Date(timeIntervalSince1970: 1_786_371_900)
        )
        receipt.recordingRecordedAtMilliseconds = [1_786_371_800_000]
        receipt.recordingDurationMilliseconds = [4000]
        receipt.historyEvidenceVersion = PendantImportReceiptStore.currentHistoryEvidenceVersion
        return receipt
    }

    @MainActor
    private func insertAuthorizedReconciliationRetirement(
        supersededSourceKey: String,
        correctedSourceKey: String,
        correctedRecordingID: String,
        in context: ModelContext
    ) throws -> PendantImportReceiptEntity {
        let receipt = try makePendantReceipt(sourceKey: supersededSourceKey)
        receipt.orderedSourceKeys = [supersededSourceKey, correctedSourceKey]
        receipt.recordingRecordedAtMilliseconds = [
            1_786_371_800_000,
            1_786_371_900_000,
        ]
        receipt.recordingDurationMilliseconds = [4000, 5000]
        receipt.submissionCompletedAt = Date(timeIntervalSince1970: 1_786_372_100)
        context.insert(receipt)

        let correctedRecording = RecordingEntity(
            id: correctedRecordingID,
            title: "Corrected Pendant recording",
            createdAt: "2026-08-09T12:01:00",
            status: "processing"
        )
        context.insert(correctedRecording)
        let correctedSource = PendantSourceEntity(
            sourceKey: correctedSourceKey,
            recordingID: correctedRecordingID
        )
        correctedSource.backendAcceptedAt = Date(timeIntervalSince1970: 1_786_372_000)
        context.insert(correctedSource)
        try context.save()

        guard let captureID = UUID(uuidString: receipt.captureID) else {
            throw PendantImportReceiptError.missingReceipt
        }
        try PendantImportReceiptStore.beginGroupingRepair(
            captureID: captureID,
            correctedSourceKeys: [correctedSourceKey],
            correctedRecordedAtMilliseconds: [1_786_371_900_000],
            correctedDurationMilliseconds: [5000],
            in: context
        )
        try PendantImportReceiptStore.updateGroupingRepair(
            captureID: captureID,
            state: .retiringSuperseded,
            in: context
        )
        return receipt
    }

    private func makeAPIClient() -> APIClient {
        let suiteName = "pendant-store-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return APIClient(config: ServerConfig(defaults: defaults))
    }

    private func makeAPIClient(
        recorder: CreateRequestRecorder,
        config: ServerConfig? = nil
    ) -> APIClient {
        let config = config ?? makeServerConfig()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = { recorder.respond(to: $0) }
        return APIClient(
            config: config,
            session: URLSession(configuration: configuration)
        )
    }

    private func makeAPIClient(
        recorder: ControlledRefreshRequestRecorder,
        config: ServerConfig
    ) -> APIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OverlappingTickURLProtocol.self]
        OverlappingTickURLProtocol.handler = { request, completion in
            recorder.respond(to: request, completion: completion)
        }
        return APIClient(
            config: config,
            session: URLSession(configuration: configuration)
        )
    }

    private func makeServerConfig(
        generatedOutputLanguage: GeneratedOutputLanguage = .system
    ) -> ServerConfig {
        let suiteName = "generated-output-language-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let config = ServerConfig(defaults: defaults)
        config.generatedOutputLanguage = generatedOutputLanguage
        return config
    }

    private func makeAPIClient(recorder: PendantFolderRequestRecorder) -> APIClient {
        let suiteName = "pendant-folder-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = { recorder.respond(to: $0) }
        return APIClient(
            config: ServerConfig(defaults: defaults),
            session: URLSession(configuration: configuration)
        )
    }

    private func makeAPIClient(recorder: OverlappingTickRequestRecorder) -> APIClient {
        let suiteName = "overlapping-tick-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OverlappingTickURLProtocol.self]
        OverlappingTickURLProtocol.handler = { request, completion in
            recorder.respond(to: request, completion: completion)
        }
        return APIClient(
            config: ServerConfig(defaults: defaults),
            session: URLSession(configuration: configuration)
        )
    }

    private func makeAPIClient(recorder: UploadLifecycleRequestRecorder) -> APIClient {
        let suiteName = "upload-lifecycle-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = { recorder.respond(to: $0) }
        return APIClient(
            config: ServerConfig(defaults: defaults),
            session: URLSession(configuration: configuration)
        )
    }

    private func makeAPIClient(recorder: ReconciliationDeleteRecorder) -> APIClient {
        let suiteName = "reconciliation-retirement-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = { recorder.respond(to: $0) }
        return APIClient(
            config: ServerConfig(defaults: defaults),
            session: URLSession(configuration: configuration)
        )
    }

    private func makeAPIClient(recorder: InFlightCreateDeletionRecorder) -> APIClient {
        let suiteName = "delete-create-race-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OverlappingTickURLProtocol.self]
        OverlappingTickURLProtocol.handler = { request, completion in
            recorder.respond(to: request, completion: completion)
        }
        return APIClient(
            config: ServerConfig(defaults: defaults),
            session: URLSession(configuration: configuration)
        )
    }

    private func makeAPIClient(recorder: InFlightDeleteRecorder) -> APIClient {
        let suiteName = "delete-refresh-race-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OverlappingTickURLProtocol.self]
        OverlappingTickURLProtocol.handler = { request, completion in
            recorder.respond(to: request, completion: completion)
        }
        return APIClient(
            config: ServerConfig(defaults: defaults),
            session: URLSession(configuration: configuration)
        )
    }

    private func makeAPIClient(recorder: StaleRefreshDeletionRecorder) -> APIClient {
        let suiteName = "delete-stale-refresh-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OverlappingTickURLProtocol.self]
        OverlappingTickURLProtocol.handler = { request, completion in
            recorder.respond(to: request, completion: completion)
        }
        return APIClient(
            config: ServerConfig(defaults: defaults),
            session: URLSession(configuration: configuration)
        )
    }

    private func makeAPIClient(recorder: ReconciliationConcurrencyRecorder) -> APIClient {
        let suiteName = "reconciliation-concurrency-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OverlappingTickURLProtocol.self]
        OverlappingTickURLProtocol.handler = { request, completion in
            recorder.respond(to: request, completion: completion)
        }
        return APIClient(
            config: ServerConfig(defaults: defaults),
            session: URLSession(configuration: configuration)
        )
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(2),
        condition: () throws -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if try condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("condition was not met before timeout")
    }
}

private final class ControlledRefreshRequestRecorder: @unchecked Sendable {
    let firstStarted = XCTestExpectation(description: "first controlled refresh request starts")
    let secondStarted = XCTestExpectation(description: "second controlled refresh request starts")

    private let lock = NSLock()
    private var pendingResponses: [(Int, Data) -> Void] = []

    func respond(
        to _: URLRequest,
        completion: @escaping (Int, Data) -> Void
    ) {
        let index = lock.withLock {
            pendingResponses.append(completion)
            return pendingResponses.count - 1
        }
        if index == 0 {
            firstStarted.fulfill()
        } else if index == 1 {
            secondStarted.fulfill()
        }
    }

    func release(request index: Int, status: Int = 200, data: Data) {
        let completion = lock.withLock { pendingResponses[index] }
        completion(status, data)
    }

    static func timelinePayload(recordingID: String, title: String) -> Data {
        Data(
            """
            {
              "recording": {
                "id": "\(recordingID)",
                "title": "\(title)",
                "created_at": "2026-08-14T20:00:00Z",
                "status": "ready"
              },
              "stages": [],
              "topics": [],
              "blocks": {},
              "live_segments": [],
              "merged_segments": []
            }
            """.utf8
        )
    }
}

private final class CreateRequestRecorder: @unchecked Sendable {
    static let serverRecordingID = "server-pendant-id"

    private let lock = NSLock()
    private var createBodies: [Data] = []
    private let responseStatuses: [Int]
    private var responseIndex = 0

    init(responseStatuses: [Int] = [200]) {
        self.responseStatuses = responseStatuses
    }

    func respond(to request: URLRequest) -> (Int, Data) {
        if request.httpMethod == "POST", request.url?.path == "/v1/recordings" {
            lock.lock()
            createBodies.append(Self.body(from: request))
            let status = responseStatuses[min(responseIndex, responseStatuses.count - 1)]
            responseIndex += 1
            lock.unlock()
            guard (200 ..< 300).contains(status) else {
                return (status, Data("create failed".utf8))
            }
            return (
                status,
                Data(
                    """
                    {
                      "id": "\(Self.serverRecordingID)",
                      "title": "New recording",
                      "created_at": "2026-08-09T12:00:00",
                      "status": "recording"
                    }
                    """.utf8
                )
            )
        }
        return (503, Data())
    }

    var lastCreateBody: [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = createBodies.last else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func body(from request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private final class TestIdleAudioSource: AudioSource {
    let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 48000,
        channels: 1,
        interleaved: false
    )!

    func prepare() throws {}

    func start(
        bufferHandler _: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) throws {}

    func stop() {}
}

private final class PendantFolderRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let folders: [[String: Any]]
    private let editStatus: Int
    private var paths: [String] = []
    private var folderCreateName: String?
    private var folderAssignmentID: String?

    init(folders: [[String: Any]], editStatus: Int = 200) {
        self.folders = folders
        self.editStatus = editStatus
    }

    func respond(to request: URLRequest) -> (Int, Data) {
        let path = request.url?.path ?? ""
        lock.lock()
        paths.append("\(request.httpMethod ?? "GET") \(path)")
        lock.unlock()

        switch (request.httpMethod, path) {
        case ("POST", "/v1/recordings"):
            return (
                200,
                Data(
                    """
                    {
                      "id": "server-pendant-id",
                      "title": "Pendant recording",
                      "created_at": "2026-08-09T12:00:00",
                      "status": "recording"
                    }
                    """.utf8
                )
            )
        case ("GET", "/v1/folders"):
            let data = (try? JSONSerialization.data(withJSONObject: ["folders": folders]))
                ?? Data(#"{"folders":[]}"#.utf8)
            return (200, data)
        case ("POST", "/v1/folders"):
            let body = Self.body(from: request)
            let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
            lock.lock()
            folderCreateName = payload?["name"] as? String
            lock.unlock()
            return (
                200,
                Data(#"{"id":"folder-pendant","name":"Pendant","recordings":0}"#.utf8)
            )
        case ("POST", "/v1/recordings/server-pendant-id/edits"):
            let body = Self.body(from: request)
            let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
            lock.lock()
            folderAssignmentID = payload?["value"] as? String
            lock.unlock()
            return (editStatus, Data(#"{}"#.utf8))
        default:
            return (503, Data())
        }
    }

    var requestPaths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return paths
    }

    var createdFolderName: String? {
        lock.lock()
        defer { lock.unlock() }
        return folderCreateName
    }

    var assignedFolderID: String? {
        lock.lock()
        defer { lock.unlock() }
        return folderAssignmentID
    }

    private static func body(from request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private final class UploadLifecycleRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var failingCreateIDs: Set<String>
    private let audioReceivedOverride: Int?
    private var paths: [String] = []
    private var successfulCreateID: String?

    init(failingCreateID: String? = nil, audioReceivedOverride: Int? = nil) {
        failingCreateIDs = Set(failingCreateID.map { [$0] } ?? [])
        self.audioReceivedOverride = audioReceivedOverride
    }

    init(failingCreateIDs: Set<String>, audioReceivedOverride: Int? = nil) {
        self.failingCreateIDs = failingCreateIDs
        self.audioReceivedOverride = audioReceivedOverride
    }

    func respond(to request: URLRequest) -> (Int, Data) {
        let path = request.url?.path ?? ""
        lock.lock()
        paths.append("\(request.httpMethod ?? "GET") \(path)")
        lock.unlock()

        if request.httpMethod == "GET", path == "/v1/health" {
            return (200, Data(#"{"ok":true}"#.utf8))
        }
        if request.httpMethod == "GET", path == "/v1/recordings" {
            lock.lock()
            let recordingID = successfulCreateID
            lock.unlock()
            guard let recordingID else {
                return (200, Data(#"{"recordings":[]}"#.utf8))
            }
            return (
                200,
                Data(
                    """
                    {"recordings":[{
                      "id":"\(recordingID)",
                      "title":"Retry recording",
                      "created_at":"2026-08-09T12:00:00",
                      "status":"processing"
                    }]}
                    """.utf8
                )
            )
        }
        if request.httpMethod == "DELETE" {
            return (200, Data(#"{"deleted":"ok"}"#.utf8))
        }
        if request.httpMethod == "POST", path == "/v1/recordings" {
            let body = Self.body(from: request).nonEmpty.flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            }
            let recordingID = body?["client_recording_id"] as? String ?? "server-generated"
            lock.lock()
            let shouldFail = failingCreateIDs.contains(recordingID)
            lock.unlock()
            if shouldFail {
                return (401, Data(#"{"detail":"account key required"}"#.utf8))
            }
            lock.lock()
            successfulCreateID = recordingID
            lock.unlock()
            return (
                200,
                Data(
                    """
                    {
                      "id": "\(recordingID)",
                      "title": "\(body?["title"] as? String ?? "Recording")",
                      "created_at": "2026-08-09T12:00:00",
                      "status": "recording"
                    }
                    """.utf8
                )
            )
        }
        if request.httpMethod == "PUT", path.hasSuffix("/audio") {
            let received = audioReceivedOverride ?? Self.body(from: request).count
            return (200, Data("{\"received\":\(received)}".utf8))
        }
        if request.httpMethod == "POST", path.hasSuffix("/finish") {
            let recordingID = path.split(separator: "/").dropLast().last ?? "unknown"
            return (
                200,
                Data("{\"id\":\"\(recordingID)\",\"status\":\"processing\"}".utf8)
            )
        }
        return (503, Data())
    }

    func allowCreate(_ recordingID: String) {
        lock.lock()
        failingCreateIDs.remove(recordingID)
        lock.unlock()
    }

    private static func body(from request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    var requestPaths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return paths
    }
}

private extension Data {
    var nonEmpty: Data? {
        isEmpty ? nil : self
    }
}

private final class InFlightCreateDeletionRecorder: @unchecked Sendable {
    let createStarted = XCTestExpectation(description: "create request is in flight")

    private let lock = NSLock()
    private let recordingID: String
    private let createdRecordingID: String
    private var paths: [String] = []
    private var createIDs: [String] = []
    private var pendingCreate: ((Int, Data) -> Void)?
    private var heldFirstCreate = false

    init(recordingID: String, createdRecordingID: String? = nil) {
        self.recordingID = recordingID
        self.createdRecordingID = createdRecordingID ?? recordingID
    }

    func respond(
        to request: URLRequest,
        completion: @escaping (Int, Data) -> Void
    ) {
        let path = request.url?.path ?? ""
        lock.lock()
        paths.append("\(request.httpMethod ?? "GET") \(path)")
        lock.unlock()
        if request.httpMethod == "POST", path == "/v1/recordings" {
            let body = Self.body(from: request)
            let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
            let requestID = payload?["client_recording_id"] as? String ?? "unknown"
            lock.lock()
            createIDs.append(requestID)
            let shouldHold = !heldFirstCreate
            heldFirstCreate = true
            if shouldHold {
                pendingCreate = completion
            }
            lock.unlock()
            if shouldHold {
                createStarted.fulfill()
            } else {
                completion(200, Self.createResponse(recordingID: requestID))
            }
        } else if request.httpMethod == "DELETE" {
            completion(200, Data(#"{"deleted":"ok"}"#.utf8))
        } else {
            completion(503, Data())
        }
    }

    func releaseCreate() {
        lock.lock()
        let completion = pendingCreate
        pendingCreate = nil
        lock.unlock()
        completion?(
            200,
            Self.createResponse(recordingID: createdRecordingID)
        )
    }

    private static func createResponse(recordingID: String) -> Data {
        Data(
            """
            {
              "id": "\(recordingID)",
              "title": "Pendant recording",
              "created_at": "2026-08-09T12:00:00",
              "status": "recording"
            }
            """.utf8
        )
    }

    private static func body(from request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    var requestPaths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return paths
    }

    var createRecordingIDs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return createIDs
    }
}

private final class InFlightDeleteRecorder: @unchecked Sendable {
    let deleteStarted = XCTestExpectation(description: "remote delete is in flight")

    private let lock = NSLock()
    private var pendingDelete: ((Int, Data) -> Void)?

    func respond(
        to request: URLRequest,
        completion: @escaping (Int, Data) -> Void
    ) {
        guard request.httpMethod == "DELETE" else {
            completion(503, Data())
            return
        }
        lock.lock()
        pendingDelete = completion
        lock.unlock()
        deleteStarted.fulfill()
    }

    func releaseDelete() {
        lock.lock()
        let completion = pendingDelete
        pendingDelete = nil
        lock.unlock()
        completion?(200, Data(#"{"deleted":"ok"}"#.utf8))
    }
}

private final class StaleRefreshDeletionRecorder: @unchecked Sendable {
    let listStarted = XCTestExpectation(description: "stale library refresh is in flight")

    private let lock = NSLock()
    private let recordingID: String
    private let deleteStatus: Int
    private var pendingList: ((Int, Data) -> Void)?

    init(recordingID: String, deleteStatus: Int = 200) {
        self.recordingID = recordingID
        self.deleteStatus = deleteStatus
    }

    func respond(
        to request: URLRequest,
        completion: @escaping (Int, Data) -> Void
    ) {
        switch (request.httpMethod, request.url?.path) {
        case ("GET", "/v1/recordings"):
            lock.lock()
            pendingList = completion
            lock.unlock()
            listStarted.fulfill()
        case ("DELETE", "/v1/recordings/\(recordingID)"):
            if deleteStatus == 200 {
                completion(200, Data(#"{"deleted":"ok"}"#.utf8))
            } else {
                completion(deleteStatus, Data(#"{"detail":"delete unavailable"}"#.utf8))
            }
        default:
            completion(503, Data())
        }
    }

    func releaseStaleList() {
        lock.lock()
        let completion = pendingList
        pendingList = nil
        lock.unlock()
        completion?(
            200,
            Data(
                """
                {"recordings":[{
                  "id":"\(recordingID)",
                  "title":"Stale server row",
                  "created_at":"2026-08-09T12:00:00",
                  "status":"processing"
                }]}
                """.utf8
            )
        )
    }
}

private final class OverlappingTickRequestRecorder: @unchecked Sendable {
    let firstCreateStarted = XCTestExpectation(description: "first create request is in flight")
    let twoLibraryRefreshes: XCTestExpectation = {
        let expectation = XCTestExpectation(description: "initial and coalesced library refreshes")
        expectation.expectedFulfillmentCount = 2
        return expectation
    }()

    private let lock = NSLock()
    private var createRequests = 0
    private var libraryRequests = 0
    private var pendingFirstCreateResponse: (() -> Void)?

    func respond(
        to request: URLRequest,
        completion: @escaping (Int, Data) -> Void
    ) {
        switch (request.httpMethod, request.url?.path) {
        case ("GET", "/v1/health"):
            completion(200, Data(#"{"ok":true}"#.utf8))
        case ("POST", "/v1/recordings"):
            lock.lock()
            createRequests += 1
            let requestNumber = createRequests
            lock.unlock()
            if requestNumber == 1 {
                firstCreateStarted.fulfill()
                let response = Self.createResponse(requestNumber: requestNumber)
                lock.lock()
                pendingFirstCreateResponse = { completion(200, response) }
                lock.unlock()
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak self] in
                    self?.releaseFirstCreateResponse()
                }
            } else {
                completion(200, Self.createResponse(requestNumber: requestNumber))
                releaseFirstCreateResponse()
            }
        case ("GET", "/v1/recordings"):
            lock.lock()
            libraryRequests += 1
            lock.unlock()
            twoLibraryRefreshes.fulfill()
            completion(200, Data(#"{"recordings":[]}"#.utf8))
        default:
            completion(503, Data())
        }
    }

    private static func createResponse(requestNumber: Int) -> Data {
        Data(
            """
            {
              "id": "server-overlap-\(requestNumber)",
              "title": "New recording",
              "created_at": "2026-08-09T12:00:00",
              "status": "recording"
            }
            """.utf8
        )
    }

    private func releaseFirstCreateResponse() {
        lock.lock()
        let response = pendingFirstCreateResponse
        pendingFirstCreateResponse = nil
        lock.unlock()
        response?()
    }

    var createRequestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return createRequests
    }

    var libraryRequestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return libraryRequests
    }
}

private final class ReconciliationDeleteRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let status: Int
    private var paths: [String] = []

    init(status: Int) {
        self.status = status
    }

    func respond(to request: URLRequest) -> (Int, Data) {
        let path = request.url?.path ?? ""
        lock.lock()
        paths.append("\(request.httpMethod ?? "GET") \(path)")
        lock.unlock()
        return (status, Data(#"{"detail":"retirement response"}"#.utf8))
    }

    var requestPaths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return paths
    }
}

private final class ReconciliationConcurrencyRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let holdRecordingCreate: Bool
    private let holdRecordingDelete: Bool
    private let holdHighlightDelete: Bool
    private let holdHighlightCreateRecordingID: String?
    private let libraryRecordingID: String?
    private let createdRecordingID: String
    private let highlightClientID: String
    private let heldHighlightCreateClientID: String?
    private var paths: [String] = []
    private var heldRecordingCreate: ((Int, Data) -> Void)?
    private var heldRecordingDelete: ((Int, Data) -> Void)?
    private var heldHighlightDelete: ((Int, Data) -> Void)?
    private var heldHighlightCreate: ((Int, Data) -> Void)?
    private var didHoldRecordingCreate = false
    private var didHoldRecordingDelete = false
    private var didHoldHighlightDelete = false
    private var didHoldHighlightCreate = false
    private var observedRecordingsList = false

    init(
        holdRecordingCreate: Bool = false,
        holdRecordingDelete: Bool = false,
        holdHighlightDelete: Bool = false,
        holdHighlightCreateRecordingID: String? = nil,
        libraryRecordingID: String? = nil,
        createdRecordingID: String = "server-reconciliation-remap",
        highlightClientID: String,
        heldHighlightCreateClientID: String? = nil
    ) {
        self.holdRecordingCreate = holdRecordingCreate
        self.holdRecordingDelete = holdRecordingDelete
        self.holdHighlightDelete = holdHighlightDelete
        self.holdHighlightCreateRecordingID = holdHighlightCreateRecordingID
        self.libraryRecordingID = libraryRecordingID
        self.createdRecordingID = createdRecordingID
        self.highlightClientID = highlightClientID
        self.heldHighlightCreateClientID = heldHighlightCreateClientID
    }

    func respond(
        to request: URLRequest,
        completion: @escaping (Int, Data) -> Void
    ) {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        lock.lock()
        paths.append("\(method) \(path)")
        let shouldHoldRecordingCreate = holdRecordingCreate
            && !didHoldRecordingCreate
            && method == "POST"
            && path == "/v1/recordings"
        let shouldHoldRecordingDelete = holdRecordingDelete
            && !didHoldRecordingDelete
            && method == "DELETE"
            && !path.contains("/highlights/")
        let shouldHoldHighlightDelete = holdHighlightDelete
            && !didHoldHighlightDelete
            && method == "DELETE"
            && path.contains("/highlights/")
        let shouldHoldHighlightCreate = !didHoldHighlightCreate
            && method == "POST"
            && holdHighlightCreateRecordingID.map {
                path == "/v1/recordings/\($0)/highlights"
            } == true
        if shouldHoldRecordingCreate {
            didHoldRecordingCreate = true
            heldRecordingCreate = completion
        } else if shouldHoldRecordingDelete {
            didHoldRecordingDelete = true
            heldRecordingDelete = completion
        } else if shouldHoldHighlightDelete {
            didHoldHighlightDelete = true
            heldHighlightDelete = completion
        } else if shouldHoldHighlightCreate {
            didHoldHighlightCreate = true
            heldHighlightCreate = completion
        }
        if method == "GET", path == "/v1/recordings" {
            observedRecordingsList = true
        }
        lock.unlock()

        if shouldHoldRecordingCreate {
            return
        }
        if shouldHoldRecordingDelete {
            return
        }
        if shouldHoldHighlightDelete {
            return
        }
        if shouldHoldHighlightCreate {
            return
        }
        switch (method, path) {
        case ("POST", "/v1/recordings"):
            completion(200, recordingResponse())
        case ("DELETE", _) where path.contains("/highlights/"):
            completion(200, Data(#"{"deleted":true}"#.utf8))
        case ("DELETE", _):
            completion(200, Data(#"{"deleted":true}"#.utf8))
        case ("GET", "/v1/recordings"):
            completion(200, libraryResponse())
        case ("GET", "/v1/folders"):
            completion(
                200,
                Data(#"{"folders":[{"id":"folder-pendant","name":"Pendant","recordings":0}]}"#.utf8)
            )
        case ("POST", _) where path.hasSuffix("/edits"):
            completion(200, Data(#"{}"#.utf8))
        case ("POST", _) where path.hasSuffix("/highlights"):
            completion(200, Data(
                """
                {"id":"server-highlight-after-remap","t":4.321,"client_highlight_id":"\(highlightClientID)"}
                """.utf8
            ))
        default:
            completion(503, Data())
        }
    }

    func releaseHeldRecordingCreate() {
        lock.lock()
        let completion = heldRecordingCreate
        heldRecordingCreate = nil
        lock.unlock()
        completion?(200, recordingResponse())
    }

    func releaseHeldRecordingDelete() {
        lock.lock()
        let completion = heldRecordingDelete
        heldRecordingDelete = nil
        lock.unlock()
        completion?(200, Data(#"{"deleted":true}"#.utf8))
    }

    func releaseHeldHighlightDelete() {
        lock.lock()
        let completion = heldHighlightDelete
        heldHighlightDelete = nil
        lock.unlock()
        completion?(200, Data(#"{"deleted":true}"#.utf8))
    }

    func releaseHeldHighlightCreate() {
        lock.lock()
        let completion = heldHighlightCreate
        heldHighlightCreate = nil
        lock.unlock()
        let clientID = heldHighlightCreateClientID ?? highlightClientID
        completion?(200, Data(
            """
            {"id":"server-highlight-held","t":1.111,"client_highlight_id":"\(clientID)"}
            """.utf8
        ))
    }

    var requestPaths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return paths
    }

    var hasHeldRecordingCreate: Bool {
        lock.withLock { heldRecordingCreate != nil }
    }

    var hasHeldRecordingDelete: Bool {
        lock.withLock { heldRecordingDelete != nil }
    }

    var hasHeldHighlightDelete: Bool {
        lock.withLock { heldHighlightDelete != nil }
    }

    var hasHeldHighlightCreate: Bool {
        lock.withLock { heldHighlightCreate != nil }
    }

    var hasObservedRecordingsList: Bool {
        lock.withLock { observedRecordingsList }
    }

    private func recordingResponse() -> Data {
        Data(
            """
            {"id":"\(
                createdRecordingID
            )","title":"Created recording","created_at":"2026-08-09T12:00:00","status":"recording"}
            """.utf8
        )
    }

    private func libraryResponse() -> Data {
        guard let libraryRecordingID else {
            return Data(#"{"recordings":[]}"#.utf8)
        }
        return Data(
            """
            {"recordings":[{"id":"\(
                libraryRecordingID
            )","title":"Corrected recording","created_at":"2026-08-09T12:01:00","status":"processing"}]}
            """.utf8
        )
    }
}

private final class OverlappingTickURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((
        URLRequest,
        @escaping (Int, Data) -> Void
    ) -> Void)?

    override static func canInit(with _: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func stopLoading() {}

    override func startLoading() {
        guard let handler = Self.handler else { return }
        handler(request) { [weak self] status, data in
            guard let self, let url = request.url else { return }
            let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: nil,
                headerFields: ["Content-Length": String(data.count)]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}

private actor SuspendingPendantAudioPublisher: PendantAudioPublishing {
    private var publicationStarted = false
    private var publicationStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var publicationContinuation: CheckedContinuation<String, Error>?

    func publish(_: EncodedPendantRecording) async throws -> String {
        publicationStarted = true
        let waiters = publicationStartWaiters
        publicationStartWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        return try await withCheckedThrowingContinuation { continuation in
            publicationContinuation = continuation
        }
    }

    func waitUntilPublicationStarts() async {
        guard !publicationStarted else { return }
        await withCheckedContinuation { continuation in
            publicationStartWaiters.append(continuation)
        }
    }

    func completePublication(relativePath: String) {
        publicationContinuation?.resume(returning: relativePath)
        publicationContinuation = nil
    }
}
