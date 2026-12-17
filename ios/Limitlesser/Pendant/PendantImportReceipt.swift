import Foundation
import PendantCapture
import PendantProtocol
import SwiftData

enum PendantCleanupDisposition: String, CaseIterable, Codable, Sendable {
    case retained
    case eligible
    case sending
    case awaitingConfirmation
    case cleaned
    case failed
    case outcomeUncertain
}

enum PendantGroupingReconciliationState: String, Codable, Sendable {
    case registering
    case awaitingAcceptance
    case retiringSuperseded
    case completed
    case failed
}

enum PendantImportReceiptError: Error, Equatable, LocalizedError {
    case deletedRecordingIntent
    case invalidBundleLocation
    case evidenceMismatch
    case missingReceipt

    var errorDescription: String? {
        switch self {
        case .deletedRecordingIntent:
            String(
                localized: "Grouping repair is unavailable because this import contains a recording you deleted."
            )
        case .invalidBundleLocation:
            String(localized: "The retained Pendant capture is outside Application Support.")
        case .evidenceMismatch:
            String(localized: "The retained Pendant capture does not match its existing import receipt.")
        case .missingReceipt:
            String(localized: "The Pendant import receipt is missing.")
        }
    }
}

struct PendantImportReceiptSnapshot: Equatable, Sendable {
    let captureID: UUID
    let bundleRelativePath: String
    let peripheralIdentifier: UUID
    let storageState: StorageState
    let rangeFirstPage: Int
    let rangeLastPage: Int?
    let rangeCount: Int
    let completionState: CaptureCompletionState
    let orderedSourceKeys: [String]
    let deletedSourceKeys: [String]
    let reconciliationVersion: Int?
    let reconciliationState: PendantGroupingReconciliationState?
    let correctedSourceKeys: [String]
    let supersededSourceKeys: [String]
    let reconciliationFailureMessage: String?
    let correctedRecordedAtMilliseconds: [Int64]
    let correctedDurationMilliseconds: [Int64]
    let cleanupDisposition: PendantCleanupDisposition
    let backendAccepted: Bool
    let cleanupFailureStage: String?
    let cleanupFailureMessage: String?
    let cleanupFailureAt: Date?
    let cleanupAttemptID: UUID?
    let cleanupJournalRelativePath: String?
    let lastObservedStorageState: StorageState?
    let cleanupCompletedAt: Date?
    let diagnosticPageCount: Int
    let diagnosticRecordCount: Int
    let recordingRecordedAtMilliseconds: [Int64]
    let recordingDurationMilliseconds: [Int64]
    let submissionCompletedAt: Date?
    let createdAt: Date
    let updatedAt: Date
}

struct PendantImportRecoveryCandidate: Equatable, Sendable {
    let receipt: PendantImportReceiptSnapshot
    let bundleURL: URL
}

enum PendantHistoryActiveCaptureEvidence: Equatable, Sendable {
    case none
    case capture(UUID)
    case unreadable
}

struct PendantHistoryEvidenceValues: Equatable, Sendable {
    let diagnosticPageCount: Int
    let diagnosticRecordCount: Int
    let recordingRecordedAtMilliseconds: [Int64]
    let recordingDurationMilliseconds: [Int64]
}

private struct PendantHistoryBackfillCandidate: Sendable {
    let captureID: UUID
    let bundleRelativePath: String
    let orderedSourceKeys: [String]
}

private struct PendantHistoryBackfillEvidence: Sendable {
    let captureID: UUID
    let orderedSourceKeys: [String]
    let values: PendantHistoryEvidenceValues
    let verifiedCompletionState: CaptureCompletionState
    let activeCapture: PendantHistoryActiveCaptureEvidence
}

private enum PendantHistoryEvidenceBackfill {
    static func load(
        candidates: [PendantHistoryBackfillCandidate],
        applicationSupportDirectory: URL,
        activeCapture: PendantHistoryActiveCaptureEvidence
    ) -> [PendantHistoryBackfillEvidence] {
        candidates.compactMap { candidate in
            guard let bundleURL = validatedBundleURL(
                for: candidate.bundleRelativePath,
                applicationSupportDirectory: applicationSupportDirectory
            ), let capture = try? BundleVerifier().verifiedFlashCapture(bundleURL),
            capture.manifest.captureID == candidate.captureID,
            let recordings = try? RecordingSessionExtractor().extract(capture),
            recordings.map(\.sourceKey) == candidate.orderedSourceKeys else {
                return nil
            }
            return PendantHistoryBackfillEvidence(
                captureID: candidate.captureID,
                orderedSourceKeys: candidate.orderedSourceKeys,
                values: PendantHistoryEvidenceValues(
                    diagnosticPageCount: capture.opaqueDiagnostics.pageCount,
                    diagnosticRecordCount: capture.opaqueDiagnostics.recordCount,
                    recordingRecordedAtMilliseconds: recordings.map(\.recordedAtMilliseconds),
                    recordingDurationMilliseconds: recordings.map {
                        Int64(clamping: $0.durationMilliseconds)
                    }
                ),
                verifiedCompletionState: capture.manifest.completionState,
                activeCapture: activeCapture
            )
        }
    }

    static func activeCaptureEvidence(
        applicationSupportDirectory: URL
    ) async -> PendantHistoryActiveCaptureEvidence {
        let rootDirectory = applicationSupportDirectory.appendingPathComponent(
            "PendantCaptures",
            isDirectory: true
        )
        let sidecarURL = rootDirectory.appendingPathComponent("active-import.json")
        guard FileManager.default.fileExists(atPath: sidecarURL.path) else { return .none }
        do {
            guard let active = try await PendantActiveImportSidecarStore(
                rootDirectory: rootDirectory
            ).load() else {
                return .none
            }
            return .capture(active.captureID)
        } catch {
            return .unreadable
        }
    }

    private static func validatedBundleURL(
        for relativePath: String,
        applicationSupportDirectory: URL
    ) -> URL? {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/") else { return nil }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            return nil
        }
        let base = applicationSupportDirectory.resolvingSymlinksInPath().standardizedFileURL
        let candidate = components.reduce(base) { partial, component in
            partial.appendingPathComponent(String(component))
        }.resolvingSymlinksInPath().standardizedFileURL
        var isDirectory: ObjCBool = false
        guard candidate.isFileURL,
              candidate.pathExtension == "pendantcapture",
              candidate.pathComponents.count > base.pathComponents.count,
              Array(candidate.pathComponents.prefix(base.pathComponents.count))
              == base.pathComponents,
              FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return nil
        }
        return candidate
    }
}

/// A detached, value-only view of one import receipt and the ordinary recording
/// pipeline rows that belong to it. SwiftUI can safely render this after the
/// SwiftData query has moved on to a later update.
struct PendantImportPipelineSnapshot: Equatable, Sendable {
    let captureID: UUID
    let copiedRecordingCount: Int
    let waitingCount: Int
    let uploadingCount: Int
    let processingCount: Int
    let processingFailedCount: Int
    let readyCount: Int
    let uploadFailedCount: Int
    let failedRecordingIDs: [String]
    let processingFailedRecordingIDs: [String]
    let firstTechnicalError: String?
    let rangeFirstPage: Int
    let rangeLastPage: Int?
    let rangeCount: Int
    let cleanupDisposition: PendantCleanupDisposition
    let cleanupFailureStage: String?
    let cleanupFailureMessage: String?
    let cleanupFailureAt: Date?
    let cleanupCompletedAt: Date?
    let updatedAt: Date

