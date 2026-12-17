import Foundation
import PendantCapture
import PendantProtocol
import SwiftData

struct PendantGroupingRepairPreview: Sendable, Equatable {
    let captureID: UUID
    let originalCount: Int
    let correctedCount: Int
}

private struct PendantGroupingReceiptEvidence: Sendable {
    let captureID: UUID
    let peripheralIdentifier: UUID
    let storageState: StorageState
    let range: StoragePageRange
    let originalSourceKeys: [String]
}

private struct PreparedPendantGroupingRepair: Sendable {
    let preview: PendantGroupingRepairPreview
    let recordings: [VerifiedPendantRecording]
}

@MainActor
final class PendantImportReconciliationCoordinator {
    private let receiptStore: PendantImportReceiptStore
    private let sync: SyncEngine
    private var activeCaptureIDs = Set<String>()

    init(receiptStore: PendantImportReceiptStore, sync: SyncEngine) {
        self.receiptStore = receiptStore
        self.sync = sync
    }

    func preview(captureID: String) async -> PendantGroupingRepairPreview? {
        guard let prepared = try? await prepare(captureID: captureID) else { return nil }
        return prepared.preview
    }

    func repair(captureID: String) async {
        guard let captureID = UUID(uuidString: captureID) else { return }
        let key = captureID.uuidString.lowercased()
        guard activeCaptureIDs.insert(key).inserted else { return }
        defer { activeCaptureIDs.remove(key) }

        do {
            let repairState: (Int?, PendantGroupingReconciliationState?) = try {
                let context = try modelContext()
                let current = try receipt(in: context, captureID: captureID)
                guard !PendantImportReceiptStore.hasGroupingRepairJournalEvidence(current)
                    || PendantImportReceiptStore.isValidGroupingRepairJournal(current) else {
                    throw PendantImportReceiptError.evidenceMismatch
                }
                return (current.reconciliationVersion, current.reconciliationState)
            }()
            switch repairState {
            case (nil, nil):
                let prepared = try await prepare(captureID: captureID.uuidString)
                try PendantImportReceiptStore.beginGroupingRepair(
                    captureID: captureID,
                    correctedSourceKeys: prepared.recordings.map(\.sourceKey),
                    correctedRecordedAtMilliseconds: prepared.recordings.map(\.recordedAtMilliseconds),
                    correctedDurationMilliseconds: prepared.recordings.map {
                        Int64(clamping: $0.durationMilliseconds)
                    },
                    in: modelContext()
                )
                try await resumeRegistration(captureID: captureID)
            case (1, .failed):
                let prepared = try await prepare(captureID: captureID.uuidString)
                let refreshed = try receipt(in: modelContext(), captureID: captureID)
                guard refreshed.deletedSourceKeys.isEmpty,
                      journalMatches(refreshed, prepared: prepared) else {
                    throw PendantImportReceiptError.evidenceMismatch
                }
                try PendantImportReceiptStore.updateGroupingRepair(
                    captureID: captureID,
                    state: .registering,
                    in: modelContext()
                )
                try await resumeRegistration(captureID: captureID)
            case (1, .registering), (1, .awaitingAcceptance), (1, .retiringSuperseded):
                try await resumeRepair(captureID: captureID)
            case (1, .completed):
                return
            default:
                throw PendantImportReceiptError.evidenceMismatch
            }
        } catch {
            recordFailure(captureID: captureID, error: error)
        }
    }

    func resumePendingRepairs() async {
        guard let context = sync.context,
              let pending = try? PendantImportReceiptStore.pendingGroupingRepairs(in: context) else {
            return
        }
        for captureID in pending {
            let key = captureID.uuidString.lowercased()
            guard activeCaptureIDs.insert(key).inserted else { continue }
            await resumeRepair(captureID: captureID)
            activeCaptureIDs.remove(key)
        }
    }

