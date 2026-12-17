import Foundation

public enum CaptureCheckpointReceiptError: Error, Equatable, Sendable {
    case incompleteFixedFileFingerprint
}

/// A deterministic operator-visible binding between one capture identity and every fixed file.
public struct CaptureCheckpointReceipt: Codable, Equatable, Hashable, Sendable {
    public let rawValue: String

    public init?(rawValue: String) {
        let bytes = Array(rawValue.utf8)
        let prefix = Array("pcv1-".utf8)
        guard bytes.count == prefix.count + SHA256Digest.byteCount * 2,
              Array(bytes.prefix(prefix.count)) == prefix,
              bytes.dropFirst(prefix.count).allSatisfy({ byte in
                  (0x30 ... 0x39).contains(byte) || (0x61 ... 0x66).contains(byte)
              }) else {
            return nil
        }
        self.rawValue = rawValue
    }

    public init(
        captureID: UUID,
        fingerprint: CaptureCheckpointFingerprint
    ) throws {
        let fixedFiles = CaptureBundleFile.allCases
        guard fingerprint.files.count == fixedFiles.count,
              Set(fingerprint.files.keys) == Set(fixedFiles) else {
            throw CaptureCheckpointReceiptError.incompleteFixedFileFingerprint
        }

        var preimage = Data("pendant-checkpoint-receipt-v1\n".utf8)
        preimage.append(Data("capture_id=\(captureID.uuidString.lowercased())\n".utf8))
        for file in fixedFiles.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard let facts = fingerprint.files[file] else {
                throw CaptureCheckpointReceiptError.incompleteFixedFileFingerprint
            }
            preimage.append(Data(file.rawValue.utf8))
            preimage.append(0)
            preimage.append(Data(String(facts.byteCount).utf8))
            preimage.append(0)
            preimage.append(Data(facts.sha256.hexString.lowercased().utf8))
            preimage.append(0x0A)
        }
        rawValue = "pcv1-" + Digest.sha256(preimage).hexString
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        guard let parsed = Self(rawValue: value) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "checkpoint receipt must be pcv1- plus 64 lowercase hex digits"
            )
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}
