import Foundation
import XCTest
@testable import PendantCapture

final class BinaryRecordCodecTests: XCTestCase {
    func testEncodingMatchesVersionOneWireFixtureAndRoundTrips() throws {
        let record = BinaryRecord(
            kind: .notification,
            flags: 0,
            sequence: 42,
            monotonicNanoseconds: 9_000,
            wallMilliseconds: 1_750_000_000_000,
            payload: Data([0x01, 0x02, 0x03])
        )

        let bytes = BinaryRecordCodec.encode(record)

        XCTAssertEqual(
            Array(bytes),
            [
                0x50, 0x4E, 0x44, 0x54, 0x01, 0x01, 0x00,
                0x2A, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                0x28, 0x23, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                0x00, 0xDC, 0x20, 0x74, 0x97, 0x01, 0x00, 0x00,
                0x03, 0x00, 0x00, 0x00,
                0x01, 0x02, 0x03,
                0xA7, 0x67, 0x4B, 0xD7,
            ]
        )
        let decoded = try BinaryRecordCodec.decode(bytes)
        XCTAssertEqual(decoded.record, record)
        XCTAssertEqual(decoded.offset, 0)
        XCTAssertEqual(decoded.nextOffset, 42)
    }

    func testSignedWallMillisecondsUseTwosComplementLittleEndian() throws {
        let fixture = Data([
            0x50, 0x4E, 0x44, 0x54, 0x01, 0x01, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0xFE, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
            0x00, 0x00, 0x00, 0x00,
            0x89, 0xDB, 0x4B, 0xB4,
        ])

        let decoded = try BinaryRecordCodec.decode(fixture)
        XCTAssertEqual(decoded.record.wallMilliseconds, -2)
        XCTAssertEqual(BinaryRecordCodec.encode(decoded.record), fixture)
    }

    func testEveryIncompletePrefixIsReportedAsTruncatedTail() {
        let bytes = BinaryRecordCodec.encode(
            BinaryRecord(
                kind: .notification,
                sequence: 42,
                monotonicNanoseconds: 9_000,
                wallMilliseconds: 1_750_000_000_000,
                payload: Data([0x01, 0x02, 0x03])
            )
        )

        XCTAssertEqual(BinaryRecordCodec.scan(Data()).terminalState, .complete)
        for prefixLength in 1 ..< bytes.count {
            let scan = BinaryRecordCodec.scan(bytes.prefix(prefixLength))
            XCTAssertEqual(scan.records, [], "prefix length \(prefixLength)")
            XCTAssertEqual(scan.lastValidOffset, 0, "prefix length \(prefixLength)")
            XCTAssertEqual(scan.terminalState, .truncatedTail, "prefix length \(prefixLength)")
        }
    }

    func testIncompleteTailWithImpossibleFixedPrefixIsCorruption() {
        XCTAssertEqual(BinaryRecordCodec.scan(Data([0x50, 0x4E, 0x44])).terminalState, .truncatedTail)

        let wrongMagic = BinaryRecordCodec.scan(Data([0x51]))
        XCTAssertEqual(wrongMagic.terminalState, .corrupt)
        XCTAssertEqual(wrongMagic.error, .invalidMagic(offset: 0))

        let wrongVersion = BinaryRecordCodec.scan(Data([0x50, 0x4E, 0x44, 0x54, 0x02]))
        XCTAssertEqual(wrongVersion.terminalState, .corrupt)
        XCTAssertEqual(wrongVersion.error, .unsupportedVersion(2, offset: 0))

        let wrongKind = BinaryRecordCodec.scan(Data([0x50, 0x4E, 0x44, 0x54, 0x01, 0xFF]))
        XCTAssertEqual(wrongKind.terminalState, .corrupt)
        XCTAssertEqual(wrongKind.error, .unsupportedKind(0xFF, offset: 0))
    }

