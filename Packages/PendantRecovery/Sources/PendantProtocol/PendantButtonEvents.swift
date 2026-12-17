import Foundation

public struct DecodedPendantButtonEvent: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case shortPress
        case longPress
        case doublePress
    }

    public let kind: Kind
    public let pageIndex: UInt32
    public let wrapperOrdinal: Int
    public let frameOffset: Int
    public let eventOrdinal: UInt64?
    public let deviceTimestampMilliseconds: Int64?
    public let rawEnvelope: Data

    public init(
        kind: Kind,
        pageIndex: UInt32,
        wrapperOrdinal: Int,
        frameOffset: Int,
        eventOrdinal: UInt64?,
        deviceTimestampMilliseconds: Int64?,
        rawEnvelope: Data,
    ) {
        self.kind = kind
        self.pageIndex = pageIndex
        self.wrapperOrdinal = wrapperOrdinal
        self.frameOffset = frameOffset
        self.eventOrdinal = eventOrdinal
        self.deviceTimestampMilliseconds = deviceTimestampMilliseconds
        self.rawEnvelope = rawEnvelope
    }
}

struct VerifiedLongPressEnvelope: Sendable, Equatable {
    let eventOrdinal: UInt64
    let deviceTimestampMilliseconds: Int64
}

public enum PendantButtonEventDecoder {
    private struct Identity: Hashable {
        let eventOrdinal: UInt64
        let deviceTimestampMilliseconds: Int64
    }

    private struct VerifiedEnvelope {
        let kind: DecodedPendantButtonEvent.Kind
        let identity: Identity
    }

    public static func decode(
        candidates: [PendantButtonEnvelopeCandidate],
        pageIndex: Int,
        limits: ProtocolLimits = .init(),
    ) -> [DecodedPendantButtonEvent] {
        guard let exactPageIndex = UInt32(exactly: pageIndex) else { return [] }

        let parsed = candidates.map { candidate in
            (candidate, verifiedEnvelope(from: candidate.rawEnvelope, limits: limits))
        }
        let longIdentities = Set(parsed.compactMap { _, envelope -> Identity? in
            guard envelope?.kind == .longPress else { return nil }
            return envelope?.identity
        })

        return parsed.compactMap { candidate, envelope in
            guard let envelope,
                  envelope.kind == .shortPress,
                  !longIdentities.contains(envelope.identity)
            else {
                return nil
            }
            return DecodedPendantButtonEvent(
                kind: .shortPress,
                pageIndex: exactPageIndex,
                wrapperOrdinal: candidate.wrapperOrdinal,
                frameOffset: candidate.frameOffset,
                eventOrdinal: envelope.identity.eventOrdinal,
                deviceTimestampMilliseconds: envelope.identity.deviceTimestampMilliseconds,
                rawEnvelope: candidate.rawEnvelope,
            )
        }
    }

    static func verifiedLongPress(
        from data: Data,
        limits: ProtocolLimits,
    ) -> VerifiedLongPressEnvelope? {
        guard let envelope = verifiedEnvelope(from: data, limits: limits),
              envelope.kind == .longPress
        else {
            return nil
        }
        return VerifiedLongPressEnvelope(
            eventOrdinal: envelope.identity.eventOrdinal,
            deviceTimestampMilliseconds: envelope.identity.deviceTimestampMilliseconds,
        )
    }

    private static func verifiedEnvelope(
        from data: Data,
        limits: ProtocolLimits,
    ) -> VerifiedEnvelope? {
        do {
            let reader = WireReader(data, limits: limits)
            var values: [UInt64: UInt64] = [:]
            while let field = try reader.readField() {
                guard field.wireType == 0,
                      values[field.number] == nil
                else {
                    return nil
                }
                values[field.number] = try decodeVarint(field.rawValue, limits: limits)
            }

            guard values[2] == 1,
                  let eventSequence = values[3], eventSequence > 0,
                  let eventOrdinal = values[4], eventOrdinal > 0,
                  let rawTimestamp = values[6],
                  let timestamp = Int64(exactly: rawTimestamp), timestamp >= 0
            else {
                return nil
            }

            let kind: DecodedPendantButtonEvent.Kind
            switch values[1] {
            case 1 where Set(values.keys) == Set([1, 2, 3, 4, 6, 7])
                && values[7] == 900:
                kind = .shortPress
            case 2 where Set(values.keys) == Set([1, 2, 3, 4, 6, 8])
                && values[8] == 800:
                kind = .longPress
            default:
                return nil
            }

            return VerifiedEnvelope(
                kind: kind,
                identity: Identity(
                    eventOrdinal: eventOrdinal,
                    deviceTimestampMilliseconds: timestamp,
                ),
            )
        } catch {
            return nil
        }
    }

    private static func decodeVarint(
        _ data: Data,
        limits: ProtocolLimits,
    ) throws -> UInt64 {
        let reader = WireReader(data, limits: limits)
        let value = try reader.readVarint()
        guard reader.isAtEnd else { throw WireCodecError.integerOverflow }
        return value
    }
}
