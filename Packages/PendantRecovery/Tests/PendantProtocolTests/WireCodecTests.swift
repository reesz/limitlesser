import Foundation
import XCTest
@testable import PendantProtocol

final class WireCodecTests: XCTestCase {
    func testVarintRoundTripsBoundaries() throws {
        for value: UInt64 in [0, 1, 127, 128, 16_384, UInt64(Int64.max)] {
            let encoded = WireWriter.varint(value)
            let reader = WireReader(encoded, limits: .init())
            XCTAssertEqual(try reader.readVarint(), value)
            XCTAssertTrue(reader.isAtEnd)
        }
    }

    func testVarintRejectsOverflowAndTruncation() {
        XCTAssertThrowsError(try WireReader(Data(repeating: 0x80, count: 11), limits: .init()).readVarint())
        XCTAssertThrowsError(try WireReader(Data([0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02]), limits: .init()).readVarint())
        XCTAssertThrowsError(try WireReader(Data([0x80]), limits: .init()).readVarint())
    }

    func testVarintAcceptsUInt64MaximumWithValidTerminatingTenthByte() throws {
        let maximum = Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01])
        let reader = WireReader(maximum, limits: .init())

        XCTAssertEqual(try reader.readVarint(), UInt64.max)
        XCTAssertTrue(reader.isAtEnd)
    }

    func testReaderRetainsRawValuesForSupportedWireTypes() throws {
        let data = Data([
            0x08, 0x96, 0x01,
            0x11, 1, 2, 3, 4, 5, 6, 7, 8,
            0x1A, 0x03, 0xAA, 0xBB, 0xCC,
            0x25, 9, 10, 11, 12,
        ])
        let reader = WireReader(data, limits: .init())

        XCTAssertEqual(try reader.readField(), .init(number: 1, wireType: 0, rawValue: Data([0x96, 0x01])))
        XCTAssertEqual(try reader.readField(), .init(number: 2, wireType: 1, rawValue: Data([1, 2, 3, 4, 5, 6, 7, 8])))
        XCTAssertEqual(try reader.readField(), .init(number: 3, wireType: 2, rawValue: Data([0xAA, 0xBB, 0xCC])))
        XCTAssertEqual(try reader.readField(), .init(number: 4, wireType: 5, rawValue: Data([9, 10, 11, 12])))
        XCTAssertNil(try reader.readField())
    }

    func testReaderRejectsInvalidTagsUnsupportedTypesAndInvalidLengths() {
        XCTAssertThrowsError(try WireReader(Data([0x00]), limits: .init()).readField())
        XCTAssertThrowsError(try WireReader(Data([0x0B]), limits: .init()).readField())
        XCTAssertThrowsError(try WireReader(Data([0x1A, 0x03, 0xAA]), limits: .init()).readField())
        XCTAssertThrowsError(try WireReader(Data([0x0A, 0x04, 0, 0, 0, 0]), limits: .init(maximumFieldBytes: 3)).readField())
    }

    func testReaderRejectsFieldNumberAboveProtobufMaximum() {
        let firstInvalidFieldKey = Data([0x80, 0x80, 0x80, 0x80, 0x10, 0x00])

        XCTAssertThrowsError(try WireReader(firstInvalidFieldKey, limits: .init()).readField())
    }

    func testWriterRejectsInvalidProtobufFieldNumbers() {
        var writer = WireWriter()

        XCTAssertThrowsError(try writer.appendVarint(fieldNumber: 0, value: 0))
        XCTAssertThrowsError(try writer.appendVarint(fieldNumber: 536_870_912, value: 0))
        XCTAssertTrue(writer.data.isEmpty)
    }

    func testWriterEnforcesAggregateAssemblyLimitForEveryWireType() throws {
        var varintWriter = WireWriter(limits: .init(maximumAssemblyBytes: 3))
        try varintWriter.appendVarint(fieldNumber: 1, value: 0)
        XCTAssertThrowsError(try varintWriter.appendVarint(fieldNumber: 1, value: 0))
        XCTAssertEqual(varintWriter.data, Data([0x08, 0x00]))

        var fixed32Writer = WireWriter(limits: .init(maximumAssemblyBytes: 4))
        XCTAssertThrowsError(try fixed32Writer.appendFixed32(fieldNumber: 1, value: Data(repeating: 0, count: 4)))
        XCTAssertTrue(fixed32Writer.data.isEmpty)

        var fixed64Writer = WireWriter(limits: .init(maximumAssemblyBytes: 8))
        XCTAssertThrowsError(try fixed64Writer.appendFixed64(fieldNumber: 1, value: Data(repeating: 0, count: 8)))
        XCTAssertTrue(fixed64Writer.data.isEmpty)

        var bytesWriter = WireWriter(limits: .init(maximumAssemblyBytes: 2))
        XCTAssertThrowsError(try bytesWriter.appendBytes(fieldNumber: 1, value: Data([0])))
        XCTAssertTrue(bytesWriter.data.isEmpty)
    }
}
