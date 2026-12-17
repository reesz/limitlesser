import Foundation
import PendantCapture
import PendantProtocol

public struct PendantCaptureActivation: Sendable {
    public let bundleURL: URL
    public let captureID: UUID
    public let nextJournalSequence: UInt64
    public let boundPeripheralIdentifier: UUID?

    public init(
        bundleURL: URL,
        captureID: UUID,
        nextJournalSequence: UInt64,
        boundPeripheralIdentifier: UUID? = nil
    ) {
        self.bundleURL = bundleURL
        self.captureID = captureID
        self.nextJournalSequence = nextJournalSequence
        self.boundPeripheralIdentifier = boundPeripheralIdentifier
    }
}

public struct PendantClosedCapture: Sendable {
    public let bundleURL: URL
    public let captureID: UUID
    public let completionState: CaptureCompletionState

    public init(
        bundleURL: URL,
        captureID: UUID,
        completionState: CaptureCompletionState
    ) {
        self.bundleURL = bundleURL
        self.captureID = captureID
        self.completionState = completionState
    }
}

/// The product capture boundary intentionally omits every acknowledgement operation.
public protocol NonDestructivePendantCaptureStore: Sendable {
    func activate() async throws -> PendantCaptureActivation
    func journal(_ event: BLEJournalEvent) async throws
    func prepareFlashDrain(storageState: StorageState) async throws
    func persist(page: FlashPage) async throws -> PageCommit
    func close(_ state: CaptureCompletionState) async throws -> PendantClosedCapture
}

public enum NonDestructivePendantImportProgress: Sendable, Equatable {
    case connecting
    case checkingStorage
    case downloading(completed: Int, total: Int)
    case restoringRecordMode
    case verifying
}

public enum PendantImportFinalizationStage: String, Sendable, Equatable, Codable {
    case stoppingTransport
    case sealingCapture
}

public struct PendantTechnicalError: Sendable, Equatable, Codable {
    public let typeName: String
    public let domain: String
    public let code: Int
    public let localizedMessage: String
    public let reflectedMessage: String

    public init(
        typeName: String,
        domain: String,
        code: Int,
        localizedMessage: String,
        reflectedMessage: String
    ) {
        self.typeName = typeName
        self.domain = domain
        self.code = code
        self.localizedMessage = localizedMessage
        self.reflectedMessage = reflectedMessage
    }
}

public struct NonDestructivePendantImportBatch: Sendable {
    public let bundleURL: URL
    public let captureID: UUID
    public let peripheralIdentifier: UUID
    public let storageState: StorageState
    public let resolvedPageRange: StoragePageRange
    public let recordings: [VerifiedPendantRecording]
    public let opaqueDiagnostics: OpaqueDiagnosticsSummary

    init(
        bundleURL: URL,
        captureID: UUID,
        peripheralIdentifier: UUID,
        storageState: StorageState,
        resolvedPageRange: StoragePageRange,
        recordings: [VerifiedPendantRecording],
        opaqueDiagnostics: OpaqueDiagnosticsSummary = .empty
    ) {
        self.bundleURL = bundleURL
        self.captureID = captureID
        self.peripheralIdentifier = peripheralIdentifier
        self.storageState = storageState
        self.resolvedPageRange = resolvedPageRange
        self.recordings = recordings
        self.opaqueDiagnostics = opaqueDiagnostics
    }
}

public enum NonDestructivePendantImportError: Error, Sendable, Equatable {
    case alreadyImporting
    case transportFailed(TransportFailure)
    case transportEnded
    case unexpectedPeripheralIdentifier(expected: UUID, actual: UUID)
    case drainStopped(FlashDrainStopReason)
    case missingStorageState
    case missingResolvedPageRange
    case recordModeNotRestored
    case captureIdentityMismatch
    case captureLocationMismatch
    case captureCompletionMismatch
    case verifiedTargetMismatch
    case acknowledgementSafetyViolation
    case finalizationFailed(
        stage: PendantImportFinalizationStage,
        error: PendantTechnicalError
    )
}

@MainActor
protocol NonDestructivePendantTransport: AnyObject {
    var snapshot: PendantCentralSnapshot { get }
    var snapshotHandler: (@MainActor @Sendable (PendantCentralSnapshot) -> Void)? { get set }

    func start()
    func beginNonDestructiveFlashDrain() async throws
    func stop() async throws
}

protocol NonDestructivePendantCaptureVerifying: Sendable {
    func verifiedFlashCapture(_ bundleURL: URL) async throws -> VerifiedFlashCapture
}

