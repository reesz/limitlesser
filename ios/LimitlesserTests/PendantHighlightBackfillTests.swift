import Foundation
@testable import Limitlesser
import PendantCapture
import PendantProtocol
import SwiftData
import XCTest

final class PendantHighlightBackfillTests: XCTestCase {
    @MainActor
    func testRegistrationPersistsRecordingUploadAndMarkerCreateIntentsTogether() async throws {
        let fixture = try RegistrationFixture()
        defer { fixture.remove() }
        let sync = SyncEngine(api: fixture.api, audioDirectory: fixture.audioDirectory)
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer { sync.stop() }

        guard case let .registered(recordingID) = try await sync.registerPendantRecording(
            fixture.recording(highlights: [fixture.highlight(timeMilliseconds: 30000)])
        ) else {
            return XCTFail("expected a new registration")
        }

        let context = ModelContext(fixture.container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantSourceEntity>()), 1)
        let marker = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantHighlightMarkerEntity>()).first
        )
        XCTAssertEqual(marker.recordingID, recordingID)
        XCTAssertEqual(marker.sourceKey, fixture.sourceKey)
        XCTAssertEqual(marker.timeMilliseconds, 30000)
        XCTAssertEqual(marker.projectionRaw, "exact_audio_position")
        XCTAssertEqual(marker.stateRaw, "pending_create")
        let work = try context.fetch(FetchDescriptor<OutboxItemEntity>())
        XCTAssertEqual(work.map(\.kind).sorted(), [
            "audio",
            "create",
            "finish",
            "highlight_create",
        ])
        XCTAssertEqual(
            work.first(where: { $0.kind == "highlight_create" })?.payload,
            Data(marker.markerKey.utf8)
        )
    }

    @MainActor
    func testMarkerIntentSaveFailureRollsBackEntireRegistration() async throws {
        let fixture = try RegistrationFixture()
        defer { fixture.remove() }
        var failedContext: ModelContext?
        let sync = SyncEngine(
            api: fixture.api,
            audioDirectory: fixture.audioDirectory,
            pendantHighlightIntentSaver: { context in
                failedContext = context
                throw SaveFailure.injected
            }
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer { sync.stop() }

        do {
            _ = try await sync.registerPendantRecording(
                fixture.recording(highlights: [fixture.highlight(timeMilliseconds: 30000)])
            )
            XCTFail("the injected atomic save failure must escape")
        } catch {
            XCTAssertEqual(error as? SaveFailure, .injected)
        }

        // A later, unrelated save on SyncEngine's retained context must not
        // flush any objects inserted by the failed registration transaction.
        let retainedContext = try XCTUnwrap(failedContext)
        retainedContext.insert(OutboxItemEntity(kind: "unrelated", recordingID: "unrelated"))
        try retainedContext.save()

        let context = ModelContext(fixture.container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantSourceEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantHighlightMarkerEntity>()), 0)
        let work = try context.fetch(FetchDescriptor<OutboxItemEntity>())
        XCTAssertEqual(work.count, 1)
        XCTAssertEqual(work.first?.kind, "unrelated")
    }

    @MainActor
    func testAlreadyRegisteredRecordingAddsMissingMarkerButNeverReopensTombstone() async throws {
        let fixture = try RegistrationFixture()
        defer { fixture.remove() }
        let sync = SyncEngine(api: fixture.api, audioDirectory: fixture.audioDirectory)
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer { sync.stop() }
        let highlight = try fixture.highlight(timeMilliseconds: 30000)

        guard case let .registered(recordingID) = try await sync.registerPendantRecording(
            fixture.recording()
        ) else {
            return XCTFail("expected the first registration")
        }
        let repeated = try await sync.registerPendantRecording(
            fixture.recording(highlights: [highlight])
        )
        XCTAssertEqual(repeated, .alreadyRegistered(recordingID: recordingID))

        var context = ModelContext(fixture.container)
        let marker = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantHighlightMarkerEntity>()).first
        )
        XCTAssertEqual(marker.markerKey, highlight.markerKey)
        XCTAssertEqual(marker.stateRaw, "pending_create")
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<OutboxItemEntity>())
                .filter { $0.kind == "highlight_create" }.count,
            1
        )

        marker.stateRaw = PendantHighlightMarkerState.deletedByUser.rawValue
        for item in try context.fetch(FetchDescriptor<OutboxItemEntity>())
            where item.kind == "highlight_create" {
            context.delete(item)
        }
        try context.save()

        _ = try await sync.registerPendantRecording(
            fixture.recording(highlights: [highlight])
        )

        context = ModelContext(fixture.container)
        let tombstone = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantHighlightMarkerEntity>()).first
        )
        XCTAssertEqual(tombstone.stateRaw, "deleted_by_user")
        XCTAssertFalse(
            try context.fetch(FetchDescriptor<OutboxItemEntity>())
                .contains { $0.kind.hasPrefix("highlight_") }
        )
    }

    @MainActor
    func testHistoricalBackfillUsesExistingMappingsAndCompletesAllMarkersAtomically() async throws {
        let fixture = try BackfillFixture()
        defer { fixture.remove() }
        let highlight = try fixture.registration.highlight(timeMilliseconds: 45000)
        let encoded = fixture.registration.recording(highlights: [highlight])
        try fixture.persistReceipt(recordings: [encoded])
        try fixture.persistAccepted(recording: encoded, recordingID: "accepted-recording")
        let decoder = BackfillDecoderProbe(result: .init(
            recordings: [encoded],
            recognition: .matchingReceiptGrouping
        ))
        let sync = fixture.sync()
        await sync.start(container: fixture.registration.container)
        defer { sync.stop() }
        let coordinator = PendantHighlightBackfillCoordinator(
            receiptStore: fixture.receiptStore,
            sync: sync,
            activeImportStore: NoActiveImportStore(),
            decoder: { url, receipt in
                await decoder.decode(url: url, receipt: receipt)
            }
        )

        await coordinator.resumePendingBackfills()

        let context = ModelContext(fixture.registration.container)
        let marker = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantHighlightMarkerEntity>()).first
        )
        XCTAssertEqual(marker.recordingID, "accepted-recording")
        XCTAssertEqual(marker.markerKey, highlight.markerKey)
        XCTAssertEqual(marker.stateRaw, "pending_create")
        let state = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantHighlightBackfillStateEntity>()).first
        )
        XCTAssertEqual(state.decoderVersion, PendantHighlightBackfillCoordinator.decoderVersion)
        XCTAssertEqual(state.recognitionRaw, "matching_receipt_grouping")
        XCTAssertEqual(state.recognizedSourceKeys, [encoded.sourceKey])
        XCTAssertNil(state.lastTechnicalError)
        XCTAssertNotNil(state.completedAt)
        let decoderCalls = await decoder.callCount()
        XCTAssertEqual(decoderCalls, 1)
    }

    @MainActor
    func testZeroSourceLegacyRecoveryRegistersRecordingsThenPersistsSeparateOverlay() async throws {
        let fixture = try BackfillFixture()
        defer { fixture.remove() }
        let first = try fixture.registration.recording(highlights: [
            fixture.registration.highlight(timeMilliseconds: 30000),
            fixture.registration.highlight(timeMilliseconds: 45000),
        ])
        let secondRegistration = try RegistrationFixture(
            container: fixture.registration.container,
            audioDirectory: fixture.registration.audioDirectory,
            sourceKey: String(repeating: "b", count: 64)
        )
        let second = try secondRegistration.recording(highlights: [
            secondRegistration.highlight(timeMilliseconds: 4580),
        ])
        try fixture.persistReceipt(recordings: [], diagnostics: .init(
            pageCount: 784,
            recordCount: 15134,
            signatures: []
        ))
        let decoder = BackfillDecoderProbe(result: .init(
            recordings: [first, second],
            recognition: .recoveredPhysicalSessionsV2
        ))
        let sync = fixture.sync()
        await sync.start(container: fixture.registration.container)
        defer { sync.stop() }
        let coordinator = PendantHighlightBackfillCoordinator(
            receiptStore: fixture.receiptStore,
            sync: sync,
            activeImportStore: NoActiveImportStore(),
            decoder: { url, receipt in
                await decoder.decode(url: url, receipt: receipt)
            }
        )

        await coordinator.resumePendingBackfills()

        let context = ModelContext(fixture.registration.container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>()), 2)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantSourceEntity>()), 2)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantHighlightMarkerEntity>()), 3)
        let receipt = try XCTUnwrap(
            fixture.receiptStore.receipt(captureID: fixture.captureID)
        )
        XCTAssertEqual(receipt.orderedSourceKeys, [first.sourceKey, second.sourceKey])
        XCTAssertEqual(receipt.recordingRecordedAtMilliseconds, [
            first.recordedAtMilliseconds,
            second.recordedAtMilliseconds,
        ])
        XCTAssertEqual(receipt.recordingDurationMilliseconds, [
            Int64(first.durationMilliseconds),
            Int64(second.durationMilliseconds),
        ])
        XCTAssertEqual(receipt.cleanupDisposition, .retained)
        let state = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantHighlightBackfillStateEntity>()).first
        )
        XCTAssertNil(state.lastTechnicalError)
        XCTAssertEqual(state.recognitionRaw, "recovered_physical_sessions_v2")
        XCTAssertEqual(state.recognizedSourceKeys, [first.sourceKey, second.sourceKey])
        XCTAssertEqual(state.recognizedRecordedAtMilliseconds, [
            first.recordedAtMilliseconds,
            second.recordedAtMilliseconds,
        ])
        XCTAssertEqual(state.recognizedDurationMilliseconds, [
            Int64(first.durationMilliseconds),
            Int64(second.durationMilliseconds),
        ])

        let recoveredSources = try context.fetch(FetchDescriptor<PendantSourceEntity>())
            .sorted { $0.sourceKey < $1.sourceKey }
        let recoveredRecordings = try Dictionary(uniqueKeysWithValues: context.fetch(
            FetchDescriptor<RecordingEntity>()
        ).map { ($0.id, $0) })
        recoveredSources[0].backendAcceptedAt = Date()
        recoveredRecordings[recoveredSources[0].recordingID]?.isLocalOnly = false
        for item in try context.fetch(FetchDescriptor<OutboxItemEntity>())
            where item.recordingID == recoveredSources[0].recordingID
            && ["create", "audio", "finish"].contains(item.kind) {
            context.delete(item)
        }
        try context.save()
        XCTAssertEqual(
            try fixture.receiptStore.receipt(captureID: fixture.captureID)?.cleanupDisposition,
            .retained
        )
        let secondContext = ModelContext(fixture.registration.container)
        let secondSources = try secondContext.fetch(FetchDescriptor<PendantSourceEntity>())
            .sorted { $0.sourceKey < $1.sourceKey }
        let secondRecordings = try Dictionary(uniqueKeysWithValues: secondContext.fetch(
            FetchDescriptor<RecordingEntity>()
        ).map { ($0.id, $0) })
        secondSources[1].backendAcceptedAt = Date()
        secondRecordings[secondSources[1].recordingID]?.isLocalOnly = false
        for item in try secondContext.fetch(FetchDescriptor<OutboxItemEntity>())
            where item.recordingID == secondSources[1].recordingID
            && ["create", "audio", "finish"].contains(item.kind) {
            secondContext.delete(item)
        }
        try secondContext.save()
        XCTAssertEqual(
            try fixture.receiptStore.receipt(captureID: fixture.captureID)?.cleanupDisposition,
            .eligible
        )

        let deleteContext = ModelContext(fixture.registration.container)
        try PendantImportReceiptStore.markDeletedSourceKeys(
            [first.sourceKey],
            in: deleteContext
        )
        try deleteContext.save()
        let deletedReceipt = try XCTUnwrap(
            fixture.receiptStore.receipt(captureID: fixture.captureID)
        )
        XCTAssertEqual(deletedReceipt.deletedSourceKeys, [first.sourceKey])
        let deletedState = try XCTUnwrap(
            ModelContext(fixture.registration.container)
                .fetch(FetchDescriptor<PendantHighlightBackfillStateEntity>()).first
        )
        XCTAssertEqual(deletedState.deletedSourceKeys, [first.sourceKey])
    }

    @MainActor
    func testZeroSourceRecoveryPreservesCompletedCleanupHistory() async throws {
        let fixture = try BackfillFixture()
        defer { fixture.remove() }
        let encoded = try fixture.registration.recording(highlights: [
            fixture.registration.highlight(timeMilliseconds: 30000),
        ])
        try fixture.persistReceipt(recordings: [], diagnostics: .init(
            pageCount: 1,
            recordCount: 1,
            signatures: []
        ))
        let completedAt = Date(timeIntervalSince1970: 1_786_680_000)
        let seed = ModelContext(fixture.registration.container)
        let receipt = try XCTUnwrap(
            seed.fetch(FetchDescriptor<PendantImportReceiptEntity>()).first
        )
        receipt.cleanupDisposition = .cleaned
        receipt.cleanupCompletedAt = completedAt
        try seed.save()
        let sync = fixture.sync()
        await sync.start(container: fixture.registration.container)
        defer { sync.stop() }
        let coordinator = PendantHighlightBackfillCoordinator(
            receiptStore: fixture.receiptStore,
            sync: sync,
            activeImportStore: NoActiveImportStore(),
            decoder: { _, _ in .init(
                recordings: [encoded],
                recognition: .recoveredPhysicalSessionsV2
            ) }
        )

        await coordinator.resumePendingBackfills()

        let recovered = try XCTUnwrap(
            fixture.receiptStore.receipt(captureID: fixture.captureID)
        )
        XCTAssertEqual(recovered.orderedSourceKeys, [encoded.sourceKey])
        XCTAssertEqual(recovered.cleanupDisposition, .cleaned)
        XCTAssertEqual(recovered.cleanupCompletedAt, completedAt)
    }

    @MainActor
    func testDuplicateMarkerAcrossRecoveredRecordingsFailsBeforeAnyRows() async throws {
        let fixture = try BackfillFixture()
        defer { fixture.remove() }
        let highlight = try fixture.registration.highlight(timeMilliseconds: 30000)
        let first = fixture.registration.recording(highlights: [highlight])
        let secondFixture = try RegistrationFixture(
            container: fixture.registration.container,
            audioDirectory: fixture.registration.audioDirectory,
            sourceKey: String(repeating: "b", count: 64)
        )
        let second = secondFixture.recording(highlights: [highlight])
        try fixture.persistReceipt(recordings: [])
        let sync = fixture.sync()
        await sync.start(container: fixture.registration.container)
        defer { sync.stop() }
        let coordinator = PendantHighlightBackfillCoordinator(
            receiptStore: fixture.receiptStore,
            sync: sync,
            activeImportStore: NoActiveImportStore(),
            decoder: { _, _ in .init(
                recordings: [first, second],
                recognition: .recoveredPhysicalSessionsV2
            ) }
        )

        await coordinator.resumePendingBackfills()

        let context = ModelContext(fixture.registration.container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantSourceEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantHighlightMarkerEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        let state = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantHighlightBackfillStateEntity>()).first
        )
        XCTAssertEqual(state.decoderVersion, 0)
        XCTAssertNil(state.completedAt)
        XCTAssertNotNil(state.lastTechnicalError)
    }

    @MainActor
    func testGenuineNoRecordingCaptureAdvancesVersionWithoutInventingRows() async throws {
        let fixture = try BackfillFixture()
        defer { fixture.remove() }
        try fixture.persistReceipt(recordings: [], diagnostics: .init(
            pageCount: 1,
            recordCount: 1,
            signatures: []
        ))
        let sync = fixture.sync()
        await sync.start(container: fixture.registration.container)
        defer { sync.stop() }
        let coordinator = PendantHighlightBackfillCoordinator(
            receiptStore: fixture.receiptStore,
            sync: sync,
            activeImportStore: NoActiveImportStore(),
            decoder: { _, _ in .init(recordings: [], recognition: .noRecordings) }
        )

        await coordinator.resumePendingBackfills()

        let context = ModelContext(fixture.registration.container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantSourceEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantHighlightMarkerEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        let state = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantHighlightBackfillStateEntity>()).first
        )
        XCTAssertEqual(state.recognitionRaw, "no_recordings")
        XCTAssertEqual(state.decoderVersion, PendantHighlightBackfillCoordinator.decoderVersion)
    }

    func testPhysicalRecoveryRequiresBalancedBoundariesAndCompleteAudioCoverage() {
        let packet = Data([0x08])
        let valid = verifiedPage(
            index: 1,
            packets: [packet, packet],
            boundaries: [
                .init(kind: .startPhysicalRecording, frameOffset: 0),
                .init(kind: .stopPhysicalRecording, frameOffset: 2),
            ]
        )
        XCTAssertTrue(PendantHighlightBackfillCoordinator.hasCompletePhysicalCoverage([valid]))

        let trailingStart = verifiedPage(
            index: 2,
            packets: [packet, packet, packet],
            boundaries: [
                .init(kind: .startPhysicalRecording, frameOffset: 0),
                .init(kind: .stopPhysicalRecording, frameOffset: 2),
                .init(kind: .startPhysicalRecording, frameOffset: 2),
            ]
        )
        XCTAssertFalse(
            PendantHighlightBackfillCoordinator.hasCompletePhysicalCoverage([trailingStart])
        )
        let leadingStop = verifiedPage(
            index: 3,
            packets: [packet],
            boundaries: [
                .init(kind: .stopPhysicalRecording, frameOffset: 0),
            ]
        )
        XCTAssertFalse(
            PendantHighlightBackfillCoordinator.hasCompletePhysicalCoverage([leadingStop])
        )
        let uncoveredAudio = verifiedPage(
            index: 4,
            packets: [packet, packet, packet],
            boundaries: [
                .init(kind: .startPhysicalRecording, frameOffset: 1),
                .init(kind: .stopPhysicalRecording, frameOffset: 3),
            ]
        )
        XCTAssertFalse(
            PendantHighlightBackfillCoordinator.hasCompletePhysicalCoverage(
                [uncoveredAudio],
                legacyPacketCount: 3,
                recoveredPacketCount: 2
            )
        )
    }

    @MainActor
    func testRecoveredUpgradeFailsClosedWhenSourceDisappearsWithoutDeletionEvidence() async throws {
        let fixture = try BackfillFixture()
        defer { fixture.remove() }
        let encoded = try fixture.registration.recording(highlights: [
            fixture.registration.highlight(timeMilliseconds: 30000),
        ])
        try fixture.persistReceipt(recordings: [])
        let sync = fixture.sync()
        await sync.start(container: fixture.registration.container)
        defer { sync.stop() }
        try await sync.recoverZeroSourcePendantRecordings(
            captureID: fixture.captureID,
            recordings: [encoded],
            decoderVersion: 1
        )
        let context = ModelContext(fixture.registration.container)
        let source = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantSourceEntity>()).first
        )
        context.delete(source)
        try context.save()

        do {
            try await sync.recoverZeroSourcePendantRecordings(
                captureID: fixture.captureID,
                recordings: [encoded],
                decoderVersion: 2
            )
            XCTFail("missing source without durable deletion evidence must fail closed")
        } catch let error as PendantHighlightBackfillError {
            XCTAssertEqual(error, .sourceMappingMissing(encoded.sourceKey))
        }

        let reopened = ModelContext(fixture.registration.container)
        let state = try XCTUnwrap(
            reopened.fetch(FetchDescriptor<PendantHighlightBackfillStateEntity>()).first
        )
        XCTAssertEqual(state.decoderVersion, 1)
        XCTAssertTrue(state.deletedSourceKeys.isEmpty)
    }

    @MainActor
    func testRecoveredProvenanceSurvivesOrdinaryUpgradeAndNewFailureIsRecorded() async throws {
        let fixture = try BackfillFixture()
        defer { fixture.remove() }
        let encoded = try fixture.registration.recording(highlights: [
            fixture.registration.highlight(timeMilliseconds: 30000),
        ])
        try fixture.persistReceipt(recordings: [])
        let sync = fixture.sync()
        await sync.start(container: fixture.registration.container)
        defer { sync.stop() }
        try await sync.recoverZeroSourcePendantRecordings(
            captureID: fixture.captureID,
            recordings: [encoded],
            decoderVersion: 1
        )
        try sync.completePendantHighlightBackfill(
            captureID: fixture.captureID,
            recordings: [encoded],
            recognition: .matchingReceiptGrouping,
            expectedReceiptSourceKeys: [encoded.sourceKey],
            deletedSourceKeys: [],
            decoderVersion: 2
        )
        var context = ModelContext(fixture.registration.container)
        var state = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantHighlightBackfillStateEntity>()).first
        )
        XCTAssertEqual(state.decoderVersion, 2)
        XCTAssertEqual(state.recognitionRaw, "recovered_physical_sessions_v2")
        let completedAt = try XCTUnwrap(state.completedAt)

        sync.recordPendantHighlightBackfillFailure(
            captureID: fixture.captureID,
            attemptedDecoderVersion: 3,
            error: PendantHighlightBackfillError.receiptEvidenceMismatch
        )

        context = ModelContext(fixture.registration.container)
        state = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantHighlightBackfillStateEntity>()).first
        )
        XCTAssertEqual(state.decoderVersion, 2)
        XCTAssertEqual(state.completedAt, completedAt)
        XCTAssertNotNil(state.lastTechnicalError)
    }

    @MainActor
    func testActiveImportSidecarRefusesRadioFreeBackfillBeforeBundleDecode() async throws {
        let fixture = try BackfillFixture()
        defer { fixture.remove() }
        try fixture.persistReceipt(recordings: [])
        let decoder = BackfillDecoderProbe(result: .init(
            recordings: [],
            recognition: .noRecordings
        ))
        let active = PendantActiveImport(
            bundleName: fixture.bundleURL.lastPathComponent,
            captureID: fixture.captureID
        )
        let sync = fixture.sync()
        await sync.start(container: fixture.registration.container)
        defer { sync.stop() }
        let coordinator = PendantHighlightBackfillCoordinator(
            receiptStore: fixture.receiptStore,
            sync: sync,
            activeImportStore: FixedActiveImportStore(active: active),
            decoder: { url, receipt in
                await decoder.decode(url: url, receipt: receipt)
            }
        )

        await coordinator.resumePendingBackfills()

        let decoderCalls = await decoder.callCount()
        XCTAssertEqual(decoderCalls, 0)
        let context = ModelContext(fixture.registration.container)
        XCTAssertEqual(
            try context.fetchCount(FetchDescriptor<PendantHighlightBackfillStateEntity>()),
            0
        )
    }

    @MainActor
    func testImportStartingDuringDecodePreventsBackfillCommitWithoutErrorState() async throws {
        let fixture = try BackfillFixture()
        defer { fixture.remove() }
        let encoded = try fixture.registration.recording(highlights: [
            fixture.registration.highlight(timeMilliseconds: 30000),
        ])
        try fixture.persistReceipt(recordings: [])
        let decoder = SuspendedBackfillDecoder(result: .init(
            recordings: [encoded],
            recognition: .recoveredPhysicalSessionsV2
        ))
        let activeStore = MutableActiveImportStore()
        let sync = fixture.sync()
        await sync.start(container: fixture.registration.container)
        defer { sync.stop() }
        let coordinator = PendantHighlightBackfillCoordinator(
            receiptStore: fixture.receiptStore,
            sync: sync,
            activeImportStore: activeStore,
            decoder: { url, receipt in
                await decoder.decode(url: url, receipt: receipt)
            }
        )
        let task = Task { @MainActor in
            await coordinator.resumePendingBackfills()
        }
        await decoder.waitUntilStarted()
        await activeStore.set(PendantActiveImport(
            bundleName: fixture.bundleURL.lastPathComponent,
            captureID: fixture.captureID
        ))
        await decoder.resume()
        await task.value

        let context = ModelContext(fixture.registration.container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantSourceEntity>()), 0)
        XCTAssertEqual(
            try context.fetchCount(FetchDescriptor<PendantHighlightBackfillStateEntity>()),
            0
        )
    }

    @MainActor
    func testFailedAtomicRegistrationCanRetryAgainstPublishedAudio() async throws {
        let fixture = try RegistrationFixture()
        defer { fixture.remove() }
        let saver = FailFirstSaver()
        let sync = SyncEngine(
            api: fixture.api,
            audioDirectory: fixture.audioDirectory,
            pendantHighlightIntentSaver: { context in try saver.save(context) }
        )
        sync.simulateOffline = true
        await sync.start(container: fixture.container)
        defer { sync.stop() }
        let recording = try fixture.recording(highlights: [
            fixture.highlight(timeMilliseconds: 30000),
        ])

        do {
            _ = try await sync.registerPendantRecording(recording)
            XCTFail("expected injected save failure")
        } catch {
            XCTAssertEqual(error as? SaveFailure, .injected)
        }
        guard case .registered = try await sync.registerPendantRecording(recording) else {
            return XCTFail("retry should register against the matching published audio")
        }

        let context = ModelContext(fixture.container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantSourceEntity>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantHighlightMarkerEntity>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 4)
    }

    @MainActor
    func testRegistrationMapsEveryProjectionAndRejectsMismatchedEvidenceKey() async throws {
        let fixture = try RegistrationFixture()
        defer { fixture.remove() }
        let sync = fixtureSync(fixture)
        await sync.start(container: fixture.container)
        defer { sync.stop() }
        let projections: [VerifiedPendantHighlight.Projection] = [
            .exactAudioPosition,
            .compressedSilenceSeam,
            .leadingSeam,
            .trailingSeam,
        ]
        let highlights = try projections.enumerated().map { index, projection in
            try fixture.highlight(
                timeMilliseconds: Int64(index * 1000),
                projection: projection
            )
        }

        _ = try await sync.registerPendantRecording(
            fixture.recording(highlights: highlights)
        )

        let context = ModelContext(fixture.container)
        let markers = try context.fetch(FetchDescriptor<PendantHighlightMarkerEntity>())
        XCTAssertEqual(Set(markers.map(\.projectionRaw)), Set([
            "exact_audio_position",
            "compressed_silence_seam",
            "leading_seam",
            "trailing_seam",
        ]))

        let second = try RegistrationFixture(
            container: fixture.container,
            audioDirectory: fixture.audioDirectory,
            sourceKey: String(repeating: "b", count: 64)
        )
        let valid = try second.highlight(timeMilliseconds: 10)
        let mismatched = VerifiedPendantHighlight(
            markerKey: "ph-" + String(repeating: "f", count: 64),
            timeMilliseconds: valid.timeMilliseconds,
            projection: valid.projection,
            evidence: valid.evidence
        )
        do {
            _ = try await sync.registerPendantRecording(
                second.recording(highlights: [mismatched])
            )
            XCTFail("expected mismatched marker evidence to fail")
        } catch {}
        let reopened = ModelContext(fixture.container)
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<RecordingEntity>()), 1)
    }

    @MainActor
    func testAttemptedPendingCreateUsesMoveJournalWhenGroupingChanges() async throws {
        let fixture = try RegistrationFixture()
        defer { fixture.remove() }
        let sync = fixtureSync(fixture)
        await sync.start(container: fixture.container)
        defer { sync.stop() }
        let highlight = try fixture.highlight(timeMilliseconds: 30000)
        guard case let .registered(oldRecordingID) = try await sync.registerPendantRecording(
            fixture.recording(highlights: [highlight])
        ) else {
            return XCTFail("expected initial registration")
        }
        let seed = ModelContext(fixture.container)
        let create = try XCTUnwrap(
            seed.fetch(FetchDescriptor<OutboxItemEntity>())
                .first(where: { $0.kind == "highlight_create" })
        )
        create.attempts = 1
        try seed.save()
        let corrected = try RegistrationFixture(
            container: fixture.container,
            audioDirectory: fixture.audioDirectory,
            sourceKey: String(repeating: "b", count: 64)
        )
        guard case let .registered(newRecordingID) = try await sync.registerPendantRecording(
            corrected.recording(highlights: [highlight])
        ) else {
            return XCTFail("expected corrected registration")
        }

        let context = ModelContext(fixture.container)
        let marker = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantHighlightMarkerEntity>()).first
        )
        XCTAssertEqual(marker.stateRaw, "moving")
        XCTAssertEqual(marker.moveOldRecordingID, oldRecordingID)
        XCTAssertEqual(marker.moveTargetRecordingID, newRecordingID)
        XCTAssertEqual(marker.moveOldTimeMilliseconds, 30000)
        XCTAssertEqual(marker.moveTargetTimeMilliseconds, 30000)
        let work = try XCTUnwrap(
            context.fetch(FetchDescriptor<OutboxItemEntity>())
                .first(where: { $0.payload == Data(highlight.markerKey.utf8) })
        )
        XCTAssertEqual(work.kind, "highlight_move")
        XCTAssertEqual(work.attempts, 1)
    }

    @MainActor
    func testGroupingRepairSameRecordingChangeUsesDurableUpdateJournal() async throws {
        let fixture = try RegistrationFixture()
        defer { fixture.remove() }
        let sync = fixtureSync(fixture)
        await sync.start(container: fixture.container)
        defer { sync.stop() }
        let original = try fixture.highlight(timeMilliseconds: 30000)
        guard case let .registered(recordingID) = try await sync.registerPendantRecording(
            fixture.recording(highlights: [original])
        ) else {
            return XCTFail("expected initial registration")
        }
        let seed = ModelContext(fixture.container)
        let marker = try XCTUnwrap(
            seed.fetch(FetchDescriptor<PendantHighlightMarkerEntity>()).first
        )
        marker.stateRaw = PendantHighlightMarkerState.submitted.rawValue
        marker.serverHighlightID = original.markerKey
        for work in try seed.fetch(FetchDescriptor<OutboxItemEntity>())
            where work.kind.hasPrefix("highlight_") {
            seed.delete(work)
        }
        try seed.save()
        let corrected = VerifiedPendantHighlight(
            markerKey: original.markerKey,
            timeMilliseconds: 40000,
            projection: .compressedSilenceSeam,
            evidence: original.evidence
        )

        _ = try await sync.registerPendantRecording(
            fixture.recording(highlights: [corrected])
        )

        let context = ModelContext(fixture.container)
        let persisted = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantHighlightMarkerEntity>()).first
        )
        XCTAssertEqual(persisted.stateRaw, "moving")
        XCTAssertEqual(persisted.moveOldRecordingID, recordingID)
        XCTAssertEqual(persisted.moveTargetRecordingID, recordingID)
        XCTAssertEqual(persisted.moveOldTimeMilliseconds, 30000)
        XCTAssertEqual(persisted.moveTargetTimeMilliseconds, 40000)
        XCTAssertEqual(persisted.projectionRaw, "compressed_silence_seam")
        let work = try XCTUnwrap(
            context.fetch(FetchDescriptor<OutboxItemEntity>())
                .first(where: { $0.payload == Data(original.markerKey.utf8) })
        )
        XCTAssertEqual(work.kind, "highlight_update")
    }

    @MainActor
    func testAttemptedPendingCreateKeepsCreateWorkWhenTargetIsUnchanged() async throws {
        let fixture = try RegistrationFixture()
        defer { fixture.remove() }
        let sync = fixtureSync(fixture)
        await sync.start(container: fixture.container)
        defer { sync.stop() }
        let highlight = try fixture.highlight(timeMilliseconds: 30000)
        _ = try await sync.registerPendantRecording(
            fixture.recording(highlights: [highlight])
        )
        let seed = ModelContext(fixture.container)
        let create = try XCTUnwrap(
            seed.fetch(FetchDescriptor<OutboxItemEntity>())
                .first(where: { $0.kind == "highlight_create" })
        )
        create.attempts = 1
        try seed.save()

        _ = try await sync.registerPendantRecording(
            fixture.recording(highlights: [highlight])
        )

        let context = ModelContext(fixture.container)
        let marker = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantHighlightMarkerEntity>()).first
        )
        XCTAssertEqual(marker.stateRaw, "pending_create")
        XCTAssertNil(marker.moveOldRecordingID)
        let work = try XCTUnwrap(
            context.fetch(FetchDescriptor<OutboxItemEntity>())
                .first(where: { $0.payload == Data(highlight.markerKey.utf8) })
        )
        XCTAssertEqual(work.kind, "highlight_create")
        XCTAssertEqual(work.attempts, 1)
    }

    @MainActor
    func testAttemptedPendingCreateTimeCorrectionUsesDeleteThenCreateMoveJournal() async throws {
        let fixture = try RegistrationFixture()
        defer { fixture.remove() }
        let sync = fixtureSync(fixture)
        await sync.start(container: fixture.container)
        defer { sync.stop() }
        let original = try fixture.highlight(timeMilliseconds: 30000)
        guard case let .registered(recordingID) = try await sync.registerPendantRecording(
            fixture.recording(highlights: [original])
        ) else {
            return XCTFail("expected initial registration")
        }
        let seed = ModelContext(fixture.container)
        let create = try XCTUnwrap(
            seed.fetch(FetchDescriptor<OutboxItemEntity>())
                .first(where: { $0.kind == "highlight_create" })
        )
        create.attempts = 1
        try seed.save()
        let corrected = VerifiedPendantHighlight(
            markerKey: original.markerKey,
            timeMilliseconds: 40000,
            projection: .exactAudioPosition,
            evidence: original.evidence
        )

        _ = try await sync.registerPendantRecording(
            fixture.recording(highlights: [corrected])
        )

        let context = ModelContext(fixture.container)
        let marker = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantHighlightMarkerEntity>()).first
        )
        XCTAssertEqual(marker.stateRaw, "moving")
        XCTAssertEqual(marker.moveOldRecordingID, recordingID)
        XCTAssertEqual(marker.moveTargetRecordingID, recordingID)
        XCTAssertNil(marker.serverHighlightID)
        let work = try XCTUnwrap(
            context.fetch(FetchDescriptor<OutboxItemEntity>())
                .first(where: { $0.payload == Data(original.markerKey.utf8) })
        )
        XCTAssertEqual(work.kind, "highlight_move")
        XCTAssertEqual(work.attempts, 1)
    }

    @MainActor
    func testConflictedMarkerRemainsFailClosedWhenGroupingChanges() async throws {
        let fixture = try RegistrationFixture()
        defer { fixture.remove() }
        let sync = fixtureSync(fixture)
        await sync.start(container: fixture.container)
        defer { sync.stop() }
        let highlight = try fixture.highlight(timeMilliseconds: 30000)
        guard case let .registered(oldRecordingID) = try await sync.registerPendantRecording(
            fixture.recording(highlights: [highlight])
        ) else {
            return XCTFail("expected initial registration")
        }
        let seed = ModelContext(fixture.container)
        let marker = try XCTUnwrap(
            seed.fetch(FetchDescriptor<PendantHighlightMarkerEntity>()).first
        )
        marker.stateRaw = PendantHighlightMarkerState.conflicted.rawValue
        marker.lastTechnicalError = "server conflict"
        for work in try seed.fetch(FetchDescriptor<OutboxItemEntity>())
            where work.kind.hasPrefix("highlight_") {
            seed.delete(work)
        }
        try seed.save()
        let corrected = try RegistrationFixture(
            container: fixture.container,
            audioDirectory: fixture.audioDirectory,
            sourceKey: String(repeating: "b", count: 64)
        )
        _ = try await sync.registerPendantRecording(
            corrected.recording(highlights: [highlight])
        )

        let context = ModelContext(fixture.container)
        let persisted = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantHighlightMarkerEntity>()).first
        )
        XCTAssertEqual(persisted.stateRaw, "conflicted")
        XCTAssertEqual(persisted.recordingID, oldRecordingID)
        XCTAssertEqual(persisted.sourceKey, fixture.sourceKey)
        XCTAssertEqual(persisted.lastTechnicalError, "server conflict")
        XCTAssertFalse(try context.fetch(FetchDescriptor<OutboxItemEntity>())
            .contains { $0.kind.hasPrefix("highlight_") })
        XCTAssertThrowsError(
            try sync.pendantHighlightsAreSettled(markerKeys: [highlight.markerKey])
        )
    }

    @MainActor
    func testGroupingRepairGateAcceptsOnlySubmittedOrTerminalTombstonedMarkers() async throws {
        let fixture = try RegistrationFixture()
        defer { fixture.remove() }
        let sync = fixtureSync(fixture)
        await sync.start(container: fixture.container)
        defer { sync.stop() }
        let highlight = try fixture.highlight(timeMilliseconds: 30000)
        _ = try await sync.registerPendantRecording(
            fixture.recording(highlights: [highlight])
        )
        XCTAssertFalse(try sync.pendantHighlightsAreSettled(markerKeys: [highlight.markerKey]))

        var context = ModelContext(fixture.container)
        var marker = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantHighlightMarkerEntity>()).first
        )
        marker.stateRaw = PendantHighlightMarkerState.submitted.rawValue
        for work in try context.fetch(FetchDescriptor<OutboxItemEntity>())
            where work.kind.hasPrefix("highlight_") {
            context.delete(work)
        }
        try context.save()
        XCTAssertTrue(try sync.pendantHighlightsAreSettled(markerKeys: [highlight.markerKey]))

        context = ModelContext(fixture.container)
        marker = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantHighlightMarkerEntity>()).first
        )
        marker.stateRaw = PendantHighlightMarkerState.deletedByUser.rawValue
        try context.save()
        XCTAssertTrue(try sync.pendantHighlightsAreSettled(markerKeys: [highlight.markerKey]))
    }

    @MainActor
    func testMissingHistoricalMappingLeavesVersionStaleWithoutPartialMarkers() async throws {
        let fixture = try BackfillFixture()
        defer { fixture.remove() }
        let encoded = try fixture.registration.recording(highlights: [
            fixture.registration.highlight(timeMilliseconds: 30000),
        ])
        try fixture.persistReceipt(recordings: [encoded])
        let sync = fixture.sync()
        await sync.start(container: fixture.registration.container)
        defer { sync.stop() }
        let coordinator = PendantHighlightBackfillCoordinator(
            receiptStore: fixture.receiptStore,
            sync: sync,
            activeImportStore: NoActiveImportStore(),
            decoder: { _, _ in .init(
                recordings: [encoded],
                recognition: .matchingReceiptGrouping
            ) }
        )

        await coordinator.resumePendingBackfills()

        let context = ModelContext(fixture.registration.container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantHighlightMarkerEntity>()), 0)
        let state = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantHighlightBackfillStateEntity>()).first
        )
        XCTAssertEqual(state.decoderVersion, 0)
        XCTAssertNil(state.completedAt)
        XCTAssertNotNil(state.lastTechnicalError)
    }

    @MainActor
    func testDeletedHistoricalSourceIsExcludedAndTerminalMarkerTombstoneIsNotReopened()
        async throws {
        let fixture = try BackfillFixture()
        defer { fixture.remove() }
        let highlight = try fixture.registration.highlight(timeMilliseconds: 30000)
        let encoded = fixture.registration.recording(highlights: [highlight])
        try fixture.persistReceipt(recordings: [encoded])
        let seed = ModelContext(fixture.registration.container)
        try PendantImportReceiptStore.markDeletedSourceKeys([encoded.sourceKey], in: seed)
        let tombstone = PendantHighlightMarkerEntity(
            markerKey: highlight.markerKey,
            sourceKey: encoded.sourceKey,
            recordingID: "deleted-recording",
            timeMilliseconds: highlight.timeMilliseconds,
            projectionRaw: PendantHighlightProjection.exactAudioPosition.rawValue
        )
        tombstone.stateRaw = PendantHighlightMarkerState.deletedByUser.rawValue
        seed.insert(tombstone)
        try seed.save()
        let sync = fixture.sync()
        await sync.start(container: fixture.registration.container)
        defer { sync.stop() }
        let coordinator = PendantHighlightBackfillCoordinator(
            receiptStore: fixture.receiptStore,
            sync: sync,
            activeImportStore: NoActiveImportStore(),
            decoder: { _, _ in .init(
                recordings: [encoded],
                recognition: .matchingReceiptGrouping
            ) }
        )

        await coordinator.resumePendingBackfills()

        let context = ModelContext(fixture.registration.container)
        let persisted = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantHighlightMarkerEntity>()).first
        )
        XCTAssertEqual(persisted.stateRaw, "deleted_by_user")
        XCTAssertFalse(try context.fetch(FetchDescriptor<OutboxItemEntity>())
            .contains { $0.kind.hasPrefix("highlight_") })
        let state = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantHighlightBackfillStateEntity>()).first
        )
        XCTAssertEqual(state.deletedSourceKeys, [encoded.sourceKey])
        XCTAssertEqual(state.decoderVersion, PendantHighlightBackfillCoordinator.decoderVersion)
    }
}

