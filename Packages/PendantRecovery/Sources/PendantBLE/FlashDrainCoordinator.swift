import Foundation
import PendantCapture
import PendantProtocol

public enum PendantWriteRequirement: Sendable, Equatable {
    case responsePreferred
    case responseRequired
}

/// A value-only command boundary. CoreBluetooth objects never cross into the drain actor.
public protocol PendantCommandSending: Sendable {
    var canSendWithResponse: Bool { get async }

    func send(
        _ command: PendantCommand,
        requiring requirement: PendantWriteRequirement
    ) async throws
}

public struct PendantTimeInstant: Sendable, Equatable {
    public let wallMilliseconds: Int64
    public let monotonicNanoseconds: UInt64

    public init(wallMilliseconds: Int64, monotonicNanoseconds: UInt64) {
        self.wallMilliseconds = wallMilliseconds
        self.monotonicNanoseconds = monotonicNanoseconds
    }
}

public protocol PendantTimeProviding: Sendable {
    func now() -> PendantTimeInstant
}

public struct SystemPendantTimeSource: PendantTimeProviding {
    public init() {}

    public func now() -> PendantTimeInstant {
        let milliseconds = Date().timeIntervalSince1970 * 1_000
        let wallMilliseconds: Int64
        if milliseconds >= Double(Int64.max) {
            wallMilliseconds = Int64.max
        } else if milliseconds <= Double(Int64.min) {
            wallMilliseconds = Int64.min
        } else {
            wallMilliseconds = Int64(milliseconds.rounded(.towardZero))
        }
        return PendantTimeInstant(
            wallMilliseconds: wallMilliseconds,
            monotonicNanoseconds: DispatchTime.now().uptimeNanoseconds
        )
    }
}

public enum FlashDrainTimer: Sendable, Equatable, Hashable {
    case statusTimeout
    case pageStall
}

/// Scheduling is injected so safety-boundary tests can fire timers deterministically.
public protocol FlashDrainScheduling: Sendable {
    func schedule(
        _ timer: FlashDrainTimer,
        after delay: Duration,
        token: UUID,
        operation: @escaping @Sendable () async -> Void
    ) async

    func cancel(_ timer: FlashDrainTimer) async
}

public actor SystemFlashDrainScheduler: FlashDrainScheduling {
    private var tasks: [FlashDrainTimer: Task<Void, Never>] = [:]

    public init() {}

    public func schedule(
        _ timer: FlashDrainTimer,
        after delay: Duration,
        token _: UUID,
        operation: @escaping @Sendable () async -> Void
    ) {
        tasks[timer]?.cancel()
        tasks[timer] = Task {
            do {
                try await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                await operation()
            } catch {
                // Cancellation is the scheduler's normal control flow.
            }
        }
    }

    public func cancel(_ timer: FlashDrainTimer) {
        tasks.removeValue(forKey: timer)?.cancel()
    }
}

public enum FlashDrainStopReason: Sendable, Equatable {
    case requested
    case caughtUp
    case statusTimeout
    case pageStall
    case invalidNotification
    case missingNotificationPayload
    case unexpectedNotificationCharacteristic
    case invalidStorageRange
    case journalFailure
    case parseFailure
    case persistenceFailure
    case capturePreparationFailure
    case invalidPersistenceReceipt
    case pageSessionMismatch
    case pageOutsideStorageRange
    case commandFailure
    case acknowledgementRequiresResponse
    case acknowledgementCommitFailure
}

public enum AcknowledgementConfirmationRejectionReason: Sendable, Equatable {
    case coordinatorUnavailable
    case acknowledgementModeNotManual
    case disconnected
    case invalidPhase
    case promotedAuthorizationAlreadyConsumed
    case acknowledgementAlreadyInFlight
    case storageStateUnavailable
    case durableWatermarkUnavailable
    case ledgerNotEligible
    case ledgerDecisionDidNotMatchRequest(eligibleUpToIndex: Int)
    case requestedIndexOutsideStorageRange
    case requestedIndexExceedsDurableWatermark
    case alreadyAcknowledged
}

