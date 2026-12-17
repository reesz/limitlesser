import Foundation
import PendantBLE
import PendantCapture
import PendantProtocol

enum PendantCleanupCoordinatorError: Error, LocalizedError {
    case missingReceipt
    case backendNotAccepted
    case receiptEvidenceMismatch
    case missingVerifiedAuthorization
    case connectionTimedOut
    case wrongPeripheral
    case responseWriteUnavailable
    case transportFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingReceipt:
            String(localized: "The Pendant import receipt is missing.")
        case .backendNotAccepted:
            String(localized: "The imported audio is no longer fully accepted by the backend.")
        case .receiptEvidenceMismatch:
            String(localized: "The verified capture does not match its import receipt.")
        case .missingVerifiedAuthorization:
            String(localized: "The cleanup command is missing verified authorization.")
        case .connectionTimedOut:
            String(localized: "Timed out waiting for the exact Pendant to become command-ready.")
        case .wrongPeripheral:
            String(localized: "A different Pendant connected during cleanup.")
        case .responseWriteUnavailable:
            String(localized: "The Pendant connection does not support response-required writes.")
        case let .transportFailed(message):
            String(localized: "The Pendant transport failed: \(message)")
        }
    }
}

enum PendantCleanupFreshStatus: Equatable, Sendable {
    case acknowledge(lastPage: Int)
    case alreadyCleaned
    case incompatible(reason: String)

    static func classify(
        _ fresh: StorageState,
        original: StorageState,
        authorizedRange: StoragePageRange
    ) -> Self {
        guard let authorizedLastPage = authorizedRange.lastPage else {
            return .incompatible(reason: String(localized: "The verified cleanup range is empty."))
        }
        guard fresh.totalCapturePages == original.totalCapturePages else {
            return .incompatible(reason: String(localized: "The Pendant storage capacity changed."))
        }
        guard fresh.currentStorageSession >= original.currentStorageSession else {
            return .incompatible(reason: String(localized: "The Pendant storage session regressed."))
        }
        guard fresh.oldestFlashPage >= original.oldestFlashPage else {
            return .incompatible(reason: String(localized: "The oldest stored page regressed."))
        }
        guard fresh.newestFlashPage >= original.newestFlashPage else {
            return .incompatible(reason: String(localized: "The newest stored page regressed."))
        }
        let freshRange: StoragePageRange
        do {
            freshRange = try StoragePageRange(resolving: fresh)
        } catch {
            return .incompatible(
                reason: String(localized: "The fresh Pendant storage accounting is invalid: \(error)")
            )
        }
        if fresh.oldestFlashPage > authorizedLastPage {
            return .alreadyCleaned
        }
        guard authorizedRange.contains(fresh.oldestFlashPage),
              freshRange.contains(authorizedLastPage) else {
            return .incompatible(
                reason: String(
                    localized: "The fresh Pendant range does not contain the exact verified cleanup target."
                )
            )
        }
        return .acknowledge(lastPage: authorizedLastPage)
    }
}

/// App-level wrapper for Task 5A's package-owned authorization. The raw value remains
/// non-constructible outside PendantCapture; a real transport refuses test-only evidence.
struct PendantCleanupAuthorization: Sendable {
    let captureID: UUID
    let peripheralIdentifier: UUID
    let originalStorageState: StorageState
    let resolvedPageRange: StoragePageRange
    let orderedSourceKeys: [String]
    let receiptGroupingVersion: PendantRecordingGroupingVersion
    /// What the extractor derives from the retained bundle right now — after
    /// a v1 grouping repair this must match the receipt's corrected keys or
    /// the acknowledgement cannot be proven safe.
    let currentOrderedSourceKeys: [String]
    fileprivate let verified: VerifiedPendantCleanupAuthorization?

    init(verified: VerifiedPendantCleanupAuthorization) {
        captureID = verified.captureID
        peripheralIdentifier = verified.peripheralIdentifier
        originalStorageState = verified.originalStorageState
        resolvedPageRange = verified.resolvedPageRange
        orderedSourceKeys = verified.orderedSourceKeys
        receiptGroupingVersion = verified.receiptGroupingVersion
        currentOrderedSourceKeys = verified.currentOrderedSourceKeys
        self.verified = verified
    }

