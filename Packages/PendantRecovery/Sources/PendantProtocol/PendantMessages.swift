import Foundation

public struct StorageState: Sendable, Equatable, Codable {
    public let oldestFlashPage: Int
    public let newestFlashPage: Int
    public let currentStorageSession: Int
    public let freeCapturePages: Int
    public let totalCapturePages: Int

    public init(
        oldestFlashPage: Int,
        newestFlashPage: Int,
        currentStorageSession: Int,
        freeCapturePages: Int,
        totalCapturePages: Int
    ) {
        self.oldestFlashPage = oldestFlashPage
        self.newestFlashPage = newestFlashPage
        self.currentStorageSession = currentStorageSession
        self.freeCapturePages = freeCapturePages
        self.totalCapturePages = totalCapturePages
    }
}

public struct SessionMarkers: Sendable, Equatable, Codable {
    public var didStartSession: Bool
    public var didStopSession: Bool
    public var didStartRecording: Bool
    public var didStopRecording: Bool

    public init(
        didStartSession: Bool = false,
        didStopSession: Bool = false,
        didStartRecording: Bool = false,
        didStopRecording: Bool = false
    ) {
        self.didStartSession = didStartSession
        self.didStopSession = didStopSession
        self.didStartRecording = didStartRecording
        self.didStopRecording = didStopRecording
    }

    mutating func merge(_ other: Self) {
        didStartSession = didStartSession || other.didStartSession
        didStopSession = didStopSession || other.didStopSession
        didStartRecording = didStartRecording || other.didStartRecording
        didStopRecording = didStopRecording || other.didStopRecording
    }
}

public enum FlashPageParsingProfile: Sendable {
    case strict
    case nonDestructiveImport
}

public struct RecordingBoundary: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case startRecording
        case stopRecording
        case startSession
        case stopSession
        case startPhysicalRecording
        case stopPhysicalRecording
    }

    public let kind: Kind
    public let frameOffset: Int
    public let wrapperOrdinal: Int
    public let timestampMilliseconds: Int64?

    public init(
        kind: Kind,
        frameOffset: Int,
        wrapperOrdinal: Int = 0,
        timestampMilliseconds: Int64? = nil
    ) {
        self.kind = kind
        self.frameOffset = frameOffset
        self.wrapperOrdinal = wrapperOrdinal
        self.timestampMilliseconds = timestampMilliseconds
    }
}

public enum PageClassification: String, Sendable, Equatable, Codable {
    case audio
    case diagnostic
    case unsafeAudioParse
}

public struct OpaqueWrapperSibling: Codable, Equatable, Hashable, Sendable {
    public let wrapperOrdinal: Int
    public let fieldNumber: UInt64
    public let wireType: UInt64
    public let valueByteCount: Int

    public init(
        wrapperOrdinal: Int,
        fieldNumber: UInt64,
        wireType: UInt64,
        valueByteCount: Int
    ) {
        self.wrapperOrdinal = wrapperOrdinal
        self.fieldNumber = fieldNumber
        self.wireType = wireType
        self.valueByteCount = valueByteCount
    }
}

public struct FlashPage: Sendable, Equatable, Codable {
    public let index: Int
    public let session: Int?
    public let sequence: Int?
    public let timestampMilliseconds: Int64
    public let markers: SessionMarkers
    public let rawData: Data
    public let opusFrames: [Data]
    public let boundaries: [RecordingBoundary]
    public let classification: PageClassification
    public let opaqueWrapperSiblings: [OpaqueWrapperSibling]
    public let buttonEnvelopeCandidates: [PendantButtonEnvelopeCandidate]

    public var buttonEvents: [DecodedPendantButtonEvent] {
        PendantButtonEventDecoder.decode(
            candidates: buttonEnvelopeCandidates,
            pageIndex: index
        )
    }

    private enum CodingKeys: String, CodingKey {
        case index
        case session
        case sequence
        case timestampMilliseconds
        case markers
        case rawData
        case opusFrames
        case boundaries
        case classification
        case opaqueWrapperSiblings
        case buttonEnvelopeCandidates
    }

