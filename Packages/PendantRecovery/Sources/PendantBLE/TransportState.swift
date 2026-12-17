import Foundation

public enum TransportFailure: Sendable, Equatable {
    case authorizationDenied
    case bluetoothUnsupported
    case missingService
    case missingTXCharacteristic
    case missingRXCharacteristic
    case writeTimedOut
    case connectionCancellationTimedOut
    case unrecoverableDisconnect
    case fatal(code: String, message: String)
}

public enum TransportState: Sendable, Equatable {
    case idle
    case waitingForBluetooth
    case scanning
    case connecting(UUID)
    case discovering(UUID)
    case subscribing(UUID)
    case ready(UUID)
    case live(UUID)
    case recordingToFlash(UUID)
    case drainingFlash(UUID)
    case reconnecting(UUID, attempt: Int)
    case disconnecting(UUID)
    case failed(TransportFailure)
}

public enum TransportEvent: Sendable, Equatable {
    case start
    case bluetoothPoweredOn
    case authorizationDenied
    case bluetoothUnsupported
    case discovered(UUID)
    case restored(UUID, isConnected: Bool)
    case connected(UUID)
    case servicesDiscovered(UUID, hasRequiredService: Bool)
    case characteristicsDiscovered(UUID, hasTX: Bool, hasRX: Bool)
    case subscribed(UUID)
    case beginLive
    case endLive
    case beginRecordingToFlash
    case endRecordingToFlash
    case beginDrainingFlash
    case endDrainingFlash
    case disconnected(UUID, recoverable: Bool)
    case retry(UUID, attempt: Int)
    case connectionTimedOut(UUID)
    case connectionCancellationTimedOut(UUID)
    case stop
    case writeTimedOut(UUID)
    case fatal(TransportFailure)
}

public enum TransportEffect: Sendable, Equatable {
    case createCentral
    case retrieveKnownPeripheral
    case scanKnownService
    case stopScan
    case connect(UUID)
    case discoverServices(UUID)
    case discoverCharacteristics(UUID)
    case subscribe(UUID)
    case beginLive(UUID)
    case endLive(UUID)
    case beginRecordingToFlash(UUID)
    case endRecordingToFlash(UUID)
    case beginDrainingFlash(UUID)
    case endDrainingFlash(UUID)
    case scheduleReconnect(UUID, attempt: Int)
    case cancelReconnect(UUID)
    case disconnect(UUID)
    case discardIncompleteFragments(UUID)
    case journalUnexpected(TransportEvent, in: TransportState)

    public var reconnectDelaySeconds: Int? {
        guard case .scheduleReconnect(_, let attempt) = self else { return nil }
        return TransportReducer.reconnectDelaySeconds(forAttempt: attempt)
    }
}

private enum DiscoveryPhase: Sendable, Equatable {
    case inactive
    case awaitingServices
    case awaitingCharacteristics
}

private struct PendingRestoration: Sendable, Equatable {
    let peripheralIdentifier: UUID
    let isConnected: Bool
}

public struct TransportReducer: Sendable, Equatable {
    public private(set) var state: TransportState

    private var reconnectAttempt: Int
    private var reconnectAfterConnectionTimeout: Bool
    private var discardFragmentsWhenDisconnectCompletes: Bool
    private var discoveryPhase: DiscoveryPhase
    private var pendingRestoration: PendingRestoration?

    public init(state: TransportState = .idle) {
        self.state = state
        if case .reconnecting(_, let attempt) = state {
            reconnectAttempt = max(0, attempt)
        } else {
            reconnectAttempt = 0
        }
        reconnectAfterConnectionTimeout = false
        discardFragmentsWhenDisconnectCompletes = false
        pendingRestoration = nil
        if case .discovering = state {
            discoveryPhase = .awaitingServices
        } else {
            discoveryPhase = .inactive
        }
    }

    public static func reconnectDelaySeconds(forAttempt attempt: Int) -> Int {
        switch attempt {
        case ...1:
            1
        case 2:
            2
        case 3:
            4
        case 4:
            8
        case 5:
            16
        default:
            30
        }
    }

