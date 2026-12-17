import Foundation
import PendantProtocol
#if canImport(Darwin)
import Darwin
#endif

public enum VerificationSeverity: Int, Codable, Comparable, Sendable {
    case valid = 0
    case warning = 1
    case error = 2

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum VerificationIssueCategory: String, Codable, Sendable {
    case invalidData
    case operational
}

public struct VerificationIssue: Codable, Equatable, Sendable {
    public let code: String
    public let message: String
    public let severity: VerificationSeverity
    public let file: String?
    public let offset: Int?

    public init(
        code: String,
        message: String,
        severity: VerificationSeverity,
        file: String? = nil,
        offset: Int? = nil
    ) {
        self.code = code
        self.message = message
        self.severity = severity
        self.file = file
        self.offset = offset
    }

    public var category: VerificationIssueCategory {
        switch code {
        case "bundle_io_error", "unsupported_platform", "source_changed_during_verification":
            .operational
        default:
            .invalidData
        }
    }
}

public struct VerificationReport: Codable, Equatable, Sendable {
    public let manifest: CaptureManifest?
    public let issues: [VerificationIssue]

    public var severity: VerificationSeverity {
        issues.map(\.severity).max() ?? .valid
    }

    public var isValid: Bool { severity != .error }

    public var errorCategory: VerificationIssueCategory? {
        let errors = issues.filter { $0.severity == .error }
        guard !errors.isEmpty else { return nil }
        return errors.contains { $0.category == .operational }
            ? .operational
            : .invalidData
    }

    public init(manifest: CaptureManifest?, issues: [VerificationIssue]) {
        self.manifest = manifest
        self.issues = issues.sorted(by: Self.canonicalIssueOrder)
    }

    private static func canonicalIssueOrder(
        _ lhs: VerificationIssue,
        _ rhs: VerificationIssue
    ) -> Bool {
        if lhs.severity != rhs.severity { return lhs.severity > rhs.severity }
        let lhsFile = lhs.file ?? ""
        let rhsFile = rhs.file ?? ""
        if lhsFile != rhsFile { return lhsFile < rhsFile }
        let lhsOffset = lhs.offset ?? Int.min
        let rhsOffset = rhs.offset ?? Int.min
        if lhsOffset != rhsOffset { return lhsOffset < rhsOffset }
        if lhs.code != rhs.code { return lhs.code < rhs.code }
        return lhs.message < rhs.message
    }
}

public struct CaptureBundleVerificationSnapshot: Sendable {
    public let report: VerificationReport
    public let eventJournalData: Data?
    public let flashLedgerData: Data?
    public let acknowledgementFingerprint: CaptureCheckpointFingerprint?

    public var checkpointReceipt: CaptureCheckpointReceipt? {
        guard report.issues.isEmpty,
              let manifest = report.manifest,
              manifest.warnings.isEmpty,
              manifest.completionState == .interrupted,
              manifest.metadata.peripheralIdentifier != nil,
              manifest.metadata.expectedStorageSession != nil,
              manifest.metadata.expectedOldestPage != nil,
              let acknowledgementFingerprint else {
            return nil
        }
        return try? CaptureCheckpointReceipt(
            captureID: manifest.captureID,
            fingerprint: acknowledgementFingerprint
        )
    }

    init(
        report: VerificationReport,
        eventJournalData: Data?,
        flashLedgerData: Data?,
        acknowledgementFingerprint: CaptureCheckpointFingerprint?
    ) {
        self.report = report
        self.eventJournalData = eventJournalData
        self.flashLedgerData = flashLedgerData
        self.acknowledgementFingerprint = acknowledgementFingerprint
    }
}

public struct CaptureCheckpointFileFingerprint: Equatable, Sendable {
    public let byteCount: UInt64
    public let sha256: SHA256Digest

    public init(byteCount: UInt64, sha256: SHA256Digest) {
        self.byteCount = byteCount
        self.sha256 = sha256
    }
}

/// Byte count and SHA-256 for every fixed file in the exact exported bundle namespace.
public struct CaptureCheckpointFingerprint: Equatable, Sendable {
    public let files: [CaptureBundleFile: CaptureCheckpointFileFingerprint]

    public init(files: [CaptureBundleFile: CaptureCheckpointFileFingerprint]) {
        self.files = files
    }
}

public struct BundleVerifier: Sendable {
    public init() {}

    public func verify(_ bundleURL: URL) -> VerificationReport {
        verificationSnapshot(bundleURL).report
    }
}

struct VerifiedCaptureSnapshot: Sendable {
    let manifest: CaptureManifest
    let opusPackets: [Data]
    let audioDurationMilliseconds: UInt64
}

enum VerifiedCaptureSnapshotError: Error, Sendable {
    case verificationFailed(VerificationReport)
    case invalidAudioPacket(index: Int)
    case audioDurationOverflow
}

public enum VerifiedFlashCaptureError: Error, Sendable {
    case verificationFailed(VerificationReport)
    case openManifest
    case inconsistentDurableReplay
    case unparseablePage(PageKey)
}

extension BundleVerifier {
    public func verificationSnapshot(_ bundleURL: URL) -> CaptureBundleVerificationSnapshot {
        let result = inspect(bundleURL)
        return CaptureBundleVerificationSnapshot(
            report: result.report,
            eventJournalData: result.eventJournalData,
            flashLedgerData: result.flashLedgerData,
            acknowledgementFingerprint: result.acknowledgementFingerprint
        )
    }

    func verifiedSnapshot(_ bundleURL: URL) throws -> VerifiedCaptureSnapshot {
        let result = inspect(bundleURL)
        guard result.report.isValid,
              let manifest = result.report.manifest else {
            throw VerifiedCaptureSnapshotError.verificationFailed(result.report)
        }
        return VerifiedCaptureSnapshot(
            manifest: manifest,
            opusPackets: result.opusPackets,
            audioDurationMilliseconds: try Self.audioDurationMilliseconds(
                for: result.opusPackets
            )
        )
    }

    public func verifiedFlashCapture(_ bundleURL: URL) throws -> VerifiedFlashCapture {
        let result = inspect(bundleURL)
        guard result.report.issues.isEmpty,
              let manifest = result.report.manifest else {
            throw VerifiedFlashCaptureError.verificationFailed(result.report)
        }
        guard manifest.completionState != .open,
              manifest.closedAt != nil else {
            throw VerifiedFlashCaptureError.openManifest
        }
        return try verifiedFlashCapture(from: result, manifest: manifest)
    }

    public func verifiedPendantCleanupAuthorization(
        _ bundleURL: URL,
        originalStorageState: StorageState,
        expectedOrderedSourceKeys: [String]
    ) throws -> VerifiedPendantCleanupAuthorization {
        let capture = try verifiedFlashCapture(bundleURL)
        guard capture.manifest.completionState == .clean else {
            throw VerifiedPendantCleanupAuthorizationError.captureNotClean(
                capture.manifest.completionState
            )
        }
        guard capture.manifest.warnings.isEmpty else {
            throw VerifiedPendantCleanupAuthorizationError.captureHasWarnings
        }
        guard let peripheralIdentifier = capture.manifest.metadata.peripheralIdentifier else {
            throw VerifiedPendantCleanupAuthorizationError.missingPeripheralIdentifier
        }

        let pageRange: StoragePageRange
        do {
            pageRange = try StoragePageRange(resolving: originalStorageState)
        } catch {
            throw VerifiedPendantCleanupAuthorizationError.invalidOriginalStorageState
        }
        guard let lastPage = pageRange.lastPage else {
            throw VerifiedPendantCleanupAuthorizationError.emptyPageRange
        }
        guard capture.storageStatusEvidence.first == originalStorageState,
              capture.manifest.metadata.expectedOldestPage
                == originalStorageState.oldestFlashPage,
              capture.manifest.metadata.expectedStorageSession
                == originalStorageState.currentStorageSession,
              capture.pages.count == pageRange.count,
              capture.pages.first?.key.index == pageRange.firstPage,
              capture.pages.last?.key.index == lastPage
        else {
            throw VerifiedPendantCleanupAuthorizationError.storageEvidenceMismatch
        }
        for (offset, page) in capture.pages.enumerated() {
            let (expectedIndex, overflow) = pageRange.firstPage.addingReportingOverflow(offset)
            guard !overflow, page.key.index == expectedIndex else {
                throw VerifiedPendantCleanupAuthorizationError.storageEvidenceMismatch
            }
        }

        let extractor = RecordingSessionExtractor()
        let currentOrderedSourceKeys = try extractor.extract(
            capture,
            grouping: .physicalSessionsV2
        ).map(\.sourceKey)
        if expectedOrderedSourceKeys.isEmpty,
           capture.pages.contains(where: { !$0.opusPackets.isEmpty }) {
            throw VerifiedPendantCleanupAuthorizationError.emptySourceKeysWithOpusPackets
        }
        guard currentOrderedSourceKeys.allSatisfy({ !$0.isEmpty }) else {
            throw VerifiedPendantCleanupAuthorizationError.emptySourceKeys
        }
        var uniqueSourceKeys = Set<String>()
        for sourceKey in currentOrderedSourceKeys where !uniqueSourceKeys.insert(sourceKey).inserted {
            throw VerifiedPendantCleanupAuthorizationError.duplicateSourceKey(sourceKey)
        }
        let receiptGrouping = try extractor.extract(
            capture,
            matchingOrderedSourceKeys: expectedOrderedSourceKeys
        )
        return VerifiedPendantCleanupAuthorization(
            captureID: capture.manifest.captureID,
            peripheralIdentifier: peripheralIdentifier,
            originalStorageState: originalStorageState,
            resolvedPageRange: pageRange,
            orderedSourceKeys: receiptGrouping.orderedSourceKeys,
            receiptGroupingVersion: receiptGrouping.version,
            currentOrderedSourceKeys: currentOrderedSourceKeys
        )
    }