private enum SaveFailure: Error {
    case injected
}

private func verifiedPage(
    index: Int,
    packets: [Data],
    boundaries: [RecordingBoundary]
) -> VerifiedFlashPage {
    VerifiedFlashPage(
        key: PageKey(session: 7, index: index),
        timestampMilliseconds: 1_700_000_000_000,
        boundaries: boundaries,
        opusPackets: packets,
        rawPageDigest: Digest.sha256(Data("page-\(index)".utf8))
    )
}

private struct RegistrationFixture {
    let container: ModelContainer
    let audioDirectory: URL
    let api: APIClient
    let sourceKey: String

    init(
        container: ModelContainer? = nil,
        audioDirectory: URL? = nil,
        sourceKey: String = String(repeating: "a", count: 64)
    ) throws {
        self.container = try container ?? StoreSupport.container(inMemory: true)
        self.audioDirectory = audioDirectory
            ?? FileManager.default.temporaryDirectory.appendingPathComponent(
                "pendant-highlight-registration-\(UUID().uuidString)",
                isDirectory: true
            )
        self.sourceKey = sourceKey
        try FileManager.default.createDirectory(
            at: self.audioDirectory,
            withIntermediateDirectories: true
        )
        let suiteName = "pendant-highlight-registration-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        api = APIClient(config: ServerConfig(defaults: defaults))
    }