    public init(
        index: Int,
        session: Int?,
        sequence: Int?,
        timestampMilliseconds: Int64,
        markers: SessionMarkers,
        rawData: Data,
        opusFrames: [Data],
        boundaries: [RecordingBoundary] = [],
        classification: PageClassification,
        opaqueWrapperSiblings: [OpaqueWrapperSibling] = [],
        buttonEnvelopeCandidates: [PendantButtonEnvelopeCandidate] = []
    ) {
        self.index = index
        self.session = session
        self.sequence = sequence
        self.timestampMilliseconds = timestampMilliseconds
        self.markers = markers
        self.rawData = rawData
        self.opusFrames = opusFrames
        self.boundaries = boundaries
        self.classification = classification
        self.opaqueWrapperSiblings = opaqueWrapperSiblings
        self.buttonEnvelopeCandidates = buttonEnvelopeCandidates
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        index = try container.decode(Int.self, forKey: .index)
        session = try container.decodeIfPresent(Int.self, forKey: .session)
        sequence = try container.decodeIfPresent(Int.self, forKey: .sequence)
        timestampMilliseconds = try container.decode(Int64.self, forKey: .timestampMilliseconds)
        markers = try container.decode(SessionMarkers.self, forKey: .markers)
        rawData = try container.decode(Data.self, forKey: .rawData)
        opusFrames = try container.decode([Data].self, forKey: .opusFrames)
        boundaries = try container.decodeIfPresent(
            [RecordingBoundary].self,
            forKey: .boundaries
        ) ?? []
        classification = try container.decode(PageClassification.self, forKey: .classification)
        opaqueWrapperSiblings = try container.decodeIfPresent(
            [OpaqueWrapperSibling].self,
            forKey: .opaqueWrapperSiblings
        ) ?? []
        buttonEnvelopeCandidates = try container.decodeIfPresent(
            [PendantButtonEnvelopeCandidate].self,
            forKey: .buttonEnvelopeCandidates
        ) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(index, forKey: .index)
        try container.encodeIfPresent(session, forKey: .session)
        try container.encodeIfPresent(sequence, forKey: .sequence)
        try container.encode(timestampMilliseconds, forKey: .timestampMilliseconds)
        try container.encode(markers, forKey: .markers)
        try container.encode(rawData, forKey: .rawData)
        try container.encode(opusFrames, forKey: .opusFrames)
        try container.encode(boundaries, forKey: .boundaries)
        try container.encode(classification, forKey: .classification)
        try container.encode(opaqueWrapperSiblings, forKey: .opaqueWrapperSiblings)
        try container.encode(buttonEnvelopeCandidates, forKey: .buttonEnvelopeCandidates)
    }
}

public struct ProtocolError: Error, Sendable, Equatable {
    public enum Code: Sendable, Equatable {
        case audioPageUnparsed(index: Int)
    }

    public let code: Code
    public let classification: PageClassification
    public let rawPayload: Data

    public static func audioPageUnparsed(index: Int) -> Self {
        Self(
            code: .audioPageUnparsed(index: index),
            classification: .unsafeAudioParse,
            rawPayload: Data()
        )
    }

    static func audioPageUnparsed(index: Int, rawPayload: Data) -> Self {
        Self(
            code: .audioPageUnparsed(index: index),
            classification: .unsafeAudioParse,
            rawPayload: rawPayload
        )
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.code == rhs.code
            && lhs.classification == rhs.classification
            && lhs.rawPayload == rhs.rawPayload
    }
}

public enum PendantPayloadDecoder {
    public static func flashPages(
        from payload: Data,
        profile: FlashPageParsingProfile = .strict,
        limits: ProtocolLimits = .init()
    ) throws -> [FlashPage] {
        guard payload.count <= limits.maximumAssemblyBytes else {
            throw WireCodecError.assemblyTooLarge
        }

        let reader = WireReader(payload, limits: limits)
        var pages: [FlashPage] = []
        while let field = try reader.readField() {
            guard field.number == 2 else { continue }
            guard field.wireType == 2 else { throw PendantMessageParseError.invalidFieldWireType }
            if let page = try parseStorageBuffer(
                field.rawValue,
                profile: profile,
                limits: limits
            ) {
                pages.append(page)
            }
        }
        return pages
    }

