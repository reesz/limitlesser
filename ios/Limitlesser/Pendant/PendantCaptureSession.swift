import Foundation
import PendantBLE
import PendantCapture
import PendantProtocol

enum PendantCaptureStoreError: Error, Equatable {
    case alreadyActive
    case noActiveCapture
    case missingSidecar
    case captureManifestUnavailable
    case captureIdentityMismatch
    case cleanCaptureRequiresLocalResume
}

actor PendantCaptureStore: NonDestructivePendantCaptureStore {
    private let rootDirectory: URL
    private let metadata: CaptureMetadata
    private let sidecarStore: any PendantActiveImportStoring
    private var writer: CaptureBundleWriter?
    private var activeImport: PendantActiveImport?

    init(
        rootDirectory: URL,
        metadata: CaptureMetadata,
        sidecarStore: (any PendantActiveImportStoring)? = nil
    ) {
        self.rootDirectory = rootDirectory.standardizedFileURL
        self.metadata = metadata
        self.sidecarStore = sidecarStore
            ?? PendantActiveImportSidecarStore(rootDirectory: rootDirectory)
    }

    func activate() async throws -> PendantCaptureActivation {
        guard writer == nil else { throw PendantCaptureStoreError.alreadyActive }
        try FileManager.default.createDirectory(
            at: rootDirectory,
            withIntermediateDirectories: true
        )

        let active: PendantActiveImport
        let activatedWriter: CaptureBundleWriter
        if let saved = try await sidecarStore.load() {
            let bundleURL = try await sidecarStore.bundleURL(for: saved)
            let report = BundleVerifier().verify(bundleURL)
            guard let manifest = report.manifest else {
                throw PendantCaptureStoreError.captureManifestUnavailable
            }
            guard manifest.captureID == saved.captureID else {
                throw PendantCaptureStoreError.captureIdentityMismatch
            }
            guard manifest.completionState != .clean else {
                throw PendantCaptureStoreError.cleanCaptureRequiresLocalResume
            }
            activatedWriter = try CaptureBundleWriter(reopening: bundleURL)
            active = saved
        } else {
            activatedWriter = try CaptureBundleWriter(
                parentDirectory: rootDirectory,
                metadata: metadata
            )
            let identity = await activatedWriter.identity()
            active = PendantActiveImport(
                bundleName: activatedWriter.bundleURL.lastPathComponent,
                captureID: identity.captureID,
                peripheralIdentifier: metadata.peripheralIdentifier
            )
            do {
                try await sidecarStore.save(active)
            } catch {
                _ = try? await activatedWriter.close(.interrupted)
                throw error
            }
        }

        writer = activatedWriter
        activeImport = active
        let identity = await activatedWriter.identity()
        guard identity.captureID == active.captureID else {
            writer = nil
            activeImport = nil
            _ = try? await activatedWriter.close(.interrupted)
            throw PendantCaptureStoreError.captureIdentityMismatch
        }
        return try await PendantCaptureActivation(
            bundleURL: activatedWriter.bundleURL,
            captureID: identity.captureID,
            nextJournalSequence: activatedWriter.nextJournalSequence(),
            boundPeripheralIdentifier: activatedWriter.boundPeripheralIdentifier()
        )
    }

    func journal(_ event: BLEJournalEvent) async throws {
        guard let writer else { throw PendantCaptureStoreError.noActiveCapture }
        try await writer.appendBLE(event)
        guard let peripheralIdentifier = event.peripheralIdentifier else { return }
        var active = try requireActiveImport()
        guard active.peripheralIdentifier != peripheralIdentifier else { return }
        active.peripheralIdentifier = peripheralIdentifier
        try await sidecarStore.save(active)
        activeImport = active
    }

    func prepareFlashDrain(storageState: StorageState) async throws {
        guard let writer else { throw PendantCaptureStoreError.noActiveCapture }
        var active = try requireActiveImport()
        active.storageState = storageState
        try await sidecarStore.save(active)
        activeImport = active
        try await writer.prepareFlashDrain(storageState: storageState)
    }

    func persist(page: FlashPage) async throws -> PageCommit {
        guard let writer else { throw PendantCaptureStoreError.noActiveCapture }
        return try await writer.persistFlashPage(page)
    }

    func close(_ state: CaptureCompletionState) async throws -> PendantClosedCapture {
        guard let writer else { throw PendantCaptureStoreError.noActiveCapture }
        var active = try requireActiveImport()
        let manifest: CaptureManifest
        do {
            manifest = try await writer.close(state)
        } catch {
            throw error
        }
        self.writer = nil
        activeImport = nil

        guard manifest.captureID == active.captureID else {
            throw PendantCaptureStoreError.captureIdentityMismatch
        }
        if let identifier = manifest.metadata.peripheralIdentifier {
            active.peripheralIdentifier = identifier
        }
        try await sidecarStore.save(active)
        return PendantClosedCapture(
            bundleURL: writer.bundleURL,
            captureID: manifest.captureID,
            completionState: manifest.completionState
        )
    }

    private func requireActiveImport() throws -> PendantActiveImport {
        guard let activeImport else { throw PendantCaptureStoreError.missingSidecar }
        return activeImport
    }
}