    static func audioDurationMilliseconds(for packets: [Data]) throws -> UInt64 {
        var duration: UInt64 = 0
        for (index, packet) in packets.enumerated() {
            guard let toc = packet.first,
                  let packetDuration = opusPacketDurationsMilliseconds[toc] else {
                throw VerifiedCaptureSnapshotError.invalidAudioPacket(index: index)
            }
            let addition = duration.addingReportingOverflow(packetDuration)
            guard !addition.overflow else {
                throw VerifiedCaptureSnapshotError.audioDurationOverflow
            }
            duration = addition.partialValue
        }
        return duration
    }
}

private extension BundleVerifier {
    struct InspectionResult {
        let report: VerificationReport
        let opusPackets: [Data]
        let flashPageBytes: Data?
        let flashPageRecords: [DecodedBinaryRecord]
        let audioFrameRecords: [DecodedBinaryRecord]
        let pageLedgerRecords: [PageLedgerRecord]
        let storageStatusEvidence: [StorageState]
        let eventJournalData: Data?
        let flashLedgerData: Data?
        let acknowledgementFingerprint: CaptureCheckpointFingerprint?

        init(
            report: VerificationReport,
            opusPackets: [Data],
            flashPageBytes: Data? = nil,
            flashPageRecords: [DecodedBinaryRecord] = [],
            audioFrameRecords: [DecodedBinaryRecord] = [],
            pageLedgerRecords: [PageLedgerRecord] = [],
            storageStatusEvidence: [StorageState] = [],
            eventJournalData: Data? = nil,
            flashLedgerData: Data? = nil,
            acknowledgementFingerprint: CaptureCheckpointFingerprint? = nil
        ) {
            self.report = report
            self.opusPackets = opusPackets
            self.flashPageBytes = flashPageBytes
            self.flashPageRecords = flashPageRecords
            self.audioFrameRecords = audioFrameRecords
            self.pageLedgerRecords = pageLedgerRecords
            self.storageStatusEvidence = storageStatusEvidence
            self.eventJournalData = eventJournalData
            self.flashLedgerData = flashLedgerData
            self.acknowledgementFingerprint = acknowledgementFingerprint
        }
    }

    struct NDJSONRecord<Value> {
        let value: Value
        let offset: Int
    }

    struct NDJSONScan<Value> {
        let records: [NDJSONRecord<Value>]
        let truncatedTailOffset: Int?
    }

    struct BinaryFacts {
        let scan: BinaryRecordScan
        let validRecords: [DecodedBinaryRecord]
    }

    struct SuccessfulAcknowledgementWrite {
        let index: Int
        let requestOffset: Int
        let completionOffset: Int
    }

    enum AcknowledgementCommandDecoding {
        case notAcknowledgement
        case acknowledgement(Int)
        case malformed(String)
        case oversizedTXWrite
    }

    struct PendingWriteEvidence {
        let record: NDJSONRecord<BLEJournalEvent>
        let decoding: AcknowledgementCommandDecoding
    }

    struct WireFieldScan {
        let fields: [WireField]
        let isMalformed: Bool
    }

    static let immutableFiles: [CaptureBundleFile] = [
        .events,
        .notifications,
        .writes,
        .audioFrames,
        .flashPages,
        .flashLedger,
        .diagnosticsLog,
    ]

    static let binaryKinds: [CaptureBundleFile: BinaryRecordKind] = [
        .notifications: .notification,
        .writes: .write,
        .audioFrames: .opusFrame,
        .flashPages: .flashPage,
    ]

    static let opusPacketDurationsMilliseconds: [UInt8: UInt64] = [
        0xB0: 10,
        0x70: 10,
        0xF0: 10,
        0xB8: 20,
        0x78: 20,
        0xF8: 20,
    ]

    static let validOpusTOCs = Set(opusPacketDurationsMilliseconds.keys)
    static let maximumAcknowledgementCommandBytes = 4_096

    func inspect(_ bundleURL: URL) -> InspectionResult {
        var issues: [VerificationIssue] = []
        let reader: ReadOnlyCaptureBundle
        do {
            reader = try ReadOnlyCaptureBundle(bundleURL: bundleURL)
        } catch let error as ReadOnlyCaptureBundle.Error {
            issues.append(error.issue)
            return InspectionResult(
                report: VerificationReport(manifest: nil, issues: issues),
                opusPackets: []
            )
        } catch {
            issues.append(VerificationIssue(
                code: "bundle_io_error",
                message: "Unable to open the capture bundle read-only: \(error)",
                severity: .error
            ))
            return InspectionResult(
                report: VerificationReport(manifest: nil, issues: issues),
                opusPackets: []
            )
        }

        var fileData: [String: Data] = [:]
        for file in CaptureBundleFile.allCases {
            do {
                fileData[file.rawValue] = try reader.read(file)
            } catch let error as ReadOnlyCaptureBundle.Error {
                issues.append(error.issue)
            } catch {
                issues.append(VerificationIssue(
                    code: "bundle_io_error",
                    message: "Unable to read \(file.rawValue): \(error)",
                    severity: .error,
                    file: file.rawValue
                ))
            }
        }

        guard let manifestData = fileData[CaptureBundleFile.manifest.rawValue] else {
            return InspectionResult(
                report: VerificationReport(manifest: nil, issues: issues),
                opusPackets: []
            )
        }

        let manifest: CaptureManifest
        do {
            manifest = try Self.manifestDecoder.decode(CaptureManifest.self, from: manifestData)
        } catch {
            issues.append(VerificationIssue(
                code: "invalid_manifest",
                message: "manifest.json is not a decodable capture manifest: \(error)",
                severity: .error,
                file: CaptureBundleFile.manifest.rawValue,
                offset: 0
            ))
            return InspectionResult(
                report: VerificationReport(manifest: nil, issues: issues),
                opusPackets: []
            )
        }

        guard manifest.schemaVersion.major == CaptureSchemaVersion.current.major else {
            issues.append(VerificationIssue(
                code: "unsupported_schema",
                message: "Unsupported capture schema major version \(manifest.schemaVersion.major).",
                severity: .error,
                file: CaptureBundleFile.manifest.rawValue,
                offset: 0
            ))
            return InspectionResult(
                report: VerificationReport(manifest: manifest, issues: issues),
                opusPackets: []
            )
        }

        validateCodec(manifest.codec, issues: &issues)

        let permitsTerminalTail = manifest.completionState != .clean
        var binaryFacts: [CaptureBundleFile: BinaryFacts] = [:]
        for (file, expectedKind) in Self.binaryKinds {
            guard let data = fileData[file.rawValue] else { continue }
            let scan = BinaryRecordCodec.scan(data)
            validateTerminalState(
                scan,
                file: file,
                permitsTerminalTail: permitsTerminalTail,
                issues: &issues
            )
            var records: [DecodedBinaryRecord] = []
            for decoded in scan.records {
                guard decoded.record.kind == expectedKind else {
                    issues.append(VerificationIssue(
                        code: "unexpected_record_kind",
                        message: "The binary stream contains a record of the wrong kind.",
                        severity: .error,
                        file: file.rawValue,
                        offset: decoded.offset
                    ))
                    continue
                }
                if file == .audioFrames {
                    validateAudioRecord(decoded, issues: &issues)
                } else if decoded.record.flags != 0 {
                    issues.append(VerificationIssue(
                        code: "invalid_record_flags",
                        message: "This binary record kind does not permit flags.",
                        severity: .error,
                        file: file.rawValue,
                        offset: decoded.offset
                    ))
                }
                records.append(decoded)
            }
            binaryFacts[file] = BinaryFacts(scan: scan, validRecords: records)
        }

        let events = scanNDJSON(
            BLEJournalEvent.self,
            file: .events,
            data: fileData[CaptureBundleFile.events.rawValue],
            permitsTerminalTail: permitsTerminalTail,
            issues: &issues
        )
        validateEventSequence(events.records, issues: &issues)
        validatePeripheralIdentity(
            events.records,
            manifestIdentifier: manifest.metadata.peripheralIdentifier,
            issues: &issues
        )
        if let notifications = binaryFacts[.notifications] {
            validateRawBLECorrelation(
                events.records,
                rawFile: .notifications,
                rawFacts: notifications,
                issues: &issues
            )
        }
        if let writes = binaryFacts[.writes] {
            validateRawBLECorrelation(
                events.records,
                rawFile: .writes,
                rawFacts: writes,
                issues: &issues
            )
        }

        let ledgerRecords = scanNDJSON(
            PageLedgerRecord.self,
            file: .flashLedger,
            data: fileData[CaptureBundleFile.flashLedger.rawValue],
            permitsTerminalTail: permitsTerminalTail,
            issues: &issues
        )
        validateLedger(
            ledgerRecords.records,
            manifest: manifest,
            pages: binaryFacts[.flashPages]?.validRecords ?? [],
            frames: binaryFacts[.audioFrames]?.validRecords ?? [],
            pageBytes: fileData[CaptureBundleFile.flashPages.rawValue] ?? Data(),
            issues: &issues
        )
        validateAcknowledgementEvidence(
            events: events.records,
            ledgerRecords: ledgerRecords.records,
            issues: &issues
        )

        let actualRecordCounts: [CaptureBundleFile: UInt64?] = [
            .events: UInt64(events.records.count),
            .notifications: UInt64(binaryFacts[.notifications]?.scan.records.count ?? 0),
            .writes: UInt64(binaryFacts[.writes]?.scan.records.count ?? 0),
            .audioFrames: UInt64(binaryFacts[.audioFrames]?.scan.records.count ?? 0),
            .flashPages: UInt64(binaryFacts[.flashPages]?.scan.records.count ?? 0),
            .flashLedger: UInt64(ledgerRecords.records.count),
            .diagnosticsLog: nil,
        ]

        if manifest.completionState != .open {
            validateCounts(
                manifest,
                events: UInt64(events.records.count),
                binaryFacts: binaryFacts,
                issues: &issues
            )
            validateFileInventory(
                manifest.files,
                fileData: fileData,
                actualRecordCounts: actualRecordCounts,
                issues: &issues
            )
        }

        validateDigestInventory(
            manifest: manifest,
            integrityData: fileData[CaptureBundleFile.integrityInventory.rawValue],
            fileData: fileData,
            issues: &issues
        )

        let opusPackets = binaryFacts[.audioFrames]?.validRecords.compactMap { decoded in
            isValidOpusPacket(decoded.record.payload) ? decoded.record.payload : nil
        } ?? []
        return InspectionResult(
            report: VerificationReport(manifest: manifest, issues: issues),
            opusPackets: opusPackets,
            flashPageBytes: fileData[CaptureBundleFile.flashPages.rawValue],
            flashPageRecords: binaryFacts[.flashPages]?.validRecords ?? [],
            audioFrameRecords: binaryFacts[.audioFrames]?.validRecords ?? [],
            pageLedgerRecords: ledgerRecords.records.map(\.value),
            storageStatusEvidence: storageStatusEvidence(
                events.records,
                peripheralIdentifier: manifest.metadata.peripheralIdentifier
            ),
            eventJournalData: fileData[CaptureBundleFile.events.rawValue],
            flashLedgerData: fileData[CaptureBundleFile.flashLedger.rawValue],
            acknowledgementFingerprint: checkpointFingerprint(fileData: fileData)
        )
    }

