@testable import Limitlesser
import PendantCapture
import PendantProtocol
import SwiftData
import XCTest

@MainActor
final class PendantHighlightSyncTests: XCTestCase {
    private struct RetargetCheckpoint {
        let step: PendantHighlightMoveStep
        let priorTargetID: String
        let expectedDeleteID: String
    }

    override func tearDown() {
        HighlightSyncURLProtocol.handler = nil
        super.tearDown()
    }

    func testCreateResponseStoresServerIDAndRemovesOutboxTogether() async throws {
        let fixture = try makeFixture()
        let recorder = HighlightSyncRequestRecorder { request, _ in
            guard request.method == "POST",
                  request.path == "/v1/recordings/recording-a/highlights"
            else { return (503, Data()) }
            return (200, Self.highlightResponse(
                id: "server-highlight-a",
                timeMilliseconds: 12345,
                clientID: Self.markerKey
            ))
        }
        let sync = await makeSync(container: fixture.container, recorder: recorder)
        defer { sync.stop() }
        await sync.flushOutbox()

        let context = ModelContext(fixture.container)
        let marker = try XCTUnwrap(fetchMarker(in: context))
        XCTAssertEqual(marker.stateRaw, PendantHighlightMarkerState.submitted.rawValue)
        XCTAssertEqual(marker.serverHighlightID, "server-highlight-a")
        XCTAssertNil(marker.lastTechnicalError)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
    }