enum PendantCaptureSessionProgress: Equatable, Sendable {
    case connecting
    case checking
    case downloading(completed: Int, total: Int)
    case restoring
    case verifying
}

struct PendantEncodedImportBatch: Sendable {
    let bundleURL: URL
    let peripheralIdentifier: UUID
    let opaqueDiagnostics: OpaqueDiagnosticsSummary
    let recordings: [EncodedPendantRecording]
    let captureID: UUID
    let storageState: StorageState
    let resolvedPageRange: StoragePageRange
    let completionState: CaptureCompletionState
}

@MainActor
protocol PendantCaptureSessionProtocol: AnyObject {
    func prepareForLaunch() async throws -> Bool
    func importAll(
        progress: @escaping @MainActor @Sendable (PendantCaptureSessionProgress) -> Void
    ) async throws -> PendantEncodedImportBatch
    func cancel()
    func finishSubmission() async throws
    func startFreshCopy() async throws
    func stageRecovery(_ candidate: PendantImportRecoveryCandidate) async throws
    func recordTechnicalFailure(_ failure: PendantImportTechnicalFailure) async
}

extension PendantCaptureSessionProtocol {
    func stageRecovery(_: PendantImportRecoveryCandidate) async throws {}
    func recordTechnicalFailure(_: PendantImportTechnicalFailure) async {}
}

@MainActor
protocol PendantNonDestructiveImporting: AnyObject {
    var progressHandler:
        (@MainActor @Sendable (NonDestructivePendantImportProgress) -> Void)? { get set }
    var deviceSnapshotHandler:
        (@MainActor @Sendable (PendantCentralSnapshot) -> Void)? { get set }
    func importAll() async throws -> NonDestructivePendantImportBatch
    func cancel()
}

extension NonDestructivePendantImporter: PendantNonDestructiveImporting {}

extension PendantNonDestructiveImporting {
    var deviceSnapshotHandler:
        (@MainActor @Sendable (PendantCentralSnapshot) -> Void)? {
        get { nil }
        set { _ = newValue }
    }
}

enum PendantCaptureSessionError: Error, LocalizedError {
    case localCaptureIdentityMismatch
    case localCaptureIsNotClean
    case missingStorageState
    case localCaptureTargetMismatch

    var errorDescription: String? {
        switch self {
        case .localCaptureIdentityMismatch:
            String(localized: "The saved Pendant copy belongs to a different capture or device.")
        case .localCaptureIsNotClean:
            String(localized: "The saved Pendant copy did not finish cleanly.")
        case .missingStorageState:
            String(localized: "The saved Pendant copy is missing its storage status.")
        case .localCaptureTargetMismatch:
            String(localized: "The saved Pendant copy does not match the pages reported by the device.")
        }
    }
}

