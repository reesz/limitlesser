import Foundation
import Observation
import PendantCapture
import SwiftData
#if canImport(Darwin)
    import Darwin
#endif

enum PendantRecordingRegistrationResult: Equatable {
    case registered(recordingID: String)
    case alreadyRegistered(recordingID: String)
}

enum PendantRecordingRegistrationError: Error, Equatable {
    case storeUnavailable
    case invalidSourceKey
    case audioDigestMismatch
    case existingAudioMismatch
    case unsupportedPlatform
}

enum RecordingDeletionError: Error, Equatable, LocalizedError {
    case groupingRepairInProgress
    case invalidLocalAudioPath

    var errorDescription: String? {
        switch self {
        case .groupingRepairInProgress:
            String(
                localized: "Grouping repair is in progress. Wait for it to finish, then delete the corrected recording."
            )
        case .invalidLocalAudioPath:
            String(localized: "The local audio reference is outside the app-owned recordings directory.")
        }
    }
}

private enum OutboxProcessingError: Error, LocalizedError {
    case missingRecording(String)
    case missingAudio(String)
    case invalidAudioFile(String)
    case truncatedAudio(String, uploadedBytes: Int, fileSize: Int)
    case incompleteAudioUpload(String, expected: Int, received: Int)
    case unknownKind(String)

    var errorDescription: String? {
        switch self {
        case let .missingRecording(id): String(localized: "Missing local recording \(id).")
        case let .missingAudio(id): String(localized: "Missing local audio reference for \(id).")
        case let .invalidAudioFile(id): String(localized: "Local audio for \(id) is missing or empty.")
        case let .truncatedAudio(id, uploadedBytes, fileSize):
            String(
                localized: "Local audio for \(id) is only \(fileSize) bytes after \(uploadedBytes) bytes were uploaded."
            )
        case let .incompleteAudioUpload(id, expected, received):
            String(localized: "Mac accepted \(received) of \(expected) audio bytes for \(id).")
        case let .unknownKind(kind): String(localized: "Unknown queued upload stage \(kind).")
        }
    }
}

private enum PendantHighlightSyncError: Error, LocalizedError {
    case invalidMarkerKey
    case invalidMarkerState(String)
    case invalidMoveJournal(String)
    case missingMarkerWork(String)
    case mismatchedCreateResponse(String)
    case conflictedMarker(String)

    var errorDescription: String? {
        switch self {
        case .invalidMarkerKey:
            String(localized: "Queued Pendant highlight work has no valid marker identifier.")
        case let .invalidMarkerState(state):
            String(localized: "Pendant highlight has an unknown sync state: \(state).")
        case let .invalidMoveJournal(markerKey):
            String(localized: "Pendant highlight \(markerKey) has an incomplete move journal.")
        case let .missingMarkerWork(markerKey):
            String(localized: "Pendant highlight \(markerKey) has no queued sync work.")
        case let .mismatchedCreateResponse(markerKey):
            String(localized: "Mac returned the wrong identifier for Pendant highlight \(markerKey).")
        case let .conflictedMarker(markerKey):
            "Pendant highlight \(markerKey) has a terminal sync conflict." // i18n-exempt: technical diagnostics
        }
    }
}

protocol PendantAudioPublishing: Sendable {
    func publish(_ recording: EncodedPendantRecording) async throws -> String
}

