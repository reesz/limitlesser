import Foundation
import PendantCapture
import PendantProtocol
import XCTest
@testable import PendantBLE

final class TransportStateTests: XCTestCase {
    private let peripheralID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!

    func testExplicitTransitionTable() throws {
        let id = peripheralID
        let cases: [TransitionCase] = [
            .init(
                name: "start creates the central and waits for Bluetooth",
                initial: .idle,
                event: .start,
                expectedState: .waitingForBluetooth,
                expectedEffects: [.createCentral]
            ),
            .init(
                name: "powered-on Bluetooth retrieves before scanning",
                initial: .waitingForBluetooth,
                event: .bluetoothPoweredOn,
                expectedState: .scanning,
                expectedEffects: [.retrieveKnownPeripheral, .scanKnownService]
            ),
            .init(
                name: "discovery stops scanning before connecting",
                initial: .scanning,
                event: .discovered(id),
                expectedState: .connecting(id),
                expectedEffects: [.stopScan, .connect(id)]
            ),
            .init(
                name: "connection begins service discovery",
                initial: .connecting(id),
                event: .connected(id),
                expectedState: .discovering(id),
                expectedEffects: [.discoverServices(id)]
            ),
            .init(
                name: "required service begins characteristic discovery",
                initial: .discovering(id),
                event: .servicesDiscovered(id, hasRequiredService: true),
                expectedState: .discovering(id),
                expectedEffects: [.discoverCharacteristics(id)]
            ),
            .init(
                name: "required characteristics begin notification subscription",
                initial: .discovering(id),
                preparingWith: [.servicesDiscovered(id, hasRequiredService: true)],
                event: .characteristicsDiscovered(id, hasTX: true, hasRX: true),
                expectedState: .subscribing(id),
                expectedEffects: [.subscribe(id)]
            ),
            .init(
                name: "subscription makes the transport ready",
                initial: .subscribing(id),
                event: .subscribed(id),
                expectedState: .ready(id),
                expectedEffects: []
            ),
            .init(
                name: "ready can enter live mode",
                initial: .ready(id),
                event: .beginLive,
                expectedState: .live(id),
                expectedEffects: [.beginLive(id)]
            ),
            .init(
                name: "live can return to ready",
                initial: .live(id),
                event: .endLive,
                expectedState: .ready(id),
                expectedEffects: [.endLive(id)]
            ),
            .init(
                name: "ready can enter record-to-flash mode",
                initial: .ready(id),
                event: .beginRecordingToFlash,
                expectedState: .recordingToFlash(id),
                expectedEffects: [.beginRecordingToFlash(id)]
            ),
            .init(
                name: "record-to-flash can return to ready",
                initial: .recordingToFlash(id),
                event: .endRecordingToFlash,
                expectedState: .ready(id),
                expectedEffects: [.endRecordingToFlash(id)]
            ),
            .init(
                name: "ready can enter flash drain mode",
                initial: .ready(id),
                event: .beginDrainingFlash,
                expectedState: .drainingFlash(id),
                expectedEffects: [.beginDrainingFlash(id)]
            ),
            .init(
                name: "flash drain can return to ready",
                initial: .drainingFlash(id),
                event: .endDrainingFlash,
                expectedState: .ready(id),
                expectedEffects: [.endDrainingFlash(id)]
            ),
        ]

        for transition in cases {
            var reducer = TransportReducer(state: transition.initial)
            for preparation in transition.preparingEvents {
                _ = try reducer.handle(preparation)
            }

            XCTAssertEqual(
                try reducer.handle(transition.event),
                transition.expectedEffects,
                transition.name
            )
            XCTAssertEqual(reducer.state, transition.expectedState, transition.name)
        }
    }

    func testHappyPathAndPreSubscriptionDisconnectMatchesPlannedEffects() throws {
        let id = peripheralID
        var reducer = TransportReducer()

        XCTAssertEqual(try reducer.handle(.start), [.createCentral])
        XCTAssertEqual(
            try reducer.handle(.bluetoothPoweredOn),
            [.retrieveKnownPeripheral, .scanKnownService]
        )
        XCTAssertEqual(try reducer.handle(.discovered(id)), [.stopScan, .connect(id)])
        XCTAssertEqual(try reducer.handle(.connected(id)), [.discoverServices(id)])
        XCTAssertEqual(
            try reducer.handle(.disconnected(id, recoverable: true)),
            [.scheduleReconnect(id, attempt: 1)]
        )
        XCTAssertEqual(reducer.state, .reconnecting(id, attempt: 1))
    }

