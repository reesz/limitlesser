import Combine
import Foundation
import PendantCapture
import PendantProtocol
import TestSupport
import XCTest
@testable import PendantBLE

final class PendantCentralValueTests: XCTestCase {
    func testResponseRequiredSelectionNeverDowngradesToWriteWithoutResponse() throws {
        XCTAssertEqual(
            try PendantWriteCapability.select(
                supportsResponse: true,
                supportsWithoutResponse: true,
                requirement: .responseRequired
            ),
            .withResponse
        )
        XCTAssertThrowsError(
            try PendantWriteCapability.select(
                supportsResponse: false,
                supportsWithoutResponse: true,
                requirement: .responseRequired
            )
        ) { error in
            XCTAssertEqual(error as? PendantCentralError, .responseRequiredUnavailable)
        }
    }

    func testCallbackGateRejectsStaleGenerationPreIssueAndDuplicateWriteCompletion() {
        XCTAssertFalse(PendantCallbackGate.accepts(
            isCurrentObject: true,
            recordedGeneration: 4,
            currentGeneration: 5
        ))
        XCTAssertFalse(PendantCallbackGate.acceptsResponseWriteCompletion(
            isCurrentCharacteristic: true,
            recordedGeneration: 5,
            currentGeneration: 5,
            kind: .withResponse,
            wasIssued: false,
            completionReceived: false
        ))
        XCTAssertTrue(PendantCallbackGate.acceptsResponseWriteCompletion(
            isCurrentCharacteristic: true,
            recordedGeneration: 5,
            currentGeneration: 5,
            kind: .withResponse,
            wasIssued: true,
            completionReceived: false
        ))
        XCTAssertFalse(PendantCallbackGate.acceptsResponseWriteCompletion(
            isCurrentCharacteristic: true,
            recordedGeneration: 5,
            currentGeneration: 5,
            kind: .withResponse,
            wasIssued: true,
            completionReceived: true
        ))
    }

    func testCentralManagerCallbackGateSeparatesDuplicateFromUnexpectedCurrentConnections() {
        let identifier = UUID()
        XCTAssertEqual(
            PendantCentralManagerCallbackGate.didConnectAction(
                isCurrentObject: true,
                peripheralIdentifier: identifier,
                transportState: .connecting(identifier)
            ),
            .accept
        )
        for state in [
            TransportState.discovering(identifier),
            .subscribing(identifier),
            .ready(identifier),
            .live(identifier),
            .recordingToFlash(identifier),
            .drainingFlash(identifier),
        ] {
            XCTAssertEqual(
                PendantCentralManagerCallbackGate.didConnectAction(
                    isCurrentObject: true,
                    peripheralIdentifier: identifier,
                    transportState: state
                ),
                .journalAndIgnore
            )
        }
        for state in [
            TransportState.disconnecting(identifier),
            .reconnecting(identifier, attempt: 1),
            .failed(.connectionCancellationTimedOut),
        ] {
            XCTAssertEqual(
                PendantCentralManagerCallbackGate.didConnectAction(
                    isCurrentObject: true,
                    peripheralIdentifier: identifier,
                    transportState: state
                ),
                .journalAndCancelUnexpectedCurrent
            )
        }
        XCTAssertEqual(
            PendantCentralManagerCallbackGate.didConnectAction(
                isCurrentObject: false,
                peripheralIdentifier: identifier,
                transportState: .ready(identifier)
            ),
            .journalAndCancelForeign
        )
        XCTAssertFalse(PendantCentralManagerCallbackGate.acceptsDidFailToConnect(
            isCurrentObject: true,
            isExpectedConnectingState: false
        ))
        XCTAssertTrue(PendantCentralManagerCallbackGate.acceptsDidFailToConnectCancellation(
            isCurrentObject: true,
            isExpectedDisconnectingState: true
        ))
        XCTAssertFalse(PendantCentralManagerCallbackGate.acceptsDidFailToConnectCancellation(
            isCurrentObject: false,
            isExpectedDisconnectingState: true
        ))
        XCTAssertEqual(
            PendantCentralManagerCallbackGate.retrievalEvent(isConnected: true),
            .restored(isConnected: true)
        )
    }

    func testPhysicalDisconnectBoundaryIncludesPendingConnectionCancellation() {
        let identifier = UUID()
        XCTAssertEqual(
            PendantPhysicalDisconnectGate.identifier(for: .connecting(identifier)),
            identifier
        )
        XCTAssertEqual(
            PendantPhysicalDisconnectGate.identifier(for: .disconnecting(identifier)),
            identifier
        )
        XCTAssertNil(PendantPhysicalDisconnectGate.identifier(for: .scanning))
    }

    func testUnavailableShutdownStopsScanningBeforeLateDiscoveryCanConnect() throws {
        let identifier = UUID()
        let plan = PendantShutdownRecordModePlan.plan(
            transportState: .scanning,
            hasDrainCoordinator: false
        )
        XCTAssertTrue(PendantShutdownEntryGate.shouldStopSynchronously(for: plan))

        var reducer = TransportReducer(state: .scanning)
        XCTAssertEqual(try reducer.handle(.stop), [.stopScan])
        XCTAssertEqual(reducer.state, .idle)
        XCTAssertEqual(
            try reducer.handle(.discovered(identifier)),
            [.journalUnexpected(.discovered(identifier), in: .idle)]
        )
        XCTAssertEqual(reducer.state, .idle)
    }

    func testUnavailableShutdownArmsThenCancelsPendingConnectionBeforeAwait() throws {
        let identifier = UUID()
        let initialState = TransportState.connecting(identifier)
        let plan = PendantShutdownRecordModePlan.plan(
            transportState: initialState,
            hasDrainCoordinator: false
        )
        XCTAssertTrue(PendantShutdownEntryGate.shouldStopSynchronously(for: plan))
        XCTAssertEqual(PendantPhysicalDisconnectGate.identifier(for: initialState), identifier)

        var reducer = TransportReducer(state: initialState)
        XCTAssertEqual(try reducer.handle(.stop), [.disconnect(identifier)])
        XCTAssertEqual(reducer.state, .disconnecting(identifier))
        XCTAssertEqual(
            PendantCentralManagerCallbackGate.didConnectAction(
                isCurrentObject: true,
                peripheralIdentifier: identifier,
                transportState: .disconnecting(identifier)
            ),
            .journalAndCancelUnexpectedCurrent
        )
        XCTAssertTrue(PendantCentralManagerCallbackGate.acceptsDidFailToConnectCancellation(
            isCurrentObject: true,
            isExpectedDisconnectingState: true
        ))
        XCTAssertTrue(PendantShutdownEntryGate.shouldStopSynchronously(for: .alreadyRecording))
    }

    func testDrainAssociationGateRejectsEveryStalePostAwaitContinuation() {
        let expected = UUID()
        XCTAssertTrue(PendantDrainAssociationGate.accepts(
            expectedToken: expected,
            currentToken: expected,
            isSameCoordinator: true
        ))
        XCTAssertFalse(PendantDrainAssociationGate.accepts(
            expectedToken: expected,
            currentToken: UUID(),
            isSameCoordinator: true
        ))
        XCTAssertFalse(PendantDrainAssociationGate.accepts(
            expectedToken: expected,
            currentToken: expected,
            isSameCoordinator: false
        ))
    }

    @MainActor
    func testModeTransitionGateMakesReplacementAwaitOldDrainStopEvenWhenCancelled() async {
        let gate = PendantModeTransitionGate()
        let suspension = CentralAsyncGate()
        let order = CentralPipelineOrderLog()

        let oldDrainStop = Task { @MainActor in
            await gate.acquire()
            await order.append("old-stop-started")
            await suspension.suspend()
            await order.append("old-stop-terminal")
            gate.release()
        }
        await suspension.waitUntilBlocked()

        let replacement = Task { @MainActor in
            await gate.acquire()
            await order.append("new-download")
            gate.release()
        }
        await gate.waitForQueuedOperationCount(1)
        replacement.cancel()
        var values = await order.values()
        XCTAssertEqual(values, ["old-stop-started"])

        await suspension.release()
        await oldDrainStop.value
        await replacement.value
        values = await order.values()
        XCTAssertEqual(
            values,
            ["old-stop-started", "old-stop-terminal", "new-download"]
        )
    }

    func testValueCallbackErrorIsJournalOnlyAndNeverDecoded() {
        XCTAssertEqual(
            PendantValueCallbackRouter.route(
                isCurrentCharacteristic: true,
                hasError: true,
                isBattery: false,
                isRX: true,
                transportState: .live(UUID())
            ),
            .journalErrorOnly
        )
        XCTAssertEqual(
            PendantValueCallbackRouter.route(
                isCurrentCharacteristic: false,
                hasError: false,
                isBattery: false,
                isRX: true,
                transportState: .drainingFlash(UUID())
            ),
            .rejectedStale
        )
    }

    func testStorageStatusRequestsAreRejectedInStatesWithSpecializedRXRouting() {
        let id = UUID()
        XCTAssertTrue(PendantStorageStatusRequestGate.allows(.ready(id)))
        XCTAssertTrue(PendantStorageStatusRequestGate.allows(.recordingToFlash(id)))
        XCTAssertFalse(PendantStorageStatusRequestGate.allows(.live(id)))
        XCTAssertFalse(PendantStorageStatusRequestGate.allows(.drainingFlash(id)))
        XCTAssertFalse(PendantStorageStatusRequestGate.allows(.connecting(id)))
    }

    func testResponsePreferredUsesResponseFirstAndFallsBackOnlyWhenNeeded() throws {
        XCTAssertEqual(
            try PendantWriteCapability.select(
                supportsResponse: true,
                supportsWithoutResponse: true,
                requirement: .responsePreferred
            ),
            .withResponse
        )
        XCTAssertEqual(
            try PendantWriteCapability.select(
                supportsResponse: false,
                supportsWithoutResponse: true,
                requirement: .responsePreferred
            ),
            .withoutResponse
        )
        XCTAssertThrowsError(
            try PendantWriteCapability.select(
                supportsResponse: false,
                supportsWithoutResponse: false,
                requirement: .responsePreferred
            )
        ) { error in
            XCTAssertEqual(error as? PendantCentralError, .missingTXWriteCapability)
        }
    }

    func testWriteWithoutResponseBackpressureDoesNotRejournalRequest() {
        var gate = PendantWriteBackpressureGate()

        XCTAssertEqual(
            gate.requestJournalDidCommit(canIssueNow: false),
            .waitForCapacity
        )
        XCTAssertEqual(gate.requestJournalCount, 1)
        XCTAssertTrue(gate.isAwaitingCapacityOrCompletion)
        XCTAssertEqual(gate.capacityBecameAvailable(), .issue)
        XCTAssertEqual(gate.requestJournalCount, 1)
        XCTAssertEqual(gate.capacityBecameAvailable(), .none)
        XCTAssertEqual(gate.requestJournalDidCommit(canIssueNow: true), .none)
        XCTAssertEqual(gate.requestJournalCount, 1)
    }