    func verifiedFlashCapture(
        from result: InspectionResult,
        manifest: CaptureManifest
    ) throws -> VerifiedFlashCapture {
        guard let flashPageBytes = result.flashPageBytes else {
            throw VerifiedFlashCaptureError.inconsistentDurableReplay
        }

        var ledger = PageLedger(expectedStartIndex: manifest.metadata.expectedOldestPage)
        var durableCommits: [PageKey: PageCommit] = [:]
        var durableOrder: [PageKey] = []
        for record in result.pageLedgerRecords {
            switch record {
            case .pageCommit(let commit):
                try ledger.record(commit)
                if commit.isDurable {
                    guard durableCommits[commit.key] == nil else {
                        throw VerifiedFlashCaptureError.inconsistentDurableReplay
                    }
                    durableCommits[commit.key] = commit
                    durableOrder.append(commit.key)
                }
            case .acknowledgedThrough(let index):
                try ledger.markAcknowledged(upToIndex: index)
            case .halted:
                throw VerifiedFlashCaptureError.inconsistentDurableReplay
            }
        }

        guard result.flashPageRecords.count == durableOrder.count else {
            throw VerifiedFlashCaptureError.inconsistentDurableReplay
        }
        let pageDerivedFrames = result.audioFrameRecords.filter {
            $0.record.flags == CaptureBinaryRecordFlags.pageDerivedFrame
        }
        var frameOffset = 0
        var pages: [VerifiedFlashPage] = []
        pages.reserveCapacity(durableOrder.count)

        for (key, decodedPage) in zip(durableOrder, result.flashPageRecords) {
            guard let commit = durableCommits[key],
                  decodedPage.record.kind == .flashPage,
                  decodedPage.record.flags == 0,
                  key.index >= 0,
                  decodedPage.record.sequence == UInt64(key.index),
                  decodedPage.offset >= 0,
                  decodedPage.nextOffset <= flashPageBytes.count,
                  Digest.sha256(decodedPage.record.payload) == commit.rawDigest,
                  Digest.sha256(Data(
                      flashPageBytes[decodedPage.offset ..< decodedPage.nextOffset]
                  )) == commit.pageDigest else {
                throw VerifiedFlashCaptureError.inconsistentDurableReplay
            }

            let (nextFrameOffset, overflow) = frameOffset.addingReportingOverflow(
                commit.frameDigests.count
            )
            guard !overflow,
                  nextFrameOffset <= pageDerivedFrames.count else {
                throw VerifiedFlashCaptureError.inconsistentDurableReplay
            }
            let decodedFrames = Array(pageDerivedFrames[frameOffset ..< nextFrameOffset])
            guard decodedFrames.allSatisfy({ frame in
                frame.record.kind == .opusFrame
                    && frame.record.flags == CaptureBinaryRecordFlags.pageDerivedFrame
                    && frame.record.sequence == decodedPage.record.sequence
                    && frame.record.wallMilliseconds == decodedPage.record.wallMilliseconds
            }),
            decodedFrames.map({ Digest.sha256($0.record.payload) }) == commit.frameDigests else {
                throw VerifiedFlashCaptureError.inconsistentDurableReplay
            }

            let parsedPage: FlashPage
            do {
                parsedPage = try PendantPayloadDecoder.persistedFlashPage(
                    from: decodedPage.record.payload,
                    index: key.index,
                    session: key.session,
                    sequence: key.index,
                    profile: .nonDestructiveImport
                )
            } catch {
                throw VerifiedFlashCaptureError.unparseablePage(key)
            }
            let packets = decodedFrames.map(\.record.payload)
            guard parsedPage.timestampMilliseconds == decodedPage.record.wallMilliseconds,
                  parsedPage.opusFrames == packets else {
                throw VerifiedFlashCaptureError.inconsistentDurableReplay
            }
            let verifiedCandidates = parsedPage.buttonEnvelopeCandidates.map {
                VerifiedButtonEnvelopeCandidate(
                    pageKey: key,
                    pageDigest: commit.rawDigest,
                    candidate: $0
                )
            }
            var buttonEvents: [VerifiedPendantButtonEvent] = []
            if let peripheralIdentifier = manifest.metadata.peripheralIdentifier,
               let storageSession = key.session {
                let identity = PendantButtonCaptureIdentity(
                    bindingID: manifest.metadata.bindingID,
                    peripheralIdentifier: peripheralIdentifier
                )
                for event in parsedPage.buttonEvents {
                    guard event.kind == .shortPress,
                          let eventOrdinal = event.eventOrdinal,
                          let timestamp = event.deviceTimestampMilliseconds,
                          let candidate = verifiedCandidates.first(where: {
                              $0.wrapperOrdinal == event.wrapperOrdinal
                                  && $0.frameOffset == event.frameOffset
                                  && $0.envelopeDigest == Digest.sha256(event.rawEnvelope)
                          }) else {
                        throw VerifiedFlashCaptureError.inconsistentDurableReplay
                    }
                    buttonEvents.append(try VerifiedPendantButtonEvent(
                        captureIdentity: identity,
                        storageSession: storageSession,
                        kind: .shortPress,
                        eventOrdinal: eventOrdinal,
                        deviceTimestampMilliseconds: timestamp,
                        envelopeDigest: candidate.envelopeDigest,
                        evidenceLocations: [
                            PendantButtonEvidenceLocation(
                                pageKey: key,
                                pageDigest: commit.rawDigest,
                                wrapperOrdinal: event.wrapperOrdinal,
                                frameOffset: event.frameOffset
                            ),
                        ]
                    ))
                }
            }
            pages.append(VerifiedFlashPage(
                key: key,
                timestampMilliseconds: parsedPage.timestampMilliseconds,
                boundaries: parsedPage.boundaries,
                opusPackets: packets,
                rawPageDigest: commit.rawDigest,
                opaqueWrapperSiblings: parsedPage.opaqueWrapperSiblings,
                buttonEnvelopeCandidates: verifiedCandidates,
                buttonEvents: buttonEvents
            ))
            frameOffset = nextFrameOffset
        }

        guard frameOffset == pageDerivedFrames.count else {
            throw VerifiedFlashCaptureError.inconsistentDurableReplay
        }
        return VerifiedFlashCapture(
            manifest: manifest,
            pages: pages,
            storageStatusEvidence: result.storageStatusEvidence
        )
    }

