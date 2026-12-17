import Foundation
import PendantCapture
import PendantProtocol

enum PendantHighlightBackfillRecognition: String, Sendable {
    case matchingReceiptGrouping = "matching_receipt_grouping"
    case recoveredPhysicalSessionsV2 = "recovered_physical_sessions_v2"
    case noRecordings = "no_recordings"
}

struct PendantHighlightBackfillDecodedCapture: Sendable {
    let recordings: [EncodedPendantRecording]
    let recognition: PendantHighlightBackfillRecognition
}

enum PendantHighlightBackfillError: Error, Equatable {
    case missingBundle
    case receiptEvidenceMismatch
    case sourceMappingMissing(String)
    case duplicateSourceKey(String)
    case duplicateMarkerKey(String)
    case incompletePhysicalBoundaryEvidence
    case audioWithoutRecording
}

@MainActor
final class PendantHighlightBackfillCoordinator {
    static let decoderVersion = 1

    typealias Decoder = @Sendable (
        URL,
        PendantImportReceiptSnapshot
    ) async throws -> PendantHighlightBackfillDecodedCapture

    private let receiptStore: PendantImportReceiptStore
    private let sync: SyncEngine
    private let activeImportStore: any PendantActiveImportStoring
    private let decoder: Decoder
    private var activeCaptureIDs = Set<String>()

    init(
        receiptStore: PendantImportReceiptStore,
        sync: SyncEngine,
        activeImportStore: any PendantActiveImportStoring,
        decoder: Decoder? = nil
    ) {
        self.receiptStore = receiptStore
        self.sync = sync
        self.activeImportStore = activeImportStore
        self.decoder = decoder ?? Self.decodeRetainedCapture
    }

    func resumePendingBackfills() async {
        guard await activeImportIsAbsent() else { return }
        guard let receipts = try? receiptStore.allSnapshots() else { return }
        for receipt in receipts {
            guard await activeImportIsAbsent() else { return }
            guard !sync.isPendantHighlightBackfillCurrent(
                captureID: receipt.captureID,
                decoderVersion: Self.decoderVersion
            ) else { continue }
            let key = receipt.captureID.uuidString.lowercased()
            guard activeCaptureIDs.insert(key).inserted else { continue }
            await backfill(receipt)
            activeCaptureIDs.remove(key)
        }
    }

    private func backfill(_ receipt: PendantImportReceiptSnapshot) async {
        do {
            guard receipt.completionState == .clean,
                  receipt.submissionCompletedAt != nil,
                  let bundleURL = try receiptStore.resolvedBundleURL(
                      captureID: receipt.captureID.uuidString
                  ) else {
                throw PendantHighlightBackfillError.missingBundle
            }
            let decoded = try await decoder(bundleURL, receipt)
            guard await activeImportIsAbsent() else { return }
            switch decoded.recognition {
            case .matchingReceiptGrouping:
                guard !receipt.orderedSourceKeys.isEmpty else {
                    throw PendantHighlightBackfillError.receiptEvidenceMismatch
                }
                try sync.completePendantHighlightBackfill(
                    captureID: receipt.captureID,
                    recordings: decoded.recordings,
                    recognition: decoded.recognition,
                    expectedReceiptSourceKeys: receipt.orderedSourceKeys,
                    deletedSourceKeys: Set(receipt.deletedSourceKeys),
                    decoderVersion: Self.decoderVersion
                )
            case .recoveredPhysicalSessionsV2:
                guard receipt.orderedSourceKeys.isEmpty,
                      receipt.deletedSourceKeys.isEmpty,
                      !decoded.recordings.isEmpty else {
                    throw PendantHighlightBackfillError.receiptEvidenceMismatch
                }
                try await sync.recoverZeroSourcePendantRecordings(
                    captureID: receipt.captureID,
                    recordings: decoded.recordings,
                    decoderVersion: Self.decoderVersion,
                    commitAllowed: { [activeImportStore] in
                        do {
                            return try await activeImportStore.load() == nil
                        } catch {
                            return false
                        }
                    }
                )
            case .noRecordings:
                guard decoded.recordings.isEmpty else {
                    throw PendantHighlightBackfillError.receiptEvidenceMismatch
                }
                try sync.completePendantHighlightBackfill(
                    captureID: receipt.captureID,
                    recordings: [],
                    recognition: .noRecordings,
                    expectedReceiptSourceKeys: receipt.orderedSourceKeys,
                    deletedSourceKeys: Set(receipt.deletedSourceKeys),
                    decoderVersion: Self.decoderVersion
                )
            }
        } catch {
            sync.recordPendantHighlightBackfillFailure(
                captureID: receipt.captureID,
                attemptedDecoderVersion: Self.decoderVersion,
                error: error
            )
        }
    }