    @MainActor
    static func make(
        receipt: PendantImportReceiptEntity?,
        sources: [PendantSourceEntity],
        recordings: [RecordingEntity]
    ) -> Self? {
        guard let receipt,
              let captureID = UUID(uuidString: receipt.captureID) else { return nil }

        var sourcesByKey: [String: PendantSourceEntity] = [:]
        for source in sources where sourcesByKey[source.sourceKey] == nil {
            sourcesByKey[source.sourceKey] = source
        }
        var recordingsByID: [String: RecordingEntity] = [:]
        for recording in recordings where recordingsByID[recording.id] == nil {
            recordingsByID[recording.id] = recording
        }

        var waitingCount = 0
        var uploadingCount = 0
        var processingCount = 0
        var processingFailedCount = 0
        var readyCount = 0
        var uploadFailedCount = 0
        var failedRecordingIDs: [String] = []
        var seenFailedRecordingIDs = Set<String>()
        var processingFailedRecordingIDs: [String] = []
        var seenProcessingFailedRecordingIDs = Set<String>()
        var firstTechnicalError: String?

        let deletedSourceKeys = Set(receipt.deletedSourceKeys)
        for sourceKey in receipt.orderedSourceKeys {
            if deletedSourceKeys.contains(sourceKey) {
                readyCount += 1
                continue
            }
            guard let source = sourcesByKey[sourceKey],
                  let recording = recordingsByID[source.recordingID] else {
                if receipt.hasPostAcceptanceCleanupEvidence {
                    readyCount += 1
                } else if receipt.submissionCompletedAt == nil {
                    waitingCount += 1
                }
                continue
            }
            if recording.status == "upload_error" || recording.lastUploadError != nil {
                uploadFailedCount += 1
                if seenFailedRecordingIDs.insert(recording.id).inserted {
                    failedRecordingIDs.append(recording.id)
                }
                if firstTechnicalError == nil {
                    firstTechnicalError = recording.lastUploadError
                }
            } else {
                switch recording.status {
                case "ready":
                    readyCount += 1
                case "processing":
                    processingCount += 1
                case "error":
                    processingFailedCount += 1
                    if seenProcessingFailedRecordingIDs.insert(recording.id).inserted {
                        processingFailedRecordingIDs.append(recording.id)
                    }
                case "uploading", "recording":
                    uploadingCount += 1
                default:
                    if source.backendAcceptedAt != nil, !recording.isLocalOnly {
                        processingCount += 1
                    } else {
                        waitingCount += 1
                    }
                }
            }
        }

        return Self(
            captureID: captureID,
            copiedRecordingCount: receipt.orderedSourceKeys.count,
            waitingCount: waitingCount,
            uploadingCount: uploadingCount,
            processingCount: processingCount,
            processingFailedCount: processingFailedCount,
            readyCount: readyCount,
            uploadFailedCount: uploadFailedCount,
            failedRecordingIDs: failedRecordingIDs,
            processingFailedRecordingIDs: processingFailedRecordingIDs,
            firstTechnicalError: firstTechnicalError,
            rangeFirstPage: receipt.rangeFirstPage,
            rangeLastPage: receipt.rangeLastPage,
            rangeCount: receipt.rangeCount,
            cleanupDisposition: receipt.cleanupDisposition,
            cleanupFailureStage: receipt.cleanupFailureStage,
            cleanupFailureMessage: receipt.cleanupFailureMessage,
            cleanupFailureAt: receipt.cleanupFailureAt,
            cleanupCompletedAt: receipt.cleanupCompletedAt,
            updatedAt: receipt.updatedAt
        )
    }

    @MainActor
    static func latestCleanup(
        receipts: [PendantImportReceiptEntity],
        sources: [PendantSourceEntity],
        recordings: [RecordingEntity]
    ) -> Self? {
        let receipt = receipts
            .filter(hasCleanupHistory)
            .max { $0.updatedAt < $1.updatedAt }
        return make(receipt: receipt, sources: sources, recordings: recordings)
    }

    var hasUnfinishedCopyWork: Bool {
        waitingCount + uploadingCount + processingCount + processingFailedCount + uploadFailedCount > 0
    }

    var hasUnresolvedCleanup: Bool {
        cleanupDisposition != .cleaned
    }

    @MainActor
    static func currentCard(
        receipts: [PendantImportReceiptEntity],
        sources: [PendantSourceEntity],
        recordings: [RecordingEntity],
        sessionCaptureID: UUID?,
        sessionStartedAt: Date
    ) -> Self? {
        let snapshots = receipts.compactMap {
            make(receipt: $0, sources: sources, recordings: recordings)
        }
        if let sessionCaptureID,
           let sessionSnapshot = snapshots.first(where: { $0.captureID == sessionCaptureID }) {
            return sessionSnapshot
        }
        return snapshots
            .filter {
                $0.hasUnfinishedCopyWork
                    || $0.hasUnresolvedCleanup
                    || $0.cleanupCompletedAt.map { $0 >= sessionStartedAt } == true
            }
            .max { $0.updatedAt < $1.updatedAt }
    }

    @MainActor
    private static func hasCleanupHistory(_ receipt: PendantImportReceiptEntity) -> Bool {
        if receipt.cleanupAttemptID != nil
            || receipt.cleanupFailureAt != nil
            || receipt.cleanupCompletedAt != nil {
            return true
        }
        switch receipt.cleanupDisposition {
        case .sending, .awaitingConfirmation, .cleaned, .failed, .outcomeUncertain:
            return true
        case .retained, .eligible:
            return false
        }
    }
}

@Model
final class PendantImportReceiptEntity {
    @Attribute(.unique) var captureID: String
    var bundleRelativePath: String
    var peripheralIdentifier: String
    var storageOldestFlashPage: Int
    var storageNewestFlashPage: Int
    var storageCurrentSession: Int
    var storageFreeCapturePages: Int
    var storageTotalCapturePages: Int
    var rangeFirstPage: Int
    var rangeLastPage: Int?
    var rangeCount: Int
    var completionState: String
    var orderedSourceKeys: [String]
    var deletedSourceKeys: [String] = []
    var reconciliationVersion: Int?
    var reconciliationStateRaw: String?
    var correctedSourceKeys: [String] = []
    var supersededSourceKeys: [String] = []
    var correctedRecordedAtMilliseconds: [Int64] = []
    var correctedDurationMilliseconds: [Int64] = []
    var reconciliationFailureMessage: String?
    var reconciliationStartedAt: Date?
    var reconciliationCompletedAt: Date?
    var cleanupDispositionRaw: String
    var cleanupFailureStage: String?
    var cleanupFailureMessage: String?
    var cleanupFailureAt: Date?
    var cleanupAttemptID: String?
    var cleanupJournalRelativePath: String?
    var cleanupObservedOldestFlashPage: Int?
    var cleanupObservedNewestFlashPage: Int?
    var cleanupObservedCurrentSession: Int?
    var cleanupObservedFreeCapturePages: Int?
    var cleanupObservedTotalCapturePages: Int?
    var cleanupCompletedAt: Date?
    var diagnosticPageCount: Int = 0
    var diagnosticRecordCount: Int = 0
    var recordingRecordedAtMilliseconds: [Int64] = []
    var recordingDurationMilliseconds: [Int64] = []
    var historyEvidenceVersion: Int?
    var submissionCompletedAt: Date?
    var createdAt: Date
    var updatedAt: Date