    public static func persistedFlashPage(
        from rawPage: Data,
        index: Int,
        session: Int?,
        sequence: Int?,
        profile: FlashPageParsingProfile = .strict,
        limits: ProtocolLimits = .init()
    ) throws -> FlashPage {
        guard rawPage.count <= limits.maximumAssemblyBytes else {
            throw WireCodecError.assemblyTooLarge
        }
        return try parseFlashPage(
            rawPage,
            index: index,
            session: session,
            sequence: sequence,
            profile: profile,
            limits: limits
        )
    }

    public static func liveFrames(from payload: Data, limits: ProtocolLimits = .init()) throws -> [Data] {
        guard payload.count <= limits.maximumAssemblyBytes else {
            throw WireCodecError.assemblyTooLarge
        }

        if let storageFrames = try liveStorageFrames(from: payload, limits: limits) {
            return storageFrames
        }

        let flashLikePage = try parseFlashPage(
            payload,
            index: -1,
            session: nil,
            sequence: nil,
            profile: .strict,
            limits: limits
        )
        if !flashLikePage.opusFrames.isEmpty { return flashLikePage.opusFrames }

        var flashFrames: [Data] = []
        for page in try flashPages(from: payload, limits: limits) {
            guard flashFrames.count <= limits.maximumFramesPerPage,
                  page.opusFrames.count <= limits.maximumFramesPerPage - flashFrames.count else {
                throw OpusExtractionError.frameLimitExceeded
            }
            flashFrames.append(contentsOf: page.opusFrames)
        }
        if !flashFrames.isEmpty { return flashFrames }

        let reader = WireReader(payload, limits: limits)
        var frames: [Data] = []
        while let field = try reader.readField() {
            guard field.number == 4 else { continue }
            guard field.wireType == 2 else { throw PendantMessageParseError.invalidFieldWireType }
            frames.append(contentsOf: try OpusFrameExtractor.extractLiveField4Payload(
                field.rawValue,
                limits: limits,
                startingCount: frames.count
            ))
        }
        return frames
    }

    private static func liveStorageFrames(
        from payload: Data,
        limits: ProtocolLimits
    ) throws -> [Data]? {
        let reader = WireReader(payload, limits: limits)
        var matchedStoragePage = false
        var frames: [Data] = []

        while let field = try reader.readField() {
            guard field.number == 2, field.wireType == 2 else { continue }
            guard let pageData = try firstBytesField(number: 6, in: field.rawValue, limits: limits) else {
                continue
            }
            matchedStoragePage = true
            frames.append(contentsOf: try livePageFrames(
                from: pageData,
                limits: limits,
                startingCount: frames.count
            ))
        }
        return matchedStoragePage ? frames : nil
    }

    private static func livePageFrames(
        from pageData: Data,
        limits: ProtocolLimits,
        startingCount: Int
    ) throws -> [Data] {
        let reader = WireReader(pageData, limits: limits)
        var sawAudio = false
        var frames: [Data] = []

        while let field = try reader.readField() {
            guard field.number == 3 else { continue }
            guard field.wireType == 2 else { throw PendantMessageParseError.invalidFieldWireType }
            let wrapper = try liveWrapperFrames(
                from: field.rawValue,
                limits: limits,
                startingCount: startingCount + frames.count
            )
            sawAudio = sawAudio || wrapper.sawAudio
            frames.append(contentsOf: wrapper.frames)
        }

        if sawAudio, frames.isEmpty {
            throw PendantMessageParseError.audioContainedNoFrames
        }
        return frames
    }

    private static func liveWrapperFrames(
        from wrapperData: Data,
        limits: ProtocolLimits,
        startingCount: Int
    ) throws -> (sawAudio: Bool, frames: [Data]) {
        let reader = WireReader(wrapperData, limits: limits)
        var sawAudio = false
        var frames: [Data] = []

        while let field = try reader.readField() {
            guard field.number == 2 else { continue }
            guard field.wireType == 2 else { throw PendantMessageParseError.invalidFieldWireType }
            sawAudio = true
            frames.append(contentsOf: try OpusFrameExtractor.extract(
                from: field.rawValue,
                limits: limits,
                startingCount: startingCount + frames.count
            ))
        }
        return (sawAudio, frames)
    }

