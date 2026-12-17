import Combine
@preconcurrency import CoreBluetooth
import Foundation
import PendantCapture
import PendantProtocol

public enum PendantCentralError: Error, Equatable, Sendable {
    case notReady
    case missingPeripheral
    case peripheralMismatch(expected: UUID, connected: UUID?)
    case missingTXCharacteristic
    case missingRXCharacteristic
    case missingTXWriteCapability
    case responseRequiredUnavailable
    case stopped
    case commandEncodingFailed(String)
    case journalFailed(String)
    case notificationDecodeFailed
    case liveFrameSinkFailed(String)
    case coreBluetooth(String)
    case connectionCancellationTimedOut
    case writeTimedOut
    case disconnectTimedOut
    case storageStatusTimedOut
    case storageStatusRequiresReconnect
    case journalSequenceExhausted
    case recordModeRestorationFailed
    case restorativeWriteIssuedButUnjournaled(String)
}

public enum PendantCentralMode: Sendable, Equatable {
    case full
    case statusProbe
}

enum PendantStatusProbeDiscoveryPlan {
    static let serviceUUIDs = ["180F", PendantUUIDs.service]
    static let discoversDescriptors = false
    static let enablesRXNotifications = true
    static let allowedCommands: [PendantCommand] = [.getDeviceStatus]

    static func characteristicUUIDs(serviceUUID: String) -> [String] {
        if serviceUUID.caseInsensitiveCompare("180F") == .orderedSame {
            return ["2A19"]
        }
        if serviceUUID.caseInsensitiveCompare(PendantUUIDs.service) == .orderedSame {
            return [PendantUUIDs.tx, PendantUUIDs.rx]
        }
        return []
    }
}

enum PendantReadOnlyBatteryDiscoveryPlan {
    static let serviceUUIDs = ["180F"]
    static let discoversDescriptors = false
    static let enablesNotifications = false
    static let allowsWrites = false

    static func characteristicUUIDs(serviceUUID: String) -> [String] {
        serviceUUID.caseInsensitiveCompare("180F") == .orderedSame ? ["2A19"] : []
    }
}

enum PendantReadOnlyBatteryShutdownAction: Sendable, Equatable {
    case stopScan
    case cancelReconnect
    case stopTransport
    case cancelConnection
    case awaitDisconnect
    case flushAcceptedWork
}

enum PendantReadOnlyBatteryShutdownPlan {
    static func plan(hasPhysicalConnection: Bool) -> [PendantReadOnlyBatteryShutdownAction] {
        var actions: [PendantReadOnlyBatteryShutdownAction] = [
            .stopScan,
            .cancelReconnect,
            .stopTransport,
        ]
        if hasPhysicalConnection {
            actions.append(contentsOf: [.cancelConnection, .awaitDisconnect])
        }
        actions.append(.flushAcceptedWork)
        return actions
    }
}

enum PendantStatusProbeShutdownPlan {
    static func plan(hasPhysicalConnection: Bool) -> [PendantReadOnlyBatteryShutdownAction] {
        PendantReadOnlyBatteryShutdownPlan.plan(hasPhysicalConnection: hasPhysicalConnection)
    }
}

struct JournalSequenceAllocator: Sendable, Equatable {
    private(set) var nextValue: UInt64?

    init(initialValue: UInt64) {
        nextValue = initialValue
    }

    mutating func allocate() throws -> UInt64 {
        guard let value = nextValue else {
            throw PendantCentralError.journalSequenceExhausted
        }
        nextValue = value == UInt64.max ? nil : value + 1
        return value
    }

    func hasCapacity(for count: UInt64) -> Bool {
        guard count > 0, let nextValue else { return false }
        return UInt64.max - nextValue >= count - 1
    }
}

enum PendantDrainAssociationPolicy {
    static func retainsCoordinator(
        mode: AcknowledgementMode?,
        snapshot: FlashDrainSnapshot
    ) -> Bool {
        guard snapshot.recordModeRestored,
              mode == .manual || mode == .disabled,
              case .safelyStopped(.caughtUp) = snapshot.phase,
              let lastPage = snapshot.resolvedPageRange?.lastPage,
              snapshot.durableContiguousThrough == lastPage
        else { return false }
        return true
    }
}

enum PendantDrainReleaseOutcome: Sendable, Equatable {
    case noAssociation
    case recordModeConfirmed
    case recordModeUnconfirmed
}

enum PendantDrainRecordModeConfirmation {
    static func isConfirmed(_ snapshot: FlashDrainSnapshot) -> Bool {
        snapshot.recordModeRestored
    }

    static func shouldClaimRecording(_ snapshot: FlashDrainSnapshot) -> Bool {
        guard case .safelyStopped = snapshot.phase else { return false }
        return snapshot.recordModeRestored
    }
}

protocol PendantDrainSnapshotProviding: Sendable {
    func currentDrainSnapshot() async -> FlashDrainSnapshot
}

extension FlashDrainCoordinator: PendantDrainSnapshotProviding {
    func currentDrainSnapshot() async -> FlashDrainSnapshot {
        snapshot
    }
}

protocol PendantDrainObservationSleeping: Sendable {
    func sleep(for interval: Duration) async throws
}

struct SystemPendantDrainObservationSleeper: PendantDrainObservationSleeping {
    func sleep(for interval: Duration) async throws {
        try await Task.sleep(for: interval)
    }
}

struct PendantDrainTerminalObserver: Sendable {
    let provider: any PendantDrainSnapshotProviding
    let sleeper: any PendantDrainObservationSleeping
    let interval: Duration

    func waitForTerminalSnapshot() async -> FlashDrainSnapshot? {
        while !Task.isCancelled {
            let snapshot = await provider.currentDrainSnapshot()
            if snapshot.phase.isTerminal {
                return snapshot
            }
            do {
                try await sleeper.sleep(for: interval)
            } catch {
                return nil
            }
        }
        return nil
    }
}

private extension FlashDrainPhase {
    var isTerminal: Bool {
        switch self {
        case .safelyStopped, .disconnected: true
        case .idle, .waitingForStatus, .draining, .returningToRecord: false
        }
    }
}

enum PendantDrainAssociationGate {
    static func accepts(
        expectedToken: UUID,
        currentToken: UUID?,
        isSameCoordinator: Bool
    ) -> Bool {
        isSameCoordinator && currentToken == expectedToken
    }
}

enum PendantDrainAssociationDetacher {
    static func detach<Coordinator: AnyObject>(
        coordinator: inout Coordinator?,
        acknowledgementMode: inout AcknowledgementMode?,
        associationToken: inout UUID?,
        expectedCoordinator: Coordinator? = nil,
        expectedToken: UUID? = nil
    ) -> Bool {
        guard let currentCoordinator = coordinator else { return false }
        if let expectedCoordinator {
            guard currentCoordinator === expectedCoordinator else { return false }
        }
        if let expectedToken {
            guard associationToken == expectedToken else { return false }
        }
        coordinator = nil
        acknowledgementMode = nil
        associationToken = nil
        return true
    }
}

@MainActor
enum PendantDrainDetachmentSequencer {
    static func run(
        detach: () -> Bool,
        uninstall: () async -> Void,
        publish: () -> Void
    ) async -> Bool {
        await uninstall()
        guard detach() else { return false }
        publish()
        return true
    }
}

enum PendantWriteKind: Sendable, Equatable {
    case withResponse
    case withoutResponse
}

enum PendantWriteCapability {
    static func select(
        supportsResponse: Bool,
        supportsWithoutResponse: Bool,
        requirement: PendantWriteRequirement
    ) throws -> PendantWriteKind {
        if supportsResponse {
            return .withResponse
        }
        guard requirement != .responseRequired else {
            throw PendantCentralError.responseRequiredUnavailable
        }
        guard supportsWithoutResponse else {
            throw PendantCentralError.missingTXWriteCapability
        }
        return .withoutResponse
    }
}

enum PendantWriteJournalPolicy: Sendable, Equatable {
    case journalRequired
    case restorativeBestEffort

    func failureDisposition(_ message: String) -> PendantWriteJournalFailureDisposition {
        switch self {
        case .journalRequired:
            .abort(.journalFailed(message))
        case .restorativeBestEffort:
            .issueAndSurface(.restorativeWriteIssuedButUnjournaled(message))
        }
    }
}

enum PendantWriteJournalFailureDisposition: Sendable, Equatable {
    case abort(PendantCentralError)
    case issueAndSurface(PendantCentralError)
}

enum PendantWriteRequestJournalAction: Sendable, Equatable {
    case proceed
    case abort(PendantCentralError)
    case issueAndSurface(PendantCentralError)

    var issuesPhysicalWrite: Bool {
        switch self {
        case .abort: false
        case .proceed, .issueAndSurface: true
        }
    }
}

enum PendantWriteRequestJournalGate {
    static func action(
        policy: PendantWriteJournalPolicy,
        requestWasJournaled: Bool,
        failureMessage: String
    ) -> PendantWriteRequestJournalAction {
        guard !requestWasJournaled else { return .proceed }
        switch policy.failureDisposition(failureMessage) {
        case let .abort(error): return .abort(error)
        case let .issueAndSurface(error): return .issueAndSurface(error)
        }
    }
}

struct PendantAuthorizedCleanupWrite: Sendable, Equatable {
    let command: PendantCommand
    let requirement: PendantWriteRequirement
    let journalPolicy: PendantWriteJournalPolicy

    static func request(
        authorization: VerifiedPendantCleanupAuthorization,
        connectedPeripheralIdentifier: UUID?
    ) throws -> Self {
        guard connectedPeripheralIdentifier == authorization.peripheralIdentifier else {
            throw PendantCentralError.peripheralMismatch(
                expected: authorization.peripheralIdentifier,
                connected: connectedPeripheralIdentifier
            )
        }
        guard let lastPage = authorization.resolvedPageRange.lastPage else {
            throw PendantCentralError.commandEncodingFailed(
                "verified cleanup authorization has no last page"
            )
        }
        return Self(
            command: .acknowledgeProcessedPages(upToIndex: lastPage),
            requirement: .responseRequired,
            journalPolicy: .journalRequired
        )
    }
}

enum PendantPeripheralDiscoveryGate {
    static func accepts(
        requiredPeripheralIdentifier: UUID?,
        discoveredPeripheralIdentifier: UUID
    ) -> Bool {
        requiredPeripheralIdentifier.map { $0 == discoveredPeripheralIdentifier } ?? true
    }
}

enum PendantStatusProbeTargetPolicy {
    static func select(
        requiredPeripheralIdentifier: UUID?,
        selectedPeripheralIdentifier: UUID?,
        discoveredPeripheralIdentifier: UUID
    ) -> UUID? {
        guard PendantPeripheralDiscoveryGate.accepts(
            requiredPeripheralIdentifier: requiredPeripheralIdentifier,
            discoveredPeripheralIdentifier: discoveredPeripheralIdentifier
        ),
            selectedPeripheralIdentifier.map({ $0 == discoveredPeripheralIdentifier }) ?? true
        else { return nil }
        return discoveredPeripheralIdentifier
    }

    static func permitsTeardown(
        requiredPeripheralIdentifier: UUID?,
        selectedPeripheralIdentifier: UUID?,
        expectedPeripheralIdentifier: UUID?
    ) -> Bool {
        let authoritativeIdentifier = requiredPeripheralIdentifier
            ?? selectedPeripheralIdentifier
        guard authoritativeIdentifier == expectedPeripheralIdentifier else { return false }
        guard let requiredPeripheralIdentifier,
              let selectedPeripheralIdentifier
        else { return true }
        return requiredPeripheralIdentifier == selectedPeripheralIdentifier
    }
}

enum PendantCallbackGate {
    static func accepts(
        isCurrentObject: Bool,
        recordedGeneration: UInt64?,
        currentGeneration: UInt64
    ) -> Bool {
        isCurrentObject && recordedGeneration == currentGeneration
    }

    static func acceptsResponseWriteCompletion(
        isCurrentCharacteristic: Bool,
        recordedGeneration: UInt64?,
        currentGeneration: UInt64,
        kind: PendantWriteKind?,
        wasIssued: Bool,
        completionReceived: Bool
    ) -> Bool {
        accepts(
            isCurrentObject: isCurrentCharacteristic,
            recordedGeneration: recordedGeneration,
            currentGeneration: currentGeneration
        )
            && kind == .withResponse
            && wasIssued
            && !completionReceived
    }
}

enum PendantCentralManagerDidConnectAction: Equatable {
    case accept
    case journalAndIgnore
    case journalAndCancelUnexpectedCurrent
    case journalAndCancelForeign
}

enum PendantPendingConnectionCancellationAction: Equatable {
    case reject
    case complete(recoverable: Bool)
}

enum PendantKnownPeripheralRetrievalEvent: Equatable {
    case discovered
    case restored(isConnected: Bool)
}

enum PendantCentralManagerCallbackGate {
    static func didConnectAction(
        isCurrentObject: Bool,
        peripheralIdentifier: UUID,
        transportState: TransportState
    ) -> PendantCentralManagerDidConnectAction {
        guard isCurrentObject else { return .journalAndCancelForeign }
        switch transportState {
        case let .connecting(expectedID):
            return expectedID == peripheralIdentifier
                ? .accept
                : .journalAndCancelUnexpectedCurrent
        case let .discovering(expectedID),
             let .subscribing(expectedID),
             let .ready(expectedID),
             let .live(expectedID),
             let .recordingToFlash(expectedID),
             let .drainingFlash(expectedID):
            return expectedID == peripheralIdentifier
                ? .journalAndIgnore
                : .journalAndCancelUnexpectedCurrent
        case .idle,
             .waitingForBluetooth,
             .scanning,
             .reconnecting,
             .disconnecting,
             .failed:
            return .journalAndCancelUnexpectedCurrent
        }
    }

    static func acceptsDidFailToConnect(
        isCurrentObject: Bool,
        isExpectedConnectingState: Bool
    ) -> Bool {
        isCurrentObject && isExpectedConnectingState
    }

    static func acceptsDidFailToConnectCancellation(
        isCurrentObject: Bool,
        isExpectedDisconnectingState: Bool
    ) -> Bool {
        isCurrentObject && isExpectedDisconnectingState
    }

    static func didFailToConnectCancellationAction(
        isCurrentObject: Bool,
        isExpectedDisconnectingState: Bool,
        shouldReconnect: Bool
    ) -> PendantPendingConnectionCancellationAction {
        guard acceptsDidFailToConnectCancellation(
            isCurrentObject: isCurrentObject,
            isExpectedDisconnectingState: isExpectedDisconnectingState
        ) else { return .reject }
        return .complete(recoverable: shouldReconnect)
    }

    static func retrievalEvent(isConnected: Bool) -> PendantKnownPeripheralRetrievalEvent {
        isConnected ? .restored(isConnected: true) : .discovered
    }
}

enum PendantSealedDelegateAction: Equatable {
    case process
    case ignore
    case cancelConnectionWithoutCapture
}

enum PendantDelegateAcceptanceGate {
    static func action(
        acceptsNewWork: Bool,
        isDidConnect: Bool = false
    ) -> PendantSealedDelegateAction {
        guard acceptsNewWork else {
            return isDidConnect ? .cancelConnectionWithoutCapture : .ignore
        }
        return .process
    }
}

enum PendantValueCallbackRoute: Equatable {
    case rejectedStale
    case journalErrorOnly
    case battery
    case live
    case drain
    case status
    case journalOnly
}

enum PendantValueCallbackRouter {
    static func route(
        isCurrentCharacteristic: Bool,
        hasError: Bool,
        isBattery: Bool,
        isRX: Bool,
        transportState: TransportState
    ) -> PendantValueCallbackRoute {
        guard isCurrentCharacteristic else { return .rejectedStale }
        guard !hasError else { return .journalErrorOnly }
        if isBattery {
            return .battery
        }
        guard isRX else { return .journalOnly }
        switch transportState {
        case .live: return .live
        case .drainingFlash: return .drain
        default: return .status
        }
    }
}

enum PendantStorageStatusRequestGate {
    static func allows(_ state: TransportState) -> Bool {
        switch state {
        case .ready, .recordingToFlash: true
        default: false
        }
    }
}

enum PendantPhysicalDisconnectGate {
    static func identifier(for state: TransportState) -> UUID? {
        switch state {
        case let .connecting(identifier),
             let .discovering(identifier),
             let .subscribing(identifier),
             let .ready(identifier),
             let .live(identifier),
             let .recordingToFlash(identifier),
             let .drainingFlash(identifier),
             let .disconnecting(identifier):
            identifier
        case .idle,
             .waitingForBluetooth,
             .scanning,
             .reconnecting,
             .failed:
            nil
        }
    }
}

enum PendantShutdownEntryGate {
    static func shouldStopSynchronously(for plan: PendantShutdownRecordModePlan) -> Bool {
        plan == .unavailable || plan == .alreadyRecording
    }
}

enum PendantWriteBackpressureAction: Equatable {
    case waitForCapacity
    case issue
    case none
}

struct PendantWriteBackpressureGate: Equatable {
    private(set) var requestJournalCount = 0
    private(set) var wasIssued = false
    var isAwaitingCapacityOrCompletion: Bool {
        requestJournalCount == 1
    }

    mutating func requestJournalDidCommit(canIssueNow: Bool) -> PendantWriteBackpressureAction {
        guard requestJournalCount == 0 else { return .none }
        requestJournalCount = 1
        guard canIssueNow else { return .waitForCapacity }
        wasIssued = true
        return .issue
    }

    mutating func capacityBecameAvailable() -> PendantWriteBackpressureAction {
        guard requestJournalCount == 1, !wasIssued else { return .none }
        wasIssued = true
        return .issue
    }
}

enum PendantWriteRequestAction: Sendable, Equatable {
    case abort(PendantCentralError)
    case waitForCapacity
    case issue
    case none
}

enum PendantWriteFailureRecordingGate {
    static func hasOutstandingWrite(hasActiveWrite: Bool, pendingWriteCount: Int) -> Bool {
        hasActiveWrite || pendingWriteCount > 0
    }
}

enum PendantStorageStatusPhysicalIssueGate {
    static func allows(_ action: PendantWriteRequestAction) -> Bool {
        action == .issue
    }

    static func allows(_ action: PendantWriteBackpressureAction) -> Bool {
        action == .issue
    }
}

enum PendantWriteFinalAction: Sendable, Equatable {
    case succeed
    case fail(PendantCentralError)
    case completeWithEvidenceFailure(PendantCentralError)
    case none
}

/// An allocated journal sequence must be submitted even when its write state became stale before
/// the asynchronous finalizer started. Otherwise a later disconnect event can wait forever for the
/// missing sequence. State validation deliberately happens only after the journal attempt.
@MainActor
enum PendantAllocatedWriteCompletionFinalizer {
    static func run(
        event: BLEJournalEvent?,
        journal: (BLEJournalEvent) async -> Bool,
        isCurrentCompletion: () -> Bool,
        applyCurrentCompletion: (Bool) -> Void
    ) async {
        let completionWasJournaled: Bool
        if let event {
            completionWasJournaled = await journal(event)
        } else {
            completionWasJournaled = false
        }
        guard isCurrentCompletion() else { return }
        applyCurrentCompletion(completionWasJournaled)
    }
}