protocol PendantLocalCaptureProcessing: Sendable {
    func encode(
        _ recordings: [VerifiedPendantRecording]
    ) async throws -> [EncodedPendantRecording]
    func recoverAvailableCapture(
        at bundleURL: URL,
        active: PendantActiveImport,
        expectedPeripheralIdentifier: UUID?,
        cancellationCheck: @escaping @Sendable () async throws -> Void
    ) async throws -> PendantEncodedImportBatch?
}

/// Bundle verification and recording extraction are synchronous library stages.
/// Cancellation is cooperative and can be observed between those stages, not
/// while a stage itself is executing.
private actor PendantLocalCaptureWorker: PendantLocalCaptureProcessing {
    private struct ValidatedCaptureTarget {
        let peripheralIdentifier: UUID
        let storageState: StorageState
        let range: StoragePageRange
    }

    private let encoder = PendantRecordingAudioEncoder()

    func encode(
        _ recordings: [VerifiedPendantRecording]
    ) async throws -> [EncodedPendantRecording] {
        var encoded: [EncodedPendantRecording] = []
        encoded.reserveCapacity(recordings.count)
        for recording in recordings {
            try Task.checkCancellation()
            try encoded.append(encoder.encode(recording))
            try Task.checkCancellation()
        }
        return encoded
    }

    func completionState(at bundleURL: URL) async throws -> CaptureCompletionState {
        try Task.checkCancellation()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(
            CaptureManifest.self,
            from: Data(contentsOf: bundleURL.appendingPathComponent("manifest.json"))
        )
        try Task.checkCancellation()
        return manifest.completionState
    }

    func recoverAvailableCapture(
        at bundleURL: URL,
        active: PendantActiveImport,
        expectedPeripheralIdentifier: UUID?,
        cancellationCheck: @escaping @Sendable () async throws -> Void
    ) async throws -> PendantEncodedImportBatch? {
        try Task.checkCancellation()
        switch try await completionState(at: bundleURL) {
        case .clean:
            return try await recoverCleanCapture(
                at: bundleURL,
                active: active,
                expectedPeripheralIdentifier: expectedPeripheralIdentifier,
                cancellationCheck: cancellationCheck
            )
        case .interrupted:
            let capture = try BundleVerifier().verifiedFlashCapture(bundleURL)
            try Task.checkCancellation()
            let validation = try validate(
                capture,
                active: active,
                expectedPeripheralIdentifier: expectedPeripheralIdentifier
            )
            guard capture.pages.count == validation.range.count else {
                return nil
            }
            let sourceKeys = try RecordingSessionExtractor().extract(capture).map(\.sourceKey)
            try await cancellationCheck()
            try Task.checkCancellation()
            let writer = try CaptureBundleWriter(reopeningVerifiedCheckpoint: bundleURL)
            guard await writer.recoveryWarnings.isEmpty else {
                _ = try? await writer.close(.interrupted)
                throw PendantCaptureSessionError.localCaptureIsNotClean
            }
            let promotedManifest = try await writer.close(.clean)
            guard promotedManifest.captureID == active.captureID,
                  promotedManifest.completionState == .clean,
                  promotedManifest.warnings.isEmpty else {
                throw PendantCaptureSessionError.localCaptureTargetMismatch
            }
            let authorization: VerifiedPendantCleanupAuthorization? = if sourceKeys.isEmpty {
                nil
            } else {
                try BundleVerifier().verifiedPendantCleanupAuthorization(
                    bundleURL,
                    originalStorageState: validation.storageState,
                    expectedOrderedSourceKeys: sourceKeys
                )
            }
            if let authorization {
                guard authorization.captureID == active.captureID,
                      authorization.peripheralIdentifier == validation.peripheralIdentifier,
                      authorization.originalStorageState == validation.storageState,
                      authorization.resolvedPageRange == validation.range,
                      authorization.orderedSourceKeys == sourceKeys else {
                    throw PendantCaptureSessionError.localCaptureTargetMismatch
                }
            }
            try Task.checkCancellation()
            let batch = try await recoverCleanCapture(
                at: bundleURL,
                active: active,
                expectedPeripheralIdentifier: expectedPeripheralIdentifier,
                cancellationCheck: cancellationCheck
            )
            guard batch.recordings.map(\.sourceKey) == (authorization?.orderedSourceKeys ?? []) else {
                throw PendantCaptureSessionError.localCaptureTargetMismatch
            }
            return batch
        case .open, .recovered:
            throw PendantCaptureSessionError.localCaptureIsNotClean
        }
    }

    private func recoverCleanCapture(
        at bundleURL: URL,
        active: PendantActiveImport,
        expectedPeripheralIdentifier: UUID?,
        cancellationCheck: @escaping @Sendable () async throws -> Void
    ) async throws -> PendantEncodedImportBatch {
        try Task.checkCancellation()
        let capture = try BundleVerifier().verifiedFlashCapture(bundleURL)
        try Task.checkCancellation()
        let validation = try validate(
            capture,
            active: active,
            expectedPeripheralIdentifier: expectedPeripheralIdentifier
        )
        guard capture.manifest.completionState == .clean else {
            throw PendantCaptureSessionError.localCaptureIsNotClean
        }
        guard capture.pages.count == validation.range.count else {
            throw PendantCaptureSessionError.localCaptureTargetMismatch
        }

        try await cancellationCheck()
        try Task.checkCancellation()
        let recordings = try RecordingSessionExtractor().extract(capture)
        try Task.checkCancellation()
        return try await PendantEncodedImportBatch(
            bundleURL: bundleURL,
            peripheralIdentifier: validation.peripheralIdentifier,
            opaqueDiagnostics: capture.opaqueDiagnostics,
            recordings: encode(recordings),
            captureID: capture.manifest.captureID,
            storageState: validation.storageState,
            resolvedPageRange: validation.range,
            completionState: capture.manifest.completionState
        )
    }

    private func validate(
        _ capture: VerifiedFlashCapture,
        active: PendantActiveImport,
        expectedPeripheralIdentifier: UUID?
    ) throws -> ValidatedCaptureTarget {
        let manifest = capture.manifest
        guard manifest.captureID == active.captureID,
              let peripheralIdentifier = manifest.metadata.peripheralIdentifier,
              active.peripheralIdentifier == nil
              || active.peripheralIdentifier == peripheralIdentifier,
              expectedPeripheralIdentifier == nil
              || expectedPeripheralIdentifier == peripheralIdentifier else {
            throw PendantCaptureSessionError.localCaptureIdentityMismatch
        }
        guard manifest.completionState != .open,
              manifest.closedAt != nil,
              manifest.warnings.isEmpty else {
            throw PendantCaptureSessionError.localCaptureIsNotClean
        }
        guard let storageState = active.storageState else {
            throw PendantCaptureSessionError.missingStorageState
        }
        let range = try StoragePageRange(resolving: storageState)
        guard manifest.metadata.expectedOldestPage == range.firstPage,
              manifest.metadata.expectedStorageSession == storageState.currentStorageSession,
              capture.pages.count <= range.count else {
            throw PendantCaptureSessionError.localCaptureTargetMismatch
        }
        for (offset, page) in capture.pages.enumerated() {
            let expected = range.firstPage.addingReportingOverflow(offset)
            guard let pageSession = page.key.session,
                  pageSession >= 0,
                  pageSession <= storageState.currentStorageSession,
                  !expected.overflow,
                  page.key.index == expected.partialValue,
                  range.contains(page.key.index) else {
                throw PendantCaptureSessionError.localCaptureTargetMismatch
            }
        }
        return ValidatedCaptureTarget(
            peripheralIdentifier: peripheralIdentifier,
            storageState: storageState,
            range: range
        )
    }
}