    public static func requestResponseID(
        from notification: Data,
        limits: ProtocolLimits = .init()
    ) throws -> UInt64? {
        guard notification.count <= limits.maximumAssemblyBytes else {
            throw WireCodecError.assemblyTooLarge
        }

        let wrapperReader = WireReader(notification, limits: limits)
        var messageIndex: UInt64?
        var sequence: UInt64?
        var fragmentCount: UInt64?
        var payload: Data?

        while let field = try wrapperReader.readField() {
            switch field.number {
            case 1:
                guard field.wireType == 0, messageIndex == nil else { return nil }
                messageIndex = try decodeRawVarint(field.rawValue, limits: limits)
            case 2:
                guard field.wireType == 0, sequence == nil else { return nil }
                sequence = try decodeRawVarint(field.rawValue, limits: limits)
            case 3:
                guard field.wireType == 0, fragmentCount == nil else { return nil }
                fragmentCount = try decodeRawVarint(field.rawValue, limits: limits)
            case 4:
                guard field.wireType == 2, payload == nil else { return nil }
                payload = field.rawValue
            default:
                return nil
            }
        }

        guard messageIndex == nil,
              sequence ?? 0 == 0,
              fragmentCount == 1,
              let payload else {
            return nil
        }

        let payloadReader = WireReader(payload, limits: limits)
        guard let responseField = try payloadReader.readField(),
              payloadReader.isAtEnd,
              responseField.number == 6,
              responseField.wireType == 2 else {
            return nil
        }

        let responseReader = WireReader(responseField.rawValue, limits: limits)
        guard let requestIDField = try responseReader.readField(),
              responseReader.isAtEnd,
              requestIDField.number == 1,
              requestIDField.wireType == 0 else {
            return nil
        }
        let requestID = try decodeRawVarint(requestIDField.rawValue, limits: limits)
        return requestID == 0 ? nil : requestID
    }

    public static func storageState(from notification: Data, limits: ProtocolLimits = .init()) throws -> StorageState? {
        let fragment = try BLEFragment.decode(notification, limits: limits)
        guard fragment.sequence == 0, fragment.fragmentCount == 1 else { return nil }
        guard let deviceStatus = try firstBytesField(number: 5, in: fragment.payload, limits: limits),
              let storageState = try firstBytesField(number: 5, in: deviceStatus, limits: limits) else {
            return nil
        }
        return try parseStorageState(storageState, limits: limits)
    }

    private static func parseStorageBuffer(
        _ data: Data,
        profile: FlashPageParsingProfile,
        limits: ProtocolLimits
    ) throws -> FlashPage? {
        let reader = WireReader(data, limits: limits)
        var session: UInt64?
        var sequence: UInt64?
        var index: UInt64?
        var pageData: Data?

        while let field = try reader.readField() {
            switch field.number {
            case 2:
                guard field.wireType == 0 else { throw PendantMessageParseError.invalidFieldWireType }
                guard session == nil else { throw PendantMessageParseError.duplicateField }
                session = try decodeRawVarint(field.rawValue, limits: limits)
            case 4:
                guard field.wireType == 0 else { throw PendantMessageParseError.invalidFieldWireType }
                guard sequence == nil else { throw PendantMessageParseError.duplicateField }
                sequence = try decodeRawVarint(field.rawValue, limits: limits)
            case 5:
                guard field.wireType == 0 else { throw PendantMessageParseError.invalidFieldWireType }
                guard index == nil else { throw PendantMessageParseError.duplicateField }
                index = try decodeRawVarint(field.rawValue, limits: limits)
            case 6:
                guard field.wireType == 2 else { throw PendantMessageParseError.invalidFieldWireType }
                guard pageData == nil else { throw PendantMessageParseError.duplicateField }
                pageData = field.rawValue
            default:
                continue
            }
        }

        guard let pageData else { return nil }
        guard !pageData.isEmpty, let rawIndex = index, let index = Int(exactly: rawIndex) else {
            throw PendantMessageParseError.missingOrInvalidPageIndex
        }
        let integerSession = try session.map(integerExactly)
        let integerSequence = try sequence.map(integerExactly)
        return try parseFlashPage(
            pageData,
            index: index,
            session: integerSession,
            sequence: integerSequence,
            profile: profile,
            limits: limits
        )
    }