    func testRetryAfterLostCreateResponseReusesMarkerIDAndCanonicalTime() async throws {
        let fixture = try makeFixture(timeMilliseconds: 12345)
        let recorder = HighlightSyncRequestRecorder { request, requestNumber in
            guard request.method == "POST" else { return (503, Data()) }
            if requestNumber == 1 {
                return (503, Data(#"{"detail":"response lost"}"#.utf8))
            }
            return (200, Self.highlightResponse(
                id: "server-highlight-a",
                timeMilliseconds: 12345,
                clientID: Self.markerKey
            ))
        }
        let sync = await makeSync(container: fixture.container, recorder: recorder)
        defer { sync.stop() }
        await sync.flushOutbox()
        var context = ModelContext(fixture.container)
        XCTAssertEqual(try XCTUnwrap(fetchOutbox(in: context)).attempts, 1)
        XCTAssertEqual(fetchMarker(in: context)?.stateRaw, "pending_create")

        await sync.flushOutbox()

        let requests = recorder.requests
        XCTAssertEqual(requests.count, 2)
        for request in requests {
            let body = try XCTUnwrap(request.jsonBody)
            XCTAssertEqual(body["client_highlight_id"] as? String, Self.markerKey)
            XCTAssertEqual(
                try XCTUnwrap(body["t"] as? Double),
                12.345,
                accuracy: 0.000_001
            )
        }
        context = ModelContext(fixture.container)
        XCTAssertEqual(fetchMarker(in: context)?.stateRaw, "submitted")
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
    }

    func testRetryableMarkerFailureDoesNotChangeRecordingUploadStateOrBlockFinish() async throws {
        let fixture = try makeFixture(recordingStatus: "awaiting_upload")
        let seed = ModelContext(fixture.container)
        seed.insert(OutboxItemEntity(kind: "finish", recordingID: "recording-a"))
        try seed.save()
        let recorder = HighlightSyncRequestRecorder { request, _ in
            if request.method == "POST", request.path == "/v1/recordings/recording-a/finish" {
                return (200, Data(#"{"id":"recording-a","status":"processing"}"#.utf8))
            }
            return (503, Data(#"{"detail":"marker temporarily unavailable"}"#.utf8))
        }
        let sync = await makeSync(container: fixture.container, recorder: recorder)
        defer { sync.stop() }
        var reconciliationWakeCount = 0
        sync.pendantGroupingReconciliationHandler = { reconciliationWakeCount += 1 }

        await sync.flushOutbox()

        let context = ModelContext(fixture.container)
        let recording = try XCTUnwrap(fetchRecording(in: context))
        XCTAssertEqual(recording.status, "processing")
        XCTAssertEqual(recording.lastUploadStage, "finish")
        XCTAssertNil(recording.lastUploadError)
        XCTAssertNil(recording.lastUploadHTTPStatus)
        let marker = try XCTUnwrap(fetchMarker(in: context))
        XCTAssertEqual(marker.stateRaw, "pending_create")
        XCTAssertTrue(marker.lastTechnicalError?.contains("503") == true)
        XCTAssertEqual(try XCTUnwrap(fetchOutbox(in: context, kind: "highlight_create")).attempts, 1)
        XCTAssertTrue(recorder.requests.contains {
            $0.path == "/v1/recordings/recording-a/finish"
        })
        XCTAssertEqual(reconciliationWakeCount, 1)
    }

    func testConflictMarksOnlyMarkerConflicted() async throws {
        let fixture = try makeFixture(recordingStatus: "ready")
        let recorder = HighlightSyncRequestRecorder { _, _ in
            (409, Data(#"{"detail":"stale marker state"}"#.utf8))
        }
        let sync = await makeSync(container: fixture.container, recorder: recorder)
        defer { sync.stop() }
        var reconciliationWakeCount = 0
        sync.pendantGroupingReconciliationHandler = { reconciliationWakeCount += 1 }

        await sync.flushOutbox()

        let context = ModelContext(fixture.container)
        let marker = try XCTUnwrap(fetchMarker(in: context))
        XCTAssertEqual(marker.stateRaw, PendantHighlightMarkerState.conflicted.rawValue)
        XCTAssertTrue(marker.lastTechnicalError?.contains("409") == true)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        let recording = try XCTUnwrap(fetchRecording(in: context))
        XCTAssertEqual(recording.status, "ready")
        XCTAssertNil(recording.lastUploadStage)
        XCTAssertNil(recording.lastUploadError)
        XCTAssertNil(recording.lastUploadHTTPStatus)
        XCTAssertEqual(reconciliationWakeCount, 1)
    }

    func testRecordingIDRemapUpdatesMarkerOwnershipAndWorkBeforeCreate() async throws {
        let container = try StoreSupport.container(inMemory: true)
        let context = ModelContext(container)
        let recording = RecordingEntity(
            id: "local-recording",
            title: "Local recording",
            createdAt: "2026-08-13T10:00:00Z",
            status: "awaiting_upload",
            liveEngine: "none",
            isLocalOnly: true
        )
        context.insert(recording)
        context.insert(OutboxItemEntity(kind: "create", recordingID: recording.id))
        let marker = makeMarker(recordingID: recording.id)
        context.insert(marker)
        context.insert(markerOutbox(kind: "highlight_create", recordingID: recording.id))
        try context.save()
        let recorder = HighlightSyncRequestRecorder { request, _ in
            if request.path == "/v1/recordings" {
                return (200, Data(
                    #"{"id":"server-recording","title":"Local recording","created_at":"2026-08-13T10:00:00Z","status":"recording"}"#
                        .utf8
                ))
            }
            if request.path == "/v1/recordings/server-recording/highlights" {
                return (200, Self.highlightResponse(
                    id: "server-highlight-a",
                    timeMilliseconds: 12345,
                    clientID: Self.markerKey
                ))
            }
            return (503, Data())
        }
        let sync = await makeSync(container: container, recorder: recorder)
        defer { sync.stop() }

        await sync.flushOutbox()

        let reopened = ModelContext(container)
        XCTAssertEqual(fetchRecording(in: reopened)?.id, "server-recording")
        let remappedMarker = try XCTUnwrap(fetchMarker(in: reopened))
        XCTAssertEqual(remappedMarker.recordingID, "server-recording")
        XCTAssertEqual(remappedMarker.stateRaw, "submitted")
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        XCTAssertTrue(recorder.requests.contains {
            $0.path == "/v1/recordings/server-recording/highlights"
        })
    }

    func testRecordingIDRemapUpdatesBothMoveJournalIDsAndMarkerWork() async throws {
        let container = try StoreSupport.container(inMemory: true)
        let context = ModelContext(container)
        context.insert(RecordingEntity(
            id: "local-recording",
            title: "Local recording",
            createdAt: "2026-08-13T10:00:00Z",
            status: "awaiting_upload",
            liveEngine: "none",
            isLocalOnly: true
        ))
        context.insert(OutboxItemEntity(kind: "create", recordingID: "local-recording"))
        let marker = makeMarker(recordingID: "local-recording", timeMilliseconds: 1000)
        marker.stateRaw = PendantHighlightMarkerState.moving.rawValue
        marker.serverHighlightID = "server-highlight-old"
        marker.moveOldRecordingID = "local-recording"
        marker.moveTargetRecordingID = "local-recording"
        marker.moveOldTimeMilliseconds = 1000
        marker.moveTargetTimeMilliseconds = 1500
        context.insert(marker)
        context.insert(markerOutbox(kind: "highlight_update", recordingID: "local-recording"))
        try context.save()
        let recorder = HighlightSyncRequestRecorder { request, _ in
            if request.path == "/v1/recordings" {
                return (200, Data(
                    #"{"id":"server-recording","title":"Local recording","created_at":"2026-08-13T10:00:00Z","status":"recording"}"#
                        .utf8
                ))
            }
            return (503, Data(#"{"detail":"keep move queued"}"#.utf8))
        }
        let sync = await makeSync(container: container, recorder: recorder)
        defer { sync.stop() }

        await sync.flushOutbox()

        let reopened = ModelContext(container)
        let remappedMarker = try XCTUnwrap(fetchMarker(in: reopened))
        XCTAssertEqual(remappedMarker.recordingID, "server-recording")
        XCTAssertEqual(remappedMarker.moveOldRecordingID, "server-recording")
        XCTAssertEqual(remappedMarker.moveTargetRecordingID, "server-recording")
        let work = try XCTUnwrap(fetchOutbox(in: reopened, kind: "highlight_update"))
        XCTAssertEqual(work.recordingID, "server-recording")
        XCTAssertEqual(work.payload, Data(Self.markerKey.utf8))
    }

    func testDeletingPendingCreatePersistsTombstoneAndPreventsNetworkCreate() async throws {
        let fixture = try makeFixture()
        let recorder = HighlightSyncRequestRecorder { _, _ in (500, Data()) }
        let sync = await makeSync(container: fixture.container, recorder: recorder)
        defer { sync.stop() }

        try await sync.deleteHighlight(
            recordingID: "recording-a",
            highlight: HighlightDTO(id: "server-placeholder", t: 12.345, clientHighlightID: Self.markerKey)
        )

        let context = ModelContext(fixture.container)
        let marker = try XCTUnwrap(fetchMarker(in: context))
        XCTAssertEqual(marker.stateRaw, PendantHighlightMarkerState.deletedByUser.rawValue)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        XCTAssertEqual(recorder.requests, [])
    }

    func testDeleteDuringInFlightCreateWinsAndConvergesByClientID() async throws {
        let fixture = try makeFixture()
        let recorder = HighlightSyncRequestRecorder(
            holdFirstHighlightCreate: true,
            responder: { request, _ in
                if request.method == "DELETE" {
                    return (200, Data(#"{"deleted":true}"#.utf8))
                }
                return (200, Self.highlightResponse(
                    id: "server-highlight-after-race",
                    timeMilliseconds: 12345,
                    clientID: Self.markerKey
                ))
            }
        )
        let sync = await makeSync(container: fixture.container, recorder: recorder)
        defer { sync.stop() }
        let flush = Task { await sync.flushOutbox() }
        await fulfillment(of: [recorder.createStarted], timeout: 2)

        try await sync.deleteHighlight(
            recordingID: "recording-a",
            highlight: HighlightDTO(
                id: "server-highlight-after-race",
                t: 12.345,
                clientHighlightID: Self.markerKey
            )
        )
        recorder.releaseHeldCreate()
        await flush.value

        let context = ModelContext(fixture.container)
        let marker = try XCTUnwrap(fetchMarker(in: context))
        XCTAssertEqual(marker.stateRaw, PendantHighlightMarkerState.deletedByUser.rawValue)
        XCTAssertEqual(marker.serverHighlightID, "server-highlight-after-race")
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        XCTAssertEqual(recorder.requests.map { "\($0.method) \($0.path)" }, [
            "POST /v1/recordings/recording-a/highlights",
            "DELETE /v1/recordings/recording-a/highlights/\(Self.markerKey)",
        ])
    }

    func testDeleteAfterLostInFlightCreateResponseResumesWithClientDelete() async throws {
        let fixture = try makeFixture()
        let recorder = HighlightSyncRequestRecorder(
            holdFirstHighlightCreate: true,
            responder: { request, _ in
                if request.method == "DELETE" {
                    return (200, Data(#"{"deleted":true}"#.utf8))
                }
                return (503, Data(#"{"detail":"response lost"}"#.utf8))
            }
        )
        var sync = await makeSync(container: fixture.container, recorder: recorder)
        let flush = Task { await sync.flushOutbox() }
        await fulfillment(of: [recorder.operationStarted], timeout: 2)

        var context = ModelContext(fixture.container)
        XCTAssertEqual(
            try XCTUnwrap(fetchOutbox(in: context, kind: "highlight_create")).attempts,
            1,
            "the request start must be durable before the network suspension"
        )
        try await sync.deleteHighlight(
            recordingID: "recording-a",
            highlight: HighlightDTO(
                id: "server-highlight-unknown",
                t: 12.345,
                clientHighlightID: Self.markerKey
            )
        )
        recorder.releaseHeldOperation()
        await flush.value
        sync.stop()

        context = ModelContext(fixture.container)
        XCTAssertEqual(fetchMarker(in: context)?.stateRaw, "pending_delete")
        XCTAssertEqual(fetchOutbox(in: context)?.attempts, 1)

        sync = await makeSync(container: fixture.container, recorder: recorder)
        defer { sync.stop() }
        await sync.flushOutbox()

        context = ModelContext(fixture.container)
        XCTAssertEqual(fetchMarker(in: context)?.stateRaw, "deleted_by_user")
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        XCTAssertEqual(recorder.requests.map { "\($0.method) \($0.path)" }, [
            "POST /v1/recordings/recording-a/highlights",
            "DELETE /v1/recordings/recording-a/highlights/\(Self.markerKey)",
        ])
    }

    func testDeleteDuringInFlightUpdateWinsAfterResponse() async throws {
        let fixture = try makeFixture(
            state: .moving,
            timeMilliseconds: 1000,
            outboxKind: "highlight_update"
        )
        let seed = ModelContext(fixture.container)
        let marker = try XCTUnwrap(fetchMarker(in: seed))
        marker.serverHighlightID = "server-highlight-old"
        marker.moveOldRecordingID = "recording-a"
        marker.moveTargetRecordingID = "recording-a"
        marker.moveOldTimeMilliseconds = 1000
        marker.moveTargetTimeMilliseconds = 1500
        try seed.save()
        let recorder = HighlightSyncRequestRecorder(
            holdFirstHighlightUpdate: true,
            responder: { request, _ in
                if request.method == "DELETE" {
                    return (200, Data(#"{"deleted":true}"#.utf8))
                }
                return (200, Self.highlightResponse(
                    id: "server-highlight-old",
                    timeMilliseconds: 1500,
                    clientID: Self.markerKey
                ))
            }
        )
        let sync = await makeSync(container: fixture.container, recorder: recorder)
        defer { sync.stop() }
        let flush = Task { await sync.flushOutbox() }
        await fulfillment(of: [recorder.operationStarted], timeout: 2)

        try await sync.deleteHighlight(
            recordingID: "recording-a",
            highlight: HighlightDTO(
                id: "server-highlight-old",
                t: 1,
                clientHighlightID: Self.markerKey
            )
        )
        recorder.releaseHeldOperation()
        await flush.value

        let context = ModelContext(fixture.container)
        let deleted = try XCTUnwrap(fetchMarker(in: context))
        XCTAssertEqual(deleted.stateRaw, "deleted_by_user")
        XCTAssertEqual(deleted.timeMilliseconds, 1500)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        XCTAssertEqual(recorder.requests.map { "\($0.method) \($0.path)" }, [
            "PUT /v1/recordings/recording-a/highlights/\(Self.markerKey)",
            "DELETE /v1/recordings/recording-a/highlights/\(Self.markerKey)",
        ])
    }

    func testDeleteDuringInFlightMoveTargetCreateWinsAfterResponse() async throws {
        let fixture = try makeFixture(
            state: .moving,
            timeMilliseconds: 1000,
            outboxKind: "highlight_move"
        )
        let seed = ModelContext(fixture.container)
        seed.insert(RecordingEntity(
            id: "recording-b",
            title: "Target",
            createdAt: "2026-08-13T10:00:01Z",
            status: "ready"
        ))
        let marker = try XCTUnwrap(fetchMarker(in: seed))
        marker.moveOldRecordingID = "recording-a"
        marker.moveTargetRecordingID = "recording-b"
        marker.moveOldTimeMilliseconds = 1000
        marker.moveTargetTimeMilliseconds = 2500
        marker.moveStepRaw = PendantHighlightMoveStep.oldDeleted.rawValue
        marker.serverHighlightID = nil
        try seed.save()
        let recorder = HighlightSyncRequestRecorder(
            holdFirstHighlightCreate: true,
            responder: { request, _ in
                if request.method == "DELETE" {
                    return (200, Data(#"{"deleted":true}"#.utf8))
                }
                return (200, Self.highlightResponse(
                    id: "server-highlight-target",
                    timeMilliseconds: 2500,
                    clientID: Self.markerKey
                ))
            }
        )
        let sync = await makeSync(container: fixture.container, recorder: recorder)
        defer { sync.stop() }
        let flush = Task { await sync.flushOutbox() }
        await fulfillment(of: [recorder.operationStarted], timeout: 2)

        try await sync.deleteHighlight(
            recordingID: "recording-a",
            highlight: HighlightDTO(
                id: "server-highlight-old",
                t: 1,
                clientHighlightID: Self.markerKey
            )
        )
        recorder.releaseHeldOperation()
        await flush.value

        let context = ModelContext(fixture.container)
        let deleted = try XCTUnwrap(fetchMarker(in: context))
        XCTAssertEqual(deleted.stateRaw, "deleted_by_user")
        XCTAssertEqual(deleted.recordingID, "recording-b")
        XCTAssertEqual(deleted.timeMilliseconds, 2500)
        XCTAssertEqual(deleted.serverHighlightID, "server-highlight-target")
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        XCTAssertEqual(recorder.requests.map { "\($0.method) \($0.path)" }, [
            "POST /v1/recordings/recording-b/highlights",
            "DELETE /v1/recordings/recording-b/highlights/\(Self.markerKey)",
        ])
    }

    func testTombstoneAfterLostMoveTargetResponseDeletesTargetOnRelaunch() async throws {
        let fixture = try makeFixture(
            state: .pendingDelete,
            timeMilliseconds: 1000,
            outboxKind: "highlight_delete"
        )
        let seed = ModelContext(fixture.container)
        seed.insert(RecordingEntity(
            id: "recording-b",
            title: "Target",
            createdAt: "2026-08-13T10:00:01Z",
            status: "ready"
        ))
        let marker = try XCTUnwrap(fetchMarker(in: seed))
        marker.serverHighlightID = nil
        marker.moveOldRecordingID = "recording-a"
        marker.moveTargetRecordingID = "recording-b"
        marker.moveOldTimeMilliseconds = 1000
        marker.moveTargetTimeMilliseconds = 2500
        marker.moveStepRaw = PendantHighlightMoveStep.oldDeleted.rawValue
        let work = try XCTUnwrap(fetchOutbox(in: seed))
        work.attempts = 1
        try seed.save()
        let recorder = HighlightSyncRequestRecorder { request, _ in
            request.method == "DELETE"
                ? (200, Data(#"{"deleted":true}"#.utf8))
                : (503, Data())
        }
        let sync = await makeSync(container: fixture.container, recorder: recorder)
        defer { sync.stop() }

        await sync.flushOutbox()

        let context = ModelContext(fixture.container)
        XCTAssertEqual(fetchMarker(in: context)?.stateRaw, "deleted_by_user")
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        XCTAssertEqual(recorder.requests.map { "\($0.method) \($0.path)" }, [
            "DELETE /v1/recordings/recording-b/highlights/\(Self.markerKey)",
        ])
    }

    func testRecordingDeletionWaitsForInFlightMoveAndDeletesCreatedTargetBeforeErasingState()
        async throws {
        let fixture = try makeFixture(
            state: .moving,
            timeMilliseconds: 1000,
            outboxKind: "highlight_move"
        )
        let seed = ModelContext(fixture.container)
        seed.insert(RecordingEntity(
            id: "recording-b",
            title: "Target",
            createdAt: "2026-08-13T10:00:01Z",
            status: "ready"
        ))
        let marker = try XCTUnwrap(fetchMarker(in: seed))
        marker.moveOldRecordingID = "recording-a"
        marker.moveTargetRecordingID = "recording-b"
        marker.moveOldTimeMilliseconds = 1000
        marker.moveTargetTimeMilliseconds = 2500
        marker.moveStepRaw = PendantHighlightMoveStep.oldDeleted.rawValue
        marker.serverHighlightID = nil
        try seed.save()
        let recorder = HighlightSyncRequestRecorder(
            holdFirstHighlightCreate: true,
            responder: { request, _ in
                if request.method == "DELETE", request.path == "/v1/recordings/recording-a" {
                    return (200, Data(#"{"deleted":true}"#.utf8))
                }
                if request.method == "DELETE", request.path.contains("/highlights/") {
                    return (200, Data(#"{"deleted":true}"#.utf8))
                }
                return (200, Self.highlightResponse(
                    id: "server-highlight-target",
                    timeMilliseconds: 2500,
                    clientID: Self.markerKey
                ))
            }
        )
        let sync = await makeSync(container: fixture.container, recorder: recorder)
        defer { sync.stop() }
        let flush = Task { await sync.flushOutbox() }
        await fulfillment(of: [recorder.operationStarted], timeout: 2)
        let deletionFinished = HighlightSyncCompletionProbe()
        let deletion = Task {
            defer { deletionFinished.markCompleted() }
            try await sync.deleteRecording(id: "recording-a")
        }
        await fulfillment(of: [recorder.recordingDeleteStarted], timeout: 2)

        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(deletionFinished.isCompleted)
        XCTAssertEqual(
            try ModelContext(fixture.container).fetchCount(
                FetchDescriptor<PendantHighlightMarkerEntity>()
            ),
            1,
            "convergence state must survive until the held target create is resolved"
        )
        recorder.releaseHeldOperation()
        try await deletion.value
        await flush.value

        let context = ModelContext(fixture.container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>(
            predicate: #Predicate { $0.id == "recording-a" }
        )), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantHighlightMarkerEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        XCTAssertEqual(recorder.requests.map { "\($0.method) \($0.path)" }, [
            "POST /v1/recordings/recording-b/highlights",
            "DELETE /v1/recordings/recording-a",
            "DELETE /v1/recordings/recording-b/highlights/\(Self.markerKey)",
        ])
    }

    func testUserTombstoneWinsWhenInFlightMoveAndRecordingDeletionFailureOverlap()
        async throws {
        let fixture = try makeFixture(
            state: .moving,
            timeMilliseconds: 1000,
            outboxKind: "highlight_move"
        )
        let seed = ModelContext(fixture.container)
        seed.insert(RecordingEntity(
            id: "recording-b",
            title: "Target",
            createdAt: "2026-08-13T10:00:01Z",
            status: "ready"
        ))
        let marker = try XCTUnwrap(fetchMarker(in: seed))
        marker.moveOldRecordingID = "recording-a"
        marker.moveTargetRecordingID = "recording-b"
        marker.moveOldTimeMilliseconds = 1000
        marker.moveTargetTimeMilliseconds = 2500
        marker.moveStepRaw = PendantHighlightMoveStep.oldDeleted.rawValue
        marker.serverHighlightID = nil
        try seed.save()
        let recorder = HighlightSyncRequestRecorder(
            holdFirstHighlightCreate: true,
            responder: { request, _ in
                if request.method == "DELETE", request.path == "/v1/recordings/recording-a" {
                    return (503, Data(#"{"detail":"recording delete unavailable"}"#.utf8))
                }
                if request.method == "DELETE", request.path.contains("/highlights/") {
                    return (200, Data(#"{"deleted":true}"#.utf8))
                }
                return (200, Self.highlightResponse(
                    id: "server-highlight-target",
                    timeMilliseconds: 2500,
                    clientID: Self.markerKey
                ))
            }
        )
        let sync = await makeSync(container: fixture.container, recorder: recorder)
        defer { sync.stop() }
        let flush = Task { await sync.flushOutbox() }
        await fulfillment(of: [recorder.operationStarted], timeout: 2)
        let deletion = Task { try await sync.deleteRecording(id: "recording-a") }
        await fulfillment(of: [recorder.recordingDeleteStarted], timeout: 2)

        try await sync.deleteHighlight(
            recordingID: "recording-a",
            highlight: HighlightDTO(
                id: "server-highlight-old",
                t: 1,
                clientHighlightID: Self.markerKey
            )
        )
        recorder.releaseHeldOperation()
        do {
            try await deletion.value
            XCTFail("recording deletion must surface the server failure")
        } catch {
            XCTAssertEqual((error as? APIError)?.httpStatus, 503)
        }
        await flush.value
        await sync.flushOutbox()

        let reopened = ModelContext(fixture.container)
        XCTAssertNotNil(fetchRecording(in: reopened))
        XCTAssertEqual(fetchMarker(in: reopened)?.stateRaw, "deleted_by_user")
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        XCTAssertEqual(recorder.requests.map { "\($0.method) \($0.path)" }, [
            "POST /v1/recordings/recording-b/highlights",
            "DELETE /v1/recordings/recording-a",
            "DELETE /v1/recordings/recording-b/highlights/\(Self.markerKey)",
        ])
    }

    func testFailedRemoteRecordingDeletionRestoresMarkerAndWorkExactly() async throws {
        let fixture = try makeFixture(
            state: .moving,
            timeMilliseconds: 1000,
            outboxKind: "highlight_move"
        )
        let seed = ModelContext(fixture.container)
        let marker = try XCTUnwrap(fetchMarker(in: seed))
        marker.serverHighlightID = "server-highlight-old"
        marker.lastTechnicalError = "preserve this error"
        marker.updatedAt = Date(timeIntervalSince1970: 1234)
        marker.moveOldRecordingID = "recording-a"
        marker.moveTargetRecordingID = "recording-b"
        marker.moveOldTimeMilliseconds = 1000
        marker.moveTargetTimeMilliseconds = 2500
        marker.moveStepRaw = PendantHighlightMoveStep.oldDeleted.rawValue
        let work = try XCTUnwrap(fetchOutbox(in: seed))
        work.id = "marker-work-before-delete"
        work.recordingID = "recording-b"
        work.payload = Data(Self.markerKey.utf8)
        work.createdAt = Date(timeIntervalSince1970: 5678)
        work.attempts = 3
        try seed.save()
        let recorder = HighlightSyncRequestRecorder { request, _ in
            request.path == "/v1/recordings/recording-a"
                ? (503, Data(#"{"detail":"recording delete unavailable"}"#.utf8))
                : (500, Data())
        }
        let sync = await makeSync(container: fixture.container, recorder: recorder)
        defer { sync.stop() }

        do {
            try await sync.deleteRecording(id: "recording-a")
            XCTFail("recording deletion must surface the server failure")
        } catch {
            XCTAssertEqual((error as? APIError)?.httpStatus, 503)
        }

        let context = ModelContext(fixture.container)
        let restoredMarker = try XCTUnwrap(fetchMarker(in: context))
        XCTAssertEqual(restoredMarker.recordingID, "recording-a")
        XCTAssertEqual(restoredMarker.timeMilliseconds, 1000)
        XCTAssertEqual(restoredMarker.stateRaw, "moving")
        XCTAssertEqual(restoredMarker.serverHighlightID, "server-highlight-old")
        XCTAssertEqual(restoredMarker.lastTechnicalError, "preserve this error")
        XCTAssertEqual(restoredMarker.updatedAt, Date(timeIntervalSince1970: 1234))
        XCTAssertEqual(restoredMarker.moveOldRecordingID, "recording-a")
        XCTAssertEqual(restoredMarker.moveTargetRecordingID, "recording-b")
        XCTAssertEqual(restoredMarker.moveOldTimeMilliseconds, 1000)
        XCTAssertEqual(restoredMarker.moveTargetTimeMilliseconds, 2500)
        XCTAssertEqual(restoredMarker.moveStepRaw, "old_deleted")
        let restoredWork = try XCTUnwrap(fetchOutbox(in: context))
        XCTAssertEqual(restoredWork.id, "marker-work-before-delete")
        XCTAssertEqual(restoredWork.kind, "highlight_move")
        XCTAssertEqual(restoredWork.recordingID, "recording-b")
        XCTAssertEqual(restoredWork.payload, Data(Self.markerKey.utf8))
        XCTAssertEqual(restoredWork.createdAt, Date(timeIntervalSince1970: 5678))
        XCTAssertEqual(restoredWork.attempts, 3)
    }

    func testImportedHighlightDeleteTreats404AsIdempotentSuccess() async throws {
        let container = try StoreSupport.container(inMemory: true)
        let context = ModelContext(container)
        context.insert(RecordingEntity(
            id: "recording-a",
            title: "Recording A",
            createdAt: "2026-08-13T10:00:00Z",
            status: "ready"
        ))
        let marker = makeMarker(recordingID: "recording-a")
        marker.stateRaw = PendantHighlightMarkerState.submitted.rawValue
        marker.serverHighlightID = "server-highlight-a"
        context.insert(marker)
        try context.save()
        let recorder = HighlightSyncRequestRecorder { request, _ in
            request.method == "DELETE"
                ? (404, Data(#"{"detail":"already absent"}"#.utf8))
                : (500, Data())
        }
        let sync = await makeSync(container: container, recorder: recorder)
        defer { sync.stop() }

        try await sync.deleteHighlight(
            recordingID: "recording-a",
            highlight: HighlightDTO(
                id: "server-highlight-a",
                t: 12.345,
                clientHighlightID: Self.markerKey
            )
        )

        let reopened = ModelContext(container)
        XCTAssertEqual(fetchMarker(in: reopened)?.stateRaw, "deleted_by_user")
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
    }

    func testStaleRefreshPreservesHeldCrossMoveMarkerAndWorkExactlyWithoutDelete()
        async throws {
        let fixture = try makeFixture(
            state: .moving,
            timeMilliseconds: 1000,
            outboxKind: "highlight_move"
        )
        let seed = ModelContext(fixture.container)
        seed.insert(RecordingEntity(
            id: "recording-b",
            title: "Target",
            createdAt: "2026-08-13T10:00:01Z",
            status: "ready"
        ))
        let marker = try XCTUnwrap(fetchMarker(in: seed))
        marker.projectionRaw = PendantHighlightProjection.leadingSeam.rawValue
        marker.lastTechnicalError = "preserve stale refresh marker error"
        marker.updatedAt = Date(timeIntervalSince1970: 3333)
        marker.moveOldRecordingID = "recording-a"
        marker.moveTargetRecordingID = "recording-b"
        marker.moveOldTimeMilliseconds = 1000
        marker.moveTargetTimeMilliseconds = 2500
        marker.moveStepRaw = PendantHighlightMoveStep.oldDeleted.rawValue
        marker.serverHighlightID = nil
        let work = try XCTUnwrap(fetchOutbox(in: seed))
        work.id = "stale-refresh-marker-work"
        work.recordingID = "recording-b"
        work.createdAt = Date(timeIntervalSince1970: 4444)
        work.attempts = 4
        try seed.save()
        let recorder = HighlightSyncRequestRecorder(
            holdFirstHighlightCreate: true,
            responder: { request, _ in
                if request.method == "GET", request.path == "/v1/recordings" {
                    return (200, Data(
                        #"{"recordings":[{"id":"recording-b","title":"Target","created_at":"2026-08-13T10:00:01Z","status":"ready"}]}"#
                            .utf8
                    ))
                }
                return (200, Self.highlightResponse(
                    id: "server-highlight-target",
                    timeMilliseconds: 2500,
                    clientID: Self.markerKey
                ))
            }
        )
        let sync = await makeSync(container: fixture.container, recorder: recorder)
        defer { sync.stop() }
        let flush = Task { await sync.flushOutbox() }
        await fulfillment(of: [recorder.operationStarted], timeout: 2)
        XCTAssertEqual(fetchOutbox(in: ModelContext(fixture.container))?.attempts, 5)
        let refresh = Task { await sync.refreshLibrary() }
        await fulfillment(of: [recorder.recordingsListStarted], timeout: 2)
        try await waitUntil {
            try ModelContext(fixture.container).fetchCount(FetchDescriptor<RecordingEntity>(
                predicate: #Predicate { $0.id == "recording-a" }
            )) == 0
        }

        recorder.releaseHeldOperation()
        await refresh.value
        await flush.value
        await sync.flushOutbox()

        let reopened = ModelContext(fixture.container)
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<RecordingEntity>(
            predicate: #Predicate { $0.id == "recording-a" }
        )), 0, "ordinary stale recording cleanup must still complete")
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<RecordingEntity>(
            predicate: #Predicate { $0.id == "recording-b" }
        )), 1)
        let preservedMarker = try XCTUnwrap(fetchMarker(in: reopened))
        XCTAssertEqual(preservedMarker.recordingID, "recording-a")
        XCTAssertEqual(preservedMarker.timeMilliseconds, 1000)
        XCTAssertEqual(preservedMarker.projectionRaw, "leading_seam")
        XCTAssertEqual(preservedMarker.stateRaw, "moving")
        XCTAssertNil(preservedMarker.serverHighlightID)
        XCTAssertEqual(
            preservedMarker.lastTechnicalError,
            "preserve stale refresh marker error"
        )
        XCTAssertEqual(preservedMarker.updatedAt, Date(timeIntervalSince1970: 3333))
        XCTAssertEqual(preservedMarker.moveOldRecordingID, "recording-a")
        XCTAssertEqual(preservedMarker.moveTargetRecordingID, "recording-b")
        XCTAssertEqual(preservedMarker.moveOldTimeMilliseconds, 1000)
        XCTAssertEqual(preservedMarker.moveTargetTimeMilliseconds, 2500)
        XCTAssertEqual(preservedMarker.moveStepRaw, "old_deleted")
        let preservedWork = try XCTUnwrap(fetchOutbox(in: reopened, kind: "highlight_move"))
        XCTAssertEqual(preservedWork.id, "stale-refresh-marker-work")
        XCTAssertEqual(preservedWork.recordingID, "recording-b")
        XCTAssertEqual(preservedWork.payload, Data(Self.markerKey.utf8))
        XCTAssertEqual(preservedWork.createdAt, Date(timeIntervalSince1970: 4444))
        XCTAssertEqual(preservedWork.attempts, 5)
        XCTAssertEqual(recorder.requests.map { "\($0.method) \($0.path)" }, [
            "POST /v1/recordings/recording-b/highlights",
            "GET /v1/recordings",
        ])
    }

    func testMissingSourceCleanupPreservesHeldCrossMoveMarkerAndWorkExactly()
        async throws {
        let sourceKey = String(repeating: "b", count: 64)
        let container = try StoreSupport.container(inMemory: true)
        let seed = ModelContext(container)
        seed.insert(PendantSourceEntity(sourceKey: sourceKey, recordingID: "orphan-recording"))
        seed.insert(RecordingEntity(
            id: "orphan-recording",
            title: "Orphan",
            createdAt: "2026-08-13T10:00:00Z",
            status: "ready"
        ))
        seed.insert(RecordingEntity(
            id: "recording-b",
            title: "Target",
            createdAt: "2026-08-13T10:00:01Z",
            status: "ready"
        ))
        let marker = PendantHighlightMarkerEntity(
            markerKey: Self.markerKey,
            sourceKey: sourceKey,
            recordingID: "orphan-recording",
            timeMilliseconds: 1000,
            projectionRaw: PendantHighlightProjection.trailingSeam.rawValue
        )
        marker.stateRaw = PendantHighlightMarkerState.moving.rawValue
        marker.lastTechnicalError = "preserve missing source marker error"
        marker.updatedAt = Date(timeIntervalSince1970: 5555)
        marker.moveOldRecordingID = "orphan-recording"
        marker.moveTargetRecordingID = "recording-b"
        marker.moveOldTimeMilliseconds = 1000
        marker.moveTargetTimeMilliseconds = 2500
        marker.moveStepRaw = PendantHighlightMoveStep.oldDeleted.rawValue
        seed.insert(marker)
        let markerWork = markerOutbox(kind: "highlight_move", recordingID: "recording-b")
        markerWork.id = "missing-source-marker-work"
        markerWork.createdAt = Date(timeIntervalSince1970: 6666)
        markerWork.attempts = 4
        seed.insert(markerWork)
        try seed.save()
        let recorder = HighlightSyncRequestRecorder(
            holdFirstHighlightCreate: true,
            responder: { _, _ in
                (200, Self.highlightResponse(
                    id: "server-highlight-target",
                    timeMilliseconds: 2500,
                    clientID: Self.markerKey
                ))
            }
        )
        let sync = await makeSync(
            container: container,
            recorder: recorder,
            pendantAudioPublisher: HighlightSyncPendantPublisher()
        )
        defer { sync.stop() }
        let flush = Task { await sync.flushOutbox() }
        await fulfillment(of: [recorder.operationStarted], timeout: 2)
        let queuedAfterRequestStart = ModelContext(container)
        let disappearedRecording = try XCTUnwrap(
            queuedAfterRequestStart.fetch(FetchDescriptor<RecordingEntity>(
                predicate: #Predicate { $0.id == "orphan-recording" }
            )).first
        )
        queuedAfterRequestStart.delete(disappearedRecording)
        queuedAfterRequestStart.insert(OutboxItemEntity(
            kind: "edit",
            recordingID: "orphan-recording",
            payload: Data("ordinary stale work".utf8)
        ))
        try queuedAfterRequestStart.save()
        XCTAssertEqual(fetchOutbox(in: queuedAfterRequestStart, kind: "highlight_move")?.attempts, 5)
        let encoded = EncodedPendantRecording(
            sourceKey: sourceKey,
            oggOpus: Data("replacement audio".utf8),
            audioSHA256: String(repeating: "c", count: 64),
            packetCount: 1,
            durationMilliseconds: 1000,
            recordedAtMilliseconds: 1_786_608_000_000
        )
        let registration = Task { try await sync.registerPendantRecording(encoded) }
        // Let registration reach the held marker gate; the publisher cannot run before it.
        try await Task.sleep(for: .milliseconds(50))

        recorder.releaseHeldOperation()
        guard case let .registered(newRecordingID) = try await registration.value else {
            return XCTFail("the cleaned ordinary source should permit a fresh registration")
        }
        await flush.value

        let reopened = ModelContext(container)
        let preservedMarker = try XCTUnwrap(fetchMarker(in: reopened))
        XCTAssertEqual(preservedMarker.sourceKey, sourceKey)
        XCTAssertEqual(preservedMarker.recordingID, "orphan-recording")
        XCTAssertEqual(preservedMarker.timeMilliseconds, 1000)
        XCTAssertEqual(preservedMarker.projectionRaw, "trailing_seam")
        XCTAssertEqual(preservedMarker.stateRaw, "moving")
        XCTAssertNil(preservedMarker.serverHighlightID)
        XCTAssertEqual(
            preservedMarker.lastTechnicalError,
            "preserve missing source marker error"
        )
        XCTAssertEqual(preservedMarker.updatedAt, Date(timeIntervalSince1970: 5555))
        XCTAssertEqual(preservedMarker.moveOldRecordingID, "orphan-recording")
        XCTAssertEqual(preservedMarker.moveTargetRecordingID, "recording-b")
        XCTAssertEqual(preservedMarker.moveOldTimeMilliseconds, 1000)
        XCTAssertEqual(preservedMarker.moveTargetTimeMilliseconds, 2500)
        XCTAssertEqual(preservedMarker.moveStepRaw, "old_deleted")
        let preservedWork = try XCTUnwrap(fetchOutbox(in: reopened, kind: "highlight_move"))
        XCTAssertEqual(preservedWork.id, "missing-source-marker-work")
        XCTAssertEqual(preservedWork.recordingID, "recording-b")
        XCTAssertEqual(preservedWork.payload, Data(Self.markerKey.utf8))
        XCTAssertEqual(preservedWork.createdAt, Date(timeIntervalSince1970: 6666))
        XCTAssertEqual(preservedWork.attempts, 5)
        XCTAssertNil(fetchOutbox(in: reopened, kind: "edit"))
        let replacementSource = try XCTUnwrap(
            reopened.fetch(FetchDescriptor<PendantSourceEntity>()).first
        )
        XCTAssertEqual(replacementSource.recordingID, newRecordingID)
        XCTAssertNotEqual(newRecordingID, "orphan-recording")
        XCTAssertEqual(recorder.requests.map { "\($0.method) \($0.path)" }, [
            "POST /v1/recordings/recording-b/highlights",
        ])
    }

    func testStaleRefreshCannotRestoreAfterWholeRecordingDeletionFindsMarkerOnly()
        async throws {
        let fixture = try makeFixture(
            state: .moving,
            timeMilliseconds: 1000,
            outboxKind: "highlight_move"
        )
        let seed = ModelContext(fixture.container)
        seed.insert(RecordingEntity(
            id: "recording-b",
            title: "Target",
            createdAt: "2026-08-13T10:00:01Z",
            status: "ready"
        ))
        let marker = try XCTUnwrap(fetchMarker(in: seed))
        marker.moveOldRecordingID = "recording-a"
        marker.moveTargetRecordingID = "recording-b"
        marker.moveOldTimeMilliseconds = 1000
        marker.moveTargetTimeMilliseconds = 2500
        marker.moveStepRaw = PendantHighlightMoveStep.oldDeleted.rawValue
        marker.serverHighlightID = nil
        let work = try XCTUnwrap(fetchOutbox(in: seed))
        work.recordingID = "recording-b"
        try seed.save()
        let recorder = HighlightSyncRequestRecorder(
            holdFirstHighlightCreate: true,
            responder: { request, _ in
                if request.method == "GET", request.path == "/v1/recordings" {
                    return (200, Data(
                        #"{"recordings":[{"id":"recording-b","title":"Target","created_at":"2026-08-13T10:00:01Z","status":"ready"}]}"#
                            .utf8
                    ))
                }
                if request.method == "DELETE" {
                    return (200, Data(#"{"deleted":true}"#.utf8))
                }
                return (200, Self.highlightResponse(
                    id: "server-highlight-target",
                    timeMilliseconds: 2500,
                    clientID: Self.markerKey
                ))
            }
        )
        let sync = await makeSync(container: fixture.container, recorder: recorder)
        defer { sync.stop() }
        let flush = Task { await sync.flushOutbox() }
        try await waitUntil { recorder.hasHeldHighlightOperation }
        let refresh = Task { await sync.refreshLibrary() }
        try await waitUntil { recorder.hasObservedRecordingsList }
        try await waitUntil {
            try ModelContext(fixture.container).fetchCount(FetchDescriptor<RecordingEntity>(
                predicate: #Predicate { $0.id == "recording-a" }
            )) == 0
        }

        let deletion = Task { try await sync.deleteRecording(id: "recording-a") }
        try await Task.sleep(for: .milliseconds(50))
        recorder.releaseHeldOperation()
        try await deletion.value
        await refresh.value
        await flush.value

        let reopened = ModelContext(fixture.container)
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<PendantHighlightMarkerEntity>()), 0)
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        XCTAssertEqual(recorder.requests.map { "\($0.method) \($0.path)" }, [
            "POST /v1/recordings/recording-b/highlights",
            "GET /v1/recordings",
            "DELETE /v1/recordings/recording-a",
            "DELETE /v1/recordings/recording-b/highlights/\(Self.markerKey)",
        ])
    }

    func testRefreshCheckpointCapturedAfterPreparationCannotRestoreSuccessfulDeletion()
        async throws {
        let container = try StoreSupport.container(inMemory: true)
        let seed = ModelContext(container)
        seed.insert(RecordingEntity(
            id: "recording-a",
            title: "Recording A",
            createdAt: "2026-08-13T10:00:00Z",
            status: "ready"
        ))
        let marker = makeMarker(recordingID: "recording-a")
        marker.stateRaw = PendantHighlightMarkerState.submitted.rawValue
        marker.serverHighlightID = "server-highlight-a"
        seed.insert(marker)
        try seed.save()
        let recorder = HighlightSyncRequestRecorder(
            holdFirstHighlightDelete: true,
            responder: { request, _ in
                if request.method == "GET", request.path == "/v1/recordings" {
                    return (200, Data(#"{"recordings":[]}"#.utf8))
                }
                return (200, Data(#"{"deleted":true}"#.utf8))
            }
        )
        let sync = await makeSync(container: container, recorder: recorder)
        defer { sync.stop() }
        let deletion = Task { try await sync.deleteRecording(id: "recording-a") }
        try await waitUntil { recorder.hasHeldHighlightDelete }
        XCTAssertEqual(
            fetchMarker(in: ModelContext(container))?.stateRaw,
            PendantHighlightMarkerState.pendingDelete.rawValue
        )
        let refresh = Task { await sync.refreshLibrary() }
        try await waitUntil { recorder.hasObservedRecordingsList }
        try await waitUntil {
            try ModelContext(container).fetchCount(FetchDescriptor<RecordingEntity>()) == 0
        }

        recorder.releaseHeldHighlightDelete()
        try await deletion.value
        await refresh.value

        let reopened = ModelContext(container)
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<RecordingEntity>()), 0)
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<PendantHighlightMarkerEntity>()), 0)
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
    }

    func testStalePendingDeleteCheckpointCannotOverwriteRecordingDelete503Rollback()
        async throws {
        let fixture = try makeFixture(
            state: .moving,
            timeMilliseconds: 1000,
            outboxKind: "highlight_move"
        )
        let seed = ModelContext(fixture.container)
        seed.insert(RecordingEntity(
            id: "recording-b",
            title: "Target",
            createdAt: "2026-08-13T10:00:01Z",
            status: "ready"
        ))
        let marker = try XCTUnwrap(fetchMarker(in: seed))
        marker.lastTechnicalError = "restore original marker"
        marker.updatedAt = Date(timeIntervalSince1970: 7777)
        marker.moveOldRecordingID = "recording-a"
        marker.moveTargetRecordingID = "recording-b"
        marker.moveOldTimeMilliseconds = 1000
        marker.moveTargetTimeMilliseconds = 2500
        marker.moveStepRaw = PendantHighlightMoveStep.oldDeleted.rawValue
        marker.serverHighlightID = nil
        let work = try XCTUnwrap(fetchOutbox(in: seed))
        work.id = "rollback-original-work"
        work.recordingID = "recording-b"
        work.createdAt = Date(timeIntervalSince1970: 8888)
        work.attempts = 4
        try seed.save()
        let recorder = HighlightSyncRequestRecorder(
            holdFirstHighlightCreate: true,
            responder: { request, _ in
                if request.method == "DELETE", request.path == "/v1/recordings/recording-a" {
                    return (503, Data(#"{"detail":"recording unavailable"}"#.utf8))
                }
                if request.method == "GET", request.path == "/v1/recordings" {
                    return (200, Data(
                        #"{"recordings":[{"id":"recording-b","title":"Target","created_at":"2026-08-13T10:00:01Z","status":"ready"}]}"#
                            .utf8
                    ))
                }
                return (200, Self.highlightResponse(
                    id: "server-highlight-target",
                    timeMilliseconds: 2500,
                    clientID: Self.markerKey
                ))
            }
        )
        let sync = await makeSync(container: fixture.container, recorder: recorder)
        defer { sync.stop() }
        let flush = Task { await sync.flushOutbox() }
        try await waitUntil { recorder.hasHeldHighlightOperation }
        let deletion = Task { try await sync.deleteRecording(id: "recording-a") }
        try await waitUntil { recorder.hasObservedRecordingDelete }
        try await waitUntil {
            fetchMarker(in: ModelContext(fixture.container))?.stateRaw == "pending_delete"
        }
        try await Task.sleep(for: .milliseconds(50))
        let refresh = Task { await sync.refreshLibrary() }
        try await waitUntil { recorder.hasObservedRecordingsList }
        try await waitUntil {
            try ModelContext(fixture.container).fetchCount(FetchDescriptor<RecordingEntity>(
                predicate: #Predicate { $0.id == "recording-a" }
            )) == 0
        }

        recorder.releaseHeldOperation()
        do {
            try await deletion.value
            XCTFail("recording deletion must surface the server failure")
        } catch {
            XCTAssertEqual((error as? APIError)?.httpStatus, 503)
        }
        await refresh.value
        await flush.value

        let reopened = ModelContext(fixture.container)
        let restoredMarker = try XCTUnwrap(fetchMarker(in: reopened))
        XCTAssertEqual(restoredMarker.recordingID, "recording-a")
        XCTAssertEqual(restoredMarker.timeMilliseconds, 1000)
        XCTAssertEqual(restoredMarker.stateRaw, "moving")
        XCTAssertNil(restoredMarker.serverHighlightID)
        XCTAssertEqual(restoredMarker.lastTechnicalError, "restore original marker")
        XCTAssertEqual(restoredMarker.updatedAt, Date(timeIntervalSince1970: 7777))
        XCTAssertEqual(restoredMarker.moveOldRecordingID, "recording-a")
        XCTAssertEqual(restoredMarker.moveTargetRecordingID, "recording-b")
        XCTAssertEqual(restoredMarker.moveOldTimeMilliseconds, 1000)
        XCTAssertEqual(restoredMarker.moveTargetTimeMilliseconds, 2500)
        XCTAssertEqual(restoredMarker.moveStepRaw, "old_deleted")
        let restoredWork = try XCTUnwrap(fetchOutbox(in: reopened, kind: "highlight_move"))
        XCTAssertEqual(restoredWork.id, "rollback-original-work")
        XCTAssertEqual(restoredWork.recordingID, "recording-b")
        XCTAssertEqual(restoredWork.createdAt, Date(timeIntervalSince1970: 8888))
        XCTAssertEqual(restoredWork.attempts, 5)
    }

    func testConcurrentWholeRecordingDeletesSerializeBeforePreparation() async throws {
        let container = try StoreSupport.container(inMemory: true)
        let seed = ModelContext(container)
        seed.insert(RecordingEntity(
            id: "recording-a",
            title: "Recording A",
            createdAt: "2026-08-13T10:00:00Z",
            status: "ready"
        ))
        let marker = makeMarker(recordingID: "recording-a")
        marker.stateRaw = PendantHighlightMarkerState.submitted.rawValue
        marker.serverHighlightID = "server-highlight-a"
        seed.insert(marker)
        try seed.save()
        let secondStarted = HighlightSyncCompletionProbe()
        let recorder = HighlightSyncRequestRecorder(
            holdFirstHighlightDelete: true,
            responder: { request, _ in
                if request.method == "DELETE", request.path.contains("/highlights/") {
                    return (200, Data(#"{"deleted":true}"#.utf8))
                }
                if request.method == "DELETE" {
                    return secondStarted.isCompleted
                        ? (503, Data(#"{"detail":"later delete failed"}"#.utf8))
                        : (200, Data(#"{"deleted":true}"#.utf8))
                }
                return (500, Data())
            }
        )
        let sync = await makeSync(container: container, recorder: recorder)
        defer { sync.stop() }
        let first = Task { try await sync.deleteRecording(id: "recording-a") }
        try await waitUntil { recorder.hasHeldHighlightDelete }
        guard recorder.hasHeldHighlightDelete else {
            XCTFail("first deletion requests: \(recorder.requests)")
            return
        }
        let secondCompleted = HighlightSyncCompletionProbe()
        let second = Task {
            secondStarted.markCompleted()
            defer { secondCompleted.markCompleted() }
            do {
                try await sync.deleteRecording(id: "recording-a")
                return nil as Error?
            } catch {
                return error
            }
        }
        try await waitUntil { secondStarted.isCompleted }
        XCTAssertFalse(secondCompleted.isCompleted)

        recorder.releaseHeldHighlightDelete()
        try await first.value
        let secondError = await second.value
        XCTAssertNil(secondError)

        let reopened = ModelContext(container)
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<RecordingEntity>()), 0)
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<PendantHighlightMarkerEntity>()), 0)
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        XCTAssertEqual(recorder.requests.map { "\($0.method) \($0.path)" }, [
            "DELETE /v1/recordings/recording-a",
            "DELETE /v1/recordings/recording-a/highlights/\(Self.markerKey)",
        ])
    }

    func testDeferredSuppressionReleaseCannotClearNewRecordingDeletionOwner()
        async throws {
        let container = try StoreSupport.container(inMemory: true)
        let seed = ModelContext(container)
        seed.insert(RecordingEntity(
            id: "recording-c",
            title: "Recording C",
            createdAt: "2026-08-13T10:00:00Z",
            status: "ready"
        ))
        let unrelatedMarkerKey = "ph-" + String(repeating: "c", count: 64)
        let unrelatedMarker = PendantHighlightMarkerEntity(
            markerKey: unrelatedMarkerKey,
            sourceKey: String(repeating: "d", count: 64),
            recordingID: "recording-c",
            timeMilliseconds: 1000,
            projectionRaw: PendantHighlightProjection.exactAudioPosition.rawValue
        )
        seed.insert(unrelatedMarker)
        seed.insert(OutboxItemEntity(
            kind: "highlight_create",
            recordingID: "recording-c",
            payload: Data(unrelatedMarkerKey.utf8)
        ))
        try seed.save()
        let recorder = HighlightSyncRequestRecorder(
            holdFirstHighlightCreate: true,
            holdFirstRecordingDelete: true,
            responder: { request, _ in
                if request.method == "DELETE", request.path == "/v1/recordings/recording-a" {
                    return (503, Data(#"{"detail":"recording delete unavailable"}"#.utf8))
                }
                if request.method == "DELETE", request.path.contains("/highlights/") {
                    return (200, Data(#"{"deleted":true}"#.utf8))
                }
                return (200, Self.highlightResponse(
                    id: "server-highlight-c",
                    timeMilliseconds: 1000,
                    clientID: unrelatedMarkerKey
                ))
            }
        )
        let sync = await makeSync(container: container, recorder: recorder)
        defer { sync.stop() }
        let firstFlush = Task { await sync.flushOutbox() }
        try await waitUntil { recorder.hasHeldHighlightOperation }

        try await sync.deleteRecording(id: "recording-a")

        let reinsert = ModelContext(container)
        reinsert.insert(RecordingEntity(
            id: "recording-a",
            title: "Recording A",
            createdAt: "2026-08-13T10:00:01Z",
            status: "ready"
        ))
        let marker = makeMarker(recordingID: "recording-a")
        marker.stateRaw = PendantHighlightMarkerState.submitted.rawValue
        marker.serverHighlightID = "server-highlight-a"
        reinsert.insert(marker)
        try reinsert.save()

        let secondDeletion = Task { try await sync.deleteRecording(id: "recording-a") }
        try await waitUntil { recorder.hasHeldRecordingDelete }
        recorder.releaseHeldOperation()
        await firstFlush.value

        await sync.flushOutbox()
        XCTAssertFalse(
            recorder.requests.contains {
                $0.method == "DELETE" && $0.path.contains("/highlights/")
            },
            "the earlier flush must not release the newer deletion owner's suppression"
        )

        recorder.releaseHeldRecordingDelete()
        do {
            try await secondDeletion.value
            XCTFail("recording deletion must surface the server failure")
        } catch {
            XCTAssertEqual((error as? APIError)?.httpStatus, 503)
        }
        let reopened = ModelContext(container)
        let markerKey = Self.markerKey
        let restored = try XCTUnwrap(reopened.fetch(FetchDescriptor<PendantHighlightMarkerEntity>(
            predicate: #Predicate { $0.markerKey == markerKey }
        )).first)
        XCTAssertEqual(restored.stateRaw, PendantHighlightMarkerState.submitted.rawValue)
        XCTAssertEqual(restored.serverHighlightID, "server-highlight-a")
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
    }

    func testFailedUserTombstoneSaveDoesNotInvalidateEarlierPreservation()
        async throws {
        let fixture = try makeFixture(
            state: .moving,
            timeMilliseconds: 1000,
            outboxKind: "highlight_move"
        )
        let seed = ModelContext(fixture.container)
        seed.insert(RecordingEntity(
            id: "recording-b",
            title: "Target",
            createdAt: "2026-08-13T10:00:01Z",
            status: "ready"
        ))
        let marker = try XCTUnwrap(fetchMarker(in: seed))
        marker.moveOldRecordingID = "recording-a"
        marker.moveTargetRecordingID = "recording-b"
        marker.moveOldTimeMilliseconds = 1000
        marker.moveTargetTimeMilliseconds = 2500
        marker.moveStepRaw = PendantHighlightMoveStep.oldDeleted.rawValue
        let work = try XCTUnwrap(fetchOutbox(in: seed))
        work.recordingID = "recording-b"
        try seed.save()
        let recorder = HighlightSyncRequestRecorder(
            holdFirstHighlightCreate: true,
            responder: { request, _ in
                if request.method == "GET", request.path == "/v1/recordings" {
                    return (200, Data(
                        #"{"recordings":[{"id":"recording-b","title":"Target","created_at":"2026-08-13T10:00:01Z","status":"ready"}]}"#
                            .utf8
                    ))
                }
                return (200, Self.highlightResponse(
                    id: "server-highlight-target",
                    timeMilliseconds: 2500,
                    clientID: Self.markerKey
                ))
            }
        )
        let saver = HighlightSyncIntentSaver()
        let sync = await makeSync(
            container: fixture.container,
            recorder: recorder,
            pendantHighlightIntentSaver: saver.save
        )
        defer { sync.stop() }
        let flush = Task { await sync.flushOutbox() }
        try await waitUntil { recorder.hasHeldHighlightOperation }
        let refresh = Task { await sync.refreshLibrary() }
        try await waitUntil { recorder.hasObservedRecordingsList }
        try await waitUntil {
            try ModelContext(fixture.container).fetchCount(FetchDescriptor<RecordingEntity>(
                predicate: #Predicate { $0.id == "recording-a" }
            )) == 0
        }
        saver.failNextSave()
        do {
            try await sync.deleteHighlight(
                recordingID: "recording-a",
                highlight: HighlightDTO(
                    id: "server-highlight-old",
                    t: 1,
                    clientHighlightID: Self.markerKey
                )
            )
            XCTFail("the injected save failure must surface")
        } catch {
            XCTAssertEqual(error as? HighlightSyncIntentSaver.Failure, .injected)
        }
        recorder.releaseHeldOperation()
        await refresh.value
        await flush.value

        let reopened = ModelContext(fixture.container)
        let restored = try XCTUnwrap(fetchMarker(in: reopened))
        XCTAssertEqual(restored.recordingID, "recording-a")
        XCTAssertEqual(restored.timeMilliseconds, 1000)
        XCTAssertEqual(restored.stateRaw, "moving")
        XCTAssertNil(restored.serverHighlightID)
        XCTAssertEqual(restored.moveOldRecordingID, "recording-a")
        XCTAssertEqual(restored.moveTargetRecordingID, "recording-b")
        XCTAssertEqual(restored.moveStepRaw, "old_deleted")
        XCTAssertNotNil(fetchOutbox(in: reopened, kind: "highlight_move"))
    }

    func testManualHighlightDeletionRetainsServerIDRoute() async throws {
        let container = try StoreSupport.container(inMemory: true)
        let recorder = HighlightSyncRequestRecorder { request, _ in
            request.method == "DELETE"
                ? (200, Data(#"{"deleted":true}"#.utf8))
                : (503, Data())
        }
        let sync = await makeSync(container: container, recorder: recorder)
        defer { sync.stop() }

        try await sync.deleteHighlight(
            recordingID: "recording-manual",
            highlight: HighlightDTO(id: "server-manual", t: 4.2, clientHighlightID: nil)
        )

        XCTAssertEqual(recorder.requests.map { "\($0.method) \($0.path)" }, [
            "DELETE /v1/recordings/recording-manual/highlights/server-manual",
        ])
        let context = ModelContext(container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantHighlightMarkerEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
    }

    func testWholeRecordingDeletionRemovesMarkerStateAndWork() async throws {
        let fixture = try makeFixture(isLocalOnly: true)
        let recorder = HighlightSyncRequestRecorder { _, _ in (500, Data()) }
        let sync = await makeSync(container: fixture.container, recorder: recorder)
        defer { sync.stop() }

        try await sync.deleteRecording(id: "recording-a")

        let context = ModelContext(fixture.container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PendantHighlightMarkerEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        XCTAssertEqual(recorder.requests, [])
    }

    func testSameRecordingExpectedValueUpdateResumesIdempotently() async throws {
        let fixture = try makeFixture(
            state: .moving,
            timeMilliseconds: 1000,
            outboxKind: "highlight_update"
        )
        let seed = ModelContext(fixture.container)
        let marker = try XCTUnwrap(fetchMarker(in: seed))
        marker.serverHighlightID = "server-highlight-old"
        marker.moveOldRecordingID = "recording-a"
        marker.moveTargetRecordingID = "recording-a"
        marker.moveOldTimeMilliseconds = 1000
        marker.moveTargetTimeMilliseconds = 1500
        try seed.save()
        let recorder = HighlightSyncRequestRecorder { request, _ in
            guard request.method == "PUT" else { return (503, Data()) }
            return (200, Self.highlightResponse(
                id: "server-highlight-old",
                timeMilliseconds: 1500,
                clientID: Self.markerKey
            ))
        }
        let sync = await makeSync(container: fixture.container, recorder: recorder)
        defer { sync.stop() }

        await sync.flushOutbox()

        let request = try XCTUnwrap(recorder.requests.first)
        XCTAssertEqual(request.path, "/v1/recordings/recording-a/highlights/\(Self.markerKey)")
        XCTAssertEqual(request.jsonBody?["expected_t"] as? Double, 1.0)
        XCTAssertEqual(request.jsonBody?["t"] as? Double, 1.5)
        let context = ModelContext(fixture.container)
        let updated = try XCTUnwrap(fetchMarker(in: context))
        XCTAssertEqual(updated.stateRaw, "submitted")
        XCTAssertEqual(updated.timeMilliseconds, 1500)
        XCTAssertNil(updated.moveOldRecordingID)
        XCTAssertNil(updated.moveTargetRecordingID)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
    }

    func testCrossRecordingMoveResumesFromEveryDurableStep() async throws {
        let cases: [(PendantHighlightMoveStep, [String])] = [
            (.notStarted, [
                "DELETE /v1/recordings/recording-a/highlights/\(Self.markerKey)",
                "POST /v1/recordings/recording-b/highlights",
            ]),
            (.oldDeleted, ["POST /v1/recordings/recording-b/highlights"]),
            (.targetCreated, []),
        ]

        for (step, expectedRequests) in cases {
            let fixture = try makeFixture(
                state: .moving,
                timeMilliseconds: 1000,
                outboxKind: "highlight_move"
            )
            let seed = ModelContext(fixture.container)
            seed.insert(RecordingEntity(
                id: "recording-b",
                title: "Target",
                createdAt: "2026-08-13T10:00:01Z",
                status: "ready"
            ))
            let marker = try XCTUnwrap(fetchMarker(in: seed))
            marker.serverHighlightID = step == .targetCreated
                ? "server-highlight-target"
                : "server-highlight-old"
            marker.moveOldRecordingID = "recording-a"
            marker.moveTargetRecordingID = "recording-b"
            marker.moveOldTimeMilliseconds = 1000
            marker.moveTargetTimeMilliseconds = 2500
            marker.moveStepRaw = step.rawValue
            try seed.save()
            let recorder = HighlightSyncRequestRecorder { request, _ in
                if request.method == "DELETE" {
                    return (200, Data(#"{"deleted":true}"#.utf8))
                }
                return (200, Self.highlightResponse(
                    id: "server-highlight-target",
                    timeMilliseconds: 2500,
                    clientID: Self.markerKey
                ))
            }
            let sync = await makeSync(container: fixture.container, recorder: recorder)

            await sync.flushOutbox()
            sync.stop()

            XCTAssertEqual(
                recorder.requests.map { "\($0.method) \($0.path)" },
                expectedRequests,
                "unexpected requests while resuming \(step.rawValue)"
            )
            let context = ModelContext(fixture.container)
            let moved = try XCTUnwrap(fetchMarker(in: context))
            XCTAssertEqual(moved.stateRaw, "submitted")
            XCTAssertEqual(moved.recordingID, "recording-b")
            XCTAssertEqual(moved.timeMilliseconds, 2500)
            XCTAssertEqual(moved.serverHighlightID, "server-highlight-target")
            XCTAssertNil(moved.moveOldRecordingID)
            XCTAssertNil(moved.moveTargetRecordingID)
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
        }
    }

    func testUncertainSameRecordingCorrectionConvergesThroughDelete404ThenCreate() async throws {
        let fixture = try makeFixture(
            state: .moving,
            timeMilliseconds: 1000,
            outboxKind: "highlight_move"
        )
        let seed = ModelContext(fixture.container)
        let marker = try XCTUnwrap(fetchMarker(in: seed))
        marker.serverHighlightID = nil
        marker.moveOldRecordingID = "recording-a"
        marker.moveTargetRecordingID = "recording-a"
        marker.moveOldTimeMilliseconds = 1000
        marker.moveTargetTimeMilliseconds = 2500
        marker.moveStepRaw = PendantHighlightMoveStep.notStarted.rawValue
        let work = try XCTUnwrap(fetchOutbox(in: seed, kind: "highlight_move"))
        work.attempts = 1
        try seed.save()
        let recorder = HighlightSyncRequestRecorder { request, _ in
            if request.method == "DELETE" {
                return (404, Data(#"{"detail":"already absent"}"#.utf8))
            }
            return (200, Self.highlightResponse(
                id: "server-highlight-created-after-404",
                timeMilliseconds: 2500,
                clientID: Self.markerKey
            ))
        }
        let sync = await makeSync(container: fixture.container, recorder: recorder)
        defer { sync.stop() }

        await sync.flushOutbox()

        XCTAssertEqual(recorder.requests.map { "\($0.method) \($0.path)" }, [
            "DELETE /v1/recordings/recording-a/highlights/\(Self.markerKey)",
            "POST /v1/recordings/recording-a/highlights",
        ])
        let context = ModelContext(fixture.container)
        let persisted = try XCTUnwrap(fetchMarker(in: context))
        XCTAssertEqual(persisted.stateRaw, "submitted")
        XCTAssertEqual(persisted.recordingID, "recording-a")
        XCTAssertEqual(persisted.timeMilliseconds, 2500)
        XCTAssertEqual(persisted.serverHighlightID, "server-highlight-created-after-404")
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OutboxItemEntity>()), 0)
    }

    func testRetargetingPersistedMoveDeletesItsAuthoritativeRemoteLocationBeforeCreate()
        async throws {
        let cases = [
            RetargetCheckpoint(
                step: .notStarted,
                priorTargetID: "recording-a",
                expectedDeleteID: "recording-a"
            ),
            RetargetCheckpoint(
                step: .oldDeleted,
                priorTargetID: "recording-b",
                expectedDeleteID: "recording-b"
            ),
            RetargetCheckpoint(
                step: .targetCreated,
                priorTargetID: "recording-b",
                expectedDeleteID: "recording-b"
            ),
        ]

        for item in cases {
            let step = item.step
            let priorTargetID = item.priorTargetID
            let expectedDeleteID = item.expectedDeleteID
            let fixture = try makeFixture(
                state: .moving,
                timeMilliseconds: 1000,
                outboxKind: step == .notStarted ? "highlight_update" : "highlight_move"
            )
            let desired = try Self.verifiedHighlight(timeMilliseconds: 3000)
            let seed = ModelContext(fixture.container)
            if priorTargetID != "recording-a" {
                seed.insert(RecordingEntity(
                    id: priorTargetID,
                    title: "Prior target",
                    createdAt: "2026-08-13T10:00:01Z",
                    status: "ready"
                ))
            }
            let marker = try XCTUnwrap(fetchMarker(in: seed))
            marker.markerKey = desired.markerKey
            marker.serverHighlightID = step == .oldDeleted ? nil : "server-prior"
            marker.moveOldRecordingID = "recording-a"
            marker.moveTargetRecordingID = priorTargetID
            marker.moveOldTimeMilliseconds = 1000
            marker.moveTargetTimeMilliseconds = 2500
            marker.moveStepRaw = step.rawValue
            let oldWork = try XCTUnwrap(seed.fetch(FetchDescriptor<OutboxItemEntity>()).first)
            oldWork.payload = Data(desired.markerKey.utf8)
            oldWork.attempts = 1
            try seed.save()

            let recorder = HighlightSyncRequestRecorder { request, _ in
                if request.method == "DELETE" {
                    return (200, Data(#"{"deleted":true}"#.utf8))
                }
                return (200, Self.highlightResponse(
                    id: "server-final",
                    timeMilliseconds: 3000,
                    clientID: desired.markerKey
                ))
            }
            let firstSync = await makeSync(
                container: fixture.container,
                recorder: recorder,
                pendantAudioPublisher: HighlightSyncPendantPublisher()
            )
            let encoded = EncodedPendantRecording(
                sourceKey: String(repeating: "c", count: 64),
                oggOpus: Data("corrected".utf8),
                audioSHA256: String(repeating: "d", count: 64),
                packetCount: 1,
                durationMilliseconds: 5000,
                recordedAtMilliseconds: 1_786_608_000_000,
                highlights: [desired]
            )
            guard case let .registered(finalRecordingID) = try await firstSync
                .registerPendantRecording(encoded) else {
                return XCTFail("expected corrected recording registration")
            }
            firstSync.stop()

            let checkpoint = ModelContext(fixture.container)
            let rejournaled = try XCTUnwrap(fetchMarker(in: checkpoint))
            XCTAssertEqual(rejournaled.moveOldRecordingID, expectedDeleteID)
            XCTAssertEqual(rejournaled.moveTargetRecordingID, finalRecordingID)
            XCTAssertEqual(rejournaled.moveStepRaw, PendantHighlightMoveStep.notStarted.rawValue)
            XCTAssertNil(rejournaled.serverHighlightID)
            let preservedWork = try XCTUnwrap(
                checkpoint.fetch(FetchDescriptor<OutboxItemEntity>())
                    .first(where: { $0.kind.hasPrefix("highlight_") })
            )
            XCTAssertEqual(preservedWork.kind, "highlight_move")
            XCTAssertEqual(preservedWork.attempts, 1)
            for item in try checkpoint.fetch(FetchDescriptor<OutboxItemEntity>())
                where !item.kind.hasPrefix("highlight_") {
                checkpoint.delete(item)
            }
            try checkpoint.save()

            let relaunched = await makeSync(
                container: fixture.container,
                recorder: recorder,
                pendantAudioPublisher: HighlightSyncPendantPublisher()
            )
            await relaunched.flushOutbox()
            relaunched.stop()

            XCTAssertEqual(recorder.requests.map { "\($0.method) \($0.path)" }, [
                "DELETE /v1/recordings/\(expectedDeleteID)/highlights/\(desired.markerKey)",
                "POST /v1/recordings/\(finalRecordingID)/highlights",
            ], "unexpected retarget route from \(step.rawValue)")
            let reopened = ModelContext(fixture.container)
            let persisted = try XCTUnwrap(fetchMarker(in: reopened))
            XCTAssertEqual(persisted.stateRaw, "submitted")
            XCTAssertEqual(persisted.recordingID, finalRecordingID)
            XCTAssertEqual(persisted.timeMilliseconds, 3000)
            XCTAssertEqual(persisted.serverHighlightID, "server-final")
        }
    }

    private static func verifiedHighlight(
        timeMilliseconds: Int64
    ) throws -> VerifiedPendantHighlight {
        let event = try VerifiedPendantButtonEvent(
            captureIdentity: .bindingID(UUID()),
            storageSession: 7,
            kind: .shortPress,
            eventOrdinal: UInt64(timeMilliseconds),
            deviceTimestampMilliseconds: 1_786_608_000_000 + timeMilliseconds,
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
            projection: .exactAudioPosition,
            evidence: event
        )
    }

    private static let markerKey = "ph-" + String(repeating: "a", count: 64)

    private struct Fixture {
        let container: ModelContainer
    }

    private func makeFixture(
        recordingStatus: String = "ready",
        isLocalOnly: Bool = false,
        state: PendantHighlightMarkerState = .pendingCreate,
        timeMilliseconds: Int64 = 12345,
        outboxKind: String = "highlight_create"
    ) throws -> Fixture {
        let container = try StoreSupport.container(inMemory: true)
        let context = ModelContext(container)
        context.insert(RecordingEntity(
            id: "recording-a",
            title: "Recording A",
            createdAt: "2026-08-13T10:00:00Z",
            status: recordingStatus,
            isLocalOnly: isLocalOnly
        ))
        let marker = makeMarker(recordingID: "recording-a", timeMilliseconds: timeMilliseconds)
        marker.stateRaw = state.rawValue
        context.insert(marker)
        context.insert(markerOutbox(kind: outboxKind, recordingID: "recording-a"))
        try context.save()
        return Fixture(container: container)
    }

    private func makeSync(
        container: ModelContainer,
        recorder: HighlightSyncRequestRecorder,
        pendantAudioPublisher: (any PendantAudioPublishing)? = nil,
        pendantHighlightIntentSaver: ((ModelContext) throws -> Void)? = nil
    ) async -> SyncEngine {
        let sync = makeUnstartedSync(
            recorder: recorder,
            pendantAudioPublisher: pendantAudioPublisher,
            pendantHighlightIntentSaver: pendantHighlightIntentSaver
        )
        await sync.start(container: container)
        return sync
    }

    private func makeUnstartedSync(
        recorder: HighlightSyncRequestRecorder,
        pendantAudioPublisher: (any PendantAudioPublishing)? = nil,
        pendantHighlightIntentSaver: ((ModelContext) throws -> Void)? = nil
    ) -> SyncEngine {
        let suiteName = "pendant-highlight-sync-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HighlightSyncURLProtocol.self]
        HighlightSyncURLProtocol.handler = { request, completion in
            recorder.respond(to: request, completion: completion)
        }
        let sync = SyncEngine(
            api: APIClient(
                config: ServerConfig(defaults: defaults),
                session: URLSession(configuration: configuration)
            ),
            pendantAudioPublisher: pendantAudioPublisher,
            pendantHighlightIntentSaver: pendantHighlightIntentSaver
        )
        sync.simulateOffline = true
        return sync
    }

    private func makeMarker(
        recordingID: String,
        timeMilliseconds: Int64 = 12345
    ) -> PendantHighlightMarkerEntity {
        PendantHighlightMarkerEntity(
            markerKey: Self.markerKey,
            sourceKey: String(repeating: "b", count: 64),
            recordingID: recordingID,
            timeMilliseconds: timeMilliseconds,
            projectionRaw: PendantHighlightProjection.exactAudioPosition.rawValue
        )
    }

    private func markerOutbox(kind: String, recordingID: String) -> OutboxItemEntity {
        OutboxItemEntity(
            kind: kind,
            recordingID: recordingID,
            payload: Data(Self.markerKey.utf8)
        )
    }

    private func fetchMarker(in context: ModelContext) -> PendantHighlightMarkerEntity? {
        try? context.fetch(FetchDescriptor<PendantHighlightMarkerEntity>()).first
    }

    private func fetchRecording(in context: ModelContext) -> RecordingEntity? {
        try? context.fetch(FetchDescriptor<RecordingEntity>()).first
    }

    private func fetchOutbox(
        in context: ModelContext,
        kind: String? = nil
    ) -> OutboxItemEntity? {
        let items = try? context.fetch(FetchDescriptor<OutboxItemEntity>())
        return items?.first { kind == nil || $0.kind == kind }
    }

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

    private static func highlightResponse(
        id: String,
        timeMilliseconds: Int64,
        clientID: String
    ) -> Data {
        Data(
            """
            {
              "id": "\(id)",
              "t": \(Double(timeMilliseconds) / 1000),
              "client_highlight_id": "\(clientID)"
            }
            """.utf8
        )
    }
}

private final class HighlightSyncCompletionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false

    var isCompleted: Bool {
        lock.withLock { completed }
    }

    func markCompleted() {
        lock.withLock { completed = true }
    }
}

@MainActor
private final class HighlightSyncIntentSaver {
    enum Failure: Error, Equatable {
        case injected
    }

    private var shouldFailNextSave = false

    func failNextSave() {
        shouldFailNextSave = true
    }

    func save(_ context: ModelContext) throws {
        if shouldFailNextSave {
            shouldFailNextSave = false
            throw Failure.injected
        }
        try context.save()
    }
}

private struct HighlightSyncRequest: Equatable, @unchecked Sendable {
    let method: String
    let path: String
    let body: Data

    var jsonBody: [String: Any]? {
        try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    }
}

private final class HighlightSyncRequestRecorder: @unchecked Sendable {
    typealias Responder = (HighlightSyncRequest, Int) -> (Int, Data)

    private struct HeldHighlightDelete {
        let request: HighlightSyncRequest
        let requestNumber: Int
        let completion: (Int, Data) -> Void
    }

    private struct HeldRecordingDelete {
        let request: HighlightSyncRequest
        let requestNumber: Int
        let completion: (Int, Data) -> Void
    }

    let operationStarted = XCTestExpectation(description: "highlight operation is in flight")
    let recordingDeleteStarted = XCTestExpectation(description: "recording delete started")
    let recordingsListStarted = XCTestExpectation(description: "recordings list returned")
    let highlightDeleteStarted = XCTestExpectation(description: "highlight delete is in flight")

    var createStarted: XCTestExpectation {
        operationStarted
    }

    private let lock = NSLock()
    private let holdFirstHighlightCreate: Bool
    private let holdFirstHighlightUpdate: Bool
    private let holdFirstHighlightDelete: Bool
    private let holdFirstRecordingDelete: Bool
    private let responder: Responder
    private var capturedRequests: [HighlightSyncRequest] = []
    private var heldCreate: ((Int, Data) -> Void)?
    private var heldHighlightDelete: HeldHighlightDelete?
    private var heldRecordingDelete: HeldRecordingDelete?
    private var observedRecordingsList = false
    private var observedRecordingDelete = false

    init(
        holdFirstHighlightCreate: Bool = false,
        holdFirstHighlightUpdate: Bool = false,
        holdFirstHighlightDelete: Bool = false,
        holdFirstRecordingDelete: Bool = false,
        responder: @escaping Responder
    ) {
        self.holdFirstHighlightCreate = holdFirstHighlightCreate
        self.holdFirstHighlightUpdate = holdFirstHighlightUpdate
        self.holdFirstHighlightDelete = holdFirstHighlightDelete
        self.holdFirstRecordingDelete = holdFirstRecordingDelete
        self.responder = responder
    }

    func respond(
        to request: URLRequest,
        completion: @escaping (Int, Data) -> Void
    ) {
        let captured = HighlightSyncRequest(
            method: request.httpMethod ?? "GET",
            path: request.url?.path ?? "",
            body: Self.body(from: request)
        )
        lock.lock()
        capturedRequests.append(captured)
        let requestNumber = capturedRequests.count
        let shouldHoldCreate = holdFirstHighlightCreate
            && heldCreate == nil
            && captured.method == "POST"
            && captured.path.hasSuffix("/highlights")
        let shouldHoldUpdate = holdFirstHighlightUpdate
            && heldCreate == nil
            && captured.method == "PUT"
            && captured.path.contains("/highlights/")
        let shouldHold = shouldHoldCreate || shouldHoldUpdate
        let isHighlightDelete = captured.method == "DELETE"
            && captured.path.contains("/highlights/")
        let shouldHoldHighlightDelete = holdFirstHighlightDelete
            && heldHighlightDelete == nil
            && isHighlightDelete
        let isRecordingDelete = captured.method == "DELETE"
            && !captured.path.contains("/highlights/")
        let shouldHoldRecordingDelete = holdFirstRecordingDelete
            && heldRecordingDelete == nil
            && isRecordingDelete
        if captured.method == "GET", captured.path == "/v1/recordings" {
            observedRecordingsList = true
        }
        if captured.method == "DELETE", !captured.path.contains("/highlights/") {
            observedRecordingDelete = true
        }
        if shouldHold {
            heldCreate = completion
        } else if shouldHoldHighlightDelete {
            heldHighlightDelete = HeldHighlightDelete(
                request: captured,
                requestNumber: requestNumber,
                completion: completion
            )
        } else if shouldHoldRecordingDelete {
            heldRecordingDelete = HeldRecordingDelete(
                request: captured,
                requestNumber: requestNumber,
                completion: completion
            )
        }
        lock.unlock()

        if shouldHold {
            operationStarted.fulfill()
        } else if shouldHoldHighlightDelete {
            highlightDeleteStarted.fulfill()
        } else if shouldHoldRecordingDelete {
            recordingDeleteStarted.fulfill()
        } else {
            if captured.method == "GET", captured.path == "/v1/recordings" {
                recordingsListStarted.fulfill()
            }
            if captured.method == "DELETE", !captured.path.contains("/highlights/") {
                recordingDeleteStarted.fulfill()
            }
            let response = responder(captured, requestNumber)
            completion(response.0, response.1)
        }
    }

    func releaseHeldOperation() {
        lock.lock()
        let completion = heldCreate
        heldCreate = nil
        let request = capturedRequests.first
        lock.unlock()
        guard let completion, let request else { return }
        let response = responder(request, 1)
        completion(response.0, response.1)
    }

    func releaseHeldCreate() {
        releaseHeldOperation()
    }

    func releaseHeldHighlightDelete() {
        lock.lock()
        let held = heldHighlightDelete
        heldHighlightDelete = nil
        lock.unlock()
        guard let held else { return }
        let response = responder(held.request, held.requestNumber)
        held.completion(response.0, response.1)
    }

    func releaseHeldRecordingDelete() {
        lock.lock()
        let held = heldRecordingDelete
        heldRecordingDelete = nil
        lock.unlock()
        guard let held else { return }
        let response = responder(held.request, held.requestNumber)
        held.completion(response.0, response.1)
    }

    var requests: [HighlightSyncRequest] {
        lock.lock()
        defer { lock.unlock() }
        return capturedRequests
    }

    var hasHeldHighlightOperation: Bool {
        lock.lock()
        defer { lock.unlock() }
        return heldCreate != nil
    }

    var hasHeldHighlightDelete: Bool {
        lock.lock()
        defer { lock.unlock() }
        return heldHighlightDelete != nil
    }

    var hasHeldRecordingDelete: Bool {
        lock.lock()
        defer { lock.unlock() }
        return heldRecordingDelete != nil
    }

    var hasObservedRecordingsList: Bool {
        lock.lock()
        defer { lock.unlock() }
        return observedRecordingsList
    }

    var hasObservedRecordingDelete: Bool {
        lock.lock()
        defer { lock.unlock() }
        return observedRecordingDelete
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

private struct HighlightSyncPendantPublisher: PendantAudioPublishing {
    func publish(_: EncodedPendantRecording) async throws -> String {
        "replacement.ogg"
    }
}

private final class HighlightSyncURLProtocol: URLProtocol {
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