@MainActor
final class PendantCaptureSession: PendantCaptureSessionProtocol {
    typealias ImporterFactory = @MainActor (
        _ captureStore: any NonDestructivePendantCaptureStore,
        _ knownPeripheralIdentifier: UUID?
    ) -> any PendantNonDestructiveImporting

    private let preferences: PendantPreferences
    private let sidecarStore: any PendantActiveImportStoring
    private let failureHistoryStore: any PendantImportFailureHistoryStoring
    private let captureStore: PendantCaptureStore
    private let importerFactory: ImporterFactory
    private let localProcessor: any PendantLocalCaptureProcessing
    private let operationGate: PendantBLEOperationGate
    private let deviceSnapshotHandler:
        (@MainActor @Sendable (PendantCentralSnapshot) -> Void)?
    private var activeImporter: (any PendantNonDestructiveImporting)?
    private var operationIsActive = false
    private var operationCancellationRequested = false

    init(
        rootDirectory: URL = PendantCaptureSession.defaultRootDirectory(),
        preferences: PendantPreferences,
        sidecarStore providedSidecarStore: (any PendantActiveImportStoring)? = nil,
        failureHistoryStore providedFailureHistoryStore:
        (any PendantImportFailureHistoryStoring)? = nil,
        localProcessor: (any PendantLocalCaptureProcessing)? = nil,
        operationGate: PendantBLEOperationGate = PendantBLEOperationGate(),
        deviceSnapshotHandler:
        (@MainActor @Sendable (PendantCentralSnapshot) -> Void)? = nil,
        importerFactory: ImporterFactory? = nil
    ) {
        self.preferences = preferences
        let sidecarStore = providedSidecarStore
            ?? PendantActiveImportSidecarStore(rootDirectory: rootDirectory)
        self.sidecarStore = sidecarStore
        failureHistoryStore = providedFailureHistoryStore
            ?? PendantImportFailureHistoryStore(rootDirectory: rootDirectory)
        self.operationGate = operationGate
        self.deviceSnapshotHandler = deviceSnapshotHandler
        captureStore = PendantCaptureStore(
            rootDirectory: rootDirectory,
            metadata: Self.captureMetadata(
                knownPeripheralIdentifier: preferences.knownPeripheralIdentifier
            ),
            sidecarStore: sidecarStore
        )
        self.localProcessor = localProcessor ?? PendantLocalCaptureWorker()
        self.importerFactory = importerFactory ?? { store, identifier in
            NonDestructivePendantImporter(
                captureStore: store,
                knownPeripheralIdentifier: identifier
            )
        }
    }

