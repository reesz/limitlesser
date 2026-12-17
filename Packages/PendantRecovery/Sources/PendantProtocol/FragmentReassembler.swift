import Foundation

public enum FragmentDecodeError: Error, Equatable, Sendable {
    case missingRequiredField
    case duplicateRequiredField
    case invalidFieldWireType
    case integerOutOfRange
    case invalidSequence
    case invalidFragmentCount
}

public enum FragmentReassemblyError: Error, Equatable, Sendable {
    case invalidSequence
    case invalidFragmentCount
    case inconsistentFragmentCount
    case conflictingDuplicate
    case assemblyTooLarge
    case tooManyAssemblies
    case tooManyPendingFragments
}

public enum CompletedSingleFragmentConflictPolicy: Equatable, Sendable {
    case reject
    case acceptAsNewMessage
}

public struct BLEFragment: Sendable, Equatable {
    public let messageIndex: UInt64
    public let sequence: Int
    public let fragmentCount: Int
    public let payload: Data

    public init(messageIndex: UInt64, sequence: Int, fragmentCount: Int, payload: Data) {
        self.messageIndex = messageIndex
        self.sequence = sequence
        self.fragmentCount = fragmentCount
        self.payload = payload
    }

    public static func decode(_ data: Data, limits: ProtocolLimits = .init()) throws -> Self {
        guard data.count <= limits.maximumAssemblyBytes else {
            throw WireCodecError.assemblyTooLarge
        }
        let reader = WireReader(data, limits: limits)
        var messageIndex: UInt64?
        var sequence: UInt64?
        var fragmentCount: UInt64?
        var payload: Data?

        while let field = try reader.readField() {
            switch field.number {
            case 1:
                guard field.wireType == 0 else { throw FragmentDecodeError.invalidFieldWireType }
                guard messageIndex == nil else { throw FragmentDecodeError.duplicateRequiredField }
                messageIndex = try decodeEnvelopeVarint(field.rawValue, limits: limits)
            case 2:
                guard field.wireType == 0 else { throw FragmentDecodeError.invalidFieldWireType }
                guard sequence == nil else { throw FragmentDecodeError.duplicateRequiredField }
                sequence = try decodeEnvelopeVarint(field.rawValue, limits: limits)
            case 3:
                guard field.wireType == 0 else { throw FragmentDecodeError.invalidFieldWireType }
                guard fragmentCount == nil else { throw FragmentDecodeError.duplicateRequiredField }
                fragmentCount = try decodeEnvelopeVarint(field.rawValue, limits: limits)
            case 4:
                guard field.wireType == 2 else { throw FragmentDecodeError.invalidFieldWireType }
                guard payload == nil else { throw FragmentDecodeError.duplicateRequiredField }
                payload = field.rawValue
            default:
                continue
            }
        }

        guard let messageIndex, let fragmentCount, let payload else {
            throw FragmentDecodeError.missingRequiredField
        }
        guard let integerSequence = Int(exactly: sequence ?? 0),
              let integerFragmentCount = Int(exactly: fragmentCount) else {
            throw FragmentDecodeError.integerOutOfRange
        }
        guard integerFragmentCount > 0, integerFragmentCount <= limits.maximumFragments else {
            throw FragmentDecodeError.invalidFragmentCount
        }
        guard integerSequence >= 0, integerSequence < integerFragmentCount else {
            throw FragmentDecodeError.invalidSequence
        }
        guard payload.count <= limits.maximumAssemblyBytes else {
            throw WireCodecError.assemblyTooLarge
        }

        return Self(
            messageIndex: messageIndex,
            sequence: integerSequence,
            fragmentCount: integerFragmentCount,
            payload: payload
        )
    }
}

public enum ReassemblyResult: Sendable, Equatable {
    case waiting(received: Int, expected: Int)
    case duplicate
    case complete(messageIndex: UInt64, payload: Data)
}

public struct FragmentReassembler: Sendable {
    private struct Assembly: Sendable {
        let fragmentCount: Int
        var fragments: [Int: Data]
        var byteCount: Int
    }

    private struct CompletedAssembly: Sendable {
        let messageIndex: UInt64
        let fragmentCount: Int
        let fragments: [Int: Data]
    }

    private let limits: ProtocolLimits
    private let completedSingleFragmentConflictPolicy: CompletedSingleFragmentConflictPolicy
    private var assemblies: [UInt64: Assembly] = [:]
    private var totalBufferedBytes = 0
    private var totalBufferedFragments = 0
    private var completedAssemblies: [UInt64: CompletedAssembly] = [:]
    private var completedOrder: [UInt64] = []
    private var totalCompletedBytes = 0
    private var totalCompletedFragments = 0

    public init(
        limits: ProtocolLimits = .init(),
        completedSingleFragmentConflictPolicy: CompletedSingleFragmentConflictPolicy = .reject
    ) {
        self.limits = limits
        self.completedSingleFragmentConflictPolicy = completedSingleFragmentConflictPolicy
    }

