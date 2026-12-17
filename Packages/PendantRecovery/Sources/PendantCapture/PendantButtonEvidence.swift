import Foundation

public enum PendantButtonCaptureIdentity: Hashable, Sendable {
    case bindingID(UUID)
    case peripheralUUID(UUID)

    public init(bindingID: UUID?, peripheralIdentifier: UUID) {
        self = bindingID.map(Self.bindingID) ?? .peripheralUUID(peripheralIdentifier)
    }
}

public enum VerifiedPendantButtonKind: UInt8, Codable, Hashable, Sendable {
    case shortPress = 1
}

public struct PendantButtonEvidenceLocation: Codable, Equatable, Hashable, Sendable {
    public let pageKey: PageKey
    public let pageDigest: SHA256Digest
    public let wrapperOrdinal: Int
    public let frameOffset: Int

    public init(
        pageKey: PageKey,
        pageDigest: SHA256Digest,
        wrapperOrdinal: Int,
        frameOffset: Int,
    ) {
        self.pageKey = pageKey
        self.pageDigest = pageDigest
        self.wrapperOrdinal = wrapperOrdinal
        self.frameOffset = frameOffset
    }
}

public enum PendantButtonEvidenceError: Error, Equatable, Sendable {
    case invalidStorageSession(Int)
    case missingEvidenceLocation
}

public struct VerifiedPendantButtonEvent: Codable, Equatable, Sendable {
    private static let markerKeyDomain = Data("limitlesser.pendant.highlight.v1\0".utf8)

    public let markerKey: String
    public let storageSession: Int
    public let kind: VerifiedPendantButtonKind
    public let eventOrdinal: UInt64
    public let deviceTimestampMilliseconds: Int64
    public let envelopeDigest: SHA256Digest
    public let evidenceLocations: [PendantButtonEvidenceLocation]

    let markerKeyCanonicalBytes: Data

    public init(
        captureIdentity: PendantButtonCaptureIdentity,
        storageSession: Int,
        kind: VerifiedPendantButtonKind,
        eventOrdinal: UInt64,
        deviceTimestampMilliseconds: Int64,
        envelopeDigest: SHA256Digest,
        evidenceLocations: [PendantButtonEvidenceLocation],
    ) throws {
        guard storageSession >= 0 else {
            throw PendantButtonEvidenceError.invalidStorageSession(storageSession)
        }
        guard !evidenceLocations.isEmpty else {
            throw PendantButtonEvidenceError.missingEvidenceLocation
        }
        self.storageSession = storageSession
        self.kind = kind
        self.eventOrdinal = eventOrdinal
        self.deviceTimestampMilliseconds = deviceTimestampMilliseconds
        self.envelopeDigest = envelopeDigest
        self.evidenceLocations = evidenceLocations
        markerKeyCanonicalBytes = Self.canonicalBytes(
            captureIdentity: captureIdentity,
            storageSession: storageSession,
            kind: kind,
            eventOrdinal: eventOrdinal,
            deviceTimestampMilliseconds: deviceTimestampMilliseconds,
            envelopeDigest: envelopeDigest,
        )
        markerKey = "ph-" + Digest.sha256(markerKeyCanonicalBytes).hexString
    }