    func testRejectsWrongMagicVersionKindAndChecksum() {
        let valid = BinaryRecordCodec.encode(
            BinaryRecord(
                kind: .write,
                sequence: 7,
                monotonicNanoseconds: 8,
                wallMilliseconds: 9,
                payload: Data([0xAA])
            )
        )

        XCTAssertThrowsError(try BinaryRecordCodec.decode(valid.replacingByte(at: 0, with: 0x51))) {
            XCTAssertEqual($0 as? BinaryRecordCodecError, .invalidMagic(offset: 0))
        }
        XCTAssertThrowsError(try BinaryRecordCodec.decode(valid.replacingByte(at: 4, with: 2))) {
            XCTAssertEqual($0 as? BinaryRecordCodecError, .unsupportedVersion(2, offset: 0))
        }
        XCTAssertThrowsError(try BinaryRecordCodec.decode(valid.replacingByte(at: 5, with: 0xFF))) {
            XCTAssertEqual($0 as? BinaryRecordCodecError, .unsupportedKind(0xFF, offset: 0))
        }
        XCTAssertThrowsError(try BinaryRecordCodec.decode(valid.replacingByte(at: 12, with: 0x01))) {
            guard case .checksumMismatch(offset: 0, expected: 0x3A73446D, actual: 0xBB56214A) = $0 as? BinaryRecordCodecError else {
                return XCTFail("unexpected error: \($0)")
            }
        }
    }

    func testPayloadLimitIsRejectedFromHeaderBeforeARecordIsTreatedAsTruncated() {
        var forgedHeader = Data([
            0x50, 0x4E, 0x44, 0x54, 0x01, 0x01, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x01, 0x00, 0x00, 0x01,
        ])
        XCTAssertEqual(forgedHeader.count, BinaryRecordCodec.headerByteCount)

        XCTAssertThrowsError(try BinaryRecordCodec.decode(forgedHeader)) {
            XCTAssertEqual(
                $0 as? BinaryRecordCodecError,
                .payloadTooLarge(16_777_217, maximum: 16_777_216, offset: 0)
            )
        }
        XCTAssertEqual(BinaryRecordCodec.scan(forgedHeader).terminalState, .corrupt)

        forgedHeader.replaceSubrange(31 ..< 35, with: [0x00, 0x00, 0x00, 0x01])
        XCTAssertThrowsError(try BinaryRecordCodec.decode(forgedHeader)) {
            XCTAssertEqual(
                $0 as? BinaryRecordCodecError,
                .truncatedRecord(
                    offset: 0,
                    minimumRequiredByteCount: 16_777_255,
                    availableByteCount: 35
                )
            )
        }
    }

    func testScanReturnsRecordOffsetsAndDistinguishesTailFromInteriorCorruption() throws {
        let first = BinaryRecordCodec.encode(
            BinaryRecord(kind: .notification, sequence: 10, monotonicNanoseconds: 11, wallMilliseconds: 12, payload: Data([1]))
        )
        let second = BinaryRecordCodec.encode(
            BinaryRecord(kind: .opusFrame, sequence: 20, monotonicNanoseconds: 21, wallMilliseconds: 22, payload: Data([2, 3]))
        )
        let third = BinaryRecordCodec.encode(
            BinaryRecord(kind: .flashPage, sequence: 30, monotonicNanoseconds: 31, wallMilliseconds: 32, payload: Data([4, 5, 6]))
        )

        let complete = BinaryRecordCodec.scan(first + second + third)
        XCTAssertEqual(complete.terminalState, .complete)
        XCTAssertEqual(complete.records.map(\.offset), [0, 40, 81])
        XCTAssertEqual(complete.records.map(\.nextOffset), [40, 81, 123])
        XCTAssertEqual(complete.records.map(\.record.sequence), [10, 20, 30])
        XCTAssertEqual(complete.lastValidOffset, 123)
        XCTAssertNil(complete.error)

        let truncated = BinaryRecordCodec.scan(first + second.dropLast())
        XCTAssertEqual(truncated.records.map(\.record), [try BinaryRecordCodec.decode(first).record])
        XCTAssertEqual(truncated.lastValidOffset, 40)
        XCTAssertEqual(truncated.terminalState, .truncatedTail)
        guard case .truncatedRecord(offset: 40, minimumRequiredByteCount: 41, availableByteCount: 40) = truncated.error else {
            return XCTFail("unexpected truncation: \(String(describing: truncated.error))")
        }

        let corrupted = BinaryRecordCodec.scan(first + second.replacingByte(at: 0, with: 0x51) + third)
        XCTAssertEqual(corrupted.records.map(\.record.sequence), [10])
        XCTAssertEqual(corrupted.lastValidOffset, 40)
        XCTAssertEqual(corrupted.terminalState, .corrupt)
        XCTAssertEqual(corrupted.error, .invalidMagic(offset: 40))
    }

