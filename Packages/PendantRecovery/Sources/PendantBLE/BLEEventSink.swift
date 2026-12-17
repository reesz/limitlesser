import PendantCapture
import PendantProtocol

public protocol BLEEventSink: Sendable {
    func journal(_ event: BLEJournalEvent) async throws

    /// Prepares durable capture state for the exact validated storage range before download mode.
    func prepareFlashDrain(storageState: StorageState) async throws

    func persist(page: FlashPage) async throws -> PageCommit

    func acknowledgementDecision(
        mode: AcknowledgementMode,
        manualThrough: Int?
    ) async -> AcknowledgementDecision

    func markAcknowledgementSent(upToIndex: Int) async throws
}