    private enum CodingKeys: String, CodingKey {
        case markerKey
        case storageSession
        case kind
        case eventOrdinal
        case deviceTimestampMilliseconds
        case envelopeDigest
        case evidenceLocations
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        markerKey = try container.decode(String.self, forKey: .markerKey)
        storageSession = try container.decode(Int.self, forKey: .storageSession)
        kind = try container.decode(VerifiedPendantButtonKind.self, forKey: .kind)
        eventOrdinal = try container.decode(UInt64.self, forKey: .eventOrdinal)
        deviceTimestampMilliseconds = try container.decode(Int64.self, forKey: .deviceTimestampMilliseconds)
        envelopeDigest = try container.decode(SHA256Digest.self, forKey: .envelopeDigest)
        evidenceLocations = try container.decode([PendantButtonEvidenceLocation].self, forKey: .evidenceLocations)
        guard !evidenceLocations.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .evidenceLocations,
                in: container,
                debugDescription: "button evidence must retain at least one location"
            )
        }
        // Canonical bytes are import-time evidence and are intentionally not
        // repeated in artifact JSON. The stable marker key remains available.
        markerKeyCanonicalBytes = Data()
    }

    public static func coalescing(_ observations: [Self]) -> [Self] {
        struct Identity: Hashable {
            let markerKey: String
            let storageSession: Int
            let kind: VerifiedPendantButtonKind
            let eventOrdinal: UInt64
            let timestamp: Int64
            let envelopeDigest: SHA256Digest
        }

        var orderedIdentities: [Identity] = []
        var grouped: [Identity: Self] = [:]
        for observation in observations.sorted(by: canonicalObservationOrder) {
            let identity = Identity(
                markerKey: observation.markerKey,
                storageSession: observation.storageSession,
                kind: observation.kind,
                eventOrdinal: observation.eventOrdinal,
                timestamp: observation.deviceTimestampMilliseconds,
                envelopeDigest: observation.envelopeDigest,
            )
            if let existing = grouped[identity] {
                grouped[identity] = Self(
                    copying: existing,
                    evidenceLocations: existing.evidenceLocations + observation.evidenceLocations,
                )
            } else {
                orderedIdentities.append(identity)
                grouped[identity] = observation
            }
        }
        return orderedIdentities.compactMap { grouped[$0] }
    }

    private init(copying event: Self, evidenceLocations: [PendantButtonEvidenceLocation]) {
        markerKey = event.markerKey
        storageSession = event.storageSession
        kind = event.kind
        eventOrdinal = event.eventOrdinal
        deviceTimestampMilliseconds = event.deviceTimestampMilliseconds
        envelopeDigest = event.envelopeDigest
        self.evidenceLocations = evidenceLocations
        markerKeyCanonicalBytes = event.markerKeyCanonicalBytes
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.markerKey == rhs.markerKey
            && lhs.storageSession == rhs.storageSession
            && lhs.kind == rhs.kind
            && lhs.eventOrdinal == rhs.eventOrdinal
            && lhs.deviceTimestampMilliseconds == rhs.deviceTimestampMilliseconds
            && lhs.envelopeDigest == rhs.envelopeDigest
            && lhs.evidenceLocations == rhs.evidenceLocations
    }

    private static func canonicalObservationOrder(_ lhs: Self, _ rhs: Self) -> Bool {
        let left = lhs.evidenceLocations[0]
        let right = rhs.evidenceLocations[0]
        let leftSession = left.pageKey.session ?? Int.min
        let rightSession = right.pageKey.session ?? Int.min
        if leftSession != rightSession {
            return leftSession < rightSession
        }
        if left.pageKey.index != right.pageKey.index {
            return left.pageKey.index < right.pageKey.index
        }
        if left.frameOffset != right.frameOffset {
            return left.frameOffset < right.frameOffset
        }
        if left.wrapperOrdinal != right.wrapperOrdinal {
            return left.wrapperOrdinal < right.wrapperOrdinal
        }
        return lhs.markerKey < rhs.markerKey
    }

    private static func canonicalBytes(
        captureIdentity: PendantButtonCaptureIdentity,
        storageSession: Int,
        kind: VerifiedPendantButtonKind,
        eventOrdinal: UInt64,
        deviceTimestampMilliseconds: Int64,
        envelopeDigest: SHA256Digest,
    ) -> Data {
        var bytes = markerKeyDomain
        switch captureIdentity {
        case let .bindingID(identifier):
            bytes.append(1)
            bytes.append(uuidBytes(identifier))
        case let .peripheralUUID(identifier):
            bytes.append(2)
            bytes.append(uuidBytes(identifier))
        }
        bytes.appendBigEndian(UInt64(storageSession))
        bytes.append(kind.rawValue)
        bytes.appendBigEndian(eventOrdinal)
        bytes.appendBigEndian(UInt64(bitPattern: deviceTimestampMilliseconds))
        bytes.append(envelopeDigest.bytes)
        return bytes
    }

    private static func uuidBytes(_ identifier: UUID) -> Data {
        var value = identifier.uuid
        return withUnsafeBytes(of: &value) { Data($0) }
    }
}

public struct VerifiedPendantHighlight: Codable, Equatable, Sendable {
    public enum Projection: String, Codable, Equatable, Sendable {
        case exactAudioPosition
        case compressedSilenceSeam
        case leadingSeam
        case trailingSeam
    }

    public let markerKey: String
    public let timeMilliseconds: Int64
    public let projection: Projection
    public let evidence: VerifiedPendantButtonEvent

    public init(
        markerKey: String,
        timeMilliseconds: Int64,
        projection: Projection,
        evidence: VerifiedPendantButtonEvent,
    ) {
        self.markerKey = markerKey
        self.timeMilliseconds = timeMilliseconds
        self.projection = projection
        self.evidence = evidence
    }
}

private extension Data {
    mutating func appendBigEndian(_ value: some FixedWidthInteger) {
        var bigEndian = value.bigEndian
        Swift.withUnsafeBytes(of: &bigEndian) { append(contentsOf: $0) }
    }
}
