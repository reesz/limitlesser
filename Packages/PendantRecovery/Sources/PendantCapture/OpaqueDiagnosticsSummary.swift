public struct OpaqueDiagnosticSignature: Equatable, Hashable, Sendable {
    public let fieldNumber: UInt64
    public let wireType: UInt64

    public init(fieldNumber: UInt64, wireType: UInt64) {
        self.fieldNumber = fieldNumber
        self.wireType = wireType
    }
}

public struct OpaqueDiagnosticSignatureCount: Equatable, Sendable {
    public let fieldNumber: UInt64
    public let wireType: UInt64
    public let occurrenceCount: Int

    public init(fieldNumber: UInt64, wireType: UInt64, occurrenceCount: Int) {
        self.fieldNumber = fieldNumber
        self.wireType = wireType
        self.occurrenceCount = occurrenceCount
    }
}

public struct OpaqueDiagnosticsSummary: Equatable, Sendable {
    public let pageCount: Int
    public let recordCount: Int
    public let signatures: [OpaqueDiagnosticSignatureCount]

    public init(
        pageCount: Int,
        recordCount: Int,
        signatures: [OpaqueDiagnosticSignatureCount]
    ) {
        self.pageCount = pageCount
        self.recordCount = recordCount
        self.signatures = signatures
    }

    public static let empty = Self(pageCount: 0, recordCount: 0, signatures: [])
}
