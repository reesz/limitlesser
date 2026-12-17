import Foundation
import XCTest
@testable import PendantProtocol

final class CommandEncodingTests: XCTestCase {
    func testCommandSequenceMatchesGoldenVectors() throws {
        var encoder = CommandEncoder(messageIndex: 0, requestID: 0)
        let commands: [PendantCommand] = [
            .setCurrentTime(milliseconds: 1_750_000_000_000),
            .setMode(.liveStream),
            .setMode(.downloadFlash),
            .acknowledgeProcessedPages(upToIndex: 12_345),
            .getDeviceStatus,
            .setMode(.liveStream),
            .setMode(.recordToFlash),
        ]

        let actual = try commands.map { try encoder.encode($0).hexString }

        XCTAssertEqual(actual, GoldenEncoders.load().hexVectors)
        XCTAssertEqual(encoder.messageIndex, 7)
        XCTAssertEqual(encoder.requestID, 7)
    }

    func testMessageIndexExhaustionLeavesEncoderStateUnchanged() {
        var encoder = CommandEncoder(messageIndex: .max, requestID: 4)

        XCTAssertThrowsError(try encoder.encode(.getDeviceStatus))
        XCTAssertEqual(encoder.messageIndex, .max)
        XCTAssertEqual(encoder.requestID, 4)
    }

    func testRequestIDExhaustionLeavesEncoderStateUnchanged() {
        var encoder = CommandEncoder(messageIndex: 4, requestID: .max)

        XCTAssertThrowsError(try encoder.encode(.getDeviceStatus))
        XCTAssertEqual(encoder.messageIndex, 4)
        XCTAssertEqual(encoder.requestID, .max)
    }
}

private struct GoldenEncoders: Decodable {
    struct Vector: Decodable {
        let messageIndex: UInt64
        let requestID: UInt64
        let command: String
        let commandFields: [String: Int64]
        let hex: String
    }

    let encoders: [Vector]

    var hexVectors: [String] {
        encoders.map(\.hex)
    }

    static func load() -> GoldenEncoders {
        let testDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let fixtureURL = testDirectory
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/limitless/encoders.json")
        let data = try! Data(contentsOf: fixtureURL)
        return try! JSONDecoder().decode(GoldenEncoders.self, from: data)
    }
}

private extension Data {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