    func storageStatusEvidence(
        _ events: [NDJSONRecord<BLEJournalEvent>],
        peripheralIdentifier: UUID?
    ) -> [StorageState] {
        events.compactMap { record in
            let event = record.value
            guard event.kind == .notification,
                  event.characteristicUUID == PendantUUIDs.rx,
                  event.peripheralIdentifier == peripheralIdentifier,
                  let payload = event.payload else { return nil }
            return try? PendantPayloadDecoder.storageState(from: payload)
        }
    }

    func checkpointFingerprint(fileData: [String: Data]) -> CaptureCheckpointFingerprint? {
        var files: [CaptureBundleFile: CaptureCheckpointFileFingerprint] = [:]
        for file in CaptureBundleFile.allCases {
            guard let data = fileData[file.rawValue] else { return nil }
            files[file] = CaptureCheckpointFileFingerprint(
                byteCount: UInt64(data.count),
                sha256: Digest.sha256(data)
            )
        }
        return CaptureCheckpointFingerprint(files: files)
    }

    func validateCodec(_ codec: CaptureCodecFacts, issues: inout [VerificationIssue]) {
        guard codec.recordFormatVersion == BinaryRecordCodec.version,
              codec.sampleRate == 16_000,
              codec.channels == 1,
              codec.frameDurationMilliseconds == 20,
              codec.serviceUUID == PendantUUIDs.service,
              codec.txUUID == PendantUUIDs.tx,
              codec.rxUUID == PendantUUIDs.rx else {
            issues.append(VerificationIssue(
                code: "unsupported_codec_facts",
                message: "The capture codec facts are not supported by this verifier.",
                severity: .error,
                file: CaptureBundleFile.manifest.rawValue,
                offset: 0
            ))
            return
        }
    }

    func validateTerminalState(
        _ scan: BinaryRecordScan,
        file: CaptureBundleFile,
        permitsTerminalTail: Bool,
        issues: inout [VerificationIssue]
    ) {
        switch scan.terminalState {
        case .complete:
            return
        case .truncatedTail:
            issues.append(VerificationIssue(
                code: "truncated_tail",
                message: permitsTerminalTail
                    ? "The interrupted stream ends with a recoverable truncated record."
                    : "A clean bundle contains a truncated final record.",
                severity: permitsTerminalTail ? .warning : .error,
                file: file.rawValue,
                offset: Self.errorOffset(scan.error) ?? scan.lastValidOffset
            ))
        case .corrupt:
            issues.append(VerificationIssue(
                code: "corrupt_binary_record",
                message: "The binary stream contains structural or checksum corruption.",
                severity: .error,
                file: file.rawValue,
                offset: Self.errorOffset(scan.error) ?? scan.lastValidOffset
            ))
        }
    }

    func validateAudioRecord(
        _ decoded: DecodedBinaryRecord,
        issues: inout [VerificationIssue]
    ) {
        let flags = decoded.record.flags
        guard flags == 0 || flags == CaptureBinaryRecordFlags.pageDerivedFrame else {
            issues.append(VerificationIssue(
                code: "invalid_record_flags",
                message: "An Opus frame has unsupported provenance flags.",
                severity: .error,
                file: CaptureBundleFile.audioFrames.rawValue,
                offset: decoded.offset
            ))
            return
        }
        guard isValidOpusPacket(decoded.record.payload) else {
            issues.append(VerificationIssue(
                code: "invalid_opus_frame",
                message: "The Opus packet has an unsupported size or TOC byte.",
                severity: .error,
                file: CaptureBundleFile.audioFrames.rawValue,
                offset: decoded.offset
            ))
            return
        }
    }

    func isValidOpusPacket(_ packet: Data) -> Bool {
        guard (10 ... 200).contains(packet.count), let toc = packet.first else { return false }
        return Self.validOpusTOCs.contains(toc)
    }

    func scanNDJSON<Value: Decodable>(
        _ type: Value.Type,
        file: CaptureBundleFile,
        data: Data?,
        permitsTerminalTail: Bool,
        issues: inout [VerificationIssue]
    ) -> NDJSONScan<Value> {
        guard let data else { return NDJSONScan(records: [], truncatedTailOffset: nil) }
        var records: [NDJSONRecord<Value>] = []
        var offset = 0
        while offset < data.count {
            guard let newline = data[offset...].firstIndex(of: 0x0A) else {
                issues.append(VerificationIssue(
                    code: "truncated_tail",
                    message: permitsTerminalTail
                        ? "The interrupted journal ends with a recoverable truncated record."
                        : "A clean bundle contains a truncated journal record.",
                    severity: permitsTerminalTail ? .warning : .error,
                    file: file.rawValue,
                    offset: offset
                ))
                return NDJSONScan(records: records, truncatedTailOffset: offset)
            }
            guard newline > offset else {
                issues.append(VerificationIssue(
                    code: "corrupt_ndjson_record",
                    message: "The journal contains an empty record.",
                    severity: .error,
                    file: file.rawValue,
                    offset: offset
                ))
                offset = newline + 1
                continue
            }
            do {
                let value = try JSONDecoder().decode(type, from: Data(data[offset ..< newline]))
                records.append(NDJSONRecord(value: value, offset: offset))
            } catch {
                issues.append(VerificationIssue(
                    code: "corrupt_ndjson_record",
                    message: "The journal contains malformed JSON: \(error)",
                    severity: .error,
                    file: file.rawValue,
                    offset: offset
                ))
            }
            offset = newline + 1
        }
        return NDJSONScan(records: records, truncatedTailOffset: nil)
    }

    func validateEventSequence(
        _ events: [NDJSONRecord<BLEJournalEvent>],
        issues: inout [VerificationIssue]
    ) {
        guard var previous = events.first else { return }
        for event in events.dropFirst() {
            guard previous.value.sequence < UInt64.max,
                  event.value.sequence == previous.value.sequence + 1 else {
                issues.append(VerificationIssue(
                    code: "invalid_event_sequence",
                    message: "BLE journal event sequences are not contiguous.",
                    severity: .error,
                    file: CaptureBundleFile.events.rawValue,
                    offset: event.offset
                ))
                previous = event
                continue
            }
            previous = event
        }
    }

    func validatePeripheralIdentity(
        _ events: [NDJSONRecord<BLEJournalEvent>],
        manifestIdentifier: UUID?,
        issues: inout [VerificationIssue]
    ) {
        var expectedIdentifier = manifestIdentifier
        for event in events {
            guard let reportedIdentifier = event.value.peripheralIdentifier else { continue }
            if let expectedIdentifier, expectedIdentifier != reportedIdentifier {
                issues.append(VerificationIssue(
                    code: manifestIdentifier == nil
                        ? "multiple_peripheral_identities"
                        : "peripheral_identity_mismatch",
                    message: "The authoritative BLE journal identity does not match this capture.",
                    severity: .error,
                    file: CaptureBundleFile.events.rawValue,
                    offset: event.offset
                ))
                continue
            }
            expectedIdentifier = reportedIdentifier
        }
    }

    func validateRawBLECorrelation(
        _ events: [NDJSONRecord<BLEJournalEvent>],
        rawFile: CaptureBundleFile,
        rawFacts: BinaryFacts,
        issues: inout [VerificationIssue]
    ) {
        let expectedEvents = events.filter { event in
            switch (rawFile, event.value.kind) {
            case (.notifications, .notification),
                 (.writes, .writeRequested),
                 (.writes, .writeCompleted):
                true
            default:
                false
            }
        }
        let rawRecords = rawFacts.validRecords

        for index in 0 ..< min(expectedEvents.count, rawRecords.count) {
            let event = expectedEvents[index].value
            let raw = rawRecords[index]
            let mismatchedFields = rawBLEMismatchFields(event: event, record: raw.record)
            guard mismatchedFields.isEmpty else {
                issues.append(VerificationIssue(
                    code: "raw_ble_record_mismatch",
                    message: "The raw BLE record does not match its journal event in "
                        + "sequence, timestamps, and payload; mismatched fields: "
                        + mismatchedFields.joined(separator: ", ") + ".",
                    severity: .error,
                    file: rawFile.rawValue,
                    offset: raw.offset
                ))
                continue
            }
        }

        if expectedEvents.count > rawRecords.count {
            let missing = expectedEvents[rawRecords.count]
            issues.append(VerificationIssue(
                code: "missing_raw_ble_record",
                message: "A complete \(missing.value.kind.rawValue) journal event at events offset "
                    + "\(missing.offset) has no corresponding raw BLE record.",
                severity: .error,
                file: rawFile.rawValue,
                offset: rawFacts.scan.lastValidOffset
            ))
        } else if rawRecords.count > expectedEvents.count {
            let orphan = rawRecords[expectedEvents.count]
            issues.append(VerificationIssue(
                code: "orphan_raw_ble_record",
                message: "A complete raw BLE record has no corresponding complete journal event.",
                severity: .error,
                file: rawFile.rawValue,
                offset: orphan.offset
            ))
        }
    }