struct PendantWriteOrchestrator {
    let policy: PendantWriteJournalPolicy
    private(set) var backpressureGate = PendantWriteBackpressureGate()
    private(set) var requestBegan = false
    private(set) var completionReceived = false
    private(set) var deferredJournalFailure: PendantCentralError?

    var isAwaitingCapacityOrCompletion: Bool {
        backpressureGate.isAwaitingCapacityOrCompletion
    }

    var wasIssued: Bool {
        backpressureGate.wasIssued
    }

    mutating func beginRequest(
        event: BLEJournalEvent?,
        canIssueNow: Bool,
        journal: @Sendable (BLEJournalEvent) async -> Bool
    ) async -> PendantWriteRequestAction {
        guard !requestBegan else { return .none }
        requestBegan = true
        let requestWasJournaled: Bool
        if let event {
            requestWasJournaled = await journal(event)
        } else {
            requestWasJournaled = false
        }
        switch PendantWriteRequestJournalGate.action(
            policy: policy,
            requestWasJournaled: requestWasJournaled,
            failureMessage: "write request was not journaled"
        ) {
        case .proceed:
            break
        case let .abort(error):
            return .abort(error)
        case let .issueAndSurface(error):
            deferredJournalFailure = error
        }
        switch backpressureGate.requestJournalDidCommit(canIssueNow: canIssueNow) {
        case .waitForCapacity: return .waitForCapacity
        case .issue: return .issue
        case .none: return .none
        }
    }

    mutating func capacityBecameAvailable() -> PendantWriteRequestAction {
        backpressureGate.capacityBecameAvailable() == .issue ? .issue : .none
    }

    mutating func receivePhysicalCompletion() -> Bool {
        guard wasIssued, !completionReceived else { return false }
        completionReceived = true
        return true
    }

    mutating func finalize(
        completionWasJournaled: Bool,
        bluetoothError: PendantCentralError?
    ) -> PendantWriteFinalAction {
        guard completionReceived else { return .none }
        if !completionWasJournaled {
            switch policy.failureDisposition("write completion was not journaled") {
            case let .abort(error):
                return .fail(error)
            case let .issueAndSurface(error):
                if deferredJournalFailure == nil {
                    deferredJournalFailure = error
                }
            }
        }
        if let bluetoothError {
            return .fail(bluetoothError)
        }
        if let deferredJournalFailure {
            return .completeWithEvidenceFailure(deferredJournalFailure)
        }
        return .succeed
    }
}

/// Serializes transport mode changes. Acquisition is intentionally uninterruptible: once a mode
/// operation queues, task cancellation cannot let a later operation overtake its safety cleanup.
@MainActor
final class PendantModeTransitionGate {
    private struct QueueDepthWaiter {
        let minimumCount: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var queueDepthWaiters: [QueueDepthWaiter] = []

    func acquire() async {
        if !isLocked {
            isLocked = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
            resumeSatisfiedQueueDepthWaiters()
        }
    }

    func release() {
        guard !waiters.isEmpty else {
            isLocked = false
            return
        }
        waiters.removeFirst().resume()
    }

    func waitForQueuedOperationCount(_ minimumCount: Int) async {
        guard waiters.count < minimumCount else { return }
        await withCheckedContinuation { continuation in
            queueDepthWaiters.append(QueueDepthWaiter(
                minimumCount: minimumCount,
                continuation: continuation
            ))
        }
    }

    private func resumeSatisfiedQueueDepthWaiters() {
        let satisfied = queueDepthWaiters.filter { waiters.count >= $0.minimumCount }
        queueDepthWaiters.removeAll { waiters.count >= $0.minimumCount }
        for waiter in satisfied {
            waiter.continuation.resume()
        }
    }
}

@MainActor
final class PendantAcceptedWorkBoundary {
    typealias Work = @MainActor @Sendable () async -> PendantCentralError?

    private enum Lifecycle {
        case accepting
        case sealed(flushCompleted: Bool)
    }

    private var callbackTail: Task<PendantCentralError?, Never>?
    private var journalTail: Task<PendantCentralError?, Never>?
    private var terminalFailure: PendantCentralError?
    private var revision = UUID()
    private var lifecycle: Lifecycle = .accepting

    var acceptsNewWork: Bool {
        if case .accepting = lifecycle {
            return true
        }
        return false
    }

    @discardableResult
    func enqueueCallback(_ work: @escaping Work) -> Bool {
        guard acceptsNewWork else { return false }
        let previous = callbackTail
        callbackTail = Task { @MainActor in
            let previousFailure = await previous?.value
            let workFailure = await work()
            return previousFailure ?? workFailure
        }
        revision = UUID()
        return true
    }

    @discardableResult
    func enqueueJournal(_ work: @escaping Work) -> Bool {
        guard acceptsNewWork else { return false }
        let previous = journalTail
        journalTail = Task { @MainActor in
            let previousFailure = await previous?.value
            let workFailure = await work()
            return previousFailure ?? workFailure
        }
        revision = UUID()
        return true
    }

    /// Keeps a synchronous delegate callback inside the accepted-work epoch while its evidence
    /// reaches the ordered durable sink. The transport transition is MainActor-isolated and may
    /// run only after that commit; a failed commit records and retains the boundary failure.
    @discardableResult
    func enqueueEvidenceTransition(
        event: BLEJournalEvent,
        sink: OrderedBLEEventSink,
        transition: @escaping @MainActor @Sendable () -> Void,
        recordFailure: @escaping @MainActor @Sendable (PendantCentralError) -> Void
    ) -> Bool {
        enqueueCallback {
            do {
                try await sink.journal(event)
            } catch {
                let failure = PendantCentralError.journalFailed(String(describing: error))
                recordFailure(failure)
                return failure
            }
            transition()
            return nil
        }
    }

    /// Waits until both accepted-work tails are terminal and no callback appended more work while
    /// either tail was suspended. The tails retain their first failure so a bundle with any failed
    /// persistence operation can never later cross a clean-close boundary.
    func flushAccepted() async throws {
        while true {
            let acceptedRevision = revision
            let acceptedCallbackTail = callbackTail
            let acceptedJournalTail = journalTail
            let callbackFailure = await acceptedCallbackTail?.value
            let journalFailure = await acceptedJournalTail?.value
            guard revision == acceptedRevision else { continue }
            if let failure = terminalFailure ?? callbackFailure ?? journalFailure {
                throw failure
            }
            return
        }
    }

    /// Closes the current acceptance epoch before waiting for its already accepted work. Because
    /// every caller is MainActor-isolated, sealing and the final enqueue decision are atomic.
    func sealAndFlushAccepted() async throws {
        seal()
        let acceptedCallbackTail = callbackTail
        let acceptedJournalTail = journalTail
        let callbackFailure = await acceptedCallbackTail?.value
        let journalFailure = await acceptedJournalTail?.value
        lifecycle = .sealed(flushCompleted: true)
        if terminalFailure == nil {
            terminalFailure = callbackFailure ?? journalFailure
        }
        if let failure = terminalFailure {
            throw failure
        }
    }

    func seal() {
        guard acceptsNewWork else { return }
        lifecycle = .sealed(flushCompleted: false)
        revision = UUID()
    }

    /// Reopens only after the preceding sealed epoch reached its terminal flush. A terminal
    /// persistence failure deliberately survives every epoch for the lifetime of this Central.
    @discardableResult
    func beginAcceptanceEpoch() -> Bool {
        guard terminalFailure == nil else { return false }
        switch lifecycle {
        case .accepting:
            return true
        case .sealed(flushCompleted: false):
            return false
        case .sealed(flushCompleted: true):
            callbackTail = nil
            journalTail = nil
            revision = UUID()
            lifecycle = .accepting
            return true
        }
    }

    /// Permanently poisons every future clean-close boundary after a failure that cannot be
    /// represented by an accepted task, such as exhaustion before a journal event can exist.
    func recordTerminalFailure(_ failure: PendantCentralError) {
        guard terminalFailure == nil else { return }
        terminalFailure = failure
        revision = UUID()
    }

    func cancelAll() {
        callbackTail?.cancel()
        journalTail?.cancel()
    }
}

@MainActor
enum PendantJournalSequenceAllocation {
    static func allocate(
        from allocator: inout JournalSequenceAllocator,
        poisoning acceptedWorkBoundary: PendantAcceptedWorkBoundary
    ) -> UInt64? {
        guard acceptedWorkBoundary.acceptsNewWork else { return nil }
        do {
            return try allocator.allocate()
        } catch {
            acceptedWorkBoundary.recordTerminalFailure(.journalSequenceExhausted)
            return nil
        }
    }
}

protocol PendantShutdownSleeping: Sendable {
    func sleep(for interval: Duration) async throws
}

private struct SystemPendantShutdownSleeper: PendantShutdownSleeping {
    func sleep(for interval: Duration) async throws {
        try await Task.sleep(for: interval)
    }
}

enum PendantConnectionDeadlinePhase: Sendable, Equatable {
    case connecting
    case cancelling
}

struct PendantConnectionDeadlineAttempt: Sendable, Equatable {
    let token: UUID
    let peripheralIdentifier: UUID
    let phase: PendantConnectionDeadlinePhase
}

enum PendantConnectionDeadlineRouter {
    static func event(
        for attempt: PendantConnectionDeadlineAttempt,
        currentAttempt: PendantConnectionDeadlineAttempt?,
        isCurrentPeripheralObject: Bool,
        transportState: TransportState,
        shouldReconnect: Bool,
        acceptsNewWork: Bool
    ) -> TransportEvent? {
        guard currentAttempt == attempt,
              isCurrentPeripheralObject,
              shouldReconnect,
              acceptsNewWork else { return nil }
        switch attempt.phase {
        case .connecting:
            guard transportState == .connecting(attempt.peripheralIdentifier) else { return nil }
            return .connectionTimedOut(attempt.peripheralIdentifier)
        case .cancelling:
            guard transportState == .disconnecting(attempt.peripheralIdentifier) else { return nil }
            return .connectionCancellationTimedOut(attempt.peripheralIdentifier)
        }
    }
}

enum PendantConnectionDeadlineReporting {
    static func error(
        for phase: PendantConnectionDeadlinePhase
    ) -> PendantCentralError? {
        switch phase {
        case .connecting: nil
        case .cancelling: .connectionCancellationTimedOut
        }
    }
}

@MainActor
final class PendantConnectionDeadlineBoundary {
    typealias TimeoutHandler = @MainActor @Sendable (PendantConnectionDeadlineAttempt) -> Void

    private let sleeper: any PendantShutdownSleeping
    private var timeoutTask: Task<Void, Never>?
    private(set) var currentAttempt: PendantConnectionDeadlineAttempt?

    init(sleeper: any PendantShutdownSleeping = SystemPendantShutdownSleeper()) {
        self.sleeper = sleeper
    }

    deinit {
        timeoutTask?.cancel()
    }

    @discardableResult
    func arm(
        peripheralIdentifier: UUID,
        phase: PendantConnectionDeadlinePhase,
        timeout: Duration,
        onTimeout: @escaping TimeoutHandler
    ) -> PendantConnectionDeadlineAttempt {
        cancel()
        let attempt = PendantConnectionDeadlineAttempt(
            token: UUID(),
            peripheralIdentifier: peripheralIdentifier,
            phase: phase
        )
        currentAttempt = attempt
        let sleeper = sleeper
        timeoutTask = Task { @MainActor [weak self] in
            do {
                try await sleeper.sleep(for: timeout)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.expire(attempt, onTimeout: onTimeout)
        }
        return attempt
    }

    func cancel() {
        currentAttempt = nil
        timeoutTask?.cancel()
        timeoutTask = nil
    }

    private func expire(
        _ attempt: PendantConnectionDeadlineAttempt,
        onTimeout: TimeoutHandler
    ) {
        guard currentAttempt == attempt else { return }
        timeoutTask = nil
        onTimeout(attempt)
        if currentAttempt == attempt {
            currentAttempt = nil
        }
    }
}

struct PendantDisconnectAttempt: Sendable, Equatable {
    let token: UUID
    let peripheralIdentifier: UUID
    let generation: UInt64
}

@MainActor
final class PendantDisconnectBoundary {
    private struct ArmedAttempt {
        let attempt: PendantDisconnectAttempt
        var didComplete = false
        var continuation: CheckedContinuation<Void, any Error>?
        var timeoutTask: Task<Void, Never>?
    }

    private let sleeper: any PendantShutdownSleeping
    private var armed: ArmedAttempt?

    init(sleeper: any PendantShutdownSleeping = SystemPendantShutdownSleeper()) {
        self.sleeper = sleeper
    }

    func arm(peripheralIdentifier: UUID, generation: UInt64) -> PendantDisconnectAttempt {
        precondition(armed == nil, "only one serialized disconnect attempt may be armed")
        let attempt = PendantDisconnectAttempt(
            token: UUID(),
            peripheralIdentifier: peripheralIdentifier,
            generation: generation
        )
        armed = ArmedAttempt(attempt: attempt)
        return attempt
    }

    func complete(peripheralIdentifier: UUID, generation: UInt64) {
        guard var armed,
              armed.attempt.peripheralIdentifier == peripheralIdentifier,
              armed.attempt.generation == generation
        else { return }
        armed.timeoutTask?.cancel()
        if let continuation = armed.continuation {
            self.armed = nil
            continuation.resume()
        } else {
            armed.didComplete = true
            self.armed = armed
        }
    }

    func wait(for attempt: PendantDisconnectAttempt, timeout: Duration) async throws {
        guard var armed, armed.attempt == attempt else { throw PendantCentralError.stopped }
        if armed.didComplete {
            self.armed = nil
            return
        }
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, any Error>) in
            armed.continuation = continuation
            let sleeper = self.sleeper
            armed.timeoutTask = Task { @MainActor [weak self] in
                do {
                    try await sleeper.sleep(for: timeout)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self?.timeOut(attempt)
            }
            self.armed = armed
        }
    }

    func isArmed(for attempt: PendantDisconnectAttempt) -> Bool {
        armed?.attempt == attempt
    }

    func matches(peripheralIdentifier: UUID, generation: UInt64) -> Bool {
        armed?.attempt.peripheralIdentifier == peripheralIdentifier
            && armed?.attempt.generation == generation
    }

    func cancel() {
        guard let armed else { return }
        armed.timeoutTask?.cancel()
        self.armed = nil
        armed.continuation?.resume(throwing: PendantCentralError.stopped)
    }

    private func timeOut(_ attempt: PendantDisconnectAttempt) {
        guard let armed, armed.attempt == attempt else { return }
        self.armed = nil
        armed.continuation?.resume(throwing: PendantCentralError.disconnectTimedOut)
    }
}

struct PendantStorageStatusAttempt: Sendable, Equatable {
    let token: UUID
    let connectionGeneration: UInt64
}

@MainActor
final class PendantStorageStatusBoundary {
    private struct ArmedAttempt {
        let attempt: PendantStorageStatusAttempt
        var requestSequence: UInt64?
        var result: Result<StorageState, PendantCentralError>?
        var continuation: CheckedContinuation<StorageState, any Error>?
        var timeoutTask: Task<Void, Never>?
    }

    private let sleeper: any PendantShutdownSleeping
    private var armed: ArmedAttempt?
    private var poisonedConnectionGeneration: UInt64?

    init(sleeper: any PendantShutdownSleeping = SystemPendantShutdownSleeper()) {
        self.sleeper = sleeper
    }

    func arm(connectionGeneration: UInt64) throws -> PendantStorageStatusAttempt {
        precondition(armed == nil, "only one serialized storage-status request may be armed")
        if let poisonedConnectionGeneration {
            guard poisonedConnectionGeneration != connectionGeneration else {
                throw PendantCentralError.storageStatusRequiresReconnect
            }
            self.poisonedConnectionGeneration = nil
        }
        let attempt = PendantStorageStatusAttempt(
            token: UUID(),
            connectionGeneration: connectionGeneration
        )
        armed = ArmedAttempt(attempt: attempt)
        return attempt
    }

    func markRequestIssued(
        attempt: PendantStorageStatusAttempt,
        requestSequence: UInt64
    ) -> Bool {
        guard var armed,
              armed.attempt == attempt,
              armed.requestSequence == nil,
              armed.result == nil
        else { return false }
        armed.requestSequence = requestSequence
        self.armed = armed
        return true
    }

    @discardableResult
    func complete(
        sequence: UInt64,
        connectionGeneration: UInt64,
        state: StorageState
    ) -> Bool {
        guard var armed,
              armed.attempt.connectionGeneration == connectionGeneration,
              let requestSequence = armed.requestSequence,
              sequence > requestSequence,
              armed.result == nil
        else { return false }
        armed.timeoutTask?.cancel()
        if let continuation = armed.continuation {
            self.armed = nil
            continuation.resume(returning: state)
        } else {
            armed.result = .success(state)
            self.armed = armed
        }
        return true
    }

    func fail(
        attempt: PendantStorageStatusAttempt,
        error: PendantCentralError
    ) {
        guard var armed, armed.attempt == attempt, armed.result == nil else { return }
        poisonConnectionGenerationIfRequestWasIssued(armed)
        armed.timeoutTask?.cancel()
        if let continuation = armed.continuation {
            self.armed = nil
            continuation.resume(throwing: error)
        } else {
            armed.result = .failure(error)
            self.armed = armed
        }
    }

    func failCurrent(_ error: PendantCentralError) {
        guard let attempt = armed?.attempt else { return }
        fail(attempt: attempt, error: error)
    }

    func cancel(_ attempt: PendantStorageStatusAttempt) {
        guard let armed, armed.attempt == attempt else { return }
        poisonConnectionGenerationIfRequestWasIssued(armed)
        armed.timeoutTask?.cancel()
        self.armed = nil
        armed.continuation?.resume(throwing: PendantCentralError.stopped)
    }

    func wait(
        for attempt: PendantStorageStatusAttempt,
        timeout: Duration
    ) async throws -> StorageState {
        guard var armed, armed.attempt == attempt else { throw PendantCentralError.stopped }
        if let result = armed.result {
            self.armed = nil
            return try result.get()
        }
        return try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<StorageState, any Error>) in
            armed.continuation = continuation
            let sleeper = self.sleeper
            armed.timeoutTask = Task { @MainActor [weak self] in
                do {
                    try await sleeper.sleep(for: timeout)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self?.fail(attempt: attempt, error: .storageStatusTimedOut)
            }
            self.armed = armed
        }
    }

    private func poisonConnectionGenerationIfRequestWasIssued(_ armed: ArmedAttempt) {
        guard armed.requestSequence != nil else { return }
        poisonedConnectionGeneration = armed.attempt.connectionGeneration
    }
}

enum PendantJournalIdentity {
    static func authoritativePeripheralIdentifier(current: UUID?) -> UUID? {
        current
    }

    static func rejectedCallbackMetadata(observed: UUID) -> [String: String] {
        ["observed_peripheral_identifier": observed.uuidString]
    }
}