private actor FilePendantAudioPublisher: PendantAudioPublishing {
    private let audioDirectory: URL

    init(audioDirectory: URL) {
        self.audioDirectory = audioDirectory
    }

    func publish(_ recording: EncodedPendantRecording) async throws -> String {
        guard isLowercaseSHA256(recording.sourceKey) else {
            throw PendantRecordingRegistrationError.invalidSourceKey
        }
        guard isLowercaseSHA256(recording.audioSHA256),
              Digest.sha256(recording.oggOpus).hexString == recording.audioSHA256 else {
            throw PendantRecordingRegistrationError.audioDigestMismatch
        }

        try FileManager.default.createDirectory(
            at: audioDirectory,
            withIntermediateDirectories: true
        )
        let relativeAudioPath = "pendant-\(recording.sourceKey).ogg"
        let destination = audioDirectory.appendingPathComponent(relativeAudioPath)
        if FileManager.default.fileExists(atPath: destination.path) {
            try requireMatchingAudio(at: destination, sha256: recording.audioSHA256)
        } else if try !publishAudioExclusively(recording.oggOpus, to: destination) {
            // Another process may have won after the existence check.
            try requireMatchingAudio(at: destination, sha256: recording.audioSHA256)
        }
        return relativeAudioPath
    }

    private func requireMatchingAudio(at url: URL, sha256: String) throws {
        guard try Digest.sha256(contentsOf: url).hexString == sha256 else {
            throw PendantRecordingRegistrationError.existingAudioMismatch
        }
    }

    /// Writes in the destination directory, then performs an exclusive atomic rename.
    /// Returns false only when another file already occupies the destination.
    private func publishAudioExclusively(_ data: Data, to destination: URL) throws -> Bool {
        #if canImport(Darwin)
            let staging = destination.deletingLastPathComponent().appendingPathComponent(
                ".\(destination.lastPathComponent).\(UUID().uuidString).partial"
            )
            defer { try? FileManager.default.removeItem(at: staging) }
            try data.write(to: staging, options: .withoutOverwriting)
            let handle = try FileHandle(forWritingTo: staging)
            defer { try? handle.close() }
            try handle.synchronize()

            let result = staging.path.withCString { stagingPath in
                destination.path.withCString { destinationPath in
                    renameatx_np(
                        AT_FDCWD,
                        stagingPath,
                        AT_FDCWD,
                        destinationPath,
                        UInt32(RENAME_EXCL)
                    )
                }
            }
            guard result == 0 else {
                if errno == EEXIST {
                    return false
                }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try synchronizeDirectory(destination.deletingLastPathComponent())
            return true
        #else
            throw PendantRecordingRegistrationError.unsupportedPlatform
        #endif
    }

    private func synchronizeDirectory(_ directory: URL) throws {
        #if canImport(Darwin)
            let descriptor = directory.path.withCString {
                open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            }
            guard descriptor >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            defer { close(descriptor) }
            guard fsync(descriptor) == 0 || errno == EINVAL || errno == ENOTSUP else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        #else
            throw PendantRecordingRegistrationError.unsupportedPlatform
        #endif
    }
}

private func isLowercaseSHA256(_ value: String) -> Bool {
    value.utf8.count == 64 && value.utf8.allSatisfy { byte in
        (48 ... 57).contains(byte) || (97 ... 102).contains(byte)
    }
}

@MainActor
struct EventsSocketEndpoint: Equatable {
    let serverKey: String
    let url: URL
}

@MainActor
final class EventsSocketOwner {
    private(set) var current: EventsSocket?
    private(set) var endpoint: EventsSocketEndpoint?

    func owns(_ desiredEndpoint: EventsSocketEndpoint) -> Bool {
        current != nil && endpoint == desiredEndpoint
    }

    func install(_ socket: EventsSocket, endpoint: EventsSocketEndpoint) {
        current = socket
        self.endpoint = endpoint
    }

    func clear() {
        current = nil
        endpoint = nil
    }

    func handleClose(from socket: EventsSocket) {
        guard current === socket else { return }
        clear()
    }
}

private struct ServerRequestOrigin: Equatable {
    let serverKey: String
    let baseURL: URL

    init(config: ServerConfig) {
        serverKey = config.activeServerKey
        baseURL = config.baseURL
    }

    func isCurrent(in config: ServerConfig) -> Bool {
        self == ServerRequestOrigin(config: config)
    }
}

private struct TimelineFetchKey: Hashable {
    let serverKey: String
    let recordingID: String
}

/// Keeps the local cache in sync with the Mac server and drains the offline outbox.
/// Sync is one-directional each way: uploads (audio, live transcript, edits) go up,
/// results (library, timelines) come down. Conflicts resolve last-write-wins server-side.
@Observable @MainActor
final class SyncEngine {
    var processingActivityRefresh: (@MainActor () async -> Void)?
    var pendantCleanupEligibilityHandler: (@MainActor () -> Void)?
    var pendantGroupingReconciliationHandler: (@MainActor () -> Void)?
    private(set) var serverReachable = false
    /// Last timeline-fetch failure per recording id — shown by the session
    /// placeholder so "Details unavailable" always names its actual cause.
    private(set) var timelineFetchErrors: [String: String] = [:]
    /// True when the server rejected this device's account key (401) on the last
    /// recordings refresh — distinct from `serverReachable`, which only tracks
    /// whether the host answered at all.
    private(set) var authRejected = false
    private(set) var lastSyncAt: Date?
    /// False until the first sync attempt finished — the library shows a
    /// loading state instead of a premature "no recordings" empty state.
    private(set) var initialLoadComplete = false
    var simulateOffline = false {
        didSet {
            if !simulateOffline {
                Task { await tick() }
            }
        }
    }

    private let api: APIClient
    private var container: ModelContainer?
    private var loopTask: Task<Void, Never>?
    private var tickInProgress = false
    private var tickRequested = false
    private var pendingTickWaiters: [CheckedContinuation<Void, Never>] = []
    private var activeOutboxRecordingIDs = Set<String>()
    private var outboxCompletionWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var activePendantHighlightKeys = Set<String>()
    private var pendantHighlightGateWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var pendantHighlightUserDeletionGenerations: [String: Int] = [:]
    private var pendantHighlightPreservationCounts: [String: Int] = [:]
    private var recordingIDRemaps: [String: String] = [:]
    private var activeRecordingOperationGateIDs = Set<String>()
    private var recordingOperationGateWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var recordingOperationAliasGateIDs: [String: String] = [:]
    private var recordingMutationGenerations: [String: Int] = [:]
    private var deletingRecordingOwnerTokens: [String: Set<UUID>] = [:]
    private var successfullyDeletedServerRecordingIDs = Set<String>()
    private var deletionOwnerReleasesAwaitingFlushEnd: [UUID: Set<String>] = [:]
    private var outboxFlushCount = 0
    private let eventsSocketOwner = EventsSocketOwner()
    private let eventsSocketFactory: @MainActor (URL) -> EventsSocket
    private var timelineFetchSequence = 0
    private var timelineFetchGenerations: [TimelineFetchKey: Int] = [:]
    private var uploadChunkSize = 4 * 1024 * 1024
    /// Failed auto sync cycles before a recording's upload waits for a manual tap.
    static let maxAutoUploadAttempts = 4
    /// Outbox kinds forming the recording upload chain the auto-retry cap governs.
    private static let uploadChainKinds: Set<String> = ["create", "audio", "live", "finish"]
    /// Pacing floor between counted failures per recording — on-demand ticks
    /// (each enqueue requests one) must not burn through the cap in one burst.
    var autoUploadCountInterval: TimeInterval = 8
    private var lastAutoUploadCountAt: [String: Date] = [:]
    let audioDirectory: URL
    private let pendantAudioPublisher: any PendantAudioPublishing
    private let pendantHighlightIntentSaver: (ModelContext) throws -> Void

    init(
        api: APIClient,
        audioDirectory: URL? = nil,
        pendantAudioPublisher: (any PendantAudioPublishing)? = nil,
        pendantHighlightIntentSaver: ((ModelContext) throws -> Void)? = nil,
        eventsSocketFactory: @escaping @MainActor (URL) -> EventsSocket = {
            EventsSocket(url: $0)
        }
    ) {
        self.api = api
        self.eventsSocketFactory = eventsSocketFactory
        let resolvedAudioDirectory = audioDirectory ?? StoreSupport.audioDirectory()
        self.audioDirectory = resolvedAudioDirectory
        self.pendantAudioPublisher = pendantAudioPublisher
            ?? FilePendantAudioPublisher(audioDirectory: resolvedAudioDirectory)
        self.pendantHighlightIntentSaver = pendantHighlightIntentSaver ?? { context in
            try context.save()
        }
    }

    var context: ModelContext? {
        container.map { ModelContext($0) }
    }

    func start(container: ModelContainer? = nil) async {
        if self.container == nil {
            self.container = container ?? (try? StoreSupport.container())
        }
        guard loopTask == nil else { return }
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
        eventsSocketOwner.current?.close()
        eventsSocketOwner.clear()
    }

    // MARK: - Sync cycle

    func tick() async {
        if tickInProgress {
            tickRequested = true
            await withCheckedContinuation { continuation in
                pendingTickWaiters.append(continuation)
            }
            return
        }

        tickInProgress = true
        repeat {
            tickRequested = false
            await runSyncCycle()
        } while tickRequested
        tickInProgress = false

        let waiters = pendingTickWaiters
        pendingTickWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func runSyncCycle() async {
        defer { initialLoadComplete = true }
        guard !simulateOffline else {
            serverReachable = false
            noteUnreachableUploadCycle()
            return
        }
        // Probe candidates in priority order (LAN first, then fallbacks like
        // Tailscale) and activate the first healthy one — switching back to
        // the preferred server as soon as it reappears.
        var reachable = false
        for (index, url) in api.config.serverURLs.enumerated() {
            guard await api.health(at: url) else { continue }
            if api.config.activeServerIndex != index {
                api.config.activeServerIndex = index
                eventsSocketOwner.current?.close()
                eventsSocketOwner.clear() // reconnect against the new host
            }
            reachable = true
            break
        }
        if reachable != serverReachable {
            serverReachable = reachable
        }
        guard reachable else {
            eventsSocketOwner.current?.close()
            eventsSocketOwner.clear()
            noteUnreachableUploadCycle()
            return
        }
        connectEventsIfNeeded()
        await flushOutbox()
        await refreshLibrary()
        await processingActivityRefresh?()
        lastSyncAt = Date()
    }

    func connectEventsIfNeeded() {
        let endpoint = EventsSocketEndpoint(
            serverKey: api.config.activeServerKey,
            url: api.config.wsURL(path: "/v1/events")
        )
        guard !eventsSocketOwner.owns(endpoint) else { return }
        eventsSocketOwner.current?.close()
        eventsSocketOwner.clear()
        let socket = eventsSocketFactory(endpoint.url)
        socket.onEvent = { [weak self] event in
            Task { @MainActor [weak self] in
                await self?.handle(event: event)
            }
        }
        socket.onClose = { [weak self, weak socket] in
            guard let self, let socket else { return }
            eventsSocketOwner.handleClose(from: socket)
        }
        eventsSocketOwner.install(socket, endpoint: endpoint)
        socket.connect()
    }

    private func handle(event: [String: Any]) async {
        guard let recID = event["recording_id"] as? String else { return }
        await refreshLibrary()
        await refreshTimeline(id: recID)
    }

    // MARK: - Library / timeline refresh

    func refreshLibrary() async {
        let origin = ServerRequestOrigin(config: api.config)
        let remote: [RecordingDTO]
        do {
            remote = try await api.listRecordings()
            guard origin.isCurrent(in: api.config) else { return }
            authRejected = false
        } catch APIError.badStatus(401, _) {
            guard origin.isCurrent(in: api.config) else { return }
            authRejected = true
            return
        } catch {
            return
        }
        let serverKey = origin.serverKey
        let preservations: [LocalPendantHighlightPreservation]
        var capturedRecordingIDs: [String] = []
        do {
            guard let context else { return }
            let existing = try context.fetch(FetchDescriptor<RecordingEntity>())
            var byID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
            for dto in remote where !successfullyDeletedServerRecordingIDs.contains(dto.id) {
                if let entity = byID.removeValue(forKey: dto.id) {
                    entity.apply(dto)
                    entity.serverKey = serverKey
                } else {
                    let entity = RecordingEntity(
                        id: dto.id, title: dto.title, createdAt: dto.createdAt, status: dto.status
                    )
                    entity.apply(dto)
                    entity.serverKey = serverKey
                    context.insert(entity)
                }
            }
            // Entities left in byID exist locally only: keep local-only ones and
            // other servers' mirrors (hidden while this server is active), drop
            // this server's stale mirrors and unclaimed legacy rows. Marker rows
            // and marker work are retained as repair evidence without any API call.
            var captured: [LocalPendantHighlightPreservation] = []
            for orphan in byID.values
                where !orphan.isLocalOnly
                && (orphan.serverKey == nil || orphan.serverKey == serverKey) {
                let checkpoint = try pendantHighlightDeletionCheckpoint(
                    recordingID: orphan.id,
                    context: context
                )
                beginPendantHighlightPreservation(recordingID: orphan.id)
                capturedRecordingIDs.append(orphan.id)
                captured.append(LocalPendantHighlightPreservation(
                    recordingID: orphan.id,
                    checkpoint: checkpoint
                ))
                context.delete(orphan)
            }
            try PendantImportReceiptStore.reconcileEligibility(in: context)
            try context.save()
            preservations = captured
        } catch {
            for recordingID in capturedRecordingIDs {
                endPendantHighlightPreservation(recordingID: recordingID)
            }
            return
        }
        defer {
            for preservation in preservations {
                endPendantHighlightPreservation(recordingID: preservation.recordingID)
            }
        }
        for preservation in preservations {
            await waitForPendantHighlightOwners(
                markerKeys: preservation.checkpoint.markerKeys
            )
            do {
                try restorePendantHighlightDeletionCheckpoint(preservation.checkpoint)
            } catch {
                return
            }
        }
    }

    func refreshTimeline(id: String) async {
        guard let context else { return }
        let origin = ServerRequestOrigin(config: api.config)
        let fetchKey = TimelineFetchKey(serverKey: origin.serverKey, recordingID: id)
        timelineFetchSequence &+= 1
        let generation = timelineFetchSequence
        timelineFetchGenerations[fetchKey] = generation
        let timeline: TimelineDTO
        do {
            timeline = try await api.timeline(id: id)
            guard timelineFetchIsCurrent(
                generation,
                key: fetchKey,
                origin: origin
            ) else { return }
            guard timeline.recording.id == id else { return }
            timelineFetchErrors[id] = nil
        } catch {
            guard timelineFetchIsCurrent(
                generation,
                key: fetchKey,
                origin: origin
            ) else { return }
            // A cancelled fetch (view going away) is not a server problem —
            // recording it would show a scary stale "unreachable" placeholder
            // the next time this recording opens.
            if error is CancellationError {
                return
            }
            if case let .unreachable(inner) = error as? APIError,
               (inner as? URLError)?.code == .cancelled {
                return
            }
            timelineFetchErrors[id] =
                (error as? APIError)?.technicalDescription ?? String(describing: error)
            return
        }
        let descriptor = FetchDescriptor<RecordingEntity>(predicate: #Predicate { $0.id == id })
        guard let entity = try? context.fetch(descriptor).first else { return }
        entity.timelineJSON = try? JSONEncoder().encode(timeline)
        entity.timelineFetchedAt = Date()
        entity.apply(timeline.recording)
        // Serving the timeline proves this server owns the recording.
        entity.serverKey = origin.serverKey
        try? context.save()
    }

    private func timelineFetchIsCurrent(
        _ generation: Int,
        key: TimelineFetchKey,
        origin: ServerRequestOrigin
    ) -> Bool {
        timelineFetchGenerations[key] == generation && origin.isCurrent(in: api.config)
    }

    func cachedTimeline(id: String) -> TimelineDTO? {
        guard let context else { return nil }
        let descriptor = FetchDescriptor<RecordingEntity>(predicate: #Predicate { $0.id == id })
        guard let data = try? context.fetch(descriptor).first?.timelineJSON else { return nil }
        guard let timeline = try? JSONDecoder().decode(TimelineDTO.self, from: data),
              timeline.recording.id == id else { return nil }
        return timeline
    }

    // MARK: - Outbox

    func savePausedRecording(_ session: RecordingSession) throws {
        guard let context else { throw CocoaError(.fileWriteUnknown) }
        // The unique ID replaces the previous checkpoint on subsequent pauses.
        try context.insert(PausedRecordingEntity(session))
        try context.save()
    }

    /// Hand off the audio, replace the draft and queue the entire upload in one save.
    /// No sync cycle should see half an upload or a draft pointing to removed parts.
    func finishRecording(_ session: RecordingSession, audio: URL?, uploadAudio: Bool) throws {
        guard let context else { throw CocoaError(.fileWriteUnknown) }
        let id = session.id
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        let created = formatter.string(from: session.startedAt)
        let recording = try context.fetch(FetchDescriptor<RecordingEntity>(
            predicate: #Predicate { $0.id == id }
        )).first ?? RecordingEntity(
            id: id,
            title: "Recording \(created.prefix(16).replacingOccurrences(of: "T", with: " "))", // i18n-exempt
            createdAt: created,
            status: "recording"
        )
        if recording.modelContext == nil {
            context.insert(recording)
        }
        recording.title = session.title ?? recording.title
        recording.status = session.localOnly ? "awaiting_upload" : "processing"
        recording.languageHint = session.languageHint
        recording.liveEngine = session.liveEngine
        recording.isLocalOnly = session.localOnly
        recording.serverKey = session.serverKey
        recording.localAudioPath = audio?.lastPathComponent
        recording.durationS = session.durationS
        if session.localOnly {
            let payload = CreateRecordingPayload(recordedAt: created, outputLanguage: session.outputLanguage)
            try context.insert(OutboxItemEntity(
                kind: "create", recordingID: id, payload: JSONEncoder().encode(payload)
            ))
            let finals = session.segments.filter(\.isFinal)
            if !finals.isEmpty {
                try context.insert(OutboxItemEntity(
                    kind: "live", recordingID: id, payload: JSONEncoder().encode(finals)
                ))
            }
        }
        if uploadAudio {
            context.insert(OutboxItemEntity(kind: "audio", recordingID: id))
        }
        context.insert(OutboxItemEntity(kind: "finish", recordingID: id))
        if let draft = try context.fetch(FetchDescriptor<PausedRecordingEntity>(
            predicate: #Predicate { $0.id == id }
        )).first {
            context.delete(draft)
        }
        try context.save()
    }

    func enqueue(kind: String, recordingID: String, payload: Data = Data()) {
        guard let context else { return }
        context.insert(OutboxItemEntity(kind: kind, recordingID: recordingID, payload: payload))
        try? context.save()
        Task { await tick() }
    }

    func enqueueRecordingCreate(recordingID: String, outputLanguage: String) {
        guard let payload = try? JSONEncoder().encode(CreateRecordingPayload(
            outputLanguage: outputLanguage
        )) else {
            assertionFailure("Could not encode the recording create payload.")
            return
        }
        enqueue(kind: "create", recordingID: recordingID, payload: payload)
    }

    private func savePendantHighlightTransaction(_ context: ModelContext) throws {
        do {
            try pendantHighlightIntentSaver(context)
        } catch {
            context.rollback()
            throw error
        }
    }

    /// Publishes verified Pendant audio and queues the ordinary recording flow.
    /// A source with linked work is skipped before touching audio; an orphaned
    /// ledger row is replaced so an explicit re-import can repair the Library.
    func registerPendantRecording(
        _ recording: EncodedPendantRecording
    ) async throws -> PendantRecordingRegistrationResult {
        guard context != nil else {
            throw PendantRecordingRegistrationError.storeUnavailable
        }
        let sourceKey = recording.sourceKey
        guard isLowercaseSHA256(sourceKey) else {
            throw PendantRecordingRegistrationError.invalidSourceKey
        }
        guard try !isPendantSourceDeleted(sourceKey) else {
            throw PendantImportReceiptError.deletedRecordingIntent
        }
        let outputLanguage = api.config.generatedOutputLanguage.resolved()

        if let retainedRecordingID = try await retainedRecordingIDAfterOrphanCleanup(
            sourceKey: sourceKey
        ) {
            try reconcilePendantHighlights(
                recording,
                recordingID: retainedRecordingID
            )
            return .alreadyRegistered(recordingID: retainedRecordingID)
        }

        let relativeAudioPath = try await pendantAudioPublisher.publish(recording)
        guard try !isPendantSourceDeleted(sourceKey) else {
            throw PendantImportReceiptError.deletedRecordingIntent
        }

        // Actor reentrancy allows another registration to win while file work is off-main.
        if let retainedRecordingID = try await retainedRecordingIDAfterOrphanCleanup(
            sourceKey: sourceKey
        ) {
            try reconcilePendantHighlights(
                recording,
                recordingID: retainedRecordingID
            )
            return .alreadyRegistered(recordingID: retainedRecordingID)
        }
        guard let context else {
            throw PendantRecordingRegistrationError.storeUnavailable
        }

        let recordingID = "local-\(UUID().uuidString.lowercased())"
        let createdAt = Self.timestamp(recordedAtMilliseconds: recording.recordedAtMilliseconds)
        let entity = RecordingEntity(
            id: recordingID,
            title: "Pendant recording \(createdAt.prefix(16).replacingOccurrences(of: "T", with: " "))", // i18n-exempt: stored data
            createdAt: createdAt,
            status: "awaiting_upload",
            durationS: Double(recording.durationMilliseconds) / 1000,
            liveEngine: "none",
            isLocalOnly: true
        )
        entity.localAudioPath = relativeAudioPath
        context.insert(PendantSourceEntity(sourceKey: sourceKey, recordingID: recordingID))
        context.insert(entity)
        let createPayload = try JSONEncoder().encode(
            CreateRecordingPayload(
                device: "Limitless Pendant",
                recordedAt: createdAt,
                outputLanguage: outputLanguage
            )
        )
        context.insert(OutboxItemEntity(
            kind: "create",
            recordingID: recordingID,
            payload: createPayload
        ))
        context.insert(OutboxItemEntity(kind: "audio", recordingID: recordingID))
        context.insert(OutboxItemEntity(kind: "finish", recordingID: recordingID))
        try reconcilePendantHighlights(
            recording,
            recordingID: recordingID,
            in: context
        )
        try PendantImportReceiptStore.reconcileEligibility(in: context)
        try savePendantHighlightTransaction(context)

        Task { await tick() }
        return .registered(recordingID: recordingID)
    }

    private func reconcilePendantHighlights(
        _ recording: EncodedPendantRecording,
        recordingID: String
    ) throws {
        guard !recording.highlights.isEmpty else { return }
        guard let context else {
            throw PendantRecordingRegistrationError.storeUnavailable
        }
        try reconcilePendantHighlights(recording, recordingID: recordingID, in: context)
        try savePendantHighlightTransaction(context)
        Task { await tick() }
    }

    /// Applies one recording's verified marker projection without saving. Callers
    /// can include this work in the same transaction as recording registration,
    /// backfill completion, or grouping-repair journal changes.
    private func reconcilePendantHighlights(
        _ recording: EncodedPendantRecording,
        recordingID: String,
        in context: ModelContext
    ) throws {
        var seen = Set<String>()
        for highlight in recording.highlights {
            guard seen.insert(highlight.markerKey).inserted,
                  Self.isPendantHighlightMarkerKey(highlight.markerKey),
                  highlight.markerKey == highlight.evidence.markerKey,
                  highlight.timeMilliseconds >= 0,
                  UInt64(highlight.timeMilliseconds) <= recording.durationMilliseconds else {
                throw PendantHighlightSyncError.invalidMarkerKey
            }
            let projection = Self.pendantHighlightProjection(highlight.projection)
            if let marker = try fetchPendantHighlight(
                markerKey: highlight.markerKey,
                context: context
            ) {
                switch PendantHighlightMarkerState(rawValue: marker.stateRaw) {
                case .pendingDelete:
                    continue
                case .conflicted:
                    continue
                case .deletedByUser:
                    marker.sourceKey = recording.sourceKey
                    marker.recordingID = recordingID
                    marker.timeMilliseconds = highlight.timeMilliseconds
                    marker.projectionRaw = projection.rawValue
                    marker.updatedAt = Date()
                    clearPendantHighlightMove(marker)
                    try removePendantHighlightWork(
                        markerKey: marker.markerKey,
                        context: context
                    )
                case .pendingCreate where marker.serverHighlightID == nil:
                    let work = try pendantHighlightWorkItems(
                        markerKey: marker.markerKey,
                        context: context
                    )
                    if marker.recordingID == recordingID,
                       marker.timeMilliseconds == highlight.timeMilliseconds {
                        marker.sourceKey = recording.sourceKey
                        marker.projectionRaw = projection.rawValue
                        marker.updatedAt = Date()
                        try ensurePendantHighlightWork(
                            kind: "highlight_create",
                            marker: marker,
                            context: context
                        )
                    } else if work.allSatisfy({ $0.attempts == 0 }) {
                        marker.sourceKey = recording.sourceKey
                        marker.recordingID = recordingID
                        marker.timeMilliseconds = highlight.timeMilliseconds
                        marker.projectionRaw = projection.rawValue
                        marker.lastTechnicalError = nil
                        marker.updatedAt = Date()
                        clearPendantHighlightMove(marker)
                        try ensurePendantHighlightWork(
                            kind: "highlight_create",
                            marker: marker,
                            context: context
                        )
                    } else {
                        try journalPendantHighlightMove(
                            marker,
                            targetSourceKey: recording.sourceKey,
                            targetRecordingID: recordingID,
                            targetTimeMilliseconds: highlight.timeMilliseconds,
                            projection: projection,
                            context: context
                        )
                    }
                case .submitted, .moving, .pendingCreate:
                    let currentRecordingID = marker.moveTargetRecordingID ?? marker.recordingID
                    let currentTime = marker.moveTargetTimeMilliseconds
                        ?? marker.timeMilliseconds
                    if currentRecordingID == recordingID,
                       currentTime == highlight.timeMilliseconds {
                        marker.sourceKey = recording.sourceKey
                        marker.projectionRaw = projection.rawValue
                        continue
                    }
                    try journalPendantHighlightMove(
                        marker,
                        targetSourceKey: recording.sourceKey,
                        targetRecordingID: recordingID,
                        targetTimeMilliseconds: highlight.timeMilliseconds,
                        projection: projection,
                        context: context
                    )
                case nil:
                    throw PendantHighlightSyncError.invalidMarkerState(marker.stateRaw)
                }
            } else {
                let marker = PendantHighlightMarkerEntity(
                    markerKey: highlight.markerKey,
                    sourceKey: recording.sourceKey,
                    recordingID: recordingID,
                    timeMilliseconds: highlight.timeMilliseconds,
                    projectionRaw: projection.rawValue
                )
                context.insert(marker)
                try ensurePendantHighlightWork(
                    kind: "highlight_create",
                    marker: marker,
                    context: context
                )
            }
        }
    }

    // The target evidence stays explicit at this crash-journal boundary.
    // swiftlint:disable:next function_parameter_count
    private func journalPendantHighlightMove(
        _ marker: PendantHighlightMarkerEntity,
        targetSourceKey: String,
        targetRecordingID: String,
        targetTimeMilliseconds: Int64,
        projection: PendantHighlightProjection,
        context: ModelContext
    ) throws {
        var oldRecordingID = marker.recordingID
        var oldTime = marker.timeMilliseconds
        if marker.stateRaw == PendantHighlightMarkerState.moving.rawValue {
            guard let step = PendantHighlightMoveStep(rawValue: marker.moveStepRaw),
                  let existingOldRecordingID = marker.moveOldRecordingID,
                  let existingTargetRecordingID = marker.moveTargetRecordingID,
                  let existingOldTime = marker.moveOldTimeMilliseconds,
                  let existingTargetTime = marker.moveTargetTimeMilliseconds else {
                throw PendantHighlightSyncError.invalidMoveJournal(marker.markerKey)
            }
            switch step {
            case .notStarted:
                oldRecordingID = existingOldRecordingID
                oldTime = existingOldTime
            case .oldDeleted, .targetCreated:
                // The target POST may have reached the server even if its
                // response was lost. Delete the stable client ID there before
                // creating the newly desired target.
                oldRecordingID = existingTargetRecordingID
                oldTime = existingTargetTime
            }
            // Re-targeting an in-flight journal is always delete/create. A PUT
            // cannot prove which prior request reached the server.
            marker.serverHighlightID = nil
        }
        marker.sourceKey = targetSourceKey
        marker.stateRaw = PendantHighlightMarkerState.moving.rawValue
        marker.moveOldRecordingID = oldRecordingID
        marker.moveTargetRecordingID = targetRecordingID
        marker.moveOldTimeMilliseconds = oldTime
        marker.moveTargetTimeMilliseconds = targetTimeMilliseconds
        marker.moveStepRaw = PendantHighlightMoveStep.notStarted.rawValue
        marker.projectionRaw = projection.rawValue
        marker.lastTechnicalError = nil
        marker.updatedAt = Date()
        try ensurePendantHighlightWork(
            kind: pendantHighlightMoveKind(marker),
            marker: marker,
            context: context
        )
    }

    func isPendantHighlightBackfillCurrent(
        captureID: UUID,
        decoderVersion: Int
    ) -> Bool {
        guard let context else { return false }
        let value = captureID.uuidString.lowercased()
        let descriptor = FetchDescriptor<PendantHighlightBackfillStateEntity>(
            predicate: #Predicate { $0.captureID == value }
        )
        guard let state = try? context.fetch(descriptor).first else { return false }
        return state.decoderVersion >= decoderVersion && state.completedAt != nil
    }

    // Receipt evidence is deliberately passed independently for fail-closed validation.
    // swiftlint:disable:next function_parameter_count
    func completePendantHighlightBackfill(
        captureID: UUID,
        recordings: [EncodedPendantRecording],
        recognition: PendantHighlightBackfillRecognition,
        expectedReceiptSourceKeys: [String],
        deletedSourceKeys: Set<String>,
        decoderVersion: Int
    ) throws {
        try validatePendantHighlightBatch(recordings)
        guard let context else {
            throw PendantRecordingRegistrationError.storeUnavailable
        }
        let captureKey = captureID.uuidString.lowercased()
        let receiptDescriptor = FetchDescriptor<PendantImportReceiptEntity>(
            predicate: #Predicate { $0.captureID == captureKey }
        )
        guard let receipt = try context.fetch(receiptDescriptor).first,
              receipt.completionState == CaptureCompletionState.clean.rawValue,
              receipt.submissionCompletedAt != nil,
              receipt.orderedSourceKeys == expectedReceiptSourceKeys,
              Set(receipt.deletedSourceKeys) == deletedSourceKeys,
              recordings.map(\.sourceKey) == expectedReceiptSourceKeys else {
            throw PendantHighlightBackfillError.receiptEvidenceMismatch
        }
        let state = try pendantHighlightBackfillState(
            captureID: captureKey,
            context: context
        )
        if state.decoderVersion >= decoderVersion, state.completedAt != nil {
            return
        }

        let sources = try context.fetch(FetchDescriptor<PendantSourceEntity>())
        let recordingsByID = try Dictionary(uniqueKeysWithValues: context.fetch(
            FetchDescriptor<RecordingEntity>()
        ).map { ($0.id, $0) })
        let sourcesByKey = Dictionary(sources.map { ($0.sourceKey, $0) }) { first, _ in first }
        var resolved: [(EncodedPendantRecording, String)] = []
        for recording in recordings where !deletedSourceKeys.contains(recording.sourceKey) {
            guard let source = sourcesByKey[recording.sourceKey],
                  recordingsByID[source.recordingID] != nil else {
                throw PendantHighlightBackfillError.sourceMappingMissing(recording.sourceKey)
            }
            resolved.append((recording, source.recordingID))
        }
        for (recording, recordingID) in resolved {
            try reconcilePendantHighlights(recording, recordingID: recordingID, in: context)
        }
        applyPendantHighlightBackfillCompletion(
            state,
            recordings: recordings,
            recognition: recognition,
            deletedSourceKeys: deletedSourceKeys,
            decoderVersion: decoderVersion
        )
        try savePendantHighlightTransaction(context)
        Task { await tick() }
    }

    func recoverZeroSourcePendantRecordings(
        captureID: UUID,
        recordings: [EncodedPendantRecording],
        decoderVersion: Int,
        commitAllowed: @MainActor () async -> Bool = { true }
    ) async throws {
        guard !recordings.isEmpty else {
            throw PendantHighlightBackfillError.receiptEvidenceMismatch
        }
        try validatePendantHighlightBatch(recordings)
        var uniqueSourceKeys = Set<String>()
        for recording in recordings {
            guard isLowercaseSHA256(recording.sourceKey),
                  uniqueSourceKeys.insert(recording.sourceKey).inserted else {
                throw PendantHighlightBackfillError.duplicateSourceKey(recording.sourceKey)
            }
        }
        let captureKey = captureID.uuidString.lowercased()
        if try completeRecoveredPendantHighlightUpgradeIfNeeded(
            captureID: captureKey,
            recordings: recordings,
            decoderVersion: decoderVersion
        ) {
            return
        }
        try validateZeroSourcePendantReceipt(captureID: captureKey)
        var audioPaths: [String: String] = [:]
        for recording in recordings {
            audioPaths[recording.sourceKey] = try await pendantAudioPublisher.publish(recording)
        }
        guard await commitAllowed() else { return }
        guard let context else {
            throw PendantRecordingRegistrationError.storeUnavailable
        }
        let receiptDescriptor = FetchDescriptor<PendantImportReceiptEntity>(
            predicate: #Predicate { $0.captureID == captureKey }
        )
        guard let receipt = try context.fetch(receiptDescriptor).first,
              receipt.completionState == CaptureCompletionState.clean.rawValue,
              receipt.submissionCompletedAt != nil,
              receipt.orderedSourceKeys.isEmpty,
              receipt.deletedSourceKeys.isEmpty else {
            throw PendantHighlightBackfillError.receiptEvidenceMismatch
        }
        let state = try pendantHighlightBackfillState(
            captureID: captureKey,
            context: context
        )
        if state.decoderVersion >= decoderVersion, state.completedAt != nil {
            return
        }

        let allSources = try context.fetch(FetchDescriptor<PendantSourceEntity>())
        let sourcesByKey = Dictionary(allSources.map { ($0.sourceKey, $0) }) { first, _ in first }
        let sourceKeys = recordings.map(\.sourceKey)
        let existing = sourceKeys.compactMap { sourcesByKey[$0] }
        guard existing.isEmpty || existing.count == sourceKeys.count else {
            throw PendantHighlightBackfillError.sourceMappingMissing(
                sourceKeys.first { sourcesByKey[$0] == nil } ?? captureKey
            )
        }
        let liveRecordingIDs = try Set(context.fetch(FetchDescriptor<RecordingEntity>()).map(\.id))
        var registrationIDs: [String: String] = [:]
        if existing.count == sourceKeys.count {
            for source in existing {
                guard liveRecordingIDs.contains(source.recordingID) else {
                    throw PendantHighlightBackfillError.sourceMappingMissing(source.sourceKey)
                }
                registrationIDs[source.sourceKey] = source.recordingID
            }
        } else {
            let outputLanguage = api.config.generatedOutputLanguage.resolved()
            for recording in recordings {
                let recordingID = "local-\(UUID().uuidString.lowercased())"
                let createdAt = Self.timestamp(
                    recordedAtMilliseconds: recording.recordedAtMilliseconds
                )
                let entity = RecordingEntity(
                    id: recordingID,
                    title: "Pendant recording \(createdAt.prefix(16).replacingOccurrences(of: "T", with: " "))", // i18n-exempt: stored data
                    createdAt: createdAt,
                    status: "awaiting_upload",
                    durationS: Double(recording.durationMilliseconds) / 1000,
                    liveEngine: "none",
                    isLocalOnly: true
                )
                entity.localAudioPath = audioPaths[recording.sourceKey]
                context.insert(entity)
                context.insert(PendantSourceEntity(
                    sourceKey: recording.sourceKey,
                    recordingID: recordingID
                ))
                let createPayload = try JSONEncoder().encode(CreateRecordingPayload(
                    device: "Limitless Pendant",
                    recordedAt: createdAt,
                    outputLanguage: outputLanguage
                ))
                context.insert(OutboxItemEntity(
                    kind: "create",
                    recordingID: recordingID,
                    payload: createPayload
                ))
                context.insert(OutboxItemEntity(kind: "audio", recordingID: recordingID))
                context.insert(OutboxItemEntity(kind: "finish", recordingID: recordingID))
                registrationIDs[recording.sourceKey] = recordingID
            }
        }
        for recording in recordings {
            guard let recordingID = registrationIDs[recording.sourceKey] else {
                throw PendantHighlightBackfillError.sourceMappingMissing(recording.sourceKey)
            }
            try reconcilePendantHighlights(recording, recordingID: recordingID, in: context)
        }
        receipt.orderedSourceKeys = sourceKeys
        receipt.recordingRecordedAtMilliseconds = recordings.map(\.recordedAtMilliseconds)
        receipt.recordingDurationMilliseconds = recordings.map {
            Int64(clamping: $0.durationMilliseconds)
        }
        receipt.historyEvidenceVersion = PendantImportReceiptStore.currentHistoryEvidenceVersion
        receipt.updatedAt = Date()
        applyPendantHighlightBackfillCompletion(
            state,
            recordings: recordings,
            recognition: .recoveredPhysicalSessionsV2,
            deletedSourceKeys: [],
            decoderVersion: decoderVersion
        )
        try PendantImportReceiptStore.reconcileEligibility(in: context)
        try savePendantHighlightTransaction(context)
        Task { await tick() }
    }

    private func validateZeroSourcePendantReceipt(captureID: String) throws {
        guard let context else {
            throw PendantRecordingRegistrationError.storeUnavailable
        }
        let descriptor = FetchDescriptor<PendantImportReceiptEntity>(
            predicate: #Predicate { $0.captureID == captureID }
        )
        guard let receipt = try context.fetch(descriptor).first,
              receipt.completionState == CaptureCompletionState.clean.rawValue,
              receipt.submissionCompletedAt != nil,
              receipt.orderedSourceKeys.isEmpty,
              receipt.deletedSourceKeys.isEmpty else {
            throw PendantHighlightBackfillError.receiptEvidenceMismatch
        }
    }

    private func completeRecoveredPendantHighlightUpgradeIfNeeded(
        captureID: String,
        recordings: [EncodedPendantRecording],
        decoderVersion: Int
    ) throws -> Bool {
        guard let context else {
            throw PendantRecordingRegistrationError.storeUnavailable
        }
        let descriptor = FetchDescriptor<PendantHighlightBackfillStateEntity>(
            predicate: #Predicate { $0.captureID == captureID }
        )
        guard let state = try context.fetch(descriptor).first,
              state.completedAt != nil,
              state.recognitionRaw
              == PendantHighlightBackfillRecognition.recoveredPhysicalSessionsV2.rawValue else {
            return false
        }
        guard state.recognizedSourceKeys == recordings.map(\.sourceKey) else {
            throw PendantHighlightBackfillError.receiptEvidenceMismatch
        }
        if state.decoderVersion >= decoderVersion {
            return true
        }

        let sources = try context.fetch(FetchDescriptor<PendantSourceEntity>())
        let recordingsByID = try Set(context.fetch(FetchDescriptor<RecordingEntity>()).map(\.id))
        let sourcesByKey = Dictionary(sources.map { ($0.sourceKey, $0) }) { first, _ in first }
        let deleted = Set(state.deletedSourceKeys)
        var surviving: [(EncodedPendantRecording, String)] = []
        for recording in recordings {
            guard !deleted.contains(recording.sourceKey) else { continue }
            guard let source = sourcesByKey[recording.sourceKey],
                  recordingsByID.contains(source.recordingID) else {
                throw PendantHighlightBackfillError.sourceMappingMissing(recording.sourceKey)
            }
            surviving.append((recording, source.recordingID))
        }
        for (recording, recordingID) in surviving {
            try reconcilePendantHighlights(recording, recordingID: recordingID, in: context)
        }
        applyPendantHighlightBackfillCompletion(
            state,
            recordings: recordings,
            recognition: .recoveredPhysicalSessionsV2,
            deletedSourceKeys: deleted,
            decoderVersion: decoderVersion
        )
        try savePendantHighlightTransaction(context)
        Task { await tick() }
        return true
    }

    func recordPendantHighlightBackfillFailure(
        captureID: UUID,
        attemptedDecoderVersion: Int,
        error: Error
    ) {
        guard let context else { return }
        let captureKey = captureID.uuidString.lowercased()
        do {
            let state = try pendantHighlightBackfillState(
                captureID: captureKey,
                context: context
            )
            guard state.completedAt == nil
                || state.decoderVersion < attemptedDecoderVersion else { return }
            state.lastTechnicalError = String(reflecting: error) // i18n-exempt: technical diagnostics
            state.updatedAt = Date()
            try context.save()
        } catch {}
    }

    private func pendantHighlightBackfillState(
        captureID: String,
        context: ModelContext
    ) throws -> PendantHighlightBackfillStateEntity {
        let descriptor = FetchDescriptor<PendantHighlightBackfillStateEntity>(
            predicate: #Predicate { $0.captureID == captureID }
        )
        if let state = try context.fetch(descriptor).first {
            return state
        }
        let state = PendantHighlightBackfillStateEntity(captureID: captureID)
        context.insert(state)
        return state
    }

    private func applyPendantHighlightBackfillCompletion(
        _ state: PendantHighlightBackfillStateEntity,
        recordings: [EncodedPendantRecording],
        recognition: PendantHighlightBackfillRecognition,
        deletedSourceKeys: Set<String>,
        decoderVersion: Int
    ) {
        state.decoderVersion = decoderVersion
        if state.recognitionRaw
            != PendantHighlightBackfillRecognition.recoveredPhysicalSessionsV2.rawValue {
            state.recognitionRaw = recognition.rawValue
        }
        state.recognizedSourceKeys = recordings.map(\.sourceKey)
        state.recognizedRecordedAtMilliseconds = recordings.map(\.recordedAtMilliseconds)
        state.recognizedDurationMilliseconds = recordings.map {
            Int64(clamping: $0.durationMilliseconds)
        }
        state.deletedSourceKeys = state.recognizedSourceKeys.filter(deletedSourceKeys.contains)
        state.completedAt = Date()
        state.lastTechnicalError = nil
        state.updatedAt = Date()
    }

    private func validatePendantHighlightBatch(
        _ recordings: [EncodedPendantRecording]
    ) throws {
        var markerKeys = Set<String>()
        for recording in recordings {
            for highlight in recording.highlights {
                guard markerKeys.insert(highlight.markerKey).inserted else {
                    throw PendantHighlightBackfillError.duplicateMarkerKey(highlight.markerKey)
                }
                guard Self.isPendantHighlightMarkerKey(highlight.markerKey),
                      highlight.markerKey == highlight.evidence.markerKey,
                      highlight.timeMilliseconds >= 0,
                      UInt64(highlight.timeMilliseconds) <= recording.durationMilliseconds else {
                    throw PendantHighlightSyncError.invalidMarkerKey
                }
            }
        }
    }

    private func retainedRecordingIDAfterOrphanCleanup(
        sourceKey: String
    ) async throws -> String? {
        let decision: OrphanSourceCleanupDecision = try {
            guard let context else {
                throw PendantRecordingRegistrationError.storeUnavailable
            }
            let sourceDescriptor = FetchDescriptor<PendantSourceEntity>(
                predicate: #Predicate { $0.sourceKey == sourceKey }
            )
            guard let source = try context.fetch(sourceDescriptor).first else {
                return .removed
            }
            let recordingID = source.recordingID
            let recordingDescriptor = FetchDescriptor<RecordingEntity>(
                predicate: #Predicate { $0.id == recordingID }
            )
            guard try context.fetchCount(recordingDescriptor) == 0 else {
                return .retained(recordingID: recordingID)
            }
            if let remappedID = recordingIDRemaps[recordingID] {
                let remappedDescriptor = FetchDescriptor<RecordingEntity>(
                    predicate: #Predicate { $0.id == remappedID }
                )
                if try context.fetchCount(remappedDescriptor) > 0 {
                    source.recordingID = remappedID
                    try PendantImportReceiptStore.reconcileEligibility(in: context)
                    try context.save()
                    return .retained(recordingID: remappedID)
                }
            }
            guard !hasActiveOutboxWork(recordingID: recordingID) else {
                return .retained(recordingID: recordingID)
            }
            let checkpoint = try pendantHighlightDeletionCheckpoint(
                recordingID: recordingID,
                context: context
            )
            beginPendantHighlightPreservation(recordingID: recordingID)
            return .preserve(LocalPendantHighlightPreservation(
                recordingID: recordingID,
                checkpoint: checkpoint
            ))
        }()

        switch decision {
        case .removed:
            return nil
        case let .retained(recordingID):
            return recordingID
        case let .preserve(preservation):
            defer {
                endPendantHighlightPreservation(recordingID: preservation.recordingID)
            }
            await waitForPendantHighlightOwners(
                markerKeys: preservation.checkpoint.markerKeys
            )
            try restorePendantHighlightDeletionCheckpoint(preservation.checkpoint)
            return try finishOrphanSourceCleanup(
                sourceKey: sourceKey,
                recordingID: preservation.recordingID
            )
        }
    }

    private func isPendantSourceDeleted(_ sourceKey: String) throws -> Bool {
        guard let context else {
            throw PendantRecordingRegistrationError.storeUnavailable
        }
        if try context.fetch(FetchDescriptor<PendantImportReceiptEntity>())
            .contains(where: { $0.deletedSourceKeys.contains(sourceKey) }) {
            return true
        }
        return try context.fetch(FetchDescriptor<PendantHighlightBackfillStateEntity>())
            .contains(where: { $0.deletedSourceKeys.contains(sourceKey) })
    }

    private func finishOrphanSourceCleanup(
        sourceKey: String,
        recordingID: String
    ) throws -> String? {
        guard let context else {
            throw PendantRecordingRegistrationError.storeUnavailable
        }
        let sourceDescriptor = FetchDescriptor<PendantSourceEntity>(
            predicate: #Predicate { $0.sourceKey == sourceKey }
        )
        guard let source = try context.fetch(sourceDescriptor).first else { return nil }
        guard source.recordingID == recordingID else { return source.recordingID }
        let recordingDescriptor = FetchDescriptor<RecordingEntity>(
            predicate: #Predicate { $0.id == recordingID }
        )
        guard try context.fetchCount(recordingDescriptor) == 0 else { return recordingID }
        if let remappedID = recordingIDRemaps[recordingID] {
            let remappedDescriptor = FetchDescriptor<RecordingEntity>(
                predicate: #Predicate { $0.id == remappedID }
            )
            if try context.fetchCount(remappedDescriptor) > 0 {
                source.recordingID = remappedID
                try PendantImportReceiptStore.reconcileEligibility(in: context)
                try context.save()
                return remappedID
            }
        }
        guard !hasActiveOutboxWork(recordingID: recordingID) else { return recordingID }

        let outboxDescriptor = FetchDescriptor<OutboxItemEntity>(
            predicate: #Predicate { $0.recordingID == recordingID }
        )
        for staleItem in try context.fetch(outboxDescriptor)
            where !Self.isPendantHighlightWork(staleItem.kind) {
            context.delete(staleItem)
        }
        context.delete(source)
        try PendantImportReceiptStore.reconcileEligibility(in: context)
        try context.save()
        return nil
    }

    private func hasActiveOutboxWork(recordingID: String) -> Bool {
        let activeAliases = recordingIDRemaps.compactMap { oldID, newID in
            newID == recordingID ? oldID : nil
        }
        return activeOutboxRecordingIDs.contains(recordingID)
            || activeAliases.contains(where: activeOutboxRecordingIDs.contains)
    }

    private func beginPendantHighlightPreservation(recordingID: String) {
        pendantHighlightPreservationCounts[recordingID, default: 0] += 1
    }

    private func endPendantHighlightPreservation(recordingID: String) {
        guard let count = pendantHighlightPreservationCounts[recordingID] else { return }
        if count == 1 {
            pendantHighlightPreservationCounts[recordingID] = nil
        } else {
            pendantHighlightPreservationCounts[recordingID] = count - 1
        }
    }

    struct HighlightPayload: Codable {
        let t: Double
    }

    func submitHighlight(recordingID: String, t: Double) async {
        if serverReachable, await (try? api.addHighlight(id: recordingID, t: t)) != nil {
            return
        }
        enqueue(
            kind: "highlight",
            recordingID: recordingID,
            payload: (try? JSONEncoder().encode(HighlightPayload(t: t))) ?? Data()
        )
    }

    /// Manual highlights keep their server-generated identity. Imported Pendant
    /// highlights first commit a durable tombstone so an in-flight operation or
    /// relaunch cannot recreate a highlight the user removed.
    func deleteHighlight(recordingID: String, highlight: HighlightDTO) async throws {
        guard let markerKey = highlight.clientHighlightID else {
            try await api.deleteHighlight(id: recordingID, highlightID: highlight.id)
            return
        }
        guard !markerKey.isEmpty else { throw PendantHighlightSyncError.invalidMarkerKey }
        guard let context else { throw PendantRecordingRegistrationError.storeUnavailable }
        let markerDescriptor = FetchDescriptor<PendantHighlightMarkerEntity>(
            predicate: #Predicate { $0.markerKey == markerKey }
        )
        let marker: PendantHighlightMarkerEntity
        if let stored = try context.fetch(markerDescriptor).first {
            marker = stored
        } else {
            marker = PendantHighlightMarkerEntity(
                markerKey: markerKey,
                sourceKey: "",
                recordingID: recordingID,
                timeMilliseconds: Self.highlightMilliseconds(highlight.t),
                projectionRaw: PendantHighlightProjection.exactAudioPosition.rawValue
            )
            marker.serverHighlightID = highlight.id
            context.insert(marker)
        }
        if marker.stateRaw != PendantHighlightMarkerState.pendingCreate.rawValue,
           marker.serverHighlightID == nil {
            marker.serverHighlightID = highlight.id
        }
        marker.stateRaw = PendantHighlightMarkerState.pendingDelete.rawValue
        marker.lastTechnicalError = nil
        marker.updatedAt = Date()
        try ensurePendantHighlightWork(
            kind: "highlight_delete",
            marker: marker,
            context: context
        )
        try savePendantHighlightTransaction(context)
        pendantHighlightUserDeletionGenerations[markerKey, default: 0] += 1

        _ = try await runPendantHighlightGate(markerKey: markerKey)
    }

    func submitEdit(recordingID: String, edit: EditDTO) async {
        if serverReachable, await (try? api.postEdit(id: recordingID, edit: edit)) != nil {
            await refreshTimeline(id: recordingID)
        } else {
            enqueue(
                kind: "edit",
                recordingID: recordingID,
                payload: (try? JSONEncoder().encode(edit)) ?? Data()
            )
        }
    }

    /// Deletes local queue state directly, or the remote row first once it exists.
    /// Its receipt records a terminal deletion before the live Pendant link is removed.
    func deleteRecording(id: String) async throws {
        let recordingOperationGateID = await acquireRecordingOperationGate(recordingID: id)
        let deletionOwnerToken = UUID()
        var deletionIntentRecordingIDs = Set([id])
        var resolvedID = id
        beginDeletionIntent(recordingID: id, ownerToken: deletionOwnerToken)
        defer {
            finishDeletionIntent(
                ownerToken: deletionOwnerToken,
                recordingIDs: deletionIntentRecordingIDs
            )
            releaseRecordingOperationGate(gateID: recordingOperationGateID)
        }
        if let context {
            try ensureGroupingRepairAllowsDeletion(recordingID: id, in: context)
        }
        resolvedID = await waitForActiveOutboxWork(recordingID: id)
        if deletionIntentRecordingIDs.insert(resolvedID).inserted {
            beginDeletionIntent(recordingID: resolvedID, ownerToken: deletionOwnerToken)
        }
        let preparation: RecordingDeletionPreparation? = try {
            guard let context else { return nil }
            try ensureGroupingRepairAllowsDeletion(recordingID: resolvedID, in: context)
            let descriptor = FetchDescriptor<RecordingEntity>(
                predicate: #Predicate { $0.id == resolvedID }
            )
            let entity = try context.fetch(descriptor).first
            let sourceDescriptor = FetchDescriptor<PendantSourceEntity>(
                predicate: #Predicate { $0.recordingID == resolvedID }
            )
            let linkedSources = try context.fetch(sourceDescriptor)
            let checkpoint = try pendantHighlightDeletionCheckpoint(
                recordingID: resolvedID,
                context: context
            )
            guard entity != nil || !linkedSources.isEmpty || !checkpoint.markers.isEmpty else {
                return nil
            }
            let mutation = try markPendantHighlightsForRecordingDeletion(
                recordingID: resolvedID,
                invalidatingRecordingIDs: Set([id, resolvedID]),
                context: context
            )
            return try RecordingDeletionPreparation(
                isLocalOnly: entity?.isLocalOnly ?? false,
                audioURL: ownedAudioURL(relativePath: entity?.localAudioPath),
                deletedSourceKeys: linkedSources.map(\.sourceKey),
                markerCheckpoint: checkpoint,
                markerKeys: mutation.markerKeys,
                recordingMutationGenerations: mutation.recordingMutationGenerations
            )
        }()
        guard let preparation else { return }

        if !preparation.isLocalOnly {
            do {
                try await api.deleteRecording(id: resolvedID)
            } catch let error as APIError where error.httpStatus == 404 {
                // A retry after a crash may find the recording already absent.
            } catch {
                await waitForPendantHighlightOwners(
                    markerKeys: preparation.markerCheckpoint.markerKeys
                )
                try restorePendantHighlightDeletionCheckpoint(
                    preparation.markerCheckpoint,
                    expectedRecordingMutationGenerations: preparation
                        .recordingMutationGenerations,
                    advanceRecordingMutationGenerations: true
                )
                throw error
            }
            successfullyDeletedServerRecordingIDs.insert(resolvedID)
        }

        let convergedMarkerKeys = try await convergePendantHighlightsForRecordingDeletion(
            recordingID: resolvedID,
            markerKeys: preparation.markerKeys
        )

        // Refetch after the network suspension so deletion applies to current store state.
        guard let context else { return }
        let descriptor = FetchDescriptor<RecordingEntity>(
            predicate: #Predicate { $0.id == resolvedID }
        )
        let entity = try context.fetch(descriptor).first
        let outboxDescriptor = FetchDescriptor<OutboxItemEntity>(
            predicate: #Predicate { $0.recordingID == resolvedID }
        )
        for item in try context.fetch(outboxDescriptor) {
            context.delete(item)
        }
        try deletePendantHighlightState(
            recordingID: resolvedID,
            markerKeys: convergedMarkerKeys,
            context: context
        )
        let sourceDescriptor = FetchDescriptor<PendantSourceEntity>(
            predicate: #Predicate { $0.recordingID == resolvedID }
        )
        let linkedSources = try context.fetch(sourceDescriptor)
        try PendantImportReceiptStore.markDeletedSourceKeys(
            preparation.deletedSourceKeys + linkedSources.map(\.sourceKey),
            in: context
        )
        for source in linkedSources {
            context.delete(source)
        }
        if let entity {
            context.delete(entity)
        }
        try PendantImportReceiptStore.reconcileEligibility(in: context)
        try context.save()
        advanceRecordingMutationGenerations(Set([id, resolvedID]))

        if let audioURL = preparation.audioURL,
           FileManager.default.fileExists(atPath: audioURL.path) {
            // The recording is already committed as deleted. A cache-file cleanup
            // problem must not turn that completed deletion into a visible failure.
            try? FileManager.default.removeItem(at: audioURL)
        }
        recordingIDRemaps.removeValue(forKey: id)
    }

    private func ensureGroupingRepairAllowsDeletion(
        recordingID: String,
        in context: ModelContext
    ) throws {
        let linkedSources = try context.fetch(FetchDescriptor<PendantSourceEntity>(
            predicate: #Predicate { $0.recordingID == recordingID }
        ))
        let linkedSourceKeys = Set(linkedSources.map(\.sourceKey))
        guard !linkedSourceKeys.isEmpty else { return }
        let receipts = try context.fetch(FetchDescriptor<PendantImportReceiptEntity>())
        let isProtected = receipts.contains { receipt in
            guard PendantImportReceiptStore.isValidGroupingRepairJournal(receipt),
                  let state = receipt.reconciliationState,
                  state != .completed,
                  state != .failed else {
                return false
            }
            return !linkedSourceKeys.isDisjoint(
                with: Set(receipt.orderedSourceKeys + receipt.correctedSourceKeys)
            )
        }
        guard !isProtected else {
            throw RecordingDeletionError.groupingRepairInProgress
        }
    }

    /// Destructive seam of the Pendant grouping repair, deliberately isolated
    /// here (see PendantImportReconciliationCoordinator): retires ONE
    /// superseded source's recording. Only sources named as superseded by a
    /// valid persisted `.retiringSuperseded` journal qualify; a remote 404
    /// counts as already retired; a missing local source means a previous
    /// call already converged (idempotent success). Receipt evidence is
    /// never updated here.
    func retirePendantRecordingForReconciliation(sourceKey: String) async throws {
        let initialRecordingID: String? = try {
            guard let context else {
                throw PendantRecordingRegistrationError.storeUnavailable
            }
            let authorized = try context.fetch(
                FetchDescriptor<PendantImportReceiptEntity>()
            ).contains { receipt in
                PendantImportReceiptStore.isValidGroupingRepairJournal(receipt)
                    && receipt.reconciliationState == .retiringSuperseded
                    && receipt.deletedSourceKeys.isEmpty
                    && receipt.supersededSourceKeys.contains(sourceKey)
            }
            guard authorized else {
                throw PendantImportReceiptError.evidenceMismatch
            }
            let sourceDescriptor = FetchDescriptor<PendantSourceEntity>(
                predicate: #Predicate { $0.sourceKey == sourceKey }
            )
            return try context.fetch(sourceDescriptor).first?.recordingID
        }()
        guard let initialRecordingID else { return }
        let recordingOperationGateID = await acquireRecordingOperationGate(
            recordingID: initialRecordingID
        )
        defer { releaseRecordingOperationGate(gateID: recordingOperationGateID) }

        let preparation: ReconciliationDeletionPreparation? = try {
            guard let context else {
                throw PendantRecordingRegistrationError.storeUnavailable
            }
            let authorized = try context.fetch(
                FetchDescriptor<PendantImportReceiptEntity>()
            ).contains { receipt in
                PendantImportReceiptStore.isValidGroupingRepairJournal(receipt)
                    && receipt.reconciliationState == .retiringSuperseded
                    && receipt.deletedSourceKeys.isEmpty
                    && receipt.supersededSourceKeys.contains(sourceKey)
            }
            guard authorized else {
                throw PendantImportReceiptError.evidenceMismatch
            }
            let sourceDescriptor = FetchDescriptor<PendantSourceEntity>(
                predicate: #Predicate { $0.sourceKey == sourceKey }
            )
            guard let source = try context.fetch(sourceDescriptor).first else { return nil }
            let recordingID = source.recordingID
            let recordingDescriptor = FetchDescriptor<RecordingEntity>(
                predicate: #Predicate { $0.id == recordingID }
            )
            let checkpoint = try pendantHighlightDeletionCheckpoint(
                recordingID: recordingID,
                context: context
            )
            let mutation = try markPendantHighlightsForRecordingDeletion(
                recordingID: recordingID,
                context: context
            )
            return ReconciliationDeletionPreparation(
                recordingID: recordingID,
                audioURL: try? ownedAudioURL(
                    relativePath: context.fetch(recordingDescriptor).first?.localAudioPath
                ),
                markerCheckpoint: checkpoint,
                markerKeys: mutation.markerKeys,
                recordingMutationGenerations: mutation.recordingMutationGenerations
            )
        }()
        guard let preparation else { return }
        let recordingID = preparation.recordingID
        let deletionOwnerToken = UUID()
        beginDeletionIntent(recordingID: recordingID, ownerToken: deletionOwnerToken)
        defer {
            finishDeletionIntent(
                ownerToken: deletionOwnerToken,
                recordingIDs: Set([recordingID])
            )
        }

        do {
            try await api.deleteRecording(id: recordingID)
        } catch let error as APIError where error.httpStatus == 404 {
            // Already gone remotely — exactly the end state retirement wants.
        } catch {
            await waitForPendantHighlightOwners(
                markerKeys: preparation.markerCheckpoint.markerKeys
            )
            try restorePendantHighlightDeletionCheckpoint(
                preparation.markerCheckpoint,
                expectedRecordingMutationGenerations: preparation.recordingMutationGenerations,
                advanceRecordingMutationGenerations: true
            )
            throw error
        }

        let convergedMarkerKeys = try await convergePendantHighlightsForRecordingDeletion(
            recordingID: recordingID,
            markerKeys: preparation.markerKeys
        )

        // Refetch after the network suspension so deletion applies to current
        // store state; the receipt stays untouched by design.
        guard let context else { return }
        let sourceDescriptor = FetchDescriptor<PendantSourceEntity>(
            predicate: #Predicate { $0.sourceKey == sourceKey }
        )
        let recordingDescriptor = FetchDescriptor<RecordingEntity>(
            predicate: #Predicate { $0.id == recordingID }
        )
        let outboxDescriptor = FetchDescriptor<OutboxItemEntity>(
            predicate: #Predicate { $0.recordingID == recordingID }
        )
        for item in try context.fetch(outboxDescriptor) {
            context.delete(item)
        }
        try deletePendantHighlightState(
            recordingID: recordingID,
            markerKeys: convergedMarkerKeys,
            context: context
        )
        for linked in try context.fetch(sourceDescriptor) {
            context.delete(linked)
        }
        if let entity = try context.fetch(recordingDescriptor).first {
            context.delete(entity)
        }
        try context.save()
        advanceRecordingMutationGenerations(Set([initialRecordingID, recordingID]))

        if let audioURL = preparation.audioURL,
           FileManager.default.fileExists(atPath: audioURL.path) {
            // The retirement is already committed; a cache-file cleanup
            // problem must not resurface it as a visible failure.
            try? FileManager.default.removeItem(at: audioURL)
        }
    }

    /// Requests a new sync pass without hiding the stored failure prematurely.
    func retryUpload(recordingID: String) async {
        await retryUploads(recordingIDs: [recordingID])
    }

    /// Uses the ordinary deterministic Pendant folder selection for an already
    /// accepted source reused by a reconciliation.
    func ensurePendantFolder(sourceKey: String) async throws {
        guard let context else { throw PendantRecordingRegistrationError.storeUnavailable }
        let sourceDescriptor = FetchDescriptor<PendantSourceEntity>(
            predicate: #Predicate { $0.sourceKey == sourceKey }
        )
        guard let source = try context.fetch(sourceDescriptor).first else { return }
        let recordingID = source.recordingID
        guard let recording = try context.fetch(FetchDescriptor<RecordingEntity>(
            predicate: #Predicate { $0.id == recordingID }
        )).first, !recording.isLocalOnly else { return }
        let folder = try await pendantFolder()
        try await api.postEdit(
            id: recording.id,
            edit: EditDTO(
                targetType: "recording",
                targetID: recording.id,
                field: "folder",
                value: folder.id
            )
        )
        guard let currentContext = self.context,
              let current = try currentContext.fetch(FetchDescriptor<RecordingEntity>(
                  predicate: #Predicate { $0.id == recordingID }
              )).first else { return }
        current.folderID = folder.id
        current.folderName = folder.name
        current.folderIcon = folder.icon
        try currentContext.save()
    }

    /// Requests one sync pass for a selected batch with queued work.
    /// A manual tap re-arms auto-uploads: unpause + restart the failure budget.
    func retryUploads(recordingIDs: [String]) async {
        guard let context else { return }
        let selectedIDs = Set(recordingIDs.filter { !$0.isEmpty })
        guard !selectedIDs.isEmpty else { return }
        let queued = (try? context.fetch(FetchDescriptor<OutboxItemEntity>())) ?? []
        guard queued.contains(where: { selectedIDs.contains($0.recordingID) }) else { return }
        for recordingID in selectedIDs {
            let descriptor = FetchDescriptor<RecordingEntity>(
                predicate: #Predicate { $0.id == recordingID }
            )
            guard let entity = try? context.fetch(descriptor).first else { continue }
            entity.uploadPaused = false
            entity.uploadAutoAttempts = 0
            lastAutoUploadCountAt[recordingID] = nil
        }
        try? context.save()
        await tick()
    }

    func flushOutbox() async {
        guard let context else { return }
        outboxFlushCount += 1
        defer { finishOutboxFlush() }
        let descriptor = FetchDescriptor<OutboxItemEntity>(sortBy: [SortDescriptor(\.createdAt)])
        guard let items = try? context.fetch(descriptor), !items.isEmpty else { return }

        // Imported marker failures are isolated from the ordinary recording stages.
        let priority = [
            "create": 0, "audio": 1, "live": 2, "finish": 3, "edit": 4,
            "highlight": 5, "highlight_create": 6, "highlight_update": 6,
            "highlight_move": 6, "highlight_delete": 6,
        ]
        let sorted = items.sorted {
            ($0.recordingID, priority[$0.kind] ?? 9, $0.createdAt)
                < ($1.recordingID, priority[$1.kind] ?? 9, $1.createdAt)
        }
        // A paused recording's whole chain waits for the user's Upload tap.
        var blockedRecordingIDs = pausedUploadRecordingIDs(context: context)
        var chainFailedRecordingIDs = Set<String>()
        for item in sorted {
            if Self.isPendantHighlightWork(item.kind) {
                guard !hasDeletionIntent(recordingID: item.recordingID) else { continue }
                await attemptPendantHighlightWork(item)
                continue
            }
            guard !blockedRecordingIDs.contains(item.recordingID),
                  !hasDeletionIntent(recordingID: item.recordingID)
            else { continue }
            if let failedRecordingID = await attemptOutboxItem(item, context: context) {
                blockedRecordingIDs.insert(failedRecordingID)
                if Self.uploadChainKinds.contains(item.kind) {
                    chainFailedRecordingIDs.insert(failedRecordingID)
                }
            }
        }
        registerFailedAutoUploadCycle(recordingIDs: chainFailedRecordingIDs, context: context)
    }

    // MARK: - Auto-upload attempt cap

    /// While unreachable, every paced sync cycle counts against recordings
    /// with queued upload-chain work — reaching the cap parks them until a
    /// manual Upload tap.
    private func noteUnreachableUploadCycle() {
        guard let context else { return }
        let items = (try? context.fetch(FetchDescriptor<OutboxItemEntity>())) ?? []
        let pending = Set(
            items.filter { Self.uploadChainKinds.contains($0.kind) }.map(\.recordingID)
        )
        registerFailedAutoUploadCycle(recordingIDs: pending, context: context)
    }

    private func registerFailedAutoUploadCycle(
        recordingIDs: Set<String>,
        context: ModelContext
    ) {
        guard !recordingIDs.isEmpty else { return }
        let now = Date()
        var changed = false
        for recordingID in recordingIDs {
            if let last = lastAutoUploadCountAt[recordingID],
               now.timeIntervalSince(last) < autoUploadCountInterval {
                continue
            }
            let descriptor = FetchDescriptor<RecordingEntity>(
                predicate: #Predicate { $0.id == recordingID }
            )
            guard let entity = try? context.fetch(descriptor).first,
                  !entity.uploadPaused else { continue }
            lastAutoUploadCountAt[recordingID] = now
            entity.uploadAutoAttempts += 1
            if entity.uploadAutoAttempts >= Self.maxAutoUploadAttempts {
                entity.uploadPaused = true
            }
            changed = true
        }
        if changed {
            try? context.save()
        }
    }

    private func pausedUploadRecordingIDs(context: ModelContext) -> Set<String> {
        let descriptor = FetchDescriptor<RecordingEntity>(
            predicate: #Predicate { $0.uploadPaused }
        )
        return Set(((try? context.fetch(descriptor)) ?? []).map(\.id))
    }

    /// Completed chain work restarts the failure budget — only *consecutive*
    /// stalled cycles should ever pause a recording.
    private func resetAutoUploadCounter(recordingID: String, context: ModelContext) {
        lastAutoUploadCountAt[recordingID] = nil
        let descriptor = FetchDescriptor<RecordingEntity>(
            predicate: #Predicate { $0.id == recordingID }
        )
        guard let entity = try? context.fetch(descriptor).first,
              entity.uploadAutoAttempts != 0 else { return }
        entity.uploadAutoAttempts = 0
    }

    private func attemptOutboxItem(
        _ item: OutboxItemEntity,
        context: ModelContext
    ) async -> String? {
        let activeRecordingID = item.recordingID
        activeOutboxRecordingIDs.insert(activeRecordingID)
        defer { finishActiveOutboxWork(recordingID: activeRecordingID) }

        do {
            let completedFinish = item.kind == "finish"
            try markUploadAttemptStarted(item: item, context: context)
            try await process(item: item, context: context)
            context.delete(item)
            if Self.uploadChainKinds.contains(item.kind) {
                // item.recordingID may have been remapped by "create" — clear both.
                lastAutoUploadCountAt[activeRecordingID] = nil
                resetAutoUploadCounter(recordingID: item.recordingID, context: context)
            }
            if item.kind == "finish" {
                try markPendantSourcesBackendAccepted(
                    recordingID: item.recordingID,
                    at: Date(),
                    context: context
                )
                try PendantImportReceiptStore.reconcileEligibility(
                    in: context,
                    excludingOutboxItemID: item.id
                )
            }
            try context.save()
            if completedFinish {
                pendantCleanupEligibilityHandler?()
                pendantGroupingReconciliationHandler?()
            }
            return nil
        } catch {
            let failedItemID = item.id
            context.rollback()
            let failedDescriptor = FetchDescriptor<OutboxItemEntity>(
                predicate: #Predicate { $0.id == failedItemID }
            )
            guard let failedItem = try? context.fetch(failedDescriptor).first else {
                return activeRecordingID
            }
            failedItem.attempts += 1
            let failedRecordingID = failedItem.recordingID
            let recordingDescriptor = FetchDescriptor<RecordingEntity>(
                predicate: #Predicate { $0.id == failedRecordingID }
            )
            if let entity = try? context.fetch(recordingDescriptor).first {
                entity.status = "upload_error"
                entity.lastUploadStage = failedItem.kind
                let apiError = error as? APIError
                entity.lastUploadError = apiError?.technicalDescription
                    ?? error.localizedDescription
                entity.lastUploadHTTPStatus = apiError?.httpStatus
                entity.lastUploadAttemptAt = entity.lastUploadAttemptAt ?? Date()
            }
            do {
                try context.save()
            } catch {
                assertionFailure("Could not preserve upload failure: \(error)")
            }
            return failedRecordingID
        }
    }

    // MARK: - Pendant highlight outbox

    private struct PendantHighlightSnapshot: Sendable {
        let markerKey: String
        let recordingID: String
        let timeMilliseconds: Int64
        let stateRaw: String
        let serverHighlightID: String?
        let moveOldRecordingID: String?
        let moveTargetRecordingID: String?
        let moveOldTimeMilliseconds: Int64?
        let moveTargetTimeMilliseconds: Int64?
        let moveStepRaw: String
        let requestAttempts: Int
    }

    private struct PendantHighlightMarkerRecord: Sendable {
        let markerKey: String
        let sourceKey: String
        let recordingID: String
        let timeMilliseconds: Int64
        let projectionRaw: String
        let stateRaw: String
        let serverHighlightID: String?
        let lastTechnicalError: String?
        let updatedAt: Date
        let moveOldRecordingID: String?
        let moveTargetRecordingID: String?
        let moveOldTimeMilliseconds: Int64?
        let moveTargetTimeMilliseconds: Int64?
        let moveStepRaw: String

        init(_ marker: PendantHighlightMarkerEntity) {
            markerKey = marker.markerKey
            sourceKey = marker.sourceKey
            recordingID = marker.recordingID
            timeMilliseconds = marker.timeMilliseconds
            projectionRaw = marker.projectionRaw
            stateRaw = marker.stateRaw
            serverHighlightID = marker.serverHighlightID
            lastTechnicalError = marker.lastTechnicalError
            updatedAt = marker.updatedAt
            moveOldRecordingID = marker.moveOldRecordingID
            moveTargetRecordingID = marker.moveTargetRecordingID
            moveOldTimeMilliseconds = marker.moveOldTimeMilliseconds
            moveTargetTimeMilliseconds = marker.moveTargetTimeMilliseconds
            moveStepRaw = marker.moveStepRaw
        }

        func restore(_ marker: PendantHighlightMarkerEntity) {
            marker.sourceKey = sourceKey
            marker.recordingID = recordingID
            marker.timeMilliseconds = timeMilliseconds
            marker.projectionRaw = projectionRaw
            marker.stateRaw = stateRaw
            marker.serverHighlightID = serverHighlightID
            marker.lastTechnicalError = lastTechnicalError
            marker.updatedAt = updatedAt
            marker.moveOldRecordingID = moveOldRecordingID
            marker.moveTargetRecordingID = moveTargetRecordingID
            marker.moveOldTimeMilliseconds = moveOldTimeMilliseconds
            marker.moveTargetTimeMilliseconds = moveTargetTimeMilliseconds
            marker.moveStepRaw = moveStepRaw
        }
    }

    private struct PendantHighlightWorkRecord: Sendable {
        let id: String
        let kind: String
        let recordingID: String
        let payload: Data
        let createdAt: Date
        let attempts: Int

        init(_ item: OutboxItemEntity) {
            id = item.id
            kind = item.kind
            recordingID = item.recordingID
            payload = item.payload
            createdAt = item.createdAt
            attempts = item.attempts
        }

        func restore(_ item: OutboxItemEntity) {
            item.kind = kind
            item.recordingID = recordingID
            item.payload = payload
            item.createdAt = createdAt
            item.attempts = attempts
        }
    }

    private struct PendantHighlightDeletionCheckpoint: Sendable {
        let markers: [PendantHighlightMarkerRecord]
        let work: [PendantHighlightWorkRecord]
        let userDeletionGenerations: [String: Int]
        let recordingMutationGenerations: [String: Int]

        var markerKeys: Set<String> {
            Set(markers.map(\.markerKey))
        }
    }

    private struct RecordingHighlightDeletionMutation: Sendable {
        let markerKeys: Set<String>
        let recordingMutationGenerations: [String: Int]
    }

    private struct RecordingDeletionPreparation: Sendable {
        let isLocalOnly: Bool
        let audioURL: URL?
        let deletedSourceKeys: [String]
        let markerCheckpoint: PendantHighlightDeletionCheckpoint
        let markerKeys: Set<String>
        let recordingMutationGenerations: [String: Int]
    }

    private struct ReconciliationDeletionPreparation: Sendable {
        let recordingID: String
        let audioURL: URL?
        let markerCheckpoint: PendantHighlightDeletionCheckpoint
        let markerKeys: Set<String>
        let recordingMutationGenerations: [String: Int]
    }

    private struct LocalPendantHighlightPreservation: Sendable {
        let recordingID: String
        let checkpoint: PendantHighlightDeletionCheckpoint
    }

    private enum OrphanSourceCleanupDecision: Sendable {
        case removed
        case retained(recordingID: String)
        case preserve(LocalPendantHighlightPreservation)
    }

    private func attemptPendantHighlightWork(_ item: OutboxItemEntity) async {
        let itemID = item.id
        guard let markerKey = String(data: item.payload, encoding: .utf8),
              !markerKey.isEmpty else {
            guard let context,
                  let failed = try? context.fetch(FetchDescriptor<OutboxItemEntity>(
                      predicate: #Predicate { $0.id == itemID }
                  )).first else { return }
            failed.attempts += 1
            try? context.save()
            return
        }
        do {
            _ = try await runPendantHighlightGate(markerKey: markerKey)
        } catch {}
    }

    /// Returns false when another suspended operation already owns this marker.
    /// That owner will re-fetch the durable row before applying its response.
    private func runPendantHighlightGate(markerKey: String) async throws -> Bool {
        guard activePendantHighlightKeys.insert(markerKey).inserted else { return false }
        defer { releasePendantHighlightGate(markerKey: markerKey) }
        do {
            try await drainPendantHighlight(markerKey: markerKey)
            pendantGroupingReconciliationHandler?()
        } catch {
            try? preservePendantHighlightFailure(markerKey: markerKey, error: error)
            if (try? pendantHighlightIsTerminalConflict(markerKey: markerKey)) == true {
                pendantGroupingReconciliationHandler?()
            }
            throw error
        }
        return true
    }

    private func runPendantHighlightGateAfterWaiting(
        markerKey: String,
        allowingRecordingDeletionID: String
    ) async throws {
        await acquirePendantHighlightGate(markerKey: markerKey)
        defer { releasePendantHighlightGate(markerKey: markerKey) }
        do {
            try await drainPendantHighlight(
                markerKey: markerKey,
                allowingRecordingDeletionID: allowingRecordingDeletionID
            )
            pendantGroupingReconciliationHandler?()
        } catch {
            try? preservePendantHighlightFailure(markerKey: markerKey, error: error)
            if (try? pendantHighlightIsTerminalConflict(markerKey: markerKey)) == true {
                pendantGroupingReconciliationHandler?()
            }
            throw error
        }
    }

    private func waitForPendantHighlightGate(markerKey: String) async {
        await acquirePendantHighlightGate(markerKey: markerKey)
        releasePendantHighlightGate(markerKey: markerKey)
    }

    func pendantHighlightsAreSettled(markerKeys: Set<String>) throws -> Bool {
        guard let context else {
            throw PendantRecordingRegistrationError.storeUnavailable
        }
        guard !markerKeys.isEmpty else { return true }
        let markers = try context.fetch(FetchDescriptor<PendantHighlightMarkerEntity>())
        let byKey = Dictionary(markers.map { ($0.markerKey, $0) }) { first, _ in first }
        guard markerKeys.allSatisfy({ byKey[$0] != nil }) else { return false }
        if let conflictedKey = markerKeys.first(where: {
            byKey[$0]?.stateRaw == PendantHighlightMarkerState.conflicted.rawValue
        }) {
            throw PendantHighlightSyncError.conflictedMarker(conflictedKey)
        }
        let settled = markerKeys.allSatisfy { markerKey in
            guard let marker = byKey[markerKey] else { return false }
            return marker.stateRaw == PendantHighlightMarkerState.submitted.rawValue
                || marker.stateRaw == PendantHighlightMarkerState.deletedByUser.rawValue
        }
        guard settled else { return false }
        let markerPayloads = Set(markerKeys.map { Data($0.utf8) })
        return try context.fetch(FetchDescriptor<OutboxItemEntity>()).allSatisfy {
            !Self.isPendantHighlightWork($0.kind) || !markerPayloads.contains($0.payload)
        }
    }

    private func pendantHighlightIsTerminalConflict(markerKey: String) throws -> Bool {
        guard let context else {
            throw PendantRecordingRegistrationError.storeUnavailable
        }
        return try fetchPendantHighlight(markerKey: markerKey, context: context)?.stateRaw
            == PendantHighlightMarkerState.conflicted.rawValue
    }

    private func acquirePendantHighlightGate(markerKey: String) async {
        guard !activePendantHighlightKeys.insert(markerKey).inserted else { return }
        await withCheckedContinuation { continuation in
            pendantHighlightGateWaiters[markerKey, default: []].append(continuation)
        }
    }

    private func releasePendantHighlightGate(markerKey: String) {
        var waiters = pendantHighlightGateWaiters.removeValue(forKey: markerKey) ?? []
        guard !waiters.isEmpty else {
            activePendantHighlightKeys.remove(markerKey)
            return
        }
        let next = waiters.removeFirst()
        if !waiters.isEmpty {
            pendantHighlightGateWaiters[markerKey] = waiters
        }
        // Ownership transfers before resuming, so a flush cannot steal the gate.
        next.resume()
    }

    private func drainPendantHighlight(
        markerKey: String,
        allowingRecordingDeletionID: String? = nil
    ) async throws {
        for _ in 0 ..< 16 {
            guard let snapshot = try pendantHighlightSnapshot(markerKey: markerKey) else { return }
            let recordingIDs = [
                snapshot.recordingID,
                snapshot.moveOldRecordingID,
                snapshot.moveTargetRecordingID,
            ].compactMap(\.self)
            let userTombstone = snapshot.stateRaw
                == PendantHighlightMarkerState.pendingDelete.rawValue
            if !userTombstone, recordingIDs.contains(where: {
                pendantHighlightPreservationCounts[$0] != nil
            }) {
                return
            }
            if recordingIDs.contains(where: {
                hasDeletionIntent(recordingID: $0) && $0 != allowingRecordingDeletionID
            }) {
                return
            }
            if !userTombstone {
                guard let context else { return }
                let knownRecordingIDs = try Set(
                    context.fetch(FetchDescriptor<RecordingEntity>()).map(\.id)
                )
                if !Set(recordingIDs).isSubset(of: knownRecordingIDs) {
                    return
                }
            }
            switch snapshot.stateRaw {
            case PendantHighlightMarkerState.pendingCreate.rawValue:
                try await createPendantHighlight(snapshot)
            case PendantHighlightMarkerState.pendingDelete.rawValue:
                try await deletePendantHighlight(snapshot)
            case PendantHighlightMarkerState.moving.rawValue:
                try await movePendantHighlight(snapshot)
            case PendantHighlightMarkerState.submitted.rawValue,
                 PendantHighlightMarkerState.deletedByUser.rawValue,
                 PendantHighlightMarkerState.conflicted.rawValue:
                guard let context else { return }
                try removePendantHighlightWork(markerKey: markerKey, context: context)
                try context.save()
                return
            default:
                throw PendantHighlightSyncError.invalidMarkerState(snapshot.stateRaw)
            }
        }
        throw PendantHighlightSyncError.invalidMoveJournal(markerKey)
    }

    private func createPendantHighlight(_ snapshot: PendantHighlightSnapshot) async throws {
        try markPendantHighlightRequestStarted(markerKey: snapshot.markerKey)
        let response = try await api.addHighlight(
            id: snapshot.recordingID,
            t: Double(snapshot.timeMilliseconds) / 1000,
            clientHighlightID: snapshot.markerKey
        )
        guard response.clientHighlightID == snapshot.markerKey else {
            throw PendantHighlightSyncError.mismatchedCreateResponse(snapshot.markerKey)
        }

        // Never use the pre-suspension model object. A delete or reconciliation
        // may have committed while the request was in flight.
        guard let context,
              let marker = try fetchPendantHighlight(
                  markerKey: snapshot.markerKey,
                  context: context
              ) else { return }
        marker.serverHighlightID = response.id
        marker.lastTechnicalError = nil
        marker.updatedAt = Date()
        try resetPendantHighlightRequestAttempts(
            markerKey: marker.markerKey,
            context: context
        )
        switch marker.stateRaw {
        case PendantHighlightMarkerState.pendingCreate.rawValue
            where marker.recordingID == snapshot.recordingID
            && marker.timeMilliseconds == snapshot.timeMilliseconds:
            marker.stateRaw = PendantHighlightMarkerState.submitted.rawValue
            try removePendantHighlightWork(markerKey: marker.markerKey, context: context)
        case PendantHighlightMarkerState.pendingDelete.rawValue,
             PendantHighlightMarkerState.deletedByUser.rawValue:
            marker.stateRaw = PendantHighlightMarkerState.pendingDelete.rawValue
            try ensurePendantHighlightWork(
                kind: "highlight_delete",
                marker: marker,
                context: context
            )
        case PendantHighlightMarkerState.moving.rawValue:
            try ensurePendantHighlightWork(
                kind: pendantHighlightMoveKind(marker),
                marker: marker,
                context: context
            )
        case PendantHighlightMarkerState.submitted.rawValue,
             PendantHighlightMarkerState.conflicted.rawValue:
            try removePendantHighlightWork(markerKey: marker.markerKey, context: context)
        default:
            throw PendantHighlightSyncError.invalidMarkerState(marker.stateRaw)
        }
        try context.save()
    }

    private func deletePendantHighlight(_ snapshot: PendantHighlightSnapshot) async throws {
        let moveStep = PendantHighlightMoveStep(rawValue: snapshot.moveStepRaw)
        let noRemoteHighlight = snapshot.serverHighlightID == nil
            && snapshot.requestAttempts == 0
        if noRemoteHighlight {
            guard let context,
                  let marker = try fetchPendantHighlight(
                      markerKey: snapshot.markerKey,
                      context: context
                  ), marker.stateRaw == PendantHighlightMarkerState.pendingDelete.rawValue
            else { return }
            try completePendantHighlightTombstone(marker, context: context)
            try context.save()
            return
        }

        let recordingID = if moveStep == .oldDeleted || moveStep == .targetCreated {
            snapshot.moveTargetRecordingID ?? snapshot.recordingID
        } else {
            snapshot.recordingID
        }
        try markPendantHighlightRequestStarted(markerKey: snapshot.markerKey)
        do {
            try await api.deleteHighlight(
                id: recordingID,
                clientHighlightID: snapshot.markerKey
            )
        } catch let error as APIError where error.httpStatus == 404 {
            // Client-ID delete is idempotent; absence is the desired state.
        }

        guard let context,
              let marker = try fetchPendantHighlight(
                  markerKey: snapshot.markerKey,
                  context: context
              ), marker.stateRaw == PendantHighlightMarkerState.pendingDelete.rawValue
        else { return }
        try completePendantHighlightTombstone(marker, context: context)
        try context.save()
    }

    private func movePendantHighlight(_ snapshot: PendantHighlightSnapshot) async throws {
        guard let oldRecordingID = snapshot.moveOldRecordingID,
              let targetRecordingID = snapshot.moveTargetRecordingID,
              let oldTime = snapshot.moveOldTimeMilliseconds,
              let targetTime = snapshot.moveTargetTimeMilliseconds,
              let step = PendantHighlightMoveStep(rawValue: snapshot.moveStepRaw)
        else {
            throw PendantHighlightSyncError.invalidMoveJournal(snapshot.markerKey)
        }

        if oldRecordingID == targetRecordingID,
           snapshot.serverHighlightID != nil,
           step == .notStarted {
            try await updatePendantHighlight(
                snapshot,
                recordingID: targetRecordingID,
                oldTime: oldTime,
                targetTime: targetTime
            )
            return
        }

        switch step {
        case .notStarted:
            try markPendantHighlightRequestStarted(markerKey: snapshot.markerKey)
            do {
                try await api.deleteHighlight(
                    id: oldRecordingID,
                    clientHighlightID: snapshot.markerKey
                )
            } catch let error as APIError where error.httpStatus == 404 {
                // A retry after the durable delete step sees the same result.
            }
            guard let context,
                  let marker = try fetchPendantHighlight(
                      markerKey: snapshot.markerKey,
                      context: context
                  ) else { return }
            try resetPendantHighlightRequestAttempts(
                markerKey: marker.markerKey,
                context: context
            )
            if marker.stateRaw == PendantHighlightMarkerState.pendingDelete.rawValue {
                try completePendantHighlightTombstone(marker, context: context)
            } else if samePendantHighlightMove(marker, snapshot: snapshot) {
                marker.moveStepRaw = PendantHighlightMoveStep.oldDeleted.rawValue
                marker.serverHighlightID = nil
                marker.lastTechnicalError = nil
                marker.updatedAt = Date()
            } else if marker.stateRaw == PendantHighlightMarkerState.moving.rawValue {
                try preparePendingCreateFromCurrentMove(marker, context: context)
            }
            try context.save()
        case .oldDeleted:
            try markPendantHighlightRequestStarted(markerKey: snapshot.markerKey)
            let response = try await api.addHighlight(
                id: targetRecordingID,
                t: Double(targetTime) / 1000,
                clientHighlightID: snapshot.markerKey
            )
            guard response.clientHighlightID == snapshot.markerKey else {
                throw PendantHighlightSyncError.mismatchedCreateResponse(snapshot.markerKey)
            }
            guard let context,
                  let marker = try fetchPendantHighlight(
                      markerKey: snapshot.markerKey,
                      context: context
                  ) else { return }
            try resetPendantHighlightRequestAttempts(
                markerKey: marker.markerKey,
                context: context
            )
            if marker.stateRaw == PendantHighlightMarkerState.pendingDelete.rawValue {
                marker.recordingID = targetRecordingID
                marker.timeMilliseconds = targetTime
                marker.serverHighlightID = response.id
                marker.moveStepRaw = PendantHighlightMoveStep.targetCreated.rawValue
                try ensurePendantHighlightWork(
                    kind: "highlight_delete",
                    marker: marker,
                    context: context
                )
            } else if samePendantHighlightMove(marker, snapshot: snapshot) {
                marker.serverHighlightID = response.id
                marker.moveStepRaw = PendantHighlightMoveStep.targetCreated.rawValue
                marker.lastTechnicalError = nil
                marker.updatedAt = Date()
            } else if marker.stateRaw == PendantHighlightMarkerState.moving.rawValue {
                rebasePendantHighlightMove(
                    marker,
                    recordingID: targetRecordingID,
                    timeMilliseconds: targetTime,
                    serverHighlightID: response.id
                )
                try ensurePendantHighlightWork(
                    kind: pendantHighlightMoveKind(marker),
                    marker: marker,
                    context: context
                )
            }
            try context.save()
        case .targetCreated:
            guard let context,
                  let marker = try fetchPendantHighlight(
                      markerKey: snapshot.markerKey,
                      context: context
                  ) else { return }
            if marker.stateRaw == PendantHighlightMarkerState.pendingDelete.rawValue {
                try ensurePendantHighlightWork(
                    kind: "highlight_delete",
                    marker: marker,
                    context: context
                )
            } else if samePendantHighlightMove(marker, snapshot: snapshot) {
                marker.recordingID = targetRecordingID
                marker.timeMilliseconds = targetTime
                marker.stateRaw = PendantHighlightMarkerState.submitted.rawValue
                marker.lastTechnicalError = nil
                marker.updatedAt = Date()
                clearPendantHighlightMove(marker)
                try removePendantHighlightWork(markerKey: marker.markerKey, context: context)
            }
            try context.save()
        }
    }

    private func updatePendantHighlight(
        _ snapshot: PendantHighlightSnapshot,
        recordingID: String,
        oldTime: Int64,
        targetTime: Int64
    ) async throws {
        try markPendantHighlightRequestStarted(markerKey: snapshot.markerKey)
        let response = try await api.updateHighlight(
            id: recordingID,
            clientHighlightID: snapshot.markerKey,
            expectedTimeMilliseconds: oldTime,
            timeMilliseconds: targetTime
        )
        guard response.clientHighlightID == snapshot.markerKey else {
            throw PendantHighlightSyncError.mismatchedCreateResponse(snapshot.markerKey)
        }
        guard let context,
              let marker = try fetchPendantHighlight(
                  markerKey: snapshot.markerKey,
                  context: context
              ) else { return }
        try resetPendantHighlightRequestAttempts(
            markerKey: marker.markerKey,
            context: context
        )
        if marker.stateRaw == PendantHighlightMarkerState.pendingDelete.rawValue {
            marker.recordingID = recordingID
            marker.timeMilliseconds = targetTime
            marker.serverHighlightID = response.id
            try ensurePendantHighlightWork(
                kind: "highlight_delete",
                marker: marker,
                context: context
            )
        } else if samePendantHighlightMove(marker, snapshot: snapshot) {
            marker.recordingID = recordingID
            marker.timeMilliseconds = targetTime
            marker.serverHighlightID = response.id
            marker.stateRaw = PendantHighlightMarkerState.submitted.rawValue
            marker.lastTechnicalError = nil
            marker.updatedAt = Date()
            clearPendantHighlightMove(marker)
            try removePendantHighlightWork(markerKey: marker.markerKey, context: context)
        } else if marker.stateRaw == PendantHighlightMarkerState.moving.rawValue {
            rebasePendantHighlightMove(
                marker,
                recordingID: recordingID,
                timeMilliseconds: targetTime,
                serverHighlightID: response.id
            )
            try ensurePendantHighlightWork(
                kind: pendantHighlightMoveKind(marker),
                marker: marker,
                context: context
            )
        }
        try context.save()
    }

    private func pendantHighlightSnapshot(
        markerKey: String
    ) throws -> PendantHighlightSnapshot? {
        guard let context else { throw PendantRecordingRegistrationError.storeUnavailable }
        guard let marker = try fetchPendantHighlight(markerKey: markerKey, context: context) else {
            try removePendantHighlightWork(markerKey: markerKey, context: context)
            try context.save()
            return nil
        }
        let requestAttempts = try pendantHighlightWorkItems(
            markerKey: markerKey,
            context: context
        ).map(\.attempts).max() ?? 0
        return PendantHighlightSnapshot(
            markerKey: marker.markerKey,
            recordingID: marker.recordingID,
            timeMilliseconds: marker.timeMilliseconds,
            stateRaw: marker.stateRaw,
            serverHighlightID: marker.serverHighlightID,
            moveOldRecordingID: marker.moveOldRecordingID,
            moveTargetRecordingID: marker.moveTargetRecordingID,
            moveOldTimeMilliseconds: marker.moveOldTimeMilliseconds,
            moveTargetTimeMilliseconds: marker.moveTargetTimeMilliseconds,
            moveStepRaw: marker.moveStepRaw,
            requestAttempts: requestAttempts
        )
    }

    private func fetchPendantHighlight(
        markerKey: String,
        context: ModelContext
    ) throws -> PendantHighlightMarkerEntity? {
        try context.fetch(FetchDescriptor<PendantHighlightMarkerEntity>(
            predicate: #Predicate { $0.markerKey == markerKey }
        )).first
    }

    private func pendantHighlightWorkItems(
        markerKey: String,
        context: ModelContext
    ) throws -> [OutboxItemEntity] {
        let payload = Data(markerKey.utf8)
        return try context.fetch(FetchDescriptor<OutboxItemEntity>()).filter {
            Self.isPendantHighlightWork($0.kind) && $0.payload == payload
        }
    }

    private func ensurePendantHighlightWork(
        kind: String,
        marker: PendantHighlightMarkerEntity,
        context: ModelContext
    ) throws {
        let work = try pendantHighlightWorkItems(markerKey: marker.markerKey, context: context)
        let item: OutboxItemEntity
        if let existing = work.first {
            item = existing
            for duplicate in work.dropFirst() {
                context.delete(duplicate)
            }
        } else {
            item = OutboxItemEntity(
                kind: kind,
                recordingID: marker.recordingID,
                payload: Data(marker.markerKey.utf8)
            )
            context.insert(item)
        }
        item.kind = kind
        item.recordingID = marker.recordingID
    }

    private func removePendantHighlightWork(
        markerKey: String,
        context: ModelContext
    ) throws {
        for item in try pendantHighlightWorkItems(markerKey: markerKey, context: context) {
            context.delete(item)
        }
    }

    /// `attempts > 0` also serves as durable evidence that a request may have
    /// reached the server. A tombstone can then clean up by stable client ID
    /// even when the response was lost or the app terminated mid-suspension.
    private func markPendantHighlightRequestStarted(markerKey: String) throws {
        guard let context else { throw PendantRecordingRegistrationError.storeUnavailable }
        let work = try pendantHighlightWorkItems(markerKey: markerKey, context: context)
        guard !work.isEmpty else {
            throw PendantHighlightSyncError.missingMarkerWork(markerKey)
        }
        for item in work {
            item.attempts += 1
        }
        try context.save()
    }

    private func resetPendantHighlightRequestAttempts(
        markerKey: String,
        context: ModelContext
    ) throws {
        for item in try pendantHighlightWorkItems(markerKey: markerKey, context: context) {
            item.attempts = 0
        }
    }

    private func preservePendantHighlightFailure(
        markerKey: String,
        error: Error
    ) throws {
        guard let context else { return }
        guard let marker = try fetchPendantHighlight(markerKey: markerKey, context: context) else {
            try removePendantHighlightWork(markerKey: markerKey, context: context)
            try context.save()
            return
        }
        let technical = (error as? APIError)?.technicalDescription
            ?? error.localizedDescription
        marker.lastTechnicalError = technical
        marker.updatedAt = Date()
        let tombstoneWon = marker.stateRaw == PendantHighlightMarkerState.pendingDelete.rawValue
            || marker.stateRaw == PendantHighlightMarkerState.deletedByUser.rawValue
        if (error as? APIError)?.httpStatus == 409, !tombstoneWon {
            marker.stateRaw = PendantHighlightMarkerState.conflicted.rawValue
            try removePendantHighlightWork(markerKey: markerKey, context: context)
        } else {
            let work = try pendantHighlightWorkItems(markerKey: markerKey, context: context)
            if work.allSatisfy({ $0.attempts == 0 }) {
                for item in work {
                    item.attempts += 1
                }
            }
        }
        try context.save()
    }

    private func samePendantHighlightMove(
        _ marker: PendantHighlightMarkerEntity,
        snapshot: PendantHighlightSnapshot
    ) -> Bool {
        marker.stateRaw == PendantHighlightMarkerState.moving.rawValue
            && marker.moveOldRecordingID == snapshot.moveOldRecordingID
            && marker.moveTargetRecordingID == snapshot.moveTargetRecordingID
            && marker.moveOldTimeMilliseconds == snapshot.moveOldTimeMilliseconds
            && marker.moveTargetTimeMilliseconds == snapshot.moveTargetTimeMilliseconds
            && marker.moveStepRaw == snapshot.moveStepRaw
    }

    private func pendantHighlightMoveKind(_ marker: PendantHighlightMarkerEntity) -> String {
        marker.serverHighlightID != nil
            && marker.moveOldRecordingID == marker.moveTargetRecordingID
            ? "highlight_update"
            : "highlight_move"
    }

    private func rebasePendantHighlightMove(
        _ marker: PendantHighlightMarkerEntity,
        recordingID: String,
        timeMilliseconds: Int64,
        serverHighlightID: String
    ) {
        marker.recordingID = recordingID
        marker.timeMilliseconds = timeMilliseconds
        marker.serverHighlightID = serverHighlightID
        marker.moveOldRecordingID = recordingID
        marker.moveOldTimeMilliseconds = timeMilliseconds
        marker.moveStepRaw = PendantHighlightMoveStep.notStarted.rawValue
        marker.lastTechnicalError = nil
        marker.updatedAt = Date()
    }

    private func preparePendingCreateFromCurrentMove(
        _ marker: PendantHighlightMarkerEntity,
        context: ModelContext
    ) throws {
        guard let targetRecordingID = marker.moveTargetRecordingID,
              let targetTime = marker.moveTargetTimeMilliseconds else {
            throw PendantHighlightSyncError.invalidMoveJournal(marker.markerKey)
        }
        marker.recordingID = targetRecordingID
        marker.timeMilliseconds = targetTime
        marker.serverHighlightID = nil
        marker.stateRaw = PendantHighlightMarkerState.pendingCreate.rawValue
        marker.lastTechnicalError = nil
        marker.updatedAt = Date()
        clearPendantHighlightMove(marker)
        try ensurePendantHighlightWork(
            kind: "highlight_create",
            marker: marker,
            context: context
        )
    }

    private func completePendantHighlightTombstone(
        _ marker: PendantHighlightMarkerEntity,
        context: ModelContext
    ) throws {
        marker.stateRaw = PendantHighlightMarkerState.deletedByUser.rawValue
        marker.lastTechnicalError = nil
        marker.updatedAt = Date()
        clearPendantHighlightMove(marker)
        try removePendantHighlightWork(markerKey: marker.markerKey, context: context)
    }

    private func clearPendantHighlightMove(_ marker: PendantHighlightMarkerEntity) {
        marker.moveOldRecordingID = nil
        marker.moveTargetRecordingID = nil
        marker.moveOldTimeMilliseconds = nil
        marker.moveTargetTimeMilliseconds = nil
        marker.moveStepRaw = PendantHighlightMoveStep.notStarted.rawValue
    }

    private func markUploadAttemptStarted(
        item: OutboxItemEntity,
        context: ModelContext
    ) throws {
        guard Self.isRecordingUploadStage(item.kind) else { return }
        let recordingID = item.recordingID
        let descriptor = FetchDescriptor<RecordingEntity>(
            predicate: #Predicate { $0.id == recordingID }
        )
        guard let entity = try context.fetch(descriptor).first else {
            throw OutboxProcessingError.missingRecording(recordingID)
        }
        entity.status = "uploading"
        entity.lastUploadStage = item.kind
        entity.lastUploadError = nil
        entity.lastUploadHTTPStatus = nil
        entity.lastUploadAttemptAt = Date()
        try context.save()
    }

    private func process(item: OutboxItemEntity, context: ModelContext) async throws {
        let recID = item.recordingID
        let descriptor = FetchDescriptor<RecordingEntity>(predicate: #Predicate { $0.id == recID })
        let entity = try? context.fetch(descriptor).first

        switch item.kind {
        case "create":
            guard let entity else {
                throw OutboxProcessingError.missingRecording(recID)
            }
            guard entity.isLocalOnly else { return }
            var queuedPayload = if item.payload.isEmpty {
                CreateRecordingPayload()
            } else {
                try JSONDecoder().decode(CreateRecordingPayload.self, from: item.payload)
            }
            let outputLanguage: String
            if let queuedOutputLanguage = queuedPayload.outputLanguage,
               ["en", "de"].contains(queuedOutputLanguage) {
                outputLanguage = queuedOutputLanguage
            } else {
                outputLanguage = api.config.generatedOutputLanguage.resolved()
                queuedPayload = queuedPayload.withOutputLanguage(outputLanguage)
                item.payload = try JSONEncoder().encode(queuedPayload)
                // Freeze legacy work before the request. A failed POST followed by a
                // Settings change must retry with this same recording-level choice.
                try context.save()
            }
            let isPendantImport = queuedPayload.device == "Limitless Pendant"
            let device: String = if let queuedDevice = queuedPayload.device, !queuedDevice.isEmpty {
                queuedDevice
            } else {
                deviceName()
            }
            let dto = try await api.createRecording(
                languageHint: entity.languageHint ?? "mixed",
                outputLanguage: outputLanguage,
                liveEngine: entity.liveEngine ?? "on_device",
                device: device,
                clientRecordingID: entity.id,
                title: entity.title,
                recordedAt: queuedPayload.recordedAt
            )
            if isPendantImport {
                try await assignPendantFolder(to: entity, serverID: dto.id)
            }
            if dto.id == entity.id {
                entity.isLocalOnly = false
            } else {
                try remapLocalRecording(entity, to: dto.id, context: context)
            }
        case "audio":
            guard let entity else {
                throw OutboxProcessingError.missingRecording(recID)
            }
            guard let rel = entity.localAudioPath else {
                throw OutboxProcessingError.missingAudio(recID)
            }
            guard let url = try ownedAudioURL(relativePath: rel) else {
                throw OutboxProcessingError.missingAudio(recID)
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = (attributes[.size] as? NSNumber)?.intValue,
                  size > 0
            else {
                throw OutboxProcessingError.invalidAudioFile(recID)
            }
            guard entity.uploadedBytes >= 0, entity.uploadedBytes <= size else {
                throw OutboxProcessingError.truncatedAudio(
                    recID,
                    uploadedBytes: entity.uploadedBytes,
                    fileSize: size
                )
            }
            if entity.uploadedBytes < size {
                let total = try await api.uploadAudio(
                    id: entity.id,
                    fileURL: url,
                    offset: entity.uploadedBytes,
                    complete: true,
                    progress: { confirmedBytes, _ in
                        entity.uploadedBytes = confirmedBytes
                        try context.save()
                    }
                )
                guard total == size else {
                    throw OutboxProcessingError.incompleteAudioUpload(
                        recID,
                        expected: size,
                        received: total
                    )
                }
                entity.uploadedBytes = total
            }
        case "live":
            let segments = try JSONDecoder().decode([LiveSegmentDTO].self, from: item.payload)
            try await api.uploadLiveTranscript(id: entity?.id ?? recID, segments: segments)
        case "finish":
            guard let entity else {
                throw OutboxProcessingError.missingRecording(recID)
            }
            let meta = try await api.finishRecording(id: entity.id)
            entity.status = meta.status
        case "edit":
            let edit = try JSONDecoder().decode(EditDTO.self, from: item.payload)
            try await api.postEdit(id: entity?.id ?? recID, edit: edit)
        case "highlight":
            let payload = try JSONDecoder().decode(HighlightPayload.self, from: item.payload)
            try await api.addHighlight(id: entity?.id ?? recID, t: payload.t)
        default:
            throw OutboxProcessingError.unknownKind(item.kind)
        }
    }

    private func pendantFolder() async throws -> FolderDTO {
        let folders = try await api.folders()
        if let exact = folders
            .filter({ $0.name == "Pendant" })
            .min(by: { $0.id < $1.id }) {
            return exact
        }
        if let caseInsensitive = folders
            .filter({ $0.name.caseInsensitiveCompare("Pendant") == .orderedSame })
            .min(by: { $0.id < $1.id }) {
            return caseInsensitive
        }
        return try await api.createFolder(name: "Pendant")
    }

    private func assignPendantFolder(
        to entity: RecordingEntity,
        serverID: String
    ) async throws {
        let folder = try await pendantFolder()
        try await api.postEdit(
            id: serverID,
            edit: EditDTO(
                targetType: "recording",
                targetID: serverID,
                field: "folder",
                value: folder.id
            )
        )
        entity.folderID = folder.id
        entity.folderName = folder.name
        entity.folderIcon = folder.icon
    }

    /// A locally created recording got its server identity: move id + outbox items over.
    private func remapLocalRecording(
        _ entity: RecordingEntity,
        to serverID: String,
        context: ModelContext
    ) throws {
        let oldID = entity.id
        let descriptor = FetchDescriptor<OutboxItemEntity>(
            predicate: #Predicate { $0.recordingID == oldID }
        )
        let outboxItems = try context.fetch(descriptor)
        let sourceDescriptor = FetchDescriptor<PendantSourceEntity>(
            predicate: #Predicate { $0.recordingID == oldID }
        )
        let sources = try context.fetch(sourceDescriptor)
        let markers = try context.fetch(FetchDescriptor<PendantHighlightMarkerEntity>())

        entity.id = serverID
        entity.isLocalOnly = false
        for item in outboxItems {
            item.recordingID = serverID
        }
        for source in sources {
            source.recordingID = serverID
        }
        for marker in markers {
            if marker.recordingID == oldID {
                marker.recordingID = serverID
            }
            if marker.moveOldRecordingID == oldID {
                marker.moveOldRecordingID = serverID
            }
            if marker.moveTargetRecordingID == oldID {
                marker.moveTargetRecordingID = serverID
            }
        }
        try PendantImportReceiptStore.reconcileEligibility(in: context)
        try context.save()
        recordingIDRemaps[oldID] = serverID
        bindRecordingOperationAlias(oldID: oldID, serverID: serverID)
        advanceRecordingMutationGenerations(Set([oldID, serverID]))
        if let ownerTokens = deletingRecordingOwnerTokens[oldID], !ownerTokens.isEmpty {
            deletingRecordingOwnerTokens[serverID, default: []].formUnion(ownerTokens)
            for ownerToken in ownerTokens
                where deletionOwnerReleasesAwaitingFlushEnd[ownerToken] != nil {
                deletionOwnerReleasesAwaitingFlushEnd[ownerToken]?.insert(serverID)
            }
        }
    }

    private func markPendantSourcesBackendAccepted(
        recordingID: String,
        at date: Date,
        context: ModelContext
    ) throws {
        let descriptor = FetchDescriptor<PendantSourceEntity>(
            predicate: #Predicate { $0.recordingID == recordingID }
        )
        for source in try context.fetch(descriptor) {
            source.backendAcceptedAt = date
        }
    }

    private struct CreateRecordingPayload: Codable {
        let device: String?
        let recordedAt: String?
        let outputLanguage: String?

        init(
            device: String? = nil,
            recordedAt: String? = nil,
            outputLanguage: String? = nil
        ) {
            self.device = device
            self.recordedAt = recordedAt
            self.outputLanguage = outputLanguage
        }

        func withOutputLanguage(_ outputLanguage: String) -> Self {
            Self(
                device: device,
                recordedAt: recordedAt,
                outputLanguage: outputLanguage
            )
        }

        enum CodingKeys: String, CodingKey {
            case device
            case recordedAt = "recorded_at"
            case outputLanguage = "output_language"
        }
    }

    private func waitForActiveOutboxWork(recordingID: String) async -> String {
        if activeOutboxRecordingIDs.contains(recordingID) {
            await withCheckedContinuation { continuation in
                outboxCompletionWaiters[recordingID, default: []].append(continuation)
            }
        }
        return recordingIDRemaps[recordingID] ?? recordingID
    }

    private func acquireRecordingOperationGate(recordingID: String) async -> String {
        let gateID = recordingOperationAliasGateIDs[recordingID] ?? recordingID
        recordingOperationAliasGateIDs[recordingID] = gateID
        if activeRecordingOperationGateIDs.insert(gateID).inserted {
            return gateID
        }
        await withCheckedContinuation { continuation in
            recordingOperationGateWaiters[gateID, default: []].append(continuation)
        }
        return gateID
    }

    private func releaseRecordingOperationGate(gateID: String) {
        var waiters = recordingOperationGateWaiters.removeValue(forKey: gateID) ?? []
        guard !waiters.isEmpty else {
            activeRecordingOperationGateIDs.remove(gateID)
            return
        }
        let next = waiters.removeFirst()
        if !waiters.isEmpty {
            recordingOperationGateWaiters[gateID] = waiters
        }
        // Ownership transfers before resuming, so a later caller cannot steal the gate.
        next.resume()
    }

    private func bindRecordingOperationAlias(oldID: String, serverID: String) {
        let gateID = recordingOperationAliasGateIDs[oldID]
            ?? recordingOperationAliasGateIDs[serverID]
            ?? oldID
        recordingOperationAliasGateIDs[oldID] = gateID
        recordingOperationAliasGateIDs[serverID] = gateID
    }

    @discardableResult
    private func advanceRecordingMutationGenerations(
        _ recordingIDs: Set<String>
    ) -> [String: Int] {
        var advanced: [String: Int] = [:]
        for recordingID in recordingIDs {
            recordingMutationGenerations[recordingID, default: 0] += 1
            advanced[recordingID] = recordingMutationGenerations[recordingID]
        }
        return advanced
    }

    private func finishActiveOutboxWork(recordingID: String) {
        activeOutboxRecordingIDs.remove(recordingID)
        let waiters = outboxCompletionWaiters.removeValue(forKey: recordingID) ?? []
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func beginDeletionIntent(recordingID: String, ownerToken: UUID) {
        deletingRecordingOwnerTokens[recordingID, default: []].insert(ownerToken)
    }

    private func hasDeletionIntent(recordingID: String) -> Bool {
        deletingRecordingOwnerTokens[recordingID]?.isEmpty == false
    }

    private func finishDeletionIntent(
        ownerToken: UUID,
        recordingIDs: Set<String>
    ) {
        let ownedRecordingIDs = recordingIDs.union(
            deletingRecordingOwnerTokens.compactMap { recordingID, ownerTokens in
                ownerTokens.contains(ownerToken) ? recordingID : nil
            }
        )
        if outboxFlushCount > 0 {
            deletionOwnerReleasesAwaitingFlushEnd[ownerToken, default: []]
                .formUnion(ownedRecordingIDs)
        } else {
            releaseDeletionIntent(ownerToken: ownerToken, recordingIDs: ownedRecordingIDs)
        }
    }

    private func releaseDeletionIntent(
        ownerToken: UUID,
        recordingIDs: Set<String>
    ) {
        for recordingID in recordingIDs {
            deletingRecordingOwnerTokens[recordingID]?.remove(ownerToken)
            if deletingRecordingOwnerTokens[recordingID]?.isEmpty == true {
                deletingRecordingOwnerTokens[recordingID] = nil
            }
        }
    }

    private func finishOutboxFlush() {
        outboxFlushCount -= 1
        guard outboxFlushCount == 0 else { return }
        let releases = deletionOwnerReleasesAwaitingFlushEnd
        deletionOwnerReleasesAwaitingFlushEnd.removeAll()
        for (ownerToken, recordingIDs) in releases {
            releaseDeletionIntent(ownerToken: ownerToken, recordingIDs: recordingIDs)
        }
    }

    private func markPendantHighlightsForRecordingDeletion(
        recordingID: String,
        invalidatingRecordingIDs: Set<String>? = nil,
        context: ModelContext
    ) throws -> RecordingHighlightDeletionMutation {
        let markers = try pendantHighlights(recordingID: recordingID, context: context)
        for marker in markers
            where marker.stateRaw != PendantHighlightMarkerState.deletedByUser.rawValue {
            marker.stateRaw = PendantHighlightMarkerState.pendingDelete.rawValue
            marker.lastTechnicalError = nil
            marker.updatedAt = Date()
            try ensurePendantHighlightWork(
                kind: "highlight_delete",
                marker: marker,
                context: context
            )
        }
        try context.save()
        let generations = advanceRecordingMutationGenerations(
            invalidatingRecordingIDs ?? Set([recordingID])
        )
        return RecordingHighlightDeletionMutation(
            markerKeys: Set(markers.map(\.markerKey)),
            recordingMutationGenerations: generations
        )
    }

    private func pendantHighlights(
        recordingID: String,
        context: ModelContext
    ) throws -> [PendantHighlightMarkerEntity] {
        try context.fetch(FetchDescriptor<PendantHighlightMarkerEntity>()).filter {
            $0.recordingID == recordingID
                || $0.moveOldRecordingID == recordingID
                || $0.moveTargetRecordingID == recordingID
        }
    }

    private func pendantHighlightDeletionCheckpoint(
        recordingID: String,
        context: ModelContext
    ) throws -> PendantHighlightDeletionCheckpoint {
        let markers = try pendantHighlights(recordingID: recordingID, context: context)
        let markerKeys = Set(markers.map(\.markerKey))
        let markerPayloads = Set(markerKeys.map { Data($0.utf8) })
        let work = try context.fetch(FetchDescriptor<OutboxItemEntity>()).filter {
            Self.isPendantHighlightWork($0.kind) && markerPayloads.contains($0.payload)
        }
        return PendantHighlightDeletionCheckpoint(
            markers: markers.map(PendantHighlightMarkerRecord.init),
            work: work.map(PendantHighlightWorkRecord.init),
            userDeletionGenerations: Dictionary(uniqueKeysWithValues: markerKeys.map {
                ($0, pendantHighlightUserDeletionGenerations[$0, default: 0])
            }),
            recordingMutationGenerations: [
                recordingID: recordingMutationGenerations[recordingID, default: 0],
            ]
        )
    }

    @discardableResult
    private func restorePendantHighlightDeletionCheckpoint(
        _ checkpoint: PendantHighlightDeletionCheckpoint,
        expectedRecordingMutationGenerations: [String: Int]? = nil,
        advanceRecordingMutationGenerations shouldAdvanceRecordingMutationGenerations: Bool = false
    ) throws -> Bool {
        let expectedGenerations = expectedRecordingMutationGenerations
            ?? checkpoint.recordingMutationGenerations
        guard expectedGenerations.allSatisfy({ recordingID, generation in
            recordingMutationGenerations[recordingID, default: 0] == generation
        }) else { return false }
        guard let context else { throw PendantRecordingRegistrationError.storeUnavailable }
        let restorableMarkers = checkpoint.markers.filter {
            pendantHighlightUserDeletionGenerations[$0.markerKey, default: 0]
                == checkpoint.userDeletionGenerations[$0.markerKey, default: 0]
        }
        let markerKeys = Set(restorableMarkers.map(\.markerKey))
        let markerPayloads = Set(markerKeys.map { Data($0.utf8) })
        let currentMarkers = try context.fetch(FetchDescriptor<PendantHighlightMarkerEntity>())
        var markersByKey = Dictionary(uniqueKeysWithValues: currentMarkers.map {
            ($0.markerKey, $0)
        })
        for record in restorableMarkers {
            let marker: PendantHighlightMarkerEntity
            if let current = markersByKey.removeValue(forKey: record.markerKey) {
                marker = current
            } else {
                marker = PendantHighlightMarkerEntity(
                    markerKey: record.markerKey,
                    sourceKey: record.sourceKey,
                    recordingID: record.recordingID,
                    timeMilliseconds: record.timeMilliseconds,
                    projectionRaw: record.projectionRaw
                )
                context.insert(marker)
            }
            record.restore(marker)
        }

        let restoredWork = checkpoint.work.filter { markerPayloads.contains($0.payload) }
        let restoredWorkIDs = Set(restoredWork.map(\.id))
        let currentWork = try context.fetch(FetchDescriptor<OutboxItemEntity>()).filter {
            Self.isPendantHighlightWork($0.kind) && markerPayloads.contains($0.payload)
        }
        var workByID = Dictionary(uniqueKeysWithValues: currentWork.map { ($0.id, $0) })
        for item in currentWork where !restoredWorkIDs.contains(item.id) {
            context.delete(item)
            workByID[item.id] = nil
        }
        for record in restoredWork {
            let item: OutboxItemEntity
            if let current = workByID[record.id] {
                item = current
            } else {
                item = OutboxItemEntity(
                    kind: record.kind,
                    recordingID: record.recordingID,
                    payload: record.payload
                )
                item.id = record.id
                context.insert(item)
            }
            record.restore(item)
        }
        try context.save()
        if shouldAdvanceRecordingMutationGenerations {
            advanceRecordingMutationGenerations(Set(expectedGenerations.keys))
        }
        return true
    }

    private func waitForPendantHighlightOwners(
        markerKeys: Set<String>
    ) async {
        for markerKey in markerKeys.sorted() {
            await waitForPendantHighlightGate(markerKey: markerKey)
        }
    }

    private func convergePendantHighlightsForRecordingDeletion(
        recordingID: String,
        markerKeys initialMarkerKeys: Set<String>
    ) async throws -> Set<String> {
        var markerKeys = initialMarkerKeys
        for _ in 0 ..< 16 {
            let currentMarkerKeys = try {
                guard let context else {
                    throw PendantRecordingRegistrationError.storeUnavailable
                }
                return try markPendantHighlightsForRecordingDeletion(
                    recordingID: recordingID,
                    context: context
                ).markerKeys
            }()
            markerKeys.formUnion(currentMarkerKeys)
            for markerKey in markerKeys.sorted() {
                try await runPendantHighlightGateAfterWaiting(
                    markerKey: markerKey,
                    allowingRecordingDeletionID: recordingID
                )
                guard let currentContext = context,
                      let marker = try fetchPendantHighlight(
                          markerKey: markerKey,
                          context: currentContext
                      ) else {
                    throw PendantHighlightSyncError.invalidMarkerState("missing")
                }
                guard marker.stateRaw == PendantHighlightMarkerState.deletedByUser.rawValue,
                      try pendantHighlightWorkItems(
                          markerKey: markerKey,
                          context: currentContext
                      ).isEmpty else {
                    throw PendantHighlightSyncError.invalidMarkerState(marker.stateRaw)
                }
            }

            guard let context else {
                throw PendantRecordingRegistrationError.storeUnavailable
            }
            let related = try pendantHighlights(recordingID: recordingID, context: context)
            let relatedKeys = Set(related.map(\.markerKey))
            let hasUnfinishedWork = try related.contains { marker in
                if marker.stateRaw != PendantHighlightMarkerState.deletedByUser.rawValue {
                    return true
                }
                return try !pendantHighlightWorkItems(
                    markerKey: marker.markerKey,
                    context: context
                ).isEmpty
            }
            if relatedKeys.isSubset(of: markerKeys), !hasUnfinishedWork {
                return markerKeys
            }
        }
        throw PendantHighlightSyncError.invalidMoveJournal(recordingID)
    }

    private func deletePendantHighlightState(
        recordingID: String,
        markerKeys: Set<String> = [],
        context: ModelContext
    ) throws {
        let markers = try context.fetch(FetchDescriptor<PendantHighlightMarkerEntity>()).filter {
            markerKeys.contains($0.markerKey)
                || $0.recordingID == recordingID
                || $0.moveOldRecordingID == recordingID
                || $0.moveTargetRecordingID == recordingID
        }
        let markerPayloads = Set(markers.map { Data($0.markerKey.utf8) })
        for marker in markers {
            context.delete(marker)
        }
        for item in try context.fetch(FetchDescriptor<OutboxItemEntity>())
            where Self.isPendantHighlightWork(item.kind)
            && (item.recordingID == recordingID || markerPayloads.contains(item.payload)) {
            context.delete(item)
        }
    }

    private func ownedAudioURL(relativePath: String?) throws -> URL? {
        guard let relativePath else { return nil }
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              URL(fileURLWithPath: relativePath).lastPathComponent == relativePath,
              relativePath != ".",
              relativePath != ".."
        else {
            throw RecordingDeletionError.invalidLocalAudioPath
        }
        let directory = audioDirectory.standardizedFileURL
        let candidate = directory.appendingPathComponent(relativePath).standardizedFileURL
        guard candidate.deletingLastPathComponent() == directory else {
            throw RecordingDeletionError.invalidLocalAudioPath
        }
        return candidate
    }

    private static func isRecordingUploadStage(_ kind: String) -> Bool {
        ["create", "audio", "live", "finish"].contains(kind)
    }

    private static func isPendantHighlightWork(_ kind: String) -> Bool {
        ["highlight_create", "highlight_update", "highlight_move", "highlight_delete"]
            .contains(kind)
    }

    private static func isPendantHighlightMarkerKey(_ value: String) -> Bool {
        guard value.hasPrefix("ph-") else { return false }
        return isLowercaseSHA256(String(value.dropFirst(3)))
    }

    private static func pendantHighlightProjection(
        _ projection: VerifiedPendantHighlight.Projection
    ) -> PendantHighlightProjection {
        switch projection {
        case .exactAudioPosition: .exactAudioPosition
        case .compressedSilenceSeam: .compressedSilenceSeam
        case .leadingSeam: .leadingSeam
        case .trailingSeam: .trailingSeam
        }
    }

    private static func highlightMilliseconds(_ seconds: Double) -> Int64 {
        Int64((seconds * 1000).rounded(.toNearestOrAwayFromZero))
    }

    private static func timestamp(recordedAtMilliseconds: Int64) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXXXX"
        return formatter.string(from: Date(timeIntervalSince1970: Double(recordedAtMilliseconds) / 1000))
    }

    private func deviceName() -> String {
        #if canImport(UIKit)
            UIDevice.current.name
        #else
            "unknown"
        #endif
    }
}

#if canImport(UIKit)
    import UIKit
#endif