    func testNormalDisconnectWithoutOutstandingWritesDoesNotRecordFalseWriteFailure() {
        XCTAssertFalse(PendantWriteFailureRecordingGate.hasOutstandingWrite(
            hasActiveWrite: false,
            pendingWriteCount: 0
        ))
        XCTAssertTrue(PendantWriteFailureRecordingGate.hasOutstandingWrite(
            hasActiveWrite: true,
            pendingWriteCount: 0
        ))
        XCTAssertTrue(PendantWriteFailureRecordingGate.hasOutstandingWrite(
            hasActiveWrite: false,
            pendingWriteCount: 1
        ))
    }

    func testWriteWithoutResponseOrchestratorJournalsRequestExactlyOnceAcrossBackpressure() async {
        let sink = WriteOrchestratorJournalSink()
        let event = writeRequestEvent(sequence: 300)
        var orchestrator = PendantWriteOrchestrator(policy: .journalRequired)

        let first = await orchestrator.beginRequest(
            event: event,
            canIssueNow: false,
            journal: { event in await sink.record(event) }
        )
        XCTAssertEqual(first, .waitForCapacity)
        let duplicate = await orchestrator.beginRequest(
            event: event,
            canIssueNow: true,
            journal: { event in await sink.record(event) }
        )
        XCTAssertEqual(duplicate, .none)
        XCTAssertEqual(orchestrator.capacityBecameAvailable(), .issue)
        XCTAssertEqual(orchestrator.capacityBecameAvailable(), .none)

        let events = await sink.events
        XCTAssertEqual(events.map(\.kind), [.writeRequested])
        XCTAssertEqual(events.map(\.sequence), [300])
    }

    @MainActor
    func testStatusCorrelationDoesNotOpenUntilBackpressuredWriteIsPhysicallyIssued() async throws {
        let sink = WriteOrchestratorJournalSink()
        let event = writeRequestEvent(sequence: 400)
        var orchestrator = PendantWriteOrchestrator(policy: .journalRequired)
        let boundary = PendantStorageStatusBoundary()
        let attempt = try boundary.arm(connectionGeneration: 9)
        let state = StorageState(
            oldestFlashPage: 10,
            newestFlashPage: 12,
            currentStorageSession: 3,
            freeCapturePages: 20,
            totalCapturePages: 40
        )

        let requestAction = await orchestrator.beginRequest(
            event: event,
            canIssueNow: false,
            journal: { event in await sink.record(event) }
        )
        XCTAssertEqual(requestAction, .waitForCapacity)
        XCTAssertFalse(PendantStorageStatusPhysicalIssueGate.allows(requestAction))
        XCTAssertFalse(boundary.complete(
            sequence: 401,
            connectionGeneration: 9,
            state: state
        ))

        let capacityAction = orchestrator.capacityBecameAvailable()
        XCTAssertTrue(PendantStorageStatusPhysicalIssueGate.allows(capacityAction))
        XCTAssertTrue(boundary.markRequestIssued(
            attempt: attempt,
            requestSequence: event.sequence
        ))
        XCTAssertTrue(boundary.complete(
            sequence: 401,
            connectionGeneration: 9,
            state: state
        ))
        let received = try await boundary.wait(for: attempt, timeout: .seconds(30))
        XCTAssertEqual(received, state)
        let events = await sink.events
        XCTAssertEqual(events.map(\.sequence), [400])
    }

    func testProductionWriteOrchestratorFailsClosedForAckButAwaitsRestorativeCompletion() async {
        let failingSink = WriteOrchestratorJournalSink(acceptsEvents: false)
        let event = writeRequestEvent(sequence: 301)

        var acknowledgement = PendantWriteOrchestrator(policy: .journalRequired)
        let acknowledgementAction = await acknowledgement.beginRequest(
            event: event,
            canIssueNow: true,
            journal: { event in await failingSink.record(event) }
        )
        var acknowledgementPhysicalIssues = 0
        if acknowledgementAction == .issue { acknowledgementPhysicalIssues += 1 }
        XCTAssertEqual(
            acknowledgementAction,
            .abort(.journalFailed("write request was not journaled"))
        )
        XCTAssertEqual(acknowledgementPhysicalIssues, 0)
        XCTAssertFalse(acknowledgement.receivePhysicalCompletion())

        var restorative = PendantWriteOrchestrator(policy: .restorativeBestEffort)
        let restorativeAction = await restorative.beginRequest(
            event: event,
            canIssueNow: true,
            journal: { event in await failingSink.record(event) }
        )
        var restorativePhysicalIssues = 0
        if restorativeAction == .issue { restorativePhysicalIssues += 1 }
        XCTAssertEqual(restorativeAction, .issue)
        XCTAssertEqual(restorativePhysicalIssues, 1)
        XCTAssertFalse(restorative.completionReceived)
        XCTAssertEqual(
            restorative.finalize(completionWasJournaled: true, bluetoothError: nil),
            .none
        )

        XCTAssertTrue(restorative.receivePhysicalCompletion())
        XCTAssertFalse(restorative.receivePhysicalCompletion())
        XCTAssertEqual(
            restorative.finalize(completionWasJournaled: true, bluetoothError: nil),
            .completeWithEvidenceFailure(.restorativeWriteIssuedButUnjournaled(
                "write request was not journaled"
            ))
        )
        XCTAssertEqual(restorativePhysicalIssues, 1)
    }

    func testJournalSequenceAllocatorResumesAtInjectedValueAndFailsClosedAtMaximum() throws {
        var resumed = JournalSequenceAllocator(initialValue: 4_096)
        XCTAssertEqual(try resumed.allocate(), 4_096)
        XCTAssertEqual(try resumed.allocate(), 4_097)

        var exhausted = JournalSequenceAllocator(initialValue: UInt64.max)
        XCTAssertFalse(exhausted.hasCapacity(for: 2))
        XCTAssertEqual(try exhausted.allocate(), UInt64.max)
        XCTAssertThrowsError(try exhausted.allocate()) { error in
            XCTAssertEqual(error as? PendantCentralError, .journalSequenceExhausted)
        }
    }

    @MainActor
    func testJournalSequenceAllocationExhaustionPermanentlyPoisonsCleanCloseBoundary() async {
        var allocator = JournalSequenceAllocator(initialValue: UInt64.max)
        let boundary = PendantAcceptedWorkBoundary()

        XCTAssertEqual(
            PendantJournalSequenceAllocation.allocate(
                from: &allocator,
                poisoning: boundary
            ),
            UInt64.max
        )
        XCTAssertNil(
            PendantJournalSequenceAllocation.allocate(
                from: &allocator,
                poisoning: boundary
            )
        )

        for _ in 0 ..< 2 {
            do {
                try await boundary.flushAccepted()
                XCTFail("journal exhaustion must permanently forbid a clean-close boundary")
            } catch {
                XCTAssertEqual(error as? PendantCentralError, .journalSequenceExhausted)
            }
        }

        boundary.seal()
        do {
            try await boundary.sealAndFlushAccepted()
            XCTFail("terminal failure must also fail a sealed close")
        } catch {
            XCTAssertEqual(error as? PendantCentralError, .journalSequenceExhausted)
        }
        XCTAssertFalse(boundary.beginAcceptanceEpoch())
        XCTAssertFalse(boundary.acceptsNewWork)
        do {
            try await boundary.sealAndFlushAccepted()
            XCTFail("a rejected epoch restart must not clear terminal evidence failure")
        } catch {
            XCTAssertEqual(error as? PendantCentralError, .journalSequenceExhausted)
        }
    }

    func testManualCaughtUpDrainRetentionRequiresNonEmptyResolvedRangeAtActualLastPage() throws {
        let state = StorageState(
            oldestFlashPage: 100,
            newestFlashPage: 103,
            currentStorageSession: 7,
            freeCapturePages: 1_997,
            totalCapturePages: 2_000
        )
        let range = try StoragePageRange(resolving: state)
        let snapshot = FlashDrainSnapshot(
            phase: .safelyStopped(.caughtUp),
            storageState: state,
            resolvedPageRange: range,
            durableContiguousThrough: 102,
            lastAcknowledgedThrough: nil,
            isConnected: true,
            recordModeRestored: true
        )

        XCTAssertTrue(PendantDrainAssociationPolicy.retainsCoordinator(
            mode: .manual,
            snapshot: snapshot
        ))
        XCTAssertTrue(PendantDrainAssociationPolicy.retainsCoordinator(
            mode: .disabled,
            snapshot: snapshot
        ))
        XCTAssertFalse(PendantDrainAssociationPolicy.retainsCoordinator(
            mode: .safeAutomatic,
            snapshot: snapshot
        ))

        let emptyState = StorageState(
            oldestFlashPage: 100,
            newestFlashPage: 100,
            currentStorageSession: 7,
            freeCapturePages: 2_000,
            totalCapturePages: 2_000
        )
        let empty = FlashDrainSnapshot(
            phase: .safelyStopped(.caughtUp),
            storageState: emptyState,
            resolvedPageRange: try StoragePageRange(resolving: emptyState),
            durableContiguousThrough: nil,
            lastAcknowledgedThrough: nil,
            isConnected: true,
            recordModeRestored: true
        )
        XCTAssertFalse(PendantDrainAssociationPolicy.retainsCoordinator(
            mode: .disabled,
            snapshot: empty
        ))

        let incomplete = FlashDrainSnapshot(
            phase: .safelyStopped(.caughtUp),
            storageState: state,
            resolvedPageRange: range,
            durableContiguousThrough: 101,
            lastAcknowledgedThrough: nil,
            isConnected: true,
            recordModeRestored: true
        )
        XCTAssertFalse(PendantDrainAssociationPolicy.retainsCoordinator(
            mode: .manual,
            snapshot: incomplete
        ))
    }

    @MainActor
    func testDrainDetachmentPublishesOnlyAfterPipelineUninstall() async {
        let probe = PublishedDrainAssociationProbe()
        let coordinator = NSObject()
        var currentCoordinator: NSObject? = coordinator
        var acknowledgementMode: AcknowledgementMode? = .disabled
        let associationToken = UUID()
        var currentAssociationToken: UUID? = associationToken
        var operations: [String] = []
        var publishedAssociationStates: [Bool] = []
        let observation = probe.$snapshot.dropFirst().sink { snapshot in
            publishedAssociationStates.append(snapshot.hasActiveDrainAssociation)
        }

        let detached = await PendantDrainDetachmentSequencer.run(
            detach: {
                operations.append("detach")
                return PendantDrainAssociationDetacher.detach(
                    coordinator: &currentCoordinator,
                    acknowledgementMode: &acknowledgementMode,
                    associationToken: &currentAssociationToken,
                    expectedCoordinator: coordinator,
                    expectedToken: associationToken
                )
            },
            uninstall: {
                operations.append("uninstall")
                probe.snapshot.hasActiveDrainAssociation = currentCoordinator != nil
                XCTAssertEqual(publishedAssociationStates, [true])
            },
            publish: {
                operations.append("publish")
                probe.snapshot.hasActiveDrainAssociation = currentCoordinator != nil
            }
        )

        withExtendedLifetime(observation) {}
        XCTAssertTrue(detached)
        XCTAssertNil(currentCoordinator)
        XCTAssertNil(acknowledgementMode)
        XCTAssertNil(currentAssociationToken)
        XCTAssertEqual(operations, ["uninstall", "detach", "publish"])
        XCTAssertEqual(publishedAssociationStates, [true, false])
    }