public enum AcknowledgementConfirmationFailureReason: Sendable, Equatable {
    case stateChanged
    case stateChangedAfterSend(upToIndex: Int)
    case responseRequiredUnavailable
    case commandSendFailed
    case acknowledgementCommitFailed(sentUpToIndex: Int)
}

public enum AcknowledgementConfirmationOutcome: Sendable, Equatable {
    case sent(upToIndex: Int, consumedPromotedAuthorization: Bool)
    case rejected(
        reason: AcknowledgementConfirmationRejectionReason,
        consumedPromotedAuthorization: Bool
    )
    case failed(
        reason: AcknowledgementConfirmationFailureReason,
        consumedPromotedAuthorization: Bool
    )
}

public enum FlashDrainPhase: Sendable, Equatable {
    case idle
    case waitingForStatus
    case draining
    case returningToRecord(FlashDrainStopReason)
    case safelyStopped(FlashDrainStopReason)
    case disconnected
}

public struct FlashDrainSnapshot: Sendable, Equatable {
    public let phase: FlashDrainPhase
    public let storageState: StorageState?
    public let resolvedPageRange: StoragePageRange?
    public let durableContiguousThrough: Int?
    public let lastAcknowledgedThrough: Int?
    public let isConnected: Bool
    public let acknowledgementMode: AcknowledgementMode
    public let recordModeRestored: Bool

    public init(
        phase: FlashDrainPhase,
        storageState: StorageState?,
        resolvedPageRange: StoragePageRange? = nil,
        durableContiguousThrough: Int?,
        lastAcknowledgedThrough: Int?,
        isConnected: Bool,
        acknowledgementMode: AcknowledgementMode = .disabled,
        recordModeRestored: Bool = false
    ) {
        self.phase = phase
        self.storageState = storageState
        self.resolvedPageRange = resolvedPageRange
        self.durableContiguousThrough = durableContiguousThrough
        self.lastAcknowledgedThrough = lastAcknowledgedThrough
        self.isConnected = isConnected
        self.acknowledgementMode = acknowledgementMode
        self.recordModeRestored = recordModeRestored
    }
}