    func rawBLEMismatchFields(
        event: BLEJournalEvent,
        record: BinaryRecord
    ) -> [String] {
        var fields: [String] = []
        if record.sequence != event.sequence { fields.append("sequence") }
        if record.monotonicNanoseconds != event.monotonicNanoseconds {
            fields.append("monotonicNanoseconds")
        }
        if record.wallMilliseconds != event.wallMilliseconds { fields.append("wallMilliseconds") }
        if record.payload != (event.payload ?? Data()) { fields.append("payload") }
        return fields
    }

    func validateAcknowledgementEvidence(
        events: [NDJSONRecord<BLEJournalEvent>],
        ledgerRecords: [NDJSONRecord<PageLedgerRecord>],
        issues: inout [VerificationIssue]
    ) {
        let successfulWrites = successfulAcknowledgementWrites(
            in: events,
            issues: &issues
        )
        var acknowledgements: [(index: Int, offset: Int)] = []
        var seenAcknowledgementIndexes: Set<Int> = []
        for record in ledgerRecords {
            guard case .acknowledgedThrough(let index) = record.value else { continue }
            guard seenAcknowledgementIndexes.insert(index).inserted else {
                issues.append(VerificationIssue(
                    code: "duplicate_acknowledgement_transition",
                    message: "The page ledger repeats acknowledgement through \(index).",
                    severity: .error,
                    file: CaptureBundleFile.flashLedger.rawValue,
                    offset: record.offset
                ))
                continue
            }
            acknowledgements.append((index, record.offset))
        }

        for (position, acknowledgement) in acknowledgements.enumerated() {
            guard position < successfulWrites.count else {
                issues.append(VerificationIssue(
                    code: "acknowledgement_without_successful_write",
                    message: "Ledger acknowledgement through \(acknowledgement.index) has no successful response-required ACK write evidence.",
                    severity: .error,
                    file: CaptureBundleFile.flashLedger.rawValue,
                    offset: acknowledgement.offset
                ))
                continue
            }
            let successfulWrite = successfulWrites[position]
            guard successfulWrite.index == acknowledgement.index else {
                issues.append(VerificationIssue(
                    code: "acknowledgement_index_mismatch",
                    message: "Ledger acknowledgement through \(acknowledgement.index) does not match the ordered successful ACK write through \(successfulWrite.index).",
                    severity: .error,
                    file: CaptureBundleFile.flashLedger.rawValue,
                    offset: acknowledgement.offset
                ))
                continue
            }
        }
        for successfulWrite in successfulWrites.dropFirst(acknowledgements.count) {
            issues.append(acknowledgementWriteIssue(
                code: "successful_ack_write_without_ledger_transition",
                message: "A successful ACK write through \(successfulWrite.index) has no ledger acknowledgement transition.",
                offset: successfulWrite.completionOffset
            ))
        }
    }

    func successfulAcknowledgementWrites(
        in events: [NDJSONRecord<BLEJournalEvent>],
        issues: inout [VerificationIssue]
    ) -> [SuccessfulAcknowledgementWrite] {
        var pendingRequest: PendingWriteEvidence?
        var transactions: [SuccessfulAcknowledgementWrite] = []
        var successfulIndexes: Set<Int> = []

        for event in events {
            switch event.value.kind {
            case .writeRequested:
                if let pendingRequest,
                   case .acknowledgement = pendingRequest.decoding {
                    issues.append(acknowledgementWriteIssue(
                        code: "ack_write_missing_completion",
                        message: "An ACK write request has no corresponding completion event.",
                        offset: pendingRequest.record.offset
                    ))
                }
                let decoding = classifyAcknowledgementWrite(event.value)
                switch decoding {
                case .malformed(let reason):
                    issues.append(acknowledgementWriteIssue(
                        code: "malformed_ack_write",
                        message: "The ACK write request is malformed or ambiguous: \(reason).",
                        offset: event.offset
                    ))
                case .oversizedTXWrite:
                    issues.append(acknowledgementWriteIssue(
                        code: "oversized_tx_write",
                        message: "A TX write exceeds the bounded command evidence limit.",
                        offset: event.offset
                    ))
                case .acknowledgement:
                    if event.value.characteristicUUID != PendantUUIDs.tx {
                        issues.append(acknowledgementWriteIssue(
                            code: "ack_write_wrong_characteristic",
                            message: "An ACK write request is not journaled on the exact TX characteristic.",
                            offset: event.offset
                        ))
                    }
                case .notAcknowledgement:
                    break
                }
                pendingRequest = PendingWriteEvidence(record: event, decoding: decoding)
            case .writeCompleted:
                let completionDecoding = classifyAcknowledgementWrite(event.value)
                let requestEvidence = pendingRequest
                pendingRequest = nil

                switch completionDecoding {
                case .malformed(let reason):
                    issues.append(acknowledgementWriteIssue(
                        code: "malformed_ack_write",
                        message: "The ACK write completion is malformed or ambiguous: \(reason).",
                        offset: event.offset
                    ))
                    continue
                case .oversizedTXWrite:
                    issues.append(acknowledgementWriteIssue(
                        code: "oversized_tx_write",
                        message: "A TX write completion exceeds the bounded command evidence limit.",
                        offset: event.offset
                    ))
                    continue
                case .acknowledgement(let completionIndex):
                    guard event.value.characteristicUUID == PendantUUIDs.tx else {
                        issues.append(acknowledgementWriteIssue(
                            code: "ack_write_wrong_characteristic",
                            message: "An ACK write completion is not journaled on the exact TX characteristic.",
                            offset: event.offset
                        ))
                        continue
                    }
                    guard event.value.metadata["result"] == "success" else {
                        issues.append(acknowledgementWriteIssue(
                            code: "ack_write_completion_failed",
                            message: "An ACK write completion does not record a successful response.",
                            offset: event.offset
                        ))
                        continue
                    }
                    guard let requestEvidence,
                          case .acknowledgement(let requestIndex) = requestEvidence.decoding else {
                        issues.append(acknowledgementWriteIssue(
                            code: "ack_write_completion_without_request",
                            message: "A completed ACK write through \(completionIndex) has no matching ACK request event.",
                            offset: event.offset
                        ))
                        continue
                    }
                    let request = requestEvidence.record
                    guard request.value.characteristicUUID == PendantUUIDs.tx else { continue }
                    guard request.value.metadata["write_kind"] == "with_response" else {
                        issues.append(acknowledgementWriteIssue(
                            code: "ack_write_not_response_required",
                            message: "An ACK write must be issued with a CoreBluetooth response.",
                            offset: request.offset
                        ))
                        continue
                    }
                    guard requestIndex == completionIndex,
                          let requestPayload = request.value.payload,
                          requestPayload == event.value.payload else {
                        issues.append(acknowledgementWriteIssue(
                            code: "ack_write_payload_mismatch",
                            message: "An ACK write completion does not carry the exact requested payload.",
                            offset: event.offset
                        ))
                        continue
                    }
                    guard successfulIndexes.insert(requestIndex).inserted else {
                        issues.append(acknowledgementWriteIssue(
                            code: "duplicate_successful_ack_write",
                            message: "The journal repeats a successful ACK write through \(requestIndex).",
                            offset: event.offset
                        ))
                        continue
                    }
                    transactions.append(SuccessfulAcknowledgementWrite(
                        index: requestIndex,
                        requestOffset: request.offset,
                        completionOffset: event.offset
                    ))
                case .notAcknowledgement:
                    guard let requestEvidence,
                          case .acknowledgement = requestEvidence.decoding else {
                        continue
                    }
                    let request = requestEvidence.record
                    guard request.value.characteristicUUID == PendantUUIDs.tx else { continue }
                    guard request.value.metadata["write_kind"] == "with_response" else {
                        issues.append(acknowledgementWriteIssue(
                            code: "ack_write_not_response_required",
                            message: "An ACK write must be issued with a CoreBluetooth response.",
                            offset: request.offset
                        ))
                        continue
                    }
                    issues.append(acknowledgementWriteIssue(
                        code: "ack_write_payload_mismatch",
                        message: "An ACK write completion does not carry the exact requested payload.",
                        offset: event.offset
                    ))
                }
            default:
                continue
            }
        }
        if let pendingRequest,
           case .acknowledgement = pendingRequest.decoding {
            issues.append(acknowledgementWriteIssue(
                code: "ack_write_missing_completion",
                message: "An ACK write request has no corresponding completion event.",
                offset: pendingRequest.record.offset
            ))
        }
        return transactions
    }

    func classifyAcknowledgementWrite(
        _ event: BLEJournalEvent
    ) -> AcknowledgementCommandDecoding {
        if event.characteristicUUID == PendantUUIDs.tx,
           let payload = event.payload,
           payload.count > Self.maximumAcknowledgementCommandBytes {
            return .oversizedTXWrite
        }
        return decodeAcknowledgementCommand(event.payload)
    }

