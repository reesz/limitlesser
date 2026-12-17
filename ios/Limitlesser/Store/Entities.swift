import Foundation
import SwiftData

/// Local cache of a server recording (or a locally created, not-yet-synced one).
@Model
final class RecordingEntity {
    @Attribute(.unique) var id: String
    var title: String
    var createdAt: String
    var status: String
    var durationS: Double?
    var languageHint: String?
    var liveEngine: String?
    var jobsDone: Int
    var jobsTotal: Int
    var blocked: Bool
    var failed: Bool
    /// Recording created offline; server row does not exist yet.
    var isLocalOnly: Bool
    /// Relative path (inside Application Support) of the local audio file, when kept.
    var localAudioPath: String?
    var uploadedBytes: Int
    /// Consecutive sync cycles that failed to move this recording's upload
    /// forward (server unreachable or upload error). Reset on any progress.
    var uploadAutoAttempts: Int = 0
    /// Set once the auto-attempt cap is reached: the sync loop no longer
    /// touches this recording's upload chain until the user taps Upload.
    var uploadPaused: Bool = false
    /// Last ordinary outbox stage attempted: create, audio, live, or finish.
    var lastUploadStage: String?
    /// Exact persisted technical failure, safe to show in diagnostics.
    var lastUploadError: String?
    var lastUploadHTTPStatus: Int?
    var lastUploadAttemptAt: Date?
    var timelineJSON: Data?
    var timelineFetchedAt: Date?
    /// Recurring speakers heard in this recording (for browsing/filtering).
    /// Parallel arrays: ids, display names, label colors ("" = automatic).
    var speakerIDs: [String] = []
    var speakerNames: [String] = []
    var speakerColors: [String] = []
    /// Library folder this recording lives in (at most one).
    var folderID: String?
    var folderName: String?
    var folderIcon: String?
    /// Origin server ("host:port") this entity mirrors. The library shows
    /// only the active server's mirrors — a cached row must never surface
    /// on a server that cannot serve its details. nil = legacy/unstamped;
    /// claimed (or pruned) by the next successful library refresh.
    var serverKey: String?

    init(
        id: String,
        title: String,
        createdAt: String,
        status: String,
        durationS: Double? = nil,
        languageHint: String? = nil,
        liveEngine: String? = nil,
        isLocalOnly: Bool = false
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.status = status
        self.durationS = durationS
        self.languageHint = languageHint
        self.liveEngine = liveEngine
        jobsDone = 0
        jobsTotal = 0
        blocked = false
        failed = false
        self.isLocalOnly = isLocalOnly
        localAudioPath = nil
        uploadedBytes = 0
        lastUploadStage = nil
        lastUploadError = nil
        lastUploadHTTPStatus = nil
        lastUploadAttemptAt = nil
        timelineJSON = nil
        timelineFetchedAt = nil
        serverKey = nil
    }

    func apply(_ dto: RecordingDTO) {
        title = dto.title
        createdAt = dto.createdAt
        status = dto.status
        durationS = dto.durationS
        jobsDone = dto.jobsDone ?? jobsDone
        jobsTotal = dto.jobsTotal ?? jobsTotal
        blocked = dto.blocked ?? false
        failed = dto.failed ?? false
        isLocalOnly = false
        folderID = dto.folderId
        folderName = dto.folder
        folderIcon = dto.folderIcon
        // Timeline payloads don't carry speakers — keep what the list gave us.
        if let speakers = dto.speakers {
            var seen = Set<String>()
            let unique = speakers.filter { speaker in
                guard let id = speaker.speakerId, speaker.name != nil else { return false }
                return seen.insert(id).inserted
            }
            speakerIDs = unique.compactMap(\.speakerId)
            speakerNames = unique.compactMap(\.name)
            speakerColors = unique.map { $0.color ?? "" }
        }
    }
}

/// Work queued while offline, flushed in order when the server is reachable.
@Model
final class OutboxItemEntity {
    @Attribute(.unique) var id: String
    /// create | audio | live | finish | edit
    var kind: String
    var recordingID: String
    var payload: Data
    var createdAt: Date
    var attempts: Int

    init(kind: String, recordingID: String, payload: Data = Data()) {
        id = UUID().uuidString
        self.kind = kind
        self.recordingID = recordingID
        self.payload = payload
        createdAt = Date()
        attempts = 0
    }
}

/// Durable local ledger for recordings copied from retained Pendant pages.
/// Explicit Library deletion removes this fact so a later user-requested import
/// can materialize retained Pendant pages again.
@Model
final class PendantSourceEntity {
    @Attribute(.unique) var sourceKey: String
    var recordingID: String
    var backendAcceptedAt: Date?

