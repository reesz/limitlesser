import Foundation

public enum BinaryRecordKind: UInt8, Codable, CaseIterable, Sendable {
    case notification = 1
    case write = 2
    case opusFrame = 3
    case flashPage = 4
    case pageLedger = 5
    case diagnostic = 6
}

public struct BinaryRecord: Codable, Equatable, Sendable {
    public let kind: BinaryRecordKind
    public let flags: UInt8
    public let sequence: UInt64
    public let monotonicNanoseconds: UInt64
    public let wallMilliseconds: Int64
    public let payload: Data

    public init(
        kind: BinaryRecordKind,
        flags: UInt8 = 0,
        sequence: UInt64,
        monotonicNanoseconds: UInt64,
        wallMilliseconds: Int64,
        payload: Data
    ) {
        self.kind = kind
        self.flags = flags
        self.sequence = sequence
        self.monotonicNanoseconds = monotonicNanoseconds
        self.wallMilliseconds = wallMilliseconds
        self.payload = payload
    }
}

public enum BinaryRecordCodecError: Error, Equatable, Sendable {
    case invalidOffset(Int)
    case truncatedRecord(offset: Int, minimumRequiredByteCount: Int, availableByteCount: Int)
    case invalidMagic(offset: Int)
    case unsupportedVersion(UInt8, offset: Int)
    case unsupportedKind(UInt8, offset: Int)
    case payloadTooLarge(Int, maximum: Int, offset: Int)
    case checksumMismatch(offset: Int, expected: UInt32, actual: UInt32)
    case corruptRecord(offset: Int)
}

public struct DecodedBinaryRecord: Equatable, Sendable {
    public let record: BinaryRecord
    public let offset: Int
    public let nextOffset: Int

    public init(record: BinaryRecord, offset: Int, nextOffset: Int) {
        self.record = record
        self.offset = offset
        self.nextOffset = nextOffset
    }
}

public enum BinaryRecordScanTerminalState: Equatable, Sendable {
    case complete
    case truncatedTail
    case corrupt
}

public struct BinaryRecordScan: Equatable, Sendable {
    public let records: [DecodedBinaryRecord]
    public let lastValidOffset: Int
    public let terminalState: BinaryRecordScanTerminalState
    public let error: BinaryRecordCodecError?

    public init(
        records: [DecodedBinaryRecord],
        lastValidOffset: Int,
        terminalState: BinaryRecordScanTerminalState,
        error: BinaryRecordCodecError?
    ) {
        self.records = records
        self.lastValidOffset = lastValidOffset
        self.terminalState = terminalState
        self.error = error
    }
}

public enum BinaryRecordCodec {
    public static let version: UInt8 = 1
    public static let headerByteCount = 35
    public static let checksumByteCount = 4
    public static let maximumPayloadByteCount = 16_777_216

    private static let magic: [UInt8] = [0x50, 0x4E, 0x44, 0x54]
    private static let minimumRecordByteCount = headerByteCount + checksumByteCount
    private static let maximumRecordByteCount = headerByteCount + maximumPayloadByteCount + checksumByteCount

    private enum ResynchronizationResult {
        case noValidatedRecord
        case validatedRecord
        case validationBudgetExhausted
    }

    public static func encode(_ record: BinaryRecord) -> Data {
        precondition(
            record.payload.count <= maximumPayloadByteCount,
            "binary record payload exceeds the supported maximum"
        )

        var encoded = Data()
        encoded.reserveCapacity(headerByteCount + record.payload.count + checksumByteCount)
        encoded.append(contentsOf: magic)
        encoded.append(version)
        encoded.append(record.kind.rawValue)
        encoded.append(record.flags)
        appendLittleEndian(record.sequence, to: &encoded)
        appendLittleEndian(record.monotonicNanoseconds, to: &encoded)
        appendLittleEndian(UInt64(bitPattern: record.wallMilliseconds), to: &encoded)
        appendLittleEndian(UInt32(record.payload.count), to: &encoded)
        encoded.append(record.payload)
        appendLittleEndian(CRC32.checksum(encoded), to: &encoded)
        return encoded
    }