    private func resumeRepair(captureID: UUID) async {
        do {
            let currentReceipt = try receipt(in: modelContext(), captureID: captureID)
            guard PendantImportReceiptStore.isValidGroupingRepairJournal(currentReceipt) else {
                throw PendantImportReceiptError.evidenceMismatch
            }
            switch currentReceipt.reconciliationState {
            case .registering:
                try await resumeRegistration(captureID: captureID)
            case .awaitingAcceptance, .retiringSuperseded:
                try await continueRepair(captureID: captureID)
            case .failed, .completed, nil:
                return
            }
        } catch {
            recordFailure(captureID: captureID, error: error)
        }
    }

    private func resumeRegistration(captureID: UUID) async throws {
        let prepared = try await prepare(captureID: captureID.uuidString)
        let encoded = try await Task.detached(priority: .utility) {
            try prepared.recordings.map { try PendantRecordingAudioEncoder().encode($0) }
        }.value
        try validateRepair(
            captureID: captureID,
            prepared: prepared,
            allowedStates: [.registering]
        )
        for recording in encoded {
            try validateRepair(
                captureID: captureID,
                prepared: prepared,
                allowedStates: [.registering]
            )
            _ = try await sync.registerPendantRecording(recording)
            try validateRepair(
                captureID: captureID,
                prepared: prepared,
                allowedStates: [.registering]
            )
        }
        try PendantImportReceiptStore.updateGroupingRepair(
            captureID: captureID,
            state: .awaitingAcceptance,
            in: modelContext()
        )
        try await continueRepair(captureID: captureID)
    }

    private func continueRepair(captureID: UUID) async throws {
        let prepared = try await prepare(captureID: captureID.uuidString)
        let encoded = try await Task.detached(priority: .utility) {
            try prepared.recordings.map { try PendantRecordingAudioEncoder().encode($0) }
        }.value
        try validateRepair(
            captureID: captureID,
            prepared: prepared,
            allowedStates: [.awaitingAcceptance, .retiringSuperseded]
        )
        for recording in encoded {
            try validateRepair(
                captureID: captureID,
                prepared: prepared,
                allowedStates: [.awaitingAcceptance, .retiringSuperseded]
            )
            _ = try await sync.registerPendantRecording(recording)
            try validateRepair(
                captureID: captureID,
                prepared: prepared,
                allowedStates: [.awaitingAcceptance, .retiringSuperseded]
            )
        }
        let expectedMarkerKeys = Set(encoded.flatMap { $0.highlights.map(\.markerKey) })
        guard try sync.pendantHighlightsAreSettled(markerKeys: expectedMarkerKeys) else {
            return
        }

        let context = try modelContext()
        let currentReceipt = try receipt(in: context, captureID: captureID)
        guard currentReceipt.deletedSourceKeys.isEmpty else {
            throw PendantImportReceiptError.deletedRecordingIntent
        }
        guard PendantImportReceiptStore.isValidGroupingRepairJournal(currentReceipt) else {
            throw PendantImportReceiptError.evidenceMismatch
        }
        let correctedSourceKeys = currentReceipt.correctedSourceKeys
        let supersededSourceKeys = currentReceipt.supersededSourceKeys
        switch currentReceipt.reconciliationState {
        case .awaitingAcceptance:
            guard try PendantImportReceiptStore.correctedSourcesAreAccepted(
                correctedSourceKeys,
                in: context
            ) else {
                return
            }
            for sourceKey in correctedSourceKeys {
                try await sync.ensurePendantFolder(sourceKey: sourceKey)
            }
            guard try PendantImportReceiptStore.correctedSourcesAreAccepted(
                correctedSourceKeys,
                in: modelContext()
            ), try sync.pendantHighlightsAreSettled(markerKeys: expectedMarkerKeys)
            else {
                return
            }
            try PendantImportReceiptStore.updateGroupingRepair(
                captureID: captureID,
                state: .retiringSuperseded,
                in: modelContext()
            )
        case .retiringSuperseded:
            guard try PendantImportReceiptStore.correctedSourcesAreAccepted(
                correctedSourceKeys,
                in: context
            ), try sync.pendantHighlightsAreSettled(markerKeys: expectedMarkerKeys) else {
                return
            }
        case .registering, .failed, .completed, nil:
            throw PendantImportReceiptError.evidenceMismatch
        }

        for sourceKey in supersededSourceKeys {
            try await sync.retirePendantRecordingForReconciliation(sourceKey: sourceKey)
        }
        let refreshedContext = try modelContext()
        let refreshed = try receipt(in: refreshedContext, captureID: captureID)
        guard refreshed.deletedSourceKeys.isEmpty else {
            throw PendantImportReceiptError.deletedRecordingIntent
        }
        guard PendantImportReceiptStore.isValidGroupingRepairJournal(refreshed),
              refreshed.reconciliationState == .retiringSuperseded,
              try PendantImportReceiptStore.correctedSourcesAreAccepted(
                  refreshed.correctedSourceKeys,
                  in: refreshedContext
              ), try sync.pendantHighlightsAreSettled(markerKeys: expectedMarkerKeys) else {
            throw PendantImportReceiptError.evidenceMismatch
        }
        let liveSources = try refreshedContext.fetch(FetchDescriptor<PendantSourceEntity>())
        let remaining = Set(liveSources.map(\.sourceKey))
            .intersection(refreshed.supersededSourceKeys)
        guard remaining.isEmpty else { return }
        try PendantImportReceiptStore.updateGroupingRepair(
            captureID: captureID,
            state: .completed,
            in: refreshedContext
        )
    }