    private static func parseFlashPage(
        _ data: Data,
        index: Int,
        session: Int?,
        sequence: Int?,
        profile: FlashPageParsingProfile,
        limits: ProtocolLimits
    ) throws -> FlashPage {
        do {
            let reader = WireReader(data, limits: limits)
            var timestamp: Int64 = 0
            var sawTimestamp = false
            var sawAudio = false
            var sawPossibleAudio = false
            var sawUnknownStructure = false
            var frames: [Data] = []
            var boundaries: [RecordingBoundary] = []
            var opaqueWrapperSiblings: [OpaqueWrapperSibling] = []
            var buttonEnvelopeCandidates: [PendantButtonEnvelopeCandidate] = []
            var wrapperOrdinal = 0

            while let field = try reader.readField() {
                switch field.number {
                case 1:
                    guard field.wireType == 0 else { throw PendantMessageParseError.invalidFieldWireType }
                    guard !sawTimestamp else { throw PendantMessageParseError.duplicateField }
                    let rawTimestamp = try decodeRawVarint(field.rawValue, limits: limits)
                    guard let exactTimestamp = Int64(exactly: rawTimestamp) else {
                        throw PendantMessageParseError.integerOutOfRange
                    }
                    timestamp = exactTimestamp
                    sawTimestamp = true
                case 3:
                    guard field.wireType == 2 else { throw PendantMessageParseError.invalidFieldWireType }
                    let currentWrapperOrdinal = wrapperOrdinal
                    wrapperOrdinal += 1
                    let wrapper = try parsePageWrapper(
                        field.rawValue,
                        wrapperOrdinal: currentWrapperOrdinal,
                        profile: profile,
                        limits: limits,
                        startingFrameCount: frames.count
                    )
                    sawAudio = sawAudio || wrapper.sawAudio
                    sawPossibleAudio = sawPossibleAudio || wrapper.sawPossibleAudio
                    sawUnknownStructure = sawUnknownStructure || wrapper.sawUnknownStructure
                    frames.append(contentsOf: wrapper.frames)
                    boundaries.append(contentsOf: wrapper.boundaries)
                    opaqueWrapperSiblings.append(contentsOf: wrapper.opaqueWrapperSiblings)
                    buttonEnvelopeCandidates.append(contentsOf: wrapper.buttonEnvelopeCandidates)
                case 2:
                    // Observed flash-page metadata immediately after the timestamp.
                    if field.wireType != 0 {
                        sawUnknownStructure = true
                    }
                case 7:
                    // Pinned fixed64 compatibility field; all other field-7 wire types fail closed.
                    if field.wireType != 1 {
                        sawUnknownStructure = true
                    }
                default:
                    sawUnknownStructure = true
                }
            }

            if case .nonDestructiveImport = profile,
               !sawTimestamp || sawUnknownStructure {
                throw PendantMessageParseError.unknownStructure
            }
            if case .nonDestructiveImport = profile,
               sawAudio, frames.isEmpty {
                throw ProtocolError.audioPageUnparsed(index: index, rawPayload: data)
            }
            if sawAudio || sawPossibleAudio,
               !sawTimestamp || frames.isEmpty || sawUnknownStructure {
                throw PendantMessageParseError.audioContainedNoFrames
            }
            return FlashPage(
                index: index,
                session: session,
                sequence: sequence,
                timestampMilliseconds: timestamp,
                markers: sessionMarkers(from: boundaries),
                rawData: data,
                opusFrames: frames,
                boundaries: boundaries,
                classification: sawAudio ? .audio : .diagnostic,
                opaqueWrapperSiblings: opaqueWrapperSiblings,
                buttonEnvelopeCandidates: buttonEnvelopeCandidates
            )
        } catch let failure as KnownAudioFieldParseFailure {
            switch profile {
            case .strict:
                if appearsAudioBearing(data) {
                    throw ProtocolError.audioPageUnparsed(index: index, rawPayload: data)
                }
                throw failure.underlyingError
            case .nonDestructiveImport:
                throw ProtocolError.audioPageUnparsed(index: index, rawPayload: data)
            }
        } catch {
            if case .strict = profile, appearsAudioBearing(data) {
                throw ProtocolError.audioPageUnparsed(index: index, rawPayload: data)
            }
            throw error
        }
    }