    func testWrongStateAndMismatchedPeripheralCallbacksAreJournaledWithoutMutation() throws {
        let id = peripheralID
        let otherID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let wrongStateCallbacks: [TransportEvent] = [
            .bluetoothPoweredOn,
            .discovered(id),
            .connected(id),
            .servicesDiscovered(id, hasRequiredService: true),
            .characteristicsDiscovered(id, hasTX: true, hasRX: true),
            .subscribed(id),
            .disconnected(id, recoverable: true),
            .retry(id, attempt: 1),
            .writeTimedOut(id),
        ]

        for event in wrongStateCallbacks {
            var reducer = TransportReducer()
            let before = reducer

            XCTAssertEqual(
                try reducer.handle(event),
                [.journalUnexpected(event, in: .idle)]
            )
            XCTAssertEqual(reducer, before)
        }

        var reducer = TransportReducer(state: .connecting(id))
        let beforeMismatchedConnection = reducer
        let mismatchedEvent = TransportEvent.connected(otherID)
        XCTAssertEqual(
            try reducer.handle(mismatchedEvent),
            [.journalUnexpected(mismatchedEvent, in: .connecting(id))]
        )
        XCTAssertEqual(reducer, beforeMismatchedConnection)

        var liveReducer = TransportReducer(state: .live(id))
        let beforeMismatchedTimeout = liveReducer
        let mismatchedTimeout = TransportEvent.writeTimedOut(otherID)
        XCTAssertEqual(
            try liveReducer.handle(mismatchedTimeout),
            [.journalUnexpected(mismatchedTimeout, in: .live(id))]
        )
        XCTAssertEqual(liveReducer, beforeMismatchedTimeout)
    }

    func testDiscoveryCallbacksMustArriveInServiceThenCharacteristicOrder() throws {
        let id = peripheralID
        var reducer = TransportReducer(state: .discovering(id))
        let earlyCharacteristics = TransportEvent.characteristicsDiscovered(
            id,
            hasTX: true,
            hasRX: true
        )
        let beforeEarlyCharacteristics = reducer

        XCTAssertEqual(
            try reducer.handle(earlyCharacteristics),
            [.journalUnexpected(earlyCharacteristics, in: .discovering(id))]
        )
        XCTAssertEqual(reducer, beforeEarlyCharacteristics)

        let services = TransportEvent.servicesDiscovered(id, hasRequiredService: true)
        XCTAssertEqual(try reducer.handle(services), [.discoverCharacteristics(id)])
        let beforeDuplicateServices = reducer

        XCTAssertEqual(
            try reducer.handle(services),
            [.journalUnexpected(services, in: .discovering(id))]
        )
        XCTAssertEqual(reducer, beforeDuplicateServices)

        XCTAssertEqual(try reducer.handle(earlyCharacteristics), [.subscribe(id)])
        XCTAssertEqual(reducer.state, .subscribing(id))
    }