    func testDrainObserverSurfacesTimerDrivenTerminalCommandFailure() async {
        let draining = FlashDrainSnapshot(
            phase: .draining,
            storageState: nil,
            durableContiguousThrough: nil,
            lastAcknowledgedThrough: nil,
            isConnected: true
        )
        let terminal = FlashDrainSnapshot(
            phase: .safelyStopped(.commandFailure),
            storageState: nil,
            durableContiguousThrough: 101,
            lastAcknowledgedThrough: 100,
            isConnected: true
        )
        let observer = PendantDrainTerminalObserver(
            provider: SequencedDrainSnapshotProvider([draining, terminal]),
            sleeper: ImmediateDrainObservationSleeper(),
            interval: .seconds(30)
        )

        let observed = await observer.waitForTerminalSnapshot()
        XCTAssertEqual(observed, terminal)
    }

    @MainActor
    func testSnapshotHandlerFiresOncePerExplicitPublication() {
        let counter = CentralSnapshotCounter()
        let central = PendantCentral(
            eventSink: CentralPipelineEventSink(order: CentralPipelineOrderLog())
        )
        central.snapshotHandler = { snapshot in
            counter.append(snapshot)
        }
        counter.reset()

        let identifier = UUID(
            uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
        )
        central.knownPeripheralIdentifier = identifier
        central.knownPeripheralIdentifier = identifier

        XCTAssertEqual(counter.count, 1)
    }

    @MainActor
    func testShutdownAwaitsRecordToFlashCompletionBeforeDisconnectEffect() async {
        var operations: [String] = []

        try? await PendantShutdownSequencer.run(
            safeRecordToFlash: {
                operations.append("record-requested")
                await Task.yield()
                operations.append("record-completed")
            },
            recordFailure: { _ in operations.append("record-failed") },
            disconnectTransport: {
                operations.append("disconnect")
            },
            awaitTransportTermination: { operations.append("disconnected") },
            flushAcceptedWork: { operations.append("flushed") }
        )

        XCTAssertEqual(
            operations,
            [
                "record-requested",
                "record-completed",
                "disconnect",
                "disconnected",
                "flushed",
            ]
        )
    }

    @MainActor
    func testShutdownSurfacesRecordFailureThenStillDisconnects() async {
        var operations: [String] = []
        var physicalIssueCount = 0

        var shutdownError: (any Error)?
        do {
            try await PendantShutdownSequencer.run(
            safeRecordToFlash: {
                operations.append("journal-failed")
                let disposition = PendantWriteJournalPolicy.restorativeBestEffort
                    .failureDisposition("request evidence failed")
                guard case .issueAndSurface(let error) = disposition else {
                    throw CentralPipelineTestError.unexpectedCall
                }
                physicalIssueCount += 1
                operations.append("record-physically-issued")
                await Task.yield()
                operations.append("record-physically-completed")
                throw error
            },
            recordFailure: { _ in operations.append("record-failed") },
            disconnectTransport: { operations.append("disconnect") },
            awaitTransportTermination: { operations.append("disconnected") },
            flushAcceptedWork: { operations.append("flushed") }
            )
        } catch {
            shutdownError = error
        }

        XCTAssertEqual(physicalIssueCount, 1)
        XCTAssertNotNil(shutdownError)
        XCTAssertEqual(
            operations,
            [
                "journal-failed",
                "record-physically-issued",
                "record-physically-completed",
                "record-failed",
                "disconnect",
                "disconnected",
                "flushed",
            ]
        )
    }

    @MainActor
    func testShutdownDoesNotReturnUntilAcceptedNotificationAndDisconnectJournalAreDurable() async throws {
        let boundary = PendantAcceptedWorkBoundary()
        let notificationGate = CentralAsyncGate()
        let disconnectGate = CentralAsyncGate()
        let disconnectJournalGate = CentralAsyncGate()
        let order = CentralPipelineOrderLog()

        boundary.enqueueCallback {
            await order.append("notification-accepted")
            await notificationGate.suspend()
            await order.append("frames-durable")
            return nil
        }
        await notificationGate.waitUntilBlocked()

        let shutdown = Task { @MainActor in
            try await PendantShutdownSequencer.run(
                safeRecordToFlash: {},
                recordFailure: { _ in },
                disconnectTransport: { Task { await order.append("disconnect-requested") } },
                awaitTransportTermination: {
                    await disconnectGate.suspend()
                    boundary.enqueueJournal {
                        await order.append("disconnect-journal-accepted")
                        await disconnectJournalGate.suspend()
                        await order.append("disconnect-journal-durable")
                        return nil
                    }
                },
                flushAcceptedWork: {
                    try await boundary.sealAndFlushAccepted()
                    await order.append("clean-close-allowed")
                }
            )
        }
        await disconnectGate.waitUntilBlocked()
        var values = await order.values()
        XCTAssertFalse(values.contains("clean-close-allowed"))

        await disconnectGate.release()
        await disconnectJournalGate.waitUntilBlocked()
        await notificationGate.release()
        values = await order.values()
        XCTAssertFalse(values.contains("clean-close-allowed"))

        await disconnectJournalGate.release()
        try await shutdown.value
        values = await order.values()
        XCTAssertTrue(values.contains("frames-durable"))
        XCTAssertTrue(values.contains("disconnect-journal-durable"))
        XCTAssertEqual(values.last, "clean-close-allowed")
    }

    @MainActor
    func testAcceptedWorkBoundaryIncludesWorkEnqueuedWhileFlushIsWaitingAndSurfacesFailure() async {
        let boundary = PendantAcceptedWorkBoundary()
        let firstGate = CentralAsyncGate()
        let laterGate = CentralAsyncGate()
        let order = CentralPipelineOrderLog()

        boundary.enqueueCallback {
            await firstGate.suspend()
            boundary.enqueueJournal {
                await order.append("later-journal-started")
                await laterGate.suspend()
                return .journalFailed("injected")
            }
            await order.append("callback-finished")
            return nil
        }
        await firstGate.waitUntilBlocked()

        let flush = Task { @MainActor in
            try await boundary.flushAccepted()
        }
        await firstGate.release()
        await laterGate.waitUntilBlocked()
        let values = await order.values()
        XCTAssertTrue(values.contains("later-journal-started"))
        XCTAssertTrue(values.contains("callback-finished"))
        await laterGate.release()

        do {
            try await flush.value
            XCTFail("expected accepted-work failure")
        } catch {
            XCTAssertEqual(error as? PendantCentralError, .journalFailed("injected"))
        }
    }

    @MainActor
    func testSealedBoundaryRejectsLateCallbacksWithoutAllocatingOrExecutingWork() async throws {
        let boundary = PendantAcceptedWorkBoundary()
        let acceptedGate = CentralAsyncGate()
        var postSealWorkRan = false
        var allocator = JournalSequenceAllocator(initialValue: 700)

        XCTAssertTrue(boundary.enqueueCallback {
            await acceptedGate.suspend()
            return nil
        })
        await acceptedGate.waitUntilBlocked()

        boundary.seal()
        XCTAssertFalse(boundary.acceptsNewWork)
        XCTAssertFalse(boundary.beginAcceptanceEpoch())
        XCTAssertNil(PendantJournalSequenceAllocation.allocate(
            from: &allocator,
            poisoning: boundary
        ))
        XCTAssertEqual(allocator.nextValue, 700)
        XCTAssertFalse(boundary.enqueueJournal {
            postSealWorkRan = true
            return nil
        })
        XCTAssertEqual(
            PendantDelegateAcceptanceGate.action(
                acceptsNewWork: boundary.acceptsNewWork,
                isDidConnect: true
            ),
            .cancelConnectionWithoutCapture
        )
        XCTAssertEqual(
            PendantDelegateAcceptanceGate.action(
                acceptsNewWork: boundary.acceptsNewWork
            ),
            .ignore
        )

        let flush = Task { @MainActor in
            try await boundary.sealAndFlushAccepted()
        }
        await acceptedGate.release()
        try await flush.value
        XCTAssertFalse(postSealWorkRan)

        XCTAssertTrue(boundary.beginAcceptanceEpoch())
        XCTAssertTrue(boundary.acceptsNewWork)
        XCTAssertEqual(PendantJournalSequenceAllocation.allocate(
            from: &allocator,
            poisoning: boundary
        ), 700)
    }

    @MainActor
    func testFailedAcceptedJournalPermanentlyRejectsRestartAndEveryLaterCleanClose() async {
        let boundary = PendantAcceptedWorkBoundary()
        XCTAssertTrue(boundary.enqueueJournal {
            .journalFailed("injected durable write failure")
        })

        for attempt in 0 ..< 2 {
            do {
                try await boundary.sealAndFlushAccepted()
                XCTFail("clean close \(attempt) must retain the first journal failure")
            } catch {
                XCTAssertEqual(
                    error as? PendantCentralError,
                    .journalFailed("injected durable write failure")
                )
            }
            XCTAssertFalse(boundary.beginAcceptanceEpoch())
            XCTAssertFalse(boundary.acceptsNewWork)
        }
    }

    @MainActor
    func testDisconnectBoundaryCompletesOnlyForMatchingAttemptAndTimesOutDeterministically() async {
        let sleeper = ControllableShutdownSleeper()
        let boundary = PendantDisconnectBoundary(sleeper: sleeper)
        let peripheralID = UUID()
        let attempt = boundary.arm(peripheralIdentifier: peripheralID, generation: 7)
        let wait = Task { @MainActor in
            try await boundary.wait(for: attempt, timeout: .seconds(30))
        }
        await sleeper.waitUntilSleeping()

        boundary.complete(peripheralIdentifier: UUID(), generation: 7)
        XCTAssertTrue(boundary.isArmed(for: attempt))
        boundary.complete(peripheralIdentifier: peripheralID, generation: 7)
        do {
            try await wait.value
        } catch {
            XCTFail("matching disconnect should complete: \(error)")
        }
        await sleeper.finishSleep()

        let timedOut = boundary.arm(peripheralIdentifier: peripheralID, generation: 8)
        let timeoutWait = Task { @MainActor in
            try await boundary.wait(for: timedOut, timeout: .seconds(30))
        }
        await sleeper.waitUntilSleeping()
        await sleeper.finishSleep()
        do {
            try await timeoutWait.value
            XCTFail("expected disconnect timeout")
        } catch {
            XCTAssertEqual(error as? PendantCentralError, .disconnectTimedOut)
        }
    }