    private static func parsePageWrapper(
        _ data: Data,
        wrapperOrdinal: Int,
        profile: FlashPageParsingProfile,
        limits: ProtocolLimits,
        startingFrameCount: Int
    ) throws -> (
        sawAudio: Bool,
        sawPossibleAudio: Bool,
        sawUnknownStructure: Bool,
        frames: [Data],
        boundaries: [RecordingBoundary],
        opaqueWrapperSiblings: [OpaqueWrapperSibling],
        buttonEnvelopeCandidates: [PendantButtonEnvelopeCandidate]
    ) {
        let reader = WireReader(data, limits: limits)
        var sawAudio = false
        var sawPossibleAudio = false
        var sawUnknownStructure = false
        var frames: [Data] = []
        var boundaries: [RecordingBoundary] = []
        var opaqueWrapperSiblings: [OpaqueWrapperSibling] = []
        var buttonEnvelopeCandidates: [PendantButtonEnvelopeCandidate] = []

        while let field = try reader.readField() {
            switch field.number {
            case 1:
                // Observed per-wrapper offset metadata.
                guard field.wireType == 0 else { throw PendantMessageParseError.invalidFieldWireType }
            case 2:
                do {
                    guard field.wireType == 2 else {
                        throw PendantMessageParseError.invalidFieldWireType
                    }
                    sawAudio = true
                    let parsed = try parseOrderedAudioContents(
                        from: field.rawValue,
                        limits: limits,
                        startingCount: startingFrameCount + frames.count,
                        wrapperOrdinal: wrapperOrdinal
                    )
                    frames.append(contentsOf: parsed.frames)
                    boundaries.append(contentsOf: parsed.boundaries)
                } catch {
                    throw KnownAudioFieldParseFailure(underlyingError: error)
                }
            case 12:
                guard field.wireType == 2 else { throw PendantMessageParseError.invalidFieldWireType }
                boundaries.append(contentsOf: try parseSessionBoundaries(
                    field.rawValue,
                    frameOffset: startingFrameCount + frames.count,
                    wrapperOrdinal: wrapperOrdinal,
                    limits: limits
                ))
            case 3:
                guard field.wireType == 2 else { throw PendantMessageParseError.invalidFieldWireType }
                buttonEnvelopeCandidates.append(scanButtonEnvelope(
                    field.rawValue,
                    wrapperOrdinal: wrapperOrdinal,
                    frameOffset: startingFrameCount + frames.count,
                    limits: limits
                ))
                if let boundary = parsePhysicalRecordingBoundary(
                    field.rawValue,
                    frameOffset: startingFrameCount + frames.count,
                    wrapperOrdinal: wrapperOrdinal,
                    limits: limits
                ) {
                    boundaries.append(boundary)
                } else {
                    switch profile {
                    case .strict:
                        sawUnknownStructure = true
                    case .nonDestructiveImport:
                        opaqueWrapperSiblings.append(OpaqueWrapperSibling(
                            wrapperOrdinal: wrapperOrdinal,
                            fieldNumber: field.number,
                            wireType: field.wireType,
                            valueByteCount: field.rawValue.count
                        ))
                    }
                }
            default:
                switch profile {
                case .strict:
                    if field.number == 5 || field.number == 11 || field.number == 13 {
                        throw PendantMessageParseError.unknownStructure
                    }
                    sawUnknownStructure = true
                    if field.wireType == 2 {
                        let possibleFrames = try OpusFrameExtractor.extractLiveField4Payload(
                            field.rawValue,
                            limits: limits,
                            startingCount: startingFrameCount + frames.count
                        )
                        sawPossibleAudio = sawPossibleAudio || !possibleFrames.isEmpty
                    }
                case .nonDestructiveImport:
                    opaqueWrapperSiblings.append(OpaqueWrapperSibling(
                        wrapperOrdinal: wrapperOrdinal,
                        fieldNumber: field.number,
                        wireType: field.wireType,
                        valueByteCount: field.rawValue.count
                    ))
                }
            }
        }
        return (
            sawAudio,
            sawPossibleAudio,
            sawUnknownStructure,
            frames,
            boundaries,
            opaqueWrapperSiblings,
            buttonEnvelopeCandidates
        )
    }

