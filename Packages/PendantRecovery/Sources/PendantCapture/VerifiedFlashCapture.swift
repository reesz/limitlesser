import Foundation
import PendantProtocol

/// Authenticated diagnostic evidence for a stored button envelope. It does
/// not classify the envelope or infer a button gesture.
public struct VerifiedButtonEnvelopeCandidate: Sendable, Equatable {
    /// Hex output is capped at 512 bytes (1,024 hexadecimal characters).
    public static let maximumEnvelopeHexByteCount = 512

    public let pageKey: PageKey
    public let pageIndex: Int
    public let storageSession: Int?
    public let pageDigest: SHA256Digest
    public let envelopeDigest: SHA256Digest
    public let wrapperOrdinal: Int
    public let frameOffset: Int
    public let scalars: [PendantButtonEnvelopeCandidate.Scalar]
    public let envelopeHex: String
    public let isEnvelopeHexTruncated: Bool

    init(
        pageKey: PageKey,
        pageDigest: SHA256Digest,
        candidate: PendantButtonEnvelopeCandidate
    ) {
        let hexBytes = candidate.rawEnvelope.prefix(Self.maximumEnvelopeHexByteCount)
        self.pageKey = pageKey
        self.pageIndex = pageKey.index
        self.storageSession = pageKey.session
        self.pageDigest = pageDigest
        self.envelopeDigest = Digest.sha256(candidate.rawEnvelope)
        self.wrapperOrdinal = candidate.wrapperOrdinal
        self.frameOffset = candidate.frameOffset
        self.scalars = candidate.scalars
        self.envelopeHex = Data(hexBytes).hexString
        self.isEnvelopeHexTruncated = candidate.rawEnvelope.count > hexBytes.count
    }
}

public struct VerifiedFlashPage: Sendable, Equatable {
    public let key: PageKey
    public let timestampMilliseconds: Int64
    public let boundaries: [RecordingBoundary]
    public let opusPackets: [Data]
    public let rawPageDigest: SHA256Digest
    public let opaqueWrapperSiblings: [OpaqueWrapperSibling]
    public let buttonEnvelopeCandidates: [VerifiedButtonEnvelopeCandidate]
    public let buttonEvents: [VerifiedPendantButtonEvent]

    public init(
        key: PageKey,
        timestampMilliseconds: Int64,
        boundaries: [RecordingBoundary],
        opusPackets: [Data],
        rawPageDigest: SHA256Digest,
        opaqueWrapperSiblings: [OpaqueWrapperSibling] = [],
        buttonEnvelopeCandidates: [VerifiedButtonEnvelopeCandidate] = [],
        buttonEvents: [VerifiedPendantButtonEvent] = []
    ) {
        self.key = key
        self.timestampMilliseconds = timestampMilliseconds
        self.boundaries = boundaries
        self.opusPackets = opusPackets
        self.rawPageDigest = rawPageDigest
        self.opaqueWrapperSiblings = opaqueWrapperSiblings
        self.buttonEnvelopeCandidates = buttonEnvelopeCandidates
        self.buttonEvents = buttonEvents
    }
}

private extension Data {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

public struct VerifiedFlashCapture: Sendable {
    public let manifest: CaptureManifest
    public let pages: [VerifiedFlashPage]
    public let storageStatusEvidence: [StorageState]

    public var buttonEvents: [VerifiedPendantButtonEvent] {
        VerifiedPendantButtonEvent.coalescing(pages.flatMap(\.buttonEvents))
    }

    init(
        manifest: CaptureManifest,
        pages: [VerifiedFlashPage],
        storageStatusEvidence: [StorageState] = []
    ) {
        self.manifest = manifest
        self.pages = pages
        self.storageStatusEvidence = storageStatusEvidence
    }

    public var opaqueDiagnostics: OpaqueDiagnosticsSummary {
        var counts: [OpaqueDiagnosticSignature: Int] = [:]
        var pageCount = 0
        var recordCount = 0
        for page in pages where !page.opaqueWrapperSiblings.isEmpty {
            pageCount += 1
            recordCount += page.opaqueWrapperSiblings.count
            for sibling in page.opaqueWrapperSiblings {
                let signature = OpaqueDiagnosticSignature(
                    fieldNumber: sibling.fieldNumber,
                    wireType: sibling.wireType
                )
                counts[signature, default: 0] += 1
            }
        }
        var signatures: [OpaqueDiagnosticSignatureCount] = []
        signatures.reserveCapacity(counts.count)
        for (signature, occurrenceCount) in counts {
            signatures.append(OpaqueDiagnosticSignatureCount(
                fieldNumber: signature.fieldNumber,
                wireType: signature.wireType,
                occurrenceCount: occurrenceCount
            ))
        }
        signatures.sort { lhs, rhs in
            lhs.fieldNumber == rhs.fieldNumber
                ? lhs.wireType < rhs.wireType
                : lhs.fieldNumber < rhs.fieldNumber
        }
        return OpaqueDiagnosticsSummary(
            pageCount: pageCount,
            recordCount: recordCount,
            signatures: signatures
        )
    }
}
