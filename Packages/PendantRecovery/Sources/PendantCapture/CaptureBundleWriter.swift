import Foundation
import PendantProtocol

public enum CaptureBundleFile: String, CaseIterable, Codable, Hashable, Sendable {
    case manifest = "manifest.json"
    case events = "events.ndjson"
    case notifications = "raw/notifications.bin"
    case writes = "raw/writes.bin"
    case audioFrames = "audio/opus.frames"
    case flashPages = "flash/pages.bin"
    case flashLedger = "flash/ledger.ndjson"
    case integrityInventory = "integrity/sha256.json"
    case diagnosticsLog = "diagnostics/app.log"
}

public enum CaptureBinaryRecordFlags {
    /// An Opus record extracted from a durably journaled flash page rather than live transport.
    public static let pageDerivedFrame: UInt8 = 1 << 0
}

public enum CaptureDurabilityBarrier: String, CaseIterable, Sendable {
    case openManifest
    case openIntegrityInventory
    case eventJournal
    case notificationData
    case writeData
    case liveFrameData
    case pageData
    case frameData
    case ledgerPending
    case ledgerDurable
    case ledgerAcknowledgement
    case flashDrainPreparation
    case peripheralIdentityBinding
    case recoveryRepair
    case recoveryReplacementPublication
    case recoveryManifestPublication
    case closingData
    case integrityInventory
    case closingManifest

    public static let pageCommitBarriers: [Self] = [
        .pageData,
        .frameData,
        .ledgerPending,
        .ledgerDurable,
    ]
}

public protocol FileSynchronizer: Sendable {
    func synchronize(_ handle: FileHandle, at barrier: CaptureDurabilityBarrier) throws
}

public struct SystemFileSynchronizer: FileSynchronizer {
    public init() {}

    public func synchronize(_ handle: FileHandle, at _: CaptureDurabilityBarrier) throws {
        try handle.synchronize()
    }
}

public protocol CaptureFileWriter: Sendable {
    func append(_ data: Data, to handle: FileHandle, file: CaptureBundleFile) throws
}

public struct SystemCaptureFileWriter: CaptureFileWriter {
    public init() {}

    public func append(_ data: Data, to handle: FileHandle, file _: CaptureBundleFile) throws {
        try handle.write(contentsOf: data)
    }
}

public enum CaptureBundleError: Error, Equatable, Sendable {
    case bundleAlreadyExists
    case bundleNotFound
    case bundleClosed
    case invalidBundleExtension
    case invalidCompletionState(CaptureCompletionState)
    case unsupportedSchemaVersion(CaptureSchemaVersion)
    case nonMonotonicEventSequence(expected: UInt64, actual: UInt64)
    case eventSequenceExhausted
    case rawBLEPayloadTooLarge(actual: Int, maximum: Int)
    case invalidPageIndex(Int)
    case peripheralIdentityNotBound
    case peripheralIdentityConflict(expected: UUID, reported: UUID)
    case invalidFlashDrainStorageState
    case flashDrainPreparationTooLate
    case flashDrainStorageSessionConflict(expected: Int, reported: Int)
    case flashDrainOldestPageConflict(
        expected: Int,
        reported: Int,
        acknowledgedThrough: Int?
    )
    case flashPageStorageSessionMismatch(expected: Int, reported: Int?)
    case persistedRangeMismatch(CaptureBundleFile)
    case checkpointFingerprintMismatch(CaptureBundleFile)
    case checkpointReceiptMismatch
    case corruptRecord(file: CaptureBundleFile, offset: Int)
    case invalidLedger
    case uncleanCaptureCannotCloseClean
    case unsafeFilesystemObject(path: String)
    case bundleInUse
}