    func testRejectedCallbackIdentityKeepsObservedPeripheralOutOfAuthoritativeField() {
        let current = UUID()
        let observed = UUID()

        XCTAssertEqual(
            PendantJournalIdentity.authoritativePeripheralIdentifier(current: current),
            current
        )
        XCTAssertNil(PendantJournalIdentity.authoritativePeripheralIdentifier(current: nil))
        XCTAssertEqual(
            PendantJournalIdentity.rejectedCallbackMetadata(observed: observed),
            ["observed_peripheral_identifier": observed.uuidString]
        )
    }

    @MainActor
    func testFreshStatusBoundaryRequiresPostRequestSequenceAndMatchingGeneration() async throws {
        let sleeper = ControllableShutdownSleeper()
        let boundary = PendantStorageStatusBoundary(sleeper: sleeper)
        let attempt = try boundary.arm(connectionGeneration: 11)
        let expected = StorageState(
            oldestFlashPage: 100,
            newestFlashPage: 105,
            currentStorageSession: 7,
            freeCapturePages: 1_000,
            totalCapturePages: 2_000
        )
        let wait = Task { @MainActor in
            try await boundary.wait(for: attempt, timeout: .seconds(30))
        }
        await sleeper.waitUntilSleeping()

        XCTAssertFalse(boundary.complete(
            sequence: 40,
            connectionGeneration: 11,
            state: expected
        ))
        XCTAssertTrue(boundary.markRequestIssued(
            attempt: attempt,
            requestSequence: 40
        ))
        XCTAssertFalse(boundary.complete(
            sequence: 40,
            connectionGeneration: 11,
            state: expected
        ))
        XCTAssertFalse(boundary.complete(
            sequence: 41,
            connectionGeneration: 12,
            state: expected
        ))
        XCTAssertTrue(boundary.complete(
            sequence: 41,
            connectionGeneration: 11,
            state: expected
        ))

        do {
            let received = try await wait.value
            XCTAssertEqual(received, expected)
        } catch {
            XCTFail("fresh correlated status should complete: \(error)")
        }
        await sleeper.finishSleep()

        let timedOut = try boundary.arm(connectionGeneration: 12)
        XCTAssertTrue(boundary.markRequestIssued(
            attempt: timedOut,
            requestSequence: 50
        ))
        let timeoutWait = Task { @MainActor in
            try await boundary.wait(for: timedOut, timeout: .seconds(30))
        }
        await sleeper.waitUntilSleeping()
        await sleeper.finishSleep()
        do {
            _ = try await timeoutWait.value
            XCTFail("expected bounded storage-status timeout")
        } catch {
            XCTAssertEqual(error as? PendantCentralError, .storageStatusTimedOut)
        }

        XCTAssertThrowsError(try boundary.arm(connectionGeneration: 12)) { error in
            XCTAssertEqual(error as? PendantCentralError, .storageStatusRequiresReconnect)
        }
        XCTAssertFalse(boundary.complete(
            sequence: 51,
            connectionGeneration: 12,
            state: expected
        ))

        let reconnected = try boundary.arm(connectionGeneration: 13)
        boundary.cancel(reconnected)
    }

    @MainActor
    func testOnlyPhysicallyIssuedStatusCancellationPoisonsConnectionGeneration() throws {
        let boundary = PendantStorageStatusBoundary()

        let preIssue = try boundary.arm(connectionGeneration: 20)
        boundary.cancel(preIssue)
        let issued = try boundary.arm(connectionGeneration: 20)
        XCTAssertTrue(boundary.markRequestIssued(
            attempt: issued,
            requestSequence: 100
        ))
        boundary.cancel(issued)

        XCTAssertThrowsError(try boundary.arm(connectionGeneration: 20)) { error in
            XCTAssertEqual(error as? PendantCentralError, .storageStatusRequiresReconnect)
        }
        let reconnected = try boundary.arm(connectionGeneration: 21)
        boundary.cancel(reconnected)
    }

    func testStatusPipelineRawJournalsButDoesNotTreatAudioAsStatus() async {
        let order = CentralPipelineOrderLog()
        let pipeline = PendantCallbackPipeline(
            eventSink: CentralPipelineEventSink(order: order)
        )
        let audio = completeLiveEvent(sequence: 92, messageIndex: 92, fill: 0x5C)

        let outcome = await pipeline.process(.statusNotification(audio))
        let values = await order.values()

        XCTAssertEqual(outcome, .journaled)
        XCTAssertEqual(values, ["journal:92"])
    }

    @MainActor
    func testRecordModeCutoffKeepsLiveRoutingUntilWriteCompletesThenFlushes() async {
        let writeGate = CentralAsyncGate()
        var operations: [String] = []
        let identifier = UUID()

        let transition = Task { @MainActor in
            try await PendantRecordModeCutoffSequencer.run(
                sendRecordMode: {
                    operations.append("write-started")
                    await writeGate.suspend()
                    operations.append("write-completed")
                },
                transitionTransport: { operations.append("transitioned") },
                flushAcceptedWork: { operations.append("flushed") }
            )
        }
        await writeGate.waitUntilBlocked()
        XCTAssertEqual(operations, ["write-started"])
        XCTAssertEqual(
            PendantValueCallbackRouter.route(
                isCurrentCharacteristic: true,
                hasError: false,
                isBattery: false,
                isRX: true,
                transportState: .live(identifier)
            ),
            .live
        )

        await writeGate.release()
        try? await transition.value
        XCTAssertEqual(
            operations,
            ["write-started", "write-completed", "transitioned", "flushed"]
        )
    }

    func testShutdownPlanCoversEverySubscribedState() {
        let id = UUID()
        XCTAssertEqual(
            PendantShutdownRecordModePlan.plan(transportState: .ready(id), hasDrainCoordinator: false),
            .sendRecordToFlash
        )
        XCTAssertEqual(
            PendantShutdownRecordModePlan.plan(transportState: .live(id), hasDrainCoordinator: false),
            .sendRecordToFlash
        )
        XCTAssertEqual(
            PendantShutdownRecordModePlan.plan(transportState: .live(id), hasDrainCoordinator: true),
            .releaseCoordinatorThenSendRecord
        )
        XCTAssertEqual(
            PendantShutdownRecordModePlan.plan(
                transportState: .drainingFlash(id),
                hasDrainCoordinator: true
            ),
            .stopDrainCoordinator
        )
        XCTAssertEqual(
            PendantShutdownRecordModePlan.plan(
                transportState: .drainingFlash(id),
                hasDrainCoordinator: false
            ),
            .sendRecordToFlash
        )
        XCTAssertEqual(
            PendantShutdownRecordModePlan.plan(
                transportState: .recordingToFlash(id),
                hasDrainCoordinator: false
            ),
            .alreadyRecording
        )
    }

    @MainActor
    func testDrainRestoreFailureNeverClaimsRecordingAndShutdownRetriesOnce() async throws {
        let identifier = UUID()
        let failedTerminal = FlashDrainSnapshot(
            phase: .safelyStopped(.commandFailure),
            storageState: nil,
            durableContiguousThrough: 100,
            lastAcknowledgedThrough: nil,
            isConnected: true
        )
        let confirmedTerminal = FlashDrainSnapshot(
            phase: .safelyStopped(.caughtUp),
            storageState: nil,
            durableContiguousThrough: 100,
            lastAcknowledgedThrough: nil,
            isConnected: true,
            recordModeRestored: true
        )

        XCTAssertFalse(PendantDrainRecordModeConfirmation.isConfirmed(failedTerminal))
        XCTAssertTrue(PendantDrainRecordModeConfirmation.isConfirmed(confirmedTerminal))
        XCTAssertFalse(PendantDrainRecordModeConfirmation.shouldClaimRecording(failedTerminal))
        let plan = PendantShutdownRecordModePlan.plan(
            transportState: .drainingFlash(identifier),
            hasDrainCoordinator: true
        )
        XCTAssertTrue(plan.requiresDrainRelease)
        XCTAssertTrue(plan.requiresRestorativeWrite(after: .recordModeUnconfirmed))
        XCTAssertFalse(plan.requiresRestorativeWrite(after: .recordModeConfirmed))

        var operations: [String] = []
        try await PendantShutdownSequencer.run(
            safeRecordToFlash: {
                if plan.requiresRestorativeWrite(after: .recordModeUnconfirmed) {
                    operations.append("central-restorative-write")
                }
            },
            recordFailure: { _ in operations.append("record-failed") },
            disconnectTransport: { operations.append("disconnect") },
            awaitTransportTermination: { operations.append("disconnected") },
            flushAcceptedWork: { operations.append("flushed") }
        )
        XCTAssertEqual(
            operations,
            ["central-restorative-write", "disconnect", "disconnected", "flushed"]
        )
    }

    func testGATTTreeIsCanonicalAndReplacesCharacteristicDiagnostics() {
        var tree = PendantGATTTree()
        tree.replaceServices([
            .init(uuid: "BBBB", isPrimary: false),
            .init(uuid: "aaaa", isPrimary: true),
        ])
        tree.replaceCharacteristics(
            serviceUUID: "AAAA",
            characteristics: [
                .init(uuid: "cccc", properties: [.notify]),
                .init(uuid: "BBBB", properties: [.read, .write]),
            ]
        )
        tree.replaceDescriptors(
            serviceUUID: "aaaa",
            characteristicUUID: "bbbb",
            descriptors: [.init(uuid: "2902"), .init(uuid: "2901")]
        )

        XCTAssertEqual(tree.services.map(\.uuid), ["AAAA", "BBBB"])
        XCTAssertEqual(tree.services[0].characteristics.map(\.uuid), ["BBBB", "CCCC"])
        XCTAssertEqual(tree.services[0].characteristics[0].properties, [.read, .write])
        XCTAssertEqual(
            tree.services[0].characteristics[0].descriptors.map(\.uuid),
            ["2901", "2902"]
        )
    }

    func testDescriptorCallbackGateWaitsForEveryIssuedCallbackAndRejectsStaleCompletions() {
        var callbacks = PendantPendingDiscoveryCallbacks<String>()
        callbacks.begin(["tx", "rx", "battery"])

        XCTAssertFalse(callbacks.complete("stale"))
        XCTAssertFalse(callbacks.isComplete)
        XCTAssertTrue(callbacks.complete("rx"))
        XCTAssertFalse(callbacks.isComplete)
        XCTAssertTrue(callbacks.complete("tx"))
        XCTAssertFalse(callbacks.isComplete)
        XCTAssertTrue(callbacks.complete("battery"))
        XCTAssertTrue(callbacks.isComplete)

        callbacks.begin(["new-generation"])
        XCTAssertFalse(callbacks.complete("tx"))
        XCTAssertFalse(callbacks.isComplete)
    }