    func remove() {
        try? FileManager.default.removeItem(at: audioDirectory)
    }

    func recording(
        highlights: [VerifiedPendantHighlight] = []
    ) -> EncodedPendantRecording {
        let audio = Data("atomic-highlight-audio".utf8)
        return EncodedPendantRecording(
            sourceKey: sourceKey,
            oggOpus: audio,
            audioSHA256: Digest.sha256(audio).hexString,
            packetCount: 1,
            durationMilliseconds: 60000,
            recordedAtMilliseconds: 1_700_000_000_000,
            highlights: highlights
        )
    }

    func highlight(
        timeMilliseconds: Int64,
        projection: VerifiedPendantHighlight.Projection = .exactAudioPosition
    ) throws -> VerifiedPendantHighlight {
        let event = try VerifiedPendantButtonEvent(
            captureIdentity: .bindingID(UUID(
                uuid: (
                    0x10,
                    0x20,
                    0x30,
                    0x40,
                    0x50,
                    0x60,
                    0x70,
                    0x80,
                    0x90,
                    0xA0,
                    0xB0,
                    0xC0,
                    0xD0,
                    0xE0,
                    0xF0,
                    0x00
                )
            )),
            storageSession: 7,
            kind: .shortPress,
            eventOrdinal: UInt64(timeMilliseconds),
            deviceTimestampMilliseconds: 1_700_000_000_000 + timeMilliseconds,
            envelopeDigest: Digest.sha256(Data("event-\(timeMilliseconds)".utf8)),
            evidenceLocations: [
                .init(
                    pageKey: PageKey(session: 7, index: 100),
                    pageDigest: Digest.sha256(Data("page".utf8)),
                    wrapperOrdinal: 1,
                    frameOffset: 0
                ),
            ]
        )
        return VerifiedPendantHighlight(
            markerKey: event.markerKey,
            timeMilliseconds: timeMilliseconds,
            projection: projection,
            evidence: event
        )
    }
}