public actor CaptureBundleWriter {
    public nonisolated let bundleURL: URL
    public private(set) var recoveryWarnings: [CaptureWarning]

    private var metadata: CaptureMetadata
    private let captureID: UUID
    private let createdAt: Date
    private let synchronizer: any FileSynchronizer
    private let fileWriter: any CaptureFileWriter
    private var storage: CaptureBundleStorage?
    private var handles: [CaptureBundleFile: FileHandle]
    private var ledger: PageLedger
    private var lastEventSequence: UInt64?
    private var terminalIOFailure = false
    private var closedManifest: CaptureManifest?

    public init(
        parentDirectory: URL,
        metadata: CaptureMetadata,
        synchronizer: any FileSynchronizer = SystemFileSynchronizer(),
        fileWriter: any CaptureFileWriter = SystemCaptureFileWriter()
    ) throws {
        let setup = try Self.createBundle(
            parentDirectory: parentDirectory,
            metadata: metadata,
            synchronizer: synchronizer
        )
        self.bundleURL = setup.bundleURL
        self.metadata = metadata
        self.captureID = setup.captureID
        self.createdAt = setup.createdAt
        self.synchronizer = synchronizer
        self.fileWriter = fileWriter
        self.storage = setup.storage
        self.handles = setup.handles
        self.ledger = PageLedger(expectedStartIndex: metadata.expectedOldestPage)
        self.lastEventSequence = nil
        self.recoveryWarnings = []
    }

    public init(
        reopening bundleURL: URL,
        synchronizer: any FileSynchronizer = SystemFileSynchronizer(),
        fileWriter: any CaptureFileWriter = SystemCaptureFileWriter()
    ) throws {
        try self.init(
            reopening: bundleURL,
            synchronizer: synchronizer,
            fileWriter: fileWriter,
            publishesOpenManifest: true
        )
    }

    /// Reopens an already-verified checkpoint without changing its manifest bytes.
    public init(
        reopeningVerifiedCheckpoint bundleURL: URL,
        synchronizer: any FileSynchronizer = SystemFileSynchronizer(),
        fileWriter: any CaptureFileWriter = SystemCaptureFileWriter()
    ) throws {
        try self.init(
            reopening: bundleURL,
            synchronizer: synchronizer,
            fileWriter: fileWriter,
            publishesOpenManifest: false
        )
    }

    private init(
        reopening bundleURL: URL,
        synchronizer: any FileSynchronizer,
        fileWriter: any CaptureFileWriter,
        publishesOpenManifest: Bool
    ) throws {
        let setup = try Self.reopenBundle(
            bundleURL: bundleURL,
            synchronizer: synchronizer,
            publishesOpenManifest: publishesOpenManifest
        )
        self.bundleURL = bundleURL
        self.metadata = setup.manifest.metadata
        self.captureID = setup.manifest.captureID
        self.createdAt = setup.manifest.createdAt
        self.synchronizer = synchronizer
        self.fileWriter = fileWriter
        self.storage = setup.storage
        self.handles = setup.handles
        self.ledger = setup.ledger
        self.lastEventSequence = setup.lastEventSequence
        self.recoveryWarnings = setup.warnings
    }

    public func appendBLE(_ event: BLEJournalEvent) throws {
        try requireWritable()
        if let lastEventSequence {
            guard lastEventSequence < UInt64.max else {
                throw CaptureBundleError.eventSequenceExhausted
            }
            let expected = lastEventSequence + 1
            guard event.sequence == expected else {
                throw CaptureBundleError.nonMonotonicEventSequence(
                    expected: expected,
                    actual: event.sequence
                )
            }
        }
        try Self.validateRawBLEPayloadSize(event)

        do {
            let eventBytes = try Self.ndjsonEncoder.encodeLine(event)
            let eventWrite = try append(eventBytes, to: .events)
            try synchronize(.events, at: .eventJournal)
            try verify(eventWrite)

            if let rawFile = Self.rawFile(for: event.kind) {
                let rawWrite = try append(
                    BinaryRecordCodec.encode(Self.rawRecord(for: event, in: rawFile)),
                    to: rawFile
                )
                let rawBarrier: CaptureDurabilityBarrier = rawFile == .notifications
                    ? .notificationData
                    : .writeData
                try synchronize(rawWrite.file, at: rawBarrier)
                try verify(rawWrite)
            }
            try bindPeripheralIdentityIfNeeded(event.peripheralIdentifier)
            lastEventSequence = event.sequence
        } catch {
            terminalIOFailure = true
            throw error
        }
    }

    public func appendLiveFrames(_ frames: [Data], sourceSequence: UInt64) throws {
        try requireWritable()
        guard !frames.isEmpty else { return }

        do {
            var encoded = Data()
            for frame in frames {
                encoded.append(BinaryRecordCodec.encode(BinaryRecord(
                    kind: .opusFrame,
                    sequence: sourceSequence,
                    monotonicNanoseconds: 0,
                    wallMilliseconds: 0,
                    payload: frame
                )))
            }
            let write = try append(encoded, to: .audioFrames)
            try synchronize(.audioFrames, at: .liveFrameData)
            try verify(write)
        } catch {
            terminalIOFailure = true
            throw error
        }
    }

    /// Durably binds this bundle to the validated device storage generation and its
    /// original oldest page before download mode can begin.
    ///
    /// A later status for the same generation may report an advanced oldest page only
    /// when the local durable ledger proves that every skipped page was acknowledged.
    /// The original anchor remains in the manifest so replay always starts from the
    /// same evidence boundary.
    public func prepareFlashDrain(storageState: StorageState) throws {
        try requireWritable()
        guard metadata.peripheralIdentifier != nil else {
            throw CaptureBundleError.peripheralIdentityNotBound
        }
        guard storageState.oldestFlashPage >= 0,
              storageState.newestFlashPage >= storageState.oldestFlashPage,
              storageState.currentStorageSession >= 0,
              storageState.freeCapturePages >= 0,
              storageState.totalCapturePages >= storageState.freeCapturePages
        else {
            throw CaptureBundleError.invalidFlashDrainStorageState
        }

        let reportedOldest = storageState.oldestFlashPage
        let reportedSession = storageState.currentStorageSession
        switch (metadata.expectedOldestPage, metadata.expectedStorageSession) {
        case (nil, nil):
            try publishInitialFlashDrainAnchor(
                oldestPage: reportedOldest,
                storageSession: reportedSession
            )
        case let (expectedOldest?, nil):
            guard expectedOldest == reportedOldest else {
                throw CaptureBundleError.flashDrainOldestPageConflict(
                    expected: expectedOldest,
                    reported: reportedOldest,
                    acknowledgedThrough: ledger.acknowledgedThrough
                )
            }
            try publishInitialFlashDrainAnchor(
                oldestPage: expectedOldest,
                storageSession: reportedSession
            )
        case (nil, _?):
            throw CaptureBundleError.invalidFlashDrainStorageState
        case let (expectedOldest?, expectedSession?):
            guard expectedSession == reportedSession else {
                throw CaptureBundleError.flashDrainStorageSessionConflict(
                    expected: expectedSession,
                    reported: reportedSession
                )
            }
            guard reportedOldest != expectedOldest else { return }
            guard reportedOldest > expectedOldest,
                  let acknowledgedThrough = ledger.acknowledgedThrough
            else {
                throw CaptureBundleError.flashDrainOldestPageConflict(
                    expected: expectedOldest,
                    reported: reportedOldest,
                    acknowledgedThrough: ledger.acknowledgedThrough
                )
            }
            let firstUnacknowledged = acknowledgedThrough == Int.max
                ? Int.max
                : acknowledgedThrough + 1
            guard reportedOldest <= firstUnacknowledged else {
                throw CaptureBundleError.flashDrainOldestPageConflict(
                    expected: expectedOldest,
                    reported: reportedOldest,
                    acknowledgedThrough: acknowledgedThrough
                )
            }
        }
    }

    public func persistFlashPage(_ page: FlashPage) throws -> PageCommit {
        try requireWritable()
        guard page.index >= 0, let pageSequence = UInt64(exactly: page.index) else {
            throw CaptureBundleError.invalidPageIndex(page.index)
        }
        if let expectedSession = metadata.expectedStorageSession {
            guard let pageSession = page.session,
                  pageSession >= 0,
                  pageSession <= expectedSession else {
                throw CaptureBundleError.flashPageStorageSessionMismatch(
                    expected: expectedSession,
                    reported: page.session
                )
            }
        }

        let pageRecordData = BinaryRecordCodec.encode(BinaryRecord(
            kind: .flashPage,
            sequence: pageSequence,
            monotonicNanoseconds: 0,
            wallMilliseconds: page.timestampMilliseconds,
            payload: page.rawData
        ))
        var frameRecordData = Data()
        for frame in page.opusFrames {
            frameRecordData.append(BinaryRecordCodec.encode(BinaryRecord(
                kind: .opusFrame,
                flags: CaptureBinaryRecordFlags.pageDerivedFrame,
                sequence: pageSequence,
                monotonicNanoseconds: 0,
                wallMilliseconds: page.timestampMilliseconds,
                payload: frame
            )))
        }
        let pendingCommit = PageCommit(
            key: PageKey(session: page.session, index: page.index),
            rawDigest: Digest.sha256(page.rawData),
            pageDigest: Digest.sha256(pageRecordData),
            frameDigests: page.opusFrames.map(Digest.sha256),
            isDurable: false
        )

        do {
            if Self.latestCommit(forIndex: page.index, in: ledger) != nil {
                var candidate = ledger
                let transitionStart = candidate.recordedTransitions.count
                do {
                    try candidate.record(pendingCommit)
                } catch {
                    let transitions = Array(
                        candidate.recordedTransitions.dropFirst(transitionStart)
                    )
                    if !transitions.isEmpty {
                        let write = try append(
                            try Self.encodeLedgerLines(transitions),
                            to: .flashLedger
                        )
                        try synchronize(.flashLedger, at: .ledgerPending)
                        try verify(write)
                        ledger = candidate
                    }
                    throw error
                }

                if let existing = Self.latestCommit(for: pendingCommit.key, in: candidate) {
                    if existing.isDurable {
                        guard let storage,
                              try Self.physicalCommitMatchesExactly(existing, using: storage) else {
                            throw CaptureBundleError.invalidLedger
                        }
                        return existing
                    }
                    guard let storage,
                          try Self.physicalCommitMatchesExactly(existing, using: storage) else {
                        throw CaptureBundleError.invalidLedger
                    }
                    var durableLedger = candidate
                    let durableStart = durableLedger.recordedTransitions.count
                    try durableLedger.markDurable(existing.key)
                    let transitions = Array(
                        durableLedger.recordedTransitions.dropFirst(durableStart)
                    )
                    if !transitions.isEmpty {
                        let write = try append(
                            try Self.encodeLedgerLines(transitions),
                            to: .flashLedger
                        )
                        try synchronize(.flashLedger, at: .ledgerDurable)
                        try verify(write)
                    }
                    ledger = durableLedger
                    return Self.latestCommit(for: existing.key, in: durableLedger) ?? existing
                }
            }

            let pageWrite = try append(pageRecordData, to: .flashPages)
            let frameWrite = frameRecordData.isEmpty
                ? nil
                : try append(frameRecordData, to: .audioFrames)

            var pendingLedger = ledger
            let transitionStart = pendingLedger.recordedTransitions.count
            var ledgerMutationError: Error?
            do {
                try pendingLedger.record(pendingCommit)
            } catch {
                ledgerMutationError = error
            }
            let pendingTransitions = Array(
                pendingLedger.recordedTransitions.dropFirst(transitionStart)
            )
            let pendingLedgerWrite = pendingTransitions.isEmpty
                ? nil
                : try append(try Self.encodeLedgerLines(pendingTransitions), to: .flashLedger)

            try synchronize(.flashPages, at: .pageData)
            if frameWrite != nil {
                try synchronize(.audioFrames, at: .frameData)
            }
            if pendingLedgerWrite != nil {
                try synchronize(.flashLedger, at: .ledgerPending)
                ledger = pendingLedger
            }

            try verify(pageWrite)
            if let frameWrite {
                try verify(frameWrite)
            }
            if let pendingLedgerWrite {
                try verify(pendingLedgerWrite)
            }

            if let ledgerMutationError {
                throw ledgerMutationError
            }

            var durableLedger = pendingLedger
            let durableTransitionStart = durableLedger.recordedTransitions.count
            try durableLedger.markDurable(pendingCommit.key)
            let durableTransitions = Array(
                durableLedger.recordedTransitions.dropFirst(durableTransitionStart)
            )
            if !durableTransitions.isEmpty {
                let durableWrite = try append(
                    try Self.encodeLedgerLines(durableTransitions),
                    to: .flashLedger
                )
                try synchronize(.flashLedger, at: .ledgerDurable)
                try verify(durableWrite)
                ledger = durableLedger
            } else {
                ledger = durableLedger
            }

            return Self.latestCommit(for: pendingCommit.key, in: ledger) ?? PageCommit(
                key: pendingCommit.key,
                rawDigest: pendingCommit.rawDigest,
                pageDigest: pendingCommit.pageDigest,
                frameDigests: pendingCommit.frameDigests,
                isDurable: true
            )
        } catch {
            terminalIOFailure = true
            throw error
        }
    }

    public func acknowledgementDecision(
        mode: AcknowledgementMode,
        manuallyConfirmedThrough: Int?
    ) -> AcknowledgementDecision {
        guard !terminalIOFailure, closedManifest == nil else {
            return .none(reason: "capture bundle is not writable")
        }
        return ledger.decision(mode: mode, manualThrough: manuallyConfirmedThrough)
    }

    public func markAcknowledgementSent(upToIndex index: Int) throws {
        try requireWritable()
        do {
            var candidate = ledger
            let transitionStart = candidate.recordedTransitions.count
            try candidate.markAcknowledged(upToIndex: index)
            let transitions = Array(candidate.recordedTransitions.dropFirst(transitionStart))
            guard !transitions.isEmpty else { return }

            let write = try append(try Self.encodeLedgerLines(transitions), to: .flashLedger)
            try synchronize(.flashLedger, at: .ledgerAcknowledgement)
            try verify(write)
            ledger = candidate
        } catch {
            terminalIOFailure = true
            throw error
        }
    }

    public func ledgerTransitions() -> [PageLedgerRecord] {
        ledger.recordedTransitions
    }

    public func identity() -> CaptureBundleIdentity {
        CaptureBundleIdentity(
            captureID: captureID,
            applicationBuild: metadata.applicationBuild,
            platformVersion: metadata.platformVersion
        )
    }

    /// The device identity recovered from the durable event journal when this
    /// writer was reopened, or bound by the current capture when newly created.
    public func boundPeripheralIdentifier() -> UUID? {
        metadata.peripheralIdentifier
    }

    /// Revalidates the complete durable page set against its physical page/frame
    /// records immediately before a destructive acknowledgement workflow.
    public func validateAcknowledgementReadiness(
        through index: Int,
        peripheralIdentifier: UUID,
        storageSession: Int,
        checkpointFingerprint: CaptureCheckpointFingerprint,
        checkpointReceipt: CaptureCheckpointReceipt
    ) throws {
        try requireWritable()
        guard metadata.peripheralIdentifier == peripheralIdentifier else {
            throw CaptureBundleError.peripheralIdentityConflict(
                expected: metadata.peripheralIdentifier ?? peripheralIdentifier,
                reported: peripheralIdentifier
            )
        }
        guard metadata.expectedStorageSession == storageSession else {
            throw CaptureBundleError.flashDrainStorageSessionConflict(
                expected: metadata.expectedStorageSession ?? storageSession,
                reported: storageSession
            )
        }
        guard let durableThrough = ledger.durableContiguousWatermark,
              index >= 0,
              index <= durableThrough,
              let storage else {
            throw CaptureBundleError.invalidLedger
        }
        guard try CaptureCheckpointReceipt(
            captureID: captureID,
            fingerprint: checkpointFingerprint
        ) == checkpointReceipt else {
            throw CaptureBundleError.checkpointReceiptMismatch
        }
        try Self.validateCheckpointFingerprint(checkpointFingerprint, using: storage)
        try Self.validateDurableLedger(ledger.recordedTransitions, using: storage)
        try Self.validateNoOrphanPhysicalPageRecords(in: ledger, using: storage)
    }

    /// The exact journal sequence a newly constructed transport must allocate next.
    ///
    /// Reopened bundles recover this value from the durable event journal so a restored
    /// CoreBluetooth central cannot restart at zero and violate append ordering.
    public func nextJournalSequence() throws -> UInt64 {
        guard let lastEventSequence else { return 0 }
        guard lastEventSequence < UInt64.max else {
            throw CaptureBundleError.eventSequenceExhausted
        }
        return lastEventSequence + 1
    }

    public func close(_ state: CaptureCompletionState) throws -> CaptureManifest {
        if let closedManifest {
            return closedManifest
        }
        guard state != .open else {
            throw CaptureBundleError.invalidCompletionState(state)
        }
        guard state != .clean || !terminalIOFailure else {
            throw CaptureBundleError.uncleanCaptureCannotCloseClean
        }

        do {
            guard let storage else { throw CaptureBundleError.bundleClosed }
            try storage.validateNamespace()
            for file in Self.handleFiles {
                guard let handle = handles[file] else { continue }
                try synchronizer.synchronize(handle, at: .closingData)
                do {
                    try handle.close()
                    handles.removeValue(forKey: file)
                } catch {
                    handles.removeValue(forKey: file)
                    throw error
                }
            }
            guard handles.isEmpty else { throw CaptureBundleError.bundleClosed }
            try storage.validateNamespace()

            let requireCompleteStreams = state == .clean
            let inventories = try Self.fileInventories(
                using: storage,
                requireCompleteStreams: requireCompleteStreams
            )
            let counts = try Self.captureCounts(
                using: storage,
                requireCompleteStreams: requireCompleteStreams
            )
            let digests: [CaptureFileDigest]
            if state == .clean {
                digests = try Self.digestInventories(using: storage)
                let inventory = CaptureDigestInventory(files: digests)
                try storage.replace(
                    .integrityInventory,
                    data: try Self.manifestEncoder.encode(inventory),
                    synchronizer: synchronizer,
                    barrier: .integrityInventory
                )
                try storage.validateNamespace()
            } else {
                digests = []
            }

            let manifest = CaptureManifest(
                captureID: captureID,
                completionState: state,
                createdAt: createdAt,
                closedAt: Self.currentWholeSecond(),
                metadata: metadata,
                warnings: recoveryWarnings,
                counts: counts,
                files: inventories,
                digests: digests
            )
            try storage.prepareForManifestPublication()
            try storage.replace(
                .manifest,
                data: try Self.manifestEncoder.encode(manifest),
                synchronizer: synchronizer,
                barrier: .closingManifest
            )
            try storage.validateNamespace()
            closedManifest = manifest
            storage.release()
            self.storage = nil
            return manifest
        } catch {
            terminalIOFailure = true
            throw error
        }
    }

    private func requireWritable() throws {
        guard closedManifest == nil else { throw CaptureBundleError.bundleClosed }
        guard !terminalIOFailure else { throw CaptureBundleError.bundleClosed }
    }

    private func publishInitialFlashDrainAnchor(
        oldestPage: Int,
        storageSession: Int
    ) throws {
        guard let storage else { throw CaptureBundleError.bundleClosed }
        guard ledger.recordedTransitions.isEmpty,
              try storage.read(.flashPages).isEmpty,
              try storage.read(.flashLedger).isEmpty
        else {
            throw CaptureBundleError.flashDrainPreparationTooLate
        }

        let updatedMetadata = CaptureMetadata(
            applicationBuild: metadata.applicationBuild,
            platformVersion: metadata.platformVersion,
            bindingID: metadata.bindingID,
            peripheralIdentifier: metadata.peripheralIdentifier,
            advertisedName: metadata.advertisedName,
            advertisedIdentity: metadata.advertisedIdentity,
            expectedOldestPage: oldestPage,
            expectedStorageSession: storageSession,
            protocolAssumptions: metadata.protocolAssumptions
        )
        let openManifest = CaptureManifest(
            captureID: captureID,
            completionState: .open,
            createdAt: createdAt,
            metadata: updatedMetadata,
            warnings: recoveryWarnings
        )
        do {
            try storage.replace(
                .manifest,
                data: try Self.manifestEncoder.encode(openManifest),
                synchronizer: synchronizer,
                barrier: .flashDrainPreparation
            )
            metadata = updatedMetadata
            ledger = PageLedger(expectedStartIndex: oldestPage)
        } catch {
            terminalIOFailure = true
            throw error
        }
    }

    private func bindPeripheralIdentityIfNeeded(_ reportedIdentifier: UUID?) throws {
        guard let reportedIdentifier else { return }
        if let expectedIdentifier = metadata.peripheralIdentifier {
            guard expectedIdentifier == reportedIdentifier else {
                throw CaptureBundleError.peripheralIdentityConflict(
                    expected: expectedIdentifier,
                    reported: reportedIdentifier
                )
            }
            return
        }
        guard let storage else { throw CaptureBundleError.bundleClosed }
        let updatedMetadata = Self.metadata(
            metadata,
            bindingPeripheralIdentifier: reportedIdentifier
        )
        let openManifest = Self.openManifest(
            captureID: captureID,
            createdAt: createdAt,
            metadata: updatedMetadata,
            warnings: recoveryWarnings
        )
        try storage.replace(
            .manifest,
            data: try Self.manifestEncoder.encode(openManifest),
            synchronizer: synchronizer,
            barrier: .peripheralIdentityBinding
        )
        metadata = updatedMetadata
    }

    private func append(_ data: Data, to file: CaptureBundleFile) throws -> WrittenRange {
        guard let storage else { throw CaptureBundleError.bundleClosed }
        try storage.validate(file)
        guard let handle = handles[file] else { throw CaptureBundleError.bundleClosed }
        let offset = try handle.seekToEnd()
        do {
            try fileWriter.append(data, to: handle, file: file)
        } catch {
            try storage.validate(file)
            throw error
        }
        try storage.validate(file)
        return WrittenRange(
            file: file,
            offset: offset,
            bytes: data,
            digest: Digest.sha256(data)
        )
    }

    private func synchronize(_ file: CaptureBundleFile, at barrier: CaptureDurabilityBarrier) throws {
        guard let handle = handles[file] else { throw CaptureBundleError.bundleClosed }
        try synchronizer.synchronize(handle, at: barrier)
    }

    private func verify(_ write: WrittenRange) throws {
        guard let storage else { throw CaptureBundleError.bundleClosed }
        let bytes = try storage.read(
            write.file,
            offset: write.offset,
            count: write.bytes.count
        )
        guard bytes == write.bytes, Digest.sha256(bytes) == write.digest else {
            throw CaptureBundleError.persistedRangeMismatch(write.file)
        }
    }
}