    func testCanonicalGATTEvidenceRetainsDescriptorErrorsWithoutInventingDescriptors() throws {
        var tree = PendantGATTTree(services: [
            PendantGATTService(
                uuid: "AAAA",
                isPrimary: true,
                characteristics: [
                    PendantGATTCharacteristic(uuid: "BBBB", properties: [.notify]),
                ]
            ),
        ])
        tree.replaceDescriptors(
            serviceUUID: "AAAA",
            characteristicUUID: "BBBB",
            descriptors: []
        )
        let evidence = PendantGATTDiscoveryEvidence(
            tree: tree,
            callbacksComplete: true,
            errors: [
                .init(
                    stage: .descriptors,
                    serviceUUID: "aaaa",
                    characteristicUUID: "bbbb",
                    message: "fixture failure"
                ),
            ]
        )

        XCTAssertFalse(evidence.isComplete)
        XCTAssertTrue(evidence.callbacksComplete)
        XCTAssertEqual(evidence.tree.services[0].characteristics[0].descriptors, [])
        XCTAssertEqual(
            try evidence.canonicalJSONString(),
            "{\"callbacksComplete\":true,\"errors\":[{\"characteristicUUID\":\"BBBB\",\"message\":\"fixture failure\",\"serviceUUID\":\"AAAA\",\"stage\":\"descriptors\"}],\"isComplete\":false,\"tree\":{\"services\":[{\"characteristics\":[{\"descriptors\":[],\"properties\":[\"notify\"],\"uuid\":\"BBBB\"}],\"isPrimary\":true,\"uuid\":\"AAAA\"}]}}"
        )
    }

    @MainActor
    func testMissingRequiredServiceSnapshotCommitsBeforeFatalTransition() async throws {
        let order = CentralPipelineOrderLog()
        let downstream = BlockingCentralPipelineEventSink(order: order, blockedSequence: 0)
        let ordered = OrderedBLEEventSink(downstream: downstream)
        let boundary = PendantAcceptedWorkBoundary()
        let evidence = PendantGATTDiscoveryEvidence.missingRequiredService(
            tree: PendantGATTTree(services: [
                PendantGATTService(uuid: "180F", isPrimary: true),
            ]),
            requiredServiceUUID: PendantUUIDs.service
        )
        let event = BLEJournalEvent(
            sequence: 0,
            kind: .modeTransition,
            monotonicNanoseconds: 0,
            wallMilliseconds: 0,
            message: "canonical GATT snapshot",
            metadata: [
                "observation": "gatt_snapshot",
                "snapshot": try evidence.canonicalJSONString(),
            ]
        )
        var transportState = "discovering"

        XCTAssertTrue(boundary.enqueueEvidenceTransition(
            event: event,
            sink: ordered,
            transition: { transportState = "fatal" },
            recordFailure: { _ in transportState = "evidence-failed" }
        ))
        await downstream.waitUntilBlockedJournalStarted()

        XCTAssertFalse(evidence.isComplete)
        XCTAssertEqual(evidence.errors.map(\.stage), [.services])
        XCTAssertEqual(transportState, "discovering")
        await downstream.releaseBlockedJournal()
        try await boundary.flushAccepted()
        let committedOrder = await order.values()
        XCTAssertEqual(committedOrder, ["journal:0"])
        XCTAssertEqual(transportState, "fatal")
    }

    func testScanEvidenceRecordsExactFilterDuplicatePolicyAndEmptyStopCount() {
        var evidence = PendantScanEvidence()

        let start = evidence.start(serviceUUID: PendantUUIDs.service, allowsDuplicates: false)
        let stop = evidence.stop()

        XCTAssertEqual(start.kind, .modeTransition)
        XCTAssertEqual(start.message, "known-service scan started")
        XCTAssertEqual(start.metadata, [
            "allows_duplicates": "false",
            "observation": "scan_start",
            "service_filter": PendantUUIDs.service,
        ])
        XCTAssertEqual(stop?.kind, .modeTransition)
        XCTAssertEqual(stop?.message, "known-service scan stopped")
        XCTAssertEqual(stop?.metadata, [
            "discovery_count": "0",
            "observation": "scan_stop",
        ])
    }

    func testBluetoothObservationIsNormalJournalEvidence() {
        let evidence = PendantBluetoothEvidence.observation(
            authorization: .allowed,
            state: .poweredOn
        )

        XCTAssertEqual(evidence.kind, .modeTransition)
        XCTAssertEqual(evidence.message, "CoreBluetooth authorization/radio observation")
        XCTAssertEqual(evidence.metadata, [
            "authorization": "allowed",
            "observation": "bluetooth_state",
            "radio_state": "poweredOn",
        ])
    }

    func testRXSubscriptionEvidenceClassifiesSuccessAndFailureBeforeTransportTransition() {
        let success = PendantRXSubscriptionEvidence.observation(
            serviceUUID: "aaaa",
            characteristicUUID: "bbbb",
            isNotifying: true,
            errorDescription: nil
        )
        let failure = PendantRXSubscriptionEvidence.observation(
            serviceUUID: "aaaa",
            characteristicUUID: "bbbb",
            isNotifying: false,
            errorDescription: "fixture failure"
        )

        XCTAssertEqual(success.kind, .modeTransition)
        XCTAssertEqual(success.message, "RX subscription succeeded")
        XCTAssertEqual(success.metadata, [
            "characteristic_uuid": "BBBB",
            "is_notifying": "true",
            "observation": "rx_subscription",
            "result": "success",
            "service_uuid": "AAAA",
        ])
        XCTAssertEqual(failure.kind, .transportError)
        XCTAssertEqual(failure.message, "RX subscription failed")
        XCTAssertEqual(failure.metadata, [
            "characteristic_uuid": "BBBB",
            "error": "fixture failure",
            "is_notifying": "false",
            "observation": "rx_subscription",
            "result": "failure",
            "service_uuid": "AAAA",
        ])
    }

    @MainActor
    func testRXSubscriptionTransitionWaitsForDurableEvidenceCommit() async throws {
        let order = CentralPipelineOrderLog()
        let downstream = BlockingCentralPipelineEventSink(order: order, blockedSequence: 0)
        let ordered = OrderedBLEEventSink(downstream: downstream)
        let boundary = PendantAcceptedWorkBoundary()
        let evidence = PendantRXSubscriptionEvidence.observation(
            serviceUUID: PendantUUIDs.service,
            characteristicUUID: PendantUUIDs.rx,
            isNotifying: true,
            errorDescription: nil
        )
        let event = journalEvent(sequence: 0, kind: evidence.kind)
        var isReady = false

        XCTAssertTrue(boundary.enqueueEvidenceTransition(
            event: event,
            sink: ordered,
            transition: { isReady = true },
            recordFailure: { _ in }
        ))
        await downstream.waitUntilBlockedJournalStarted()

        XCTAssertFalse(isReady)
        await downstream.releaseBlockedJournal()
        try await boundary.flushAccepted()
        let committedOrder = await order.values()
        XCTAssertEqual(committedOrder, ["journal:0"])
        XCTAssertTrue(isReady)
    }

    @MainActor
    func testRXSubscriptionJournalFailurePreventsTransitionAndPoisonsBoundary() async {
        let ordered = OrderedBLEEventSink(downstream: FailingCentralPipelineEventSink())
        let boundary = PendantAcceptedWorkBoundary()
        let evidence = PendantRXSubscriptionEvidence.observation(
            serviceUUID: PendantUUIDs.service,
            characteristicUUID: PendantUUIDs.rx,
            isNotifying: true,
            errorDescription: nil
        )
        var isReady = false
        var recordedFailure: PendantCentralError?

        XCTAssertTrue(boundary.enqueueEvidenceTransition(
            event: journalEvent(sequence: 0, kind: evidence.kind),
            sink: ordered,
            transition: { isReady = true },
            recordFailure: { recordedFailure = $0 }
        ))

        do {
            try await boundary.sealAndFlushAccepted()
            XCTFail("expected durable evidence failure")
        } catch {
            XCTAssertEqual(error as? PendantCentralError, recordedFailure)
        }
        XCTAssertFalse(isReady)
        XCTAssertNotNil(recordedFailure)
        XCTAssertFalse(boundary.beginAcceptanceEpoch())
    }

    func testLivePipelineJournalsRawNotificationBeforeDeliveringFrames() async throws {
        let order = CentralPipelineOrderLog()
        let sink = CentralPipelineEventSink(order: order)
        let liveSink = CentralPipelineLiveSink(order: order)
        let pipeline = PendantCallbackPipeline(eventSink: sink, liveFrameSink: liveSink)
        let frame = FixtureBuilder.opusFrame(fill: 0x6A)
        let payload = FixtureBuilder.livePayload(field4Values: [frame])
        let notification = FixtureBuilder.notifications(messageIndex: 9, payload: payload, cuts: [4])[0]
        let event = BLEJournalEvent(
            sequence: 17,
            kind: .notification,
            monotonicNanoseconds: 100,
            wallMilliseconds: 200,
            characteristicUUID: PendantUUIDs.rx,
            payload: notification
        )

        let first = await pipeline.process(.liveNotification(event))
        XCTAssertEqual(first, .liveWaiting(received: 1, expected: 2))

        let secondEvent = BLEJournalEvent(
            sequence: 18,
            kind: .notification,
            monotonicNanoseconds: 101,
            wallMilliseconds: 201,
            characteristicUUID: PendantUUIDs.rx,
            payload: FixtureBuilder.notifications(messageIndex: 9, payload: payload, cuts: [4])[1]
        )
        let second = await pipeline.process(.liveNotification(secondEvent))
        let orderValues = await order.values()

        XCTAssertEqual(second, .liveFrames(count: 1, bytes: frame.count))
        XCTAssertEqual(orderValues, ["journal:17", "journal:18", "frames:18:1"])
    }

    func testLivePipelineDecodesInterleavedStorageStatusWithoutLosingAudio() async {
        let order = CentralPipelineOrderLog()
        let pipeline = PendantCallbackPipeline(
            eventSink: CentralPipelineEventSink(order: order),
            liveFrameSink: CentralPipelineLiveSink(order: order)
        )
        let first = completeLiveEvent(sequence: 80, messageIndex: 80, fill: 0x40)
        let status = integrationStatusEvent(sequence: 81, oldest: 100, newest: 102)
        let second = completeLiveEvent(sequence: 82, messageIndex: 82, fill: 0x42)

        let firstOutcome = await pipeline.process(.liveNotification(first))
        XCTAssertEqual(firstOutcome, .liveFrames(count: 1, bytes: 40))
        let statusOutcome = await pipeline.process(.liveNotification(status))
        XCTAssertEqual(
            statusOutcome,
            .storageState(
                sequence: 81,
                state: StorageState(
                    oldestFlashPage: 100,
                    newestFlashPage: 102,
                    currentStorageSession: 7,
                    freeCapturePages: 1_997,
                    totalCapturePages: 2_000
                )
            )
        )
        let secondOutcome = await pipeline.process(.liveNotification(second))
        XCTAssertEqual(secondOutcome, .liveFrames(count: 1, bytes: 40))
    }