    func prepareForLaunch() async throws -> Bool {
        try await sidecarStore.load() != nil
    }

    func importAll(
        progress: @escaping @MainActor @Sendable (PendantCaptureSessionProgress) -> Void
    ) async throws -> PendantEncodedImportBatch {
        try acquireOperation()
        let gateToken: UUID
        do {
            gateToken = try operationGate.acquire()
        } catch {
            releaseOperation()
            throw error
        }
        defer {
            operationGate.release(gateToken)
            releaseOperation()
        }
        try checkOperationCancellation()

        let active = try await sidecarStore.load()
        try checkOperationCancellation()
        let expectedPeripheralIdentifier = try expectedPeripheralIdentifier(for: active)
        if let active {
            let bundleURL = try await sidecarStore.bundleURL(for: active)
            try checkOperationCancellation()
            try checkOperationCancellation()
            progress(.verifying)
            if let batch = try await localProcessor.recoverAvailableCapture(
                at: bundleURL,
                active: active,
                expectedPeripheralIdentifier: expectedPeripheralIdentifier,
                cancellationCheck: { [weak self] in
                    try await MainActor.run {
                        guard let self else { throw CancellationError() }
                        try self.checkOperationCancellation()
                    }
                }
            ) {
                try checkOperationCancellation()
                return batch
            }
            try checkOperationCancellation()
        }

        let importer = importerFactory(
            captureStore,
            expectedPeripheralIdentifier
        )
        activeImporter = importer
        importer.progressHandler = { value in
            progress(Self.map(value))
        }
        importer.deviceSnapshotHandler = deviceSnapshotHandler
        defer {
            importer.progressHandler = nil
            importer.deviceSnapshotHandler = nil
            activeImporter = nil
        }

        let packageBatch: NonDestructivePendantImportBatch
        do {
            packageBatch = try await withTaskCancellationHandler(
                operation: { try await importer.importAll() },
                onCancel: {
                    Task { @MainActor [weak self] in
                        self?.cancel()
                    }
                }
            )
        } catch let error as NonDestructivePendantImportError {
            guard case .finalizationFailed = error else { throw error }
            let failure = PendantImportTechnicalFailure(error: error)
            await recordTechnicalFailure(failure)
            guard let active = try await sidecarStore.load() else { throw error }
            let bundleURL = try await sidecarStore.bundleURL(for: active)
            progress(.verifying)
            guard let recovered = try await localProcessor.recoverAvailableCapture(
                at: bundleURL,
                active: active,
                expectedPeripheralIdentifier: expectedPeripheralIdentifier,
                cancellationCheck: { [weak self] in
                    try await MainActor.run {
                        guard let self else { throw CancellationError() }
                        try self.checkOperationCancellation()
                    }
                }
            ) else {
                throw error
            }
            try checkOperationCancellation()
            return recovered
        }
        try checkOperationCancellation()
        let recordings = try await localProcessor.encode(packageBatch.recordings)
        try checkOperationCancellation()
        return PendantEncodedImportBatch(
            bundleURL: packageBatch.bundleURL,
            peripheralIdentifier: packageBatch.peripheralIdentifier,
            opaqueDiagnostics: packageBatch.opaqueDiagnostics,
            recordings: recordings,
            captureID: packageBatch.captureID,
            storageState: packageBatch.storageState,
            resolvedPageRange: packageBatch.resolvedPageRange,
            completionState: .clean
        )
    }