    private static func scanButtonEnvelope(
        _ data: Data,
        wrapperOrdinal: Int,
        frameOffset: Int,
        limits: ProtocolLimits
    ) -> PendantButtonEnvelopeCandidate {
        let reader = WireReader(data, limits: limits)
        var scalars: [PendantButtonEnvelopeCandidate.Scalar] = []

        do {
            while let field = try reader.readField() {
                let unsignedValue: UInt64
                switch field.wireType {
                case 0:
                    unsignedValue = try decodeRawVarint(field.rawValue, limits: limits)
                case 1, 5:
                    unsignedValue = littleEndianUnsignedValue(field.rawValue)
                default:
                    continue
                }
                scalars.append(PendantButtonEnvelopeCandidate.Scalar(
                    fieldNumber: Int(field.number),
                    wireType: Int(field.wireType),
                    unsignedValue: unsignedValue
                ))
            }
        } catch {
            // The raw envelope remains available for diagnostics; malformed
            // evidence must never alter normal page or boundary parsing.
        }

        return PendantButtonEnvelopeCandidate(
            wrapperOrdinal: wrapperOrdinal,
            frameOffset: frameOffset,
            scalars: scalars,
            rawEnvelope: data
        )
    }

    private static func littleEndianUnsignedValue(_ data: Data) -> UInt64 {
        data.enumerated().reduce(into: UInt64(0)) { value, byte in
            value |= UInt64(byte.element) << UInt64(byte.offset * 8)
        }
    }

    /// Observed primary physical-button toggle envelope. Field 3 is a positive
    /// event sequence, not a closed status enum. Field 4 is a durable,
    /// monotonically increasing toggle ordinal: odd starts and even stops.
    /// Field 6 is the physical toggle's Unix epoch timestamp in milliseconds.
    /// Verified short presses remain separate button events.
    private static func parsePhysicalRecordingBoundary(
        _ data: Data,
        frameOffset: Int,
        wrapperOrdinal: Int,
        limits: ProtocolLimits
    ) -> RecordingBoundary? {
        guard let envelope = PendantButtonEventDecoder.verifiedLongPress(
            from: data,
            limits: limits
        ) else { return nil }
        return RecordingBoundary(
            kind: envelope.eventOrdinal.isMultiple(of: 2)
                ? .stopPhysicalRecording
                : .startPhysicalRecording,
            frameOffset: frameOffset,
            wrapperOrdinal: wrapperOrdinal,
            timestampMilliseconds: envelope.deviceTimestampMilliseconds
        )
    }

    private static func parseSessionBoundaries(
        _ data: Data,
        frameOffset: Int,
        wrapperOrdinal: Int,
        limits: ProtocolLimits
    ) throws -> [RecordingBoundary] {
        let reader = WireReader(data, limits: limits)
        var boundaries: [RecordingBoundary] = []
        while let field = try reader.readField() {
            guard field.number == 1 || field.number == 2 else {
                throw PendantMessageParseError.unknownStructure
            }
            guard field.wireType == 0 else {
                throw PendantMessageParseError.invalidFieldWireType
            }
            let value = try decodeRawVarint(field.rawValue, limits: limits) != 0
            guard value else { continue }
            boundaries.append(RecordingBoundary(
                kind: field.number == 1 ? .startSession : .stopSession,
                frameOffset: frameOffset,
                wrapperOrdinal: wrapperOrdinal
            ))
        }
        return boundaries
    }