    public mutating func handle(_ event: TransportEvent) throws -> [TransportEffect] {
        switch event {
        case .start:
            guard state == .idle else { return unexpected(event) }
            resetConnectionBookkeeping()
            return transition(to: .waitingForBluetooth, effects: [.createCentral])

        case .bluetoothPoweredOn:
            guard state == .waitingForBluetooth else { return unexpected(event) }
            if let pendingRestoration {
                resetConnectionBookkeeping()
                if pendingRestoration.isConnected {
                    discoveryPhase = .awaitingServices
                    return transition(
                        to: .discovering(pendingRestoration.peripheralIdentifier),
                        effects: [.discoverServices(pendingRestoration.peripheralIdentifier)]
                    )
                }
                return transition(
                    to: .connecting(pendingRestoration.peripheralIdentifier),
                    effects: [.connect(pendingRestoration.peripheralIdentifier)]
                )
            }
            return transition(
                to: .scanning,
                effects: [.retrieveKnownPeripheral, .scanKnownService]
            )

        case .authorizationDenied:
            return handleGlobalFailure(.authorizationDenied, event: event)

        case .bluetoothUnsupported:
            return handleGlobalFailure(.bluetoothUnsupported, event: event)

        case .discovered(let id):
            guard state == .scanning else { return unexpected(event) }
            resetConnectionBookkeeping()
            return transition(to: .connecting(id), effects: [.stopScan, .connect(id)])

        case .restored(let id, let isConnected):
            if state == .waitingForBluetooth {
                guard pendingRestoration == nil else { return unexpected(event) }
                pendingRestoration = PendingRestoration(
                    peripheralIdentifier: id,
                    isConnected: isConnected
                )
                return []
            }
            guard state == .scanning else {
                return unexpected(event)
            }
            resetConnectionBookkeeping()
            if isConnected {
                discoveryPhase = .awaitingServices
                return transition(
                    to: .discovering(id),
                    effects: [.stopScan, .discoverServices(id)]
                )
            }
            return transition(to: .connecting(id), effects: [.stopScan, .connect(id)])

        case .connected(let id):
            guard case .connecting(let expectedID) = state, expectedID == id else {
                return unexpected(event)
            }
            discoveryPhase = .awaitingServices
            return transition(to: .discovering(id), effects: [.discoverServices(id)])

        case .servicesDiscovered(let id, let hasRequiredService):
            guard case .discovering(let expectedID) = state,
                  expectedID == id,
                  discoveryPhase == .awaitingServices
            else {
                return unexpected(event)
            }
            guard hasRequiredService else {
                resetConnectionBookkeeping()
                return transition(
                    to: .failed(.missingService),
                    effects: [.disconnect(id)]
                )
            }
            discoveryPhase = .awaitingCharacteristics
            return transition(
                to: .discovering(id),
                effects: [.discoverCharacteristics(id)]
            )

        case .characteristicsDiscovered(let id, let hasTX, let hasRX):
            guard case .discovering(let expectedID) = state,
                  expectedID == id,
                  discoveryPhase == .awaitingCharacteristics
            else {
                return unexpected(event)
            }
            guard hasTX else {
                resetConnectionBookkeeping()
                return transition(
                    to: .failed(.missingTXCharacteristic),
                    effects: [.disconnect(id)]
                )
            }
            guard hasRX else {
                resetConnectionBookkeeping()
                return transition(
                    to: .failed(.missingRXCharacteristic),
                    effects: [.disconnect(id)]
                )
            }
            discoveryPhase = .inactive
            return transition(to: .subscribing(id), effects: [.subscribe(id)])

        case .subscribed(let id):
            guard case .subscribing(let expectedID) = state, expectedID == id else {
                return unexpected(event)
            }
            resetConnectionBookkeeping()
            return transition(to: .ready(id), effects: [])

        case .beginLive:
            guard case .ready(let id) = state else { return unexpected(event) }
            return transition(to: .live(id), effects: [.beginLive(id)])

        case .endLive:
            guard case .live(let id) = state else { return unexpected(event) }
            return transition(to: .ready(id), effects: [.endLive(id)])

        case .beginRecordingToFlash:
            guard case .ready(let id) = state else { return unexpected(event) }
            return transition(
                to: .recordingToFlash(id),
                effects: [.beginRecordingToFlash(id)]
            )

        case .endRecordingToFlash:
            guard case .recordingToFlash(let id) = state else { return unexpected(event) }
            return transition(to: .ready(id), effects: [.endRecordingToFlash(id)])

        case .beginDrainingFlash:
            guard case .ready(let id) = state else { return unexpected(event) }
            return transition(
                to: .drainingFlash(id),
                effects: [.beginDrainingFlash(id)]
            )

        case .endDrainingFlash:
            guard case .drainingFlash(let id) = state else { return unexpected(event) }
            return transition(to: .ready(id), effects: [.endDrainingFlash(id)])

        case .disconnected(let id, let recoverable):
            return handleDisconnect(id: id, recoverable: recoverable, event: event)

        case .retry(let id, let attempt):
            guard case .reconnecting(let expectedID, let expectedAttempt) = state,
                  expectedID == id,
                  expectedAttempt == attempt
            else {
                return unexpected(event)
            }
            reconnectAttempt = max(reconnectAttempt, attempt)
            discoveryPhase = .inactive
            return transition(to: .connecting(id), effects: [.connect(id)])

        case .connectionTimedOut(let id):
            guard case .connecting(let expectedID) = state, expectedID == id else {
                return unexpected(event)
            }
            reconnectAttempt = incrementedReconnectAttempt()
            reconnectAfterConnectionTimeout = true
            discardFragmentsWhenDisconnectCompletes = false
            discoveryPhase = .inactive
            return transition(to: .disconnecting(id), effects: [.disconnect(id)])

        case .connectionCancellationTimedOut(let id):
            guard case .disconnecting(let expectedID) = state,
                  expectedID == id,
                  reconnectAfterConnectionTimeout
            else { return unexpected(event) }
            resetConnectionBookkeeping()
            return transition(
                to: .failed(.connectionCancellationTimedOut),
                effects: [.disconnect(id)]
            )

        case .stop:
            return handleStop()

        case .writeTimedOut(let id):
            guard state.hasSubscribedPeripheral(id) else { return unexpected(event) }
            resetConnectionBookkeeping()
            return transition(
                to: .failed(.writeTimedOut),
                effects: [.discardIncompleteFragments(id), .disconnect(id)]
            )

        case .fatal(let failure):
            let effects = effectsForTerminalFailure()
            resetConnectionBookkeeping()
            return transition(to: .failed(failure), effects: effects)
        }
    }

