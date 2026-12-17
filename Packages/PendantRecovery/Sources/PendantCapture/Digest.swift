import CryptoKit
import Foundation

public struct SHA256Digest: Hashable, Sendable, CustomStringConvertible {
    public static let byteCount = 32

    public let bytes: Data

    public var hexString: String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    public var description: String { hexString }

    public init?(bytes: Data) {
        guard bytes.count == Self.byteCount else { return nil }
        self.bytes = bytes
    }

    public init?(hexString: String) {
        let encoded = Array(hexString.utf8)
        guard encoded.count == Self.byteCount * 2 else { return nil }
        var bytes = Data()
        bytes.reserveCapacity(Self.byteCount)
        for index in stride(from: 0, to: encoded.count, by: 2) {
            guard let high = Self.hexNibble(encoded[index]),
                  let low = Self.hexNibble(encoded[index + 1]) else {
                return nil
            }
            bytes.append(high << 4 | low)
        }
        self.bytes = bytes
    }

    fileprivate init<D: Sequence>(_ digest: D) where D.Element == UInt8 {
        self.bytes = Data(digest)
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30 ... 0x39: byte - 0x30
        case 0x41 ... 0x46: byte - 0x41 + 10
        case 0x61 ... 0x66: byte - 0x61 + 10
        default: nil
        }
    }
}

extension SHA256Digest: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        guard let digest = Self(hexString: value) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "SHA-256 digest must contain exactly 64 hexadecimal characters"
            )
        }
        self = digest
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hexString)
    }
}

public struct StreamingSHA256: Sendable {
    private var hasher = CryptoKit.SHA256()
    private var completedDigest: SHA256Digest?

    public init() {}

    public mutating func update(_ data: Data) {
        precondition(completedDigest == nil, "cannot update a finalized SHA-256 stream")
        hasher.update(data: data)
    }

    public mutating func finalize() -> SHA256Digest {
        if let completedDigest {
            return completedDigest
        }
        let digest = SHA256Digest(hasher.finalize())
        completedDigest = digest
        return digest
    }
}

public enum Digest {
    public static func sha256(_ data: Data) -> SHA256Digest {
        SHA256Digest(CryptoKit.SHA256.hash(data: data))
    }

    public static func sha256(contentsOf fileURL: URL, chunkByteCount: Int = 1_048_576) throws -> SHA256Digest {
        precondition(chunkByteCount > 0, "SHA-256 chunk size must be positive")
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var stream = StreamingSHA256()
        while let chunk = try handle.read(upToCount: chunkByteCount), !chunk.isEmpty {
            stream.update(chunk)
        }
        return stream.finalize()
    }
}