    init(
        captureID: UUID,
        bundleRelativePath: String,
        peripheralIdentifier: UUID,
        storageState: StorageState,
        resolvedPageRange: StoragePageRange,
        completionState: CaptureCompletionState,
        orderedSourceKeys: [String],
        now: Date = Date()
    ) {
        self.captureID = captureID.uuidString.lowercased()
        self.bundleRelativePath = bundleRelativePath
        self.peripheralIdentifier = peripheralIdentifier.uuidString
        storageOldestFlashPage = storageState.oldestFlashPage
        storageNewestFlashPage = storageState.newestFlashPage
        storageCurrentSession = storageState.currentStorageSession
        storageFreeCapturePages = storageState.freeCapturePages
        storageTotalCapturePages = storageState.totalCapturePages
        rangeFirstPage = resolvedPageRange.firstPage
        rangeLastPage = resolvedPageRange.lastPage
        rangeCount = resolvedPageRange.count
        self.completionState = completionState.rawValue
        self.orderedSourceKeys = orderedSourceKeys
        deletedSourceKeys = []
        reconciliationVersion = nil
        reconciliationStateRaw = nil
        correctedSourceKeys = []
        supersededSourceKeys = []
        correctedRecordedAtMilliseconds = []
        correctedDurationMilliseconds = []
        reconciliationFailureMessage = nil
        reconciliationStartedAt = nil
        reconciliationCompletedAt = nil
        cleanupDispositionRaw = PendantCleanupDisposition.retained.rawValue
        cleanupFailureStage = nil
        cleanupFailureMessage = nil
        cleanupFailureAt = nil
        cleanupAttemptID = nil
        cleanupJournalRelativePath = nil
        cleanupObservedOldestFlashPage = nil
        cleanupObservedNewestFlashPage = nil
        cleanupObservedCurrentSession = nil
        cleanupObservedFreeCapturePages = nil
        cleanupObservedTotalCapturePages = nil
        cleanupCompletedAt = nil
        diagnosticPageCount = 0
        diagnosticRecordCount = 0
        recordingRecordedAtMilliseconds = []
        recordingDurationMilliseconds = []
        historyEvidenceVersion = nil
        submissionCompletedAt = nil
        createdAt = now
        updatedAt = now
    }
}

extension PendantImportReceiptEntity {
    var reconciliationState: PendantGroupingReconciliationState? {
        get { reconciliationStateRaw.flatMap(PendantGroupingReconciliationState.init(rawValue:)) }
        set { reconciliationStateRaw = newValue?.rawValue }
    }

    var cleanupDisposition: PendantCleanupDisposition {
        get { PendantCleanupDisposition(rawValue: cleanupDispositionRaw) ?? .outcomeUncertain }
        set { cleanupDispositionRaw = newValue.rawValue }
    }

    var originalStorageState: StorageState {
        StorageState(
            oldestFlashPage: storageOldestFlashPage,
            newestFlashPage: storageNewestFlashPage,
            currentStorageSession: storageCurrentSession,
            freeCapturePages: storageFreeCapturePages,
            totalCapturePages: storageTotalCapturePages
        )
    }

    var lastObservedStorageState: StorageState? {
        guard let oldestFlashPage = cleanupObservedOldestFlashPage,
              let newestFlashPage = cleanupObservedNewestFlashPage,
              let currentStorageSession = cleanupObservedCurrentSession,
              let freeCapturePages = cleanupObservedFreeCapturePages,
              let totalCapturePages = cleanupObservedTotalCapturePages else {
            return nil
        }
        return StorageState(
            oldestFlashPage: oldestFlashPage,
            newestFlashPage: newestFlashPage,
            currentStorageSession: currentStorageSession,
            freeCapturePages: freeCapturePages,
            totalCapturePages: totalCapturePages
        )
    }

    var hasPostAcceptanceCleanupEvidence: Bool {
        switch cleanupDisposition {
        case .retained:
            false
        case .eligible, .sending, .awaitingConfirmation, .cleaned, .failed, .outcomeUncertain:
            true
        }
    }
}

@MainActor
final class PendantImportReceiptStore {
    private let container: ModelContainer
    private let applicationSupportDirectory: URL

    init(
        container: ModelContainer,
        applicationSupportDirectory: URL = StoreSupport.applicationSupportDirectory()
    ) {
        self.container = container
        self.applicationSupportDirectory = applicationSupportDirectory
            .resolvingSymlinksInPath().standardizedFileURL
    }

    @discardableResult
    func upsert(
        batch: PendantEncodedImportBatch,
        submissionComplete: Bool = false,
        now: Date = Date()
    ) throws -> PendantImportReceiptEntity {
        let relativePath = try validatedRelativeBundlePath(for: batch.bundleURL)
        let context = ModelContext(container)
        let captureID = batch.captureID.uuidString.lowercased()
        let descriptor = FetchDescriptor<PendantImportReceiptEntity>(
            predicate: #Predicate { $0.captureID == captureID }
        )
        let sourceKeys = batch.recordings.map(\.sourceKey)
        let receipt: PendantImportReceiptEntity
        if let existing = try context.fetch(descriptor).first {
            let isInterruptedToCleanPromotion = existing.cleanupDisposition == .retained
                && existing.completionState == CaptureCompletionState.interrupted.rawValue
                && batch.completionState == .clean
            guard Self.matchesEvidence(
                existing,
                batch: batch,
                relativePath: relativePath,
                sourceKeys: sourceKeys
            ), existing.completionState == batch.completionState.rawValue
                || isInterruptedToCleanPromotion else {
                throw PendantImportReceiptError.evidenceMismatch
            }
            if isInterruptedToCleanPromotion {
                existing.completionState = CaptureCompletionState.clean.rawValue
            }
            Self.updateSnapshotFields(
                existing,
                from: batch,
                submissionComplete: submissionComplete,
                now: now
            )
            existing.updatedAt = now
            receipt = existing
        } else {
            receipt = PendantImportReceiptEntity(
                captureID: batch.captureID,
                bundleRelativePath: relativePath,
                peripheralIdentifier: batch.peripheralIdentifier,
                storageState: batch.storageState,
                resolvedPageRange: batch.resolvedPageRange,
                completionState: batch.completionState,
                orderedSourceKeys: sourceKeys,
                now: now
            )
            Self.updateSnapshotFields(
                receipt,
                from: batch,
                submissionComplete: submissionComplete,
                now: now
            )
            context.insert(receipt)
        }
        try Self.reconcileEligibility(in: context)
        try context.save()
        return receipt
    }

