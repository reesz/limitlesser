import Foundation
import PendantProtocol

public enum PendantRecordingBoundaryFamily: UInt8, Sendable, Equatable {
    case recording = 1
    case session = 2
    case unmarked = 3
    case physical = 4
}

public struct VerifiedPendantRecording: Sendable {
    public let sourceKey: String
    public let storageSession: Int
    public let firstPage: Int
    public let lastPage: Int
    public let packetCount: Int
    public let durationMilliseconds: UInt64
    public let recordedAtMilliseconds: Int64
    public let warnings: [String]
    public let highlights: [VerifiedPendantHighlight]

    let ordinal: UInt32
    let boundaryFamily: PendantRecordingBoundaryFamily
    let opusPackets: [Data]
    let pageEvidence: [PendantRecordingPageEvidence]
    let sourceRange: PendantRecordingRangeEvidence
    let associationRange: PendantRecordingRangeEvidence
}

public enum PendantRecordingGroupingVersion: UInt8, Sendable, Equatable {
    case completedVADChunksV1 = 1
    case physicalSessionsV2 = 2

    public static let current: Self = .physicalSessionsV2
}

public struct VerifiedPendantRecordingGrouping: Sendable {
    public let version: PendantRecordingGroupingVersion
    public let recordings: [VerifiedPendantRecording]
    public var orderedSourceKeys: [String] { recordings.map(\.sourceKey) }

    package init(
        version: PendantRecordingGroupingVersion,
        recordings: [VerifiedPendantRecording]
    ) {
        self.version = version
        self.recordings = recordings
    }
}

struct PendantRecordingPageEvidence: Sendable, Equatable {
    let pageKey: PageKey?
    let pageIndex: Int
    let firstFrame: Int
    let lastFrameExclusive: Int
    let firstWrapperOrdinal: Int
    let lastWrapperOrdinal: Int
    let rawPageDigest: SHA256Digest

    init(
        pageIndex: Int,
        firstFrame: Int,
        lastFrameExclusive: Int,
        firstWrapperOrdinal: Int = .min,
        lastWrapperOrdinal: Int = .max,
        rawPageDigest: SHA256Digest
    ) {
        pageKey = nil
        self.pageIndex = pageIndex
        self.firstFrame = firstFrame
        self.lastFrameExclusive = lastFrameExclusive
        self.firstWrapperOrdinal = firstWrapperOrdinal
        self.lastWrapperOrdinal = lastWrapperOrdinal
        self.rawPageDigest = rawPageDigest
    }

    init(
        pageKey: PageKey,
        firstFrame: Int,
        lastFrameExclusive: Int,
        firstWrapperOrdinal: Int,
        lastWrapperOrdinal: Int,
        rawPageDigest: SHA256Digest
    ) {
        self.pageKey = pageKey
        pageIndex = pageKey.index
        self.firstFrame = firstFrame
        self.lastFrameExclusive = lastFrameExclusive
        self.firstWrapperOrdinal = firstWrapperOrdinal
        self.lastWrapperOrdinal = lastWrapperOrdinal
        self.rawPageDigest = rawPageDigest
    }
}

struct PendantRecordingPositionEvidence: Sendable, Equatable {
    let pageKey: PageKey
    let frameOffset: Int
    let wrapperOrdinal: Int
}

struct PendantRecordingRangeEvidence: Sendable, Equatable {
    let start: PendantRecordingPositionEvidence
    let end: PendantRecordingPositionEvidence
}

public enum RecordingSessionExtractionError: Error, Sendable, Equatable {
    case missingPeripheralIdentifier
    case missingStorageSession(page: Int)
    case duplicatePage(PageKey)
    case nonIncreasingPageIndex(session: Int, previous: Int, incoming: Int)
    case recurringStorageSession(Int)
    case invalidBoundaryOffset(page: Int, offset: Int, packetCount: Int)
    case nonMonotonicBoundaryOffset(page: Int, previous: Int, incoming: Int)
    case contradictoryBoundary(page: Int, frameOffset: Int)
    case invalidAudioPacket(index: Int)
    case sourceIdentityOverflow
    case sourceKeyEvidenceMismatch
}

public enum PendantRecordingExtractionDiagnostic: Sendable, Equatable {
    case buttonEventOutsideRecording(markerKey: String)
}

public struct PendantRecordingExtractionResult: Sendable {
    public let recordings: [VerifiedPendantRecording]
    public let diagnostics: [PendantRecordingExtractionDiagnostic]
}

public struct RecordingSessionExtractor: Sendable {
    public init() {}

