@testable import Limitlesser
import PendantCapture
import PendantProtocol
import SwiftData
import XCTest

final class PendantHighlightStoreTests: XCTestCase {
    @MainActor
    func testTaskSixBackfillSchemaMigratesToRecognitionOverlayDefaults() throws {
        let fixture = try MigrationFixture()
        defer { fixture.remove() }
        let captureID = "00000000-0000-0000-0000-000000000001"

        try autoreleasepool {
            let legacySchema = Schema([
                RecordingEntity.self,
                OutboxItemEntity.self,
                PendantSourceEntity.self,
                PendantImportReceiptEntity.self,
                PendantHighlightMarkerEntity.self,
                TaskSixStoreSchema.PendantHighlightBackfillStateEntity.self,
            ])
            let container = try ModelContainer(
                for: legacySchema,
                configurations: [ModelConfiguration(schema: legacySchema, url: fixture.storeURL)]
            )
            let context = ModelContext(container)
            let state = TaskSixStoreSchema.PendantHighlightBackfillStateEntity(
                captureID: captureID
            )
            state.decoderVersion = 6
            state.completedAt = Date(timeIntervalSince1970: 1_786_680_000)
            context.insert(state)
            try context.save()
        }

        let migrated = try StoreSupport.container(storeURL: fixture.storeURL)
        let state = try XCTUnwrap(
            ModelContext(migrated)
                .fetch(FetchDescriptor<PendantHighlightBackfillStateEntity>()).first
        )
        XCTAssertEqual(state.captureID, captureID)
        XCTAssertEqual(state.decoderVersion, 6)
        XCTAssertEqual(state.completedAt, Date(timeIntervalSince1970: 1_786_680_000))
        XCTAssertNil(state.recognitionRaw)
        XCTAssertTrue(state.recognizedSourceKeys.isEmpty)
        XCTAssertTrue(state.recognizedRecordedAtMilliseconds.isEmpty)
        XCTAssertTrue(state.recognizedDurationMilliseconds.isEmpty)
        XCTAssertTrue(state.deletedSourceKeys.isEmpty)
    }