@MainActor
enum PendantRecordModeCutoffSequencer {
    static func run(
        sendRecordMode: () async throws -> Void,
        transitionTransport: () throws -> Void,
        flushAcceptedWork: () async throws -> Void
    ) async throws {
        try await sendRecordMode()
        try transitionTransport()
        try await flushAcceptedWork()
    }
}

@MainActor
enum PendantShutdownSequencer {
    static func run(
        safeRecordToFlash: () async throws -> Void,
        recordFailure: (any Error) -> Void,
        disconnectTransport: () -> Void,
        awaitTransportTermination: () async throws -> Void,
        flushAcceptedWork: () async throws -> Void
    ) async throws {
        var deferredRecordFailure: (any Error)?
        do {
            try await safeRecordToFlash()
        } catch {
            recordFailure(error)
            deferredRecordFailure = error
        }
        disconnectTransport()
        var lifecycleFailure: (any Error)?
        do {
            try await awaitTransportTermination()
        } catch {
            lifecycleFailure = error
        }
        do {
            try await flushAcceptedWork()
        } catch {
            if lifecycleFailure == nil {
                lifecycleFailure = error
            }
        }
        if let lifecycleFailure {
            throw lifecycleFailure
        }
        if let deferredRecordFailure {
            throw deferredRecordFailure
        }
    }
}

/// Cleanup connections must disconnect without changing the Pendant's mode. Keeping the
/// restorative write out of this sequencer's interface makes that constraint structural.
@MainActor
enum PendantCleanupDisconnectSequencer {
    static func run(
        disconnectTransport: () -> Void,
        awaitTransportTermination: () async throws -> Void,
        flushAcceptedWork: () async throws -> Void
    ) async throws {
        disconnectTransport()
        var lifecycleFailure: (any Error)?
        do {
            try await awaitTransportTermination()
        } catch {
            lifecycleFailure = error
        }
        do {
            try await flushAcceptedWork()
        } catch {
            if lifecycleFailure == nil {
                lifecycleFailure = error
            }
        }
        if let lifecycleFailure {
            throw lifecycleFailure
        }
    }
}

enum PendantShutdownRecordModePlan: Equatable {
    case stopDrainCoordinator
    case releaseCoordinatorThenSendRecord
    case releaseCoordinator
    case sendRecordToFlash
    case alreadyRecording
    case unavailable

    static func plan(
        transportState: TransportState,
        hasDrainCoordinator: Bool
    ) -> Self {
        switch transportState {
        case .ready, .live:
            return hasDrainCoordinator ? .releaseCoordinatorThenSendRecord : .sendRecordToFlash
        case .drainingFlash:
            return hasDrainCoordinator ? .stopDrainCoordinator : .sendRecordToFlash
        case .recordingToFlash:
            return hasDrainCoordinator ? .releaseCoordinator : .alreadyRecording
        default: return .unavailable
        }
    }

    var requiresDrainRelease: Bool {
        switch self {
        case .stopDrainCoordinator, .releaseCoordinatorThenSendRecord, .releaseCoordinator:
            true
        case .sendRecordToFlash, .alreadyRecording, .unavailable:
            false
        }
    }

    func requiresRestorativeWrite(after release: PendantDrainReleaseOutcome) -> Bool {
        switch self {
        case .sendRecordToFlash:
            true
        case .stopDrainCoordinator, .releaseCoordinatorThenSendRecord, .releaseCoordinator:
            release != .recordModeConfirmed
        case .alreadyRecording, .unavailable:
            false
        }
    }
}

public enum PendantGATTProperty: String, Codable, CaseIterable, Sendable, Comparable, Hashable {
    case broadcast
    case read
    case writeWithoutResponse
    case write
    case notify
    case indicate
    case authenticatedSignedWrites
    case extendedProperties
    case notifyEncryptionRequired
    case indicateEncryptionRequired

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.sortOrder < rhs.sortOrder
    }

    private var sortOrder: Int {
        Self.allCases.firstIndex(of: self) ?? Int.max
    }
}

public struct PendantGATTDescriptor: Codable, Equatable, Sendable {
    public let uuid: String

    public init(uuid: String) {
        self.uuid = uuid.uppercased()
    }
}

public struct PendantGATTCharacteristic: Codable, Equatable, Sendable {
    public let uuid: String
    public let properties: [PendantGATTProperty]
    public var descriptors: [PendantGATTDescriptor]

    public init(
        uuid: String,
        properties: [PendantGATTProperty],
        descriptors: [PendantGATTDescriptor] = []
    ) {
        self.uuid = uuid.uppercased()
        self.properties = Array(Set(properties)).sorted()
        self.descriptors = descriptors.sorted { $0.uuid < $1.uuid }
    }
}

public struct PendantGATTService: Codable, Equatable, Sendable {
    public let uuid: String
    public let isPrimary: Bool
    public var characteristics: [PendantGATTCharacteristic]

    public init(
        uuid: String,
        isPrimary: Bool,
        characteristics: [PendantGATTCharacteristic] = []
    ) {
        self.uuid = uuid.uppercased()
        self.isPrimary = isPrimary
        self.characteristics = characteristics.sorted { $0.uuid < $1.uuid }
    }
}

public struct PendantGATTTree: Codable, Equatable, Sendable {
    public private(set) var services: [PendantGATTService]

    public init(services: [PendantGATTService] = []) {
        self.services = services.sorted { $0.uuid < $1.uuid }
    }

    mutating func replaceServices(_ services: [PendantGATTService]) {
        self.services = services.sorted { $0.uuid < $1.uuid }
    }

    mutating func replaceCharacteristics(
        serviceUUID: String,
        characteristics: [PendantGATTCharacteristic]
    ) {
        let canonicalServiceUUID = serviceUUID.uppercased()
        guard let index = services.firstIndex(where: { $0.uuid == canonicalServiceUUID }) else {
            services.append(PendantGATTService(
                uuid: canonicalServiceUUID,
                isPrimary: false,
                characteristics: characteristics
            ))
            services.sort { $0.uuid < $1.uuid }
            return
        }
        services[index].characteristics = characteristics.sorted { $0.uuid < $1.uuid }
    }

    mutating func replaceDescriptors(
        serviceUUID: String,
        characteristicUUID: String,
        descriptors: [PendantGATTDescriptor]
    ) {
        let canonicalServiceUUID = serviceUUID.uppercased()
        let canonicalCharacteristicUUID = characteristicUUID.uppercased()
        guard let serviceIndex = services.firstIndex(where: { $0.uuid == canonicalServiceUUID }),
              let characteristicIndex = services[serviceIndex].characteristics.firstIndex(
                  where: { $0.uuid == canonicalCharacteristicUUID }
              )
        else { return }
        services[serviceIndex].characteristics[characteristicIndex].descriptors = descriptors.sorted {
            $0.uuid < $1.uuid
        }
    }
}

struct PendantJournalEvidence: Equatable, Sendable {
    let kind: BLEJournalEventKind
    let message: String
    let metadata: [String: String]
}

struct PendantPendingDiscoveryCallbacks<Key: Hashable> {
    private var pending: Set<Key> = []

    var isComplete: Bool {
        pending.isEmpty
    }

    mutating func begin(_ keys: some Sequence<Key>) {
        pending = Set(keys)
    }

    mutating func issue(_ keys: some Sequence<Key>) {
        pending.formUnion(keys)
    }

    mutating func complete(_ key: Key) -> Bool {
        pending.remove(key) != nil
    }
}

struct PendantScanEvidence {
    private var discoveryCount: UInt64?

    mutating func start(
        serviceUUID: String,
        allowsDuplicates: Bool
    ) -> PendantJournalEvidence {
        discoveryCount = 0
        return PendantJournalEvidence(
            kind: .modeTransition,
            message: "known-service scan started",
            metadata: [
                "allows_duplicates": String(allowsDuplicates),
                "observation": "scan_start",
                "service_filter": serviceUUID.uppercased(),
            ]
        )
    }

    mutating func recordDiscovery() {
        guard let count = discoveryCount else { return }
        discoveryCount = count == UInt64.max ? UInt64.max : count + 1
    }

    mutating func stop() -> PendantJournalEvidence? {
        guard let discoveryCount else { return nil }
        self.discoveryCount = nil
        return PendantJournalEvidence(
            kind: .modeTransition,
            message: "known-service scan stopped",
            metadata: [
                "discovery_count": String(discoveryCount),
                "observation": "scan_stop",
            ]
        )
    }
}

enum PendantBluetoothEvidence {
    static func observation(
        authorization: PendantBluetoothAuthorization,
        state: PendantBluetoothState
    ) -> PendantJournalEvidence {
        PendantJournalEvidence(
            kind: .modeTransition,
            message: "CoreBluetooth authorization/radio observation",
            metadata: [
                "authorization": authorization.rawValue,
                "observation": "bluetooth_state",
                "radio_state": state.rawValue,
            ]
        )
    }
}

enum PendantRXSubscriptionEvidence {
    static func observation(
        serviceUUID: String,
        characteristicUUID: String,
        isNotifying: Bool,
        errorDescription: String?
    ) -> PendantJournalEvidence {
        let succeeded = errorDescription == nil && isNotifying
        var metadata = [
            "characteristic_uuid": characteristicUUID.uppercased(),
            "is_notifying": String(isNotifying),
            "observation": "rx_subscription",
            "result": succeeded ? "success" : "failure",
            "service_uuid": serviceUUID.uppercased(),
        ]
        if let errorDescription {
            metadata["error"] = errorDescription
        }
        return PendantJournalEvidence(
            kind: succeeded ? .modeTransition : .transportError,
            message: succeeded ? "RX subscription succeeded" : "RX subscription failed",
            metadata: metadata
        )
    }
}

struct PendantGATTDiscoveryError: Codable, Equatable, Sendable {
    enum Stage: String, Codable, Sendable {
        case services
        case characteristics
        case descriptors
    }

    let stage: Stage
    let serviceUUID: String?
    let characteristicUUID: String?
    let message: String

    init(
        stage: Stage,
        serviceUUID: String? = nil,
        characteristicUUID: String? = nil,
        message: String
    ) {
        self.stage = stage
        self.serviceUUID = serviceUUID?.uppercased()
        self.characteristicUUID = characteristicUUID?.uppercased()
        self.message = message
    }
}

struct PendantGATTDiscoveryEvidence: Codable, Equatable, Sendable {
    let tree: PendantGATTTree
    let callbacksComplete: Bool
    let errors: [PendantGATTDiscoveryError]
    let isComplete: Bool

    init(
        tree: PendantGATTTree,
        callbacksComplete: Bool,
        errors: [PendantGATTDiscoveryError]
    ) {
        self.tree = tree
        self.callbacksComplete = callbacksComplete
        self.errors = errors.sorted { lhs, rhs in
            let lhsKey = [
                lhs.stage.rawValue,
                lhs.serviceUUID ?? "",
                lhs.characteristicUUID ?? "",
                lhs.message,
            ]
            let rhsKey = [
                rhs.stage.rawValue,
                rhs.serviceUUID ?? "",
                rhs.characteristicUUID ?? "",
                rhs.message,
            ]
            return lhsKey.lexicographicallyPrecedes(rhsKey)
        }
        isComplete = callbacksComplete && errors.isEmpty
    }

    func canonicalJSONString() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try String(decoding: encoder.encode(self), as: UTF8.self)
    }

    static func missingRequiredService(
        tree: PendantGATTTree,
        requiredServiceUUID: String
    ) -> Self {
        let canonicalUUID = requiredServiceUUID.uppercased()
        return Self(
            tree: tree,
            callbacksComplete: true,
            errors: [PendantGATTDiscoveryError(
                stage: .services,
                serviceUUID: canonicalUUID,
                message: "required service \(canonicalUUID) is absent"
            )]
        )
    }
}

public enum PendantBluetoothAuthorization: String, Codable, Sendable {
    case notDetermined
    case restricted
    case denied
    case allowed
}

public enum PendantBluetoothState: String, Codable, Sendable {
    case unknown
    case resetting
    case unsupported
    case unauthorized
    case poweredOff
    case poweredOn
}

public struct PendantTransportCounters: Codable, Equatable, Sendable {
    public var discoveries: UInt64
    public var connections: UInt64
    public var disconnections: UInt64
    public var notifications: UInt64
    public var notificationBytes: UInt64
    public var fragmentsWaiting: UInt64
    public var fragmentsDiscarded: UInt64
    public var liveFrames: UInt64
    public var liveFrameBytes: UInt64
    public var writesRequested: UInt64
    public var writesCompleted: UInt64
    public var writesFailed: UInt64

    public init(
        discoveries: UInt64 = 0,
        connections: UInt64 = 0,
        disconnections: UInt64 = 0,
        notifications: UInt64 = 0,
        notificationBytes: UInt64 = 0,
        fragmentsWaiting: UInt64 = 0,
        fragmentsDiscarded: UInt64 = 0,
        liveFrames: UInt64 = 0,
        liveFrameBytes: UInt64 = 0,
        writesRequested: UInt64 = 0,
        writesCompleted: UInt64 = 0,
        writesFailed: UInt64 = 0
    ) {
        self.discoveries = discoveries
        self.connections = connections
        self.disconnections = disconnections
        self.notifications = notifications
        self.notificationBytes = notificationBytes
        self.fragmentsWaiting = fragmentsWaiting
        self.fragmentsDiscarded = fragmentsDiscarded
        self.liveFrames = liveFrames
        self.liveFrameBytes = liveFrameBytes
        self.writesRequested = writesRequested
        self.writesCompleted = writesCompleted
        self.writesFailed = writesFailed
    }
}

public struct PendantCentralSnapshot: Equatable, Sendable {
    public var authorization: PendantBluetoothAuthorization
    public var bluetoothState: PendantBluetoothState
    public var transportState: TransportState
    public var peripheralIdentifier: UUID?
    public var peripheralName: String?
    public var rssi: Int?
    public var gatt: PendantGATTTree
    public var batteryLevel: Int?
    public var reconnectAttempt: Int
    public var lastError: PendantCentralError?
    public var counters: PendantTransportCounters
    public var storageState: StorageState?
    public var drain: FlashDrainSnapshot?
    /// Distinguishes an attached or deliberately retained coordinator from historical drain data.
    public var hasActiveDrainAssociation: Bool
    public var canWriteWithResponse: Bool
    public var canWriteWithoutResponse: Bool

    public init(
        authorization: PendantBluetoothAuthorization = .notDetermined,
        bluetoothState: PendantBluetoothState = .unknown,
        transportState: TransportState = .idle,
        peripheralIdentifier: UUID? = nil,
        peripheralName: String? = nil,
        rssi: Int? = nil,
        gatt: PendantGATTTree = .init(),
        batteryLevel: Int? = nil,
        reconnectAttempt: Int = 0,
        lastError: PendantCentralError? = nil,
        counters: PendantTransportCounters = .init(),
        storageState: StorageState? = nil,
        drain: FlashDrainSnapshot? = nil,
        hasActiveDrainAssociation: Bool = false,
        canWriteWithResponse: Bool = false,
        canWriteWithoutResponse: Bool = false
    ) {
        self.authorization = authorization
        self.bluetoothState = bluetoothState
        self.transportState = transportState
        self.peripheralIdentifier = peripheralIdentifier
        self.peripheralName = peripheralName
        self.rssi = rssi
        self.gatt = gatt
        self.batteryLevel = batteryLevel
        self.reconnectAttempt = reconnectAttempt
        self.lastError = lastError
        self.counters = counters
        self.storageState = storageState
        self.drain = drain
        self.hasActiveDrainAssociation = hasActiveDrainAssociation
        self.canWriteWithResponse = canWriteWithResponse
        self.canWriteWithoutResponse = canWriteWithoutResponse
    }
}

public protocol PendantLiveFrameSink: Sendable {
    func receive(frames: [Data], sourceSequence: UInt64) async throws
}

enum OrderedJournalError: Error, Sendable, Equatable {
    case conflictingSequence(UInt64)
    case staleSequence(UInt64)
    case downstreamFailed(String)
}

/// Serializes journal commits by their MainActor-assigned sequence while allowing later callers to
/// enqueue independently of the notification decoder. This keeps a coordinator response write from
/// overtaking a callback that is already waiting to be decoded.
actor OrderedBLEEventSink: BLEEventSink {
    private struct PendingJournal {
        let event: BLEJournalEvent
        var continuations: [CheckedContinuation<Void, any Error>]
        var retainIdentityForReplay: Bool
    }

    private let downstream: any BLEEventSink
    private var nextSequence: UInt64
    private var pending: [UInt64: PendingJournal] = [:]
    private var isDraining = false
    private var terminalError: OrderedJournalError?
    private var bufferWaiters: [UInt64: [CheckedContinuation<Void, Never>]] = [:]
    private var committedEventsAwaitingReplay: [UInt64: BLEJournalEvent] = [:]
    private var inFlightEvent: BLEJournalEvent?
    private var inFlightContinuations: [CheckedContinuation<Void, any Error>] = []
    private var inFlightRetainsIdentityForReplay = false
    private var sequenceExhausted = false

    init(downstream: any BLEEventSink, initialSequence: UInt64 = 0) {
        self.downstream = downstream
        nextSequence = initialSequence
    }

    func journal(_ event: BLEJournalEvent) async throws {
        try await enqueueJournal(event, retainIdentityForReplay: false)
    }

    func prepareFlashDrain(storageState: StorageState) async throws {
        try await downstream.prepareFlashDrain(storageState: storageState)
    }

    func journalExpectingReplay(_ event: BLEJournalEvent) async throws {
        try await enqueueJournal(event, retainIdentityForReplay: true)
    }

    private func enqueueJournal(
        _ event: BLEJournalEvent,
        retainIdentityForReplay: Bool
    ) async throws {
        if sequenceExhausted {
            guard let committed = committedEventsAwaitingReplay[event.sequence] else {
                throw OrderedJournalError.downstreamFailed("journal sequence exhausted")
            }
            guard committed == event else {
                throw OrderedJournalError.conflictingSequence(event.sequence)
            }
            committedEventsAwaitingReplay.removeValue(forKey: event.sequence)
            return
        }
        if event.sequence < nextSequence {
            guard let committed = committedEventsAwaitingReplay[event.sequence] else {
                throw OrderedJournalError.staleSequence(event.sequence)
            }
            guard committed == event else {
                throw OrderedJournalError.conflictingSequence(event.sequence)
            }
            committedEventsAwaitingReplay.removeValue(forKey: event.sequence)
            return
        }
        if let terminalError {
            throw terminalError
        }
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, any Error>) in
            if let inFlightEvent, inFlightEvent.sequence == event.sequence {
                guard inFlightEvent == event else {
                    continuation.resume(throwing: OrderedJournalError.conflictingSequence(event.sequence))
                    return
                }
                inFlightRetainsIdentityForReplay = inFlightRetainsIdentityForReplay
                    || retainIdentityForReplay
                inFlightContinuations.append(continuation)
                return
            }
            if var existing = pending[event.sequence] {
                guard existing.event == event else {
                    continuation.resume(throwing: OrderedJournalError.conflictingSequence(event.sequence))
                    return
                }
                existing.continuations.append(continuation)
                existing.retainIdentityForReplay = existing.retainIdentityForReplay
                    || retainIdentityForReplay
                pending[event.sequence] = existing
            } else {
                pending[event.sequence] = PendingJournal(
                    event: event,
                    continuations: [continuation],
                    retainIdentityForReplay: retainIdentityForReplay
                )
                let waiters = bufferWaiters.removeValue(forKey: event.sequence) ?? []
                for waiter in waiters {
                    waiter.resume()
                }
            }
            guard !isDraining else { return }
            isDraining = true
            Task { await self.drainJournal() }
        }
    }

    func waitUntilBuffered(sequence: UInt64) async {
        if pending[sequence] != nil {
            return
        }
        await withCheckedContinuation { continuation in
            bufferWaiters[sequence, default: []].append(continuation)
        }
    }

    private func drainJournal() async {
        while let entry = pending.removeValue(forKey: nextSequence) {
            inFlightEvent = entry.event
            inFlightContinuations = entry.continuations
            inFlightRetainsIdentityForReplay = entry.retainIdentityForReplay
            do {
                try await downstream.journal(entry.event)
                if inFlightRetainsIdentityForReplay {
                    committedEventsAwaitingReplay[entry.event.sequence] = entry.event
                }
                let continuations = inFlightContinuations
                inFlightEvent = nil
                inFlightContinuations.removeAll(keepingCapacity: true)
                inFlightRetainsIdentityForReplay = false
                for continuation in continuations {
                    continuation.resume()
                }
                if nextSequence < UInt64.max {
                    nextSequence += 1
                } else {
                    sequenceExhausted = true
                    isDraining = false
                    return
                }
            } catch {
                let failure = OrderedJournalError.downstreamFailed(String(describing: error))
                terminalError = failure
                let continuations = inFlightContinuations
                inFlightEvent = nil
                inFlightContinuations.removeAll(keepingCapacity: true)
                inFlightRetainsIdentityForReplay = false
                for continuation in continuations {
                    continuation.resume(throwing: failure)
                }
                failPending(with: failure)
                isDraining = false
                return
            }
        }
        isDraining = false
    }

    private func failPending(with error: OrderedJournalError) {
        let entries = pending.values
        pending.removeAll()
        for entry in entries {
            for continuation in entry.continuations {
                continuation.resume(throwing: error)
            }
        }
    }

    func persist(page: FlashPage) async throws -> PageCommit {
        try await downstream.persist(page: page)
    }

    func acknowledgementDecision(
        mode: AcknowledgementMode,
        manualThrough: Int?
    ) async -> AcknowledgementDecision {
        await downstream.acknowledgementDecision(mode: mode, manualThrough: manualThrough)
    }

    func markAcknowledgementSent(upToIndex: Int) async throws {
        try await downstream.markAcknowledgementSent(upToIndex: upToIndex)
    }
}