@MainActor
private final class FailFirstSaver {
    private var didFail = false

    func save(_ context: ModelContext) throws {
        if !didFail {
            didFail = true
            throw SaveFailure.injected
        }
        try context.save()
    }
}

@MainActor
private func fixtureSync(_ fixture: RegistrationFixture) -> SyncEngine {
    let sync = SyncEngine(api: fixture.api, audioDirectory: fixture.audioDirectory)
    sync.simulateOffline = true
    return sync
}

private struct BackfillFixture {
    let root: URL
    let bundleURL: URL
    let captureID: UUID
    let peripheralID: UUID
    let storageState: StorageState
    let registration: RegistrationFixture
    let receiptStore: PendantImportReceiptStore

    @MainActor
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "pendant-highlight-backfill-\(UUID().uuidString)",
            isDirectory: true
        )
        captureID = UUID()
        peripheralID = UUID()
        bundleURL = root.appendingPathComponent("PendantCaptures", isDirectory: true)
            .appendingPathComponent(
                "\(captureID.uuidString.lowercased()).pendantcapture",
                isDirectory: true
            )
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        storageState = StorageState(
            oldestFlashPage: 100,
            newestFlashPage: 100,
            currentStorageSession: 7,
            freeCapturePages: 99,
            totalCapturePages: 100
        )
        registration = try RegistrationFixture(
            audioDirectory: root.appendingPathComponent("Recordings", isDirectory: true)
        )
        receiptStore = PendantImportReceiptStore(
            container: registration.container,
            applicationSupportDirectory: root
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    @MainActor
    func persistReceipt(
        recordings: [EncodedPendantRecording],
        diagnostics: OpaqueDiagnosticsSummary = .empty
    ) throws {
        let batch = try PendantEncodedImportBatch(
            bundleURL: bundleURL,
            peripheralIdentifier: peripheralID,
            opaqueDiagnostics: diagnostics,
            recordings: recordings,
            captureID: captureID,
            storageState: storageState,
            resolvedPageRange: StoragePageRange(resolving: storageState),
            completionState: .clean
        )
        try receiptStore.upsert(batch: batch, submissionComplete: true)
    }

    @MainActor
    func persistAccepted(recording: EncodedPendantRecording, recordingID: String) throws {
        let context = ModelContext(registration.container)
        context.insert(RecordingEntity(
            id: recordingID,
            title: "Accepted recording",
            createdAt: "2026-08-14T00:00:00Z",
            status: "ready"
        ))
        let source = PendantSourceEntity(sourceKey: recording.sourceKey, recordingID: recordingID)
        source.backendAcceptedAt = Date()
        context.insert(source)
        try context.save()
    }

    @MainActor
    func sync() -> SyncEngine {
        let sync = SyncEngine(
            api: registration.api,
            audioDirectory: registration.audioDirectory
        )
        sync.simulateOffline = true
        return sync
    }
}

