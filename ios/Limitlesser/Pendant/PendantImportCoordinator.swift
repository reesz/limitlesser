import Foundation
import Observation
import PendantBLE
import PendantCapture
import PendantProtocol

enum PendantImportErrorPresentation {
    static func message(for error: any Error) -> String {
        if let error = error as? NonDestructivePendantImportError {
            return message(for: error)
        }
        if let error = error as? PendantCaptureSessionError {
            switch error {
            case .localCaptureIdentityMismatch:
                return differentPendant
            case .localCaptureIsNotClean, .localCaptureTargetMismatch:
                return verificationFailed
            case .missingStorageState:
                return unsafeStorage
            }
        }
        if let error = error as? PendantCaptureStoreError {
            switch error {
            case .captureIdentityMismatch:
                return differentPendant
            case .captureManifestUnavailable, .cleanCaptureRequiresLocalResume,
                 .missingSidecar:
                return cannotReopenSavedCopy
            case .alreadyActive:
                return String(localized: "A Pendant import is already running.")
            case .noActiveCapture:
                return String(localized: "The saved Pendant copy was interrupted. Try the import again.")
            }
        }
        if error is PendantActiveImportError || error is DecodingError {
            return cannotReopenSavedCopy
        }
        if let error = error as? VerifiedFlashCaptureError {
            switch error {
            case .verificationFailed, .inconsistentDurableReplay, .unparseablePage:
                return verificationFailed
            case .openManifest:
                return String(
                    localized: "The saved Pendant copy is incomplete. Try the import again to resume it."
                )
            }
        }
        if error is StoragePageRangeError {
            return unsafeStorage
        }
        if error is CaptureBundleError {
            return String(
                localized: "Copying stopped to protect the downloaded data. The partial copy was preserved; try again."
            )
        }
        return String(
            localized: "Limitlesser could not finish adding the copied recordings. Please try again."
        )
    }

    private static func message(for error: NonDestructivePendantImportError) -> String {
        switch error {
        case .alreadyImporting:
            String(localized: "A Pendant import is already running.")
        case let .transportFailed(failure):
            message(for: failure)
        case .transportEnded:
            connectionLost
        case .unexpectedPeripheralIdentifier:
            differentPendant
        case let .drainStopped(reason):
            message(for: reason)
        case .missingStorageState, .missingResolvedPageRange:
            unsafeStorage
        case .recordModeNotRestored:
            String(
                localized: "Limitlesser could not finish returning the Pendant to storage mode. Keep it nearby and try the import again. Nothing was deleted."
            )
        case .captureIdentityMismatch:
            differentPendant
        case .captureLocationMismatch:
            cannotReopenSavedCopy
        case .captureCompletionMismatch, .verifiedTargetMismatch:
            verificationFailed
        case let .finalizationFailed(stage, _):
            switch stage {
            case .stoppingTransport:
                String(
                    localized: "Limitlesser could not finish stopping the Pendant connection. The downloaded copy was preserved; try again."
                )
            case .sealingCapture:
                String(
                    localized: "Limitlesser could not finish sealing the local copy. The downloaded copy was preserved; try again."
                )
            }
        case .acknowledgementSafetyViolation:
            String(
                localized: "Import stopped because the non-destructive safety check failed. Nothing was deleted from the Pendant."
            )
        }
    }

    private static func message(for failure: TransportFailure) -> String {
        switch failure {
        case .authorizationDenied:
            String(
                localized: "Bluetooth access is off for Limitlesser. Allow it in Settings, then try again."
            )
        case .bluetoothUnsupported:
            String(localized: "Bluetooth is not available on this iPhone.")
        case .missingService, .missingTXCharacteristic, .missingRXCharacteristic:
            String(localized: "The connected Pendant does not expose the expected recording service.")
        case .writeTimedOut, .connectionCancellationTimedOut, .unrecoverableDisconnect, .fatal:
            connectionLost
        }
    }

