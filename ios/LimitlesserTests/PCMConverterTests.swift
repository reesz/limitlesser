import AVFoundation
@testable import Limitlesser
import XCTest

final class PCMConverterTests: XCTestCase {
    func testConvertsSineTo16kMonoS16() throws {
        let input = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false
        ))
        let converter = try XCTUnwrap(PCMConverter(inputFormat: input))

        let frames: AVAudioFrameCount = 48000 // 1 s
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: input, frameCapacity: frames))
        buffer.frameLength = frames
        for channel in 0 ..< 2 {
            let data = try XCTUnwrap(buffer.floatChannelData?[channel])
            for i in 0 ..< Int(frames) {
                data[i] = sin(Float(i) * 2 * .pi * 440 / 48000) * 0.5
            }
        }

        let out = try XCTUnwrap(converter.convert(buffer))
        // 1 s of 16 kHz s16 mono ≈ 32000 bytes (converter may hold a few frames)
        XCTAssertGreaterThan(out.count, 30000)
        XCTAssertLessThanOrEqual(out.count, 33000)
        let nonZero = out.withUnsafeBytes { raw in
            raw.bindMemory(to: Int16.self).contains { $0 != 0 }
        }
        XCTAssertTrue(nonZero, "converted audio should not be silence")
    }

    func testFileSourceFeedsCaptureController() async throws {
        let bundle = Bundle(for: PCMConverterTests.self)
        guard let url = Bundle(for: PCMConverterTests.self).url(forResource: "de-10s", withExtension: "m4a")
            ?? Bundle.main.url(forResource: "de-10s", withExtension: "m4a") else {
            throw XCTSkip("de-10s.m4a not bundled")
        }
        _ = bundle
        let source = try FileSource(fileURL: url, pace: 20)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fileURL = dir.appendingPathComponent("out.m4a")
        let capture = AudioCaptureController(source: source, fileURL: fileURL)
        try capture.start()

        var chunks = 0
        for await _ in capture.pcm16k {
            chunks += 1
            if chunks >= 10 {
                break
            }
        }
        let written = capture.stop()
        XCTAssertGreaterThanOrEqual(chunks, 10)
        let size = (try? FileManager.default.attributesOfItem(atPath: written.path)[.size] as? Int) ?? 0
        XCTAssertGreaterThan(size, 1000, "m4a should have real audio written")
    }
}