private extension CaptureBundleWriter {
    struct WrittenRange {
        let file: CaptureBundleFile
        let offset: UInt64
        let bytes: Data
        let digest: SHA256Digest
    }

    struct NewBundleSetup {
        let bundleURL: URL
        let captureID: UUID
        let createdAt: Date
        let storage: CaptureBundleStorage
        let handles: [CaptureBundleFile: FileHandle]
    }

    struct ReopenSetup {
        let manifest: CaptureManifest
        let storage: CaptureBundleStorage
        let handles: [CaptureBundleFile: FileHandle]
        let ledger: PageLedger
        let lastEventSequence: UInt64?
        let warnings: [CaptureWarning]
    }

    struct PhysicalCommitFacts {
        let pageData: Data
        let pagesBySequence: [UInt64: [DecodedBinaryRecord]]
        let frameDigestsBySequence: [UInt64: [SHA256Digest]]

        func exactlyMatches(_ commit: PageCommit) -> Bool {
            guard commit.key.index >= 0,
                  let sequence = UInt64(exactly: commit.key.index),
                  let pages = pagesBySequence[sequence],
                  pages.count == 1,
                  let page = pages.first,
                  Digest.sha256(page.record.payload) == commit.rawDigest,
                  Digest.sha256(Data(pageData[page.offset ..< page.nextOffset]))
                    == commit.pageDigest else {
                return false
            }
            return (frameDigestsBySequence[sequence] ?? []) == commit.frameDigests
        }
    }