    private func journalMatches(
        _ receipt: PendantImportReceiptEntity,
        prepared: PreparedPendantGroupingRepair
    ) -> Bool {
        PendantImportReceiptStore.isValidGroupingRepairJournal(receipt)
            && receipt.correctedSourceKeys == prepared.recordings.map(\.sourceKey)
            && receipt.correctedRecordedAtMilliseconds
            == prepared.recordings.map(\.recordedAtMilliseconds)
            && receipt.correctedDurationMilliseconds == prepared.recordings.map {
                Int64(clamping: $0.durationMilliseconds)
            }
    }

    private func validateRepair(
        captureID: UUID,
        prepared: PreparedPendantGroupingRepair,
        allowedStates: [PendantGroupingReconciliationState]
    ) throws {
        let current = try receipt(in: modelContext(), captureID: captureID)
        guard current.deletedSourceKeys.isEmpty else {
            throw PendantImportReceiptError.deletedRecordingIntent
        }
        guard PendantImportReceiptStore.isValidGroupingRepairJournal(current),
              let state = current.reconciliationState,
              allowedStates.contains(state),
              journalMatches(current, prepared: prepared) else {
            throw PendantImportReceiptError.evidenceMismatch
        }
    }

    private func prepare(captureID: String) async throws -> PreparedPendantGroupingRepair {
        let normalizedID = captureID.lowercased()
        let receipt = try receiptEvidence(captureID: normalizedID)
        guard receipt.captureID.uuidString.lowercased() == normalizedID,
              let bundleURL = try receiptStore.resolvedBundleURL(captureID: normalizedID) else {
            throw PendantImportReceiptError.missingReceipt
        }
        return try await Task.detached(priority: .utility) {
            let capture = try BundleVerifier().verifiedFlashCapture(bundleURL)
            guard capture.manifest.captureID == receipt.captureID,
                  capture.manifest.completionState == .clean,
                  capture.manifest.warnings.isEmpty,
                  capture.manifest.metadata.peripheralIdentifier == receipt.peripheralIdentifier,
                  capture.storageStatusEvidence.first == receipt.storageState,
                  capture.manifest.metadata.expectedOldestPage == receipt.range.firstPage,
                  capture.manifest.metadata.expectedStorageSession
                  == receipt.storageState.currentStorageSession,
                  capture.pages.count == receipt.range.count,
                  capture.pages.enumerated().allSatisfy({ offset, page in
                      page.key.index == receipt.range.firstPage + offset
                  }) else {
                throw PendantImportReceiptError.evidenceMismatch
            }
            let extractor = RecordingSessionExtractor()
            _ = try extractor.extract(
                capture,
                matchingOrderedSourceKeys: receipt.originalSourceKeys
            )
            let recordings = try extractor.extract(
                capture,
                grouping: .physicalSessionsV2
            )
            let correctedSourceKeys = recordings.map(\.sourceKey)
            let correctedRecordedAtMilliseconds = recordings.map(\.recordedAtMilliseconds)
            let correctedDurationMilliseconds = recordings.map {
                Int64(clamping: $0.durationMilliseconds)
            }
            let corrected = Set(correctedSourceKeys)
            let supersededSourceKeys = receipt.originalSourceKeys.filter {
                !corrected.contains($0)
            }
            guard await PendantImportReceiptStore.isValidGroupingRepairPlan(
                originalSourceKeys: receipt.originalSourceKeys,
                correctedSourceKeys: correctedSourceKeys,
                supersededSourceKeys: supersededSourceKeys,
                correctedRecordedAtMilliseconds: correctedRecordedAtMilliseconds,
                correctedDurationMilliseconds: correctedDurationMilliseconds
            ) else {
                throw PendantImportReceiptError.evidenceMismatch
            }
            return PreparedPendantGroupingRepair(
                preview: PendantGroupingRepairPreview(
                    captureID: receipt.captureID,
                    originalCount: receipt.originalSourceKeys.count,
                    correctedCount: correctedSourceKeys.count
                ),
                recordings: recordings
            )
        }.value
    }

