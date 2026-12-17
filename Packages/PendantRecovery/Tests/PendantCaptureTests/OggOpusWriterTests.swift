import Foundation
@testable import PendantCapture
import XCTest

final class OggOpusWriterTests: XCTestCase {
    func testSinglePacketMatchesGoldenOggStream() throws {
        let captureID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000042"))
        let packet = try XCTUnwrap(Data(hexString: "b89f092b0f9a5f6c5bca5190b1730a418610acd024cc326fc4fdf86238444c1f87d8001afaa5b5d1"))

        let data = try OggOpusWriter().encode(captureID: captureID, packets: [packet])

        XCTAssertEqual(data.count, 174)
        XCTAssertEqual(
            Digest.sha256(data).hexString,
            "68fbf05aa353e6a98dc18d7ecd03a85857b728fdce422b68d926a2262f58d588"
        )
        let pages = try parsePages(data)
        XCTAssertEqual(pages.map(\.sequence), [0, 1, 2])
        XCTAssertEqual(pages.map(\.granule), [0, 0, 960])
        XCTAssertEqual(pages.map(\.flags), [0x02, 0x00, 0x04])
        XCTAssertEqual(pages[0].packet, try XCTUnwrap(Data(hexString: "4f7075734865616401010000803e0000000000")))
        XCTAssertEqual(pages[1].packet, try XCTUnwrap(Data(hexString: "4f707573546167730f00000050656e64616e745265636f7665727900000000")))
        XCTAssertEqual(pages[2].packet, packet)
        XCTAssertTrue(pages.allSatisfy(\.hasValidCRC))
    }

    func testUsesStableCaptureIDDerivedSerial() throws {
        let captureID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000042"))
        let packet = Data([0xB8]) + Data(repeating: 0, count: 39)

        let first = try parsePages(OggOpusWriter().encode(captureID: captureID, packets: [packet]))
        let second = try parsePages(OggOpusWriter().encode(captureID: captureID, packets: [packet]))

        XCTAssertEqual(first.map(\.serial), second.map(\.serial))
        XCTAssertEqual(first.first?.serial, 0x15C9_151C)
        XCTAssertTrue(first.allSatisfy { $0.serial == first[0].serial })
    }

    func testLacingIncludesZeroTerminatorWhenPacketIsDivisibleBy255() throws {
        let packet = Data([0xB8]) + Data(repeating: 0xA5, count: 509)

        let pages = try parsePages(OggOpusWriter().encode(captureID: UUID(), packets: [packet]))

        XCTAssertEqual(pages[2].lacing, [255, 255, 0])
        XCTAssertEqual(pages[2].packet, packet)
        XCTAssertTrue(pages[2].hasValidCRC)
    }

    func testOggCRCMatchesPublishedReferenceVector() {
        XCTAssertEqual(OggOpusWriter.oggCRC32(Data("123456789".utf8)), 0x89A1_897F)
    }

    func testAdvancesGranuleBy960ForEveryCaptureFrame() throws {
        let packets = (0 ..< 3).map { byte in
            Data([0xB8]) + Data(repeating: UInt8(byte), count: 39)
        }

        let pages = try parsePages(OggOpusWriter().encode(captureID: UUID(), packets: packets))

        XCTAssertEqual(pages.dropFirst(2).map(\.granule), [960, 1_920, 2_880])
        XCTAssertEqual(pages.dropFirst(2).map(\.flags), [0, 0, 0x04])
    }

    func testAdvancesGranuleBy480ForAcceptedTenMillisecondFrame() throws {
        let packet = Data([0xB0]) + Data(repeating: 0, count: 19)

        let pages = try parsePages(OggOpusWriter().encode(captureID: UUID(), packets: [packet, packet]))

        XCTAssertEqual(pages.dropFirst(2).map(\.granule), [480, 960])
    }

    func testRejectsEmptyAndStructurallyOversizedStreams() {
        XCTAssertThrowsError(try OggOpusWriter().encode(captureID: UUID(), packets: [])) { error in
            XCTAssertEqual(error as? OggOpusWriterError, .noAudioPackets)
        }
        XCTAssertThrowsError(
            try OggOpusWriter().encode(
                captureID: UUID(),
                packets: [Data(repeating: 0, count: 65_025)]
            )
        ) { error in
            XCTAssertEqual(error as? OggOpusWriterError, .packetTooLarge(byteCount: 65_025))
        }
    }
}

private struct ParsedOggPage {
    let data: Data
    let flags: UInt8
    let granule: UInt64
    let serial: UInt32
    let sequence: UInt32
    let lacing: [UInt8]
    let packet: Data

    var hasValidCRC: Bool {
        var zeroed = data
        let expected = zeroed.readUInt32LE(at: 22)
        zeroed.replaceSubrange(22 ..< 26, with: repeatElement(UInt8(0), count: 4))
        return OggOpusWriter.oggCRC32(zeroed) == expected
    }
}

private func parsePages(_ data: Data) throws -> [ParsedOggPage] {
    var pages: [ParsedOggPage] = []
    var offset = 0
    while offset < data.count {
        guard offset + 27 <= data.count,
              data.subdata(in: offset ..< offset + 4) == Data("OggS".utf8) else {
            throw OggTestError.malformedPage(offset: offset)
        }
        let segmentCount = Int(data[offset + 26])
        guard offset + 27 + segmentCount <= data.count else {
            throw OggTestError.malformedPage(offset: offset)
        }
        let lacing = Array(data[(offset + 27) ..< (offset + 27 + segmentCount)])
        let packetByteCount = lacing.reduce(0) { $0 + Int($1) }
        let pageByteCount = 27 + segmentCount + packetByteCount
        guard offset + pageByteCount <= data.count else {
            throw OggTestError.malformedPage(offset: offset)
        }
        let page = data.subdata(in: offset ..< offset + pageByteCount)
        let packetStart = offset + 27 + segmentCount
        pages.append(ParsedOggPage(
            data: page,
            flags: data[offset + 5],
            granule: data.readUInt64LE(at: offset + 6),
            serial: data.readUInt32LE(at: offset + 14),
            sequence: data.readUInt32LE(at: offset + 18),
            lacing: lacing,
            packet: data.subdata(in: packetStart ..< packetStart + packetByteCount)
        ))
        offset += pageByteCount
    }
    return pages
}

private enum OggTestError: Error {
    case malformedPage(offset: Int)
}

private extension Data {
    init?(hexString: String) {
        guard hexString.count.isMultiple(of: 2) else { return nil }
        self.init()
        reserveCapacity(hexString.count / 2)
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            guard let byte = UInt8(hexString[index ..< next], radix: 16) else { return nil }
            append(byte)
            index = next
        }
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        (0 ..< 4).reduce(UInt32(0)) { $0 | UInt32(self[offset + $1]) << UInt32(8 * $1) }
    }

    func readUInt64LE(at offset: Int) -> UInt64 {
        (0 ..< 8).reduce(UInt64(0)) { $0 | UInt64(self[offset + $1]) << UInt64(8 * $1) }
    }
}
