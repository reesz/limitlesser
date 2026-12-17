import Foundation

/// Parse evidence for a wrapper field-3 button envelope. This does not
/// classify the envelope or infer a button gesture.
public struct PendantButtonEnvelopeCandidate: Sendable, Equatable, Codable {
    public struct Scalar: Sendable, Equatable, Codable {
        public let fieldNumber: Int
        public let wireType: Int
        public let unsignedValue: UInt64

        public init(fieldNumber: Int, wireType: Int, unsignedValue: UInt64) {
            self.fieldNumber = fieldNumber
            self.wireType = wireType
            self.unsignedValue = unsignedValue
        }
    }

    public let wrapperOrdinal: Int
    public let frameOffset: Int
    public let scalars: [Scalar]
    public let rawEnvelope: Data

    public init(
        wrapperOrdinal: Int,
        frameOffset: Int,
        scalars: [Scalar],
        rawEnvelope: Data
    ) {
        self.wrapperOrdinal = wrapperOrdinal
        self.frameOffset = frameOffset
        self.scalars = scalars
        self.rawEnvelope = rawEnvelope
    }
}