    struct RawBLERecoveryPlan {
        let file: CaptureBundleFile
        let event: BLEJournalEvent
        let existingData: Data
    }

    static let handleFiles: [CaptureBundleFile] = [
        .events,
        .notifications,
        .writes,
        .audioFrames,
        .flashPages,
        .flashLedger,
    ]

    static let immutableFiles: [CaptureBundleFile] = [
        .events,
        .notifications,
        .writes,
        .audioFrames,
        .flashPages,
        .flashLedger,
        .diagnosticsLog,
    ]

    static let checkpointPrefixFiles: Set<CaptureBundleFile> = [
        .events,
        .notifications,
        .writes,
    ]

    static var manifestEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    static var manifestDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static var ndjsonEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static func createBundle(
        parentDirectory: URL,
        metadata: CaptureMetadata,
        synchronizer: any FileSynchronizer
    ) throws -> NewBundleSetup {
        let captureID = UUID()
        let createdAt = currentWholeSecond()
        let bundleName = captureID.uuidString.lowercased() + ".pendantcapture"
        let bundleURL = parentDirectory.appendingPathComponent(
            bundleName,
            isDirectory: true
        )
        let storage = try CaptureBundleStorage.create(
            parentDirectory: parentDirectory,
            bundleName: bundleName
        )
        var handles: [CaptureBundleFile: FileHandle] = [:]
        do {
            let emptyIntegrity = CaptureDigestInventory(files: [])
            try storage.writeInitial(
                try manifestEncoder.encode(emptyIntegrity),
                to: .integrityInventory,
                synchronizer: synchronizer,
                barrier: .openIntegrityInventory
            )

            let manifest = CaptureManifest(
                captureID: captureID,
                completionState: .open,
                createdAt: createdAt,
                metadata: metadata
            )
            try storage.writeInitial(
                try manifestEncoder.encode(manifest),
                to: .manifest,
                synchronizer: synchronizer,
                barrier: .openManifest
            )

            handles = try storage.openAppendHandles(for: handleFiles)
            try storage.publish()
            return NewBundleSetup(
                bundleURL: bundleURL,
                captureID: captureID,
                createdAt: createdAt,
                storage: storage,
                handles: handles
            )
        } catch {
            for handle in handles.values { try? handle.close() }
            storage.release()
            throw error
        }
    }