private struct SystemNonDestructivePendantCaptureVerifier:
    NonDestructivePendantCaptureVerifying
{
    func verifiedFlashCapture(_ bundleURL: URL) async throws -> VerifiedFlashCapture {
        try BundleVerifier().verifiedFlashCapture(bundleURL)
    }
}

protocol NonDestructivePendantRecordingExtracting: Sendable {
    func recordings(in capture: VerifiedFlashCapture) async throws -> [VerifiedPendantRecording]
}

struct SystemNonDestructivePendantRecordingExtractor:
    NonDestructivePendantRecordingExtracting
{
    func recordings(in capture: VerifiedFlashCapture) async throws -> [VerifiedPendantRecording] {
        try RecordingSessionExtractor().extract(capture)
    }
}

actor NonDestructivePendantEventBridge: BLEEventSink {
    private let store: any NonDestructivePendantCaptureStore
    private var acknowledgementWasTouched = false

    init(store: any NonDestructivePendantCaptureStore) {
        self.store = store
    }

    func journal(_ event: BLEJournalEvent) async throws {
        try await store.journal(event)
    }

    func prepareFlashDrain(storageState: StorageState) async throws {
        try await store.prepareFlashDrain(storageState: storageState)
    }

    func persist(page: FlashPage) async throws -> PageCommit {
        try await store.persist(page: page)
    }

    func acknowledgementDecision(
        mode: AcknowledgementMode,
        manualThrough: Int?
    ) async -> AcknowledgementDecision {
        if mode != .disabled || manualThrough != nil {
            acknowledgementWasTouched = true
        }
        return .none(reason: "acknowledgement disabled")
    }

    func markAcknowledgementSent(upToIndex _: Int) async throws {
        acknowledgementWasTouched = true
        throw NonDestructivePendantImportError.acknowledgementSafetyViolation
    }

    func requireAcknowledgementUntouched() throws {
        guard !acknowledgementWasTouched else {
            throw NonDestructivePendantImportError.acknowledgementSafetyViolation
        }
    }
}

@MainActor
private final class LiveNonDestructivePendantTransport: NonDestructivePendantTransport {
    private let central: PendantCentral

    init(
        eventSink: any BLEEventSink,
        knownPeripheralIdentifier: UUID?,
        initialJournalSequence: UInt64
    ) {
        central = PendantCentral(
            eventSink: eventSink,
            knownPeripheralIdentifier: knownPeripheralIdentifier,
            initialJournalSequence: initialJournalSequence
        )
    }

    var snapshot: PendantCentralSnapshot {
        central.snapshot
    }

    var snapshotHandler: (@MainActor @Sendable (PendantCentralSnapshot) -> Void)? {
        get { central.snapshotHandler }
        set { central.snapshotHandler = newValue }
    }

    func start() {
        central.start()
    }

    func beginNonDestructiveFlashDrain() async throws {
        try await central.beginFlashDrain(mode: .disabled)
    }

    func stop() async throws {
        try await central.stop()
    }
}

@MainActor
private final class NonDestructivePendantSnapshotQueue {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<PendantCentralSnapshot?, Never>
    }

    private var buffered: [PendantCentralSnapshot] = []
    private var waiter: Waiter?
    private var isFinished = false

    func yield(_ snapshot: PendantCentralSnapshot) {
        guard !isFinished else { return }
        if let waiter {
            self.waiter = nil
            waiter.continuation.resume(returning: snapshot)
        } else {
            buffered.append(snapshot)
        }
    }

    func next() async -> PendantCentralSnapshot? {
        if Task.isCancelled { return nil }
        if !buffered.isEmpty { return buffered.removeFirst() }
        if isFinished { return nil }
        let id = UUID()
        return await withTaskCancellationHandler(
            operation: {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled || isFinished {
                        continuation.resume(returning: nil)
                    } else {
                        waiter = Waiter(id: id, continuation: continuation)
                    }
                }
            },
            onCancel: {
                Task { @MainActor [weak self] in
                    self?.cancelWaiter(id: id)
                }
            }
        )
    }

    func finish() {
        guard !isFinished else { return }
        isFinished = true
        buffered.removeAll(keepingCapacity: false)
        let pending = waiter
        waiter = nil
        pending?.continuation.resume(returning: nil)
    }

    private func cancelWaiter(id: UUID) {
        guard waiter?.id == id else { return }
        let pending = waiter
        waiter = nil
        pending?.continuation.resume(returning: nil)
    }
}