    func testLivePipelineJournalsRepeatedIndexlessRequestResponsesWithoutPoisoningAudio() async {
        let order = CentralPipelineOrderLog()
        let pipeline = PendantCallbackPipeline(
            eventSink: CentralPipelineEventSink(order: order),
            liveFrameSink: CentralPipelineLiveSink(order: order)
        )
        let firstResponse = BLEJournalEvent(
            sequence: 90,
            kind: .notification,
            monotonicNanoseconds: 90,
            wallMilliseconds: 90,
            characteristicUUID: PendantUUIDs.rx,
            payload: Data([0x18, 0x01, 0x22, 0x04, 0x32, 0x02, 0x08, 0x01])
        )
        let secondResponse = BLEJournalEvent(
            sequence: 91,
            kind: .notification,
            monotonicNanoseconds: 91,
            wallMilliseconds: 91,
            characteristicUUID: PendantUUIDs.rx,
            payload: Data([0x18, 0x01, 0x22, 0x04, 0x32, 0x02, 0x08, 0x02])
        )

        let firstOutcome = await pipeline.process(.liveNotification(firstResponse))
        let secondOutcome = await pipeline.process(.liveNotification(secondResponse))
        XCTAssertEqual(firstOutcome, .journaled)
        XCTAssertEqual(secondOutcome, .journaled)

        let audio = completeLiveEvent(sequence: 92, messageIndex: 92, fill: 0x5C)
        let audioOutcome = await pipeline.process(.liveNotification(audio))
        let orderValues = await order.values()
        XCTAssertEqual(audioOutcome, .liveFrames(count: 1, bytes: 40))
        XCTAssertEqual(orderValues, ["journal:90", "journal:91", "journal:92", "frames:92:1"])
    }

    func testStatusPipelineJournalsIndexlessRequestResponse() async {
        let order = CentralPipelineOrderLog()
        let pipeline = PendantCallbackPipeline(eventSink: CentralPipelineEventSink(order: order))
        let response = BLEJournalEvent(
            sequence: 93,
            kind: .notification,
            monotonicNanoseconds: 93,
            wallMilliseconds: 93,
            characteristicUUID: PendantUUIDs.rx,
            payload: Data([0x18, 0x01, 0x22, 0x04, 0x32, 0x02, 0x08, 0x08])
        )

        let outcome = await pipeline.process(.statusNotification(response))
        let orderValues = await order.values()
        XCTAssertEqual(outcome, .journaled)
        XCTAssertEqual(orderValues, ["journal:93"])
    }

    func testLivePipelineAcceptsReusedSingletonTelemetryIndex() async {
        let order = CentralPipelineOrderLog()
        let pipeline = PendantCallbackPipeline(eventSink: CentralPipelineEventSink(order: order))
        let first = BLEJournalEvent(
            sequence: 94,
            kind: .notification,
            monotonicNanoseconds: 94,
            wallMilliseconds: 94,
            characteristicUUID: PendantUUIDs.rx,
            payload: FixtureBuilder.notification(BLEFragment(
                messageIndex: 7,
                sequence: 0,
                fragmentCount: 1,
                payload: Data([0x3A, 0x02, 0x08, 0x01])
            ))
        )
        let second = BLEJournalEvent(
            sequence: 95,
            kind: .notification,
            monotonicNanoseconds: 95,
            wallMilliseconds: 95,
            characteristicUUID: PendantUUIDs.rx,
            payload: FixtureBuilder.notification(BLEFragment(
                messageIndex: 7,
                sequence: 0,
                fragmentCount: 1,
                payload: Data([0x3A, 0x02, 0x08, 0x02])
            ))
        )

        let firstOutcome = await pipeline.process(.liveNotification(first))
        let secondOutcome = await pipeline.process(.liveNotification(second))
        XCTAssertEqual(firstOutcome, .liveFrames(count: 0, bytes: 0))
        XCTAssertEqual(secondOutcome, .liveFrames(count: 0, bytes: 0))
    }

    func testMalformedLiveNotificationIsStillJournaledBeforeParseFailure() async {
        let order = CentralPipelineOrderLog()
        let sink = CentralPipelineEventSink(order: order)
        let pipeline = PendantCallbackPipeline(eventSink: sink)
        let event = BLEJournalEvent(
            sequence: 31,
            kind: .notification,
            monotonicNanoseconds: 300,
            wallMilliseconds: 400,
            characteristicUUID: PendantUUIDs.rx,
            payload: Data([0x08])
        )

        let outcome = await pipeline.process(.liveNotification(event))
        let orderValues = await order.values()

        guard case .failure(.notificationDecodeFailed) = outcome else {
            return XCTFail("expected a decode failure, got \(outcome)")
        }
        XCTAssertEqual(orderValues, ["journal:31"])
    }

    func testConcurrentPipelineSubmissionsRemainFIFOAcrossJournalSuspension() async {
        let order = CentralPipelineOrderLog()
        let sink = BlockingCentralPipelineEventSink(order: order, blockedSequence: 41)
        let liveSink = CentralPipelineLiveSink(order: order)
        let pipeline = PendantCallbackPipeline(eventSink: sink, liveFrameSink: liveSink)
        let first = completeLiveEvent(sequence: 41, messageIndex: 41, fill: 0x41)
        let second = completeLiveEvent(sequence: 42, messageIndex: 42, fill: 0x42)

        let firstTask = Task { await pipeline.process(.liveNotification(first)) }
        await sink.waitUntilBlockedJournalStarted()
        let secondTask = Task { await pipeline.process(.liveNotification(second)) }
        await pipeline.waitUntilQueuedActionCount(atLeast: 1)
        await sink.releaseBlockedJournal()

        _ = await firstTask.value
        _ = await secondTask.value
        let orderValues = await order.values()
        XCTAssertEqual(
            orderValues,
            ["journal:41", "frames:41:1", "journal:42", "frames:42:1"]
        )
    }

    func testQueuedDrainNotificationKeepsCoordinatorAssociationAcrossReplacement() async {
        let pipelineOrder = CentralPipelineOrderLog()
        let pipelineSink = BlockingCentralPipelineEventSink(
            order: pipelineOrder,
            blockedSequence: 50
        )
        let oldOrder = CentralPipelineOrderLog()
        let newOrder = CentralPipelineOrderLog()
        let sender = CentralNoopCommandSender()
        let oldCoordinator = FlashDrainCoordinator(
            acknowledgementMode: .disabled,
            commandSender: sender,
            eventSink: CentralPipelineEventSink(order: oldOrder)
        )
        let newCoordinator = FlashDrainCoordinator(
            acknowledgementMode: .disabled,
            commandSender: sender,
            eventSink: CentralPipelineEventSink(order: newOrder)
        )
        let pipeline = PendantCallbackPipeline(eventSink: pipelineSink)
        await pipeline.installDrainCoordinator(oldCoordinator)
        let blockerEvent = journalEvent(sequence: 50, kind: .transportError)
        let oldDrainEvent = journalEvent(sequence: 51)

        let blocker = Task {
            await pipeline.process(.journal(blockerEvent))
        }
        await pipelineSink.waitUntilBlockedJournalStarted()
        let oldDrain = Task {
            await pipeline.process(.drainNotification(oldDrainEvent))
        }
        await pipeline.waitUntilQueuedActionCount(atLeast: 1)
        let installNew = Task { await pipeline.installDrainCoordinator(newCoordinator) }
        await pipeline.waitUntilQueuedActionCount(atLeast: 2)
        await pipelineSink.releaseBlockedJournal()

        _ = await blocker.value
        _ = await oldDrain.value
        await installNew.value
        _ = await pipeline.process(.drainNotification(journalEvent(sequence: 52)))

        let oldValues = await oldOrder.values()
        let newValues = await newOrder.values()
        XCTAssertEqual(oldValues, ["journal:51"])
        XCTAssertEqual(newValues, ["journal:52"])
    }

    func testJournalSequencerPreventsQueuedNotificationAndWriteFromOvertakingBlockedDrain() async throws {
        let order = CentralPipelineOrderLog()
        let downstream = BlockingCentralPipelineEventSink(order: order, blockedSequence: 60)
        let ordered = OrderedBLEEventSink(downstream: downstream, initialSequence: 60)
        let drain = journalEvent(sequence: 60)
        let queuedNotification = journalEvent(sequence: 61)
        let responseWrite = BLEJournalEvent(
            sequence: 62,
            kind: .writeRequested,
            monotonicNanoseconds: 62,
            wallMilliseconds: 62,
            characteristicUUID: PendantUUIDs.tx,
            payload: Data([0xAA])
        )

        let drainTask = Task { try await ordered.journal(drain) }
        await downstream.waitUntilBlockedJournalStarted()
        let notificationTask = Task { try await ordered.journal(queuedNotification) }
        await ordered.waitUntilBuffered(sequence: 61)
        let writeTask = Task { try await ordered.journal(responseWrite) }
        await ordered.waitUntilBuffered(sequence: 62)
        let blockedValues = await order.values()
        XCTAssertEqual(blockedValues, ["journal:60"])

        await downstream.releaseBlockedJournal()
        try await drainTask.value
        try await notificationTask.value
        try await writeTask.value
        let values = await order.values()
        XCTAssertEqual(values, ["journal:60", "journal:61", "journal:62"])
    }

    @MainActor
    func testAllocatedWriteCompletionJournalsBeforeStaleStateIsRejectedAndSealFlushes() async throws {
        let order = CentralPipelineOrderLog()
        let ordered = OrderedBLEEventSink(
            downstream: CentralPipelineEventSink(order: order),
            initialSequence: 80
        )
        let boundary = PendantAcceptedWorkBoundary()
        let completion = BLEJournalEvent(
            sequence: 80,
            kind: .writeCompleted,
            monotonicNanoseconds: 80,
            wallMilliseconds: 80,
            characteristicUUID: PendantUUIDs.tx,
            payload: Data([0x80])
        )
        let disconnect = journalEvent(sequence: 81, kind: .disconnected)
        var staleStateMutationRan = false

        await PendantAllocatedWriteCompletionFinalizer.run(
            event: completion,
            journal: { event in
                do {
                    try await ordered.journal(event)
                    return true
                } catch {
                    return false
                }
            },
            isCurrentCompletion: { false },
            applyCurrentCompletion: { _ in staleStateMutationRan = true }
        )

        var journalOrder = await order.values()
        XCTAssertEqual(journalOrder, ["journal:80"])
        XCTAssertFalse(staleStateMutationRan)
        XCTAssertTrue(boundary.enqueueJournal {
            do {
                try await ordered.journal(disconnect)
                return nil
            } catch {
                return .journalFailed(String(describing: error))
            }
        })

        try await boundary.sealAndFlushAccepted()
        journalOrder = await order.values()
        XCTAssertEqual(journalOrder, ["journal:80", "journal:81"])
    }