    func acknowledgementWriteIssue(
        code: String,
        message: String,
        offset: Int
    ) -> VerificationIssue {
        VerificationIssue(
            code: code,
            message: message,
            severity: .error,
            file: CaptureBundleFile.events.rawValue,
            offset: offset
        )
    }

    func decodeAcknowledgementCommand(
        _ data: Data?
    ) -> AcknowledgementCommandDecoding {
        let maximumCommandBytes = Self.maximumAcknowledgementCommandBytes
        guard let data, data.count <= maximumCommandBytes else {
            return .notAcknowledgement
        }
        let limits = ProtocolLimits(
            maximumFieldBytes: maximumCommandBytes,
            maximumFragments: 1,
            maximumAssemblyBytes: maximumCommandBytes,
            maximumFramesPerPage: 1
        )
        let wrapper = scanWireFields(data, limits: limits)
        let payloadCandidates = wrapper.fields.filter {
            $0.number == 4 && $0.wireType == 2
        }
        let isAcknowledgementLike = payloadCandidates.contains { candidate in
            scanWireFields(candidate.rawValue, limits: limits).fields.contains {
                $0.number == 7
            }
        }
        guard isAcknowledgementLike else { return .notAcknowledgement }

        guard !wrapper.isMalformed,
              wrapper.fields.count == 4,
              wrapper.fields[0].number == 1,
              wrapper.fields[0].wireType == 0,
              wrapper.fields[1].number == 2,
              wrapper.fields[1].wireType == 0,
              wrapper.fields[2].number == 3,
              wrapper.fields[2].wireType == 0,
              wrapper.fields[3].number == 4,
              wrapper.fields[3].wireType == 2,
              let messageIndex = canonicalVarintValue(wrapper.fields[0], limits: limits),
              let outerZero = canonicalVarintValue(wrapper.fields[1], limits: limits),
              let outerOne = canonicalVarintValue(wrapper.fields[2], limits: limits),
              messageIndex < UInt64.max,
              outerZero == 0,
              outerOne == 1 else {
            return .malformed("the outer command wrapper is not the canonical CommandEncoder shape")
        }

        let payload = scanWireFields(wrapper.fields[3].rawValue, limits: limits)
        guard !payload.isMalformed,
              payload.fields.count == 2,
              payload.fields[0].number == 7,
              payload.fields[0].wireType == 2,
              payload.fields[1].number == 30,
              payload.fields[1].wireType == 2 else {
            return .malformed("the ACK payload is not the canonical field 7 plus RequestData shape")
        }
        let acknowledgement = scanWireFields(
            payload.fields[0].rawValue,
            limits: limits
        )
        guard !acknowledgement.isMalformed,
              acknowledgement.fields.count == 1,
              acknowledgement.fields[0].number == 1,
              acknowledgement.fields[0].wireType == 0,
              let unsignedIndex = canonicalVarintValue(
                  acknowledgement.fields[0],
                  limits: limits
              ),
              let index = Int(exactly: unsignedIndex) else {
            return .malformed("ACK field 1 is not a canonical in-range page index")
        }

        let requestData = scanWireFields(payload.fields[1].rawValue, limits: limits)
        guard !requestData.isMalformed,
              requestData.fields.count == 2,
              requestData.fields[0].number == 1,
              requestData.fields[0].wireType == 0,
              requestData.fields[1].number == 2,
              requestData.fields[1].wireType == 0,
              let emittedRequestID = canonicalVarintValue(
                  requestData.fields[0],
                  limits: limits
              ),
              let requestZero = canonicalVarintValue(
                  requestData.fields[1],
                  limits: limits
              ),
              emittedRequestID > 0,
              requestZero == 0 else {
            return .malformed("RequestData is not the canonical nonzero request ID plus zero shape")
        }

        do {
            var encoder = CommandEncoder(
                messageIndex: messageIndex,
                requestID: emittedRequestID - 1
            )
            let canonical = try encoder.encode(
                .acknowledgeProcessedPages(upToIndex: index)
            )
            guard canonical == data else {
                return .malformed("the ACK command bytes are not canonical CommandEncoder output")
            }
            return .acknowledgement(index)
        } catch {
            return .malformed("the ACK command cannot be reconstructed by CommandEncoder")
        }
    }

    func canonicalVarintValue(
        _ field: WireField,
        limits: ProtocolLimits
    ) -> UInt64? {
        guard field.wireType == 0 else { return nil }
        let reader = WireReader(field.rawValue, limits: limits)
        guard let value = try? reader.readVarint(),
              reader.isAtEnd,
              WireWriter.varint(value) == field.rawValue else {
            return nil
        }
        return value
    }

    func scanWireFields(
        _ data: Data,
        limits: ProtocolLimits
    ) -> WireFieldScan {
        let reader = WireReader(data, limits: limits)
        var fields: [WireField] = []
        do {
            while let field = try reader.readField() {
                fields.append(field)
            }
            return WireFieldScan(fields: fields, isMalformed: false)
        } catch {
            return WireFieldScan(fields: fields, isMalformed: true)
        }
    }

    func validateLedger(
        _ records: [NDJSONRecord<PageLedgerRecord>],
        manifest: CaptureManifest,
        pages: [DecodedBinaryRecord],
        frames: [DecodedBinaryRecord],
        pageBytes: Data,
        issues: inout [VerificationIssue]
    ) {
        var ledger = PageLedger(expectedStartIndex: manifest.metadata.expectedOldestPage)
        var durableCommits: [PageKey: (commit: PageCommit, offset: Int)] = [:]
        var terminalHaltOffset: Int?
        for item in records {
            if terminalHaltOffset != nil {
                issues.append(VerificationIssue(
                    code: "record_after_terminal_halt",
                    message: "The page ledger contains a record after its terminal halt.",
                    severity: .error,
                    file: CaptureBundleFile.flashLedger.rawValue,
                    offset: item.offset
                ))
                break
            }
            do {
                switch item.value {
                case .pageCommit(let commit):
                    if let expectedSession = manifest.metadata.expectedStorageSession {
                        let pageSessionIsValid = commit.key.session.map {
                            $0 >= 0 && $0 <= expectedSession
                        } ?? false
                        if !pageSessionIsValid {
                            issues.append(VerificationIssue(
                                code: "storage_session_mismatch",
                                message: "The page ledger storage session does not match the manifest anchor.",
                                severity: .error,
                                file: CaptureBundleFile.flashLedger.rawValue,
                                offset: item.offset
                            ))
                        }
                    }
                    try ledger.record(commit)
                    if commit.isDurable {
                        durableCommits[commit.key] = (commit, item.offset)
                    }
                case .acknowledgedThrough(let index):
                    try ledger.markAcknowledged(upToIndex: index)
                case .halted(let error):
                    _ = try PageLedger(
                        expectedStartIndex: manifest.metadata.expectedOldestPage,
                        recordedTransitions: records.prefix {
                            $0.offset <= item.offset
                        }.map(\.value)
                    )
                    issues.append(invalidLedgerIssue(
                        offset: item.offset,
                        message: "The page ledger recorded a terminal halt: \(error)."
                    ))
                    terminalHaltOffset = item.offset
                }
            } catch {
                issues.append(VerificationIssue(
                    code: "invalid_ledger",
                    message: "The page ledger cannot be replayed in recorded order: \(error)",
                    severity: .error,
                    file: CaptureBundleFile.flashLedger.rawValue,
                    offset: item.offset
                ))
                break
            }
        }

        for durable in durableCommits.values {
            validateDurableCommit(
                durable.commit,
                ledgerOffset: durable.offset,
                pages: pages,
                frames: frames,
                pageBytes: pageBytes,
                issues: &issues
            )
        }

        let durableSequences = Set(durableCommits.keys.compactMap { key in
            UInt64(exactly: key.index)
        })
        for page in pages where !durableSequences.contains(page.record.sequence) {
            issues.append(invalidLedgerIssue(
                offset: page.offset,
                message: "A persisted page record has no durable ledger commit."
            ))
        }
        for frame in frames
        where frame.record.flags == CaptureBinaryRecordFlags.pageDerivedFrame
            && !durableSequences.contains(frame.record.sequence) {
            issues.append(invalidLedgerIssue(
                offset: frame.offset,
                message: "A page-derived frame has no durable ledger commit."
            ))
        }

        let unique = Dictionary(grouping: durableCommits.values, by: { $0.commit.key.index })
            .compactMap { index, values in values.isEmpty ? nil : (index, values[0].offset) }
            .sorted { $0.0 < $1.0 }
        for pair in zip(unique, unique.dropFirst()) where pair.1.0 > pair.0.0 + 1 {
            issues.append(VerificationIssue(
                code: "ledger_gap",
                message: "Durable page indexes contain a gap between \(pair.0.0) and \(pair.1.0).",
                severity: .warning,
                file: CaptureBundleFile.flashLedger.rawValue,
                offset: pair.1.1
            ))
        }
    }