    init(sourceKey: String, recordingID: String) {
        self.sourceKey = sourceKey
        self.recordingID = recordingID
        backendAcceptedAt = nil
    }
}

// Raw strings are a durable disk contract; keep them explicit through case renames.
// swiftformat:disable redundantRawValues
enum PendantHighlightMarkerState: String, Sendable {
    case pendingCreate = "pending_create"
    case submitted = "submitted"
    case moving = "moving"
    case pendingDelete = "pending_delete"
    case deletedByUser = "deleted_by_user"
    case conflicted = "conflicted"
}

enum PendantHighlightProjection: String, Sendable {
    case exactAudioPosition = "exact_audio_position"
    case compressedSilenceSeam = "compressed_silence_seam"
    case leadingSeam = "leading_seam"
    case trailingSeam = "trailing_seam"
}

enum PendantHighlightMoveStep: String, Sendable {
    case notStarted = "not_started"
    case oldDeleted = "old_deleted"
    case targetCreated = "target_created"
}

// swiftformat:enable redundantRawValues

@Model
final class PendantHighlightMarkerEntity {
    @Attribute(.unique) var markerKey: String = ""
    var sourceKey: String = ""
    var recordingID: String = ""
    var timeMilliseconds: Int64 = 0
    var projectionRaw: String = PendantHighlightProjection.exactAudioPosition.rawValue
    var stateRaw: String = PendantHighlightMarkerState.pendingCreate.rawValue
    var serverHighlightID: String?
    var lastTechnicalError: String?
    var updatedAt: Date = Date()
    var moveOldRecordingID: String?
    var moveTargetRecordingID: String?
    var moveOldTimeMilliseconds: Int64?
    var moveTargetTimeMilliseconds: Int64?
    var moveStepRaw: String = PendantHighlightMoveStep.notStarted.rawValue

    init(
        markerKey: String,
        sourceKey: String,
        recordingID: String,
        timeMilliseconds: Int64,
        projectionRaw: String
    ) {
        self.markerKey = markerKey
        self.sourceKey = sourceKey
        self.recordingID = recordingID
        self.timeMilliseconds = timeMilliseconds
        self.projectionRaw = projectionRaw
        stateRaw = PendantHighlightMarkerState.pendingCreate.rawValue
        serverHighlightID = nil
        lastTechnicalError = nil
        updatedAt = Date()
        moveOldRecordingID = nil
        moveTargetRecordingID = nil
        moveOldTimeMilliseconds = nil
        moveTargetTimeMilliseconds = nil
        moveStepRaw = PendantHighlightMoveStep.notStarted.rawValue
    }
}

@Model
final class PendantHighlightBackfillStateEntity {
    @Attribute(.unique) var captureID: String = ""
    var decoderVersion: Int = 0
    var recognitionRaw: String?
    var recognizedSourceKeys: [String] = []
    var recognizedRecordedAtMilliseconds: [Int64] = []
    var recognizedDurationMilliseconds: [Int64] = []
    var deletedSourceKeys: [String] = []
    var completedAt: Date?
    var lastTechnicalError: String?
    var updatedAt: Date = Date()

    init(captureID: String) {
        self.captureID = captureID
        decoderVersion = 0
        recognitionRaw = nil
        recognizedSourceKeys = []
        recognizedRecordedAtMilliseconds = []
        recognizedDurationMilliseconds = []
        deletedSourceKeys = []
        completedAt = nil
        lastTechnicalError = nil
        updatedAt = Date()
    }
}

enum StoreSupport {
    static func container(
        inMemory: Bool = false,
        storeURL: URL? = nil
    ) throws -> ModelContainer {
        let schema = Schema([
            RecordingEntity.self,
            PausedRecordingEntity.self,
            OutboxItemEntity.self,
            PendantSourceEntity.self,
            PendantImportReceiptEntity.self,
            PendantHighlightMarkerEntity.self,
            PendantHighlightBackfillStateEntity.self,
        ])
        precondition(!inMemory || storeURL == nil)
        let config = if let storeURL {
            ModelConfiguration(schema: schema, url: storeURL)
        } else {
            ModelConfiguration(schema: schema, isStoredInMemoryOnly: inMemory)
        }
        return try ModelContainer(for: schema, configurations: [config])
    }

    static func audioDirectory() -> URL {
        let base = applicationSupportDirectory()
        let dir = base.appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func applicationSupportDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }
}