    static func testing(
        captureID: UUID,
        peripheralIdentifier: UUID,
        originalStorageState: StorageState,
        resolvedPageRange: StoragePageRange,
        orderedSourceKeys: [String],
        receiptGroupingVersion: PendantRecordingGroupingVersion = .physicalSessionsV2,
        currentOrderedSourceKeys: [String]? = nil
    ) -> Self {
        Self(
            captureID: captureID,
            peripheralIdentifier: peripheralIdentifier,
            originalStorageState: originalStorageState,
            resolvedPageRange: resolvedPageRange,
            orderedSourceKeys: orderedSourceKeys,
            receiptGroupingVersion: receiptGroupingVersion,
            currentOrderedSourceKeys: currentOrderedSourceKeys ?? orderedSourceKeys,
            verified: nil
        )
    }

    func replacing(orderedSourceKeys: [String]) -> Self {
        Self(
            captureID: captureID,
            peripheralIdentifier: peripheralIdentifier,
            originalStorageState: originalStorageState,
            resolvedPageRange: resolvedPageRange,
            orderedSourceKeys: orderedSourceKeys,
            receiptGroupingVersion: receiptGroupingVersion,
            currentOrderedSourceKeys: currentOrderedSourceKeys,
            verified: verified
        )
    }

    private init(
        captureID: UUID,
        peripheralIdentifier: UUID,
        originalStorageState: StorageState,
        resolvedPageRange: StoragePageRange,
        orderedSourceKeys: [String],
        receiptGroupingVersion: PendantRecordingGroupingVersion,
        currentOrderedSourceKeys: [String],
        verified: VerifiedPendantCleanupAuthorization?
    ) {
        self.captureID = captureID
        self.peripheralIdentifier = peripheralIdentifier
        self.originalStorageState = originalStorageState
        self.resolvedPageRange = resolvedPageRange
        self.orderedSourceKeys = orderedSourceKeys
        self.receiptGroupingVersion = receiptGroupingVersion
        self.currentOrderedSourceKeys = currentOrderedSourceKeys
        self.verified = verified
    }
}

@MainActor
protocol PendantCleanupTransport: AnyObject {
    var deviceSnapshotHandler:
        (@MainActor @Sendable (PendantCentralSnapshot) -> Void)? { get set }
    func connect() async throws
    func requestStorageStatus() async throws -> StorageState
    func acknowledgeProcessedPages(
        authorizedBy authorization: PendantCleanupAuthorization
    ) async throws
    func disconnect() async
}

extension PendantCleanupTransport {
    var deviceSnapshotHandler:
        (@MainActor @Sendable (PendantCentralSnapshot) -> Void)? {
        get { nil }
        set { _ = newValue }
    }
}

@MainActor
private final class PendantCentralCleanupTransport: PendantCleanupTransport {
    private let authorization: PendantCleanupAuthorization
    private let peripheralIdentifier: UUID
    private let central: PendantCentral

    init(authorization: PendantCleanupAuthorization, eventSink: any BLEEventSink) {
        self.authorization = authorization
        peripheralIdentifier = authorization.peripheralIdentifier
        central = PendantCentral(
            eventSink: eventSink,
            knownPeripheralIdentifier: authorization.peripheralIdentifier
        )
    }

    var deviceSnapshotHandler:
        (@MainActor @Sendable (PendantCentralSnapshot) -> Void)? {
        get { central.snapshotHandler }
        set { central.snapshotHandler = newValue }
    }