    func cancel() {
        guard operationIsActive else { return }
        operationCancellationRequested = true
        activeImporter?.cancel()
    }

    func finishSubmission() async throws {
        try acquireOperation()
        defer { releaseOperation() }
        try await clearSidecarAfterArchivingFailure()
    }

    func startFreshCopy() async throws {
        try acquireOperation()
        defer { releaseOperation() }
        try await clearSidecarAfterArchivingFailure()
    }

    func stageRecovery(_ candidate: PendantImportRecoveryCandidate) async throws {
        try acquireOperation()
        defer { releaseOperation() }
        guard try await sidecarStore.load() == nil else { return }
        let receipt = candidate.receipt
        let active = PendantActiveImport(
            bundleName: candidate.bundleURL.lastPathComponent,
            captureID: receipt.captureID,
            peripheralIdentifier: receipt.peripheralIdentifier,
            storageState: receipt.storageState
        )
        let expectedPeripheralIdentifier = try expectedPeripheralIdentifier(for: active)
        guard let batch = try await localProcessor.recoverAvailableCapture(
            at: candidate.bundleURL,
            active: active,
            expectedPeripheralIdentifier: expectedPeripheralIdentifier,
            cancellationCheck: { [weak self] in
                try await MainActor.run {
                    guard let self else { throw CancellationError() }
                    try self.checkOperationCancellation()
                }
            }
        ), Self.matches(batch, candidate: candidate) else {
            throw PendantImportReceiptError.evidenceMismatch
        }
        try await sidecarStore.save(active)
    }