    func validateDurableCommit(
        _ commit: PageCommit,
        ledgerOffset: Int,
        pages: [DecodedBinaryRecord],
        frames: [DecodedBinaryRecord],
        pageBytes: Data,
        issues: inout [VerificationIssue]
    ) {
        guard commit.key.index >= 0,
              let sequence = UInt64(exactly: commit.key.index) else {
            issues.append(invalidLedgerIssue(offset: ledgerOffset, message: "A page index is invalid."))
            return
        }
        let sequencePages = pages.filter { $0.record.sequence == sequence }
        guard sequencePages.count == 1,
              let matchingPage = sequencePages.first,
              Digest.sha256(matchingPage.record.payload) == commit.rawDigest,
              matchingPage.offset >= 0,
              matchingPage.nextOffset <= pageBytes.count,
              Digest.sha256(
                  Data(pageBytes[matchingPage.offset ..< matchingPage.nextOffset])
              ) == commit.pageDigest else {
            issues.append(invalidLedgerIssue(
                offset: ledgerOffset,
                message: "A durable ledger commit must have exactly one matching page record."
            ))
            return
        }

        let frameDigests = frames.compactMap { decoded -> SHA256Digest? in
            guard decoded.record.flags == CaptureBinaryRecordFlags.pageDerivedFrame,
                  decoded.record.sequence == sequence else { return nil }
            return Digest.sha256(decoded.record.payload)
        }
        guard frameDigests == commit.frameDigests else {
            issues.append(invalidLedgerIssue(
                offset: ledgerOffset,
                message: "A durable ledger commit must have exactly its committed frame sequence."
            ))
            return
        }
    }

    func invalidLedgerIssue(offset: Int, message: String) -> VerificationIssue {
        VerificationIssue(
            code: "invalid_ledger",
            message: message,
            severity: .error,
            file: CaptureBundleFile.flashLedger.rawValue,
            offset: offset
        )
    }

    func validateCounts(
        _ manifest: CaptureManifest,
        events: UInt64,
        binaryFacts: [CaptureBundleFile: BinaryFacts],
        issues: inout [VerificationIssue]
    ) {
        let actual = CaptureCounts(
            notifications: UInt64(binaryFacts[.notifications]?.scan.records.count ?? 0),
            writes: UInt64(binaryFacts[.writes]?.scan.records.count ?? 0),
            opusFrames: UInt64(binaryFacts[.audioFrames]?.scan.records.count ?? 0),
            flashPages: UInt64(binaryFacts[.flashPages]?.scan.records.count ?? 0),
            events: events
        )
        guard manifest.counts == actual else {
            issues.append(VerificationIssue(
                code: "manifest_count_mismatch",
                message: "Manifest aggregate counts do not match the validated streams.",
                severity: .error,
                file: CaptureBundleFile.manifest.rawValue,
                offset: 0
            ))
            return
        }
    }

    func validateFileInventory(
        _ inventory: [CaptureFileInventory],
        fileData: [String: Data],
        actualRecordCounts: [CaptureBundleFile: UInt64?],
        issues: inout [VerificationIssue]
    ) {
        let expectedPaths = Set(Self.immutableFiles.map(\.rawValue))
        var entries: [String: CaptureFileInventory] = [:]
        for entry in inventory {
            guard isSafeInventoryPath(entry.path), expectedPaths.contains(entry.path) else {
                issues.append(VerificationIssue(
                    code: "unsafe_inventory_path",
                    message: "The manifest inventory contains an unsafe or unsupported path.",
                    severity: .error,
                    file: CaptureBundleFile.manifest.rawValue,
                    offset: 0
                ))
                continue
            }
            guard entries.updateValue(entry, forKey: entry.path) == nil else {
                issues.append(VerificationIssue(
                    code: "duplicate_inventory_path",
                    message: "The manifest inventory contains a duplicate path.",
                    severity: .error,
                    file: CaptureBundleFile.manifest.rawValue,
                    offset: 0
                ))
                continue
            }
        }
        guard Set(entries.keys) == expectedPaths else {
            issues.append(VerificationIssue(
                code: "inventory_layout_mismatch",
                message: "The manifest inventory does not list the complete immutable layout.",
                severity: .error,
                file: CaptureBundleFile.manifest.rawValue,
                offset: 0
            ))
            return
        }

        for file in Self.immutableFiles {
            guard let entry = entries[file.rawValue], let data = fileData[file.rawValue] else { continue }
            if entry.byteCount != UInt64(data.count) {
                issues.append(VerificationIssue(
                    code: "inventory_byte_count_mismatch",
                    message: "The inventoried byte count does not match the file.",
                    severity: .error,
                    file: file.rawValue
                ))
            }
            if entry.recordCount != actualRecordCounts[file] ?? nil {
                issues.append(VerificationIssue(
                    code: "inventory_record_count_mismatch",
                    message: "The inventoried record count does not match the file.",
                    severity: .error,
                    file: file.rawValue
                ))
            }
        }
    }

    func validateDigestInventory(
        manifest: CaptureManifest,
        integrityData: Data?,
        fileData: [String: Data],
        issues: inout [VerificationIssue]
    ) {
        guard let integrityData else { return }
        let inventory: CaptureDigestInventory
        do {
            inventory = try Self.manifestDecoder.decode(CaptureDigestInventory.self, from: integrityData)
        } catch {
            issues.append(VerificationIssue(
                code: "invalid_digest_inventory",
                message: "integrity/sha256.json is malformed: \(error)",
                severity: .error,
                file: CaptureBundleFile.integrityInventory.rawValue,
                offset: 0
            ))
            return
        }
        guard inventory.algorithm == "SHA-256" else {
            issues.append(VerificationIssue(
                code: "unsupported_digest_algorithm",
                message: "Only SHA-256 digest inventories are supported.",
                severity: .error,
                file: CaptureBundleFile.integrityInventory.rawValue,
                offset: 0
            ))
            return
        }

        if manifest.completionState != .clean {
            if !manifest.digests.isEmpty || !inventory.files.isEmpty {
                issues.append(VerificationIssue(
                    code: "unexpected_digest_claim",
                    message: "A non-clean bundle must not claim complete immutable digests.",
                    severity: .error,
                    file: CaptureBundleFile.integrityInventory.rawValue,
                    offset: 0
                ))
            }
            return
        }

        let expectedPaths = Set(Self.immutableFiles.map(\.rawValue))
        let manifestMap = digestMap(
            manifest.digests,
            expectedPaths: expectedPaths,
            sourceFile: .manifest,
            issues: &issues
        )
        let integrityMap = digestMap(
            inventory.files,
            expectedPaths: expectedPaths,
            sourceFile: .integrityInventory,
            issues: &issues
        )
        guard Set(manifestMap.keys) == expectedPaths,
              Set(integrityMap.keys) == expectedPaths else {
            issues.append(VerificationIssue(
                code: "digest_layout_mismatch",
                message: "The clean bundle digest inventory is incomplete.",
                severity: .error,
                file: CaptureBundleFile.integrityInventory.rawValue,
                offset: 0
            ))
            return
        }
        if manifestMap != integrityMap {
            issues.append(VerificationIssue(
                code: "digest_inventory_mismatch",
                message: "The manifest and integrity digest inventories disagree.",
                severity: .error,
                file: CaptureBundleFile.integrityInventory.rawValue,
                offset: 0
            ))
        }
        for path in expectedPaths {
            guard let data = fileData[path], let expected = integrityMap[path] else { continue }
            let actual = Digest.sha256(data).hexString
            if actual != expected {
                issues.append(VerificationIssue(
                    code: "digest_mismatch",
                    message: "The immutable file SHA-256 digest does not match.",
                    severity: .error,
                    file: path
                ))
            }
        }
    }

    func digestMap(
        _ entries: [CaptureFileDigest],
        expectedPaths: Set<String>,
        sourceFile: CaptureBundleFile,
        issues: inout [VerificationIssue]
    ) -> [String: String] {
        var result: [String: String] = [:]
        for entry in entries {
            guard isSafeInventoryPath(entry.path), expectedPaths.contains(entry.path) else {
                issues.append(VerificationIssue(
                    code: "unsafe_inventory_path",
                    message: "The digest inventory contains an unsafe or unsupported path.",
                    severity: .error,
                    file: sourceFile.rawValue,
                    offset: 0
                ))
                continue
            }
            guard SHA256Digest(hexString: entry.sha256) != nil else {
                issues.append(VerificationIssue(
                    code: "invalid_digest",
                    message: "A SHA-256 value is not 64 hexadecimal characters.",
                    severity: .error,
                    file: sourceFile.rawValue,
                    offset: 0
                ))
                continue
            }
            guard result.updateValue(entry.sha256.lowercased(), forKey: entry.path) == nil else {
                issues.append(VerificationIssue(
                    code: "duplicate_inventory_path",
                    message: "The digest inventory contains a duplicate path.",
                    severity: .error,
                    file: sourceFile.rawValue,
                    offset: 0
                ))
                continue
            }
        }
        return result
    }

    func isSafeInventoryPath(_ path: String) -> Bool {
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.contains("\0") else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            return false
        }
        return components.map(String.init).joined(separator: "/") == path
    }

    static var manifestDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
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
}

#if canImport(Darwin)
private final class ReadOnlyCaptureBundle: @unchecked Sendable {
    enum Error: Swift.Error {
        case invalidExtension
        case unsafeObject(path: String)
        case changedDuringRead(path: String)
        case io(path: String, underlying: Swift.Error)

