import Foundation

public enum WireCodecError: Error, Equatable, Sendable {
    case truncated
    case integerOverflow
    case invalidFieldNumber
    case unsupportedWireType(UInt64)
    case fieldTooLarge
    case assemblyTooLarge
}

private let maximumProtobufFieldNumber: UInt64 = 536_870_911

public struct ProtocolLimits: Sendable, Equatable {
    public var maximumFieldBytes: Int
    public var maximumFragments: Int
    public var maximumAssemblyBytes: Int
    public var maximumFramesPerPage: Int

    public init(
        maximumFieldBytes: Int = 1_048_576,
        maximumFragments: Int = 4_096,
        maximumAssemblyBytes: Int = 8_388_608,
        maximumFramesPerPage: Int = 4_096
    ) {
        self.maximumFieldBytes = maximumFieldBytes
        self.maximumFragments = maximumFragments
        self.maximumAssemblyBytes = maximumAssemblyBytes
        self.maximumFramesPerPage = maximumFramesPerPage
    }
}

public struct WireField: Sendable, Equatable {
    public let number: UInt64
    public let wireType: UInt64
    public let rawValue: Data

    public init(number: UInt64, wireType: UInt64, rawValue: Data) {
        self.number = number
        self.wireType = wireType
        self.rawValue = rawValue
    }
}

public final class WireReader {
    private let data: Data
    private let limits: ProtocolLimits
    private var offset = 0

    public init(_ data: Data, limits: ProtocolLimits = .init()) {
        self.data = data
        self.limits = limits
    }

    public var isAtEnd: Bool {
        offset == data.count
    }

    public func readVarint() throws -> UInt64 {
        var value: UInt64 = 0

        for byteIndex in 0 ..< 10 {
            let byte = try readByte()
            let payload = UInt64(byte & 0x7F)

            if byteIndex == 9 && (payload > 1 || byte & 0x80 != 0) {
                throw WireCodecError.integerOverflow
            }

            value |= payload << UInt64(byteIndex * 7)
            if byte & 0x80 == 0 {
                return value
            }
        }

        throw WireCodecError.integerOverflow
    }

    public func readField() throws -> WireField? {
        guard !isAtEnd else { return nil }

        let key = try readVarint()
        let number = key >> 3
        let wireType = key & 0x07
        guard number != 0, number <= maximumProtobufFieldNumber else {
            throw WireCodecError.invalidFieldNumber
        }

        switch wireType {
        case 0:
            let start = offset
            _ = try readVarint()
            return WireField(number: number, wireType: wireType, rawValue: dataSlice(from: start, count: offset - start))
        case 1:
            return WireField(number: number, wireType: wireType, rawValue: try readBytes(count: 8))
        case 2:
            let length = try readLength()
            return WireField(number: number, wireType: wireType, rawValue: try readBytes(count: length))
        case 5:
            return WireField(number: number, wireType: wireType, rawValue: try readBytes(count: 4))
        default:
            throw WireCodecError.unsupportedWireType(wireType)
        }
    }

    private func readLength() throws -> Int {
        let length = try readVarint()
        guard length <= UInt64(Int.max) else { throw WireCodecError.integerOverflow }
        let integerLength = Int(length)
        guard integerLength <= limits.maximumFieldBytes else { throw WireCodecError.fieldTooLarge }
        return integerLength
    }

    private func readByte() throws -> UInt8 {
        guard offset < data.count else { throw WireCodecError.truncated }
        let byte = data[offset]
        offset += 1
        return byte
    }

    private func readBytes(count: Int) throws -> Data {
        guard count >= 0, count <= data.count - offset else { throw WireCodecError.truncated }
        defer { offset += count }
        return dataSlice(from: offset, count: count)
    }

    private func dataSlice(from start: Int, count: Int) -> Data {
        Data(data[start ..< start + count])
    }
}

public struct WireWriter: Sendable {
    private let limits: ProtocolLimits
    private var storage = Data()

    public init(limits: ProtocolLimits = .init()) {
        self.limits = limits
    }

    public var data: Data {
        storage
    }

    public static func varint(_ value: UInt64) -> Data {
        var value = value
        var result = Data()

        repeat {
            var byte = UInt8(value & 0x7F)
            value >>= 7
            if value != 0 {
                byte |= 0x80
            }
            result.append(byte)
        } while value != 0

        return result
    }

    public mutating func appendVarint(fieldNumber: UInt64, value: UInt64) throws {
        try append(parts: [
            try key(fieldNumber: fieldNumber, wireType: 0),
            Self.varint(value),
        ])
    }

    public mutating func appendFixed64(fieldNumber: UInt64, value: Data) throws {
        guard value.count == 8 else { throw WireCodecError.truncated }
        try append(parts: [try key(fieldNumber: fieldNumber, wireType: 1), value])
    }

    public mutating func appendBytes(fieldNumber: UInt64, value: Data) throws {
        guard value.count <= limits.maximumFieldBytes else { throw WireCodecError.fieldTooLarge }
        try append(parts: [
            try key(fieldNumber: fieldNumber, wireType: 2),
            Self.varint(UInt64(value.count)),
            value,
        ])
    }

    public mutating func appendFixed32(fieldNumber: UInt64, value: Data) throws {
        guard value.count == 4 else { throw WireCodecError.truncated }
        try append(parts: [try key(fieldNumber: fieldNumber, wireType: 5), value])
    }

    private func key(fieldNumber: UInt64, wireType: UInt64) throws -> Data {
        guard fieldNumber != 0, fieldNumber <= maximumProtobufFieldNumber else {
            throw WireCodecError.invalidFieldNumber
        }
        return Self.varint((fieldNumber << 3) | wireType)
    }

    private mutating func append(parts: [Data]) throws {
        var additionalBytes = 0
        for part in parts {
            guard part.count <= Int.max - additionalBytes else {
                throw WireCodecError.integerOverflow
            }
            additionalBytes += part.count
        }

        guard limits.maximumAssemblyBytes >= storage.count,
              additionalBytes <= limits.maximumAssemblyBytes - storage.count else {
            throw WireCodecError.assemblyTooLarge
        }

        storage.reserveCapacity(storage.count + additionalBytes)
        for part in parts {
            storage.append(part)
        }
    }
}
