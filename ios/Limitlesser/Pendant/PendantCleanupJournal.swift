import Foundation
import PendantBLE
import PendantCapture
import PendantProtocol

enum PendantCleanupJournalError: Error, LocalizedError {
    case couldNotCreateFile
    case unsupportedDrainOperation

    var errorDescription: String? {
        switch self {
        case .couldNotCreateFile:
            String(localized: "Could not create the Pendant cleanup journal.")
        case .unsupportedDrainOperation:
            String(localized: "A flash-drain operation was requested through the cleanup-only journal.")
        }
    }
}

struct PendantCleanupJournalHandle: Sendable {
    let eventSink: any BLEEventSink
    let relativePath: String
}

struct PendantCleanupJournalFactory: Sendable {
    private let applicationSupportDirectory: URL

    init(applicationSupportDirectory: URL = StoreSupport.applicationSupportDirectory()) {
        self.applicationSupportDirectory = applicationSupportDirectory.standardizedFileURL
    }

    func makeJournal(attemptID: UUID) throws -> PendantCleanupJournalHandle {
        let directoryName = "PendantCleanupAttempts"
        let directory = applicationSupportDirectory.appendingPathComponent(
            directoryName,
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let fileName = "\(attemptID.uuidString.lowercased()).ndjson"
        let fileURL = directory.appendingPathComponent(fileName)
        guard FileManager.default.createFile(atPath: fileURL.path, contents: nil) else {
            throw PendantCleanupJournalError.couldNotCreateFile
        }
        return try PendantCleanupJournalHandle(
            eventSink: PendantCleanupJournal(fileURL: fileURL),
            relativePath: "\(directoryName)/\(fileName)"
        )
    }
}

/// Append-only cleanup-attempt evidence. Payload bytes are removed before the event is
/// encoded, and every accepted event is synchronized before the caller continues.
private actor PendantCleanupJournal: BLEEventSink {
    private let fileHandle: FileHandle
    private let encoder = JSONEncoder()

    init(fileURL: URL) throws {
        fileHandle = try FileHandle(forWritingTo: fileURL)
        try fileHandle.seekToEnd()
    }

    func journal(_ event: BLEJournalEvent) async throws {
        let sanitized = BLEJournalEvent(
            sequence: event.sequence,
            kind: event.kind,
            monotonicNanoseconds: event.monotonicNanoseconds,
            wallMilliseconds: event.wallMilliseconds,
            peripheralIdentifier: event.peripheralIdentifier,
            characteristicUUID: event.characteristicUUID,
            payload: nil,
            message: event.message,
            metadata: event.metadata
        )
        var line = try encoder.encode(sanitized)
        line.append(0x0A)
        try fileHandle.write(contentsOf: line)
        try fileHandle.synchronize()
    }

    func prepareFlashDrain(storageState _: StorageState) async throws {
        throw PendantCleanupJournalError.unsupportedDrainOperation
    }

    func persist(page _: FlashPage) async throws -> PageCommit {
        throw PendantCleanupJournalError.unsupportedDrainOperation
    }

    func acknowledgementDecision(
        mode _: AcknowledgementMode,
        manualThrough _: Int?
    ) async -> AcknowledgementDecision {
        .none(reason: "cleanup-only event journal") // i18n-exempt
    }

    func markAcknowledgementSent(upToIndex _: Int) async throws {}
}