    static func reopenBundle(
        bundleURL: URL,
        synchronizer: any FileSynchronizer,
        publishesOpenManifest: Bool
    ) throws -> ReopenSetup {
        guard bundleURL.pathExtension == "pendantcapture" else {
            throw CaptureBundleError.invalidBundleExtension
        }
        let storage = try CaptureBundleStorage.open(bundleURL: bundleURL)

        let manifestData = try storage.read(.manifest)
        var manifest = try manifestDecoder.decode(CaptureManifest.self, from: manifestData)
        guard manifest.schemaVersion.major == CaptureSchemaVersion.current.major,
              manifest.schemaVersion.minor <= CaptureSchemaVersion.current.minor
        else {
            throw CaptureBundleError.unsupportedSchemaVersion(manifest.schemaVersion)
        }
        guard manifest.completionState != .clean else {
            throw CaptureBundleError.bundleClosed
        }

        // Identity conflicts are safety failures, not recoverable tails. Inspect only
        // complete durable event lines before any recovery operation can truncate a
        // file. A rejected mixed-device bundle is therefore byte-for-byte unchanged.
        let durableEventPrefix: [BLEJournalEvent] = try readNDJSONPrefixWithoutMutation(
            file: .events,
            using: storage
        )
        try validateRecoverableEventJournal(durableEventPrefix)
        let recoveredPeripheralIdentifier = try validatedPeripheralIdentifier(
            manifestIdentifier: manifest.metadata.peripheralIdentifier,
            events: durableEventPrefix
        )

        var warnings: [CaptureWarning] = []
        for file in [CaptureBundleFile.notifications, .writes, .audioFrames, .flashPages] {
            try repairBinaryTail(
                file: file,
                using: storage,
                synchronizer: synchronizer,
                warnings: &warnings
            )
        }

        let events: [BLEJournalEvent] = try readNDJSON(
            file: .events,
            using: storage,
            synchronizer: synchronizer,
            warnings: &warnings
        )
        try validateRecoverableEventJournal(events)
        let previousSequence = events.last?.sequence
        try reconcileRawBLEStreams(
            with: events,
            using: storage,
            synchronizer: synchronizer,
            warnings: &warnings
        )

        let ledgerRecords: [PageLedgerRecord] = try readNDJSON(
            file: .flashLedger,
            using: storage,
            synchronizer: synchronizer,
            warnings: &warnings
        )
        if let expectedSession = manifest.metadata.expectedStorageSession,
           ledgerRecords.contains(where: { record in
               guard case .pageCommit(let commit) = record else { return false }
               guard let pageSession = commit.key.session else { return true }
               return pageSession < 0 || pageSession > expectedSession
           }) {
            throw CaptureBundleError.invalidLedger
        }
        let ledger: PageLedger
        do {
            ledger = try PageLedger(
                expectedStartIndex: manifest.metadata.expectedOldestPage,
                recordedTransitions: ledgerRecords
            )
        } catch {
            throw CaptureBundleError.invalidLedger
        }
        try validateDurableLedger(ledgerRecords, using: storage)
        try storage.validateNamespace()

        let recoveredMetadata = recoveredPeripheralIdentifier.map {
            metadata(manifest.metadata, bindingPeripheralIdentifier: $0)
        } ?? manifest.metadata
        let recoveredWarnings = manifest.warnings + warnings

        if publishesOpenManifest {
            let open = openManifest(
                captureID: manifest.captureID,
                createdAt: manifest.createdAt,
                metadata: recoveredMetadata,
                warnings: recoveredWarnings
            )
            try storage.replace(
                .manifest,
                data: try manifestEncoder.encode(open),
                synchronizer: synchronizer,
                barrier: .recoveryManifestPublication
            )
            manifest = open
        } else if recoveredMetadata != manifest.metadata {
            let open = openManifest(
                captureID: manifest.captureID,
                createdAt: manifest.createdAt,
                metadata: recoveredMetadata,
                warnings: recoveredWarnings
            )
            try storage.replace(
                .manifest,
                data: try manifestEncoder.encode(open),
                synchronizer: synchronizer,
                barrier: .peripheralIdentityBinding
            )
            manifest = open
        }

        return ReopenSetup(
            manifest: manifest,
            storage: storage,
            handles: try storage.openAppendHandles(for: handleFiles),
            ledger: ledger,
            lastEventSequence: previousSequence,
            warnings: warnings
        )
    }