    func testScanTreatsTruncatedLengthAsInteriorCorruptionWhenLaterRecordIsValid() {
        let first = BinaryRecordCodec.encode(
            BinaryRecord(kind: .notification, sequence: 10, monotonicNanoseconds: 11, wallMilliseconds: 12, payload: Data([1]))
        )
        var corruptedSecond = BinaryRecordCodec.encode(
            BinaryRecord(kind: .opusFrame, sequence: 20, monotonicNanoseconds: 21, wallMilliseconds: 22, payload: Data([2, 3]))
        )
        let third = BinaryRecordCodec.encode(
            BinaryRecord(kind: .flashPage, sequence: 30, monotonicNanoseconds: 31, wallMilliseconds: 32, payload: Data([4, 5, 6]))
        )
        corruptedSecond.replaceSubrange(31 ..< 35, with: [0xE8, 0x03, 0x00, 0x00])

        let scan = BinaryRecordCodec.scan(first + corruptedSecond + third)

        XCTAssertEqual(scan.records.map(\.record.sequence), [10])
        XCTAssertEqual(scan.lastValidOffset, first.count)
        XCTAssertEqual(scan.terminalState, .corrupt)
        XCTAssertEqual(scan.error, .corruptRecord(offset: first.count))
    }

    func testMagicInsideGenuinelyTornFinalPayloadDoesNotProveInteriorCorruption() {
        let first = BinaryRecordCodec.encode(
            BinaryRecord(kind: .notification, sequence: 10, monotonicNanoseconds: 11, wallMilliseconds: 12, payload: Data([1]))
        )
        let tornFinalRecord = BinaryRecordCodec.encode(
            BinaryRecord(
                kind: .opusFrame,
                sequence: 20,
                monotonicNanoseconds: 21,
                wallMilliseconds: 22,
                payload: Data([0x50, 0x4E, 0x44, 0x54])
            )
        ).dropLast()

        let scan = BinaryRecordCodec.scan(first + tornFinalRecord)

        XCTAssertEqual(scan.records.map(\.record.sequence), [10])
        XCTAssertEqual(scan.lastValidOffset, first.count)
        XCTAssertEqual(scan.terminalState, .truncatedTail)
        guard case .truncatedRecord(offset: first.count, minimumRequiredByteCount: 43, availableByteCount: 42) = scan.error else {
            return XCTFail("unexpected truncation: \(String(describing: scan.error))")
        }
    }

    func testResynchronizationBudgetExhaustionFailsClosedBeforeAValidLaterRecord() {
        let first = BinaryRecordCodec.encode(
            BinaryRecord(kind: .notification, sequence: 10, monotonicNanoseconds: 11, wallMilliseconds: 12, payload: Data([1]))
        )
        let third = BinaryRecordCodec.encode(
            BinaryRecord(kind: .flashPage, sequence: 30, monotonicNanoseconds: 31, wallMilliseconds: 32, payload: Data([4, 5, 6]))
        )
        var damagedTail = Data(repeating: 0, count: 9_500_000)
        let damagedSecond = BinaryRecordCodec.encode(
            BinaryRecord(kind: .opusFrame, sequence: 20, monotonicNanoseconds: 21, wallMilliseconds: 22, payload: Data([2, 3]))
        )
        damagedTail.replaceSubrange(0 ..< damagedSecond.count, with: damagedSecond)
        damagedTail.replaceSubrange(31 ..< 35, with: [0x80, 0x96, 0x98, 0x00])
        damagedTail.replaceSubrange(50 ..< 85, with: plausibleHeader(lengthBytes: [0x40, 0x54, 0x89, 0x00]))
        damagedTail.replaceSubrange(100 ..< 135, with: plausibleHeader(lengthBytes: [0xA0, 0xCD, 0x87, 0x00]))
        damagedTail.replaceSubrange(150 ..< 150 + third.count, with: third)

        let scan = BinaryRecordCodec.scan(first + damagedTail)

        XCTAssertEqual(scan.records.map(\.record.sequence), [10])
        XCTAssertEqual(scan.lastValidOffset, first.count)
        XCTAssertEqual(scan.terminalState, .corrupt)
        XCTAssertEqual(scan.error, .corruptRecord(offset: first.count))
    }

    func testCRC32MatchesIndependentCheckVector() {
        XCTAssertEqual(CRC32.checksum(Data("123456789".utf8)), 0xCBF4_3926)
        XCTAssertEqual(CRC32.checksum(Data()), 0)
    }