    public static func decode(_ data: Data, at offset: Int = 0) throws -> DecodedBinaryRecord {
        guard offset >= 0, offset <= data.count else {
            throw BinaryRecordCodecError.invalidOffset(offset)
        }

        let availableByteCount = data.count - offset
        let availableMagicByteCount = min(availableByteCount, magic.count)
        guard bytes(
            in: data,
            logicalRange: offset ..< offset + availableMagicByteCount
        ) == Array(magic.prefix(availableMagicByteCount)) else {
            throw BinaryRecordCodecError.invalidMagic(offset: offset)
        }
        guard availableByteCount >= magic.count else {
            throw BinaryRecordCodecError.truncatedRecord(
                offset: offset,
                minimumRequiredByteCount: magic.count,
                availableByteCount: availableByteCount
            )
        }

        guard availableByteCount >= 5 else {
            throw BinaryRecordCodecError.truncatedRecord(
                offset: offset,
                minimumRequiredByteCount: 5,
                availableByteCount: availableByteCount
            )
        }
        let encodedVersion = byte(in: data, logicalOffset: offset + 4)
        guard encodedVersion == version else {
            throw BinaryRecordCodecError.unsupportedVersion(encodedVersion, offset: offset)
        }

        guard availableByteCount >= 6 else {
            throw BinaryRecordCodecError.truncatedRecord(
                offset: offset,
                minimumRequiredByteCount: 6,
                availableByteCount: availableByteCount
            )
        }
        let encodedKind = byte(in: data, logicalOffset: offset + 5)
        guard let kind = BinaryRecordKind(rawValue: encodedKind) else {
            throw BinaryRecordCodecError.unsupportedKind(encodedKind, offset: offset)
        }

        guard availableByteCount >= headerByteCount else {
            throw BinaryRecordCodecError.truncatedRecord(
                offset: offset,
                minimumRequiredByteCount: headerByteCount,
                availableByteCount: availableByteCount
            )
        }

        let payloadByteCount = Int(readUInt32(in: data, logicalOffset: offset + 31))
        guard payloadByteCount <= maximumPayloadByteCount else {
            throw BinaryRecordCodecError.payloadTooLarge(
                payloadByteCount,
                maximum: maximumPayloadByteCount,
                offset: offset
            )
        }

        let recordByteCount = headerByteCount + payloadByteCount + checksumByteCount
        guard availableByteCount >= recordByteCount else {
            throw BinaryRecordCodecError.truncatedRecord(
                offset: offset,
                minimumRequiredByteCount: recordByteCount,
                availableByteCount: availableByteCount
            )
        }

        let checksumOffset = offset + headerByteCount + payloadByteCount
        let expectedChecksum = readUInt32(in: data, logicalOffset: checksumOffset)
        let checksummedBytes = slice(
            data,
            logicalRange: offset ..< checksumOffset
        )
        let actualChecksum = CRC32.checksum(checksummedBytes)
        guard expectedChecksum == actualChecksum else {
            throw BinaryRecordCodecError.checksumMismatch(
                offset: offset,
                expected: expectedChecksum,
                actual: actualChecksum
            )
        }

        let payloadStart = offset + headerByteCount
        let payload = Data(slice(data, logicalRange: payloadStart ..< checksumOffset))
        let record = BinaryRecord(
            kind: kind,
            flags: byte(in: data, logicalOffset: offset + 6),
            sequence: readUInt64(in: data, logicalOffset: offset + 7),
            monotonicNanoseconds: readUInt64(in: data, logicalOffset: offset + 15),
            wallMilliseconds: Int64(bitPattern: readUInt64(in: data, logicalOffset: offset + 23)),
            payload: payload
        )
        return DecodedBinaryRecord(record: record, offset: offset, nextOffset: offset + recordByteCount)
    }

    public static func scan(_ data: Data) -> BinaryRecordScan {
        var records: [DecodedBinaryRecord] = []
        var offset = 0

        while offset < data.count {
            do {
                let decoded = try decode(data, at: offset)
                records.append(decoded)
                offset = decoded.nextOffset
            } catch let error as BinaryRecordCodecError {
                let terminalState: BinaryRecordScanTerminalState
                let reportedError: BinaryRecordCodecError
                if case .truncatedRecord = error {
                    switch resynchronizationResult(in: data, damagedOffset: offset) {
                    case .noValidatedRecord:
                        terminalState = .truncatedTail
                        reportedError = error
                    case .validatedRecord, .validationBudgetExhausted:
                        terminalState = .corrupt
                        reportedError = .corruptRecord(offset: offset)
                    }
                } else {
                    terminalState = .corrupt
                    reportedError = error
                }
                return BinaryRecordScan(
                    records: records,
                    lastValidOffset: offset,
                    terminalState: terminalState,
                    error: reportedError
                )
            } catch {
                preconditionFailure("BinaryRecordCodec.decode produced an undeclared error: \(error)")
            }
        }

        return BinaryRecordScan(
            records: records,
            lastValidOffset: offset,
            terminalState: .complete,
            error: nil
        )
    }