    private func receiptEvidence(captureID: String) throws -> PendantGroupingReceiptEvidence {
        guard let receipt = try receiptStore.receipt(captureID: UUID(uuidString: captureID) ?? UUID()),
              let receiptID = UUID(uuidString: receipt.captureID),
              let peripheral = UUID(uuidString: receipt.peripheralIdentifier) else {
            throw PendantImportReceiptError.missingReceipt
        }
        if PendantImportReceiptStore.hasGroupingRepairJournalEvidence(receipt) {
            guard receipt.deletedSourceKeys.isEmpty else {
                throw PendantImportReceiptError.deletedRecordingIntent
            }
            guard PendantImportReceiptStore.isValidGroupingRepairJournal(receipt) else {
                throw PendantImportReceiptError.evidenceMismatch
            }
        } else {
            guard receipt.deletedSourceKeys.isEmpty else {
                throw PendantImportReceiptError.deletedRecordingIntent
            }
            guard receipt.submissionCompletedAt != nil,
                  try receiptStore.isReadyForGroupingRepair(captureID: receiptID) else {
                throw PendantImportReceiptError.evidenceMismatch
            }
        }
        return try PendantGroupingReceiptEvidence(
            captureID: receiptID,
            peripheralIdentifier: peripheral,
            storageState: receipt.originalStorageState,
            range: StoragePageRange(resolving: receipt.originalStorageState),
            originalSourceKeys: receipt.orderedSourceKeys
        )
    }

    private func modelContext() throws -> ModelContext {
        guard let context = sync.context else {
            throw PendantRecordingRegistrationError.storeUnavailable
        }
        return context
    }

    private func receipt(in context: ModelContext, captureID: UUID) throws -> PendantImportReceiptEntity {
        let value = captureID.uuidString.lowercased()
        let descriptor = FetchDescriptor<PendantImportReceiptEntity>(
            predicate: #Predicate { $0.captureID == value }
        )
        guard let receipt = try context.fetch(descriptor).first else {
            throw PendantImportReceiptError.missingReceipt
        }
        return receipt
    }

    private func recordFailure(captureID: UUID, error: Error) {
        guard let context = sync.context else { return }
        try? PendantImportReceiptStore.updateGroupingRepair(
            captureID: captureID,
            state: .failed,
            failureMessage: error.localizedDescription,
            in: context
        )
    }
}