enum PendantPipelineAction: Sendable {
    case installDrainCoordinator(FlashDrainCoordinator?, associationToken: UUID?)
    case journal(BLEJournalEvent)
    case liveNotification(BLEJournalEvent)
    case statusNotification(BLEJournalEvent)
    case drainNotification(BLEJournalEvent)
    case batteryValue(BLEJournalEvent)
    case discardLiveFragments
}

enum PendantPipelineOutcome: Sendable, Equatable {
    case journaled
    case liveWaiting(received: Int, expected: Int)
    case liveDuplicate
    case liveFrames(count: Int, bytes: Int)
    case storageState(sequence: UInt64, state: StorageState)
    case drain(associationToken: UUID?, snapshot: FlashDrainSnapshot)
    case batteryLevel(Int)
    case fragmentsDiscarded(Int)
    case failure(PendantCentralError)
}

private extension PendantPipelineOutcome {
    var captureBoundaryFailure: PendantCentralError? {
        guard case let .failure(error) = self else { return nil }
        return error
    }
}

private extension AcknowledgementConfirmationOutcome {
    var consumedPromotedAuthorization: Bool {
        switch self {
        case let .sent(_, consumed),
             let .rejected(_, consumed),
             let .failed(_, consumed):
            consumed
        }
    }
}

