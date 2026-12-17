import Foundation
@testable import PendantCapture
import PendantProtocol
import TestSupport
import XCTest

final class PendantRecordingArtifactWriterTests: XCTestCase {
    func testAudioEncoderReturnsDeterministicOggAndRecordingMetadata() throws {
        let recording = try XCTUnwrap(RecordingSessionExtractor().extract(capture(pages: [
            page(4, frames: [0x31, 0x32]),
        ])).first)

        let first = try PendantRecordingAudioEncoder().encode(recording)
        let second = try PendantRecordingAudioEncoder().encode(recording)

        XCTAssertEqual(first.sourceKey, recording.sourceKey)
        XCTAssertEqual(first.packetCount, 2)
        XCTAssertEqual(first.durationMilliseconds, 40)
        XCTAssertEqual(first.recordedAtMilliseconds, recording.recordedAtMilliseconds)
        XCTAssertEqual(first.oggOpus.prefix(4), Data("OggS".utf8))
        XCTAssertEqual(first.audioSHA256, Digest.sha256(first.oggOpus).hexString)
        XCTAssertEqual(second.oggOpus, first.oggOpus)
        XCTAssertEqual(second.audioSHA256, first.audioSHA256)
    }

    func testHighlightsFlowThroughEncoderWithoutChangingAudioIdentity() throws {
        let marker = try buttonEvent(pageIndex: 4, frameOffset: 1)
        let plain = try XCTUnwrap(RecordingSessionExtractor().extract(capture(pages: [
            page(4, frames: [0x31, 0x32]),
        ])).first)
        let marked = try XCTUnwrap(RecordingSessionExtractor().extract(capture(pages: [
            page(4, frames: [0x31, 0x32], buttonEvents: [marker]),
        ])).first)

        let plainEncoded = try PendantRecordingAudioEncoder().encode(plain)
        let markedEncoded = try PendantRecordingAudioEncoder().encode(marked)

        XCTAssertEqual(marked.sourceKey, plain.sourceKey)
        XCTAssertEqual(markedEncoded.sourceKey, plainEncoded.sourceKey)
        XCTAssertEqual(markedEncoded.oggOpus, plainEncoded.oggOpus)
        XCTAssertEqual(markedEncoded.audioSHA256, plainEncoded.audioSHA256)
        XCTAssertEqual(markedEncoded.highlights, marked.highlights)
        XCTAssertEqual(markedEncoded.highlights.map(\.timeMilliseconds), [20])
    }

    func testArtifactManifestCarriesHighlightsAndLegacyManifestDecodesMissingArrayAsEmpty() throws {
        let marker = try buttonEvent(pageIndex: 5, frameOffset: 1)
        let recording = try XCTUnwrap(RecordingSessionExtractor().extract(capture(pages: [
            page(5, frames: [0x41, 0x42], buttonEvents: [marker]),
        ])).first)
        let temporary = try TemporaryDirectory()
        let output = temporary.url.appendingPathComponent("highlighted", isDirectory: true)

        let artifact = try XCTUnwrap(PendantRecordingArtifactWriter().write([recording], to: output).first)

        XCTAssertEqual(artifact.highlights, recording.highlights)
        let manifest = try Data(contentsOf: output.appendingPathComponent("recordings.json"))
        XCTAssertEqual(try JSONDecoder().decode([PendantRecordingArtifact].self, from: manifest)[0].highlights, recording.highlights)

        let legacy = Data("""
        [{"sourceKey":"legacy","relativeAudioPath":"recording-0001.ogg","audioSHA256":"digest","packetCount":1,"durationMilliseconds":20,"firstPage":1,"lastPage":1,"warnings":[]}]
        """.utf8)
        XCTAssertEqual(try JSONDecoder().decode([PendantRecordingArtifact].self, from: legacy)[0].highlights, [])
    }