    func testTypedFailuresCoverAuthorizationSupportDiscoveryAndWriteTimeout() throws {
        let id = peripheralID
        let cases: [TransitionCase] = [
            .init(
                name: "authorization denial",
                initial: .waitingForBluetooth,
                event: .authorizationDenied,
                expectedState: .failed(.authorizationDenied),
                expectedEffects: []
            ),
            .init(
                name: "unsupported Bluetooth",
                initial: .waitingForBluetooth,
                event: .bluetoothUnsupported,
                expectedState: .failed(.bluetoothUnsupported),
                expectedEffects: []
            ),
            .init(
                name: "missing service",
                initial: .discovering(id),
                event: .servicesDiscovered(id, hasRequiredService: false),
                expectedState: .failed(.missingService),
                expectedEffects: [.disconnect(id)]
            ),
            .init(
                name: "missing TX characteristic",
                initial: .discovering(id),
                preparingWith: [.servicesDiscovered(id, hasRequiredService: true)],
                event: .characteristicsDiscovered(id, hasTX: false, hasRX: true),
                expectedState: .failed(.missingTXCharacteristic),
                expectedEffects: [.disconnect(id)]
            ),
            .init(
                name: "missing RX characteristic",
                initial: .discovering(id),
                preparingWith: [.servicesDiscovered(id, hasRequiredService: true)],
                event: .characteristicsDiscovered(id, hasTX: true, hasRX: false),
                expectedState: .failed(.missingRXCharacteristic),
                expectedEffects: [.disconnect(id)]
            ),
            .init(
                name: "write timeout discards volatile fragments before disconnecting",
                initial: .live(id),
                event: .writeTimedOut(id),
                expectedState: .failed(.writeTimedOut),
                expectedEffects: [.discardIncompleteFragments(id), .disconnect(id)]
            ),
        ]

        for transition in cases {
            var reducer = TransportReducer(state: transition.initial)
            for preparation in transition.preparingEvents {
                _ = try reducer.handle(preparation)
            }

            XCTAssertEqual(
                try reducer.handle(transition.event),
                transition.expectedEffects,
                transition.name
            )
            XCTAssertEqual(reducer.state, transition.expectedState, transition.name)
        }
    }

    func testStateRestorationWaitsForPoweredOnBeforeIssuingBluetoothWork() throws {
        let id = peripheralID
        var connectedReducer = TransportReducer(state: .waitingForBluetooth)

        XCTAssertEqual(
            try connectedReducer.handle(.restored(id, isConnected: true)),
            []
        )
        XCTAssertEqual(connectedReducer.state, .waitingForBluetooth)
        XCTAssertEqual(
            try connectedReducer.handle(.bluetoothPoweredOn),
            [.discoverServices(id)]
        )
        XCTAssertEqual(connectedReducer.state, .discovering(id))

        var disconnectedReducer = TransportReducer(state: .waitingForBluetooth)
        XCTAssertEqual(
            try disconnectedReducer.handle(.restored(id, isConnected: false)),
            []
        )
        XCTAssertEqual(disconnectedReducer.state, .waitingForBluetooth)
        XCTAssertEqual(
            try disconnectedReducer.handle(.bluetoothPoweredOn),
            [.connect(id)]
        )
        XCTAssertEqual(disconnectedReducer.state, .connecting(id))
    }

    func testStateRestorationAfterPoweredOnStopsScanAndResumesImmediately() throws {
        let id = peripheralID
        var reducer = TransportReducer(state: .scanning)

        XCTAssertEqual(
            try reducer.handle(.restored(id, isConnected: true)),
            [.stopScan, .discoverServices(id)]
        )
        XCTAssertEqual(reducer.state, .discovering(id))
    }

    func testReconnectBackoffIsBoundedAndOverflowSafe() throws {
        let id = peripheralID
        var reducer = TransportReducer(state: .ready(id))

        XCTAssertEqual(
            try reducer.handle(.disconnected(id, recoverable: true)),
            [.discardIncompleteFragments(id), .scheduleReconnect(id, attempt: 1)]
        )

        let expectedDelays = [1, 2, 4, 8, 16, 30, 30]
        for (offset, expectedDelay) in expectedDelays.enumerated() {
            let attempt = offset + 1
            XCTAssertEqual(
                TransportReducer.reconnectDelaySeconds(forAttempt: attempt),
                expectedDelay
            )
        }
        XCTAssertEqual(
            TransportReducer.reconnectDelaySeconds(forAttempt: Int.max),
            30
        )
        XCTAssertEqual(
            TransportReducer.reconnectDelaySeconds(forAttempt: Int.min),
            1
        )
        XCTAssertEqual(
            TransportEffect.scheduleReconnect(id, attempt: Int.max).reconnectDelaySeconds,
            30
        )
        XCTAssertNil(TransportEffect.connect(id).reconnectDelaySeconds)

        for attempt in 1 ... 5 {
            XCTAssertEqual(try reducer.handle(.retry(id, attempt: attempt)), [.connect(id)])
            XCTAssertEqual(reducer.state, .connecting(id))

            XCTAssertEqual(
                try reducer.handle(.disconnected(id, recoverable: true)),
                [.scheduleReconnect(id, attempt: attempt + 1)]
            )
            XCTAssertEqual(reducer.state, .reconnecting(id, attempt: attempt + 1))
        }

        var saturated = TransportReducer(state: .reconnecting(id, attempt: Int.max))
        XCTAssertEqual(
            try saturated.handle(.retry(id, attempt: Int.max)),
            [.connect(id)]
        )
        XCTAssertEqual(
            try saturated.handle(.disconnected(id, recoverable: true)),
            [.scheduleReconnect(id, attempt: Int.max)]
        )
        XCTAssertEqual(saturated.state, .reconnecting(id, attempt: Int.max))
    }