actor PendantCallbackPipeline {
    private struct QueuedAction {
        let action: PendantPipelineAction
        let continuation: CheckedContinuation<PendantPipelineOutcome, Never>
    }

    private struct QueueDepthWaiter {
        let minimum: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private let eventSink: any BLEEventSink
    private let liveFrameSink: (any PendantLiveFrameSink)?
    private let limits: ProtocolLimits
    private var liveReassembler: FragmentReassembler
    private weak var drainCoordinator: FlashDrainCoordinator?
    private var drainAssociationToken: UUID?
    private var queuedActions: [QueuedAction] = []
    private var isDrainingQueue = false
    private var queueDepthWaiters: [QueueDepthWaiter] = []

    init(
        eventSink: any BLEEventSink,
        liveFrameSink: (any PendantLiveFrameSink)? = nil,
        limits: ProtocolLimits = .init()
    ) {
        self.eventSink = eventSink
        self.liveFrameSink = liveFrameSink
        self.limits = limits
        liveReassembler = FragmentReassembler(
            limits: limits,
            completedSingleFragmentConflictPolicy: .acceptAsNewMessage
        )
    }

    func installDrainCoordinator(
        _ coordinator: FlashDrainCoordinator?,
        associationToken: UUID? = nil
    ) async {
        _ = await process(.installDrainCoordinator(
            coordinator,
            associationToken: associationToken
        ))
    }

    func process(_ action: PendantPipelineAction) async -> PendantPipelineOutcome {
        await withCheckedContinuation { continuation in
            queuedActions.append(QueuedAction(action: action, continuation: continuation))
            resumeSatisfiedQueueDepthWaiters()
            guard !isDrainingQueue else { return }
            isDrainingQueue = true
            Task { await self.drainQueue() }
        }
    }

    func waitUntilQueuedActionCount(atLeast minimum: Int) async {
        guard queuedActions.count < minimum else { return }
        await withCheckedContinuation { continuation in
            queueDepthWaiters.append(QueueDepthWaiter(
                minimum: minimum,
                continuation: continuation
            ))
        }
    }

    private func resumeSatisfiedQueueDepthWaiters() {
        var remaining: [QueueDepthWaiter] = []
        for waiter in queueDepthWaiters {
            if queuedActions.count >= waiter.minimum {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        queueDepthWaiters = remaining
    }

    private func drainQueue() async {
        while !queuedActions.isEmpty {
            let queued = queuedActions.removeFirst()
            let outcome = await processNext(queued.action)
            queued.continuation.resume(returning: outcome)
        }
        isDrainingQueue = false
    }

    private func processNext(_ action: PendantPipelineAction) async -> PendantPipelineOutcome {
        switch action {
        case let .installDrainCoordinator(coordinator, associationToken):
            drainCoordinator = coordinator
            drainAssociationToken = coordinator == nil ? nil : associationToken
            return .journaled
        case .discardLiveFragments:
            return .fragmentsDiscarded(liveReassembler.discardIncomplete().count)
        case let .journal(event):
            return await journal(event) ? .journaled : .failure(.journalFailed("event sink rejected event"))
        case let .liveNotification(event):
            guard await journal(event) else {
                return .failure(.journalFailed("event sink rejected notification"))
            }
            guard event.kind == .notification, let payload = event.payload else {
                return .failure(.notificationDecodeFailed)
            }
            do {
                if try PendantPayloadDecoder.requestResponseID(from: payload, limits: limits) != nil {
                    return .journaled
                }
                if let storageState = try PendantPayloadDecoder.storageState(
                    from: payload,
                    limits: limits
                ) {
                    return .storageState(sequence: event.sequence, state: storageState)
                }
                let fragment = try BLEFragment.decode(payload, limits: limits)
                switch try liveReassembler.ingest(fragment) {
                case let .waiting(received, expected):
                    return .liveWaiting(received: received, expected: expected)
                case .duplicate:
                    return .liveDuplicate
                case let .complete(_, assembled):
                    let frames = try PendantPayloadDecoder.liveFrames(from: assembled, limits: limits)
                    if let liveFrameSink {
                        do {
                            try await liveFrameSink.receive(
                                frames: frames,
                                sourceSequence: event.sequence
                            )
                        } catch {
                            return .failure(.liveFrameSinkFailed(String(describing: error)))
                        }
                    }
                    let byteCount = frames.reduce(into: 0) { total, frame in
                        let (sum, overflow) = total.addingReportingOverflow(frame.count)
                        total = overflow ? Int.max : sum
                    }
                    return .liveFrames(count: frames.count, bytes: byteCount)
                }
            } catch {
                return .failure(.notificationDecodeFailed)
            }
        case let .statusNotification(event):
            guard await journal(event) else {
                return .failure(.journalFailed("event sink rejected status"))
            }
            guard let payload = event.payload else { return .journaled }
            do {
                if try PendantPayloadDecoder.requestResponseID(from: payload, limits: limits) != nil {
                    return .journaled
                }
                guard let state = try PendantPayloadDecoder.storageState(from: payload, limits: limits) else {
                    return .journaled
                }
                return .storageState(sequence: event.sequence, state: state)
            } catch {
                return .failure(.notificationDecodeFailed)
            }
        case let .drainNotification(event):
            guard let drainCoordinator else {
                return .failure(.coreBluetooth("flash drain coordinator is unavailable"))
            }
            await drainCoordinator.receive(notification: event)
            return .drain(
                associationToken: drainAssociationToken,
                snapshot: await drainCoordinator.snapshot
            )
        case let .batteryValue(event):
            guard await journal(event) else {
                return .failure(.journalFailed("event sink rejected battery value"))
            }
            guard let payload = event.payload, let level = payload.first else {
                return .failure(.notificationDecodeFailed)
            }
            return .batteryLevel(Int(level))
        }
    }

    private func journal(_ event: BLEJournalEvent) async -> Bool {
        do {
            try await eventSink.journal(event)
            return true
        } catch {
            return false
        }
    }
}

@MainActor
public final class PendantCentral: NSObject, ObservableObject {
    public static let restorationIdentifier = "org.example.PendantHarness.central"

    @Published public private(set) var snapshot: PendantCentralSnapshot

    public var snapshotHandler: (@MainActor @Sendable (PendantCentralSnapshot) -> Void)? {
        didSet {
            lastDeliveredSnapshot = nil
            publish()
        }
    }

    public var knownPeripheralIdentifier: UUID? {
        didSet {
            if let knownPeripheralIdentifier {
                snapshot.peripheralIdentifier = knownPeripheralIdentifier
            }
            publish()
        }
    }

    public var canSendWithResponse: Bool {
        txCharacteristic?.properties.contains(.write) == true
    }

    private struct PendingWrite {
        let token: UUID
        let command: PendantCommand
        let requirement: PendantWriteRequirement
        let journalPolicy: PendantWriteJournalPolicy
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct ActiveWrite {
        let pending: PendingWrite
        let encoded: Data
        let kind: PendantWriteKind
        let connectionGeneration: UInt64
        var orchestrator: PendantWriteOrchestrator
        var requestJournalSequence: UInt64?
    }

    private let eventSink: OrderedBLEEventSink
    private let callbackPipeline: PendantCallbackPipeline
    private let timeSource: any PendantTimeProviding
    private let protocolLimits: ProtocolLimits
    private let connectionTimeout: Duration
    private let writeTimeout: Duration
    private let disconnectTimeout: Duration
    private let storageStatusTimeout: Duration
    private let mode: PendantCentralMode
    private let acceptedWorkBoundary = PendantAcceptedWorkBoundary()
    private let connectionDeadlineBoundary = PendantConnectionDeadlineBoundary()
    private let disconnectBoundary = PendantDisconnectBoundary()
    private let statusBoundary = PendantStorageStatusBoundary()
    private let requiredPeripheralIdentifier: UUID?
    private var selectedPeripheralIdentifier: UUID?

    private var reducer = TransportReducer()
    private var commandEncoder = CommandEncoder()
    private var centralManager: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var txCharacteristic: CBCharacteristic?
    private var rxCharacteristic: CBCharacteristic?
    private var batteryCharacteristic: CBCharacteristic?
    private var pendingServiceDiscoveries: Set<ObjectIdentifier> = []
    private var pendingDescriptorDiscoveries =
        PendantPendingDiscoveryCallbacks<ObjectIdentifier>()
    private var gattDiscoveryErrors: [PendantGATTDiscoveryError] = []
    private var gattSnapshotJournaled = false
    private var serviceGenerations: [ObjectIdentifier: UInt64] = [:]
    private var characteristicGenerations: [ObjectIdentifier: UInt64] = [:]
    private var pendingWrites: [PendingWrite] = []
    private var activeWrite: ActiveWrite?
    private var pendingStatusAttempt: PendantStorageStatusAttempt?
    private var statusProbeDidRequestStorageStatus = false
    private var writeTimeoutTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var drainObservationTask: Task<Void, Never>?
    private var drainCoordinator: FlashDrainCoordinator?
    private var drainAcknowledgementMode: AcknowledgementMode?
    private var drainAssociationToken: UUID?
    private var drainMutationToken = UUID()
    private let modeTransitionGate = PendantModeTransitionGate()
    private var journalSequenceAllocator: JournalSequenceAllocator
    private var shouldReconnect = false
    private var connectionGeneration: UInt64 = 0
    private var scanEvidence = PendantScanEvidence()
    private var lastDeliveredSnapshot: PendantCentralSnapshot?

    private let serviceUUID = CBUUID(string: PendantUUIDs.service)
    private let txUUID = CBUUID(string: PendantUUIDs.tx)
    private let rxUUID = CBUUID(string: PendantUUIDs.rx)
    private let batteryServiceUUID = CBUUID(string: "180F")
    private let batteryLevelUUID = CBUUID(string: "2A19")

    public init(
        eventSink: any BLEEventSink,
        knownPeripheralIdentifier: UUID? = nil,
        liveFrameSink: (any PendantLiveFrameSink)? = nil,
        timeSource: any PendantTimeProviding = SystemPendantTimeSource(),
        protocolLimits: ProtocolLimits = .init(),
        connectionTimeout: Duration = .seconds(12),
        writeTimeout: Duration = .seconds(8),
        disconnectTimeout: Duration = .seconds(8),
        storageStatusTimeout: Duration = .seconds(8),
        initialJournalSequence: UInt64 = 0,
        mode: PendantCentralMode = .full
    ) {
        let orderedEventSink = OrderedBLEEventSink(
            downstream: eventSink,
            initialSequence: initialJournalSequence
        )
        self.eventSink = orderedEventSink
        requiredPeripheralIdentifier = knownPeripheralIdentifier
        selectedPeripheralIdentifier = knownPeripheralIdentifier
        self.knownPeripheralIdentifier = knownPeripheralIdentifier
        self.timeSource = timeSource
        self.protocolLimits = protocolLimits
        self.connectionTimeout = connectionTimeout
        self.writeTimeout = writeTimeout
        self.disconnectTimeout = disconnectTimeout
        self.storageStatusTimeout = storageStatusTimeout
        self.mode = mode
        journalSequenceAllocator = JournalSequenceAllocator(initialValue: initialJournalSequence)
        callbackPipeline = PendantCallbackPipeline(
            eventSink: orderedEventSink,
            liveFrameSink: liveFrameSink,
            limits: protocolLimits
        )
        snapshot = PendantCentralSnapshot(peripheralIdentifier: knownPeripheralIdentifier)
        super.init()
    }

    deinit {
        reconnectTask?.cancel()
        writeTimeoutTask?.cancel()
        drainObservationTask?.cancel()
    }

    public func start() {
        guard reducer.state == .idle else { return }
        guard acceptedWorkBoundary.beginAcceptanceEpoch() else { return }
        shouldReconnect = true
        reduce(.start)
    }

    public func stop() async throws {
        if mode == .statusProbe {
            try await shutdownStatusProbe(
                expectedPeripheralIdentifier: requiredPeripheralIdentifier
                    ?? selectedPeripheralIdentifier
            )
            return
        }
        await acquireModeTransition()
        defer { releaseModeTransition() }
        shouldReconnect = false
        connectionDeadlineBoundary.cancel()
        _ = beginDrainMutation()
        reconnectTask?.cancel()
        reconnectTask = nil
        let shutdownPlan = PendantShutdownRecordModePlan.plan(
            transportState: reducer.state,
            hasDrainCoordinator: drainCoordinator != nil
        )
        let disconnectAttempt = PendantPhysicalDisconnectGate.identifier(for: reducer.state).map {
            disconnectBoundary.arm(
                peripheralIdentifier: $0,
                generation: connectionGeneration
            )
        }
        if PendantShutdownEntryGate.shouldStopSynchronously(for: shutdownPlan) {
            _ = reduce(.stop)
            if disconnectAttempt == nil {
                acceptedWorkBoundary.seal()
            }
        }
        do {
            try await PendantShutdownSequencer.run(
                safeRecordToFlash: { try await self.prepareRecordModeForShutdown() },
                recordFailure: { self.record($0) },
                disconnectTransport: { self.reduce(.stop) },
                awaitTransportTermination: {
                    guard let disconnectAttempt else { return }
                    try await self.disconnectBoundary.wait(
                        for: disconnectAttempt,
                        timeout: self.disconnectTimeout
                    )
                },
                flushAcceptedWork: {
                    try await self.acceptedWorkBoundary.sealAndFlushAccepted()
                }
            )
        } catch {
            record(error)
            throw error
        }
    }

    public func disconnect() async throws {
        try await stop()
    }

    /// Tears down the capability-limited status probe without issuing a mode write.
    /// This is safe before readiness and does not return until any physical connection has ended.
    public func shutdownStatusProbe(
        expectedPeripheralIdentifier: UUID?
    ) async throws {
        await acquireModeTransition()
        defer { releaseModeTransition() }

        guard mode == .statusProbe else { throw PendantCentralError.notReady }
        guard PendantStatusProbeTargetPolicy.permitsTeardown(
            requiredPeripheralIdentifier: requiredPeripheralIdentifier,
            selectedPeripheralIdentifier: selectedPeripheralIdentifier,
            expectedPeripheralIdentifier: expectedPeripheralIdentifier
        ) else {
            guard let expectedPeripheralIdentifier else {
                throw PendantCentralError.missingPeripheral
            }
            throw PendantCentralError.peripheralMismatch(
                expected: expectedPeripheralIdentifier,
                connected: selectedPeripheralIdentifier
            )
        }

        let connectedPeripheral = peripheral.flatMap { candidate -> CBPeripheral? in
            guard candidate.identifier == expectedPeripheralIdentifier,
                  candidate.state != .disconnected else { return nil }
            return candidate
        }
        let disconnectAttempt = connectedPeripheral.map {
            disconnectBoundary.arm(
                peripheralIdentifier: $0.identifier,
                generation: connectionGeneration
            )
        }
        var shutdownError: (any Error)?
        for action in PendantStatusProbeShutdownPlan.plan(
            hasPhysicalConnection: connectedPeripheral != nil
        ) {
            switch action {
            case .stopScan:
                centralManager?.stopScan()
                if let evidence = scanEvidence.stop() {
                    enqueueJournal(makeJournalEvent(from: evidence))
                }
            case .cancelReconnect:
                shouldReconnect = false
                connectionDeadlineBoundary.cancel()
                reconnectTask?.cancel()
                reconnectTask = nil
            case .stopTransport:
                _ = reduce(.stop)
            case .cancelConnection:
                if let connectedPeripheral {
                    centralManager?.cancelPeripheralConnection(connectedPeripheral)
                }
            case .awaitDisconnect:
                guard let connectedPeripheral, let disconnectAttempt else { continue }
                if let error = await awaitStatusProbePhysicalDisconnect(
                    connectedPeripheral,
                    firstAttempt: disconnectAttempt
                ) {
                    shutdownError = error
                }
            case .flushAcceptedWork:
                do {
                    try await acceptedWorkBoundary.sealAndFlushAccepted()
                } catch {
                    if shutdownError == nil {
                        shutdownError = error
                    }
                }
            }
        }
        if let shutdownError {
            record(shutdownError)
            throw shutdownError
        }
    }

    private func awaitStatusProbePhysicalDisconnect(
        _ connectedPeripheral: CBPeripheral,
        firstAttempt: PendantDisconnectAttempt
    ) async -> (any Error)? {
        var attempt = firstAttempt
        var firstError: (any Error)?
        while connectedPeripheral.state != .disconnected {
            do {
                try await disconnectBoundary.wait(
                    for: attempt,
                    timeout: disconnectTimeout
                )
                return firstError
            } catch {
                if firstError == nil {
                    firstError = error
                }
                guard connectedPeripheral.state != .disconnected else { return firstError }
                attempt = disconnectBoundary.arm(
                    peripheralIdentifier: connectedPeripheral.identifier,
                    generation: connectionGeneration
                )
                centralManager?.cancelPeripheralConnection(connectedPeripheral)
            }
        }
        return firstError
    }

    public func beginLiveCapture() async throws {
        await acquireModeTransition()
        defer { releaseModeTransition() }
        try await moveToReadyIfNeeded()
        let effects = reduce(.beginLive)
        guard effects.containsModeEffect(.beginLive) else { throw PendantCentralError.notReady }
        do {
            _ = await submitPipeline(.discardLiveFragments)
            try await send(.setMode(.liveStream), requiring: .responsePreferred)
        } catch {
            _ = reduce(.endLive)
            record(error)
            throw error
        }
    }

    public func setRecordToFlash() async throws {
        await acquireModeTransition()
        defer { releaseModeTransition() }
        let releaseOutcome = await safelyReleaseDrainAssociation()
        if case .drainingFlash = reducer.state {
            _ = reduce(.endDrainingFlash)
        }
        guard reducer.state.isReadyLiveOrRecording else {
            throw PendantCentralError.notReady
        }
        do {
            if releaseOutcome == .recordModeConfirmed {
                try transitionToRecordingAfterRecordWrite()
                try await acceptedWorkBoundary.flushAccepted()
                return
            }
            try await PendantRecordModeCutoffSequencer.run(
                sendRecordMode: { try await self.sendRestorativeRecordToFlash() },
                transitionTransport: { try self.transitionToRecordingAfterRecordWrite() },
                flushAcceptedWork: {
                    try await self.acceptedWorkBoundary.flushAccepted()
                }
            )
        } catch {
            if case .restorativeWriteIssuedButUnjournaled = error as? PendantCentralError {
                do {
                    try transitionToRecordingAfterRecordWrite()
                    try await acceptedWorkBoundary.flushAccepted()
                } catch {
                    record(error)
                    throw error
                }
                record(error)
                throw error
            }
            record(error)
            throw error
        }
    }

    public func requestStorageStatus() async throws -> StorageState {
        await acquireModeTransition()
        defer { releaseModeTransition() }
        guard PendantStorageStatusRequestGate.allows(reducer.state) else {
            throw PendantCentralError.notReady
        }
        if mode == .statusProbe {
            guard !statusProbeDidRequestStorageStatus else {
                throw PendantCentralError.notReady
            }
            statusProbeDidRequestStorageStatus = true
        }
        try await acceptedWorkBoundary.flushAccepted()
        let attempt = try statusBoundary.arm(connectionGeneration: connectionGeneration)
        pendingStatusAttempt = attempt
        defer { pendingStatusAttempt = nil }
        do {
            try await send(.getDeviceStatus, requiring: .responsePreferred)
            return try await statusBoundary.wait(
                for: attempt,
                timeout: storageStatusTimeout
            )
        } catch {
            let failure = (error as? PendantCentralError)
                ?? .coreBluetooth(String(describing: error))
            statusBoundary.cancel(attempt)
            record(failure)
            throw failure
        }
    }

    public func acknowledgeProcessedPages(
        authorizedBy authorization: VerifiedPendantCleanupAuthorization
    ) async throws {
        await acquireModeTransition()
        defer { releaseModeTransition() }
        let request = try PendantAuthorizedCleanupWrite.request(
            authorization: authorization,
            connectedPeripheralIdentifier: peripheral?.identifier
        )
        try await enqueueWrite(
            request.command,
            requiring: request.requirement,
            journalPolicy: request.journalPolicy
        )
    }

    /// Ends the exact verified cleanup connection without issuing a restorative mode write.
    /// This is deliberately separate from ``stop()``, whose normal lifecycle contract restores
    /// record-to-flash mode before disconnecting.
    public func disconnectAfterVerifiedCleanup(
        authorizedBy authorization: VerifiedPendantCleanupAuthorization
    ) async throws {
        await acquireModeTransition()
        defer { releaseModeTransition() }
        _ = try PendantAuthorizedCleanupWrite.request(
            authorization: authorization,
            connectedPeripheralIdentifier: peripheral?.identifier
        )
        guard drainCoordinator == nil else { throw PendantCentralError.notReady }

        shouldReconnect = false
        connectionDeadlineBoundary.cancel()
        _ = beginDrainMutation()
        reconnectTask?.cancel()
        reconnectTask = nil
        let disconnectAttempt = PendantPhysicalDisconnectGate.identifier(for: reducer.state).map {
            disconnectBoundary.arm(
                peripheralIdentifier: $0,
                generation: connectionGeneration
            )
        }
        do {
            try await PendantCleanupDisconnectSequencer.run(
                disconnectTransport: { self.reduce(.stop) },
                awaitTransportTermination: {
                    guard let disconnectAttempt else { return }
                    try await self.disconnectBoundary.wait(
                        for: disconnectAttempt,
                        timeout: self.disconnectTimeout
                    )
                },
                flushAcceptedWork: {
                    try await self.acceptedWorkBoundary.sealAndFlushAccepted()
                }
            )
        } catch {
            record(error)
            throw error
        }
    }

    public func beginFlashDrain(mode: AcknowledgementMode) async throws {
        await acquireModeTransition()
        defer { releaseModeTransition() }
        try await moveToReadyIfNeeded()
        let mutationToken = beginDrainMutation()
        guard case .ready = reducer.state else { throw PendantCentralError.notReady }
        if let existingCoordinator = drainCoordinator {
            let existingToken = drainAssociationToken
            await endDrainAssociation(
                expectedCoordinator: existingCoordinator,
                associationToken: existingToken
            )
            guard isCurrentDrainMutation(mutationToken) else {
                throw PendantCentralError.stopped
            }
        }
        let coordinator = FlashDrainCoordinator(
            acknowledgementMode: mode,
            commandSender: WeakPendantCommandSender(central: self),
            eventSink: eventSink,
            timeSource: timeSource,
            limits: protocolLimits
        )
        let associationToken = UUID()
        drainCoordinator = coordinator
        drainAcknowledgementMode = mode
        drainAssociationToken = associationToken
        snapshot.hasActiveDrainAssociation = true
        await callbackPipeline.installDrainCoordinator(
            coordinator,
            associationToken: associationToken
        )
        guard isCurrentDrainMutation(mutationToken),
              isCurrentDrainAssociation(coordinator, token: associationToken)
        else { throw PendantCentralError.stopped }
        let effects = reduce(.beginDrainingFlash)
        guard effects.containsModeEffect(.beginDrainingFlash) else {
            await endDrainAssociation(
                expectedCoordinator: coordinator,
                associationToken: associationToken
            )
            throw PendantCentralError.notReady
        }
        await coordinator.start()
        guard isCurrentDrainMutation(mutationToken),
              isCurrentDrainAssociation(coordinator, token: associationToken)
        else { throw PendantCentralError.stopped }
        startDrainObservation(for: coordinator, associationToken: associationToken)
        let drainSnapshot = await coordinator.snapshot
        guard isCurrentDrainMutation(mutationToken),
              isCurrentDrainAssociation(coordinator, token: associationToken)
        else { throw PendantCentralError.stopped }
        snapshot.drain = drainSnapshot
        snapshot.storageState = drainSnapshot.storageState
        publish()
        if case .safelyStopped = drainSnapshot.phase {
            await finishDrainAsRecordToFlash(
                confirmedBy: drainSnapshot,
                retainingManualConfirmation: shouldRetainManualDrain(drainSnapshot),
                expectedCoordinator: coordinator,
                associationToken: associationToken
            )
        }
    }

    public func confirmAcknowledgement(
        through index: Int
    ) async -> AcknowledgementConfirmationOutcome {
        await acquireModeTransition()
        defer { releaseModeTransition() }
        guard let drainCoordinator, let associationToken = drainAssociationToken else {
            return .rejected(reason: .coordinatorUnavailable, consumedPromotedAuthorization: false)
        }
        let outcome = await drainCoordinator.confirmAcknowledgement(through: index)
        guard isCurrentDrainAssociation(drainCoordinator, token: associationToken) else {
            return .failed(
                reason: .stateChanged,
                consumedPromotedAuthorization: outcome.consumedPromotedAuthorization
            )
        }
        let drainSnapshot = await drainCoordinator.snapshot
        guard isCurrentDrainAssociation(drainCoordinator, token: associationToken) else {
            return .failed(
                reason: .stateChanged,
                consumedPromotedAuthorization: outcome.consumedPromotedAuthorization
            )
        }
        snapshot.drain = drainSnapshot
        snapshot.storageState = drainSnapshot.storageState
        publish()
        return outcome
    }

    /// Explicitly promotes a retained, caught-up disabled drain to manual acknowledgement.
    /// This never enables automatic acknowledgement and does not itself send an ACK.
    public func enableManualAcknowledgement() async -> Bool {
        await acquireModeTransition()
        defer { releaseModeTransition() }
        guard drainAcknowledgementMode == .disabled,
              let drainCoordinator,
              let associationToken = drainAssociationToken
        else { return false }
        let accepted = await drainCoordinator.enableManualAcknowledgement()
        guard accepted,
              drainAcknowledgementMode == .disabled,
              isCurrentDrainAssociation(drainCoordinator, token: associationToken)
        else { return false }
        drainAcknowledgementMode = .manual
        let drainSnapshot = await drainCoordinator.snapshot
        guard isCurrentDrainAssociation(drainCoordinator, token: associationToken) else {
            return false
        }
        snapshot.drain = drainSnapshot
        snapshot.storageState = drainSnapshot.storageState
        publish()
        return true
    }

    fileprivate func send(
        _ command: PendantCommand,
        requiring requirement: PendantWriteRequirement
    ) async throws {
        try await enqueueWrite(
            command,
            requiring: requirement,
            journalPolicy: .journalRequired
        )
    }

    fileprivate func sendRestorativeRecordToFlash() async throws {
        try await enqueueWrite(
            .setMode(.recordToFlash),
            requiring: .responsePreferred,
            journalPolicy: .restorativeBestEffort
        )
    }

    private func enqueueWrite(
        _ command: PendantCommand,
        requiring requirement: PendantWriteRequirement,
        journalPolicy: PendantWriteJournalPolicy
    ) async throws {
        let commandIsAllowed = switch mode {
        case .full:
            true
        case .statusProbe:
            command == .getDeviceStatus && statusProbeDidRequestStorageStatus
        }
        guard commandIsAllowed,
              reducer.state.hasReadyTransport,
              centralManager?.state == .poweredOn,
              peripheral?.state == .connected,
              txCharacteristic != nil
        else {
            throw PendantCentralError.notReady
        }
        try await withCheckedThrowingContinuation { continuation in
            pendingWrites.append(PendingWrite(
                token: UUID(),
                command: command,
                requirement: requirement,
                journalPolicy: journalPolicy,
                continuation: continuation
            ))
            startNextWriteIfPossible()
        }
    }

    private func moveToReadyIfNeeded() async throws {
        switch reducer.state {
        case .ready:
            return
        case .live:
            _ = reduce(.endLive)
            _ = await submitPipeline(.discardLiveFragments)
        case .recordingToFlash:
            _ = reduce(.endRecordingToFlash)
        case .drainingFlash:
            let releaseOutcome = await safelyReleaseDrainAssociation()
            guard releaseOutcome == .recordModeConfirmed else {
                throw PendantCentralError.recordModeRestorationFailed
            }
            _ = reduce(.endDrainingFlash)
        default:
            throw PendantCentralError.notReady
        }
    }

    private func transitionToRecordingAfterRecordWrite() throws {
        switch reducer.state {
        case .live:
            _ = reduce(.endLive)
        case .ready:
            break
        case .recordingToFlash:
            return
        default:
            throw PendantCentralError.notReady
        }
        guard case .ready = reducer.state else { throw PendantCentralError.notReady }
        let effects = reduce(.beginRecordingToFlash)
        guard effects.containsModeEffect(.beginRecordingToFlash) else {
            throw PendantCentralError.notReady
        }
    }

    private func endDrainAssociation(
        expectedCoordinator: FlashDrainCoordinator? = nil,
        associationToken expectedToken: UUID? = nil
    ) async {
        guard let currentCoordinator = drainCoordinator else { return }
        if let expectedCoordinator {
            guard currentCoordinator === expectedCoordinator else { return }
        }
        let currentToken = drainAssociationToken
        if let expectedToken {
            guard currentToken == expectedToken else { return }
        }
        drainObservationTask?.cancel()
        drainObservationTask = nil
        await currentCoordinator.handleDisconnect()
        _ = await PendantDrainDetachmentSequencer.run(
            detach: {
                self.detachDrainAssociation(
                    expectedCoordinator: currentCoordinator,
                    associationToken: currentToken
                )
            },
            uninstall: {
                await self.callbackPipeline.installDrainCoordinator(nil)
            },
            publish: {
                self.publish()
            }
        )
    }

    private func detachDrainAssociation(
        expectedCoordinator: FlashDrainCoordinator? = nil,
        associationToken expectedToken: UUID? = nil
    ) -> Bool {
        guard PendantDrainAssociationDetacher.detach(
            coordinator: &drainCoordinator,
            acknowledgementMode: &drainAcknowledgementMode,
            associationToken: &drainAssociationToken,
            expectedCoordinator: expectedCoordinator,
            expectedToken: expectedToken
        ) else { return false }
        drainObservationTask?.cancel()
        drainObservationTask = nil
        return true
    }

    private func safelyReleaseDrainAssociation() async -> PendantDrainReleaseOutcome {
        _ = beginDrainMutation()
        guard let drainCoordinator, let associationToken = drainAssociationToken else {
            return .noAssociation
        }
        drainObservationTask?.cancel()
        drainObservationTask = nil
        let current = await drainCoordinator.snapshot
        guard isCurrentDrainAssociation(drainCoordinator, token: associationToken) else {
            return .recordModeUnconfirmed
        }
        let terminal: FlashDrainSnapshot
        if case .safelyStopped = current.phase {
            terminal = current
        } else {
            await drainCoordinator.stop(reason: .requested)
            guard isCurrentDrainAssociation(drainCoordinator, token: associationToken) else {
                return .recordModeUnconfirmed
            }
            terminal = await drainCoordinator.snapshot
            guard isCurrentDrainAssociation(drainCoordinator, token: associationToken) else {
                return .recordModeUnconfirmed
            }
        }
        snapshot.drain = terminal
        snapshot.storageState = terminal.storageState
        let releaseOutcome: PendantDrainReleaseOutcome =
            PendantDrainRecordModeConfirmation.isConfirmed(terminal)
                ? .recordModeConfirmed
                : .recordModeUnconfirmed
        guard await PendantDrainDetachmentSequencer.run(
            detach: {
                self.detachDrainAssociation(
                    expectedCoordinator: drainCoordinator,
                    associationToken: associationToken
                )
            },
            uninstall: {
                await self.callbackPipeline.installDrainCoordinator(nil)
            },
            publish: {
                self.publish()
            }
        ) else { return .recordModeUnconfirmed }
        return releaseOutcome
    }

    private func prepareRecordModeForShutdown() async throws {
        let plan = PendantShutdownRecordModePlan.plan(
            transportState: reducer.state,
            hasDrainCoordinator: drainCoordinator != nil
        )
        let releaseOutcome: PendantDrainReleaseOutcome
        if plan.requiresDrainRelease {
            releaseOutcome = await safelyReleaseDrainAssociation()
        } else {
            releaseOutcome = .noAssociation
        }
        if plan.requiresRestorativeWrite(after: releaseOutcome) {
            try await sendRestorativeRecordToFlash()
        }
    }

    private func finishDrainAsRecordToFlash(
        confirmedBy drainSnapshot: FlashDrainSnapshot,
        retainingManualConfirmation: Bool,
        expectedCoordinator: FlashDrainCoordinator? = nil,
        associationToken: UUID? = nil
    ) async {
        if let expectedCoordinator, let associationToken {
            guard isCurrentDrainAssociation(
                expectedCoordinator,
                token: associationToken
            ) else { return }
        }
        guard case .drainingFlash = reducer.state else { return }
        guard PendantDrainRecordModeConfirmation.shouldClaimRecording(drainSnapshot) else {
            record(PendantCentralError.recordModeRestorationFailed)
            return
        }
        _ = reduce(.endDrainingFlash)
        _ = reduce(.beginRecordingToFlash)
        if !retainingManualConfirmation {
            await endDrainAssociation(
                expectedCoordinator: expectedCoordinator,
                associationToken: associationToken
            )
        }
        publish()
    }

    private func shouldRetainManualDrain(_ drainSnapshot: FlashDrainSnapshot) -> Bool {
        PendantDrainAssociationPolicy.retainsCoordinator(
            mode: drainAcknowledgementMode,
            snapshot: drainSnapshot
        )
    }

    private func isCurrentDrainAssociation(
        _ coordinator: FlashDrainCoordinator,
        token: UUID
    ) -> Bool {
        PendantDrainAssociationGate.accepts(
            expectedToken: token,
            currentToken: drainAssociationToken,
            isSameCoordinator: drainCoordinator === coordinator
        )
    }

    private func beginDrainMutation() -> UUID {
        let token = UUID()
        drainMutationToken = token
        return token
    }

    private func isCurrentDrainMutation(_ token: UUID) -> Bool {
        drainMutationToken == token
    }

    private func acquireModeTransition() async {
        await modeTransitionGate.acquire()
    }

    private func releaseModeTransition() {
        modeTransitionGate.release()
    }

    private func startDrainObservation(
        for coordinator: FlashDrainCoordinator,
        associationToken: UUID
    ) {
        drainObservationTask?.cancel()
        let observer = PendantDrainTerminalObserver(
            provider: coordinator,
            sleeper: SystemPendantDrainObservationSleeper(),
            interval: .milliseconds(100)
        )
        drainObservationTask = Task { @MainActor [weak self, weak coordinator] in
            guard let terminal = await observer.waitForTerminalSnapshot(),
                  let self,
                  let coordinator
            else { return }
            await self.acquireModeTransition()
            defer { self.releaseModeTransition() }
            guard self.isCurrentDrainAssociation(
                coordinator,
                token: associationToken
            ) else { return }
            self.snapshot.drain = terminal
            self.snapshot.storageState = terminal.storageState
            self.publish()
            await self.finishDrainAsRecordToFlash(
                confirmedBy: terminal,
                retainingManualConfirmation: self.shouldRetainManualDrain(terminal),
                expectedCoordinator: coordinator,
                associationToken: associationToken
            )
        }
    }

    @discardableResult
    private func reduce(_ event: TransportEvent) -> [TransportEffect] {
        do {
            let effects = try reducer.handle(event)
            reconcileConnectionDeadline()
            snapshot.transportState = reducer.state
            if case let .reconnecting(_, attempt) = reducer.state {
                snapshot.reconnectAttempt = attempt
            } else if case .ready = reducer.state {
                snapshot.reconnectAttempt = 0
            }
            publish()
            apply(effects)
            return effects
        } catch {
            snapshot.lastError = .coreBluetooth("transport reducer: \(error)")
            publish()
            return []
        }
    }

    private func apply(_ effects: [TransportEffect]) {
        for effect in effects {
            switch effect {
            case .createCentral:
                createCentralIfNeeded()
            case .retrieveKnownPeripheral:
                retrieveKnownPeripheral()
            case .scanKnownService:
                guard reducer.state == .scanning else { continue }
                let scanServiceUUIDs = [serviceUUID]
                enqueueJournal(makeJournalEvent(from: scanEvidence.start(
                    serviceUUID: scanServiceUUIDs[0].uuidString,
                    allowsDuplicates: false
                )))
                centralManager?.scanForPeripherals(
                    withServices: scanServiceUUIDs,
                    options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
                )
            case .stopScan:
                centralManager?.stopScan()
                if let evidence = scanEvidence.stop() {
                    enqueueJournal(makeJournalEvent(from: evidence))
                }
            case let .connect(id):
                connect(to: id)
            case let .discoverServices(id):
                guard peripheral?.identifier == id else { continue }
                peripheral?.discoverServices(
                    mode == .statusProbe ? [batteryServiceUUID, serviceUUID] : nil
                )
            case let .discoverCharacteristics(id):
                guard peripheral?.identifier == id else { continue }
                discoverAllCharacteristics()
            case let .subscribe(id):
                guard peripheral?.identifier == id else { continue }
                if let rxCharacteristic {
                    peripheral?.setNotifyValue(true, for: rxCharacteristic)
                }
            case let .scheduleReconnect(id, attempt):
                scheduleReconnect(id: id, attempt: attempt)
            case .cancelReconnect:
                reconnectTask?.cancel()
                reconnectTask = nil
            case let .disconnect(id):
                guard peripheral?.identifier == id, let peripheral else { continue }
                centralManager?.cancelPeripheralConnection(peripheral)
            case .discardIncompleteFragments:
                enqueuePipeline(.discardLiveFragments)
                if let drainCoordinator {
                    acceptedWorkBoundary.enqueueCallback {
                        await drainCoordinator.handleDisconnect()
                        return nil
                    }
                }
            case let .journalUnexpected(unexpected, state):
                enqueueJournal(makeJournalEvent(
                    kind: .transportError,
                    message: "unexpected \(unexpected) in \(state)"
                ))
            case .beginLive,
                 .endLive,
                 .beginRecordingToFlash,
                 .endRecordingToFlash,
                 .beginDrainingFlash,
                 .endDrainingFlash:
                break
            }
        }
    }

    private func createCentralIfNeeded() {
        guard centralManager == nil else {
            centralManagerDidUpdateState(centralManager!)
            return
        }
        snapshot.authorization = Self.authorizationSnapshot(CBCentralManager.authorization)
        centralManager = CBCentralManager(
            delegate: self,
            queue: nil,
            options: [
                CBCentralManagerOptionRestoreIdentifierKey: Self.restorationIdentifier,
                CBCentralManagerOptionShowPowerAlertKey: true,
            ]
        )
        publish()
    }

    private func retrieveKnownPeripheral() {
        guard reducer.state == .scanning,
              let knownPeripheralIdentifier,
              let centralManager
        else { return }
        guard let restored = centralManager.retrievePeripherals(
            withIdentifiers: [knownPeripheralIdentifier]
        ).first else { return }
        peripheral = restored
        restored.delegate = self
        snapshot.peripheralIdentifier = restored.identifier
        snapshot.peripheralName = restored.name
        switch PendantCentralManagerCallbackGate.retrievalEvent(
            isConnected: restored.state == .connected
        ) {
        case let .restored(isConnected):
            beginNewConnectionGeneration()
            _ = reduce(.restored(restored.identifier, isConnected: isConnected))
        case .discovered:
            _ = reduce(.discovered(restored.identifier))
        }
    }

    private func connect(to identifier: UUID) {
        guard let centralManager else { return }
        if peripheral?.identifier != identifier {
            peripheral = centralManager.retrievePeripherals(withIdentifiers: [identifier]).first
        }
        guard let peripheral else {
            record(PendantCentralError.missingPeripheral)
            _ = reduce(.fatal(.fatal(
                code: "peripheral-not-found",
                message: "saved peripheral \(identifier) could not be retrieved"
            )))
            return
        }
        peripheral.delegate = self
        armConnectionDeadline(for: peripheral)
        centralManager.connect(
            peripheral,
            options: [CBConnectPeripheralOptionNotifyOnDisconnectionKey: true]
        )
    }

    private func discoverAllCharacteristics() {
        guard let services = peripheral?.services, !services.isEmpty else {
            if mode == .statusProbe {
                completeStatusProbeDiscovery(
                    peripheralIdentifier: peripheral?.identifier ?? UUID()
                )
                return
            }
            _ = reduce(.characteristicsDiscovered(
                peripheral?.identifier ?? UUID(),
                hasTX: false,
                hasRX: false
            ))
            return
        }
        let selectedServices = mode == .statusProbe
            ? services.filter { $0.uuid == batteryServiceUUID || $0.uuid == serviceUUID }
            : services
        guard !selectedServices.isEmpty else {
            completeStatusProbeDiscovery(
                peripheralIdentifier: peripheral?.identifier ?? UUID()
            )
            return
        }
        pendingServiceDiscoveries = Set(selectedServices.map(ObjectIdentifier.init))
        for service in selectedServices {
            peripheral?.discoverCharacteristics(
                mode == .statusProbe
                    ? (service.uuid == batteryServiceUUID
                        ? [batteryLevelUUID]
                        : [txUUID, rxUUID])
                    : nil,
                for: service
            )
        }
    }

    private func scheduleReconnect(id: UUID, attempt: Int) {
        reconnectTask?.cancel()
        let delay = TransportReducer.reconnectDelaySeconds(forAttempt: attempt)
        reconnectTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard let self, self.shouldReconnect else { return }
            _ = self.reduce(.retry(id, attempt: attempt))
        }
    }

    private func armConnectionDeadline(for peripheral: CBPeripheral) {
        let peripheralObjectIdentifier = ObjectIdentifier(peripheral)
        connectionDeadlineBoundary.arm(
            peripheralIdentifier: peripheral.identifier,
            phase: .connecting,
            timeout: connectionTimeout
        ) { [weak self] attempt in
            self?.connectionDeadlineExpired(
                attempt,
                peripheralObjectIdentifier: peripheralObjectIdentifier
            )
        }
    }

    private func armConnectionCancellationDeadline(
        for peripheral: CBPeripheral
    ) {
        let peripheralObjectIdentifier = ObjectIdentifier(peripheral)
        connectionDeadlineBoundary.arm(
            peripheralIdentifier: peripheral.identifier,
            phase: .cancelling,
            timeout: disconnectTimeout
        ) { [weak self] attempt in
            self?.connectionDeadlineExpired(
                attempt,
                peripheralObjectIdentifier: peripheralObjectIdentifier
            )
        }
    }

    private func connectionDeadlineExpired(
        _ attempt: PendantConnectionDeadlineAttempt,
        peripheralObjectIdentifier: ObjectIdentifier
    ) {
        guard let event = PendantConnectionDeadlineRouter.event(
            for: attempt,
            currentAttempt: connectionDeadlineBoundary.currentAttempt,
            isCurrentPeripheralObject: peripheral.map(ObjectIdentifier.init)
                == peripheralObjectIdentifier,
            transportState: reducer.state,
            shouldReconnect: shouldReconnect,
            acceptsNewWork: acceptedWorkBoundary.acceptsNewWork
        ) else { return }
        let message: String
        switch event {
        case .connectionTimedOut:
            message = "connection attempt timed out"
        case .connectionCancellationTimedOut:
            message = "connection cancellation timed out"
        default:
            return
        }
        enqueueJournal(makeJournalEvent(
            kind: .transportError,
            message: message,
            metadata: ["deadline_phase": String(describing: attempt.phase)]
        ))
        if let error = PendantConnectionDeadlineReporting.error(for: attempt.phase) {
            record(error)
        }
        _ = reduce(event)
        guard case .connectionTimedOut = event,
              case let .disconnecting(expectedID) = reducer.state,
              expectedID == attempt.peripheralIdentifier,
              let peripheral,
              ObjectIdentifier(peripheral) == peripheralObjectIdentifier,
              shouldReconnect else { return }
        armConnectionCancellationDeadline(for: peripheral)
    }

    private func reconcileConnectionDeadline() {
        guard let attempt = connectionDeadlineBoundary.currentAttempt else { return }
        let remainsCompatible: Bool
        switch attempt.phase {
        case .connecting:
            remainsCompatible = reducer.state == .connecting(attempt.peripheralIdentifier)
        case .cancelling:
            remainsCompatible = reducer.state == .disconnecting(attempt.peripheralIdentifier)
        }
        if !remainsCompatible {
            connectionDeadlineBoundary.cancel()
        }
    }

    private func startNextWriteIfPossible() {
        guard activeWrite == nil else { return }
        while !pendingWrites.isEmpty {
            let pending = pendingWrites.removeFirst()
            guard let txCharacteristic else {
                pending.continuation.resume(throwing: PendantCentralError.missingTXCharacteristic)
                continue
            }
            do {
                let kind = try PendantWriteCapability.select(
                    supportsResponse: txCharacteristic.properties.contains(.write),
                    supportsWithoutResponse: txCharacteristic.properties.contains(.writeWithoutResponse),
                    requirement: pending.requirement
                )
                let data: Data
                do {
                    data = try commandEncoder.encode(pending.command)
                } catch {
                    throw PendantCentralError.commandEncodingFailed(String(describing: error))
                }
                activeWrite = ActiveWrite(
                    pending: pending,
                    encoded: data,
                    kind: kind,
                    connectionGeneration: connectionGeneration,
                    orchestrator: PendantWriteOrchestrator(policy: pending.journalPolicy),
                    requestJournalSequence: nil
                )
                Task { @MainActor [weak self] in
                    await self?.journalAndIssueActiveWrite(token: pending.token)
                }
                return
            } catch {
                incrementCounter(\.writesFailed)
                pending.continuation.resume(throwing: error)
            }
        }
    }

    private func journalAndIssueActiveWrite(token: UUID) async {
        guard var activeWrite, activeWrite.pending.token == token else { return }
        let event = journalSequenceAllocator.hasCapacity(for: 2)
            ? makeJournalEvent(
                kind: .writeRequested,
                characteristicUUID: PendantUUIDs.tx,
                payload: activeWrite.encoded,
                message: String(describing: activeWrite.pending.command),
                metadata: [
                    "write_kind": activeWrite.kind == .withResponse
                        ? "with_response"
                        : "without_response",
                ]
            )
            : nil
        let canIssueNow = activeWrite.kind == .withResponse
            || peripheral?.canSendWriteWithoutResponse == true
        let requestAction = await activeWrite.orchestrator.beginRequest(
            event: event,
            canIssueNow: canIssueNow,
            journal: { [eventSink] event in
                do {
                    try await eventSink.journal(event)
                    return true
                } catch {
                    return false
                }
            }
        )
        guard activeWrite.pending.token == self.activeWrite?.pending.token else { return }
        activeWrite.requestJournalSequence = event?.sequence
        self.activeWrite = activeWrite
        switch requestAction {
        case let .abort(error):
            failActiveWrite(error)
            return
        case .none:
            return
        case .waitForCapacity, .issue:
            if let evidenceError = activeWrite.orchestrator.deferredJournalFailure {
                record(evidenceError)
            }
        }
        guard let peripheral,
              let txCharacteristic,
              peripheral.state == .connected
        else {
            failActiveWrite(PendantCentralError.notReady)
            return
        }
        scheduleWriteTimeout(token: token)
        guard PendantStorageStatusPhysicalIssueGate.allows(requestAction) else { return }
        markStatusRequestPhysicallyIssued(for: activeWrite)
        incrementCounter(\.writesRequested)
        switch activeWrite.kind {
        case .withResponse:
            peripheral.writeValue(activeWrite.encoded, for: txCharacteristic, type: .withResponse)
        case .withoutResponse:
            peripheral.writeValue(activeWrite.encoded, for: txCharacteristic, type: .withoutResponse)
            receiveWriteCompletion(token: token, bluetoothError: nil)
        }
    }

    private func scheduleWriteTimeout(token: UUID) {
        writeTimeoutTask?.cancel()
        let timeout = writeTimeout
        writeTimeoutTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            guard let self,
                  self.activeWrite?.pending.token == token,
                  self.activeWrite?.orchestrator.isAwaitingCapacityOrCompletion == true,
                  self.activeWrite?.orchestrator.completionReceived == false
            else { return }
            self.failAllWrites(PendantCentralError.writeTimedOut)
            if let id = self.peripheral?.identifier {
                _ = self.reduce(.writeTimedOut(id))
            }
        }
    }

    private func receiveWriteCompletion(
        token: UUID,
        bluetoothError: PendantCentralError?
    ) {
        guard var activeWrite,
              activeWrite.pending.token == token,
              activeWrite.orchestrator.receivePhysicalCompletion()
        else { return }
        self.activeWrite = activeWrite
        writeTimeoutTask?.cancel()
        writeTimeoutTask = nil
        let event = makeJournalEvent(
            kind: .writeCompleted,
            characteristicUUID: PendantUUIDs.tx,
            payload: activeWrite.encoded,
            message: bluetoothError.map(String.init(describing:)),
            metadata: ["result": bluetoothError == nil ? "success" : "failure"]
        )
        Task { @MainActor [weak self] in
            await self?.finalizeWriteCompletion(
                token: token,
                event: event,
                bluetoothError: bluetoothError
            )
        }
    }

    private func finalizeWriteCompletion(
        token: UUID,
        event: BLEJournalEvent?,
        bluetoothError: PendantCentralError?
    ) async {
        var acceptedCompletionWasJournaled: Bool?
        await PendantAllocatedWriteCompletionFinalizer.run(
            event: event,
            journal: { event in await self.journalDirectly(event) },
            isCurrentCompletion: {
                self.activeWrite?.pending.token == token
                    && self.activeWrite?.orchestrator.completionReceived == true
            },
            applyCurrentCompletion: { acceptedCompletionWasJournaled = $0 }
        )
        guard let completionWasJournaled = acceptedCompletionWasJournaled else { return }
        guard var activeWrite else { return }
        let finalAction = activeWrite.orchestrator.finalize(
            completionWasJournaled: completionWasJournaled,
            bluetoothError: bluetoothError
        )
        self.activeWrite = activeWrite
        switch finalAction {
        case .succeed:
            succeedActiveWrite()
        case let .fail(error):
            failActiveWrite(error)
        case let .completeWithEvidenceFailure(error):
            completeRestorativeWriteWithEvidenceFailure(error)
        case .none:
            break
        }
    }

    private func succeedActiveWrite() {
        guard let activeWrite else { return }
        writeTimeoutTask?.cancel()
        writeTimeoutTask = nil
        self.activeWrite = nil
        incrementCounter(\.writesCompleted)
        activeWrite.pending.continuation.resume()
        startNextWriteIfPossible()
    }

    private func failActiveWrite(_ error: any Error) {
        guard let activeWrite else { return }
        writeTimeoutTask?.cancel()
        writeTimeoutTask = nil
        self.activeWrite = nil
        incrementCounter(\.writesFailed)
        record(error)
        activeWrite.pending.continuation.resume(throwing: error)
        startNextWriteIfPossible()
    }

    private func completeRestorativeWriteWithEvidenceFailure(_ error: PendantCentralError) {
        guard let activeWrite else { return }
        writeTimeoutTask?.cancel()
        writeTimeoutTask = nil
        self.activeWrite = nil
        incrementCounter(\.writesCompleted)
        record(error)
        activeWrite.pending.continuation.resume(throwing: error)
        startNextWriteIfPossible()
    }

    private func failAllWrites(_ error: any Error) {
        guard PendantWriteFailureRecordingGate.hasOutstandingWrite(
            hasActiveWrite: activeWrite != nil,
            pendingWriteCount: pendingWrites.count
        ) else { return }
        writeTimeoutTask?.cancel()
        writeTimeoutTask = nil
        let active = activeWrite
        activeWrite = nil
        let pending = pendingWrites
        pendingWrites.removeAll()
        if let active {
            incrementCounter(\.writesFailed)
            active.pending.continuation.resume(throwing: error)
        }
        for write in pending {
            incrementCounter(\.writesFailed)
            write.continuation.resume(throwing: error)
        }
        record(error)
    }

    private func issueWaitingWriteWithoutResponse() {
        guard var activeWrite,
              activeWrite.kind == .withoutResponse,
              !activeWrite.orchestrator.wasIssued,
              let peripheral,
              let txCharacteristic,
              peripheral.state == .connected,
              peripheral.canSendWriteWithoutResponse
        else { return }
        let capacityAction = activeWrite.orchestrator.capacityBecameAvailable()
        guard PendantStorageStatusPhysicalIssueGate.allows(capacityAction) else { return }
        self.activeWrite = activeWrite
        markStatusRequestPhysicallyIssued(for: activeWrite)
        incrementCounter(\.writesRequested)
        peripheral.writeValue(activeWrite.encoded, for: txCharacteristic, type: .withoutResponse)
        let token = activeWrite.pending.token
        receiveWriteCompletion(token: token, bluetoothError: nil)
    }

    /// The request sequence was allocated and durably journaled before either physical issue path
    /// reaches this marker. WNR capacity waiting therefore cannot open the response boundary early.
    private func markStatusRequestPhysicallyIssued(for activeWrite: ActiveWrite) {
        guard activeWrite.pending.command == .getDeviceStatus,
              let requestJournalSequence = activeWrite.requestJournalSequence,
              let pendingStatusAttempt
        else { return }
        _ = statusBoundary.markRequestIssued(
            attempt: pendingStatusAttempt,
            requestSequence: requestJournalSequence
        )
    }

    private func enqueuePipeline(_ action: PendantPipelineAction) {
        let pipeline = callbackPipeline
        acceptedWorkBoundary.enqueueCallback { @MainActor [weak self] in
            let outcome = await pipeline.process(action)
            self?.applyPipelineOutcome(outcome)
            return outcome.captureBoundaryFailure
        }
    }

    private func enqueueJournal(_ event: BLEJournalEvent?) {
        guard let event else { return }
        let sink = eventSink
        acceptedWorkBoundary.enqueueJournal { @MainActor [weak self] in
            do {
                try await sink.journal(event)
                return nil
            } catch {
                let failure = PendantCentralError.journalFailed(String(describing: error))
                self?.record(failure)
                return failure
            }
        }
    }

    /// Starts raw journaling immediately at the delegate edge, independently of the decoder FIFO.
    /// Decoding remains callback-ordered and cannot start until this event is durable.
    private func enqueueJournalThenPipeline(
        event: BLEJournalEvent,
        action: PendantPipelineAction
    ) {
        guard acceptedWorkBoundary.acceptsNewWork else { return }
        let sink = eventSink
        let journalTask = Task { () -> PendantCentralError? in
            do {
                try await sink.journalExpectingReplay(event)
                return nil
            } catch {
                return .journalFailed(String(describing: error))
            }
        }
        let pipeline = callbackPipeline
        acceptedWorkBoundary.enqueueCallback { @MainActor [weak self] in
            let journalError = await journalTask.value
            guard let self else { return journalError }
            if let journalError {
                self.applyPipelineOutcome(.failure(journalError))
                return journalError
            }
            let outcome = await pipeline.process(action)
            self.applyPipelineOutcome(outcome)
            return outcome.captureBoundaryFailure
        }
    }

    /// Write journaling deliberately bypasses the notification FIFO. During flash drain the FIFO
    /// awaits the coordinator, and the coordinator can await a response write; feeding that write
    /// back into the held FIFO would deadlock. The sink remains the single durable journal owner.
    private func journalDirectly(_ event: BLEJournalEvent) async -> Bool {
        do {
            try await eventSink.journal(event)
            return true
        } catch {
            return false
        }
    }

    private func submitPipeline(_ action: PendantPipelineAction) async -> PendantPipelineOutcome {
        await withCheckedContinuation { continuation in
            let pipeline = callbackPipeline
            acceptedWorkBoundary.enqueueCallback { @MainActor [weak self] in
                let outcome = await pipeline.process(action)
                self?.applyPipelineOutcome(outcome)
                continuation.resume(returning: outcome)
                return outcome.captureBoundaryFailure
            }
        }
    }

    private func applyPipelineOutcome(_ outcome: PendantPipelineOutcome) {
        switch outcome {
        case .journaled, .liveDuplicate:
            break
        case .liveWaiting:
            incrementCounter(\.fragmentsWaiting)
        case let .liveFrames(count, bytes):
            incrementCounter(\.liveFrames, by: UInt64(clamping: count))
            incrementCounter(\.liveFrameBytes, by: UInt64(clamping: bytes))
        case let .storageState(sequence, state):
            snapshot.storageState = state
            statusBoundary.complete(
                sequence: sequence,
                connectionGeneration: connectionGeneration,
                state: state
            )
        case let .drain(associationToken, drainSnapshot):
            guard associationToken == drainAssociationToken else { return }
            snapshot.drain = drainSnapshot
            snapshot.storageState = drainSnapshot.storageState
            if case .safelyStopped = drainSnapshot.phase {
                Task { @MainActor [weak self] in
                    guard let self, let associationToken else { return }
                    await self.acquireModeTransition()
                    defer { self.releaseModeTransition() }
                    guard let coordinator = self.drainCoordinator,
                          self.isCurrentDrainAssociation(coordinator, token: associationToken)
                    else { return }
                    await self.finishDrainAsRecordToFlash(
                        confirmedBy: drainSnapshot,
                        retainingManualConfirmation: self.shouldRetainManualDrain(drainSnapshot),
                        expectedCoordinator: coordinator,
                        associationToken: associationToken
                    )
                }
            }
        case let .batteryLevel(level):
            snapshot.batteryLevel = min(100, max(0, level))
        case let .fragmentsDiscarded(count):
            incrementCounter(\.fragmentsDiscarded, by: UInt64(clamping: count))
        case let .failure(error):
            snapshot.lastError = error
        }
        publish()
    }

    private func beginNewConnectionGeneration() {
        if connectionGeneration < UInt64.max {
            connectionGeneration += 1
        } else {
            shouldReconnect = false
            snapshot.lastError = .coreBluetooth("connection generation exhausted")
        }
        pendingServiceDiscoveries.removeAll()
        pendingDescriptorDiscoveries.begin(Set<ObjectIdentifier>())
        gattDiscoveryErrors.removeAll()
        gattSnapshotJournaled = false
        serviceGenerations.removeAll()
        characteristicGenerations.removeAll()
    }

    private func isCurrentPeripheral(_ candidate: CBPeripheral) -> Bool {
        guard let peripheral else { return false }
        return candidate === peripheral
    }

    private func isCurrentService(_ service: CBService, peripheral candidate: CBPeripheral) -> Bool {
        PendantCallbackGate.accepts(
            isCurrentObject: isCurrentPeripheral(candidate),
            recordedGeneration: serviceGenerations[ObjectIdentifier(service)],
            currentGeneration: connectionGeneration
        )
    }

    private func isCurrentCharacteristic(
        _ characteristic: CBCharacteristic,
        peripheral candidate: CBPeripheral
    ) -> Bool {
        PendantCallbackGate.accepts(
            isCurrentObject: isCurrentPeripheral(candidate),
            recordedGeneration: characteristicGenerations[ObjectIdentifier(characteristic)],
            currentGeneration: connectionGeneration
        )
    }

    private func journalRejectedCallback(
        peripheralIdentifier: UUID,
        characteristicUUID: String? = nil,
        payload: Data? = nil,
        message: String
    ) {
        enqueueJournal(makeJournalEvent(
            kind: .transportError,
            characteristicUUID: characteristicUUID,
            payload: payload,
            message: message,
            metadata: PendantJournalIdentity.rejectedCallbackMetadata(
                observed: peripheralIdentifier
            )
        ))
    }

    private func makeJournalEvent(
        kind: BLEJournalEventKind,
        characteristicUUID: String? = nil,
        payload: Data? = nil,
        message: String? = nil,
        metadata: [String: String] = [:]
    ) -> BLEJournalEvent? {
        guard acceptedWorkBoundary.acceptsNewWork else { return nil }
        guard let sequence = PendantJournalSequenceAllocation.allocate(
            from: &journalSequenceAllocator,
            poisoning: acceptedWorkBoundary
        ) else {
            shouldReconnect = false
            snapshot.lastError = .journalSequenceExhausted
            publish()
            return nil
        }
        let now = timeSource.now()
        return BLEJournalEvent(
            sequence: sequence,
            kind: kind,
            monotonicNanoseconds: now.monotonicNanoseconds,
            wallMilliseconds: now.wallMilliseconds,
            peripheralIdentifier: PendantJournalIdentity.authoritativePeripheralIdentifier(
                current: peripheral?.identifier
            ),
            characteristicUUID: characteristicUUID,
            payload: payload,
            message: message,
            metadata: metadata
        )
    }

    private func makeJournalEvent(from evidence: PendantJournalEvidence) -> BLEJournalEvent? {
        makeJournalEvent(
            kind: evidence.kind,
            message: evidence.message,
            metadata: evidence.metadata
        )
    }

    private func incrementCounter(
        _ keyPath: WritableKeyPath<PendantTransportCounters, UInt64>,
        by amount: UInt64 = 1
    ) {
        let current = snapshot.counters[keyPath: keyPath]
        let (next, overflow) = current.addingReportingOverflow(amount)
        snapshot.counters[keyPath: keyPath] = overflow ? UInt64.max : next
    }

    private func record(_ error: any Error) {
        snapshot.lastError = (error as? PendantCentralError)
            ?? .coreBluetooth(String(describing: error))
        publish()
    }

    private func publish() {
        snapshot.hasActiveDrainAssociation = drainCoordinator != nil
        guard lastDeliveredSnapshot != snapshot else { return }
        lastDeliveredSnapshot = snapshot
        snapshotHandler?(snapshot)
    }

    private static func authorizationSnapshot(
        _ authorization: CBManagerAuthorization
    ) -> PendantBluetoothAuthorization {
        switch authorization {
        case .notDetermined: .notDetermined
        case .restricted: .restricted
        case .denied: .denied
        case .allowedAlways: .allowed
        @unknown default: .notDetermined
        }
    }

    private static func stateSnapshot(_ state: CBManagerState) -> PendantBluetoothState {
        switch state {
        case .unknown: .unknown
        case .resetting: .resetting
        case .unsupported: .unsupported
        case .unauthorized: .unauthorized
        case .poweredOff: .poweredOff
        case .poweredOn: .poweredOn
        @unknown default: .unknown
        }
    }

    private static func properties(_ properties: CBCharacteristicProperties) -> [PendantGATTProperty] {
        var result: [PendantGATTProperty] = []
        if properties.contains(.broadcast) {
            result.append(.broadcast)
        }
        if properties.contains(.read) {
            result.append(.read)
        }
        if properties.contains(.writeWithoutResponse) {
            result.append(.writeWithoutResponse)
        }
        if properties.contains(.write) {
            result.append(.write)
        }
        if properties.contains(.notify) {
            result.append(.notify)
        }
        if properties.contains(.indicate) {
            result.append(.indicate)
        }
        if properties.contains(.authenticatedSignedWrites) {
            result.append(.authenticatedSignedWrites)
        }
        if properties.contains(.extendedProperties) {
            result.append(.extendedProperties)
        }
        if properties.contains(.notifyEncryptionRequired) {
            result.append(.notifyEncryptionRequired)
        }
        if properties.contains(.indicateEncryptionRequired) {
            result.append(.indicateEncryptionRequired)
        }
        return result
    }
}

private extension Array where Element == TransportEffect {
    func containsModeEffect(_ expected: TransportEffect.ModeKind) -> Bool {
        contains { $0.modeKind == expected }
    }
}

private extension TransportEffect {
    enum ModeKind {
        case beginLive
        case beginRecordingToFlash
        case beginDrainingFlash
    }

    var modeKind: ModeKind? {
        switch self {
        case .beginLive: .beginLive
        case .beginRecordingToFlash: .beginRecordingToFlash
        case .beginDrainingFlash: .beginDrainingFlash
        default: nil
        }
    }
}

private extension TransportState {
    var hasReadyTransport: Bool {
        switch self {
        case .ready, .live, .recordingToFlash, .drainingFlash: true
        default: false
        }
    }

    var isReadyLiveOrRecording: Bool {
        switch self {
        case .ready, .live, .recordingToFlash: true
        default: false
        }
    }
}

private actor WeakPendantCommandSender: PendantCommandSending {
    private weak var central: PendantCentral?

    init(central: PendantCentral) {
        self.central = central
    }

    var canSendWithResponse: Bool {
        get async {
            guard let central else { return false }
            return await central.canSendWithResponse
        }
    }

    func send(
        _ command: PendantCommand,
        requiring requirement: PendantWriteRequirement
    ) async throws {
        guard let central else { throw PendantCentralError.stopped }
        if command == .setMode(.recordToFlash) {
            try await central.sendRestorativeRecordToFlash()
            return
        }
        try await central.send(command, requiring: requirement)
    }
}

extension PendantCentral: @preconcurrency CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard acceptedWorkBoundary.acceptsNewWork else { return }
        snapshot.authorization = Self.authorizationSnapshot(CBCentralManager.authorization)
        snapshot.bluetoothState = Self.stateSnapshot(central.state)
        enqueueJournal(makeJournalEvent(from: PendantBluetoothEvidence.observation(
            authorization: snapshot.authorization,
            state: snapshot.bluetoothState
        )))
        publish()

        switch central.state {
        case .poweredOn:
            if reducer.state == .waitingForBluetooth {
                _ = reduce(.bluetoothPoweredOn)
            }
        case .unauthorized:
            if reducer.state != .idle {
                _ = reduce(.authorizationDenied)
            }
        case .unsupported:
            if reducer.state != .idle {
                _ = reduce(.bluetoothUnsupported)
            }
        case .unknown, .resetting, .poweredOff:
            break
        @unknown default:
            break
        }
    }

    public func centralManager(
        _: CBCentralManager,
        willRestoreState dict: [String: Any]
    ) {
        guard acceptedWorkBoundary.acceptsNewWork else { return }
        guard let restored = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?
            .first(where: { candidate in
                PendantStatusProbeTargetPolicy.select(
                    requiredPeripheralIdentifier: requiredPeripheralIdentifier,
                    selectedPeripheralIdentifier: selectedPeripheralIdentifier,
                    discoveredPeripheralIdentifier: candidate.identifier
                ) != nil
            })
        else { return }
        peripheral = restored
        restored.delegate = self
        selectedPeripheralIdentifier = restored.identifier
        knownPeripheralIdentifier = restored.identifier
        snapshot.peripheralIdentifier = restored.identifier
        snapshot.peripheralName = restored.name
        if restored.state == .connected {
            beginNewConnectionGeneration()
        }
        enqueueJournal(makeJournalEvent(
            kind: restored.state == .connected ? .connected : .discovered,
            message: "CoreBluetooth state restoration"
        ))
        _ = reduce(.restored(restored.identifier, isConnected: restored.state == .connected))
    }

    public func centralManager(
        _: CBCentralManager,
        didDiscover discoveredPeripheral: CBPeripheral,
        advertisementData _: [String: Any],
        rssi RSSI: NSNumber
    ) {
        guard acceptedWorkBoundary.acceptsNewWork else { return }
        guard reducer.state == .scanning else { return }
        guard let selectedIdentifier = PendantStatusProbeTargetPolicy.select(
            requiredPeripheralIdentifier: requiredPeripheralIdentifier,
            selectedPeripheralIdentifier: selectedPeripheralIdentifier,
            discoveredPeripheralIdentifier: discoveredPeripheral.identifier
        ) else { return }
        peripheral = discoveredPeripheral
        discoveredPeripheral.delegate = self
        selectedPeripheralIdentifier = selectedIdentifier
        knownPeripheralIdentifier = selectedIdentifier
        snapshot.peripheralIdentifier = selectedIdentifier
        snapshot.peripheralName = discoveredPeripheral.name
        snapshot.rssi = RSSI.intValue
        scanEvidence.recordDiscovery()
        incrementCounter(\.discoveries)
        enqueueJournal(makeJournalEvent(
            kind: .discovered,
            message: discoveredPeripheral.name,
            metadata: ["rssi": String(RSSI.intValue)]
        ))
        _ = reduce(.discovered(discoveredPeripheral.identifier))
    }

    public func centralManager(_ central: CBCentralManager, didConnect connected: CBPeripheral) {
        switch PendantDelegateAcceptanceGate.action(
            acceptsNewWork: acceptedWorkBoundary.acceptsNewWork,
            isDidConnect: true
        ) {
        case .process:
            break
        case .cancelConnectionWithoutCapture:
            central.cancelPeripheralConnection(connected)
            return
        case .ignore:
            return
        }
        switch PendantCentralManagerCallbackGate.didConnectAction(
            isCurrentObject: peripheral.map { $0 === connected } ?? true,
            peripheralIdentifier: connected.identifier,
            transportState: reducer.state
        ) {
        case .accept:
            break
        case .journalAndIgnore:
            journalRejectedCallback(
                peripheralIdentifier: connected.identifier,
                message: "rejected stale didConnect callback"
            )
            return
        case .journalAndCancelUnexpectedCurrent:
            journalRejectedCallback(
                peripheralIdentifier: connected.identifier,
                message: "rejected unexpected current didConnect callback"
            )
            central.cancelPeripheralConnection(connected)
            return
        case .journalAndCancelForeign:
            journalRejectedCallback(
                peripheralIdentifier: connected.identifier,
                message: "rejected foreign didConnect callback"
            )
            central.cancelPeripheralConnection(connected)
            return
        }
        peripheral = connected
        connected.delegate = self
        beginNewConnectionGeneration()
        selectedPeripheralIdentifier = connected.identifier
        knownPeripheralIdentifier = connected.identifier
        snapshot.peripheralIdentifier = connected.identifier
        snapshot.peripheralName = connected.name
        snapshot.gatt = .init()
        snapshot.batteryLevel = nil
        incrementCounter(\.connections)
        enqueueJournal(makeJournalEvent(kind: .connected))
        _ = reduce(.connected(connected.identifier))
    }

    public func centralManager(
        _: CBCentralManager,
        didFailToConnect failed: CBPeripheral,
        error: Error?
    ) {
        guard acceptedWorkBoundary.acceptsNewWork else { return }
        let isExpectedConnectingState: Bool
        if case let .connecting(expectedID) = reducer.state {
            isExpectedConnectingState = expectedID == failed.identifier
        } else {
            isExpectedConnectingState = false
        }
        let isExpectedCancellationCompletion: Bool
        if case let .disconnecting(expectedID) = reducer.state {
            isExpectedCancellationCompletion = expectedID == failed.identifier
        } else {
            isExpectedCancellationCompletion = false
        }
        let cancellationAction = PendantCentralManagerCallbackGate
            .didFailToConnectCancellationAction(
                isCurrentObject: isCurrentPeripheral(failed),
                isExpectedDisconnectingState: isExpectedCancellationCompletion,
                shouldReconnect: shouldReconnect
            )
        if case let .complete(recoverable) = cancellationAction {
            let failedGeneration = connectionGeneration
            let completesShutdown = disconnectBoundary.matches(
                peripheralIdentifier: failed.identifier,
                generation: failedGeneration
            )
            incrementCounter(\.disconnections)
            enqueueJournal(makeJournalEvent(
                kind: .disconnected,
                message: error.map(String.init(describing:))
                    ?? "pending connection cancelled"
            ))
            statusBoundary.failCurrent(.notReady)
            failAllWrites(PendantCentralError.notReady)
            beginNewConnectionGeneration()
            _ = reduce(.disconnected(
                failed.identifier,
                recoverable: recoverable && shouldReconnect
            ))
            if completesShutdown {
                acceptedWorkBoundary.seal()
            }
            disconnectBoundary.complete(
                peripheralIdentifier: failed.identifier,
                generation: failedGeneration
            )
            return
        }
        guard PendantCentralManagerCallbackGate.acceptsDidFailToConnect(
            isCurrentObject: isCurrentPeripheral(failed),
            isExpectedConnectingState: isExpectedConnectingState
        ) else {
            journalRejectedCallback(
                peripheralIdentifier: failed.identifier,
                message: "rejected stale didFailToConnect callback"
            )
            return
        }
        let failure = error.map { PendantCentralError.coreBluetooth(String(describing: $0)) }
        enqueueJournal(makeJournalEvent(
            kind: .transportError,
            message: failure.map(String.init(describing:)) ?? "connection failed"
        ))
        if let failure {
            record(failure)
        }
        _ = reduce(.disconnected(failed.identifier, recoverable: shouldReconnect))
    }

    public func centralManager(
        _: CBCentralManager,
        didDisconnectPeripheral disconnected: CBPeripheral,
        error: Error?
    ) {
        guard acceptedWorkBoundary.acceptsNewWork else { return }
        guard isCurrentPeripheral(disconnected) else {
            journalRejectedCallback(
                peripheralIdentifier: disconnected.identifier,
                message: "rejected stale didDisconnect callback"
            )
            return
        }
        let disconnectedGeneration = connectionGeneration
        let completesShutdown = disconnectBoundary.matches(
            peripheralIdentifier: disconnected.identifier,
            generation: disconnectedGeneration
        )
        incrementCounter(\.disconnections)
        let message = error.map(String.init(describing:)) ?? "disconnected"
        enqueueJournal(makeJournalEvent(kind: .disconnected, message: message))
        statusBoundary.failCurrent(.notReady)
        failAllWrites(PendantCentralError.notReady)
        txCharacteristic = nil
        rxCharacteristic = nil
        batteryCharacteristic = nil
        snapshot.canWriteWithResponse = false
        snapshot.canWriteWithoutResponse = false
        beginNewConnectionGeneration()
        _ = reduce(.disconnected(disconnected.identifier, recoverable: shouldReconnect))
        if completesShutdown {
            acceptedWorkBoundary.seal()
        }
        disconnectBoundary.complete(
            peripheralIdentifier: disconnected.identifier,
            generation: disconnectedGeneration
        )
    }
}