    public func extract(from capture: VerifiedFlashCapture) throws -> [VerifiedPendantRecording] {
        try extract(capture)
    }

    public func extract(
        _ capture: VerifiedFlashCapture,
        grouping: PendantRecordingGroupingVersion = .current
    ) throws -> [VerifiedPendantRecording] {
        try extractWithDiagnostics(capture, grouping: grouping).recordings
    }

    public func extractWithDiagnostics(
        _ capture: VerifiedFlashCapture,
        grouping: PendantRecordingGroupingVersion = .current
    ) throws -> PendantRecordingExtractionResult {
        guard let peripheral = capture.manifest.metadata.peripheralIdentifier else {
            throw RecordingSessionExtractionError.missingPeripheralIdentifier
        }
        let family = Self.boundaryFamily(for: capture.pages)
        let chunks = try Self.storageChunks(capture.pages)
        var recordings: [VerifiedPendantRecording] = []
        for chunk in chunks {
            recordings.append(contentsOf: try extract(
                pages: chunk.pages,
                storageSession: chunk.session,
                peripheral: peripheral,
                family: family
            ))
        }
        let grouped: [VerifiedPendantRecording]
        switch grouping {
        case .completedVADChunksV1:
            grouped = recordings
        case .physicalSessionsV2:
            grouped = try Self.coalescePhysicalRecordings(
                recordings,
                pages: capture.pages,
                peripheral: peripheral
            )
        }
        return try Self.project(
            capture.buttonEvents,
            onto: grouped,
            pages: capture.pages,
            grouping: grouping
        )
    }

    public func extract(
        _ capture: VerifiedFlashCapture,
        matchingOrderedSourceKeys expected: [String]
    ) throws -> VerifiedPendantRecordingGrouping {
        let current = try extract(capture, grouping: .physicalSessionsV2)
        if Self.matches(
            expected,
            recordings: current,
            captureHasOpusPackets: capture.pages.contains { !$0.opusPackets.isEmpty }
        ) {
            return VerifiedPendantRecordingGrouping(
                version: .physicalSessionsV2,
                recordings: current
            )
        }

        let legacy = try extract(capture, grouping: .completedVADChunksV1)
        if Self.matches(
            expected,
            recordings: legacy,
            captureHasOpusPackets: capture.pages.contains { !$0.opusPackets.isEmpty }
        ) {
            return VerifiedPendantRecordingGrouping(
                version: .completedVADChunksV1,
                recordings: legacy
            )
        }
        throw RecordingSessionExtractionError.sourceKeyEvidenceMismatch
    }
}

extension RecordingSessionExtractor {
    struct StorageChunk {
        let session: Int
        let pages: [VerifiedFlashPage]
    }