    private static func message(for reason: FlashDrainStopReason) -> String {
        switch reason {
        case .invalidStorageRange, .pageSessionMismatch, .pageOutsideStorageRange:
            unsafeStorage
        case .journalFailure, .persistenceFailure, .capturePreparationFailure,
             .invalidPersistenceReceipt:
            String(
                localized: "Copying stopped to protect the downloaded data. The partial copy was preserved; try again."
            )
        case .parseFailure, .invalidNotification, .missingNotificationPayload,
             .unexpectedNotificationCharacteristic:
            String(
                localized: "The Pendant sent recording data that Limitlesser could not safely read. The copy was preserved for recovery."
            )
        case .acknowledgementRequiresResponse, .acknowledgementCommitFailure:
            String(
                localized: "Import stopped because the non-destructive safety check failed. Nothing was deleted from the Pendant."
            )
        case .statusTimeout, .pageStall, .commandFailure:
            connectionLost
        case .requested, .caughtUp:
            String(localized: "The Pendant copy stopped before it could be verified. Try again.")
        }
    }

    private static let connectionLost =
        String(localized: "The Pendant connection was lost. Bring it close to this iPhone and try again.")
    private static let differentPendant =
        String(localized: "A different Pendant connected. Move the saved Pendant closer and try again.")
    private static let unsafeStorage =
        String(localized: "The Pendant reported an unsafe storage range, so nothing was imported.")
    private static let verificationFailed =
        String(
            localized: "The downloaded copy did not pass verification. It was preserved, but no audio was imported."
        )
    private static let cannotReopenSavedCopy =
        String(
            localized: "Limitlesser could not safely reopen the saved copy. Make a fresh copy; the earlier bundle will be preserved."
        )
}

enum PendantImportState: Equatable, Sendable {
    case idle
    case connecting
    case checking
    case downloading(completed: Int, total: Int)
    case restoring
    case verifying
    case submitting(completed: Int, total: Int, imported: Int, alreadyImported: Int)
    case completed(
        imported: Int,
        alreadyImported: Int,
        opaqueDiagnostics: OpaqueDiagnosticsSummary
    )
    case failed(message: String, canResume: Bool, canStartFresh: Bool)
}

@MainActor
protocol PendantRecordingRegistering: AnyObject {
    func registerPendantRecording(
        _ recording: EncodedPendantRecording
    ) async throws -> PendantRecordingRegistrationResult
}

extension SyncEngine: PendantRecordingRegistering {}

@Observable @MainActor
final class PendantImportCoordinator {
    private(set) var state: PendantImportState = .idle
    private(set) var hasResumableImport = false
    private(set) var lastCompletedCaptureBundleURL: URL?
    private(set) var lastCompletedCaptureID: UUID?
    let sessionStartedAt = Date()
    let isAvailable: Bool
    let unavailableReason: String?

    var isBusy: Bool {
        switch state {
        case .connecting, .checking, .downloading, .restoring, .verifying, .submitting:
            true
        case .idle, .completed, .failed:
            false
        }
    }

    private let session: (any PendantCaptureSessionProtocol)?
    private let registrar: any PendantRecordingRegistering
    private let preferences: PendantPreferences
    private let receiptStore: PendantImportReceiptStore?
    private let highlightBackfillTrigger: @MainActor () async -> Void
    private let automaticCleanupTrigger: @MainActor () -> Void
    private var activeTask: Task<Void, Never>?
    private var activeToken: UUID?
    private var preparationToken: UUID?

    init(
        session: (any PendantCaptureSessionProtocol)?,
        registrar: any PendantRecordingRegistering,
        preferences: PendantPreferences,
        receiptStore: PendantImportReceiptStore? = nil,
        highlightBackfillTrigger: @escaping @MainActor () async -> Void = {},
        automaticCleanupTrigger: @escaping @MainActor () -> Void = {},
        isAvailable: Bool = true,
        unavailableReason: String? = nil
    ) {
        self.session = session
        self.registrar = registrar
        self.preferences = preferences
        self.receiptStore = receiptStore
        self.highlightBackfillTrigger = highlightBackfillTrigger
        self.automaticCleanupTrigger = automaticCleanupTrigger
        self.isAvailable = isAvailable
        self.unavailableReason = unavailableReason
    }

    func prepareForLaunch() async {
        guard isAvailable, let session, activeTask == nil else { return }
        let token = UUID()
        preparationToken = token
        do {
            let hasSidecarResume = try await session.prepareForLaunch()
            let hasReceiptResume = if hasSidecarResume {
                false
            } else {
                try receiptStore?.latestRecoveryCandidate() != nil
            }
            guard preparationToken == token, activeTask == nil else { return }
            preparationToken = nil
            hasResumableImport = hasSidecarResume || hasReceiptResume
        } catch {
            guard preparationToken == token, activeTask == nil else { return }
            preparationToken = nil
            hasResumableImport = false
            state = .failed(
                message: PendantImportErrorPresentation.message(for: error),
                canResume: false,
                canStartFresh: true
            )
        }
    }