    private mutating func handleGlobalFailure(
        _ failure: TransportFailure,
        event: TransportEvent
    ) -> [TransportEffect] {
        guard state != .idle, !state.isFailed else { return unexpected(event) }
        let effects = effectsForTerminalFailure()
        resetConnectionBookkeeping()
        return transition(to: .failed(failure), effects: effects)
    }

    private mutating func handleDisconnect(
        id: UUID,
        recoverable: Bool,
        event: TransportEvent
    ) -> [TransportEffect] {
        if case .disconnecting(let expectedID) = state, expectedID == id {
            let effects: [TransportEffect] = discardFragmentsWhenDisconnectCompletes
                ? [.discardIncompleteFragments(id)]
                : []
            if reconnectAfterConnectionTimeout, recoverable {
                reconnectAfterConnectionTimeout = false
                discardFragmentsWhenDisconnectCompletes = false
                discoveryPhase = .inactive
                return transition(
                    to: .reconnecting(id, attempt: reconnectAttempt),
                    effects: effects + [.scheduleReconnect(id, attempt: reconnectAttempt)]
                )
            }
            resetConnectionBookkeeping()
            return transition(to: .idle, effects: effects)
        }

        guard state.connectedPeripheralID == id else { return unexpected(event) }

        let discardEffects: [TransportEffect] = state.canContainIncompleteFragments
            ? [.discardIncompleteFragments(id)]
            : []
        discardFragmentsWhenDisconnectCompletes = false
        discoveryPhase = .inactive

        guard recoverable else {
            reconnectAttempt = 0
            return transition(
                to: .failed(.unrecoverableDisconnect),
                effects: discardEffects
            )
        }

        reconnectAttempt = incrementedReconnectAttempt()
        return transition(
            to: .reconnecting(id, attempt: reconnectAttempt),
            effects: discardEffects + [.scheduleReconnect(id, attempt: reconnectAttempt)]
        )
    }