@MainActor
public final class NonDestructivePendantImporter {
    typealias TransportFactory = @MainActor (
        _ eventSink: any BLEEventSink,
        _ knownPeripheralIdentifier: UUID?,
        _ initialJournalSequence: UInt64
    ) -> any NonDestructivePendantTransport

    public private(set) var progress: NonDestructivePendantImportProgress?
    public var progressHandler:
        (@MainActor @Sendable (NonDestructivePendantImportProgress) -> Void)?
    public var deviceSnapshotHandler:
        (@MainActor @Sendable (PendantCentralSnapshot) -> Void)?

    private let captureStore: any NonDestructivePendantCaptureStore
    private let knownPeripheralIdentifier: UUID?
    private let transportFactory: TransportFactory
    private let verifier: any NonDestructivePendantCaptureVerifying
    private let extractor: any NonDestructivePendantRecordingExtracting
    private var activeTask: Task<NonDestructivePendantImportBatch, Error>?
    private var activeToken: UUID?

    public convenience init(
        captureStore: any NonDestructivePendantCaptureStore,
        knownPeripheralIdentifier: UUID? = nil
    ) {
        self.init(
            captureStore: captureStore,
            knownPeripheralIdentifier: knownPeripheralIdentifier,
            transportFactory: { eventSink, identifier, sequence in
                LiveNonDestructivePendantTransport(
                    eventSink: eventSink,
                    knownPeripheralIdentifier: identifier,
                    initialJournalSequence: sequence
                )
            },
            verifier: SystemNonDestructivePendantCaptureVerifier()
        )
    }

    init(
        captureStore: any NonDestructivePendantCaptureStore,
        knownPeripheralIdentifier: UUID?,
        transportFactory: @escaping TransportFactory,
        verifier: any NonDestructivePendantCaptureVerifying,
        extractor: any NonDestructivePendantRecordingExtracting =
            SystemNonDestructivePendantRecordingExtractor()
    ) {
        self.captureStore = captureStore
        self.knownPeripheralIdentifier = knownPeripheralIdentifier
        self.transportFactory = transportFactory
        self.verifier = verifier
        self.extractor = extractor
    }

    public func importAll() async throws -> NonDestructivePendantImportBatch {
        guard activeTask == nil else {
            throw NonDestructivePendantImportError.alreadyImporting
        }
        progress = nil
        let token = UUID()
        let task = Task { @MainActor [self] in
            try await runImport()
        }
        activeTask = task
        activeToken = token
        defer {
            if activeToken == token {
                activeTask = nil
                activeToken = nil
            }
        }
        return try await withTaskCancellationHandler(
            operation: { try await task.value },
            onCancel: { task.cancel() }
        )
    }

    public func cancel() {
        activeTask?.cancel()
    }