private actor BackfillDecoderProbe {
    private(set) var calls = 0
    let result: PendantHighlightBackfillDecodedCapture

    init(result: PendantHighlightBackfillDecodedCapture) {
        self.result = result
    }

    func decode(
        url _: URL,
        receipt _: PendantImportReceiptSnapshot
    ) -> PendantHighlightBackfillDecodedCapture {
        calls += 1
        return result
    }

    func callCount() -> Int {
        calls
    }
}

private actor SuspendedBackfillDecoder {
    let result: PendantHighlightBackfillDecodedCapture
    private var started = false
    private var continuation: CheckedContinuation<Void, Never>?

    init(result: PendantHighlightBackfillDecodedCapture) {
        self.result = result
    }

    func decode(
        url _: URL,
        receipt _: PendantImportReceiptSnapshot
    ) async -> PendantHighlightBackfillDecodedCapture {
        started = true
        await withCheckedContinuation { continuation = $0 }
        return result
    }

    func waitUntilStarted() async {
        while !started {
            await Task.yield()
        }
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }
}

private actor MutableActiveImportStore: PendantActiveImportStoring {
    private var active: PendantActiveImport?

    func set(_ active: PendantActiveImport?) {
        self.active = active
    }

    func load() -> PendantActiveImport? {
        active
    }

    func save(_ active: PendantActiveImport) {
        self.active = active
    }

    func clear() {
        active = nil
    }

    func bundleURL(for _: PendantActiveImport) throws -> URL {
        throw PendantActiveImportError.invalidBundleName
    }
}

private actor NoActiveImportStore: PendantActiveImportStoring {
    func load() -> PendantActiveImport? {
        nil
    }

    func save(_: PendantActiveImport) {}
    func clear() {}
    func bundleURL(for _: PendantActiveImport) throws -> URL {
        throw PendantActiveImportError.invalidBundleName
    }
}

private actor FixedActiveImportStore: PendantActiveImportStoring {
    let active: PendantActiveImport

    init(active: PendantActiveImport) {
        self.active = active
    }

    func load() -> PendantActiveImport? {
        active
    }

    func save(_: PendantActiveImport) {}
    func clear() {}
    func bundleURL(for _: PendantActiveImport) throws -> URL {
        throw PendantActiveImportError.invalidBundleName
    }
}