    static func repairBinaryTail(
        file: CaptureBundleFile,
        using storage: CaptureBundleStorage,
        synchronizer: any FileSynchronizer,
        warnings: inout [CaptureWarning]
    ) throws {
        let data = try storage.read(file)
        let scan = BinaryRecordCodec.scan(data)
        switch scan.terminalState {
        case .complete:
            return
        case .truncatedTail:
            try storage.truncate(
                file,
                at: UInt64(scan.lastValidOffset),
                synchronizer: synchronizer,
                barrier: .recoveryRepair
            )
            warnings.append(CaptureWarning(
                code: "truncated_tail",
                message: "Ignored a truncated final record during capture recovery.",
                file: file.rawValue,
                offset: scan.lastValidOffset
            ))
        case .corrupt:
            throw CaptureBundleError.corruptRecord(
                file: file,
                offset: errorOffset(scan.error) ?? scan.lastValidOffset
            )
        }
    }

    static func reconcileRawBLEStreams(
        with events: [BLEJournalEvent],
        using storage: CaptureBundleStorage,
        synchronizer: any FileSynchronizer,
        warnings: inout [CaptureWarning]
    ) throws {
        var recoveryPlans: [RawBLERecoveryPlan] = []

        for file in [CaptureBundleFile.notifications, .writes] {
            let data = try storage.read(file)
            let scan = BinaryRecordCodec.scan(data)
            guard scan.terminalState == .complete else {
                throw CaptureBundleError.corruptRecord(
                    file: file,
                    offset: errorOffset(scan.error) ?? scan.lastValidOffset
                )
            }
            let expectedEvents = events.filter { rawFile(for: $0.kind) == file }
            let records = scan.records

            for index in 0 ..< min(records.count, expectedEvents.count) {
                guard records[index].record == rawRecord(
                    for: expectedEvents[index],
                    in: file
                ) else {
                    throw CaptureBundleError.corruptRecord(
                        file: file,
                        offset: records[index].offset
                    )
                }
            }

            guard records.count <= expectedEvents.count else {
                throw CaptureBundleError.corruptRecord(
                    file: file,
                    offset: records[expectedEvents.count].offset
                )
            }
            let missingCount = expectedEvents.count - records.count
            guard missingCount <= 1 else {
                throw CaptureBundleError.corruptRecord(
                    file: file,
                    offset: scan.lastValidOffset
                )
            }
            guard missingCount == 1 else { continue }

            let missingEvent = expectedEvents[records.count]
            guard missingEvent.sequence == events.last?.sequence else {
                throw CaptureBundleError.corruptRecord(
                    file: file,
                    offset: scan.lastValidOffset
                )
            }
            recoveryPlans.append(RawBLERecoveryPlan(
                file: file,
                event: missingEvent,
                existingData: data
            ))
        }

        guard recoveryPlans.count <= 1 else {
            let rejected = recoveryPlans[1]
            throw CaptureBundleError.corruptRecord(
                file: rejected.file,
                offset: rejected.existingData.count
            )
        }
        guard let recovery = recoveryPlans.first else { return }

        let recordBytes = BinaryRecordCodec.encode(
            rawRecord(for: recovery.event, in: recovery.file)
        )
        var repairedData = recovery.existingData
        let repairedOffset = repairedData.count
        repairedData.append(recordBytes)
        try storage.replace(
            recovery.file,
            data: repairedData,
            synchronizer: synchronizer,
            barrier: .recoveryRepair
        )
        let persistedBytes = try storage.read(
            recovery.file,
            offset: UInt64(repairedOffset),
            count: recordBytes.count
        )
        guard persistedBytes == recordBytes,
              Digest.sha256(persistedBytes) == Digest.sha256(recordBytes) else {
            throw CaptureBundleError.persistedRangeMismatch(recovery.file)
        }
        warnings.append(CaptureWarning(
            code: "reconstructed_raw_ble_record",
            message: "Reconstructed one final raw BLE record from its durable journal event.",
            file: recovery.file.rawValue,
            offset: repairedOffset
        ))
    }

    static func readNDJSON<T: Decodable>(
        file: CaptureBundleFile,
        using storage: CaptureBundleStorage,
        synchronizer: any FileSynchronizer,
        warnings: inout [CaptureWarning]
    ) throws -> [T] {
        let data = try storage.read(file)
        let lastNewline = data.lastIndex(of: 0x0A)
        let validEnd = lastNewline.map { data.distance(from: data.startIndex, to: $0) + 1 } ?? 0
        var records: [T] = []
        var offset = 0
        while offset < validEnd {
            guard let newline = data[offset ..< validEnd].firstIndex(of: 0x0A),
                  newline > offset else {
                throw CaptureBundleError.corruptRecord(file: file, offset: offset)
            }
            let line = data[offset ..< newline]
            do {
                records.append(try JSONDecoder().decode(T.self, from: Data(line)))
            } catch {
                throw CaptureBundleError.corruptRecord(file: file, offset: offset)
            }
            offset = newline + 1
        }
        if validEnd < data.count {
            try storage.truncate(
                file,
                at: UInt64(validEnd),
                synchronizer: synchronizer,
                barrier: .recoveryRepair
            )
            warnings.append(CaptureWarning(
                code: "truncated_tail",
                message: "Ignored a truncated final NDJSON record during capture recovery.",
                file: file.rawValue,
                offset: validEnd
            ))
        }
        return records
    }