    func connect() async throws {
        central.start()
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while ContinuousClock.now < deadline {
            let snapshot = central.snapshot
            switch snapshot.transportState {
            case .ready, .live, .recordingToFlash:
                guard snapshot.peripheralIdentifier == peripheralIdentifier else {
                    throw PendantCleanupCoordinatorError.wrongPeripheral
                }
                guard snapshot.canWriteWithResponse else {
                    throw PendantCleanupCoordinatorError.responseWriteUnavailable
                }
                return
            case let .failed(failure):
                throw PendantCleanupCoordinatorError.transportFailed(
                    String(reflecting: failure)
                )
            default:
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw PendantCleanupCoordinatorError.connectionTimedOut
    }

    func requestStorageStatus() async throws -> StorageState {
        try await central.requestStorageStatus()
    }

    func acknowledgeProcessedPages(
        authorizedBy authorization: PendantCleanupAuthorization
    ) async throws {
        guard let verified = authorization.verified else {
            throw PendantCleanupCoordinatorError.missingVerifiedAuthorization
        }
        try await central.acknowledgeProcessedPages(authorizedBy: verified)
    }

    func disconnect() async {
        guard let verified = authorization.verified else { return }
        try? await central.disconnectAfterVerifiedCleanup(authorizedBy: verified)
    }
}

@MainActor
final class PendantCleanupCoordinator {
    typealias AuthorizationProvider = (URL, StorageState, [String]) throws
        -> PendantCleanupAuthorization
    typealias JournalProvider = (UUID) throws -> PendantCleanupJournalHandle
    typealias TransportProvider = (
        PendantCleanupAuthorization,
        any BLEEventSink
    ) -> any PendantCleanupTransport

    private let receiptStore: PendantImportReceiptStore
    private let preferences: PendantPreferences
    private let operationGate: PendantBLEOperationGate
    private let authorizationProvider: AuthorizationProvider
    private let journalProvider: JournalProvider
    private let transportProvider: TransportProvider
    private let deviceSnapshotHandler:
        (@MainActor @Sendable (PendantCentralSnapshot) -> Void)?
    private let confirmedStorageStatusHandler:
        (@MainActor @Sendable (StorageState, UUID) -> Void)?
    private let now: () -> Date
    private var activeCaptureIDs = Set<UUID>()
    private var automaticSweepIsActive = false

    init(
        receiptStore: PendantImportReceiptStore,
        preferences: PendantPreferences,
        operationGate: PendantBLEOperationGate,
        applicationSupportDirectory: URL = StoreSupport.applicationSupportDirectory(),
        authorizationProvider: AuthorizationProvider? = nil,
        journalProvider: JournalProvider? = nil,
        transportProvider: TransportProvider? = nil,
        deviceSnapshotHandler:
        (@MainActor @Sendable (PendantCentralSnapshot) -> Void)? = nil,
        confirmedStorageStatusHandler:
        (@MainActor @Sendable (StorageState, UUID) -> Void)? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.receiptStore = receiptStore
        self.preferences = preferences
        self.operationGate = operationGate
        self.authorizationProvider = authorizationProvider ?? { bundleURL, original, sourceKeys in
            try PendantCleanupAuthorization(verified: BundleVerifier()
                .verifiedPendantCleanupAuthorization(
                    bundleURL,
                    originalStorageState: original,
                    expectedOrderedSourceKeys: sourceKeys
                ))
        }
        self.journalProvider = journalProvider ?? {
            try PendantCleanupJournalFactory(
                applicationSupportDirectory: applicationSupportDirectory
            ).makeJournal(attemptID: $0)
        }
        self.transportProvider = transportProvider ?? { authorization, eventSink in
            PendantCentralCleanupTransport(
                authorization: authorization,
                eventSink: eventSink
            )
        }
        self.deviceSnapshotHandler = deviceSnapshotHandler
        self.confirmedStorageStatusHandler = confirmedStorageStatusHandler
        self.now = now
    }

    func cleanup(receiptID: UUID) async {
        await run(receiptID: receiptID, queryOnly: false)
    }

    func checkCleanupStatus(receiptID: UUID) async {
        await run(receiptID: receiptID, queryOnly: true)
    }

    func resumePendingCleanups() async {
        guard let snapshots = try? receiptStore.cleanupSnapshots(
            dispositions: [.sending, .awaitingConfirmation]
        ) else { return }
        for snapshot in snapshots {
            await run(receiptID: snapshot.captureID, queryOnly: false)
        }
    }

    func startEligibleAutomaticCleanups() async {
        guard preferences.automaticCleanupEnabled, !automaticSweepIsActive else { return }
        automaticSweepIsActive = true
        defer { automaticSweepIsActive = false }
        guard let snapshots = try? receiptStore.cleanupSnapshots(dispositions: [.eligible]) else {
            return
        }
        for snapshot in snapshots where snapshot.backendAccepted {
            await run(receiptID: snapshot.captureID, queryOnly: false)
        }
    }

    private func run(receiptID: UUID, queryOnly: Bool) async {
        guard activeCaptureIDs.insert(receiptID).inserted else { return }
        defer { activeCaptureIDs.remove(receiptID) }

        let gateToken: UUID
        do {
            gateToken = try operationGate.acquire()
        } catch {
            return
        }
        defer { operationGate.release(gateToken) }

        var stage = "receipt"
        var transport: (any PendantCleanupTransport)?
        var acknowledgementMayHaveBeenIssued = false
        do {
            guard let receipt = try receiptStore.snapshot(captureID: receiptID) else {
                throw PendantCleanupCoordinatorError.missingReceipt
            }
            acknowledgementMayHaveBeenIssued = switch receipt.cleanupDisposition {
            case .sending, .awaitingConfirmation, .outcomeUncertain:
                true
            case .retained, .eligible, .cleaned, .failed:
                false
            }
            guard receipt.backendAccepted else {
                throw PendantCleanupCoordinatorError.backendNotAccepted
            }
            guard receipt.cleanupDisposition != .cleaned else { return }

            stage = "verification"
            let bundleURL = try receiptStore.bundleURL(for: receipt)
            let authorization = try authorizationProvider(
                bundleURL,
                receipt.storageState,
                receipt.orderedSourceKeys
            )
            guard Self.authorization(authorization, matches: receipt) else {
                throw PendantCleanupCoordinatorError.receiptEvidenceMismatch
            }

            stage = "journal"
            let attemptID = UUID()
            let journal = try journalProvider(attemptID)
            try receiptStore.updateCleanup(
                captureID: receiptID,
                to: receipt.cleanupDisposition,
                attemptID: attemptID,
                journalRelativePath: journal.relativePath,
                clearFailure: true,
                at: now()
            )

            stage = "connection"
            let cleanupTransport = transportProvider(
                authorization,
                journal.eventSink
            )
            cleanupTransport.deviceSnapshotHandler = deviceSnapshotHandler
            transport = cleanupTransport
            try await cleanupTransport.connect()

            stage = "freshStatus"
            let fresh = try await cleanupTransport.requestStorageStatus()
            try receiptStore.updateCleanup(
                captureID: receiptID,
                to: receipt.cleanupDisposition,
                observedStorageState: fresh,
                clearFailure: true,
                at: now()
            )
            switch PendantCleanupFreshStatus.classify(
                fresh,
                original: authorization.originalStorageState,
                authorizedRange: authorization.resolvedPageRange
            ) {
            case .alreadyCleaned:
                let completedAt = now()
                try receiptStore.updateCleanup(
                    captureID: receiptID,
                    to: .cleaned,
                    observedStorageState: fresh,
                    completedAt: completedAt,
                    clearFailure: true,
                    at: completedAt
                )
                try? receiptStore.markConfirmedCleanedRanges(
                    peripheralIdentifier: authorization.peripheralIdentifier,
                    observedStorageState: fresh,
                    completedAt: completedAt
                )
                confirmedStorageStatusHandler?(
                    fresh,
                    authorization.peripheralIdentifier
                )
                await cleanupTransport.disconnect()
                return
            case let .incompatible(reason):
                try receiptStore.updateCleanup(
                    captureID: receiptID,
                    to: .outcomeUncertain,
                    observedStorageState: fresh,
                    failureStage: "freshStatus",
                    failureMessage: reason,
                    at: now()
                )
                await cleanupTransport.disconnect()
                return
            case .acknowledge:
                if queryOnly {
                    await cleanupTransport.disconnect()
                    return
                }
            }

            stage = "backendRecheck"
            guard let recheck = try receiptStore.snapshot(captureID: receiptID),
                  recheck.backendAccepted,
                  Self.authorization(authorization, matches: recheck) else {
                throw PendantCleanupCoordinatorError.backendNotAccepted
            }

            stage = "persistSending"
            try receiptStore.updateCleanup(
                captureID: receiptID,
                to: .sending,
                clearFailure: true,
                at: now()
            )

            stage = "acknowledgement"
            acknowledgementMayHaveBeenIssued = true
            try await cleanupTransport.acknowledgeProcessedPages(
                authorizedBy: authorization
            )
            try receiptStore.updateCleanup(
                captureID: receiptID,
                to: .awaitingConfirmation,
                clearFailure: true,
                at: now()
            )

            stage = "confirmation"
            let confirmed: StorageState
            do {
                confirmed = try await cleanupTransport.requestStorageStatus()
            } catch {
                try? receiptStore.updateCleanup(
                    captureID: receiptID,
                    to: .awaitingConfirmation,
                    failureStage: "confirmation",
                    failureMessage: Self.technicalMessage(for: error),
                    at: now()
                )
                await cleanupTransport.disconnect()
                return
            }
            let confirmation = PendantCleanupFreshStatus.classify(
                confirmed,
                original: authorization.originalStorageState,
                authorizedRange: authorization.resolvedPageRange
            )
            switch confirmation {
            case .alreadyCleaned:
                let completedAt = now()
                try receiptStore.updateCleanup(
                    captureID: receiptID,
                    to: .cleaned,
                    observedStorageState: confirmed,
                    completedAt: completedAt,
                    clearFailure: true,
                    at: completedAt
                )
                try? receiptStore.markConfirmedCleanedRanges(
                    peripheralIdentifier: authorization.peripheralIdentifier,
                    observedStorageState: confirmed,
                    completedAt: completedAt
                )
                confirmedStorageStatusHandler?(
                    confirmed,
                    authorization.peripheralIdentifier
                )
            case .acknowledge, .incompatible:
                try receiptStore.updateCleanup(
                    captureID: receiptID,
                    to: .awaitingConfirmation,
                    observedStorageState: confirmed,
                    failureStage: "confirmation",
                    failureMessage: String(
                        localized: "The fresh storage status did not confirm that the verified pages were freed."
                    ),
                    at: now()
                )
            }
        } catch {
            let disposition: PendantCleanupDisposition = acknowledgementMayHaveBeenIssued
                ? .outcomeUncertain
                : .failed
            try? receiptStore.updateCleanup(
                captureID: receiptID,
                to: disposition,
                failureStage: stage,
                failureMessage: Self.technicalMessage(for: error),
                at: now()
            )
        }
        await transport?.disconnect()
    }

    private static func authorization(
        _ authorization: PendantCleanupAuthorization,
        matches receipt: PendantImportReceiptSnapshot
    ) -> Bool {
        authorization.captureID == receipt.captureID
            && authorization.peripheralIdentifier == receipt.peripheralIdentifier
            && authorization.originalStorageState == receipt.storageState
            && authorization.resolvedPageRange.firstPage == receipt.rangeFirstPage
            && authorization.resolvedPageRange.lastPage == receipt.rangeLastPage
            && authorization.resolvedPageRange.count == receipt.rangeCount
            && authorization.orderedSourceKeys == receipt.orderedSourceKeys
            // After a v1 grouping repair the durable audio lives under the
            // corrected keys; stale extractor evidence must fail before any
            // transport contact — acknowledging frees flash irreversibly.
            && (receipt.reconciliationVersion == nil
                || authorization.currentOrderedSourceKeys == receipt.correctedSourceKeys)
    }

    private static func technicalMessage(for error: any Error) -> String {
        let reflected = String(reflecting: error)
        guard let localized = (error as? LocalizedError)?.errorDescription,
              !localized.isEmpty,
              localized != reflected else { return reflected }
        return "\(reflected): \(localized)"
    }
}
