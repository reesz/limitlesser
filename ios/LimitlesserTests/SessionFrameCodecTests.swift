@testable import Limitlesser
import XCTest

final class SessionFrameCodecTests: XCTestCase {
    func testResumedMacSessionSendsThePositionInTheOriginalAudio() throws {
        let frame = SessionFrameCodec.encodeStart(
            liveEngine: "mac_stream", languageHint: "de", part: 2, offset: 7.5
        )
        let json = try JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any]
        XCTAssertEqual(json?["part"] as? Int, 2)
        XCTAssertEqual(json?["offset_s"] as? Double, 7.5)
        let pause = SessionFrameCodec.encodePause()
        let control = try JSONSerialization.jsonObject(with: Data(pause.utf8)) as? [String: String]
        XCTAssertEqual(control?["type"], "pause")
    }

    func testDecodeLiveSegment() {
        let text = """
        {"type":"live_segment","segment":{"id":"ls-0001","t0":1.0,"t1":2.5,\
        "text":"hallo","final":true,"conf":0.9,"engine":"mac_batch:m","ts":"2026-08-08T12:00:00"}}
        """
        guard case let .liveSegment(segment)? = SessionFrameCodec.decode(text) else {
            return XCTFail("expected liveSegment frame")
        }
        XCTAssertEqual(segment.id, "ls-0001")
        XCTAssertTrue(segment.isFinal)
    }

    func testDecodeJobAndControlFrames() {
        guard case let .job(stage, state, _)? = SessionFrameCodec.decode(
            #"{"type":"job","stage":"polish","state":"done","detail":null}"#
        ) else { return XCTFail("expected job frame") }
        XCTAssertEqual(stage, "polish")
        XCTAssertEqual(state, "done")

        XCTAssertEqual(SessionFrameCodec.decode(#"{"type":"stopped"}"#), .stopped)
        XCTAssertEqual(
            SessionFrameCodec.decode(#"{"type":"error","message":"boom"}"#), .error("boom")
        )
        XCTAssertNil(SessionFrameCodec.decode("not json"))
    }

    func testEncodeStartStopAndSegmentRoundtrip() throws {
        let start = SessionFrameCodec.encodeStart(liveEngine: "mac_batch", languageHint: "de")
        let object = try JSONSerialization.jsonObject(with: Data(start.utf8)) as? [String: Any]
        XCTAssertEqual(object?["type"] as? String, "start")
        XCTAssertEqual(object?["live_engine"] as? String, "mac_batch")

        let segment = LiveSegmentDTO(
            id: "ls-0000", t0: 0, t1: 1, text: "x", isFinal: true, conf: nil,
            engine: "on_device:de-DE", ts: "t"
        )
        let encoded = try XCTUnwrap(SessionFrameCodec.encodeLiveSegment(segment))
        guard case let .liveSegment(decoded)? = SessionFrameCodec.decode(encoded) else {
            return XCTFail("roundtrip failed")
        }
        XCTAssertEqual(decoded, segment)
    }
}