public actor FlashDrainCoordinator {
    private enum PromotedManualAuthorizationState {
        case notPromoted
        case available
        case consumed
    }

    private struct QueuedNotification {
        let event: BLEJournalEvent
        let enqueueStateToken: UUID
        let completion: CheckedContinuation<Void, Never>
    }

    private struct QueueDepthWaiter {
        let minimumCount: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private struct ReturningStopDepthWaiter {
        let minimumCount: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private var acknowledgementMode: AcknowledgementMode
    private let commandSender: any PendantCommandSending
    private let eventSink: any BLEEventSink
    private let timeSource: any PendantTimeProviding
    private let scheduler: any FlashDrainScheduling
    private let limits: ProtocolLimits

    private var phase: FlashDrainPhase = .idle
    private var storageState: StorageState?
    private var resolvedPageRange: StoragePageRange?
    private var durableIndexes: Set<Int> = []
    private var durableContiguousThrough: Int?
    private var lastAcknowledgedThrough: Int?
    private var reassembler: FragmentReassembler
    private var timerTokens: [FlashDrainTimer: UUID] = [:]
    private var isConnected = false
    private var stateToken = UUID()
    private var activeRunToken: UUID?
    private var statusRequestRunToken: UUID?
    private var durableStorageSession: Int?
    private var acknowledgementInFlight = false
    private var recordModeRestored = false
    private var promotedManualAuthorizationState = PromotedManualAuthorizationState.notPromoted
    private var queuedNotifications: [QueuedNotification] = []
    private var isDrainingNotificationQueue = false
    private var queueDepthWaiters: [QueueDepthWaiter] = []
    private var returningToRecordWaiters: [CheckedContinuation<Void, Never>] = []
    private var returningStopDepthWaiters: [ReturningStopDepthWaiter] = []

    public init(
        acknowledgementMode: AcknowledgementMode,
        commandSender: any PendantCommandSending,
        eventSink: any BLEEventSink,
        timeSource: any PendantTimeProviding = SystemPendantTimeSource(),
        scheduler: any FlashDrainScheduling = SystemFlashDrainScheduler(),
        limits: ProtocolLimits = .init()
    ) {
        self.acknowledgementMode = acknowledgementMode
        self.commandSender = commandSender
        self.eventSink = eventSink
        self.timeSource = timeSource
        self.scheduler = scheduler
        self.limits = limits
        reassembler = FragmentReassembler(limits: limits)
    }

    public var snapshot: FlashDrainSnapshot {
        FlashDrainSnapshot(
            phase: phase,
            storageState: storageState,
            resolvedPageRange: resolvedPageRange,
            durableContiguousThrough: durableContiguousThrough,
            lastAcknowledgedThrough: lastAcknowledgedThrough,
            isConnected: isConnected,
            acknowledgementMode: acknowledgementMode,
            recordModeRestored: recordModeRestored
        )
    }

    /// Enables a single, explicit manual acknowledgement workflow after a disabled drain has
    /// genuinely reached its durable caught-up terminal. It never promotes to automatic mode.
    public func enableManualAcknowledgement() -> Bool {
        guard isConnected,
              phase == .safelyStopped(.caughtUp),
              isCaughtUp,
              let lastPage = resolvedPageRange?.lastPage,
              durableContiguousThrough == lastPage,
              !acknowledgementInFlight,
              acknowledgementMode == .disabled
        else { return false }
        acknowledgementMode = .manual
        promotedManualAuthorizationState = .available
        return true
    }

    public func start(statusTimeout: Duration = .seconds(8)) async {
        guard activeRunToken == nil,
              !acknowledgementInFlight,
              !phase.isReturningToRecord
        else { return }
        let token = UUID()
        stateToken = token
        activeRunToken = token
        isConnected = true
        recordModeRestored = false
        phase = .waitingForStatus
        statusRequestRunToken = nil
        storageState = nil
        resolvedPageRange = nil
        _ = reassembler.discardIncomplete()
        invalidateTimers()
        await cancelScheduledTimers()
        guard isCurrentActiveRun(token, phase: .waitingForStatus) else { return }

        let now = timeSource.now()
        do {
            try await commandSender.send(
                .setCurrentTime(milliseconds: now.wallMilliseconds),
                requiring: .responsePreferred
            )
            guard isCurrentActiveRun(token, phase: .waitingForStatus) else { return }
            statusRequestRunToken = token
            try await commandSender.send(.getDeviceStatus, requiring: .responsePreferred)
            guard isCurrentActiveRun(token, phase: .waitingForStatus),
                  statusRequestRunToken == token
            else { return }
        } catch {
            await safelyStop(.commandFailure, expectedStateToken: token)
            return
        }

        await schedule(.statusTimeout, after: statusTimeout, stateToken: token)
    }

    /// The raw event is durably journaled before its kind or bytes are inspected.
    public func receive(notification event: BLEJournalEvent) async {
        await withCheckedContinuation { completion in
            queuedNotifications.append(QueuedNotification(
                event: event,
                enqueueStateToken: stateToken,
                completion: completion
            ))
            resumeSatisfiedQueueDepthWaiters()
            guard !isDrainingNotificationQueue else { return }
            isDrainingNotificationQueue = true
            Task { await self.drainNotificationQueue() }
        }
    }

    /// Internal event-driven test seam for proving FIFO behavior without sleeps or polling.
    func waitForQueuedNotificationCount(_ minimumCount: Int) async {
        guard queuedNotifications.count < minimumCount else { return }
        await withCheckedContinuation { continuation in
            queueDepthWaiters.append(QueueDepthWaiter(
                minimumCount: minimumCount,
                continuation: continuation
            ))
        }
    }

    /// Internal event-driven test seam for lifecycle interleavings without scheduler sleeps.
    func waitForReturningStopWaiterCount(_ minimumCount: Int) async {
        guard returningToRecordWaiters.count < minimumCount else { return }
        await withCheckedContinuation { continuation in
            returningStopDepthWaiters.append(ReturningStopDepthWaiter(
                minimumCount: minimumCount,
                continuation: continuation
            ))
        }
    }

    private func drainNotificationQueue() async {
        while !queuedNotifications.isEmpty {
            let queued = queuedNotifications.removeFirst()
            await process(
                notification: queued.event,
                enqueueStateToken: queued.enqueueStateToken
            )
            queued.completion.resume()
        }
        isDrainingNotificationQueue = false
    }

    private func process(notification event: BLEJournalEvent, enqueueStateToken: UUID) async {
        let tokenBeforeJournal = enqueueStateToken
        do {
            try await eventSink.journal(event)
        } catch {
            if activeRunToken == tokenBeforeJournal {
                await safelyStop(.journalFailure, expectedStateToken: tokenBeforeJournal)
            }
            return
        }

        guard stateToken == tokenBeforeJournal else { return }
        guard event.kind == .notification else {
            if activeRunToken == tokenBeforeJournal {
                await safelyStop(.invalidNotification, expectedStateToken: tokenBeforeJournal)
            }
            return
        }
        guard let rawNotification = event.payload else {
            if activeRunToken == tokenBeforeJournal {
                await safelyStop(.missingNotificationPayload, expectedStateToken: tokenBeforeJournal)
            }
            return
        }
        guard event.characteristicUUID?.uppercased() == PendantUUIDs.rx else {
            if activeRunToken == tokenBeforeJournal {
                await safelyStop(
                    .unexpectedNotificationCharacteristic,
                    expectedStateToken: tokenBeforeJournal
                )
            }
            return
        }

        do {
            if try PendantPayloadDecoder.requestResponseID(from: rawNotification, limits: limits) != nil {
                return
            }
            if isCurrentActiveRun(tokenBeforeJournal, phase: .waitingForStatus) {
                guard statusRequestRunToken == tokenBeforeJournal else { return }
                if let status = try PendantPayloadDecoder.storageState(
                   from: rawNotification,
                   limits: limits
                ) {
                    await accept(status, runToken: tokenBeforeJournal)
                } else {
                    // Validate the envelope, but never assemble/persist before a status range exists.
                    _ = try BLEFragment.decode(rawNotification, limits: limits)
                }
                return
            }

            guard isCurrentActiveRun(tokenBeforeJournal, phase: .draining) else { return }
            if try PendantPayloadDecoder.storageState(
                from: rawNotification,
                limits: limits
            ) != nil {
                // A delayed or interleaved status response is already journaled. It must not be
                // interpreted as a flash-page fragment or abort an otherwise healthy drain.
                return
            }

            let fragment = try BLEFragment.decode(rawNotification, limits: limits)
            switch try reassembler.ingest(fragment) {
            case .waiting, .duplicate:
                return
            case .complete(_, let payload):
                let parsingProfile: FlashPageParsingProfile = acknowledgementMode == .disabled
                    ? .nonDestructiveImport
                    : .strict
                let pages = try PendantPayloadDecoder.flashPages(
                    from: payload,
                    profile: parsingProfile,
                    limits: limits
                )
                guard !pages.isEmpty else { return }
                await persistAndEvaluate(pages, runToken: tokenBeforeJournal)
            }
        } catch {
            await safelyStop(.parseFailure, expectedStateToken: tokenBeforeJournal)
        }
    }

    @discardableResult
    public func confirmAcknowledgement(
        through requestedIndex: Int
    ) async -> AcknowledgementConfirmationOutcome {
        let consumedPromotedAuthorization: Bool
        switch promotedManualAuthorizationState {
        case .notPromoted:
            consumedPromotedAuthorization = false
        case .available:
            // This mutation deliberately precedes every suspension point. A promoted manual
            // authorization represents one physical-ACK attempt, not one successful ACK.
            promotedManualAuthorizationState = .consumed
            consumedPromotedAuthorization = true
        case .consumed:
            return .rejected(
                reason: .promotedAuthorizationAlreadyConsumed,
                consumedPromotedAuthorization: false
            )
        }

        guard acknowledgementMode == .manual else {
            return .rejected(
                reason: .acknowledgementModeNotManual,
                consumedPromotedAuthorization: consumedPromotedAuthorization
            )
        }
        guard isConnected else {
            return .rejected(
                reason: .disconnected,
                consumedPromotedAuthorization: consumedPromotedAuthorization
            )
        }
        guard phase == .draining || (phase == .safelyStopped(.caughtUp) && isCaughtUp) else {
            return .rejected(
                reason: .invalidPhase,
                consumedPromotedAuthorization: consumedPromotedAuthorization
            )
        }
        let token = stateToken
        return await evaluateAcknowledgement(
            manualThrough: requestedIndex,
            stateToken: token,
            consumedPromotedAuthorization: consumedPromotedAuthorization
        )
    }

    public func handleDisconnect() async {
        stateToken = UUID()
        activeRunToken = nil
        statusRequestRunToken = nil
        isConnected = false
        recordModeRestored = false
        phase = .disconnected
        resumeReturningToRecordWaiters()
        invalidateTimers()
        _ = reassembler.discardIncomplete()
        acknowledgementInFlight = false
        await cancelScheduledTimers()
    }

    public func stop(reason: FlashDrainStopReason = .requested) async {
        if phase.isReturningToRecord {
            await withCheckedContinuation { continuation in
                returningToRecordWaiters.append(continuation)
                resumeSatisfiedReturningStopDepthWaiters()
            }
            return
        }
        guard !phase.isTerminal else { return }
        await safelyStop(reason, expectedStateToken: stateToken)
    }

    private func accept(_ status: StorageState, runToken: UUID) async {
        guard isCurrentActiveRun(runToken, phase: .waitingForStatus) else { return }
        storageState = status
        let pageRange: StoragePageRange
        do {
            pageRange = try StoragePageRange(resolving: status)
            resolvedPageRange = pageRange
        } catch {
            await safelyStop(.invalidStorageRange, expectedStateToken: runToken)
            return
        }

        do {
            try await eventSink.prepareFlashDrain(storageState: status)
            guard isCurrentActiveRun(runToken, phase: .waitingForStatus) else { return }
        } catch {
            await safelyStop(.capturePreparationFailure, expectedStateToken: runToken)
            return
        }

        if let durableStorageSession,
           durableStorageSession != status.currentStorageSession {
            durableIndexes.removeAll(keepingCapacity: true)
            durableContiguousThrough = nil
            lastAcknowledgedThrough = nil
        }
        durableStorageSession = status.currentStorageSession
        statusRequestRunToken = nil
        durableIndexes = Set(durableIndexes.lazy.filter {
            pageRange.contains($0)
        })
        recomputeDurableWatermark()
        await cancel(.statusTimeout)
        guard isCurrentActiveRun(runToken, phase: .waitingForStatus) else { return }

        if pageRange.isEmpty {
            await safelyStop(.caughtUp, expectedStateToken: runToken)
            return
        }

        do {
            try await commandSender.send(.setMode(.downloadFlash), requiring: .responsePreferred)
            guard isCurrentActiveRun(runToken, phase: .waitingForStatus) else { return }
        } catch {
            await safelyStop(.commandFailure, expectedStateToken: runToken)
            return
        }

        phase = .draining
        await schedule(.pageStall, after: .seconds(30), stateToken: runToken)
    }

    private func persistAndEvaluate(_ pages: [FlashPage], runToken: UUID) async {
        guard let storageState, let resolvedPageRange else {
            await safelyStop(.invalidStorageRange, expectedStateToken: runToken)
            return
        }
        for page in pages {
            guard let pageSession = page.session,
                  pageSession >= 0,
                  pageSession <= storageState.currentStorageSession else {
                await safelyStop(.pageSessionMismatch, expectedStateToken: runToken)
                return
            }
            guard resolvedPageRange.contains(page.index) else {
                await safelyStop(.pageOutsideStorageRange, expectedStateToken: runToken)
                return
            }
        }

        var persistedPage = false
        do {
            for page in pages {
                let commit = try await eventSink.persist(page: page)
                guard isCurrentActiveRun(runToken, phase: .draining) else { return }
                guard commit.key == PageKey(session: page.session, index: page.index),
                      commit.isDurable,
                      commit.rawDigest == Digest.sha256(page.rawData),
                      commit.frameDigests == page.opusFrames.map(Digest.sha256)
                else {
                    await safelyStop(.invalidPersistenceReceipt, expectedStateToken: runToken)
                    return
                }
                persistedPage = true
                durableIndexes.insert(page.index)
            }
        } catch {
            await safelyStop(.persistenceFailure, expectedStateToken: runToken)
            return
        }

        recomputeDurableWatermark()
        _ = await evaluateAcknowledgement(
            manualThrough: nil,
            stateToken: runToken,
            consumedPromotedAuthorization: false
        )

        guard persistedPage, isCurrentActiveRun(runToken, phase: .draining) else { return }
        if isCaughtUp {
            await safelyStop(.caughtUp, expectedStateToken: runToken)
        } else if phase == .draining {
            await schedule(.pageStall, after: .seconds(30), stateToken: runToken)
        }
    }

    private func evaluateAcknowledgement(
        manualThrough: Int?,
        stateToken token: UUID,
        consumedPromotedAuthorization: Bool
    ) async -> AcknowledgementConfirmationOutcome {
        guard stateToken == token else {
            return .failed(
                reason: .stateChanged,
                consumedPromotedAuthorization: consumedPromotedAuthorization
            )
        }
        guard isConnected else {
            return .rejected(
                reason: .disconnected,
                consumedPromotedAuthorization: consumedPromotedAuthorization
            )
        }
        guard !acknowledgementInFlight else {
            return .rejected(
                reason: .acknowledgementAlreadyInFlight,
                consumedPromotedAuthorization: consumedPromotedAuthorization
            )
        }
        guard storageState != nil else {
            return .rejected(
                reason: .storageStateUnavailable,
                consumedPromotedAuthorization: consumedPromotedAuthorization
            )
        }
        guard let pageRange = resolvedPageRange,
              let actualLastPage = pageRange.lastPage
        else {
            return .rejected(
                reason: .requestedIndexOutsideStorageRange,
                consumedPromotedAuthorization: consumedPromotedAuthorization
            )
        }

        acknowledgementInFlight = true
        defer { acknowledgementInFlight = false }
        let decision = await eventSink.acknowledgementDecision(
            mode: acknowledgementMode,
            manualThrough: manualThrough
        )
        guard stateToken == token, isConnected else {
            return .failed(
                reason: .stateChanged,
                consumedPromotedAuthorization: consumedPromotedAuthorization
            )
        }
        guard case .eligible(let sinkIndex) = decision else {
            return .rejected(
                reason: .ledgerNotEligible,
                consumedPromotedAuthorization: consumedPromotedAuthorization
            )
        }
        guard let localWatermark = durableContiguousThrough else {
            return .rejected(
                reason: .durableWatermarkUnavailable,
                consumedPromotedAuthorization: consumedPromotedAuthorization
            )
        }

        let candidate: Int
        if let manualThrough {
            // An explicit confirmation is an exact authorization. Never turn a request for a
            // larger watermark into a physical ACK for a smaller one.
            guard sinkIndex == manualThrough else {
                return .rejected(
                    reason: .ledgerDecisionDidNotMatchRequest(eligibleUpToIndex: sinkIndex),
                    consumedPromotedAuthorization: consumedPromotedAuthorization
                )
            }
            guard pageRange.contains(manualThrough) else {
                return .rejected(
                    reason: .requestedIndexOutsideStorageRange,
                    consumedPromotedAuthorization: consumedPromotedAuthorization
                )
            }
            guard manualThrough <= localWatermark else {
                return .rejected(
                    reason: .requestedIndexExceedsDurableWatermark,
                    consumedPromotedAuthorization: consumedPromotedAuthorization
                )
            }
            candidate = manualThrough
        } else {
            // Safe-automatic mode remains bounded by both independently durable watermarks and
            // the device-reported storage range.
            candidate = min(sinkIndex, localWatermark, actualLastPage)
        }
        guard pageRange.contains(candidate) else {
            return .rejected(
                reason: .requestedIndexOutsideStorageRange,
                consumedPromotedAuthorization: consumedPromotedAuthorization
            )
        }
        guard lastAcknowledgedThrough.map({ candidate > $0 }) ?? true else {
            return .rejected(
                reason: .alreadyAcknowledged,
                consumedPromotedAuthorization: consumedPromotedAuthorization
            )
        }

        let canSendWithResponse = await commandSender.canSendWithResponse
        guard stateToken == token, isConnected else {
            return .failed(
                reason: .stateChanged,
                consumedPromotedAuthorization: consumedPromotedAuthorization
            )
        }
        guard canSendWithResponse else {
            await safelyStop(.acknowledgementRequiresResponse, expectedStateToken: token)
            return .failed(
                reason: .responseRequiredUnavailable,
                consumedPromotedAuthorization: consumedPromotedAuthorization
            )
        }

        do {
            try await commandSender.send(
                .acknowledgeProcessedPages(upToIndex: candidate),
                requiring: .responseRequired
            )
        } catch {
            guard stateToken == token, isConnected else {
                return .failed(
                    reason: .stateChanged,
                    consumedPromotedAuthorization: consumedPromotedAuthorization
                )
            }
            await safelyStop(.commandFailure, expectedStateToken: token)
            return .failed(
                reason: .commandSendFailed,
                consumedPromotedAuthorization: consumedPromotedAuthorization
            )
        }
        guard stateToken == token, isConnected else {
            return .failed(
                reason: .stateChangedAfterSend(upToIndex: candidate),
                consumedPromotedAuthorization: consumedPromotedAuthorization
            )
        }

        do {
            try await eventSink.markAcknowledgementSent(upToIndex: candidate)
        } catch {
            guard stateToken == token, isConnected else {
                return .failed(
                    reason: .stateChangedAfterSend(upToIndex: candidate),
                    consumedPromotedAuthorization: consumedPromotedAuthorization
                )
            }
            await safelyStop(.acknowledgementCommitFailure, expectedStateToken: token)
            return .failed(
                reason: .acknowledgementCommitFailed(sentUpToIndex: candidate),
                consumedPromotedAuthorization: consumedPromotedAuthorization
            )
        }
        guard stateToken == token, isConnected else {
            return .failed(
                reason: .stateChangedAfterSend(upToIndex: candidate),
                consumedPromotedAuthorization: consumedPromotedAuthorization
            )
        }
        lastAcknowledgedThrough = candidate
        return .sent(
            upToIndex: candidate,
            consumedPromotedAuthorization: consumedPromotedAuthorization
        )
    }

    private var isCaughtUp: Bool {
        guard let lastPage = resolvedPageRange?.lastPage,
              let durableContiguousThrough
        else { return false }
        return durableContiguousThrough >= lastPage
    }

    private func recomputeDurableWatermark() {
        guard let pageRange = resolvedPageRange,
              let lastPage = pageRange.lastPage
        else {
            durableContiguousThrough = nil
            return
        }
        var index = pageRange.firstPage
        var watermark: Int?
        while durableIndexes.contains(index), index <= lastPage {
            watermark = index
            guard index < Int.max else { break }
            index += 1
        }
        durableContiguousThrough = watermark
    }

    private func schedule(
        _ timer: FlashDrainTimer,
        after delay: Duration,
        stateToken expectedStateToken: UUID
    ) async {
        guard stateToken == expectedStateToken else { return }
        let token = UUID()
        timerTokens[timer] = token
        await scheduler.schedule(timer, after: delay, token: token) { [weak self] in
            await self?.timerFired(timer, token: token, stateToken: expectedStateToken)
        }
        guard stateToken == expectedStateToken else {
            timerTokens.removeValue(forKey: timer)
            await scheduler.cancel(timer)
            return
        }
    }

    private func cancel(_ timer: FlashDrainTimer) async {
        timerTokens.removeValue(forKey: timer)
        await scheduler.cancel(timer)
    }

    private func invalidateTimers() {
        timerTokens.removeAll(keepingCapacity: true)
    }

    private func cancelScheduledTimers() async {
        await scheduler.cancel(.statusTimeout)
        await scheduler.cancel(.pageStall)
    }

    private func timerFired(_ timer: FlashDrainTimer, token: UUID, stateToken: UUID) async {
        guard self.stateToken == stateToken, timerTokens[timer] == token else { return }
        timerTokens.removeValue(forKey: timer)
        switch timer {
        case .statusTimeout:
            guard phase == .waitingForStatus else { return }
            await safelyStop(.statusTimeout, expectedStateToken: stateToken)
        case .pageStall:
            guard phase == .draining else { return }
            await safelyStop(.pageStall, expectedStateToken: stateToken)
        }
    }

    private func resumeReturningToRecordWaiters() {
        let waiters = returningToRecordWaiters
        returningToRecordWaiters.removeAll(keepingCapacity: true)
        for waiter in waiters { waiter.resume() }
    }

    private func resumeSatisfiedReturningStopDepthWaiters() {
        let satisfied = returningStopDepthWaiters.filter {
            returningToRecordWaiters.count >= $0.minimumCount
        }
        returningStopDepthWaiters.removeAll {
            returningToRecordWaiters.count >= $0.minimumCount
        }
        for waiter in satisfied { waiter.continuation.resume() }
    }

    private func safelyStop(
        _ reason: FlashDrainStopReason,
        expectedStateToken: UUID
    ) async {
        guard stateToken == expectedStateToken, isConnected else { return }
        let exitToken = UUID()
        stateToken = exitToken
        activeRunToken = nil
        statusRequestRunToken = nil
        phase = .returningToRecord(reason)
        recordModeRestored = false
        invalidateTimers()
        _ = reassembler.discardIncomplete()
        acknowledgementInFlight = false
        await cancelScheduledTimers()
        guard stateToken == exitToken, isConnected else { return }
        do {
            try await commandSender.send(.setMode(.recordToFlash), requiring: .responsePreferred)
            guard stateToken == exitToken else { return }
            recordModeRestored = true
            phase = .safelyStopped(reason)
            resumeReturningToRecordWaiters()
        } catch {
            if stateToken == exitToken {
                recordModeRestored = false
                phase = .safelyStopped(.commandFailure)
                resumeReturningToRecordWaiters()
            }
        }
    }

    private func isCurrentActiveRun(_ token: UUID, phase expectedPhase: FlashDrainPhase) -> Bool {
        stateToken == token
            && activeRunToken == token
            && isConnected
            && phase == expectedPhase
    }

    private func resumeSatisfiedQueueDepthWaiters() {
        let satisfied = queueDepthWaiters.filter {
            queuedNotifications.count >= $0.minimumCount
        }
        queueDepthWaiters.removeAll {
            queuedNotifications.count >= $0.minimumCount
        }
        for waiter in satisfied {
            waiter.continuation.resume()
        }
    }
}

private extension FlashDrainPhase {
    var isReturningToRecord: Bool {
        if case .returningToRecord = self { return true }
        return false
    }

    var isTerminal: Bool {
        switch self {
        case .safelyStopped, .disconnected: true
        case .idle, .waitingForStatus, .draining, .returningToRecord: false
        }
    }
}