extension PendantCentral: @preconcurrency CBPeripheralDelegate {
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard acceptedWorkBoundary.acceptsNewWork else { return }
        guard isCurrentPeripheral(peripheral),
              case let .discovering(expectedID) = reducer.state,
              expectedID == peripheral.identifier
        else {
            journalRejectedCallback(
                peripheralIdentifier: peripheral.identifier,
                message: "rejected stale service-discovery callback"
            )
            return
        }
        let discoveredPeripheralIdentifier = peripheral.identifier
        if let error {
            gattDiscoveryErrors.append(PendantGATTDiscoveryError(
                stage: .services,
                message: String(describing: error)
            ))
            record(error)
            if mode == .statusProbe {
                _ = reduce(.fatal(.fatal(
                    code: "battery-service-discovery-failed",
                    message: String(describing: error)
                )))
                return
            }
            let evidence = PendantGATTDiscoveryEvidence(
                tree: snapshot.gatt,
                callbacksComplete: true,
                errors: gattDiscoveryErrors
            )
            _ = enqueueGATTSnapshot(
                evidence,
                peripheralIdentifier: discoveredPeripheralIdentifier
            ) { central in
                _ = central.reduce(.servicesDiscovered(
                    discoveredPeripheralIdentifier,
                    hasRequiredService: false
                ))
            }
            return
        }
        let services = peripheral.services ?? []
        serviceGenerations = Dictionary(uniqueKeysWithValues: services.map {
            (ObjectIdentifier($0), connectionGeneration)
        })
        snapshot.gatt.replaceServices(services.map {
            PendantGATTService(uuid: $0.uuid.uuidString, isPrimary: $0.isPrimary)
        })
        publish()
        if mode == .statusProbe {
            _ = reduce(.servicesDiscovered(
                discoveredPeripheralIdentifier,
                hasRequiredService: services.contains { $0.uuid == serviceUUID }
            ))
            return
        }
        guard services.contains(where: { $0.uuid == serviceUUID }) else {
            let evidence = PendantGATTDiscoveryEvidence.missingRequiredService(
                tree: snapshot.gatt,
                requiredServiceUUID: PendantUUIDs.service
            )
            gattDiscoveryErrors = evidence.errors
            publish()
            _ = enqueueGATTSnapshot(
                evidence,
                peripheralIdentifier: discoveredPeripheralIdentifier
            ) { central in
                _ = central.reduce(.servicesDiscovered(
                    discoveredPeripheralIdentifier,
                    hasRequiredService: false
                ))
            }
            return
        }
        _ = reduce(.servicesDiscovered(peripheral.identifier, hasRequiredService: true))
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard acceptedWorkBoundary.acceptsNewWork else { return }
        guard isCurrentService(service, peripheral: peripheral),
              case let .discovering(expectedID) = reducer.state,
              expectedID == peripheral.identifier
        else {
            journalRejectedCallback(
                peripheralIdentifier: peripheral.identifier,
                message: "rejected stale characteristic-discovery callback"
            )
            return
        }
        if let error {
            gattDiscoveryErrors.append(PendantGATTDiscoveryError(
                stage: .characteristics,
                serviceUUID: service.uuid.uuidString,
                message: String(describing: error)
            ))
            record(error)
            if mode == .statusProbe, service.uuid == serviceUUID {
                _ = reduce(.fatal(.fatal(
                    code: "battery-characteristic-discovery-failed",
                    message: String(describing: error)
                )))
                return
            }
        }
        let characteristics = service.characteristics ?? []
        for characteristic in characteristics {
            characteristicGenerations[ObjectIdentifier(characteristic)] = connectionGeneration
        }
        snapshot.gatt.replaceCharacteristics(
            serviceUUID: service.uuid.uuidString,
            characteristics: characteristics.map {
                PendantGATTCharacteristic(
                    uuid: $0.uuid.uuidString,
                    properties: Self.properties($0.properties)
                )
            }
        )