    /// Searches at most one maximum-size record span and spends at most that many bytes on CRC validation.
    private static func resynchronizationResult(
        in data: Data,
        damagedOffset: Int
    ) -> ResynchronizationResult {
        guard data.count >= minimumRecordByteCount else { return .noValidatedRecord }

        let (firstCandidate, startOverflow) = damagedOffset.addingReportingOverflow(1)
        guard !startOverflow else { return .noValidatedRecord }
        let lastCompleteCandidate = data.count - minimumRecordByteCount
        let (unboundedLastCandidate, endOverflow) = damagedOffset.addingReportingOverflow(maximumRecordByteCount)
        let lastCandidate = endOverflow
            ? lastCompleteCandidate
            : min(lastCompleteCandidate, unboundedLastCandidate)
        guard firstCandidate <= lastCandidate else { return .noValidatedRecord }

        var validationByteBudget = maximumRecordByteCount
        var candidate = firstCandidate
        while candidate <= lastCandidate {
            guard byte(in: data, logicalOffset: candidate) == magic[0],
                  byte(in: data, logicalOffset: candidate + 1) == magic[1],
                  byte(in: data, logicalOffset: candidate + 2) == magic[2],
                  byte(in: data, logicalOffset: candidate + 3) == magic[3],
                  byte(in: data, logicalOffset: candidate + 4) == version,
                  BinaryRecordKind(rawValue: byte(in: data, logicalOffset: candidate + 5)) != nil else {
                candidate += 1
                continue
            }

            let payloadByteCount = Int(readUInt32(in: data, logicalOffset: candidate + 31))
            guard payloadByteCount <= maximumPayloadByteCount else {
                candidate += 1
                continue
            }
            let recordByteCount = headerByteCount + payloadByteCount + checksumByteCount
            guard recordByteCount <= data.count - candidate else {
                candidate += 1
                continue
            }

            let checksumWork = headerByteCount + payloadByteCount
            guard checksumWork <= validationByteBudget else {
                return .validationBudgetExhausted
            }
            validationByteBudget -= checksumWork
            if (try? decode(data, at: candidate)) != nil {
                return .validatedRecord
            }
            candidate += 1
        }
        return .noValidatedRecord
    }

    private static func byte(in data: Data, logicalOffset: Int) -> UInt8 {
        data[data.index(data.startIndex, offsetBy: logicalOffset)]
    }

    private static func bytes(in data: Data, logicalRange: Range<Int>) -> [UInt8] {
        Array(slice(data, logicalRange: logicalRange))
    }

    private static func slice(_ data: Data, logicalRange: Range<Int>) -> Data.SubSequence {
        let lower = data.index(data.startIndex, offsetBy: logicalRange.lowerBound)
        let upper = data.index(data.startIndex, offsetBy: logicalRange.upperBound)
        return data[lower ..< upper]
    }

    private static func readUInt32(in data: Data, logicalOffset: Int) -> UInt32 {
        var value: UInt32 = 0
        for index in 0 ..< 4 {
            value |= UInt32(byte(in: data, logicalOffset: logicalOffset + index)) << UInt32(index * 8)
        }
        return value
    }

    private static func readUInt64(in data: Data, logicalOffset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0 ..< 8 {
            value |= UInt64(byte(in: data, logicalOffset: logicalOffset + index)) << UInt64(index * 8)
        }
        return value
    }

    private static func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        for index in 0 ..< MemoryLayout<T>.size {
            data.append(UInt8(truncatingIfNeeded: value >> T(index * 8)))
        }
    }
}

public struct CRC32: Sendable {
    private static let table: [UInt32] = (0 ..< 256).map { entry in
        var value = UInt32(entry)
        for _ in 0 ..< 8 {
            value = value & 1 == 1 ? (value >> 1) ^ 0xEDB8_8320 : value >> 1
        }
        return value
    }

    private var state: UInt32

    public init() {
        state = 0xFFFF_FFFF
    }

    public mutating func update<S: Sequence>(_ bytes: S) where S.Element == UInt8 {
        for byte in bytes {
            let tableIndex = Int((state ^ UInt32(byte)) & 0xFF)
            state = Self.table[tableIndex] ^ (state >> 8)
        }
    }

    public func finalize() -> UInt32 {
        state ^ 0xFFFF_FFFF
    }

    public static func checksum<S: Sequence>(_ bytes: S) -> UInt32 where S.Element == UInt8 {
        var checksum = Self()
        checksum.update(bytes)
        return checksum.finalize()
    }
}