    func testSHA256SupportsWholeAndStreamingInputs() {
        XCTAssertEqual(
            Digest.sha256(Data()).hexString,
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
        XCTAssertEqual(
            Digest.sha256(Data("abc".utf8)).hexString,
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )

        var stream = StreamingSHA256()
        stream.update(Data("a".utf8))
        stream.update(Data("b".utf8))
        stream.update(Data("c".utf8))
        XCTAssertEqual(
            stream.finalize().hexString,
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }

    func testSHA256DigestRejectsNonASCIIAndWrongLengthHexWithoutTrapping() {
        XCTAssertNil(SHA256Digest(hexString: String(repeating: "0", count: 62) + "é"))
        XCTAssertNil(SHA256Digest(hexString: "00"))
        XCTAssertEqual(
            SHA256Digest(hexString: String(repeating: "AB", count: 32))?.hexString,
            String(repeating: "ab", count: 32)
        )
    }

    func testManifestSchemaRoundTripsAllVersionOneFactGroups() throws {
        let manifest = CaptureManifest(
            captureID: UUID(uuidString: "00000000-0000-0000-0000-000000000042")!,
            completionState: .clean,
            createdAt: Date(timeIntervalSince1970: 1_750_000_000),
            closedAt: Date(timeIntervalSince1970: 1_750_000_100),
            metadata: CaptureMetadata(
                applicationBuild: "42",
                platformVersion: "iOS 18.0",
                peripheralIdentifier: UUID(uuidString: "00000000-0000-0000-0000-000000000007"),
                advertisedName: "Pendant",
                advertisedIdentity: "unit-7",
                expectedOldestPage: 100,
                expectedStorageSession: 7
            ),
            codec: CaptureCodecFacts(),
            modes: [.liveStream, .downloadFlash],
            clocks: [
                CaptureClock(
                    epoch: 0,
                    anchors: [CaptureClockAnchor(deviceMilliseconds: 1, wallMilliseconds: 2, monotonicNanoseconds: 3)],
                    slope: 1.001,
                    intercept: 1_000,
                    isValid: true
                ),
            ],
            warnings: [CaptureWarning(code: "clock-gap", message: "gap", file: "events.ndjson", offset: 7)],
            counts: CaptureCounts(notifications: 2, writes: 1, opusFrames: 50, flashPages: 3, events: 9),
            files: [CaptureFileInventory(path: "raw/notifications.bin", byteCount: 123, recordCount: 2)],
            digests: [CaptureFileDigest(path: "raw/notifications.bin", sha256: String(repeating: "a", count: 64))],
            parserVersion: "1.0.0"
        )

        let data = try JSONEncoder().encode(manifest)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let schema = try XCTUnwrap(object["schemaVersion"] as? [String: Any])
        XCTAssertEqual(schema["major"] as? Int, 1)
        XCTAssertEqual(schema["minor"] as? Int, 1)
        XCTAssertEqual(object["completionState"] as? String, "clean")
        XCTAssertEqual(try JSONDecoder().decode(CaptureManifest.self, from: data), manifest)
    }

    func testCaptureMetadataDecodesLegacyVersionWithoutStorageSession() throws {
        let data = Data(
            """
            {
              "applicationBuild": "legacy",
              "platformVersion": "iOS",
              "expectedOldestPage": 100,
              "protocolAssumptions": []
            }
            """.utf8
        )

        let metadata = try JSONDecoder().decode(CaptureMetadata.self, from: data)

        XCTAssertEqual(metadata.expectedOldestPage, 100)
        XCTAssertNil(metadata.expectedStorageSession)
    }

    func testIntegrityInventoryEncodesSHA256FactsForTheSeparateIntegrityFile() throws {
        let inventory = CaptureDigestInventory(
            files: [
                CaptureFileDigest(
                    path: "audio/opus.frames",
                    sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
                ),
            ]
        )

        let data = try JSONEncoder().encode(inventory)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["algorithm"] as? String, "SHA-256")
        XCTAssertEqual((object["files"] as? [[String: Any]])?.first?["path"] as? String, "audio/opus.frames")
        XCTAssertEqual(try JSONDecoder().decode(CaptureDigestInventory.self, from: data), inventory)
    }
}

private extension Data {
    func replacingByte(at offset: Int, with byte: UInt8) -> Data {
        var copy = self
        copy[copy.index(copy.startIndex, offsetBy: offset)] = byte
        return copy
    }
}

private func plausibleHeader(lengthBytes: [UInt8]) -> Data {
    var header = Data(repeating: 0, count: BinaryRecordCodec.headerByteCount)
    header.replaceSubrange(0 ..< 7, with: [0x50, 0x4E, 0x44, 0x54, 0x01, 0x01, 0x00])
    header.replaceSubrange(31 ..< 35, with: lengthBytes)
    return header
}