    private mutating func handleStop() -> [TransportEffect] {
        switch state {
        case .idle:
            return []

        case .disconnecting:
            reconnectAttempt = 0
            reconnectAfterConnectionTimeout = false
            return []

        case .waitingForBluetooth, .failed:
            resetConnectionBookkeeping()
            return transition(to: .idle, effects: [])

        case .scanning:
            resetConnectionBookkeeping()
            return transition(to: .idle, effects: [.stopScan])

        case .reconnecting(let id, _):
            resetConnectionBookkeeping()
            return transition(to: .idle, effects: [.cancelReconnect(id)])

        case .connecting(let id), .discovering(let id), .subscribing(let id):
            reconnectAttempt = 0
            discardFragmentsWhenDisconnectCompletes = false
            discoveryPhase = .inactive
            return transition(to: .disconnecting(id), effects: [.disconnect(id)])

        case .ready(let id),
             .live(let id),
             .recordingToFlash(let id),
             .drainingFlash(let id):
            reconnectAttempt = 0
            discardFragmentsWhenDisconnectCompletes = true
            discoveryPhase = .inactive
            return transition(to: .disconnecting(id), effects: [.disconnect(id)])
        }
    }

    private func effectsForTerminalFailure() -> [TransportEffect] {
        switch state {
        case .scanning:
            [.stopScan]

        case .connecting(let id), .discovering(let id), .subscribing(let id):
            [.disconnect(id)]

        case .ready(let id),
             .live(let id),
             .recordingToFlash(let id),
             .drainingFlash(let id):
            [.discardIncompleteFragments(id), .disconnect(id)]

        case .reconnecting(let id, _):
            [.cancelReconnect(id)]

        case .disconnecting(let id):
            discardFragmentsWhenDisconnectCompletes ? [.discardIncompleteFragments(id)] : []

        case .idle, .waitingForBluetooth, .failed:
            []
        }
    }

    private func incrementedReconnectAttempt() -> Int {
        reconnectAttempt == Int.max ? Int.max : reconnectAttempt + 1
    }

    private mutating func resetConnectionBookkeeping() {
        reconnectAttempt = 0
        reconnectAfterConnectionTimeout = false
        discardFragmentsWhenDisconnectCompletes = false
        discoveryPhase = .inactive
        pendingRestoration = nil
    }

    private mutating func transition(
        to nextState: TransportState,
        effects: [TransportEffect]
    ) -> [TransportEffect] {
        state = nextState
        return effects
    }

    private func unexpected(_ event: TransportEvent) -> [TransportEffect] {
        [.journalUnexpected(event, in: state)]
    }
}

private extension TransportState {
    var connectedPeripheralID: UUID? {
        switch self {
        case .connecting(let id),
             .discovering(let id),
             .subscribing(let id),
             .ready(let id),
             .live(let id),
             .recordingToFlash(let id),
             .drainingFlash(let id):
            id

        case .idle,
             .waitingForBluetooth,
             .scanning,
             .reconnecting,
             .disconnecting,
             .failed:
            nil
        }
    }

    var canContainIncompleteFragments: Bool {
        switch self {
        case .ready, .live, .recordingToFlash, .drainingFlash:
            true
        case .idle,
             .waitingForBluetooth,
             .scanning,
             .connecting,
             .discovering,
             .subscribing,
             .reconnecting,
             .disconnecting,
             .failed:
            false
        }
    }

    func hasSubscribedPeripheral(_ id: UUID) -> Bool {
        switch self {
        case .ready(let expectedID),
             .live(let expectedID),
             .recordingToFlash(let expectedID),
             .drainingFlash(let expectedID):
            expectedID == id
        default:
            false
        }
    }

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}