    func testPublishesDeterministicOggFilesAndMatchingManifestAsOneDirectory() throws {
        let temporary = try TemporaryDirectory()
        let output = temporary.url.appendingPathComponent("published", isDirectory: true)
        let recordings = try RecordingSessionExtractor().extract(capture(pages: [
            page(1, frames: [1, 2], boundaries: [
                .init(kind: .startRecording, frameOffset: 0),
                .init(kind: .stopRecording, frameOffset: 1),
                .init(kind: .startRecording, frameOffset: 1),
                .init(kind: .stopRecording, frameOffset: 2),
            ]),
        ]))

        let artifacts = try PendantRecordingArtifactWriter().write(recordings, to: output)

        XCTAssertEqual(artifacts.count, 2)
        XCTAssertEqual(artifacts.map(\.relativeAudioPath), ["recording-0001.ogg", "recording-0002.ogg"])
        XCTAssertEqual(artifacts.map(\.packetCount), [1, 1])
        XCTAssertEqual(artifacts.map(\.durationMilliseconds), [20, 20])
        XCTAssertEqual(artifacts.map(\.firstPage), [1, 1])
        XCTAssertEqual(artifacts.map(\.lastPage), [1, 1])
        for artifact in artifacts {
            let audio = output.appendingPathComponent(artifact.relativeAudioPath)
            XCTAssertEqual(try Data(contentsOf: audio).prefix(4), Data("OggS".utf8))
            XCTAssertEqual(try Digest.sha256(contentsOf: audio).hexString, artifact.audioSHA256)
        }
        let manifest = try Data(contentsOf: output.appendingPathComponent("recordings.json"))
        XCTAssertEqual(try PendantRecordingArtifactWriter.encodeManifest(artifacts), manifest)
        XCTAssertEqual(try JSONDecoder().decode([PendantRecordingArtifact].self, from: manifest), artifacts)
    }

    func testEmptyInputPublishesOnlyEmptyManifestAndNeverAnEmptyOgg() throws {
        let temporary = try TemporaryDirectory()
        let output = temporary.url.appendingPathComponent("empty", isDirectory: true)

        let artifacts = try PendantRecordingArtifactWriter().write([], to: output)

        XCTAssertEqual(artifacts, [])
        XCTAssertEqual(
            try Data(contentsOf: output.appendingPathComponent("recordings.json")),
            Data("[]\n".utf8)
        )
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), ["recordings.json"])
    }

    func testExclusivePublicationLeavesExistingDestinationUntouched() throws {
        let temporary = try TemporaryDirectory()
        let output = temporary.url.appendingPathComponent("existing", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let sentinel = output.appendingPathComponent("sentinel")
        try Data("keep".utf8).write(to: sentinel)
        let recordings = try RecordingSessionExtractor().extract(capture(pages: [page(1, frames: [1])]))

        XCTAssertThrowsError(try PendantRecordingArtifactWriter().write(recordings, to: output)) {
            XCTAssertEqual($0 as? PendantRecordingArtifactWriterError, .destinationAlreadyExists(output))
        }
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("keep".utf8))
    }

    func testUnrelatedStagingDirectoryCannotBlockPublication() throws {
        let temporary = try TemporaryDirectory()
        let output = temporary.url.appendingPathComponent("published", isDirectory: true)
        let unrelated = temporary.url.appendingPathComponent(
            ".(outputDirectory.lastPathComponent).(UUID().uuidString).partial",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: false)
        let sentinel = unrelated.appendingPathComponent("sentinel")
        try Data("unrelated".utf8).write(to: sentinel)

        let artifacts = try PendantRecordingArtifactWriter().write([], to: output)

        XCTAssertEqual(artifacts, [])
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("unrelated".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
    }

    private func capture(pages: [VerifiedFlashPage]) -> VerifiedFlashCapture {
        VerifiedFlashCapture(
            manifest: CaptureManifest(
                completionState: .clean,
                createdAt: Date(timeIntervalSince1970: 0),
                closedAt: Date(timeIntervalSince1970: 1),
                metadata: CaptureMetadata(
                    peripheralIdentifier: UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF"),
                    expectedStorageSession: 7
                )
            ),
            pages: pages
        )
    }

    private func page(
        _ index: Int,
        frames bytes: [UInt8],
        boundaries: [RecordingBoundary] = [],
        buttonEvents: [VerifiedPendantButtonEvent] = []
    ) -> VerifiedFlashPage {
        VerifiedFlashPage(
            key: PageKey(session: 7, index: index),
            timestampMilliseconds: Int64(index),
            boundaries: boundaries,
            opusPackets: bytes.map { Data([0xF8, $0]) },
            rawPageDigest: Digest.sha256(Data([UInt8(index)])),
            buttonEvents: buttonEvents
        )
    }

    private func buttonEvent(pageIndex: Int, frameOffset: Int) throws -> VerifiedPendantButtonEvent {
        try VerifiedPendantButtonEvent(
            captureIdentity: .peripheralUUID(
                UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!
            ),
            storageSession: 7,
            kind: .shortPress,
            eventOrdinal: 29,
            deviceTimestampMilliseconds: 1_700_000_000_123,
            envelopeDigest: Digest.sha256(Data([0x29])),
            evidenceLocations: [
                .init(
                    pageKey: PageKey(session: 7, index: pageIndex),
                    pageDigest: Digest.sha256(Data([UInt8(pageIndex)])),
                    wrapperOrdinal: 0,
                    frameOffset: frameOffset
                ),
            ]
        )
    }
}