    func testConnectionTimeoutWaitsForPhysicalCancellationBeforeSchedulingReconnect() throws {
        let id = peripheralID
        var reducer = TransportReducer(state: .connecting(id))

        XCTAssertEqual(
            try reducer.handle(.connectionTimedOut(id)),
            [.disconnect(id)]
        )
        XCTAssertEqual(reducer.state, .disconnecting(id))

        XCTAssertEqual(
            try reducer.handle(.disconnected(id, recoverable: true)),
            [.scheduleReconnect(id, attempt: 1)]
        )
        XCTAssertEqual(reducer.state, .reconnecting(id, attempt: 1))
    }

    func testConnectionCancellationTimeoutFailsWithoutStartingAnOverlappingAttempt() throws {
        let id = peripheralID
        var reducer = TransportReducer(state: .connecting(id))
        _ = try reducer.handle(.connectionTimedOut(id))

        XCTAssertEqual(
            try reducer.handle(.connectionCancellationTimedOut(id)),
            [.disconnect(id)]
        )
        XCTAssertEqual(reducer.state, .failed(.connectionCancellationTimedOut))
    }

    func testExplicitStopDuringTimedOutConnectionCancellationNeverReconnects() throws {
        let id = peripheralID
        var reducer = TransportReducer(state: .connecting(id))
        _ = try reducer.handle(.connectionTimedOut(id))

        XCTAssertEqual(try reducer.handle(.stop), [])
        XCTAssertEqual(reducer.state, .disconnecting(id))
        XCTAssertEqual(
            try reducer.handle(.disconnected(id, recoverable: false)),
            []
        )
        XCTAssertEqual(reducer.state, .idle)
    }

    func testConnectionTimeoutPreservesReconnectAttemptAndRejectsStaleTimeouts() throws {
        let id = peripheralID
        let otherID = UUID()
        var reducer = TransportReducer(state: .reconnecting(id, attempt: 4))
        _ = try reducer.handle(.retry(id, attempt: 4))

        let mismatched = TransportEvent.connectionTimedOut(otherID)
        XCTAssertEqual(
            try reducer.handle(mismatched),
            [.journalUnexpected(mismatched, in: .connecting(id))]
        )
        XCTAssertEqual(reducer.state, .connecting(id))

        XCTAssertEqual(
            try reducer.handle(.connectionTimedOut(id)),
            [.disconnect(id)]
        )
        XCTAssertEqual(
            try reducer.handle(.disconnected(id, recoverable: true)),
            [.scheduleReconnect(id, attempt: 5)]
        )

        let stale = TransportEvent.connectionTimedOut(id)
        XCTAssertEqual(
            try reducer.handle(stale),
            [.journalUnexpected(stale, in: .reconnecting(id, attempt: 5))]
        )
        XCTAssertEqual(reducer.state, .reconnecting(id, attempt: 5))
    }