    @MainActor
    func testPreFeatureDiskStoreMigratesAdditivelyWithoutLosingExistingRows() throws {
        let fixture = try MigrationFixture()
        defer { fixture.remove() }
        let captureID = try XCTUnwrap(UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"))
        let peripheralID = try XCTUnwrap(UUID(
            uuidString: "11111111-2222-3333-4444-555555555555"
        ))
        let sourceKey = String(repeating: "d", count: 64)

        try autoreleasepool {
            let legacySchema = Schema([
                RecordingEntity.self,
                OutboxItemEntity.self,
                PendantSourceEntity.self,
                PendantImportReceiptEntity.self,
            ])
            let configuration = ModelConfiguration(schema: legacySchema, url: fixture.storeURL)
            let container = try ModelContainer(
                for: legacySchema,
                configurations: [configuration]
            )
            let context = ModelContext(container)
            context.insert(RecordingEntity(
                id: "existing-recording",
                title: "Before marker migration",
                createdAt: "2026-08-13T09:00:00Z",
                status: "processing"
            ))
            context.insert(OutboxItemEntity(
                kind: "finish",
                recordingID: "existing-recording",
                payload: Data("preserved-payload".utf8)
            ))
            let source = PendantSourceEntity(
                sourceKey: sourceKey,
                recordingID: "existing-recording"
            )
            source.backendAcceptedAt = Date(timeIntervalSince1970: 1_786_608_000)
            context.insert(source)
            let storageState = StorageState(
                oldestFlashPage: 10,
                newestFlashPage: 20,
                currentStorageSession: 3,
                freeCapturePages: 109,
                totalCapturePages: 120
            )
            let receipt = try PendantImportReceiptEntity(
                captureID: captureID,
                bundleRelativePath: "PendantCaptures/existing.pendantcapture",
                peripheralIdentifier: peripheralID,
                storageState: storageState,
                resolvedPageRange: StoragePageRange(resolving: storageState),
                completionState: .clean,
                orderedSourceKeys: [sourceKey],
                now: Date(timeIntervalSince1970: 1_786_608_100)
            )
            receipt.deletedSourceKeys = [sourceKey]
            context.insert(receipt)
            try context.save()
        }

        let migrated = try StoreSupport.container(storeURL: fixture.storeURL)
        let context = ModelContext(migrated)
        let recordings = try context.fetch(FetchDescriptor<RecordingEntity>())
        XCTAssertEqual(recordings.count, 1)
        let recording = try XCTUnwrap(recordings.first)
        XCTAssertEqual(recording.id, "existing-recording")
        XCTAssertEqual(recording.title, "Before marker migration")
        XCTAssertEqual(recording.createdAt, "2026-08-13T09:00:00Z")
        XCTAssertEqual(recording.status, "processing")

        let outboxItems = try context.fetch(FetchDescriptor<OutboxItemEntity>())
        XCTAssertEqual(outboxItems.count, 1)
        let outbox = try XCTUnwrap(outboxItems.first)
        XCTAssertEqual(outbox.kind, "finish")
        XCTAssertEqual(outbox.recordingID, "existing-recording")
        XCTAssertEqual(outbox.payload, Data("preserved-payload".utf8))

        let sources = try context.fetch(FetchDescriptor<PendantSourceEntity>())
        XCTAssertEqual(sources.count, 1)
        let source = try XCTUnwrap(sources.first)
        XCTAssertEqual(source.sourceKey, sourceKey)
        XCTAssertEqual(source.recordingID, "existing-recording")
        XCTAssertEqual(source.backendAcceptedAt, Date(timeIntervalSince1970: 1_786_608_000))

        let receipts = try context.fetch(FetchDescriptor<PendantImportReceiptEntity>())
        XCTAssertEqual(receipts.count, 1)
        let receipt = try XCTUnwrap(receipts.first)
        XCTAssertEqual(receipt.captureID, captureID.uuidString.lowercased())
        XCTAssertEqual(receipt.bundleRelativePath, "PendantCaptures/existing.pendantcapture")
        XCTAssertEqual(receipt.peripheralIdentifier, peripheralID.uuidString)
        XCTAssertEqual(receipt.storageOldestFlashPage, 10)
        XCTAssertEqual(receipt.storageNewestFlashPage, 20)
        XCTAssertEqual(receipt.storageCurrentSession, 3)
        XCTAssertEqual(receipt.storageFreeCapturePages, 109)
        XCTAssertEqual(receipt.storageTotalCapturePages, 120)
        XCTAssertEqual(receipt.rangeFirstPage, 10)
        XCTAssertEqual(receipt.rangeLastPage, 20)
        XCTAssertEqual(receipt.rangeCount, 11)
        XCTAssertEqual(receipt.completionState, CaptureCompletionState.clean.rawValue)
        XCTAssertEqual(receipt.orderedSourceKeys, [sourceKey])
        XCTAssertEqual(receipt.deletedSourceKeys, [sourceKey])
        XCTAssertEqual(receipt.createdAt, Date(timeIntervalSince1970: 1_786_608_100))
        XCTAssertEqual(receipt.updatedAt, Date(timeIntervalSince1970: 1_786_608_100))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantHighlightMarkerEntity>()), 0)
        XCTAssertEqual(
            try context.fetchCount(FetchDescriptor<PendantHighlightBackfillStateEntity>()),
            0
        )
    }

    @MainActor
    func testMarkerAndOutboxSavedTogetherSurviveReopen() throws {
        let fixture = try MigrationFixture()
        defer { fixture.remove() }

        try autoreleasepool {
            let legacySchema = Schema([
                RecordingEntity.self,
                OutboxItemEntity.self,
                PendantSourceEntity.self,
                PendantImportReceiptEntity.self,
            ])
            let configuration = ModelConfiguration(schema: legacySchema, url: fixture.storeURL)
            _ = try ModelContainer(
                for: legacySchema,
                configurations: [configuration]
            )
        }

        try autoreleasepool {
            let container = try StoreSupport.container(storeURL: fixture.storeURL)
            let context = ModelContext(container)
            let marker = PendantHighlightMarkerEntity(
                markerKey: "ph-" + String(repeating: "e", count: 64),
                sourceKey: String(repeating: "f", count: 64),
                recordingID: "recording-marker",
                timeMilliseconds: 12345,
                projectionRaw: PendantHighlightProjection.exactAudioPosition.rawValue
            )
            context.insert(marker)
            context.insert(OutboxItemEntity(
                kind: "highlight_create",
                recordingID: "recording-marker",
                payload: Data(marker.markerKey.utf8)
            ))
            try context.save()
        }

        let reopened = try StoreSupport.container(storeURL: fixture.storeURL)
        let context = ModelContext(reopened)
        let marker = try XCTUnwrap(
            context.fetch(FetchDescriptor<PendantHighlightMarkerEntity>()).first
        )
        XCTAssertEqual(marker.timeMilliseconds, 12345)
        XCTAssertEqual(marker.projectionRaw, "exact_audio_position")
        XCTAssertEqual(marker.stateRaw, PendantHighlightMarkerState.pendingCreate.rawValue)
        XCTAssertEqual(marker.moveStepRaw, PendantHighlightMoveStep.notStarted.rawValue)
        XCTAssertNil(marker.serverHighlightID)
        XCTAssertNil(marker.moveOldRecordingID)
        XCTAssertNil(marker.moveTargetRecordingID)
        XCTAssertNil(marker.moveOldTimeMilliseconds)
        XCTAssertNil(marker.moveTargetTimeMilliseconds)
        let outbox = try XCTUnwrap(context.fetch(FetchDescriptor<OutboxItemEntity>()).first)
        XCTAssertEqual(outbox.kind, "highlight_create")
        XCTAssertEqual(outbox.payload, Data(marker.markerKey.utf8))
    }

    func testStableMarkerRawValuesAndBackfillDefaults() {
        XCTAssertEqual(PendantHighlightMarkerState.pendingCreate.rawValue, "pending_create")
        XCTAssertEqual(PendantHighlightMarkerState.submitted.rawValue, "submitted")
        XCTAssertEqual(PendantHighlightMarkerState.moving.rawValue, "moving")
        XCTAssertEqual(PendantHighlightMarkerState.pendingDelete.rawValue, "pending_delete")
        XCTAssertEqual(PendantHighlightMarkerState.deletedByUser.rawValue, "deleted_by_user")
        XCTAssertEqual(PendantHighlightMarkerState.conflicted.rawValue, "conflicted")
        XCTAssertEqual(
            PendantHighlightProjection.exactAudioPosition.rawValue,
            "exact_audio_position"
        )
        XCTAssertEqual(
            PendantHighlightProjection.compressedSilenceSeam.rawValue,
            "compressed_silence_seam"
        )
        XCTAssertEqual(PendantHighlightProjection.leadingSeam.rawValue, "leading_seam")
        XCTAssertEqual(PendantHighlightProjection.trailingSeam.rawValue, "trailing_seam")
        XCTAssertEqual(PendantHighlightMoveStep.notStarted.rawValue, "not_started")
        XCTAssertEqual(PendantHighlightMoveStep.oldDeleted.rawValue, "old_deleted")
        XCTAssertEqual(PendantHighlightMoveStep.targetCreated.rawValue, "target_created")

        let state = PendantHighlightBackfillStateEntity(captureID: "normalized-capture-id")
        XCTAssertEqual(state.captureID, "normalized-capture-id")
        XCTAssertEqual(state.decoderVersion, 0)
        XCTAssertNil(state.completedAt)
        XCTAssertNil(state.lastTechnicalError)
    }
}

private enum TaskSixStoreSchema {
    @Model
    final class PendantHighlightBackfillStateEntity {
        @Attribute(.unique) var captureID: String = ""
        var decoderVersion: Int = 0
        var completedAt: Date?
        var lastTechnicalError: String?
        var updatedAt: Date = Date()

        init(captureID: String) {
            self.captureID = captureID
        }
    }
}

private struct MigrationFixture {
    let directory: URL
    let storeURL: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "pendant-highlight-migration-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        storeURL = directory.appendingPathComponent("Limitlesser.store")
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}