    private func activeImportIsAbsent() async -> Bool {
        do {
            return try await activeImportStore.load() == nil
        } catch {
            return false
        }
    }

    private static func decodeRetainedCapture(
        bundleURL: URL,
        receipt: PendantImportReceiptSnapshot
    ) async throws -> PendantHighlightBackfillDecodedCapture {
        try await Task.detached(priority: .utility) {
            let capture = try BundleVerifier().verifiedFlashCapture(bundleURL)
            guard capture.manifest.captureID == receipt.captureID,
                  capture.manifest.completionState == .clean,
                  capture.manifest.warnings.isEmpty,
                  capture.manifest.metadata.peripheralIdentifier
                  == receipt.peripheralIdentifier,
                  capture.storageStatusEvidence.first == receipt.storageState,
                  capture.manifest.metadata.expectedOldestPage
                  == receipt.rangeFirstPage,
                  capture.manifest.metadata.expectedStorageSession
                  == receipt.storageState.currentStorageSession,
                  capture.pages.count == receipt.rangeCount,
                  capture.pages.enumerated().allSatisfy({ offset, page in
                      page.key.index == receipt.rangeFirstPage + offset
                  }) else {
                throw PendantHighlightBackfillError.receiptEvidenceMismatch
            }

            let extractor = RecordingSessionExtractor()
            let verified: [VerifiedPendantRecording]
            let recognition: PendantHighlightBackfillRecognition
            if receipt.orderedSourceKeys.isEmpty {
                guard receipt.deletedSourceKeys.isEmpty else {
                    throw PendantHighlightBackfillError.receiptEvidenceMismatch
                }
                verified = try extractor.extract(capture, grouping: .physicalSessionsV2)
                let hasAudio = capture.pages.contains { !$0.opusPackets.isEmpty }
                if verified.isEmpty {
                    guard !hasAudio else {
                        throw PendantHighlightBackfillError.audioWithoutRecording
                    }
                    recognition = .noRecordings
                } else {
                    let legacy = try extractor.extract(
                        capture,
                        grouping: .completedVADChunksV1
                    )
                    guard hasCompletePhysicalCoverage(
                        capture.pages,
                        legacyPacketCount: legacy.reduce(0) { $0 + $1.packetCount },
                        recoveredPacketCount: verified.reduce(0) { $0 + $1.packetCount }
                    ) else {
                        throw PendantHighlightBackfillError.incompletePhysicalBoundaryEvidence
                    }
                    recognition = .recoveredPhysicalSessionsV2
                }
            } else {
                let grouping = try extractor.extract(
                    capture,
                    matchingOrderedSourceKeys: receipt.orderedSourceKeys
                )
                verified = grouping.recordings
                recognition = .matchingReceiptGrouping
            }
            let encoded = try verified.map { try PendantRecordingAudioEncoder().encode($0) }
            return PendantHighlightBackfillDecodedCapture(
                recordings: encoded,
                recognition: recognition
            )
        }.value
    }

    nonisolated static func hasCompletePhysicalCoverage(
        _ pages: [VerifiedFlashPage],
        legacyPacketCount: Int? = nil,
        recoveredPacketCount: Int? = nil
    ) -> Bool {
        var active = false
        var sawCompleteRange = false
        for page in pages {
            var cursor = 0
            let boundaries = page.boundaries.filter {
                $0.kind == .startPhysicalRecording || $0.kind == .stopPhysicalRecording
            }
            for boundary in boundaries {
                guard boundary.frameOffset >= cursor,
                      boundary.frameOffset <= page.opusPackets.count else {
                    return false
                }
                switch boundary.kind {
                case .startPhysicalRecording:
                    guard !active else { return false }
                    active = true
                case .stopPhysicalRecording:
                    guard active else { return false }
                    active = false
                    sawCompleteRange = true
                case .startRecording, .stopRecording, .startSession, .stopSession:
                    return false
                }
                cursor = boundary.frameOffset
            }
        }
        guard sawCompleteRange, !active else { return false }
        if let legacyPacketCount, let recoveredPacketCount {
            return legacyPacketCount == recoveredPacketCount
        }
        return legacyPacketCount == nil && recoveredPacketCount == nil
    }
}