    func receipt(captureID: UUID) throws -> PendantImportReceiptEntity? {
        let context = ModelContext(container)
        try Self.reconcileEligibility(in: context)
        try context.save()
        let value = captureID.uuidString.lowercased()
        return try context.fetch(FetchDescriptor<PendantImportReceiptEntity>(
            predicate: #Predicate { $0.captureID == value }
        )).first
    }

    func latestReceipt() throws -> PendantImportReceiptEntity? {
        let context = ModelContext(container)
        try Self.reconcileEligibility(in: context)
        try context.save()
        var descriptor = FetchDescriptor<PendantImportReceiptEntity>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    func snapshot(captureID: UUID) throws -> PendantImportReceiptSnapshot? {
        let context = ModelContext(container)
        try Self.reconcileEligibility(in: context)
        try context.save()
        let value = captureID.uuidString.lowercased()
        guard let receipt = try context.fetch(FetchDescriptor<PendantImportReceiptEntity>(
            predicate: #Predicate { $0.captureID == value }
        )).first else { return nil }
        return try Self.snapshot(
            receipt,
            backendAccepted: Self.backendAcceptance(in: context)[value] ?? false
        )
    }

    func latestSnapshot() throws -> PendantImportReceiptSnapshot? {
        let context = ModelContext(container)
        try Self.reconcileEligibility(in: context)
        try context.save()
        var descriptor = FetchDescriptor<PendantImportReceiptEntity>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        guard let receipt = try context.fetch(descriptor).first else { return nil }
        return try Self.snapshot(
            receipt,
            backendAccepted: Self.backendAcceptance(in: context)[receipt.captureID] ?? false
        )
    }

    func latestRecoveryCandidate() throws -> PendantImportRecoveryCandidate? {
        let context = ModelContext(container)
        try Self.reconcileEligibility(in: context)
        try context.save()
        let receipts = try context.fetch(FetchDescriptor<PendantImportReceiptEntity>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        ))
        let sources = try context.fetch(FetchDescriptor<PendantSourceEntity>())
        let recordingIDs = try Set(context.fetch(FetchDescriptor<RecordingEntity>()).map(\.id))
        let sourcesByKey = Dictionary(sources.map { ($0.sourceKey, $0) }) { first, _ in first }
        let acceptance = try Self.backendAcceptance(in: context, receipts: receipts)

        for receipt in receipts where receipt.cleanupDisposition == .retained {
            let deletedSourceKeys = Set(receipt.deletedSourceKeys)
            guard !receipt.orderedSourceKeys.isEmpty,
                  receipt.orderedSourceKeys.contains(where: { sourceKey in
                      guard !deletedSourceKeys.contains(sourceKey) else { return false }
                      guard let source = sourcesByKey[sourceKey] else { return true }
                      return !recordingIDs.contains(source.recordingID)
                  }) else { continue }
            let snapshot = try Self.snapshot(
                receipt,
                backendAccepted: acceptance[receipt.captureID] ?? false
            )
            return try PendantImportRecoveryCandidate(
                receipt: snapshot,
                bundleURL: validatedBundleURL(for: receipt.bundleRelativePath)
            )
        }
        return nil
    }