    public mutating func ingest(_ fragment: BLEFragment) throws -> ReassemblyResult {
        try validate(fragment)

        if let completed = completedAssemblies[fragment.messageIndex] {
            guard completed.fragmentCount == fragment.fragmentCount else {
                throw FragmentReassemblyError.inconsistentFragmentCount
            }
            if completed.fragments[fragment.sequence] == fragment.payload {
                return .duplicate
            }
            guard completed.fragmentCount == 1,
                  completedSingleFragmentConflictPolicy == .acceptAsNewMessage else {
                throw FragmentReassemblyError.conflictingDuplicate
            }
            forgetCompleted(messageIndex: fragment.messageIndex)
        }

        let existingAssembly = assemblies[fragment.messageIndex]
        if existingAssembly == nil, assemblies.count >= limits.maximumFragments {
            throw FragmentReassemblyError.tooManyAssemblies
        }

        var assembly = existingAssembly
            ?? Assembly(fragmentCount: fragment.fragmentCount, fragments: [:], byteCount: 0)

        guard assembly.fragmentCount == fragment.fragmentCount else {
            throw FragmentReassemblyError.inconsistentFragmentCount
        }

        if let existing = assembly.fragments[fragment.sequence] {
            guard existing == fragment.payload else {
                throw FragmentReassemblyError.conflictingDuplicate
            }
            return .duplicate
        }

        guard totalBufferedFragments < limits.maximumFragments else {
            throw FragmentReassemblyError.tooManyPendingFragments
        }

        guard assembly.byteCount <= limits.maximumAssemblyBytes,
              fragment.payload.count <= limits.maximumAssemblyBytes - assembly.byteCount,
              totalBufferedBytes <= limits.maximumAssemblyBytes,
              fragment.payload.count <= limits.maximumAssemblyBytes - totalBufferedBytes else {
            throw FragmentReassemblyError.assemblyTooLarge
        }

        assembly.fragments[fragment.sequence] = fragment.payload
        assembly.byteCount += fragment.payload.count
        totalBufferedBytes += fragment.payload.count
        totalBufferedFragments += 1

        guard assembly.fragments.count == assembly.fragmentCount,
              (0 ..< assembly.fragmentCount).allSatisfy({ assembly.fragments[$0] != nil }) else {
            assemblies[fragment.messageIndex] = assembly
            return .waiting(received: assembly.fragments.count, expected: assembly.fragmentCount)
        }

        var payload = Data()
        payload.reserveCapacity(assembly.byteCount)
        for sequence in 0 ..< assembly.fragmentCount {
            payload.append(assembly.fragments[sequence]!)
        }

        assemblies.removeValue(forKey: fragment.messageIndex)
        totalBufferedBytes -= assembly.byteCount
        totalBufferedFragments -= assembly.fragments.count
        rememberCompleted(CompletedAssembly(
            messageIndex: fragment.messageIndex,
            fragmentCount: assembly.fragmentCount,
            fragments: assembly.fragments
        ), byteCount: assembly.byteCount)
        return .complete(messageIndex: fragment.messageIndex, payload: payload)
    }

    public mutating func discardIncomplete() -> [UInt64] {
        let indexes = assemblies.keys.sorted()
        assemblies.removeAll(keepingCapacity: false)
        totalBufferedBytes = 0
        totalBufferedFragments = 0
        completedAssemblies.removeAll(keepingCapacity: false)
        completedOrder.removeAll(keepingCapacity: false)
        totalCompletedBytes = 0
        totalCompletedFragments = 0
        return indexes
    }

    private mutating func rememberCompleted(_ completed: CompletedAssembly, byteCount: Int) {
        while let oldestIndex = completedOrder.first,
              totalCompletedFragments > limits.maximumFragments - completed.fragments.count
                || totalCompletedBytes > limits.maximumAssemblyBytes - byteCount {
            completedOrder.removeFirst()
            if let evicted = completedAssemblies.removeValue(forKey: oldestIndex) {
                totalCompletedFragments -= evicted.fragments.count
                totalCompletedBytes -= evicted.fragments.values.reduce(0) { $0 + $1.count }
            }
        }

        completedAssemblies[completed.messageIndex] = completed
        completedOrder.append(completed.messageIndex)
        totalCompletedFragments += completed.fragments.count
        totalCompletedBytes += byteCount
    }

    private mutating func forgetCompleted(messageIndex: UInt64) {
        guard let completed = completedAssemblies.removeValue(forKey: messageIndex) else { return }
        completedOrder.removeAll { $0 == messageIndex }
        totalCompletedFragments -= completed.fragments.count
        totalCompletedBytes -= completed.fragments.values.reduce(0) { $0 + $1.count }
    }

    private func validate(_ fragment: BLEFragment) throws {
        guard fragment.fragmentCount > 0, fragment.fragmentCount <= limits.maximumFragments else {
            throw FragmentReassemblyError.invalidFragmentCount
        }
        guard fragment.sequence >= 0, fragment.sequence < fragment.fragmentCount else {
            throw FragmentReassemblyError.invalidSequence
        }
        guard fragment.payload.count <= limits.maximumAssemblyBytes else {
            throw FragmentReassemblyError.assemblyTooLarge
        }
    }
}

private func decodeEnvelopeVarint(_ data: Data, limits: ProtocolLimits) throws -> UInt64 {
    let reader = WireReader(data, limits: limits)
    let value = try reader.readVarint()
    guard reader.isAtEnd else { throw WireCodecError.integerOverflow }
    return value
}