    func recordTechnicalFailure(_ failure: PendantImportTechnicalFailure) async {
        guard var active = try? await sidecarStore.load() else { return }
        if let existing = active.lastFailure,
           existing != failure {
            do {
                try await failureHistoryStore.append(PendantImportFailureHistoryEntry(
                    active: active,
                    failure: existing
                ))
            } catch {
                return
            }
        }
        try? await failureHistoryStore.append(PendantImportFailureHistoryEntry(
            active: active,
            failure: failure
        ))
        active.lastFailure = failure
        try? await sidecarStore.save(active)
    }

    static func defaultRootDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PendantCaptures", isDirectory: true)
    }

    private static func map(
        _ progress: NonDestructivePendantImportProgress
    ) -> PendantCaptureSessionProgress {
        switch progress {
        case .connecting:
            .connecting
        case .checkingStorage:
            .checking
        case let .downloading(completed, total):
            .downloading(completed: completed, total: total)
        case .restoringRecordMode:
            .restoring
        case .verifying:
            .verifying
        }
    }

    private static func matches(
        _ batch: PendantEncodedImportBatch,
        candidate: PendantImportRecoveryCandidate
    ) -> Bool {
        let receipt = candidate.receipt
        return batch.bundleURL.resolvingSymlinksInPath().standardizedFileURL
            == candidate.bundleURL.resolvingSymlinksInPath().standardizedFileURL
            && batch.captureID == receipt.captureID
            && batch.peripheralIdentifier == receipt.peripheralIdentifier
            && batch.storageState == receipt.storageState
            && batch.resolvedPageRange.firstPage == receipt.rangeFirstPage
            && batch.resolvedPageRange.lastPage == receipt.rangeLastPage
            && batch.resolvedPageRange.count == receipt.rangeCount
            && (batch.completionState == receipt.completionState
                || (receipt.completionState == .interrupted
                    && batch.completionState == .clean))
            && batch.recordings.map(\.sourceKey) == receipt.orderedSourceKeys
    }

    private func expectedPeripheralIdentifier(
        for active: PendantActiveImport?
    ) throws -> UUID? {
        guard let activeIdentifier = active?.peripheralIdentifier else {
            return preferences.knownPeripheralIdentifier
        }
        if let savedIdentifier = preferences.knownPeripheralIdentifier,
           savedIdentifier != activeIdentifier {
            throw PendantCaptureSessionError.localCaptureIdentityMismatch
        }
        return activeIdentifier
    }

    private func clearSidecarAfterArchivingFailure() async throws {
        if let active = try await sidecarStore.load(),
           let failure = active.lastFailure {
            try await failureHistoryStore.append(PendantImportFailureHistoryEntry(
                active: active,
                failure: failure
            ))
        }
        try await sidecarStore.clear()
    }

    private func checkOperationCancellation() throws {
        try Task.checkCancellation()
        guard !operationCancellationRequested else {
            throw CancellationError()
        }
    }

    private func acquireOperation() throws {
        guard !operationIsActive else {
            throw NonDestructivePendantImportError.alreadyImporting
        }
        operationIsActive = true
        operationCancellationRequested = false
    }

    private func releaseOperation() {
        operationIsActive = false
        operationCancellationRequested = false
    }

    private static func captureMetadata(
        knownPeripheralIdentifier: UUID?
    ) -> CaptureMetadata {
        let info = Bundle.main.infoDictionary
        let marketingVersion = info?["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info?["CFBundleVersion"] as? String ?? "unknown"
        return CaptureMetadata(
            applicationBuild: "\(marketingVersion) (\(build))",
            platformVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            peripheralIdentifier: knownPeripheralIdentifier,
            advertisedName: "Pendant",
            protocolAssumptions: [
                "non-destructive import", // i18n-exempt
                "acknowledgement disabled", // i18n-exempt
            ]
        )
    }
}