    private func runImport() async throws -> NonDestructivePendantImportBatch {
        let activation: PendantCaptureActivation
        let expectedPeripheralIdentifier: UUID?
        do {
            activation = try await captureStore.activate()
            expectedPeripheralIdentifier = try resolvedPeripheralIdentifier(
                activationBoundIdentifier: activation.boundPeripheralIdentifier
            )
        } catch {
            _ = try? await captureStore.close(.interrupted)
            throw error
        }
        let bridge = NonDestructivePendantEventBridge(store: captureStore)
        let transport = transportFactory(
            bridge,
            expectedPeripheralIdentifier,
            activation.nextJournalSequence
        )
        let snapshots = NonDestructivePendantSnapshotQueue()
        transport.snapshotHandler = { [weak self] snapshot in
            snapshots.yield(snapshot)
            self?.deviceSnapshotHandler?(snapshot)
        }
        let initialSnapshot = transport.snapshot
        snapshots.yield(initialSnapshot)
        deviceSnapshotHandler?(initialSnapshot)
        defer {
            transport.snapshotHandler = nil
            snapshots.finish()
        }

        var didStop = false
        var didSeal = false
        do {
            try Task.checkCancellation()
            report(.connecting)
            transport.start()
            let peripheralIdentifier = try await awaitCommandCapableConnection(using: snapshots)
            if let expectedPeripheralIdentifier,
               expectedPeripheralIdentifier != peripheralIdentifier {
                throw NonDestructivePendantImportError.unexpectedPeripheralIdentifier(
                    expected: expectedPeripheralIdentifier,
                    actual: peripheralIdentifier
                )
            }
            try Task.checkCancellation()

            report(.checkingStorage)
            try await transport.beginNonDestructiveFlashDrain()
            let target = try await awaitDrainCompletion(
                using: snapshots,
                transport: transport,
                peripheralIdentifier: peripheralIdentifier
            )
            try Task.checkCancellation()

            do {
                try await transport.stop()
            } catch {
                throw NonDestructivePendantImportError.finalizationFailed(
                    stage: .stoppingTransport,
                    error: Self.technicalError(from: error)
                )
            }
            didStop = true
            try Task.checkCancellation()
            try await bridge.requireAcknowledgementUntouched()

            let closed: PendantClosedCapture
            do {
                closed = try await captureStore.close(.clean)
            } catch {
                throw NonDestructivePendantImportError.finalizationFailed(
                    stage: .sealingCapture,
                    error: Self.technicalError(from: error)
                )
            }
            didSeal = true
            try validate(closed: closed, against: activation)

            report(.verifying)
            let capture = try await verifier.verifiedFlashCapture(closed.bundleURL)
            try Task.checkCancellation()
            try validate(
                capture: capture,
                activation: activation,
                peripheralIdentifier: peripheralIdentifier,
                storageState: target.storageState,
                pageRange: target.pageRange
            )
            let opaqueDiagnostics = capture.opaqueDiagnostics
            let recordings = try await extractor.recordings(in: capture)
            try Task.checkCancellation()
            return NonDestructivePendantImportBatch(
                bundleURL: closed.bundleURL,
                captureID: closed.captureID,
                peripheralIdentifier: peripheralIdentifier,
                storageState: target.storageState,
                resolvedPageRange: target.pageRange,
                recordings: recordings,
                opaqueDiagnostics: opaqueDiagnostics
            )
        } catch {
            if !didSeal {
                if !didStop {
                    try? await transport.stop()
                }
                _ = try? await captureStore.close(.interrupted)
            }
            throw error
        }
    }

    private static func technicalError(from error: any Error) -> PendantTechnicalError {
        let nsError = error as NSError
        return PendantTechnicalError(
            typeName: String(reflecting: type(of: error)),
            domain: nsError.domain,
            code: nsError.code,
            localizedMessage: error.localizedDescription,
            reflectedMessage: String(reflecting: error)
        )
    }

    private func resolvedPeripheralIdentifier(
        activationBoundIdentifier: UUID?
    ) throws -> UUID? {
        if let knownPeripheralIdentifier,
           let activationBoundIdentifier,
           knownPeripheralIdentifier != activationBoundIdentifier {
            throw NonDestructivePendantImportError.unexpectedPeripheralIdentifier(
                expected: knownPeripheralIdentifier,
                actual: activationBoundIdentifier
            )
        }
        return activationBoundIdentifier ?? knownPeripheralIdentifier
    }

    private func awaitCommandCapableConnection(
        using snapshots: NonDestructivePendantSnapshotQueue
    ) async throws -> UUID {
        while let snapshot = await snapshots.next() {
            try Task.checkCancellation()
            if case .failed(let failure) = snapshot.transportState {
                throw NonDestructivePendantImportError.transportFailed(failure)
            }
            if let peripheralIdentifier = Self.commandCapablePeripheralIdentifier(snapshot) {
                return peripheralIdentifier
            }
        }
        try Task.checkCancellation()
        throw NonDestructivePendantImportError.transportEnded
    }

    private struct DrainTarget {
        let storageState: StorageState
        let pageRange: StoragePageRange
    }

