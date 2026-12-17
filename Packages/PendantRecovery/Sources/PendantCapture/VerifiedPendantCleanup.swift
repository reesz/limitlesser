import Foundation
import PendantProtocol

public enum VerifiedPendantCleanupAuthorizationError: Error, Equatable, Sendable {
    case captureNotClean(CaptureCompletionState)
    case captureHasWarnings
    case missingPeripheralIdentifier
    case invalidOriginalStorageState
    case emptyPageRange
    case storageEvidenceMismatch
    case emptySourceKeys
    case emptySourceKeysWithOpusPackets
    case duplicateSourceKey(String)
}

/// Immutable evidence that one exact cumulative page acknowledgement is safe to issue.
/// Product code can receive this value from ``BundleVerifier`` but cannot manufacture it.
public struct VerifiedPendantCleanupAuthorization: Sendable {
    public let captureID: UUID
    public let peripheralIdentifier: UUID
    public let originalStorageState: StorageState
    public let resolvedPageRange: StoragePageRange
    public let orderedSourceKeys: [String]
    public let receiptGroupingVersion: PendantRecordingGroupingVersion
    public let currentOrderedSourceKeys: [String]

    package init(
        captureID: UUID,
        peripheralIdentifier: UUID,
        originalStorageState: StorageState,
        resolvedPageRange: StoragePageRange,
        orderedSourceKeys: [String],
        receiptGroupingVersion: PendantRecordingGroupingVersion,
        currentOrderedSourceKeys: [String]
    ) {
        self.captureID = captureID
        self.peripheralIdentifier = peripheralIdentifier
        self.originalStorageState = originalStorageState
        self.resolvedPageRange = resolvedPageRange
        self.orderedSourceKeys = orderedSourceKeys
        self.receiptGroupingVersion = receiptGroupingVersion
        self.currentOrderedSourceKeys = currentOrderedSourceKeys
    }
}