        var issue: VerificationIssue {
            switch self {
            case .invalidExtension:
                return VerificationIssue(
                    code: "invalid_bundle_extension",
                    message: "The bundle path must end in .pendantcapture.",
                    severity: .error
                )
            case .unsafeObject(let path):
                return VerificationIssue(
                    code: "unsafe_filesystem_object",
                    message: "A required bundle object is missing, linked, or not a regular pinned object.",
                    severity: .error,
                    file: path
                )
            case .changedDuringRead(let path):
                return VerificationIssue(
                    code: "source_changed_during_verification",
                    message: "A bundle object changed while it was being verified.",
                    severity: .error,
                    file: path
                )
            case .io(let path, let underlying):
                return VerificationIssue(
                    code: "bundle_io_error",
                    message: "Unable to read the bundle object: \(underlying)",
                    severity: .error,
                    file: path
                )
            }
        }
    }

    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    private struct Snapshot: Equatable {
        let identity: Identity
        let byteCount: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int
    }

    private let rootDescriptor: Int32
    private let rootIdentity: Identity

    init(bundleURL: URL) throws {
        guard bundleURL.pathExtension == "pendantcapture" else { throw Error.invalidExtension }
        let descriptor = bundleURL.path.withCString {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else {
            let code = errno
            if code == ELOOP || code == ENOTDIR {
                throw Error.unsafeObject(path: ".")
            }
            throw Error.io(
                path: ".",
                underlying: NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            )
        }
        do {
            rootIdentity = try Self.directoryIdentity(descriptor, path: ".")
            rootDescriptor = descriptor
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    deinit {
        Darwin.close(rootDescriptor)
    }

    func read(_ file: CaptureBundleFile) throws -> Data {
        let components = file.rawValue.split(separator: "/").map(String.init)
        guard components.count == 1 || components.count == 2 else {
            throw Error.unsafeObject(path: file.rawValue)
        }

        let parent: Int32
        var ownedParent: Int32?
        if components.count == 2 {
            let directory = try openDirectory(components[0], path: components[0])
            parent = directory
            ownedParent = directory
        } else {
            guard try Self.directoryIdentity(
                rootDescriptor,
                path: ".",
                changedIfStructurallyInvalid: true
            ) == rootIdentity else {
                throw Error.changedDuringRead(path: ".")
            }
            parent = rootDescriptor
        }
        defer {
            if let ownedParent { Darwin.close(ownedParent) }
        }

        let name = components.last!
        let descriptor = name.withCString {
            openat(parent, $0, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else {
            throw Self.unopenedChildError(
                parent: parent,
                name: name,
                path: file.rawValue,
                expectedKind: .regularFile,
                openErrno: errno
            )
        }
        defer { Darwin.close(descriptor) }

        do {
            let before = try Self.regularSnapshot(descriptor, path: file.rawValue)
            try Self.validateName(
                descriptor: descriptor,
                snapshot: before,
                parent: parent,
                name: name,
                path: file.rawValue
            )
            let data = try Self.readAll(
                descriptor: descriptor,
                byteCount: before.byteCount,
                path: file.rawValue
            )
            let after = try Self.regularSnapshot(
                descriptor,
                path: file.rawValue,
                changedIfStructurallyInvalid: true
            )
            try Self.validateName(
                descriptor: descriptor,
                snapshot: after,
                parent: parent,
                name: name,
                path: file.rawValue
            )
            guard before == after else { throw Error.changedDuringRead(path: file.rawValue) }
            return data
        } catch let error as Error {
            throw error
        } catch {
            throw Error.io(path: file.rawValue, underlying: error)
        }
    }

    private func openDirectory(_ name: String, path: String) throws -> Int32 {
        let descriptor = name.withCString {
            openat(rootDescriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else {
            throw Self.unopenedChildError(
                parent: rootDescriptor,
                name: name,
                path: path,
                expectedKind: .directory,
                openErrno: errno
            )
        }
        do {
            let identity = try Self.directoryIdentity(descriptor, path: path)
            var status = stat()
            let result = name.withCString {
                fstatat(rootDescriptor, $0, &status, AT_SYMLINK_NOFOLLOW)
            }
            guard result == 0 else {
                throw Self.pinnedNameError(path: path, errno: errno)
            }
            guard status.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
                  Identity(device: status.st_dev, inode: status.st_ino) == identity else {
                throw Error.changedDuringRead(path: path)
            }
            return descriptor
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    private static func directoryIdentity(
        _ descriptor: Int32,
        path: String,
        changedIfStructurallyInvalid: Bool = false
    ) throws -> Identity {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw ioError(path: path, errno: errno)
        }
        guard status.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw changedIfStructurallyInvalid
                ? Error.changedDuringRead(path: path)
                : Error.unsafeObject(path: path)
        }
        return Identity(device: status.st_dev, inode: status.st_ino)
    }

    private static func regularSnapshot(
        _ descriptor: Int32,
        path: String,
        changedIfStructurallyInvalid: Bool = false
    ) throws -> Snapshot {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw ioError(path: path, errno: errno)
        }
        guard status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              status.st_nlink == 1,
              status.st_size >= 0 else {
            throw changedIfStructurallyInvalid
                ? Error.changedDuringRead(path: path)
                : Error.unsafeObject(path: path)
        }
        return Snapshot(
            identity: Identity(device: status.st_dev, inode: status.st_ino),
            byteCount: status.st_size,
            modifiedSeconds: status.st_mtimespec.tv_sec,
            modifiedNanoseconds: status.st_mtimespec.tv_nsec,
            changedSeconds: status.st_ctimespec.tv_sec,
            changedNanoseconds: status.st_ctimespec.tv_nsec
        )
    }

    private static func validateName(
        descriptor _: Int32,
        snapshot: Snapshot,
        parent: Int32,
        name: String,
        path: String
    ) throws {
        var status = stat()
        let result = name.withCString {
            fstatat(parent, $0, &status, AT_SYMLINK_NOFOLLOW)
        }
        guard result == 0 else {
            throw pinnedNameError(path: path, errno: errno)
        }
        guard status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              status.st_nlink == 1,
              Identity(device: status.st_dev, inode: status.st_ino) == snapshot.identity else {
            throw Error.changedDuringRead(path: path)
        }
    }

    private enum RequiredObjectKind {
        case regularFile
        case directory
    }

    private static func unopenedChildError(
        parent: Int32,
        name: String,
        path: String,
        expectedKind: RequiredObjectKind,
        openErrno: Int32
    ) -> Error {
        var status = stat()
        let result = name.withCString {
            fstatat(parent, $0, &status, AT_SYMLINK_NOFOLLOW)
        }
        if result == 0 {
            let type = status.st_mode & mode_t(S_IFMT)
            let hasExpectedLayout: Bool
            switch expectedKind {
            case .regularFile:
                hasExpectedLayout = type == mode_t(S_IFREG) && status.st_nlink == 1
            case .directory:
                hasExpectedLayout = type == mode_t(S_IFDIR)
            }
            return hasExpectedLayout
                ? ioError(path: path, errno: openErrno)
                : Error.unsafeObject(path: path)
        }

        let statErrno = errno
        if [ENOENT, ENOTDIR, ELOOP].contains(openErrno)
            || [ENOENT, ENOTDIR, ELOOP].contains(statErrno) {
            return Error.unsafeObject(path: path)
        }
        return ioError(path: path, errno: openErrno)
    }

    private static func pinnedNameError(path: String, errno code: Int32) -> Error {
        switch code {
        case ENOENT, ENOTDIR, ELOOP:
            Error.changedDuringRead(path: path)
        default:
            ioError(path: path, errno: code)
        }
    }

    private static func ioError(path: String, errno code: Int32) -> Error {
        Error.io(
            path: path,
            underlying: NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        )
    }

    private static func readAll(
        descriptor: Int32,
        byteCount: off_t,
        path: String
    ) throws -> Data {
        guard let count = Int(exactly: byteCount) else {
            throw Error.io(path: path, underlying: POSIXError(.EOVERFLOW))
        }
        var data = Data(count: count)
        var total = 0
        try data.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            while total < count {
                let amount = pread(
                    descriptor,
                    base.advanced(by: total),
                    count - total,
                    off_t(total)
                )
                if amount > 0 {
                    total += amount
                } else if amount == 0 {
                    break
                } else if errno != EINTR {
                    throw Error.io(
                        path: path,
                        underlying: NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    )
                }
            }
        }
        guard total == count else { throw Error.changedDuringRead(path: path) }
        return data
    }
}
#else
private final class ReadOnlyCaptureBundle: @unchecked Sendable {
    enum Error: Swift.Error {
        case unsupportedPlatform

        var issue: VerificationIssue {
            VerificationIssue(
                code: "unsupported_platform",
                message: "Descriptor-anchored capture verification is unavailable on this platform.",
                severity: .error
            )
        }
    }

    init(bundleURL _: URL) throws { throw Error.unsupportedPlatform }
    func read(_: CaptureBundleFile) throws -> Data { throw Error.unsupportedPlatform }
}
#endif