    func importRecordings() async {
        await beginOperation(startFresh: false)
    }

    func cancel() {
        guard activeTask != nil else { return }
        session?.cancel()
        activeTask?.cancel()
    }

    func startFreshCopy() async {
        await beginOperation(startFresh: true)
    }

    private func beginOperation(startFresh: Bool) async {
        guard isAvailable, let session, activeTask == nil else { return }
        preparationToken = nil
        lastCompletedCaptureBundleURL = nil
        lastCompletedCaptureID = nil
        state = .connecting
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await runOperation(session: session, startFresh: startFresh)
        }
        activeToken = token
        activeTask = task
        await task.value
        if activeToken == token {
            activeTask = nil
            activeToken = nil
        }
    }

    private func runOperation(
        session: any PendantCaptureSessionProtocol,
        startFresh: Bool
    ) async {
        do {
            if startFresh {
                try await session.startFreshCopy()
                hasResumableImport = false
            } else if let candidate = try receiptStore?.latestRecoveryCandidate() {
                try await session.stageRecovery(candidate)
                hasResumableImport = true
            }
            try Task.checkCancellation()
            let batch = try await session.importAll { [weak self] progress in
                self?.accept(progress)
            }
            try Task.checkCancellation()

            // A verified batch is the first trustworthy point at which a discovered
            // peripheral can become the saved expected device for future imports.
            preferences.rememberVerifiedPeripheral(batch.peripheralIdentifier)
            hasResumableImport = true

            var imported = 0
            var alreadyImported = 0
            let total = batch.recordings.count
            state = .submitting(
                completed: 0,
                total: total,
                imported: imported,
                alreadyImported: alreadyImported
            )
            for (offset, recording) in batch.recordings.enumerated() {
                try Task.checkCancellation()
                switch try await registrar.registerPendantRecording(recording) {
                case .registered:
                    imported += 1
                case .alreadyRegistered:
                    alreadyImported += 1
                }
                try receiptStore?.upsert(batch: batch)
                state = .submitting(
                    completed: offset + 1,
                    total: total,
                    imported: imported,
                    alreadyImported: alreadyImported
                )
            }
            try Task.checkCancellation()
            // Also records clean batches with no extracted recordings. Persisting
            // before the sidecar clear keeps import evidence crash-safe.
            try receiptStore?.upsert(batch: batch, submissionComplete: true)
            await highlightBackfillTrigger()
            try await session.finishSubmission()
            await highlightBackfillTrigger()
            automaticCleanupTrigger()
            hasResumableImport = false
            lastCompletedCaptureBundleURL = batch.bundleURL
            lastCompletedCaptureID = batch.captureID
            preferences.recordSuccessfulImport(
                imported: imported,
                alreadyImported: alreadyImported,
                peripheralIdentifier: batch.peripheralIdentifier,
                storageState: batch.storageState,
                resolvedPageRange: batch.resolvedPageRange
            )
            state = .completed(
                imported: imported,
                alreadyImported: alreadyImported,
                opaqueDiagnostics: batch.opaqueDiagnostics
            )
        } catch {
            await session.recordTechnicalFailure(PendantImportTechnicalFailure(error: error))
            let resumable = await (try? session.prepareForLaunch()) ?? hasResumableImport
            hasResumableImport = resumable
            let message = if error is CancellationError {
                String(localized: "Import paused. Your downloaded copy is safe and can be resumed.")
            } else {
                PendantImportErrorPresentation.message(for: error)
            }
            state = .failed(
                message: message,
                canResume: resumable,
                canStartFresh: true
            )
        }
    }

    private func accept(_ progress: PendantCaptureSessionProgress) {
        switch progress {
        case .connecting:
            state = .connecting
        case .checking:
            state = .checking
        case let .downloading(completed, total):
            state = .downloading(completed: completed, total: total)
        case .restoring:
            state = .restoring
        case .verifying:
            state = .verifying
        }
    }
}