    func testCoordinatorAcknowledgementWriteCannotOvertakeQueuedRawNotification() async throws {
        let decisionGate = CentralAsyncGate()
        let downstream = CoordinatorIntegrationSink(decisionGate: decisionGate)
        let ordered = OrderedBLEEventSink(downstream: downstream)
        let sender = JournalingCoordinatorCommandSender(eventSink: ordered, acknowledgementSequence: 3)
        let coordinator = FlashDrainCoordinator(
            acknowledgementMode: .safeAutomatic,
            commandSender: sender,
            eventSink: ordered
        )
        let pipeline = PendantCallbackPipeline(eventSink: ordered)
        await pipeline.installDrainCoordinator(coordinator)
        await coordinator.start()

        let status = integrationStatusEvent(sequence: 0, oldest: 100, newest: 100)
        try await ordered.journalExpectingReplay(status)
        _ = await pipeline.process(.drainNotification(status))

        let page = integrationPageEvent(sequence: 1, pageIndex: 100)
        try await ordered.journalExpectingReplay(page)
        let pageTask = Task { await pipeline.process(.drainNotification(page)) }
        await decisionGate.waitUntilBlocked()

        let queued = journalEvent(sequence: 2)
        let queuedJournal = Task { try await ordered.journalExpectingReplay(queued) }
        await downstream.waitUntilJournaled(sequence: 2)
        let queuedDecode = Task { await pipeline.process(.drainNotification(queued)) }
        await pipeline.waitUntilQueuedActionCount(atLeast: 1)
        await decisionGate.release()

        _ = await pageTask.value
        try await queuedJournal.value
        _ = await queuedDecode.value
        let sequences = await downstream.journalSequences()
        XCTAssertEqual(sequences, [0, 1, 2, 3])
    }

    func testJournalSequencerRejectsConflictingReplayBelowCommittedWatermark() async throws {
        let order = CentralPipelineOrderLog()
        let downstream = CentralPipelineEventSink(order: order)
        let ordered = OrderedBLEEventSink(downstream: downstream, initialSequence: 70)
        let original = journalEvent(sequence: 70)
        try await ordered.journalExpectingReplay(original)

        let conflicting = BLEJournalEvent(
            sequence: 70,
            kind: .notification,
            monotonicNanoseconds: 70,
            wallMilliseconds: 70,
            characteristicUUID: PendantUUIDs.rx,
            payload: Data([0xFF])
        )
        do {
            try await ordered.journal(conflicting)
            XCTFail("expected conflicting replay to be rejected")
        } catch {
            XCTAssertEqual(error as? OrderedJournalError, .conflictingSequence(70))
        }
        try await ordered.journal(original)
    }

    func testPrejournalReplayIdentitySurvivesMoreThan256QueuedCallbacks() async throws {
        let order = CentralPipelineOrderLog()
        let downstream = CentralPipelineEventSink(order: order)
        let ordered = OrderedBLEEventSink(downstream: downstream, initialSequence: 1_000)
        var first: BLEJournalEvent?
        for sequence in UInt64(1_000) ..< UInt64(1_300) {
            let event = journalEvent(sequence: sequence)
            if first == nil { first = event }
            try await ordered.journalExpectingReplay(event)
        }

        try await ordered.journal(try XCTUnwrap(first))
    }

    func testMaximumJournalSequenceAllowsOnlyItsExpectedReplay() async throws {
        let order = CentralPipelineOrderLog()
        let ordered = OrderedBLEEventSink(
            downstream: CentralPipelineEventSink(order: order),
            initialSequence: UInt64.max
        )
        let maximum = journalEvent(sequence: UInt64.max)
        try await ordered.journalExpectingReplay(maximum)
        try await ordered.journal(maximum)

        do {
            try await ordered.journal(maximum)
            XCTFail("expected journal exhaustion after the single retained replay")
        } catch {
            XCTAssertEqual(
                error as? OrderedJournalError,
                .downstreamFailed("journal sequence exhausted")
            )
        }
    }

    func testAuthorizedCleanupBuildsOnlyTheExactResponseRequiredAcknowledgement() throws {
        let authorization = try cleanupAuthorization(lastPage: 112)

        let request = try PendantAuthorizedCleanupWrite.request(
            authorization: authorization,
            connectedPeripheralIdentifier: authorization.peripheralIdentifier
        )

        XCTAssertEqual(request.command, .acknowledgeProcessedPages(upToIndex: 112))
        XCTAssertEqual(request.requirement, .responseRequired)
        XCTAssertEqual(request.journalPolicy, .journalRequired)
    }

    func testAuthorizedCleanupRejectsWrongPeripheralBeforeProducingAWrite() throws {
        let authorization = try cleanupAuthorization(lastPage: 112)
        let foreignIdentifier = UUID(
            uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
        )!

        XCTAssertThrowsError(try PendantAuthorizedCleanupWrite.request(
            authorization: authorization,
            connectedPeripheralIdentifier: foreignIdentifier
        )) { error in
            XCTAssertEqual(
                error as? PendantCentralError,
                .peripheralMismatch(
                    expected: authorization.peripheralIdentifier,
                    connected: foreignIdentifier
                )
            )
        }
    }

    func testAuthorizedCleanupJournalFailureAbortsBeforePhysicalIssue() async throws {
        let authorization = try cleanupAuthorization(lastPage: 112)
        let request = try PendantAuthorizedCleanupWrite.request(
            authorization: authorization,
            connectedPeripheralIdentifier: authorization.peripheralIdentifier
        )
        let sink = WriteOrchestratorJournalSink(acceptsEvents: false)
        var orchestrator = PendantWriteOrchestrator(policy: request.journalPolicy)

        let action = await orchestrator.beginRequest(
            event: writeRequestEvent(sequence: 5_000),
            canIssueNow: true,
            journal: { event in await sink.record(event) }
        )

        XCTAssertEqual(action, .abort(.journalFailed("write request was not journaled")))
    }

    @MainActor
    func testVerifiedCleanupDisconnectHasNoRestorativeWriteStep() async throws {
        var effects: [String] = []

        try await PendantCleanupDisconnectSequencer.run(
            disconnectTransport: { effects.append("disconnect") },
            awaitTransportTermination: { effects.append("await disconnect") },
            flushAcceptedWork: { effects.append("flush journal") }
        )

        XCTAssertEqual(effects, ["disconnect", "await disconnect", "flush journal"])
    }

    func testRequiredPeripheralDiscoveryRejectsForeignServiceMatch() {
        let required = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let foreign = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!

        XCTAssertTrue(PendantPeripheralDiscoveryGate.accepts(
            requiredPeripheralIdentifier: required,
            discoveredPeripheralIdentifier: required
        ))
        XCTAssertFalse(PendantPeripheralDiscoveryGate.accepts(
            requiredPeripheralIdentifier: required,
            discoveredPeripheralIdentifier: foreign
        ))
        XCTAssertTrue(PendantPeripheralDiscoveryGate.accepts(
            requiredPeripheralIdentifier: nil,
            discoveredPeripheralIdentifier: foreign
        ))
    }

    func testUntargetedStatusProbeLocksTheFirstDiscoveredPeripheral() throws {
        let discovered = try XCTUnwrap(
            UUID(uuidString: "11111111-2222-3333-4444-555555555555")
        )
        let foreign = try XCTUnwrap(
            UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")
        )

        XCTAssertEqual(
            PendantStatusProbeTargetPolicy.select(
                requiredPeripheralIdentifier: nil,
                selectedPeripheralIdentifier: nil,
                discoveredPeripheralIdentifier: discovered
            ),
            discovered
        )
        XCTAssertNil(PendantStatusProbeTargetPolicy.select(
            requiredPeripheralIdentifier: nil,
            selectedPeripheralIdentifier: discovered,
            discoveredPeripheralIdentifier: foreign
        ))
    }

    func testUntargetedStatusProbeTeardownAcceptsOnlyItsSelectedPeripheral() throws {
        let discovered = try XCTUnwrap(
            UUID(uuidString: "11111111-2222-3333-4444-555555555555")
        )
        let foreign = try XCTUnwrap(
            UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")
        )

        XCTAssertTrue(PendantStatusProbeTargetPolicy.permitsTeardown(
            requiredPeripheralIdentifier: nil,
            selectedPeripheralIdentifier: nil,
            expectedPeripheralIdentifier: nil
        ))
        XCTAssertTrue(PendantStatusProbeTargetPolicy.permitsTeardown(
            requiredPeripheralIdentifier: nil,
            selectedPeripheralIdentifier: discovered,
            expectedPeripheralIdentifier: discovered
        ))
        XCTAssertFalse(PendantStatusProbeTargetPolicy.permitsTeardown(
            requiredPeripheralIdentifier: nil,
            selectedPeripheralIdentifier: discovered,
            expectedPeripheralIdentifier: foreign
        ))
    }

    private func cleanupAuthorization(
        lastPage: Int
    ) throws -> VerifiedPendantCleanupAuthorization {
        let peripheralIdentifier = UUID(
            uuidString: "11111111-2222-3333-4444-555555555555"
        )!
        let count = lastPage - 99
        let storageState = StorageState(
            oldestFlashPage: 100,
            newestFlashPage: lastPage,
            currentStorageSession: 7,
            freeCapturePages: 2_000 - count,
            totalCapturePages: 2_000
        )
        let sourceKeys = [String(repeating: "a", count: 64)]
        return VerifiedPendantCleanupAuthorization(
            captureID: UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!,
            peripheralIdentifier: peripheralIdentifier,
            originalStorageState: storageState,
            resolvedPageRange: try StoragePageRange(resolving: storageState),
            orderedSourceKeys: sourceKeys,
            receiptGroupingVersion: .physicalSessionsV2,
            currentOrderedSourceKeys: sourceKeys
        )
    }

    private func completeLiveEvent(
        sequence: UInt64,
        messageIndex: UInt64,
        fill: UInt8
    ) -> BLEJournalEvent {
        let frame = FixtureBuilder.opusFrame(fill: fill)
        let payload = FixtureBuilder.livePayload(field4Values: [frame])
        return BLEJournalEvent(
            sequence: sequence,
            kind: .notification,
            monotonicNanoseconds: sequence,
            wallMilliseconds: Int64(sequence),
            characteristicUUID: PendantUUIDs.rx,
            payload: FixtureBuilder.notifications(
                messageIndex: messageIndex,
                payload: payload,
                cuts: []
            )[0]
        )
    }

    private func journalEvent(
        sequence: UInt64,
        kind: BLEJournalEventKind = .notification
    ) -> BLEJournalEvent {
        BLEJournalEvent(
            sequence: sequence,
            kind: kind,
            monotonicNanoseconds: sequence,
            wallMilliseconds: Int64(clamping: sequence),
            characteristicUUID: PendantUUIDs.rx,
            payload: Data([0x08])
        )
    }

    private func writeRequestEvent(sequence: UInt64) -> BLEJournalEvent {
        BLEJournalEvent(
            sequence: sequence,
            kind: .writeRequested,
            monotonicNanoseconds: sequence,
            wallMilliseconds: Int64(clamping: sequence),
            characteristicUUID: PendantUUIDs.tx,
            payload: Data([0x01])
        )
    }