    private func awaitDrainCompletion(
        using snapshots: NonDestructivePendantSnapshotQueue,
        transport: any NonDestructivePendantTransport,
        peripheralIdentifier: UUID
    ) async throws -> DrainTarget {
        var shouldRestartAfterReconnect = false
        while let snapshot = await snapshots.next() {
            try Task.checkCancellation()
            if case .failed(let failure) = snapshot.transportState {
                throw NonDestructivePendantImportError.transportFailed(failure)
            }

            if let drain = snapshot.drain {
                guard drain.acknowledgementMode == .disabled else {
                    throw NonDestructivePendantImportError.acknowledgementSafetyViolation
                }
                switch drain.phase {
                case .idle, .waitingForStatus:
                    report(.checkingStorage)
                case .draining:
                    reportDownloadProgress(drain)
                case .returningToRecord:
                    reportDownloadProgress(drain)
                    report(.restoringRecordMode)
                case .safelyStopped(let reason):
                    guard reason == .caughtUp else {
                        throw NonDestructivePendantImportError.drainStopped(reason)
                    }
                    guard drain.recordModeRestored else {
                        throw NonDestructivePendantImportError.recordModeNotRestored
                    }
                    guard let storageState = drain.storageState else {
                        throw NonDestructivePendantImportError.missingStorageState
                    }
                    guard let pageRange = drain.resolvedPageRange else {
                        throw NonDestructivePendantImportError.missingResolvedPageRange
                    }
                    reportDownloadProgress(drain)
                    report(.restoringRecordMode)
                    return DrainTarget(storageState: storageState, pageRange: pageRange)
                case .disconnected:
                    shouldRestartAfterReconnect = true
                }
            }

            if case .reconnecting = snapshot.transportState {
                shouldRestartAfterReconnect = true
            }
            if shouldRestartAfterReconnect,
               let reconnectedPeripheralIdentifier =
                   Self.commandCapablePeripheralIdentifier(snapshot) {
                guard reconnectedPeripheralIdentifier == peripheralIdentifier else {
                    throw NonDestructivePendantImportError.unexpectedPeripheralIdentifier(
                        expected: peripheralIdentifier,
                        actual: reconnectedPeripheralIdentifier
                    )
                }
                report(.checkingStorage)
                try await transport.beginNonDestructiveFlashDrain()
                shouldRestartAfterReconnect = false
            }
        }
        try Task.checkCancellation()
        throw NonDestructivePendantImportError.transportEnded
    }

    private func reportDownloadProgress(_ drain: FlashDrainSnapshot) {
        guard let range = drain.resolvedPageRange else { return }
        let completed: Int
        if range.isEmpty {
            completed = 0
        } else if let durable = drain.durableContiguousThrough,
                  durable >= range.firstPage {
            completed = min(range.count, durable - range.firstPage + 1)
        } else {
            completed = 0
        }
        report(.downloading(completed: completed, total: range.count))
    }

    private func report(_ value: NonDestructivePendantImportProgress) {
        guard progress != value else { return }
        progress = value
        progressHandler?(value)
    }

    private static func commandCapablePeripheralIdentifier(
        _ snapshot: PendantCentralSnapshot
    ) -> UUID? {
        guard snapshot.canWriteWithResponse || snapshot.canWriteWithoutResponse else {
            return nil
        }
        switch snapshot.transportState {
        case .ready(let identifier), .live(let identifier), .recordingToFlash(let identifier):
            return identifier
        default:
            return nil
        }
    }

    private func validate(
        closed: PendantClosedCapture,
        against activation: PendantCaptureActivation
    ) throws {
        guard closed.captureID == activation.captureID else {
            throw NonDestructivePendantImportError.captureIdentityMismatch
        }
        guard closed.bundleURL.standardizedFileURL == activation.bundleURL.standardizedFileURL else {
            throw NonDestructivePendantImportError.captureLocationMismatch
        }
        guard closed.completionState == .clean else {
            throw NonDestructivePendantImportError.captureCompletionMismatch
        }
    }

    private func validate(
        capture: VerifiedFlashCapture,
        activation: PendantCaptureActivation,
        peripheralIdentifier: UUID,
        storageState: StorageState,
        pageRange: StoragePageRange
    ) throws {
        let manifest = capture.manifest
        guard manifest.captureID == activation.captureID,
              manifest.metadata.peripheralIdentifier == peripheralIdentifier
        else {
            throw NonDestructivePendantImportError.captureIdentityMismatch
        }
        guard manifest.completionState == .clean,
              manifest.closedAt != nil,
              manifest.warnings.isEmpty
        else {
            throw NonDestructivePendantImportError.captureCompletionMismatch
        }
        guard manifest.metadata.expectedOldestPage == pageRange.firstPage,
              manifest.metadata.expectedStorageSession == storageState.currentStorageSession,
              capture.pages.count == pageRange.count
        else {
            throw NonDestructivePendantImportError.verifiedTargetMismatch
        }

        for (offset, page) in capture.pages.enumerated() {
            let expected = pageRange.firstPage.addingReportingOverflow(offset)
            guard let pageSession = page.key.session,
                  pageSession >= 0,
                  pageSession <= storageState.currentStorageSession,
                  !expected.overflow,
                  page.key.index == expected.partialValue,
                  pageRange.contains(page.key.index)
            else {
                throw NonDestructivePendantImportError.verifiedTargetMismatch
            }
        }
    }
}