    func allReceipts() throws -> [PendantImportReceiptEntity] {
        let context = ModelContext(container)
        try Self.reconcileEligibility(in: context)
        try context.save()
        return try context.fetch(FetchDescriptor<PendantImportReceiptEntity>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        ))
    }

    func allSnapshots() throws -> [PendantImportReceiptSnapshot] {
        let context = ModelContext(container)
        try Self.reconcileEligibility(in: context)
        try context.save()
        let receipts = try context.fetch(FetchDescriptor<PendantImportReceiptEntity>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        ))
        let acceptance = try Self.backendAcceptance(in: context, receipts: receipts)
        return try receipts.map {
            try Self.snapshot(
                $0,
                backendAccepted: acceptance[$0.captureID] ?? false
            )
        }
    }

    func resolvedBundleURL(captureID: String) throws -> URL? {
        let context = ModelContext(container)
        let normalizedCaptureID = captureID.lowercased()
        guard let receipt = try context.fetch(FetchDescriptor<PendantImportReceiptEntity>(
            predicate: #Predicate { $0.captureID == normalizedCaptureID }
        )).first else { return nil }
        return try validatedBundleURL(for: receipt.bundleRelativePath)
    }

    func isReadyForGroupingRepair(captureID: UUID) throws -> Bool {
        let context = ModelContext(container)
        let value = captureID.uuidString.lowercased()
        guard let receipt = try context.fetch(FetchDescriptor<PendantImportReceiptEntity>(
            predicate: #Predicate { $0.captureID == value }
        )).first else { return false }
        return try Self.isReadyForGroupingRepair(receipt, in: context)
    }

    static func hasGroupingRepairJournalEvidence(
        _ receipt: PendantImportReceiptEntity
    ) -> Bool {
        receipt.reconciliationVersion != nil
            || receipt.reconciliationStateRaw != nil
            || !receipt.correctedSourceKeys.isEmpty
            || !receipt.supersededSourceKeys.isEmpty
            || !receipt.correctedRecordedAtMilliseconds.isEmpty
            || !receipt.correctedDurationMilliseconds.isEmpty
            || receipt.reconciliationFailureMessage != nil
            || receipt.reconciliationStartedAt != nil
            || receipt.reconciliationCompletedAt != nil
    }

    static func isValidGroupingRepairPlan(
        originalSourceKeys: [String],
        correctedSourceKeys: [String],
        supersededSourceKeys: [String],
        correctedRecordedAtMilliseconds: [Int64],
        correctedDurationMilliseconds: [Int64]
    ) -> Bool {
        guard !originalSourceKeys.isEmpty,
              originalSourceKeys.count == Set(originalSourceKeys).count,
              !correctedSourceKeys.isEmpty,
              correctedSourceKeys.count == Set(correctedSourceKeys).count,
              correctedSourceKeys != originalSourceKeys,
              correctedSourceKeys.count < originalSourceKeys.count,
              correctedRecordedAtMilliseconds.count == correctedSourceKeys.count,
              correctedDurationMilliseconds.count == correctedSourceKeys.count else {
            return false
        }
        let corrected = Set(correctedSourceKeys)
        return supersededSourceKeys == originalSourceKeys.filter { !corrected.contains($0) }
    }

    static func isValidGroupingRepairJournal(
        _ receipt: PendantImportReceiptEntity
    ) -> Bool {
        receipt.reconciliationVersion == 1
            && receipt.reconciliationState != nil
            && receipt.completionState == CaptureCompletionState.clean.rawValue
            && receipt.submissionCompletedAt != nil
            && isValidGroupingRepairPlan(
                originalSourceKeys: receipt.orderedSourceKeys,
                correctedSourceKeys: receipt.correctedSourceKeys,
                supersededSourceKeys: receipt.supersededSourceKeys,
                correctedRecordedAtMilliseconds: receipt.correctedRecordedAtMilliseconds,
                correctedDurationMilliseconds: receipt.correctedDurationMilliseconds
            )
    }

    static func beginGroupingRepair(
        captureID: UUID,
        correctedSourceKeys: [String],
        correctedRecordedAtMilliseconds: [Int64],
        correctedDurationMilliseconds: [Int64],
        in context: ModelContext,
        at date: Date = Date()
    ) throws {
        let value = captureID.uuidString.lowercased()
        let descriptor = FetchDescriptor<PendantImportReceiptEntity>(
            predicate: #Predicate { $0.captureID == value }
        )
        guard let receipt = try context.fetch(descriptor).first else {
            throw PendantImportReceiptError.missingReceipt
        }
        let corrected = Set(correctedSourceKeys)
        let supersededSourceKeys = receipt.orderedSourceKeys.filter { !corrected.contains($0) }
        guard receipt.deletedSourceKeys.isEmpty else {
            throw PendantImportReceiptError.deletedRecordingIntent
        }
        guard !hasGroupingRepairJournalEvidence(receipt),
              try Self.isReadyForGroupingRepair(receipt, in: context),
              Self.isValidGroupingRepairPlan(
                  originalSourceKeys: receipt.orderedSourceKeys,
                  correctedSourceKeys: correctedSourceKeys,
                  supersededSourceKeys: supersededSourceKeys,
                  correctedRecordedAtMilliseconds: correctedRecordedAtMilliseconds,
                  correctedDurationMilliseconds: correctedDurationMilliseconds
              ) else {
            throw PendantImportReceiptError.evidenceMismatch
        }
        receipt.reconciliationVersion = 1
        receipt.reconciliationState = .registering
        receipt.correctedSourceKeys = correctedSourceKeys
        receipt.supersededSourceKeys = supersededSourceKeys
        receipt.correctedRecordedAtMilliseconds = correctedRecordedAtMilliseconds
        receipt.correctedDurationMilliseconds = correctedDurationMilliseconds
        receipt.reconciliationFailureMessage = nil
        receipt.reconciliationStartedAt = date
        receipt.reconciliationCompletedAt = nil
        receipt.updatedAt = date
        try context.save()
    }

    static func updateGroupingRepair(
        captureID: UUID,
        state: PendantGroupingReconciliationState,
        failureMessage: String? = nil,
        in context: ModelContext,
        at date: Date = Date()
    ) throws {
        let value = captureID.uuidString.lowercased()
        let descriptor = FetchDescriptor<PendantImportReceiptEntity>(
            predicate: #Predicate { $0.captureID == value }
        )
        guard let receipt = try context.fetch(descriptor).first else {
            throw PendantImportReceiptError.missingReceipt
        }
        guard Self.isValidGroupingRepairJournal(receipt) else {
            throw PendantImportReceiptError.evidenceMismatch
        }
        receipt.reconciliationState = state
        receipt.reconciliationFailureMessage = failureMessage
        receipt.reconciliationCompletedAt = state == .completed ? date : nil
        receipt.updatedAt = date
        try context.save()
    }

    static func pendingGroupingRepairs(in context: ModelContext) throws -> [UUID] {
        try context.fetch(FetchDescriptor<PendantImportReceiptEntity>()).compactMap { receipt in
            guard Self.isValidGroupingRepairJournal(receipt),
                  let state = receipt.reconciliationState,
                  [
                      .registering,
                      .awaitingAcceptance,
                      .retiringSuperseded,
                  ].contains(state),
                  let captureID = UUID(uuidString: receipt.captureID) else { return nil }
            return captureID
        }
    }

    static func correctedSourcesAreAccepted(
        _ sourceKeys: [String],
        in context: ModelContext
    ) throws -> Bool {
        guard !sourceKeys.isEmpty, sourceKeys.count == Set(sourceKeys).count else { return false }
        let sources = try context.fetch(FetchDescriptor<PendantSourceEntity>())
        let recordings = try context.fetch(FetchDescriptor<RecordingEntity>())
        let outbox = try context.fetch(FetchDescriptor<OutboxItemEntity>())
        let sourcesByKey = Dictionary(sources.map { ($0.sourceKey, $0) }) { first, _ in first }
        let recordingsByID = Dictionary(recordings.map { ($0.id, $0) }) { first, _ in first }
        let busyIDs = Set(outbox.lazy.filter { isUploadWork($0.kind) }.map(\.recordingID))
        return sourceKeys.allSatisfy { sourceKey in
            guard let source = sourcesByKey[sourceKey],
                  source.backendAcceptedAt != nil,
                  let recording = recordingsByID[source.recordingID],
                  !recording.isLocalOnly else { return false }
            return !busyIDs.contains(recording.id)
        }
    }

    func backfillHistoryEvidence() async {
        let context = ModelContext(container)
        guard let receipts = try? context.fetch(FetchDescriptor<PendantImportReceiptEntity>()) else {
            return
        }
        let candidates = receipts.compactMap { receipt -> PendantHistoryBackfillCandidate? in
            guard Self.needsHistoryEvidenceBackfill(receipt),
                  let captureID = UUID(uuidString: receipt.captureID) else {
                return nil
            }
            return PendantHistoryBackfillCandidate(
                captureID: captureID,
                bundleRelativePath: receipt.bundleRelativePath,
                orderedSourceKeys: receipt.orderedSourceKeys
            )
        }
        guard !candidates.isEmpty else { return }

        let applicationSupportDirectory = applicationSupportDirectory
        let evidence = await Task.detached(priority: .utility) {
            let activeCapture = await PendantHistoryEvidenceBackfill.activeCaptureEvidence(
                applicationSupportDirectory: applicationSupportDirectory
            )
            return PendantHistoryEvidenceBackfill.load(
                candidates: candidates,
                applicationSupportDirectory: applicationSupportDirectory,
                activeCapture: activeCapture
            )
        }.value
        guard !evidence.isEmpty else { return }

        let sources = (try? context.fetch(FetchDescriptor<PendantSourceEntity>())) ?? []
        let recordings = (try? context.fetch(FetchDescriptor<RecordingEntity>())) ?? []
        let backendAcceptance = (try? Self.backendAcceptance(
            in: context,
            receipts: receipts
        )) ?? [:]
        var sourcesByKey: [String: PendantSourceEntity] = [:]
        for source in sources where sourcesByKey[source.sourceKey] == nil {
            sourcesByKey[source.sourceKey] = source
        }
        let recordingIDs = Set(recordings.map(\.id))

        var didUpdate = false
        for item in evidence {
            let captureID = item.captureID.uuidString.lowercased()
            let descriptor = FetchDescriptor<PendantImportReceiptEntity>(
                predicate: #Predicate { $0.captureID == captureID }
            )
            guard let receipt = try? context.fetch(descriptor).first,
                  receipt.orderedSourceKeys == item.orderedSourceKeys else {
                continue
            }
            let allSourceKeysResolveToRecordings = !receipt.orderedSourceKeys.isEmpty
                && receipt.orderedSourceKeys.allSatisfy { sourceKey in
                    guard let source = sourcesByKey[sourceKey] else { return false }
                    return recordingIDs.contains(source.recordingID)
                }
            let legacySubmissionCompletedAt = Self.legacySubmissionCompletedAt(
                receipt: receipt,
                allSourceKeysResolveToRecordings: allSourceKeysResolveToRecordings,
                backendAccepted: backendAcceptance[receipt.captureID] == true,
                verifiedCompletionState: item.verifiedCompletionState,
                activeCapture: item.activeCapture
            )
            Self.applyHistoryEvidence(
                to: receipt,
                values: item.values,
                legacySubmissionCompletedAt: legacySubmissionCompletedAt
            )
            didUpdate = true
        }
        if didUpdate {
            try? context.save()
        }
    }

    static let currentHistoryEvidenceVersion = 1

    static func needsHistoryEvidenceBackfill(_ receipt: PendantImportReceiptEntity) -> Bool {
        receipt.historyEvidenceVersion != currentHistoryEvidenceVersion
            || receipt.recordingRecordedAtMilliseconds.count != receipt.orderedSourceKeys.count
            || receipt.recordingDurationMilliseconds.count != receipt.orderedSourceKeys.count
    }

    static func legacySubmissionCompletedAt(
        receipt: PendantImportReceiptEntity,
        allSourceKeysResolveToRecordings: Bool,
        backendAccepted: Bool,
        verifiedCompletionState: CaptureCompletionState,
        activeCapture: PendantHistoryActiveCaptureEvidence
    ) -> Date? {
        guard needsHistoryEvidenceBackfill(receipt),
              verifiedCompletionState == .clean,
              activeCapture != .unreadable else {
            return nil
        }
        if case let .capture(activeCaptureID) = activeCapture,
           activeCaptureID.uuidString.caseInsensitiveCompare(receipt.captureID) == .orderedSame {
            return nil
        }
        let hasDurablePipelineCompletion = switch receipt.cleanupDisposition {
        case .retained:
            false
        case .eligible, .sending, .awaitingConfirmation, .cleaned, .failed, .outcomeUncertain:
            true
        }
        guard allSourceKeysResolveToRecordings
            || backendAccepted
            || hasDurablePipelineCompletion else {
            return nil
        }
        return receipt.updatedAt
    }

    static func applyHistoryEvidence(
        to receipt: PendantImportReceiptEntity,
        values: PendantHistoryEvidenceValues,
        legacySubmissionCompletedAt: Date?
    ) {
        receipt.diagnosticPageCount = values.diagnosticPageCount
        receipt.diagnosticRecordCount = values.diagnosticRecordCount
        receipt.recordingRecordedAtMilliseconds = values.recordingRecordedAtMilliseconds
        receipt.recordingDurationMilliseconds = values.recordingDurationMilliseconds
        receipt.historyEvidenceVersion = currentHistoryEvidenceVersion
        if receipt.submissionCompletedAt == nil,
           let legacySubmissionCompletedAt {
            receipt.submissionCompletedAt = legacySubmissionCompletedAt
        }
    }

    func isEligibleForCleanup(captureID: UUID) throws -> Bool {
        try receipt(captureID: captureID)?.cleanupDisposition == .eligible
    }

    func isBackendAccepted(captureID: UUID) throws -> Bool {
        let context = ModelContext(container)
        try Self.reconcileEligibility(in: context)
        try context.save()
        return try Self.backendAcceptance(in: context)[captureID.uuidString.lowercased()] ?? false
    }

    func bundleURL(for receipt: PendantImportReceiptEntity) throws -> URL {
        try validatedBundleURL(for: receipt.bundleRelativePath)
    }

    func bundleURL(for snapshot: PendantImportReceiptSnapshot) throws -> URL {
        try validatedBundleURL(for: snapshot.bundleRelativePath)
    }

    func cleanupSnapshots(
        dispositions: Set<PendantCleanupDisposition>
    ) throws -> [PendantImportReceiptSnapshot] {
        let context = ModelContext(container)
        try Self.reconcileEligibility(in: context)
        try context.save()
        let receipts = try context.fetch(FetchDescriptor<PendantImportReceiptEntity>(
            sortBy: [SortDescriptor(\.createdAt)]
        ))
        let acceptance = try Self.backendAcceptance(in: context, receipts: receipts)
        return try receipts
            .filter { dispositions.contains($0.cleanupDisposition) }
            .map {
                try Self.snapshot(
                    $0,
                    backendAccepted: acceptance[$0.captureID] ?? false
                )
            }
    }

    func updateDisposition(
        captureID: UUID,
        to disposition: PendantCleanupDisposition,
        failureStage: String? = nil,
        failureMessage: String? = nil,
        at date: Date = Date()
    ) throws {
        let context = ModelContext(container)
        let value = captureID.uuidString.lowercased()
        let descriptor = FetchDescriptor<PendantImportReceiptEntity>(
            predicate: #Predicate { $0.captureID == value }
        )
        guard let receipt = try context.fetch(descriptor).first else {
            throw PendantImportReceiptError.missingReceipt
        }
        receipt.cleanupDisposition = disposition
        if failureStage != nil || failureMessage != nil {
            receipt.cleanupFailureStage = failureStage
            receipt.cleanupFailureMessage = failureMessage
            receipt.cleanupFailureAt = date
        }
        receipt.updatedAt = date
        try context.save()
    }

    func updateCleanup(
        captureID: UUID,
        to disposition: PendantCleanupDisposition,
        attemptID: UUID? = nil,
        journalRelativePath: String? = nil,
        observedStorageState: StorageState? = nil,
        completedAt: Date? = nil,
        failureStage: String? = nil,
        failureMessage: String? = nil,
        clearFailure: Bool = false,
        at date: Date = Date()
    ) throws {
        if let journalRelativePath {
            try validateCleanupJournalPath(journalRelativePath, attemptID: attemptID)
        }
        let context = ModelContext(container)
        let value = captureID.uuidString.lowercased()
        let descriptor = FetchDescriptor<PendantImportReceiptEntity>(
            predicate: #Predicate { $0.captureID == value }
        )
        guard let receipt = try context.fetch(descriptor).first else {
            throw PendantImportReceiptError.missingReceipt
        }
        receipt.cleanupDisposition = disposition
        if let attemptID {
            receipt.cleanupAttemptID = attemptID.uuidString.lowercased()
        }
        if let journalRelativePath {
            receipt.cleanupJournalRelativePath = journalRelativePath
        }
        if let observedStorageState {
            receipt.cleanupObservedOldestFlashPage = observedStorageState.oldestFlashPage
            receipt.cleanupObservedNewestFlashPage = observedStorageState.newestFlashPage
            receipt.cleanupObservedCurrentSession = observedStorageState.currentStorageSession
            receipt.cleanupObservedFreeCapturePages = observedStorageState.freeCapturePages
            receipt.cleanupObservedTotalCapturePages = observedStorageState.totalCapturePages
        }
        if let completedAt {
            receipt.cleanupCompletedAt = completedAt
        }
        if clearFailure {
            receipt.cleanupFailureStage = nil
            receipt.cleanupFailureMessage = nil
            receipt.cleanupFailureAt = nil
        } else if failureStage != nil || failureMessage != nil {
            receipt.cleanupFailureStage = failureStage
            receipt.cleanupFailureMessage = failureMessage
            receipt.cleanupFailureAt = date
        }
        receipt.updatedAt = date
        try context.save()
    }

    func markConfirmedCleanedRanges(
        peripheralIdentifier: UUID,
        observedStorageState: StorageState,
        completedAt: Date
    ) throws {
        guard (try? StoragePageRange(resolving: observedStorageState)) != nil else { return }
        let context = ModelContext(container)
        let receipts = try context.fetch(FetchDescriptor<PendantImportReceiptEntity>())
        for receipt in receipts {
            guard receipt.cleanupDisposition == .retained
                || receipt.cleanupDisposition == .eligible,
                UUID(uuidString: receipt.peripheralIdentifier) == peripheralIdentifier,
                let originalRange = try? StoragePageRange(
                    resolving: receipt.originalStorageState
                ),
                originalRange.firstPage == receipt.rangeFirstPage,
                originalRange.lastPage == receipt.rangeLastPage,
                originalRange.count == receipt.rangeCount,
                receipt.rangeCount > 0,
                let lastPage = receipt.rangeLastPage,
                lastPage < observedStorageState.oldestFlashPage,
                observedStorageState.totalCapturePages
                == receipt.storageTotalCapturePages,
                observedStorageState.currentStorageSession
                >= receipt.storageCurrentSession,
                observedStorageState.oldestFlashPage
                >= receipt.storageOldestFlashPage,
                observedStorageState.newestFlashPage
                >= receipt.storageNewestFlashPage else {
                continue
            }
            receipt.cleanupDisposition = .cleaned
            receipt.cleanupObservedOldestFlashPage = observedStorageState.oldestFlashPage
            receipt.cleanupObservedNewestFlashPage = observedStorageState.newestFlashPage
            receipt.cleanupObservedCurrentSession = observedStorageState.currentStorageSession
            receipt.cleanupObservedFreeCapturePages = observedStorageState.freeCapturePages
            receipt.cleanupObservedTotalCapturePages = observedStorageState.totalCapturePages
            receipt.cleanupCompletedAt = completedAt
            receipt.cleanupFailureStage = nil
            receipt.cleanupFailureMessage = nil
            receipt.cleanupFailureAt = nil
            receipt.updatedAt = completedAt
        }
        try context.save()
    }

    static func reconcileEligibility(
        in context: ModelContext,
        excludingOutboxItemID: String? = nil
    ) throws {
        let receipts = try context.fetch(FetchDescriptor<PendantImportReceiptEntity>())
        guard !receipts.isEmpty else { return }
        let acceptedByCaptureID = try backendAcceptance(
            in: context,
            excludingOutboxItemID: excludingOutboxItemID,
            receipts: receipts
        )

        for receipt in receipts {
            guard receipt.cleanupDisposition == .retained
                || receipt.cleanupDisposition == .eligible else { continue }
            receipt.cleanupDisposition = acceptedByCaptureID[receipt.captureID] == true
                ? .eligible
                : .retained
        }
    }

    static func markDeletedSourceKeys(
        _ sourceKeys: [String],
        in context: ModelContext,
        at date: Date = Date()
    ) throws {
        let deleted = Set(sourceKeys)
        guard !deleted.isEmpty else { return }
        let receipts = try context.fetch(FetchDescriptor<PendantImportReceiptEntity>())
        for receipt in receipts where (receipt.orderedSourceKeys + receipt.correctedSourceKeys)
            .contains(where: deleted.contains) {
            let existing = Set(receipt.deletedSourceKeys)
            var seen = Set<String>()
            let relevantSourceKeys = (receipt.orderedSourceKeys + receipt.correctedSourceKeys)
                .filter { seen.insert($0).inserted }
            receipt.deletedSourceKeys = relevantSourceKeys.filter {
                existing.contains($0) || deleted.contains($0)
            }
            receipt.updatedAt = date
        }
        let backfills = try context.fetch(
            FetchDescriptor<PendantHighlightBackfillStateEntity>()
        )
        for backfill in backfills
            where backfill.recognizedSourceKeys.contains(where: deleted.contains) {
            let existing = Set(backfill.deletedSourceKeys)
            backfill.deletedSourceKeys = backfill.recognizedSourceKeys.filter {
                existing.contains($0) || deleted.contains($0)
            }
            backfill.updatedAt = date
        }
    }

    private static func backendAcceptance(
        in context: ModelContext,
        excludingOutboxItemID: String? = nil,
        receipts providedReceipts: [PendantImportReceiptEntity]? = nil
    ) throws -> [String: Bool] {
        let receipts = try providedReceipts
            ?? context.fetch(FetchDescriptor<PendantImportReceiptEntity>())
        let sources = try context.fetch(FetchDescriptor<PendantSourceEntity>())
        let recordings = try context.fetch(FetchDescriptor<RecordingEntity>())
        let outbox = try context.fetch(FetchDescriptor<OutboxItemEntity>())
        var sourcesByKey: [String: PendantSourceEntity] = [:]
        for source in sources where sourcesByKey[source.sourceKey] == nil {
            sourcesByKey[source.sourceKey] = source
        }
        var recordingsByID: [String: RecordingEntity] = [:]
        for recording in recordings where recordingsByID[recording.id] == nil {
            recordingsByID[recording.id] = recording
        }
        let relevantOutboxRecordingIDs = Set(outbox.compactMap { item -> String? in
            guard item.id != excludingOutboxItemID,
                  Self.isUploadWork(item.kind) else { return nil }
            return item.recordingID
        })

        var acceptedByCaptureID: [String: Bool] = [:]
        for receipt in receipts {
            let sourceKeys = receipt.orderedSourceKeys
            let deletedSourceKeys = Set(receipt.deletedSourceKeys)
            let isSubmittedDiagnosticOnlyCapture = sourceKeys.isEmpty
                && receipt.submissionCompletedAt != nil
                && receipt.diagnosticPageCount > 0
                && receipt.rangeCount > 0
            let hasUniqueNonemptySources = !sourceKeys.isEmpty
                && Set(sourceKeys).count == sourceKeys.count
            acceptedByCaptureID[receipt.captureID] = receipt.completionState
                == CaptureCompletionState.clean.rawValue
                && (isSubmittedDiagnosticOnlyCapture
                    || hasUniqueNonemptySources
                    && sourceKeys.allSatisfy { sourceKey in
                        if deletedSourceKeys.contains(sourceKey) {
                            return true
                        }
                        guard let source = sourcesByKey[sourceKey],
                              source.backendAcceptedAt != nil,
                              let recording = recordingsByID[source.recordingID],
                              !recording.isLocalOnly else { return false }
                        return !relevantOutboxRecordingIDs.contains(source.recordingID)
                    })
        }
        return acceptedByCaptureID
    }

    private static func isReadyForGroupingRepair(
        _ receipt: PendantImportReceiptEntity,
        in context: ModelContext
    ) throws -> Bool {
        guard !hasGroupingRepairJournalEvidence(receipt),
              receipt.deletedSourceKeys.isEmpty,
              receipt.completionState == CaptureCompletionState.clean.rawValue,
              receipt.submissionCompletedAt != nil else {
            return false
        }
        return try backendAcceptance(in: context, receipts: [receipt])[receipt.captureID] == true
    }

    private func validatedRelativeBundlePath(for bundleURL: URL) throws -> String {
        let baseComponents = applicationSupportDirectory.pathComponents
        let candidate = bundleURL.resolvingSymlinksInPath().standardizedFileURL
        let candidateComponents = candidate.pathComponents
        var isDirectory: ObjCBool = false
        guard candidate.isFileURL,
              candidateComponents.count > baseComponents.count,
              Array(candidateComponents.prefix(baseComponents.count)) == baseComponents,
              FileManager.default.fileExists(
                  atPath: candidate.path,
                  isDirectory: &isDirectory
              ),
              isDirectory.boolValue else {
            throw PendantImportReceiptError.invalidBundleLocation
        }
        let relativeComponents = candidateComponents.dropFirst(baseComponents.count)
        guard !relativeComponents.contains(".."),
              candidate.pathExtension == "pendantcapture" else {
            throw PendantImportReceiptError.invalidBundleLocation
        }
        return relativeComponents.joined(separator: "/")
    }

    private func validatedBundleURL(for relativePath: String) throws -> URL {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/") else {
            throw PendantImportReceiptError.invalidBundleLocation
        }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw PendantImportReceiptError.invalidBundleLocation
        }
        let candidate = components.reduce(applicationSupportDirectory) { partial, component in
            partial.appendingPathComponent(String(component))
        }.standardizedFileURL
        guard try validatedRelativeBundlePath(for: candidate) == relativePath else {
            throw PendantImportReceiptError.invalidBundleLocation
        }
        return candidate
    }

    private func validateCleanupJournalPath(
        _ relativePath: String,
        attemptID: UUID?
    ) throws {
        guard let attemptID,
              relativePath
              == "PendantCleanupAttempts/\(attemptID.uuidString.lowercased()).ndjson" else {
            throw PendantImportReceiptError.invalidBundleLocation
        }
    }

    private static func matchesEvidence(
        _ receipt: PendantImportReceiptEntity,
        batch: PendantEncodedImportBatch,
        relativePath: String,
        sourceKeys: [String]
    ) -> Bool {
        receipt.bundleRelativePath == relativePath
            && receipt.peripheralIdentifier == batch.peripheralIdentifier.uuidString
            && receipt.storageOldestFlashPage == batch.storageState.oldestFlashPage
            && receipt.storageNewestFlashPage == batch.storageState.newestFlashPage
            && receipt.storageCurrentSession == batch.storageState.currentStorageSession
            && receipt.storageFreeCapturePages == batch.storageState.freeCapturePages
            && receipt.storageTotalCapturePages == batch.storageState.totalCapturePages
            && receipt.rangeFirstPage == batch.resolvedPageRange.firstPage
            && receipt.rangeLastPage == batch.resolvedPageRange.lastPage
            && receipt.rangeCount == batch.resolvedPageRange.count
            && receipt.orderedSourceKeys == sourceKeys
    }

    private static func updateSnapshotFields(
        _ receipt: PendantImportReceiptEntity,
        from batch: PendantEncodedImportBatch,
        submissionComplete: Bool,
        now: Date
    ) {
        receipt.diagnosticPageCount = batch.opaqueDiagnostics.pageCount
        receipt.diagnosticRecordCount = batch.opaqueDiagnostics.recordCount
        receipt.recordingRecordedAtMilliseconds = batch.recordings.map(\.recordedAtMilliseconds)
        receipt.recordingDurationMilliseconds = batch.recordings.map {
            Int64(clamping: $0.durationMilliseconds)
        }
        receipt.historyEvidenceVersion = currentHistoryEvidenceVersion
        if submissionComplete {
            receipt.submissionCompletedAt = now
        }
    }

    private static func isUploadWork(_ kind: String) -> Bool {
        ["create", "audio", "live", "finish"].contains(kind)
    }

    private static func snapshot(
        _ receipt: PendantImportReceiptEntity,
        backendAccepted: Bool
    ) throws -> PendantImportReceiptSnapshot {
        guard let captureID = UUID(uuidString: receipt.captureID),
              let peripheralIdentifier = UUID(uuidString: receipt.peripheralIdentifier),
              let completionState = CaptureCompletionState(rawValue: receipt.completionState),
              !hasGroupingRepairJournalEvidence(receipt)
              || isValidGroupingRepairJournal(receipt) else {
            throw PendantImportReceiptError.evidenceMismatch
        }
        return PendantImportReceiptSnapshot(
            captureID: captureID,
            bundleRelativePath: receipt.bundleRelativePath,
            peripheralIdentifier: peripheralIdentifier,
            storageState: receipt.originalStorageState,
            rangeFirstPage: receipt.rangeFirstPage,
            rangeLastPage: receipt.rangeLastPage,
            rangeCount: receipt.rangeCount,
            completionState: completionState,
            orderedSourceKeys: receipt.orderedSourceKeys,
            deletedSourceKeys: receipt.deletedSourceKeys,
            reconciliationVersion: receipt.reconciliationVersion,
            reconciliationState: receipt.reconciliationState,
            correctedSourceKeys: receipt.correctedSourceKeys,
            supersededSourceKeys: receipt.supersededSourceKeys,
            reconciliationFailureMessage: receipt.reconciliationFailureMessage,
            correctedRecordedAtMilliseconds: receipt.correctedRecordedAtMilliseconds,
            correctedDurationMilliseconds: receipt.correctedDurationMilliseconds,
            cleanupDisposition: receipt.cleanupDisposition,
            backendAccepted: backendAccepted,
            cleanupFailureStage: receipt.cleanupFailureStage,
            cleanupFailureMessage: receipt.cleanupFailureMessage,
            cleanupFailureAt: receipt.cleanupFailureAt,
            cleanupAttemptID: receipt.cleanupAttemptID.flatMap(UUID.init(uuidString:)),
            cleanupJournalRelativePath: receipt.cleanupJournalRelativePath,
            lastObservedStorageState: receipt.lastObservedStorageState,
            cleanupCompletedAt: receipt.cleanupCompletedAt,
            diagnosticPageCount: receipt.diagnosticPageCount,
            diagnosticRecordCount: receipt.diagnosticRecordCount,
            recordingRecordedAtMilliseconds: receipt.recordingRecordedAtMilliseconds,
            recordingDurationMilliseconds: receipt.recordingDurationMilliseconds,
            submissionCompletedAt: receipt.submissionCompletedAt,
            createdAt: receipt.createdAt,
            updatedAt: receipt.updatedAt
        )
    }
}

enum PendantButtonEvidenceReportExporter {
    static func verifiedReport(from bundleURL: URL) throws -> VerifiedButtonEvidenceReport? {
        let capture = try BundleVerifier().verifiedFlashCapture(bundleURL)
        guard capture.manifest.completionState == .clean else { return nil }

        let report = VerifiedButtonEvidenceReport(capture: capture)
        guard !report.candidates.isEmpty else { return nil }

        return report
    }

    static func export(_ report: VerifiedButtonEvidenceReport) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PendantButtonEvidence", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let destination = directory.appendingPathComponent(
            "\(report.captureID.uuidString.lowercased())-button-evidence.json"
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: destination, options: .atomic)
        return destination
    }

    static func export(from bundleURL: URL) throws -> URL? {
        guard let report = try verifiedReport(from: bundleURL) else { return nil }
        return try export(report)
    }
}