    static func readNDJSONPrefixWithoutMutation<T: Decodable>(
        file: CaptureBundleFile,
        using storage: CaptureBundleStorage
    ) throws -> [T] {
        let data = try storage.read(file)
        let validEnd = data.lastIndex(of: 0x0A).map { $0 + 1 } ?? 0
        var records: [T] = []
        var offset = 0
        while offset < validEnd {
            guard let newline = data[offset ..< validEnd].firstIndex(of: 0x0A),
                  newline > offset else {
                throw CaptureBundleError.corruptRecord(file: file, offset: offset)
            }
            do {
                records.append(try JSONDecoder().decode(T.self, from: Data(data[offset ..< newline])))
            } catch {
                throw CaptureBundleError.corruptRecord(file: file, offset: offset)
            }
            offset = newline + 1
        }
        return records
    }

    static func validateRecoverableEventJournal(_ events: [BLEJournalEvent]) throws {
        var previousSequence: UInt64?
        for event in events {
            if let previousSequence {
                guard previousSequence < UInt64.max,
                      event.sequence == previousSequence + 1 else {
                    throw CaptureBundleError.corruptRecord(file: .events, offset: 0)
                }
            }
            try validateRawBLEPayloadSize(event)
            previousSequence = event.sequence
        }
    }

    static func validatedPeripheralIdentifier(
        manifestIdentifier: UUID?,
        events: [BLEJournalEvent]
    ) throws -> UUID? {
        var expectedIdentifier = manifestIdentifier
        for event in events {
            guard let reportedIdentifier = event.peripheralIdentifier else { continue }
            if let expectedIdentifier, expectedIdentifier != reportedIdentifier {
                throw CaptureBundleError.peripheralIdentityConflict(
                    expected: expectedIdentifier,
                    reported: reportedIdentifier
                )
            }
            expectedIdentifier = reportedIdentifier
        }
        return expectedIdentifier
    }

    static func metadata(
        _ metadata: CaptureMetadata,
        bindingPeripheralIdentifier peripheralIdentifier: UUID
    ) -> CaptureMetadata {
        CaptureMetadata(
            applicationBuild: metadata.applicationBuild,
            platformVersion: metadata.platformVersion,
            bindingID: metadata.bindingID,
            peripheralIdentifier: peripheralIdentifier,
            advertisedName: metadata.advertisedName,
            advertisedIdentity: metadata.advertisedIdentity,
            expectedOldestPage: metadata.expectedOldestPage,
            expectedStorageSession: metadata.expectedStorageSession,
            protocolAssumptions: metadata.protocolAssumptions
        )
    }

    static func openManifest(
        captureID: UUID,
        createdAt: Date,
        metadata: CaptureMetadata,
        warnings: [CaptureWarning]
    ) -> CaptureManifest {
        CaptureManifest(
            captureID: captureID,
            completionState: .open,
            createdAt: createdAt,
            metadata: metadata,
            warnings: warnings
        )
    }

    static func fileInventories(
        using storage: CaptureBundleStorage,
        requireCompleteStreams: Bool
    ) throws -> [CaptureFileInventory] {
        try immutableFiles.map { file in
            let data = try storage.read(file)
            return CaptureFileInventory(
                path: file.rawValue,
                byteCount: UInt64(data.count),
                recordCount: try recordCount(
                    for: file,
                    data: data,
                    requireCompleteStream: requireCompleteStreams
                )
            )
        }
    }

    static func digestInventories(using storage: CaptureBundleStorage) throws -> [CaptureFileDigest] {
        try immutableFiles.map { file in
            CaptureFileDigest(
                path: file.rawValue,
                sha256: try storage.digest(file).hexString
            )
        }
    }

    static func validateCheckpointFingerprint(
        _ checkpoint: CaptureCheckpointFingerprint,
        using storage: CaptureBundleStorage
    ) throws {
        let expectedFiles = Set(CaptureBundleFile.allCases)
        guard Set(checkpoint.files.keys) == expectedFiles else {
            throw CaptureBundleError.invalidLedger
        }

        for file in CaptureBundleFile.allCases {
            guard let expected = checkpoint.files[file] else {
                throw CaptureBundleError.invalidLedger
            }
            let currentByteCount = try storage.byteCount(file)
            if checkpointPrefixFiles.contains(file) {
                guard currentByteCount >= expected.byteCount else {
                    throw CaptureBundleError.checkpointFingerprintMismatch(file)
                }
            } else if currentByteCount != expected.byteCount {
                throw CaptureBundleError.checkpointFingerprintMismatch(file)
            }
            guard try storage.digest(file, prefixByteCount: expected.byteCount)
                == expected.sha256 else {
                throw CaptureBundleError.checkpointFingerprintMismatch(file)
            }
        }
    }

    static func recordCount(
        for file: CaptureBundleFile,
        data: Data,
        requireCompleteStream: Bool
    ) throws -> UInt64? {
        switch file {
        case .events:
            if requireCompleteStream {
                let events: [BLEJournalEvent] = try decodeCompleteNDJSON(data, file: file)
                return UInt64(events.count)
            }
            return UInt64(data.filter { $0 == 0x0A }.count)
        case .flashLedger:
            if requireCompleteStream {
                let records: [PageLedgerRecord] = try decodeCompleteNDJSON(data, file: file)
                return UInt64(records.count)
            }
            return UInt64(data.filter { $0 == 0x0A }.count)
        case .notifications, .writes, .audioFrames, .flashPages:
            let scan = BinaryRecordCodec.scan(data)
            if requireCompleteStream {
                try requireComplete(scan, file: file)
            }
            return UInt64(scan.records.count)
        default:
            return nil
        }
    }

    static func captureCounts(
        using storage: CaptureBundleStorage,
        requireCompleteStreams: Bool
    ) throws -> CaptureCounts {
        let eventData = try storage.read(.events)
        let eventCount: Int
        if requireCompleteStreams {
            let events: [BLEJournalEvent] = try decodeCompleteNDJSON(eventData, file: .events)
            eventCount = events.count
        } else {
            eventCount = eventData.filter { $0 == 0x0A }.count
        }
        let notificationScan = BinaryRecordCodec.scan(
            try storage.read(.notifications)
        )
        let writeScan = BinaryRecordCodec.scan(
            try storage.read(.writes)
        )
        let frameScan = BinaryRecordCodec.scan(
            try storage.read(.audioFrames)
        )
        let pageScan = BinaryRecordCodec.scan(
            try storage.read(.flashPages)
        )
        if requireCompleteStreams {
            try requireComplete(notificationScan, file: .notifications)
            try requireComplete(writeScan, file: .writes)
            try requireComplete(frameScan, file: .audioFrames)
            try requireComplete(pageScan, file: .flashPages)
        }
        return CaptureCounts(
            notifications: UInt64(notificationScan.records.count),
            writes: UInt64(writeScan.records.count),
            opusFrames: UInt64(frameScan.records.count),
            flashPages: UInt64(pageScan.records.count),
            events: UInt64(eventCount)
        )
    }

