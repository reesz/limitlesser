import Foundation
import PendantProtocol

/// A share-safe projection of verified button-envelope diagnostics.
///
/// This report intentionally contains no page payloads, audio packets, or
/// capture-bundle paths. It only exposes bounded envelope evidence that has
/// already passed bundle verification.
public struct VerifiedButtonEvidenceReport: Codable, Equatable, Sendable {
    public struct Candidate: Codable, Equatable, Sendable {
        public let pageIndex: Int
        public let storageSession: Int?
        public let pageDigest: SHA256Digest
        public let envelopeDigest: SHA256Digest
        public let wrapperOrdinal: Int
        public let frameOffset: Int
        public let scalars: [PendantButtonEnvelopeCandidate.Scalar]
        public let envelopeHex: String
        public let isEnvelopeHexTruncated: Bool

        init(_ candidate: VerifiedButtonEnvelopeCandidate) {
            pageIndex = candidate.pageIndex
            storageSession = candidate.storageSession
            pageDigest = candidate.pageDigest
            envelopeDigest = candidate.envelopeDigest
            wrapperOrdinal = candidate.wrapperOrdinal
            frameOffset = candidate.frameOffset
            scalars = candidate.scalars
            envelopeHex = candidate.envelopeHex
            isEnvelopeHexTruncated = candidate.isEnvelopeHexTruncated
        }
    }

    public let captureID: UUID
    public let completionState: CaptureCompletionState
    public let candidates: [Candidate]

    public init(capture: VerifiedFlashCapture) {
        captureID = capture.manifest.captureID
        completionState = capture.manifest.completionState
        candidates = capture.pages.flatMap(\.buttonEnvelopeCandidates).map(Candidate.init)
    }
}