    private static func parseOrderedAudioContents(
        from data: Data,
        limits: ProtocolLimits,
        startingCount: Int,
        wrapperOrdinal: Int,
        depth: Int = 0
    ) throws -> (frames: [Data], boundaries: [RecordingBoundary]) {
        guard depth < 64 else { throw OpusExtractionError.nestingTooDeep }
        let reader = WireReader(data, limits: limits)
        var frames: [Data] = []
        var boundaries: [RecordingBoundary] = []
        while let field = try reader.readField() {
            switch field.wireType {
            case 2:
                if OpusFrameExtractor.isFrame(field.rawValue) {
                    guard startingCount + frames.count < limits.maximumFramesPerPage else {
                        throw OpusExtractionError.frameLimitExceeded
                    }
                    frames.append(field.rawValue)
                } else if looksLikeNestedAudioContainer(field.rawValue) {
                    let nested = try parseOrderedAudioContents(
                        from: field.rawValue,
                        limits: limits,
                        startingCount: startingCount + frames.count,
                        wrapperOrdinal: wrapperOrdinal,
                        depth: depth + 1
                    )
                    frames.append(contentsOf: nested.frames)
                    boundaries.append(contentsOf: nested.boundaries)
                }
            case 0 where field.number == 1:
                continue
            case 0 where field.number == 8 || field.number == 9:
                let value = try decodeRawVarint(field.rawValue, limits: limits) != 0
                guard value else { continue }
                boundaries.append(RecordingBoundary(
                    kind: field.number == 8 ? .startRecording : .stopRecording,
                    frameOffset: startingCount + frames.count,
                    wrapperOrdinal: wrapperOrdinal
                ))
            default:
                throw OpusExtractionError.unknownStructure
            }
        }
        return (frames, boundaries)
    }

    private static func looksLikeNestedAudioContainer(_ data: Data) -> Bool {
        guard let first = data.first else { return false }
        let wireType = first & 0x07
        let fieldNumber = first >> 3
        return (wireType == 2 && fieldNumber != 0)
            || (wireType == 0 && (fieldNumber == 1 || fieldNumber == 8 || fieldNumber == 9))
    }

    private static func sessionMarkers(
        from boundaries: [RecordingBoundary]
    ) -> SessionMarkers {
        var markers = SessionMarkers()
        for boundary in boundaries {
            switch boundary.kind {
            case .startSession:
                markers.didStartSession = true
            case .stopSession:
                markers.didStopSession = true
            case .startRecording:
                markers.didStartRecording = true
            case .stopRecording:
                markers.didStopRecording = true
            case .startPhysicalRecording, .stopPhysicalRecording:
                break
            }
        }
        return markers
    }

    private static func parseStorageState(_ data: Data, limits: ProtocolLimits) throws -> StorageState? {
        let reader = WireReader(data, limits: limits)
        var values: [UInt64: UInt64] = [:]
        while let field = try reader.readField() {
            guard (1 ... 5).contains(field.number) else { continue }
            guard field.wireType == 0 else { throw PendantMessageParseError.invalidFieldWireType }
            guard values[field.number] == nil else { throw PendantMessageParseError.duplicateField }
            values[field.number] = try decodeRawVarint(field.rawValue, limits: limits)
        }
        guard values.count == 5 else { return nil }
        return try StorageState(
            oldestFlashPage: integerExactly(values[1]!),
            newestFlashPage: integerExactly(values[2]!),
            currentStorageSession: integerExactly(values[3]!),
            freeCapturePages: integerExactly(values[4]!),
            totalCapturePages: integerExactly(values[5]!)
        )
    }

    private static func firstBytesField(
        number: UInt64,
        in data: Data,
        limits: ProtocolLimits
    ) throws -> Data? {
        let reader = WireReader(data, limits: limits)
        var result: Data?
        while let field = try reader.readField() {
            guard field.number == number else { continue }
            guard field.wireType == 2 else { throw PendantMessageParseError.invalidFieldWireType }
            guard result == nil else { throw PendantMessageParseError.duplicateField }
            result = field.rawValue
        }
        return result
    }

    private static func appearsAudioBearing(_ data: Data) -> Bool {
        data.contains(0x1A) || data.contains(0x12)
    }

    private static func integerExactly(_ value: UInt64) throws -> Int {
        guard let result = Int(exactly: value) else { throw PendantMessageParseError.integerOutOfRange }
        return result
    }
}

private struct KnownAudioFieldParseFailure: Error {
    let underlyingError: any Error
}

private enum PendantMessageParseError: Error, Equatable, Sendable {
    case invalidFieldWireType
    case duplicateField
    case integerOutOfRange
    case missingOrInvalidPageIndex
    case audioContainedNoFrames
    case unknownStructure
}

private func decodeRawVarint(_ data: Data, limits: ProtocolLimits) throws -> UInt64 {
    let reader = WireReader(data, limits: limits)
    let value = try reader.readVarint()
    guard reader.isAtEnd else { throw WireCodecError.integerOverflow }
    return value
}