    func testExplicitStopCancelsReconnectAndCompletesConnectedDisconnect() throws {
        let id = peripheralID
        var reconnecting = TransportReducer(state: .reconnecting(id, attempt: 4))

        XCTAssertEqual(try reconnecting.handle(.stop), [.cancelReconnect(id)])
        XCTAssertEqual(reconnecting.state, .idle)

        let staleRetry = TransportEvent.retry(id, attempt: 4)
        XCTAssertEqual(
            try reconnecting.handle(staleRetry),
            [.journalUnexpected(staleRetry, in: .idle)]
        )
        XCTAssertEqual(reconnecting.state, .idle)

        var connected = TransportReducer(state: .live(id))
        XCTAssertEqual(try connected.handle(.stop), [.disconnect(id)])
        XCTAssertEqual(connected.state, .disconnecting(id))
        XCTAssertEqual(
            try connected.handle(.disconnected(id, recoverable: false)),
            [.discardIncompleteFragments(id)]
        )
        XCTAssertEqual(connected.state, .idle)

        XCTAssertEqual(try connected.handle(.stop), [])
        XCTAssertEqual(connected.state, .idle)
    }

    func testDisconnectDiscardsFragmentsOnlyAfterNotificationsCouldHaveArrived() throws {
        let id = peripheralID
        let fragmentBearingStates: [TransportState] = [
            .ready(id),
            .live(id),
            .recordingToFlash(id),
            .drainingFlash(id),
        ]

        for state in fragmentBearingStates {
            var reducer = TransportReducer(state: state)
            XCTAssertEqual(
                try reducer.handle(.disconnected(id, recoverable: true)),
                [.discardIncompleteFragments(id), .scheduleReconnect(id, attempt: 1)]
            )
            XCTAssertEqual(reducer.state, .reconnecting(id, attempt: 1))
        }

        var discovering = TransportReducer(state: .discovering(id))
        XCTAssertEqual(
            try discovering.handle(.disconnected(id, recoverable: true)),
            [.scheduleReconnect(id, attempt: 1)]
        )
    }

    func testFatalFailureIsTypedAndNeverCarriesAnErrorExistential() throws {
        let id = peripheralID
        let failure = TransportFailure.fatal(code: "restoration-corrupt", message: "missing peripheral")
        var reducer = TransportReducer(state: .ready(id))

        XCTAssertEqual(
            try reducer.handle(.fatal(failure)),
            [.discardIncompleteFragments(id), .disconnect(id)]
        )
        XCTAssertEqual(reducer.state, .failed(failure))
    }

    func testPublicTransportValuesAreSendable() {
        requireSendable(TransportState.self)
        requireSendable(TransportEvent.self)
        requireSendable(TransportEffect.self)
        requireSendable(TransportFailure.self)
        requireSendable(TransportReducer.self)
    }

    func testBLEEventSinkContractUsesCaptureDomainTypes() async throws {
        let sink: any BLEEventSink = SinkProbe()
        let decision = await sink.acknowledgementDecision(mode: .manual, manualThrough: 17)

        XCTAssertEqual(decision, .none(reason: "probe"))
        try await sink.markAcknowledgementSent(upToIndex: 17)
    }
}

private struct TransitionCase {
    let name: String
    let initial: TransportState
    let preparingEvents: [TransportEvent]
    let event: TransportEvent
    let expectedState: TransportState
    let expectedEffects: [TransportEffect]

    init(
        name: String,
        initial: TransportState,
        preparingWith preparingEvents: [TransportEvent] = [],
        event: TransportEvent,
        expectedState: TransportState,
        expectedEffects: [TransportEffect]
    ) {
        self.name = name
        self.initial = initial
        self.preparingEvents = preparingEvents
        self.event = event
        self.expectedState = expectedState
        self.expectedEffects = expectedEffects
    }
}

private enum SinkProbeError: Error {
    case unused
}

private actor SinkProbe: BLEEventSink {
    func journal(_ event: BLEJournalEvent) async throws {}

    func prepareFlashDrain(storageState _: StorageState) async throws {}

    func persist(page: FlashPage) async throws -> PageCommit {
        throw SinkProbeError.unused
    }

    func acknowledgementDecision(
        mode: AcknowledgementMode,
        manualThrough: Int?
    ) async -> AcknowledgementDecision {
        .none(reason: "probe")
    }

    func markAcknowledgementSent(upToIndex: Int) async throws {}
}

private func requireSendable<T: Sendable>(_ type: T.Type) {}