    static func decodeCompleteNDJSON<T: Decodable>(
        _ data: Data,
        file: CaptureBundleFile
    ) throws -> [T] {
        guard data.isEmpty || data.last == 0x0A else {
            throw CaptureBundleError.corruptRecord(
                file: file,
                offset: (data.lastIndex(of: 0x0A) ?? -1) + 1
            )
        }
        var records: [T] = []
        var offset = 0
        while offset < data.count {
            guard let newline = data[offset...].firstIndex(of: 0x0A), newline > offset else {
                throw CaptureBundleError.corruptRecord(file: file, offset: offset)
            }
            do {
                records.append(try JSONDecoder().decode(T.self, from: Data(data[offset ..< newline])))
            } catch {
                throw CaptureBundleError.corruptRecord(file: file, offset: offset)
            }
            offset = newline + 1
        }
        return records
    }

    static func requireComplete(
        _ scan: BinaryRecordScan,
        file: CaptureBundleFile
    ) throws {
        guard scan.terminalState == .complete else {
            throw CaptureBundleError.corruptRecord(
                file: file,
                offset: errorOffset(scan.error) ?? scan.lastValidOffset
            )
        }
    }

    static func encodeLedgerLines(_ records: [PageLedgerRecord]) throws -> Data {
        var data = Data()
        for record in records {
            data.append(try ndjsonEncoder.encodeLine(record))
        }
        return data
    }

    static func latestCommit(for key: PageKey, in ledger: PageLedger) -> PageCommit? {
        for transition in ledger.recordedTransitions.reversed() {
            if case .pageCommit(let commit) = transition, commit.key == key {
                return commit
            }
        }
        return nil
    }

    static func latestCommit(forIndex index: Int, in ledger: PageLedger) -> PageCommit? {
        for transition in ledger.recordedTransitions.reversed() {
            if case .pageCommit(let commit) = transition, commit.key.index == index {
                return commit
            }
        }
        return nil
    }

    static func physicalCommitMatchesExactly(
        _ commit: PageCommit,
        using storage: CaptureBundleStorage
    ) throws -> Bool {
        try physicalCommitFacts(using: storage).exactlyMatches(commit)
    }

    static func physicalCommitFacts(
        using storage: CaptureBundleStorage
    ) throws -> PhysicalCommitFacts {
        let pageData = try storage.read(.flashPages)
        let pageScan = BinaryRecordCodec.scan(pageData)
        let frameScan = BinaryRecordCodec.scan(try storage.read(.audioFrames))
        guard pageScan.terminalState == .complete,
              frameScan.terminalState == .complete else {
            throw CaptureBundleError.invalidLedger
        }
        let pagesBySequence = Dictionary(
            grouping: pageScan.records.filter { $0.record.kind == .flashPage },
            by: { $0.record.sequence }
        )
        let pageDerivedFrames = frameScan.records.compactMap { decoded
            -> (sequence: UInt64, digest: SHA256Digest)? in
            guard decoded.record.kind == .opusFrame,
                  decoded.record.flags == CaptureBinaryRecordFlags.pageDerivedFrame else {
                return nil
            }
            return (decoded.record.sequence, Digest.sha256(decoded.record.payload))
        }
        let frameDigestsBySequence = Dictionary(
            grouping: pageDerivedFrames,
            by: \.sequence
        ).mapValues { $0.map(\.digest) }
        return PhysicalCommitFacts(
            pageData: pageData,
            pagesBySequence: pagesBySequence,
            frameDigestsBySequence: frameDigestsBySequence
        )
    }

    static func validateDurableLedger(
        _ records: [PageLedgerRecord],
        using storage: CaptureBundleStorage
    ) throws {
        let physicalFacts = try physicalCommitFacts(using: storage)
        for record in records {
            guard case .pageCommit(let commit) = record, commit.isDurable else { continue }
            guard physicalFacts.exactlyMatches(commit) else {
                throw CaptureBundleError.invalidLedger
            }
        }
    }

    static func validateNoOrphanPhysicalPageRecords(
        in ledger: PageLedger,
        using storage: CaptureBundleStorage
    ) throws {
        let committedSequences = Set(ledger.recordedTransitions.compactMap { record -> UInt64? in
            guard case .pageCommit(let commit) = record else { return nil }
            return UInt64(exactly: commit.key.index)
        })
        let pageScan = BinaryRecordCodec.scan(try storage.read(.flashPages))
        let frameScan = BinaryRecordCodec.scan(try storage.read(.audioFrames))
        guard pageScan.terminalState == .complete,
              frameScan.terminalState == .complete,
              pageScan.records.allSatisfy({ committedSequences.contains($0.record.sequence) }),
              frameScan.records.allSatisfy({ decoded in
                  decoded.record.flags != CaptureBinaryRecordFlags.pageDerivedFrame
                      || committedSequences.contains(decoded.record.sequence)
              }) else {
            throw CaptureBundleError.invalidLedger
        }
    }

    static func rawFile(for kind: BLEJournalEventKind) -> CaptureBundleFile? {
        switch kind {
        case .notification:
            return .notifications
        case .writeRequested, .writeCompleted:
            return .writes
        default:
            return nil
        }
    }

    static func validateRawBLEPayloadSize(_ event: BLEJournalEvent) throws {
        guard rawFile(for: event.kind) != nil else { return }
        let actualByteCount = event.payload?.count ?? 0
        guard actualByteCount <= BinaryRecordCodec.maximumPayloadByteCount else {
            throw CaptureBundleError.rawBLEPayloadTooLarge(
                actual: actualByteCount,
                maximum: BinaryRecordCodec.maximumPayloadByteCount
            )
        }
    }

    static func rawRecord(
        for event: BLEJournalEvent,
        in file: CaptureBundleFile
    ) -> BinaryRecord {
        BinaryRecord(
            kind: file == .notifications ? .notification : .write,
            sequence: event.sequence,
            monotonicNanoseconds: event.monotonicNanoseconds,
            wallMilliseconds: event.wallMilliseconds,
            payload: event.payload ?? Data()
        )
    }

    static func errorOffset(_ error: BinaryRecordCodecError?) -> Int? {
        switch error {
        case .invalidOffset(let offset),
             .invalidMagic(let offset),
             .unsupportedVersion(_, let offset),
             .unsupportedKind(_, let offset),
             .payloadTooLarge(_, _, let offset),
             .checksumMismatch(let offset, _, _),
             .corruptRecord(let offset),
             .truncatedRecord(let offset, _, _):
            return offset
        case nil:
            return nil
        }
    }

    static func currentWholeSecond() -> Date {
        Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
    }

}

private extension JSONEncoder {
    func encodeLine<T: Encodable>(_ value: T) throws -> Data {
        var data = try encode(value)
        data.append(0x0A)
        return data
    }
}