    struct Position: Comparable {
        let pageOffset: Int
        let frameOffset: Int
        let wrapperOrdinal: Int

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.pageOffset != rhs.pageOffset { return lhs.pageOffset < rhs.pageOffset }
            if lhs.frameOffset != rhs.frameOffset { return lhs.frameOffset < rhs.frameOffset }
            return lhs.wrapperOrdinal < rhs.wrapperOrdinal
        }
    }

    struct BoundaryEvent {
        let position: Position
        let kind: RecordingBoundary.Kind
        let pageIndex: Int
    }

    struct PendingRange {
        let start: Position
        let end: Position
        let hasStart: Bool
        let hasStop: Bool
    }

    struct PhysicalRange {
        let start: Position
        let end: Position
        let recordedAtMilliseconds: Int64?
    }

    /// Canonical v1 source keys hash fixed-width network-order fields:
    /// domain, UUID, storage session, boundary family/completeness/ordinal,
    /// endpoint coordinates, ordered page slices/digests, packet count, and
    /// SHA-256 of length-prefixed packets.
    static let sourceKeyDomain = Data("limitlesser.pendant.recording.v1\0".utf8)

    static func matches(
        _ expected: [String],
        recordings: [VerifiedPendantRecording],
        captureHasOpusPackets: Bool
    ) -> Bool {
        if expected.isEmpty {
            return !captureHasOpusPackets && recordings.isEmpty
        }
        guard expected.allSatisfy({ !$0.isEmpty }),
              Set(expected).count == expected.count else {
            return false
        }
        return recordings.map(\.sourceKey) == expected
    }

    static func boundaryFamily(for pages: [VerifiedFlashPage]) -> PendantRecordingBoundaryFamily {
        if pages.contains(where: { page in
            page.boundaries.contains { $0.kind == .startRecording || $0.kind == .stopRecording }
        }) {
            return .recording
        }
        if pages.contains(where: { page in
            page.boundaries.contains { $0.kind == .startSession || $0.kind == .stopSession }
        }) {
            return .session
        }
        return .unmarked
    }

    static func coalescePhysicalRecordings(
        _ recordings: [VerifiedPendantRecording],
        pages: [VerifiedFlashPage],
        peripheral: UUID
    ) throws -> [VerifiedPendantRecording] {
        let ranges = try physicalRanges(in: pages)
        guard ranges != nil else { return recordings }
        guard let ranges, !ranges.isEmpty else { return [] }

        let pageOffsets = Dictionary(uniqueKeysWithValues: pages.enumerated().map { ($1.key, $0) })
        var output: [VerifiedPendantRecording] = []
        for range in ranges {
            var segments: [VerifiedPendantRecording] = []
            for recording in recordings {
                let sourceRange = try position(recording.sourceRange, pageOffsets: pageOffsets)
                if sourceRange.0 >= range.start, sourceRange.0 < range.end {
                    segments.append(recording)
                }
            }
            guard !segments.isEmpty else { continue }
            let associationRange = rangeEvidence(range, pages: pages)
            let recordedAtMilliseconds = range.recordedAtMilliseconds
                ?? segments[0].recordedAtMilliseconds
            if segments.count == 1 {
                output.append(copy(
                    segments[0],
                    recordedAtMilliseconds: recordedAtMilliseconds,
                    associationRange: associationRange
                ))
            } else {
                try output.append(merge(
                    segments,
                    peripheral: peripheral,
                    recordedAtMilliseconds: recordedAtMilliseconds,
                    associationRange: associationRange
                ))
            }
        }
        return output
    }

    static func physicalRanges(in pages: [VerifiedFlashPage]) throws -> [PhysicalRange]? {
        var sawPhysicalBoundary = false
        var sawAcceptedBoundary = false
        var activeStart: (position: Position, recordedAtMilliseconds: Int64?)?
        var ranges: [PhysicalRange] = []

        for (pageOffset, page) in pages.enumerated() {
            for boundary in page.boundaries where belongs(boundary.kind, to: .physical) {
                sawPhysicalBoundary = true
                guard boundary.frameOffset >= 0,
                      boundary.frameOffset <= page.opusPackets.count else {
                    throw RecordingSessionExtractionError.invalidBoundaryOffset(
                        page: page.key.index,
                        offset: boundary.frameOffset,
                        packetCount: page.opusPackets.count
                    )
                }
                let position = Position(
                    pageOffset: pageOffset,
                    frameOffset: boundary.frameOffset,
                    wrapperOrdinal: boundary.wrapperOrdinal
                )
                if isStart(boundary.kind, family: .physical) {
                    guard activeStart == nil else {
                        throw RecordingSessionExtractionError.contradictoryBoundary(
                            page: page.key.index,
                            frameOffset: boundary.frameOffset
                        )
                    }
                    activeStart = (position, boundary.timestampMilliseconds)
                    sawAcceptedBoundary = true
                } else if let start = activeStart {
                    ranges.append(PhysicalRange(
                        start: start.position,
                        end: position,
                        recordedAtMilliseconds: start.recordedAtMilliseconds
                    ))
                    activeStart = nil
                    sawAcceptedBoundary = true
                } else if sawAcceptedBoundary {
                    throw RecordingSessionExtractionError.contradictoryBoundary(
                        page: page.key.index,
                        frameOffset: boundary.frameOffset
                    )
                }
            }
        }
        return sawPhysicalBoundary ? ranges : nil
    }

    static func merge(
        _ segments: [VerifiedPendantRecording],
        peripheral: UUID,
        recordedAtMilliseconds: Int64,
        associationRange: PendantRecordingRangeEvidence
    ) throws -> VerifiedPendantRecording {
        guard let first = segments.first else {
            throw RecordingSessionExtractionError.sourceIdentityOverflow
        }
        let packets = segments.flatMap(\.opusPackets)
        let evidence = segments.flatMap(\.pageEvidence)
        guard let firstEvidence = evidence.first, let lastEvidence = evidence.last else {
            throw RecordingSessionExtractionError.sourceIdentityOverflow
        }
        let duration: UInt64
        do {
            duration = try BundleVerifier.audioDurationMilliseconds(for: packets)
        } catch let VerifiedCaptureSnapshotError.invalidAudioPacket(index) {
            throw RecordingSessionExtractionError.invalidAudioPacket(index: index)
        } catch {
            throw RecordingSessionExtractionError.sourceIdentityOverflow
        }
        let sourceKey = try sourceKey(
            peripheral: peripheral,
            storageSession: first.storageSession,
            family: .physical,
            hasStart: true,
            hasStop: true,
            ordinal: first.ordinal,
            evidence: evidence,
            packets: packets
        )
        return VerifiedPendantRecording(
            sourceKey: sourceKey,
            storageSession: first.storageSession,
            firstPage: firstEvidence.pageIndex,
            lastPage: lastEvidence.pageIndex,
            packetCount: packets.count,
            durationMilliseconds: duration,
            recordedAtMilliseconds: recordedAtMilliseconds,
            warnings: segments.flatMap(\.warnings),
            highlights: [],
            ordinal: first.ordinal,
            boundaryFamily: .physical,
            opusPackets: packets,
            pageEvidence: evidence,
            sourceRange: PendantRecordingRangeEvidence(
                start: first.sourceRange.start,
                end: segments[segments.count - 1].sourceRange.end
            ),
            associationRange: associationRange
        )
    }

    static func copy(
        _ recording: VerifiedPendantRecording,
        recordedAtMilliseconds: Int64,
        associationRange: PendantRecordingRangeEvidence? = nil
    ) -> VerifiedPendantRecording {
        VerifiedPendantRecording(
            sourceKey: recording.sourceKey,
            storageSession: recording.storageSession,
            firstPage: recording.firstPage,
            lastPage: recording.lastPage,
            packetCount: recording.packetCount,
            durationMilliseconds: recording.durationMilliseconds,
            recordedAtMilliseconds: recordedAtMilliseconds,
            warnings: recording.warnings,
            highlights: recording.highlights,
            ordinal: recording.ordinal,
            boundaryFamily: recording.boundaryFamily,
            opusPackets: recording.opusPackets,
            pageEvidence: recording.pageEvidence,
            sourceRange: recording.sourceRange,
            associationRange: associationRange ?? recording.associationRange
        )
    }

    static func project(
        _ events: [VerifiedPendantButtonEvent],
        onto recordings: [VerifiedPendantRecording],
        pages: [VerifiedFlashPage],
        grouping: PendantRecordingGroupingVersion
    ) throws -> PendantRecordingExtractionResult {
        let pageOffsets = Dictionary(uniqueKeysWithValues: pages.enumerated().map { ($1.key, $0) })
        let associationRanges = try recordings.map { recording -> (Position, Position) in
            try position(recording.associationRange, pageOffsets: pageOffsets)
        }
        var projected = Array(repeating: [VerifiedPendantHighlight](), count: recordings.count)
        var diagnostics: [PendantRecordingExtractionDiagnostic] = []

        for event in events {
            var association: (recording: Int, location: PendantButtonEvidenceLocation)?
            for location in event.evidenceLocations {
                guard let eventPageOffset = pageOffsets[location.pageKey] else { continue }
                let eventPosition = Position(
                    pageOffset: eventPageOffset,
                    frameOffset: location.frameOffset,
                    wrapperOrdinal: location.wrapperOrdinal
                )
                for (index, range) in associationRanges.enumerated() {
                    guard eventPosition > range.0,
                          eventPosition < range.1 else { continue }
                    association = (index, location)
                    break
                }
                if association != nil { break }
            }

            guard let association else {
                diagnostics.append(.buttonEventOutsideRecording(markerKey: event.markerKey))
                continue
            }
            projected[association.recording].append(try highlight(
                event,
                at: association.location,
                recording: recordings[association.recording],
                pages: pages,
                pageOffsets: pageOffsets
            ))
        }

        let output = recordings.enumerated().map { index, recording in
            copy(recording, highlights: projected[index])
        }
        return PendantRecordingExtractionResult(recordings: output, diagnostics: diagnostics)
    }

    static func position(
        _ range: PendantRecordingRangeEvidence,
        pageOffsets: [PageKey: Int]
    ) throws -> (Position, Position) {
        guard let startPageOffset = pageOffsets[range.start.pageKey],
              let endPageOffset = pageOffsets[range.end.pageKey] else {
            throw RecordingSessionExtractionError.sourceIdentityOverflow
        }
        return (
            Position(
                pageOffset: startPageOffset,
                frameOffset: range.start.frameOffset,
                wrapperOrdinal: range.start.wrapperOrdinal
            ),
            Position(
                pageOffset: endPageOffset,
                frameOffset: range.end.frameOffset,
                wrapperOrdinal: range.end.wrapperOrdinal
            )
        )
    }

    static func rangeEvidence(
        _ range: PhysicalRange,
        pages: [VerifiedFlashPage]
    ) -> PendantRecordingRangeEvidence {
        PendantRecordingRangeEvidence(
            start: PendantRecordingPositionEvidence(
                pageKey: pages[range.start.pageOffset].key,
                frameOffset: range.start.frameOffset,
                wrapperOrdinal: range.start.wrapperOrdinal
            ),
            end: PendantRecordingPositionEvidence(
                pageKey: pages[range.end.pageOffset].key,
                frameOffset: range.end.frameOffset,
                wrapperOrdinal: range.end.wrapperOrdinal
            )
        )
    }

    static func highlight(
        _ event: VerifiedPendantButtonEvent,
        at location: PendantButtonEvidenceLocation,
        recording: VerifiedPendantRecording,
        pages: [VerifiedFlashPage],
        pageOffsets: [PageKey: Int]
    ) throws -> VerifiedPendantHighlight {
        guard let eventPageOffset = pageOffsets[location.pageKey] else {
            throw RecordingSessionExtractionError.sourceIdentityOverflow
        }
        var prefix: UInt64 = 0
        var projection: VerifiedPendantHighlight.Projection?
        let retainedSlices = recording.pageEvidence.filter {
            $0.firstFrame < $0.lastFrameExclusive
        }
        for (sliceIndex, slice) in retainedSlices.enumerated() {
            guard let slicePageKey = slice.pageKey,
                  let slicePageOffset = pageOffsets[slicePageKey] else {
                throw RecordingSessionExtractionError.sourceIdentityOverflow
            }
            let sliceStart = Position(
                pageOffset: slicePageOffset,
                frameOffset: slice.firstFrame,
                wrapperOrdinal: slice.firstWrapperOrdinal
            )
            let sliceEnd = Position(
                pageOffset: slicePageOffset,
                frameOffset: slice.lastFrameExclusive,
                wrapperOrdinal: slice.lastWrapperOrdinal
            )
            let eventPosition = Position(
                pageOffset: eventPageOffset,
                frameOffset: location.frameOffset,
                wrapperOrdinal: location.wrapperOrdinal
            )
            if eventPosition < sliceStart {
                projection = sliceIndex == 0 ? .leadingSeam : .compressedSilenceSeam
                break
            }
            if eventPosition <= sliceEnd, eventPageOffset == slicePageOffset {
                let end = min(location.frameOffset, slice.lastFrameExclusive)
                prefix += try packetDuration(
                    Array(pages[slicePageOffset].opusPackets[slice.firstFrame ..< end])
                )
                projection = .exactAudioPosition
                break
            }
            prefix += try packetDuration(
                Array(pages[slicePageOffset].opusPackets[
                    slice.firstFrame ..< slice.lastFrameExclusive
                ])
            )
        }
        if projection == nil { projection = .trailingSeam }
        guard let time = Int64(exactly: prefix) else {
            throw RecordingSessionExtractionError.sourceIdentityOverflow
        }
        return VerifiedPendantHighlight(
            markerKey: event.markerKey,
            timeMilliseconds: time,
            projection: projection!,
            evidence: event
        )
    }

    static func packetDuration(_ packets: [Data]) throws -> UInt64 {
        do {
            return try BundleVerifier.audioDurationMilliseconds(for: packets)
        } catch VerifiedCaptureSnapshotError.invalidAudioPacket(let index) {
            throw RecordingSessionExtractionError.invalidAudioPacket(index: index)
        } catch {
            throw RecordingSessionExtractionError.sourceIdentityOverflow
        }
    }

    static func copy(
        _ recording: VerifiedPendantRecording,
        highlights: [VerifiedPendantHighlight]
    ) -> VerifiedPendantRecording {
        VerifiedPendantRecording(
            sourceKey: recording.sourceKey,
            storageSession: recording.storageSession,
            firstPage: recording.firstPage,
            lastPage: recording.lastPage,
            packetCount: recording.packetCount,
            durationMilliseconds: recording.durationMilliseconds,
            recordedAtMilliseconds: recording.recordedAtMilliseconds,
            warnings: recording.warnings,
            highlights: highlights,
            ordinal: recording.ordinal,
            boundaryFamily: recording.boundaryFamily,
            opusPackets: recording.opusPackets,
            pageEvidence: recording.pageEvidence,
            sourceRange: recording.sourceRange,
            associationRange: recording.associationRange
        )
    }

    static func storageChunks(_ pages: [VerifiedFlashPage]) throws -> [StorageChunk] {
        var seenKeys = Set<PageKey>()
        var completedSessions = Set<Int>()
        var chunks: [StorageChunk] = []
        var currentSession: Int?
        var currentPages: [VerifiedFlashPage] = []

        for page in pages {
            guard seenKeys.insert(page.key).inserted else {
                throw RecordingSessionExtractionError.duplicatePage(page.key)
            }
            guard let session = page.key.session else {
                throw RecordingSessionExtractionError.missingStorageSession(page: page.key.index)
            }
            if session != currentSession {
                if let currentSession {
                    chunks.append(StorageChunk(session: currentSession, pages: currentPages))
                    completedSessions.insert(currentSession)
                }
                guard !completedSessions.contains(session) else {
                    throw RecordingSessionExtractionError.recurringStorageSession(session)
                }
                currentSession = session
                currentPages = []
            }
            if let previous = currentPages.last?.key.index, page.key.index <= previous {
                throw RecordingSessionExtractionError.nonIncreasingPageIndex(
                    session: session,
                    previous: previous,
                    incoming: page.key.index
                )
            }
            currentPages.append(page)
        }
        if let currentSession {
            chunks.append(StorageChunk(session: currentSession, pages: currentPages))
        }
        return chunks
    }

    func extract(
        pages: [VerifiedFlashPage],
        storageSession: Int,
        peripheral: UUID,
        family: PendantRecordingBoundaryFamily
    ) throws -> [VerifiedPendantRecording] {
        guard !pages.isEmpty else { return [] }
        let events = try Self.events(in: pages, family: family)
        let beginning = Position(pageOffset: 0, frameOffset: 0, wrapperOrdinal: Int.min)
        let end = Position(
            pageOffset: pages.count - 1,
            frameOffset: pages[pages.count - 1].opusPackets.count,
            wrapperOrdinal: Int.max
        )
        var ranges: [PendingRange] = []
        var cursor = beginning
        var activeStart: Position?
        var sawBoundary = false

        for event in events {
            let isStart = Self.isStart(event.kind, family: family)
            if isStart {
                guard activeStart == nil else {
                    throw RecordingSessionExtractionError.contradictoryBoundary(
                        page: event.pageIndex,
                        frameOffset: event.position.frameOffset
                    )
                }
                ranges.append(PendingRange(
                    start: cursor,
                    end: event.position,
                    hasStart: false,
                    hasStop: false
                ))
                activeStart = event.position
                cursor = event.position
            } else if let start = activeStart {
                ranges.append(PendingRange(
                    start: start,
                    end: event.position,
                    hasStart: true,
                    hasStop: true
                ))
                activeStart = nil
                cursor = event.position
            } else {
                guard !sawBoundary else {
                    throw RecordingSessionExtractionError.contradictoryBoundary(
                        page: event.pageIndex,
                        frameOffset: event.position.frameOffset
                    )
                }
                ranges.append(PendingRange(
                    start: cursor,
                    end: event.position,
                    hasStart: false,
                    hasStop: true
                ))
                cursor = event.position
            }
            sawBoundary = true
        }

        if let activeStart {
            ranges.append(PendingRange(start: activeStart, end: end, hasStart: true, hasStop: false))
        } else {
            ranges.append(PendingRange(start: cursor, end: end, hasStart: false, hasStop: false))
        }

        var output: [VerifiedPendantRecording] = []
        var rawOrdinal = 0
        for range in ranges {
            guard Self.hasPackets(in: range, pages: pages) else { continue }
            let ordinal = rawOrdinal
            rawOrdinal += 1
            guard family != .recording || (range.hasStart && range.hasStop) else { continue }
            guard let recording = try Self.makeRecording(
                range: range,
                pages: pages,
                peripheral: peripheral,
                storageSession: storageSession,
                family: family,
                ordinal: ordinal
            ) else { continue }
            output.append(recording)
        }
        return output
    }

    static func events(
        in pages: [VerifiedFlashPage],
        family: PendantRecordingBoundaryFamily
    ) throws -> [BoundaryEvent] {
        guard family != .unmarked else { return [] }
        var events: [BoundaryEvent] = []
        for (pageOffset, page) in pages.enumerated() {
            var previousOffset = 0
            for boundary in page.boundaries where belongs(boundary.kind, to: family) {
                guard boundary.frameOffset >= 0,
                      boundary.frameOffset <= page.opusPackets.count else {
                    throw RecordingSessionExtractionError.invalidBoundaryOffset(
                        page: page.key.index,
                        offset: boundary.frameOffset,
                        packetCount: page.opusPackets.count
                    )
                }
                guard boundary.frameOffset >= previousOffset else {
                    throw RecordingSessionExtractionError.nonMonotonicBoundaryOffset(
                        page: page.key.index,
                        previous: previousOffset,
                        incoming: boundary.frameOffset
                    )
                }
                previousOffset = boundary.frameOffset
                events.append(BoundaryEvent(
                    position: Position(
                        pageOffset: pageOffset,
                        frameOffset: boundary.frameOffset,
                        wrapperOrdinal: boundary.wrapperOrdinal
                    ),
                    kind: boundary.kind,
                    pageIndex: page.key.index
                ))
            }
        }
        return events
    }

    static func belongs(
        _ kind: RecordingBoundary.Kind,
        to family: PendantRecordingBoundaryFamily
    ) -> Bool {
        switch family {
        case .recording: kind == .startRecording || kind == .stopRecording
        case .session: kind == .startSession || kind == .stopSession
        case .unmarked: false
        case .physical: kind == .startPhysicalRecording || kind == .stopPhysicalRecording
        }
    }

    static func isStart(
        _ kind: RecordingBoundary.Kind,
        family: PendantRecordingBoundaryFamily
    ) -> Bool {
        switch family {
        case .recording: kind == .startRecording
        case .session: kind == .startSession
        case .unmarked: false
        case .physical: kind == .startPhysicalRecording
        }
    }

    static func hasPackets(in range: PendingRange, pages: [VerifiedFlashPage]) -> Bool {
        for pageOffset in range.start.pageOffset ... range.end.pageOffset {
            let page = pages[pageOffset]
            let firstFrame = pageOffset == range.start.pageOffset ? range.start.frameOffset : 0
            let lastFrame = pageOffset == range.end.pageOffset
                ? range.end.frameOffset
                : page.opusPackets.count
            if firstFrame < lastFrame { return true }
        }
        return false
    }

    static func makeRecording(
        range: PendingRange,
        pages: [VerifiedFlashPage],
        peripheral: UUID,
        storageSession: Int,
        family: PendantRecordingBoundaryFamily,
        ordinal: Int
    ) throws -> VerifiedPendantRecording? {
        var packets: [Data] = []
        var evidence: [PendantRecordingPageEvidence] = []
        for pageOffset in range.start.pageOffset ... range.end.pageOffset {
            let page = pages[pageOffset]
            let firstFrame = pageOffset == range.start.pageOffset ? range.start.frameOffset : 0
            let lastFrame = pageOffset == range.end.pageOffset
                ? range.end.frameOffset
                : page.opusPackets.count
            guard firstFrame <= lastFrame else {
                throw RecordingSessionExtractionError.sourceIdentityOverflow
            }
            evidence.append(PendantRecordingPageEvidence(
                pageKey: page.key,
                firstFrame: firstFrame,
                lastFrameExclusive: lastFrame,
                firstWrapperOrdinal: pageOffset == range.start.pageOffset
                    ? range.start.wrapperOrdinal
                    : .min,
                lastWrapperOrdinal: pageOffset == range.end.pageOffset
                    ? range.end.wrapperOrdinal
                    : .max,
                rawPageDigest: page.rawPageDigest
            ))
            packets.append(contentsOf: page.opusPackets[firstFrame ..< lastFrame])
        }
        guard !packets.isEmpty else { return nil }

        let duration: UInt64
        do {
            duration = try BundleVerifier.audioDurationMilliseconds(for: packets)
        } catch VerifiedCaptureSnapshotError.invalidAudioPacket(let index) {
            throw RecordingSessionExtractionError.invalidAudioPacket(index: index)
        } catch {
            throw RecordingSessionExtractionError.sourceIdentityOverflow
        }
        let preRollPackets = Array(
            pages[range.start.pageOffset].opusPackets[0 ..< range.start.frameOffset]
        )
        let preRollDuration: UInt64
        do {
            preRollDuration = try BundleVerifier.audioDurationMilliseconds(for: preRollPackets)
        } catch {
            throw RecordingSessionExtractionError.sourceIdentityOverflow
        }
        guard let preRollMilliseconds = Int64(exactly: preRollDuration) else {
            throw RecordingSessionExtractionError.sourceIdentityOverflow
        }
        let (recordedAtMilliseconds, overflow) = pages[range.start.pageOffset]
            .timestampMilliseconds.addingReportingOverflow(preRollMilliseconds)
        guard !overflow else { throw RecordingSessionExtractionError.sourceIdentityOverflow }
        let ordinalValue = try exactUInt32(ordinal)
        let sourceKey = try sourceKey(
            peripheral: peripheral,
            storageSession: storageSession,
            family: family,
            hasStart: range.hasStart,
            hasStop: range.hasStop,
            ordinal: ordinalValue,
            evidence: evidence,
            packets: packets
        )
        var warnings: [String] = []
        if !range.hasStart { warnings.append("missing_start_boundary") }
        if !range.hasStop { warnings.append("missing_stop_boundary") }
        return VerifiedPendantRecording(
            sourceKey: sourceKey,
            storageSession: storageSession,
            firstPage: evidence[0].pageIndex,
            lastPage: evidence[evidence.count - 1].pageIndex,
            packetCount: packets.count,
            durationMilliseconds: duration,
            recordedAtMilliseconds: recordedAtMilliseconds,
            warnings: warnings,
            highlights: [],
            ordinal: ordinalValue,
            boundaryFamily: family,
            opusPackets: packets,
            pageEvidence: evidence,
            sourceRange: PendantRecordingRangeEvidence(
                start: PendantRecordingPositionEvidence(
                    pageKey: pages[range.start.pageOffset].key,
                    frameOffset: range.start.frameOffset,
                    wrapperOrdinal: range.start.wrapperOrdinal
                ),
                end: PendantRecordingPositionEvidence(
                    pageKey: pages[range.end.pageOffset].key,
                    frameOffset: range.end.frameOffset,
                    wrapperOrdinal: range.end.wrapperOrdinal
                )
            ),
            associationRange: PendantRecordingRangeEvidence(
                start: PendantRecordingPositionEvidence(
                    pageKey: pages[range.start.pageOffset].key,
                    frameOffset: range.start.frameOffset,
                    wrapperOrdinal: range.start.wrapperOrdinal
                ),
                end: PendantRecordingPositionEvidence(
                    pageKey: pages[range.end.pageOffset].key,
                    frameOffset: range.end.frameOffset,
                    wrapperOrdinal: range.end.wrapperOrdinal
                )
            )
        )
    }

    static func sourceKey(
        peripheral: UUID,
        storageSession: Int,
        family: PendantRecordingBoundaryFamily,
        hasStart: Bool,
        hasStop: Bool,
        ordinal: UInt32,
        evidence: [PendantRecordingPageEvidence],
        packets: [Data]
    ) throws -> String {
        var bytes = sourceKeyDomain
        var uuid = peripheral.uuid
        withUnsafeBytes(of: &uuid) { bytes.append(contentsOf: $0) }
        bytes.appendBigEndian(try exactUInt64(storageSession))
        bytes.append(family.rawValue)
        bytes.append((hasStart ? 1 : 0) | (hasStop ? 2 : 0))
        bytes.appendBigEndian(ordinal)
        bytes.appendBigEndian(try exactUInt64(evidence[0].pageIndex))
        bytes.appendBigEndian(try exactUInt32(evidence[0].firstFrame))
        bytes.appendBigEndian(try exactUInt64(evidence[evidence.count - 1].pageIndex))
        bytes.appendBigEndian(try exactUInt32(evidence[evidence.count - 1].lastFrameExclusive))
        bytes.appendBigEndian(try exactUInt32(evidence.count))
        for page in evidence {
            bytes.appendBigEndian(try exactUInt64(page.pageIndex))
            bytes.appendBigEndian(try exactUInt32(page.firstFrame))
            bytes.appendBigEndian(try exactUInt32(page.lastFrameExclusive))
            bytes.append(page.rawPageDigest.bytes)
        }
        bytes.appendBigEndian(try exactUInt32(packets.count))
        var audioMaterial = Data()
        for packet in packets {
            audioMaterial.appendBigEndian(try exactUInt32(packet.count))
            audioMaterial.append(packet)
        }
        bytes.append(Digest.sha256(audioMaterial).bytes)
        return Digest.sha256(bytes).hexString
    }

    static func exactUInt32(_ value: Int) throws -> UInt32 {
        guard let result = UInt32(exactly: value) else {
            throw RecordingSessionExtractionError.sourceIdentityOverflow
        }
        return result
    }

    static func exactUInt64(_ value: Int) throws -> UInt64 {
        guard let result = UInt64(exactly: value) else {
            throw RecordingSessionExtractionError.sourceIdentityOverflow
        }
        return result
    }
}

private extension FixedWidthInteger {
    var bigEndianBytes: [UInt8] {
        (0 ..< MemoryLayout<Self>.size).reversed().map { index in
            UInt8(truncatingIfNeeded: self >> (index * 8))
        }
    }
}

private extension Data {
    mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        append(contentsOf: value.bigEndianBytes)
    }
}