    private func integrationStatusEvent(
        sequence: UInt64,
        oldest: UInt64,
        newest: UInt64
    ) -> BLEJournalEvent {
        let inclusiveUsedPages = newest >= oldest ? newest - oldest + 1 : 0
        var storage = WireWriter()
        try! storage.appendVarint(fieldNumber: 1, value: oldest)
        try! storage.appendVarint(fieldNumber: 2, value: newest)
        try! storage.appendVarint(fieldNumber: 3, value: 7)
        try! storage.appendVarint(fieldNumber: 4, value: 2_000 - inclusiveUsedPages)
        try! storage.appendVarint(fieldNumber: 5, value: 2_000)
        var status = WireWriter()
        try! status.appendBytes(fieldNumber: 5, value: storage.data)
        var payload = WireWriter()
        try! payload.appendBytes(fieldNumber: 5, value: status.data)
        return integrationNotification(
            sequence: sequence,
            payload: FixtureBuilder.notification(BLEFragment(
                messageIndex: sequence,
                sequence: 0,
                fragmentCount: 1,
                payload: payload.data
            ))
        )
    }

    private func integrationPageEvent(sequence: UInt64, pageIndex: UInt64) -> BLEJournalEvent {
        let pageData = FixtureBuilder.flashPage(
            timestampMilliseconds: 1_750_000_000_000,
            audioContainers: nil,
            didStopSession: true
        )
        let payload = FixtureBuilder.pendantPayload(storageBuffers: [
            FixtureBuilder.storageBuffer(
                index: pageIndex,
                session: 7,
                sequence: 0,
                pageData: pageData
            ),
        ])
        return integrationNotification(
            sequence: sequence,
            payload: FixtureBuilder.notification(BLEFragment(
                messageIndex: sequence,
                sequence: 0,
                fragmentCount: 1,
                payload: payload
            ))
        )
    }

    private func integrationNotification(sequence: UInt64, payload: Data) -> BLEJournalEvent {
        BLEJournalEvent(
            sequence: sequence,
            kind: .notification,
            monotonicNanoseconds: sequence,
            wallMilliseconds: Int64(clamping: sequence),
            characteristicUUID: PendantUUIDs.rx,
            payload: payload
        )
    }
}

@MainActor
private final class PublishedDrainAssociationProbe {
    @Published var snapshot = PendantCentralSnapshot(hasActiveDrainAssociation: true)
}

private actor WriteOrchestratorJournalSink {
    private let acceptsEvents: Bool
    private(set) var events: [BLEJournalEvent] = []

    init(acceptsEvents: Bool = true) {
        self.acceptsEvents = acceptsEvents
    }

    func record(_ event: BLEJournalEvent) -> Bool {
        events.append(event)
        return acceptsEvents
    }
}

private actor CentralPipelineOrderLog {
    private var entries: [String] = []

    func append(_ entry: String) {
        entries.append(entry)
    }

    func values() -> [String] {
        entries
    }
}

private actor CentralPipelineEventSink: BLEEventSink {
    let order: CentralPipelineOrderLog

    init(order: CentralPipelineOrderLog) {
        self.order = order
    }

    func journal(_ event: BLEJournalEvent) async throws {
        await order.append("journal:\(event.sequence)")
    }

    func prepareFlashDrain(storageState _: StorageState) async throws {}

    func persist(page _: FlashPage) async throws -> PageCommit {
        throw CentralPipelineTestError.unexpectedCall
    }

    func acknowledgementDecision(
        mode _: AcknowledgementMode,
        manualThrough _: Int?
    ) async -> AcknowledgementDecision {
        .none(reason: "not used")
    }

    func markAcknowledgementSent(upToIndex _: Int) async throws {
        throw CentralPipelineTestError.unexpectedCall
    }
}

private actor CentralPipelineLiveSink: PendantLiveFrameSink {
    let order: CentralPipelineOrderLog

    init(order: CentralPipelineOrderLog) {
        self.order = order
    }

    func receive(frames: [Data], sourceSequence: UInt64) async throws {
        await order.append("frames:\(sourceSequence):\(frames.count)")
    }
}

private actor BlockingCentralPipelineEventSink: BLEEventSink {
    let order: CentralPipelineOrderLog
    let blockedSequence: UInt64
    private var blockContinuation: CheckedContinuation<Void, Never>?
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var didStartBlockedJournal = false

    init(order: CentralPipelineOrderLog, blockedSequence: UInt64) {
        self.order = order
        self.blockedSequence = blockedSequence
    }

    func journal(_ event: BLEJournalEvent) async throws {
        await order.append("journal:\(event.sequence)")
        guard event.sequence == blockedSequence else { return }
        didStartBlockedJournal = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        await withCheckedContinuation { continuation in
            blockContinuation = continuation
        }
    }

    func prepareFlashDrain(storageState _: StorageState) async throws {}

    func waitUntilBlockedJournalStarted() async {
        if didStartBlockedJournal { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func releaseBlockedJournal() {
        blockContinuation?.resume()
        blockContinuation = nil
    }

    func persist(page _: FlashPage) async throws -> PageCommit {
        throw CentralPipelineTestError.unexpectedCall
    }

    func acknowledgementDecision(
        mode _: AcknowledgementMode,
        manualThrough _: Int?
    ) async -> AcknowledgementDecision {
        .none(reason: "not used")
    }

    func markAcknowledgementSent(upToIndex _: Int) async throws {
        throw CentralPipelineTestError.unexpectedCall
    }
}

private actor FailingCentralPipelineEventSink: BLEEventSink {
    func journal(_: BLEJournalEvent) async throws {
        throw CentralPipelineTestError.injected
    }

    func prepareFlashDrain(storageState _: StorageState) async throws {}

    func persist(page _: FlashPage) async throws -> PageCommit {
        throw CentralPipelineTestError.unexpectedCall
    }

    func acknowledgementDecision(
        mode _: AcknowledgementMode,
        manualThrough _: Int?
    ) async -> AcknowledgementDecision {
        .none(reason: "not used")
    }

    func markAcknowledgementSent(upToIndex _: Int) async throws {
        throw CentralPipelineTestError.unexpectedCall
    }
}

private enum CentralPipelineTestError: Error {
    case injected
    case unexpectedCall
}

private actor SequencedDrainSnapshotProvider: PendantDrainSnapshotProviding {
    private var snapshots: [FlashDrainSnapshot]

    init(_ snapshots: [FlashDrainSnapshot]) {
        self.snapshots = snapshots
    }

    func currentDrainSnapshot() -> FlashDrainSnapshot {
        guard snapshots.count > 1 else {
            return snapshots[0]
        }
        return snapshots.removeFirst()
    }
}

private struct ImmediateDrainObservationSleeper: PendantDrainObservationSleeping {
    func sleep(for _: Duration) async throws {}
}

@MainActor
private final class CentralSnapshotCounter {
    private var values: [PendantCentralSnapshot] = []

    var count: Int { values.count }

    func append(_ snapshot: PendantCentralSnapshot) {
        values.append(snapshot)
    }

    func reset() {
        values.removeAll()
    }
}

private actor CentralNoopCommandSender: PendantCommandSending {
    var canSendWithResponse: Bool { true }

    func send(
        _: PendantCommand,
        requiring _: PendantWriteRequirement
    ) async throws {}
}

private actor JournalingCoordinatorCommandSender: PendantCommandSending {
    let canSendWithResponse = true
    private let eventSink: OrderedBLEEventSink
    private let acknowledgementSequence: UInt64

    init(eventSink: OrderedBLEEventSink, acknowledgementSequence: UInt64) {
        self.eventSink = eventSink
        self.acknowledgementSequence = acknowledgementSequence
    }

    func send(
        _ command: PendantCommand,
        requiring _: PendantWriteRequirement
    ) async throws {
        guard case .acknowledgeProcessedPages = command else { return }
        try await eventSink.journal(BLEJournalEvent(
            sequence: acknowledgementSequence,
            kind: .writeRequested,
            monotonicNanoseconds: acknowledgementSequence,
            wallMilliseconds: Int64(clamping: acknowledgementSequence),
            characteristicUUID: PendantUUIDs.tx,
            payload: Data([0xAC])
        ))
    }
}

private actor CoordinatorIntegrationSink: BLEEventSink {
    private let decisionGate: CentralAsyncGate
    private var ledger = PageLedger(expectedStartIndex: 100)
    private var journals: [UInt64] = []
    private var journalWaiters: [UInt64: [CheckedContinuation<Void, Never>]] = [:]

    init(decisionGate: CentralAsyncGate) {
        self.decisionGate = decisionGate
    }

    func journal(_ event: BLEJournalEvent) {
        journals.append(event.sequence)
        let waiters = journalWaiters.removeValue(forKey: event.sequence) ?? []
        for waiter in waiters { waiter.resume() }
    }

    func prepareFlashDrain(storageState _: StorageState) async throws {}

    func waitUntilJournaled(sequence: UInt64) async {
        if journals.contains(sequence) { return }
        await withCheckedContinuation { continuation in
            journalWaiters[sequence, default: []].append(continuation)
        }
    }

    func journalSequences() -> [UInt64] {
        journals
    }

    func persist(page: FlashPage) throws -> PageCommit {
        let commit = PageCommit(
            key: PageKey(session: page.session, index: page.index),
            rawDigest: Digest.sha256(page.rawData),
            pageDigest: Digest.sha256(page.rawData + Data([0x01])),
            frameDigests: page.opusFrames.map(Digest.sha256),
            isDurable: true
        )
        try ledger.record(commit)
        return commit
    }

    func acknowledgementDecision(
        mode: AcknowledgementMode,
        manualThrough: Int?
    ) async -> AcknowledgementDecision {
        await decisionGate.suspend()
        return ledger.decision(mode: mode, manualThrough: manualThrough)
    }

    func markAcknowledgementSent(upToIndex: Int) throws {
        try ledger.markAcknowledged(upToIndex: upToIndex)
    }
}

private actor CentralAsyncGate {
    private var isBlocked = false
    private var blocker: CheckedContinuation<Void, Never>?
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []

    func suspend() async {
        isBlocked = true
        let waiters = entryWaiters
        entryWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        await withCheckedContinuation { continuation in
            blocker = continuation
        }
    }

    func waitUntilBlocked() async {
        if isBlocked { return }
        await withCheckedContinuation { continuation in
            entryWaiters.append(continuation)
        }
    }

    func release() {
        blocker?.resume()
        blocker = nil
        isBlocked = false
    }
}

private actor ControllableShutdownSleeper: PendantShutdownSleeping {
    private var sleepContinuation: CheckedContinuation<Void, Never>?
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []

    func sleep(for _: Duration) async throws {
        let waiters = entryWaiters
        entryWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        await withCheckedContinuation { continuation in
            sleepContinuation = continuation
        }
    }

    func waitUntilSleeping() async {
        if sleepContinuation != nil { return }
        await withCheckedContinuation { continuation in
            entryWaiters.append(continuation)
        }
    }

    func finishSleep() {
        sleepContinuation?.resume()
        sleepContinuation = nil
    }
}