        if mode == .statusProbe {
            for characteristic in characteristics {
                if service.uuid == batteryServiceUUID,
                   characteristic.uuid == batteryLevelUUID
                {
                    batteryCharacteristic = characteristic
                    if characteristic.properties.contains(.read) {
                        peripheral.readValue(for: characteristic)
                    }
                }
                if service.uuid == serviceUUID, characteristic.uuid == txUUID {
                    txCharacteristic = characteristic
                }
                if service.uuid == serviceUUID, characteristic.uuid == rxUUID {
                    rxCharacteristic = characteristic
                }
            }
            pendingServiceDiscoveries.remove(ObjectIdentifier(service))
            publish()
            if pendingServiceDiscoveries.isEmpty {
                completeStatusProbeDiscovery(
                    peripheralIdentifier: peripheral.identifier
                )
            }
            return
        }

        pendingDescriptorDiscoveries.issue(characteristics.map(ObjectIdentifier.init))
        for characteristic in characteristics {
            peripheral.discoverDescriptors(for: characteristic)
            if service.uuid == serviceUUID, characteristic.uuid == txUUID {
                txCharacteristic = characteristic
            }
            if service.uuid == serviceUUID, characteristic.uuid == rxUUID {
                rxCharacteristic = characteristic
            }
            if service.uuid == batteryServiceUUID, characteristic.uuid == batteryLevelUUID {
                batteryCharacteristic = characteristic
                if characteristic.properties.contains(.read) {
                    peripheral.readValue(for: characteristic)
                }
            }
        }

