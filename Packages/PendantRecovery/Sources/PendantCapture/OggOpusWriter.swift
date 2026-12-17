import Foundation

public enum OggOpusWriterError: Error, Equatable, Sendable {
    case noAudioPackets
    case packetTooLarge(byteCount: Int)
    case invalidPacket(index: Int)
    case streamTooLong
}

public struct OggOpusWriter: Sendable {
    public static let maximumCompletePagePacketByteCount = 65_024

    public init() {}

    public func encode(captureID: UUID, packets: [Data]) throws -> Data {
        guard !packets.isEmpty else {
            throw OggOpusWriterError.noAudioPackets
        }
        guard packets.count <= Int(UInt32.max) - 2 else {
            throw OggOpusWriterError.streamTooLong
        }

        let serial = Self.streamSerial(captureID: captureID)
        var output = Data()
        output.append(try Self.page(
            packet: Self.opusHead,
            flags: 0x02,
            granule: 0,
            serial: serial,
            sequence: 0
        ))
        output.append(try Self.page(
            packet: Self.opusTags,
            flags: 0,
            granule: 0,
            serial: serial,
            sequence: 1
        ))

        var granule: UInt64 = 0
        for (index, packet) in packets.enumerated() {
            guard packet.count <= Self.maximumCompletePagePacketByteCount else {
                throw OggOpusWriterError.packetTooLarge(byteCount: packet.count)
            }
            guard let increment = Self.granuleIncrement(for: packet) else {
                throw OggOpusWriterError.invalidPacket(index: index)
            }
            let (nextGranule, overflow) = granule.addingReportingOverflow(increment)
            guard !overflow else {
                throw OggOpusWriterError.streamTooLong
            }
            granule = nextGranule
            output.append(try Self.page(
                packet: packet,
                flags: index == packets.count - 1 ? 0x04 : 0,
                granule: granule,
                serial: serial,
                sequence: UInt32(index + 2)
            ))
        }
        return output
    }

    public func write(captureID: UUID, packets: [Data], to destination: URL) throws {
        try encode(captureID: captureID, packets: packets).write(to: destination, options: .atomic)
    }

    static func oggCRC32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0
        for byte in data {
            crc ^= UInt32(byte) << 24
            for _ in 0 ..< 8 {
                crc = crc & 0x8000_0000 == 0
                    ? crc << 1
                    : (crc << 1) ^ 0x04C1_1DB7
            }
        }
        return crc
    }

    private static let opusHead: Data = {
        var data = Data("OpusHead".utf8)
        data.append(1) // version
        data.append(1) // mono
        data.appendLittleEndian(UInt16(0)) // pre-skip
        data.appendLittleEndian(UInt32(16_000)) // informational input rate
        data.appendLittleEndian(UInt16(0)) // output gain
        data.append(0) // channel mapping family
        return data
    }()

    private static let opusTags: Data = {
        let vendor = Data("PendantRecovery".utf8)
        var data = Data("OpusTags".utf8)
        data.appendLittleEndian(UInt32(vendor.count))
        data.append(vendor)
        data.appendLittleEndian(UInt32(0)) // user-comment count
        return data
    }()

    private static func streamSerial(captureID: UUID) -> UInt32 {
        var material = Data("PendantRecovery/OggOpusWriter/v1".utf8)
        material.append(0)
        var bytes = captureID.uuid
        withUnsafeBytes(of: &bytes) { material.append(contentsOf: $0) }
        let digest = Digest.sha256(material).bytes
        return UInt32(digest[0])
            | UInt32(digest[1]) << 8
            | UInt32(digest[2]) << 16
            | UInt32(digest[3]) << 24
    }

    private static func granuleIncrement(for packet: Data) -> UInt64? {
        guard let toc = packet.first, toc & 0x04 == 0 else { return nil }
        let config = Int(toc >> 3)
        let samplesPerFrame: UInt64
        switch config {
        case 0 ... 11:
            samplesPerFrame = [480, 960, 1_920, 2_880][config & 3]
        case 12 ... 15:
            samplesPerFrame = config.isMultiple(of: 2) ? 480 : 960
        case 16 ... 31:
            samplesPerFrame = [120, 240, 480, 960][config & 3]
        default:
            return nil
        }

        let frameCount: UInt64
        switch toc & 0x03 {
        case 0:
            frameCount = 1
        case 1, 2:
            frameCount = 2
        case 3:
            guard packet.count >= 2 else { return nil }
            frameCount = UInt64(packet[packet.index(after: packet.startIndex)] & 0x3F)
            guard frameCount > 0 else { return nil }
        default:
            return nil
        }
        let total = samplesPerFrame * frameCount
        return total <= 5_760 ? total : nil
    }

    private static func page(
        packet: Data,
        flags: UInt8,
        granule: UInt64,
        serial: UInt32,
        sequence: UInt32
    ) throws -> Data {
        guard packet.count <= maximumCompletePagePacketByteCount else {
            throw OggOpusWriterError.packetTooLarge(byteCount: packet.count)
        }
        var lacing = Data(repeating: 255, count: packet.count / 255)
        lacing.append(UInt8(packet.count % 255))
        guard lacing.count <= 255 else {
            throw OggOpusWriterError.packetTooLarge(byteCount: packet.count)
        }

        var page = Data("OggS".utf8)
        page.append(0) // stream-structure version
        page.append(flags)
        page.appendLittleEndian(granule)
        page.appendLittleEndian(serial)
        page.appendLittleEndian(sequence)
        page.appendLittleEndian(UInt32(0)) // checksum is computed with this field zero
        page.append(UInt8(lacing.count))
        page.append(lacing)
        page.append(packet)
        let crc = oggCRC32(page)
        page.replaceSubrange(22 ..< 26, with: crc.littleEndianBytes)
        return page
    }
}

private extension FixedWidthInteger {
    var littleEndianBytes: [UInt8] {
        (0 ..< MemoryLayout<Self>.size).map { index in
            UInt8(truncatingIfNeeded: self >> (index * 8))
        }
    }
}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        append(contentsOf: value.littleEndianBytes)
    }
}