        pendingServiceDiscoveries.remove(ObjectIdentifier(service))
        publish()
        finalizeGATTDiscoveryIfReady(peripheralIdentifier: peripheral.identifier)
    }

    private func finalizeGATTDiscoveryIfReady(peripheralIdentifier: UUID) {
        guard pendingServiceDiscoveries.isEmpty,
              pendingDescriptorDiscoveries.isComplete,
              !gattSnapshotJournaled else { return }
        let evidence = PendantGATTDiscoveryEvidence(
            tree: snapshot.gatt,
            callbacksComplete: true,
            errors: gattDiscoveryErrors
        )
        _ = enqueueGATTSnapshot(
            evidence,
            peripheralIdentifier: peripheralIdentifier
        ) { central in
            central.completeGATTDiscovery(peripheralIdentifier: peripheralIdentifier)
        }
    }

    private func completeStatusProbeDiscovery(peripheralIdentifier: UUID) {
        guard mode == .statusProbe, !gattSnapshotJournaled else { return }
        let evidence = PendantGATTDiscoveryEvidence(
            tree: snapshot.gatt,
            callbacksComplete: true,
            errors: gattDiscoveryErrors
        )
        _ = enqueueGATTSnapshot(
            evidence,
            peripheralIdentifier: peripheralIdentifier
        ) { central in
            central.completeGATTDiscovery(peripheralIdentifier: peripheralIdentifier)
        }
    }

    private func completeGATTDiscovery(peripheralIdentifier: UUID) {
        if mode == .statusProbe {
            let hasTX = txCharacteristic.map {
                $0.properties.contains(.write) || $0.properties.contains(.writeWithoutResponse)
            } ?? false
            let hasRX = rxCharacteristic.map {
                $0.properties.contains(.notify) || $0.properties.contains(.indicate)
            } ?? false
            snapshot.canWriteWithResponse = txCharacteristic?.properties.contains(.write) == true
            snapshot.canWriteWithoutResponse = txCharacteristic?.properties
                .contains(.writeWithoutResponse) == true
            publish()
            _ = reduce(.characteristicsDiscovered(
                peripheralIdentifier,
                hasTX: hasTX,
                hasRX: hasRX
            ))
            return
        }
        let hasTX = txCharacteristic.map {
            $0.properties.contains(.write) || $0.properties.contains(.writeWithoutResponse)
        } ?? false
        let hasRX = rxCharacteristic.map {
            $0.properties.contains(.notify) || $0.properties.contains(.indicate)
        } ?? false
        snapshot.canWriteWithResponse = txCharacteristic?.properties.contains(.write) == true
        snapshot.canWriteWithoutResponse = txCharacteristic?.properties.contains(.writeWithoutResponse) == true
        publish()
        _ = reduce(.characteristicsDiscovered(
            peripheralIdentifier,
            hasTX: hasTX,
            hasRX: hasRX
        ))
    }

    private func enqueueGATTSnapshot(
        _ evidence: PendantGATTDiscoveryEvidence,
        peripheralIdentifier: UUID,
        transition: @escaping @MainActor @Sendable (PendantCentral) -> Void
    ) -> Bool {
        guard !gattSnapshotJournaled else { return false }
        guard let encoded = try? evidence.canonicalJSONString(),
              let event = makeJournalEvent(
                  kind: .modeTransition,
                  message: "canonical GATT snapshot",
                  metadata: [
                      "observation": "gatt_snapshot",
                      "snapshot": encoded,
                  ]
              ) else { return false }
        let generation = connectionGeneration
        gattSnapshotJournaled = true
        let accepted = acceptedWorkBoundary.enqueueEvidenceTransition(
            event: event,
            sink: eventSink,
            transition: { [weak self] in
                guard let self,
                      self.connectionGeneration == generation,
                      self.peripheral?.identifier == peripheralIdentifier,
                      case let .discovering(expectedID) = self.reducer.state,
                      expectedID == peripheralIdentifier else { return }
                transition(self)
            },
            recordFailure: { [weak self] failure in self?.record(failure) }
        )
        if !accepted {
            gattSnapshotJournaled = false
        }
        return accepted
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverDescriptorsFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard acceptedWorkBoundary.acceptsNewWork else { return }
        guard isCurrentCharacteristic(characteristic, peripheral: peripheral) else {
            journalRejectedCallback(
                peripheralIdentifier: peripheral.identifier,
                characteristicUUID: characteristic.uuid.uuidString,
                message: "rejected stale descriptor-discovery callback"
            )
            return
        }
        guard pendingDescriptorDiscoveries.complete(ObjectIdentifier(characteristic)) else {
            journalRejectedCallback(
                peripheralIdentifier: peripheral.identifier,
                characteristicUUID: characteristic.uuid.uuidString,
                message: "rejected stale or duplicate descriptor-discovery callback"
            )
            return
        }
        let serviceUUID = characteristic.service?.uuid.uuidString
        if let error {
            gattDiscoveryErrors.append(PendantGATTDiscoveryError(
                stage: .descriptors,
                serviceUUID: serviceUUID,
                characteristicUUID: characteristic.uuid.uuidString,
                message: String(describing: error)
            ))
            record(error)
        } else if let serviceUUID {
            snapshot.gatt.replaceDescriptors(
                serviceUUID: serviceUUID,
                characteristicUUID: characteristic.uuid.uuidString,
                descriptors: (characteristic.descriptors ?? []).map {
                    PendantGATTDescriptor(uuid: $0.uuid.uuidString)
                }
            )
        } else {
            gattDiscoveryErrors.append(PendantGATTDiscoveryError(
                stage: .descriptors,
                characteristicUUID: characteristic.uuid.uuidString,
                message: "descriptor callback has no owning service"
            ))
            record(PendantCentralError.coreBluetooth(
                "descriptor callback has no owning service"
            ))
        }
        publish()
        finalizeGATTDiscoveryIfReady(peripheralIdentifier: peripheral.identifier)
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard acceptedWorkBoundary.acceptsNewWork else { return }
        guard isCurrentCharacteristic(characteristic, peripheral: peripheral),
              rxCharacteristic.map({ $0 === characteristic }) == true
        else {
            journalRejectedCallback(
                peripheralIdentifier: peripheral.identifier,
                characteristicUUID: characteristic.uuid.uuidString,
                message: "rejected stale notification-state callback"
            )
            return
        }
        guard characteristic.uuid == rxUUID else { return }
        let evidence = PendantRXSubscriptionEvidence.observation(
            serviceUUID: characteristic.service?.uuid.uuidString ?? PendantUUIDs.service,
            characteristicUUID: characteristic.uuid.uuidString,
            isNotifying: characteristic.isNotifying,
            errorDescription: error.map(String.init(describing:))
        )
        guard let event = makeJournalEvent(
            kind: evidence.kind,
            characteristicUUID: characteristic.uuid.uuidString,
            message: evidence.message,
            metadata: evidence.metadata
        ) else { return }
        let generation = connectionGeneration
        let peripheralIdentifier = peripheral.identifier
        let characteristicIdentifier = ObjectIdentifier(characteristic)
        let succeeded = error == nil && characteristic.isNotifying
        let errorDescription = error.map(String.init(describing:))
        _ = acceptedWorkBoundary.enqueueEvidenceTransition(
            event: event,
            sink: eventSink,
            transition: { [weak self] in
                guard let self,
                      self.connectionGeneration == generation,
                      self.peripheral?.identifier == peripheralIdentifier,
                      self.characteristicGenerations[characteristicIdentifier] == generation,
                      self.rxCharacteristic.map(ObjectIdentifier.init)
                      == characteristicIdentifier,
                      case let .subscribing(expectedID) = self.reducer.state,
                      expectedID == peripheralIdentifier else { return }
                guard succeeded else {
                    if let errorDescription {
                        self.record(PendantCentralError.coreBluetooth(errorDescription))
                    }
                    _ = self.reduce(.fatal(.missingRXCharacteristic))
                    return
                }
                _ = self.reduce(.subscribed(peripheralIdentifier))
                self.peripheral?.readRSSI()
            },
            recordFailure: { [weak self] failure in self?.record(failure) }
        )
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard acceptedWorkBoundary.acceptsNewWork else { return }
        let payload = characteristic.value
        incrementCounter(\.notifications)
        incrementCounter(\.notificationBytes, by: UInt64(clamping: payload?.count ?? 0))
        let isBattery = characteristic.uuid == batteryLevelUUID
            && characteristic.service?.uuid == batteryServiceUUID
        let isRX = characteristic.uuid == rxUUID
            && characteristic.service?.uuid == serviceUUID
        let route = PendantValueCallbackRouter.route(
            isCurrentCharacteristic: isCurrentCharacteristic(
                characteristic,
                peripheral: peripheral
            ),
            hasError: error != nil,
            isBattery: isBattery,
            isRX: isRX,
            transportState: reducer.state
        )
        let metadata = route == .rejectedStale
            ? PendantJournalIdentity.rejectedCallbackMetadata(observed: peripheral.identifier)
            : [:]
        guard let event = makeJournalEvent(
            kind: .notification,
            characteristicUUID: characteristic.uuid.uuidString,
            payload: payload,
            message: error.map(String.init(describing:)),
            metadata: metadata
        ) else { return }
        switch route {
        case .rejectedStale:
            enqueueJournal(event)
            snapshot.lastError = .coreBluetooth("rejected stale value callback")
            publish()
        case .journalErrorOnly:
            enqueueJournal(event)
            if let error {
                record(error)
            }
        case .battery:
            enqueueJournalThenPipeline(event: event, action: .batteryValue(event))
        case .live:
            enqueueJournalThenPipeline(event: event, action: .liveNotification(event))
        case .drain:
            enqueueJournalThenPipeline(event: event, action: .drainNotification(event))
        case .status:
            enqueueJournalThenPipeline(event: event, action: .statusNotification(event))
        case .journalOnly:
            enqueueJournal(event)
        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard acceptedWorkBoundary.acceptsNewWork else { return }
        let isCurrentTX = isCurrentCharacteristic(characteristic, peripheral: peripheral)
            && txCharacteristic.map { $0 === characteristic } == true
            && characteristic.uuid == txUUID
        guard PendantCallbackGate.acceptsResponseWriteCompletion(
            isCurrentCharacteristic: isCurrentTX,
            recordedGeneration: activeWrite?.connectionGeneration,
            currentGeneration: connectionGeneration,
            kind: activeWrite?.kind,
            wasIssued: activeWrite?.orchestrator.wasIssued == true,
            completionReceived: activeWrite?.orchestrator.completionReceived == true
        ),
            characteristic.uuid == txUUID,
            let token = activeWrite?.pending.token
        else {
            journalRejectedCallback(
                peripheralIdentifier: peripheral.identifier,
                characteristicUUID: characteristic.uuid.uuidString,
                message: "rejected stale or unexpected write completion"
            )
            return
        }
        let bluetoothError = error.map {
            PendantCentralError.coreBluetooth(String(describing: $0))
        }
        receiveWriteCompletion(token: token, bluetoothError: bluetoothError)
    }

    public func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard acceptedWorkBoundary.acceptsNewWork else { return }
        guard isCurrentPeripheral(peripheral),
              activeWrite?.connectionGeneration == connectionGeneration
        else {
            journalRejectedCallback(
                peripheralIdentifier: peripheral.identifier,
                message: "rejected stale write-without-response readiness callback"
            )
            return
        }
        issueWaitingWriteWithoutResponse()
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didReadRSSI RSSI: NSNumber,
        error: Error?
    ) {
        guard acceptedWorkBoundary.acceptsNewWork else { return }
        guard isCurrentPeripheral(peripheral) else {
            journalRejectedCallback(
                peripheralIdentifier: peripheral.identifier,
                message: "rejected stale RSSI callback"
            )
            return
        }
        if let error {
            record(error)
            return
        }
        snapshot.rssi = RSSI.intValue
        publish()
    }
}
