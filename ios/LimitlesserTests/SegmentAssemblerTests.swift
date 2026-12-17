@testable import Limitlesser
import XCTest

final class SegmentAssemblerTests: XCTestCase {
    func testVolatileUpdatesReplaceThenFinalizeFreezes() {
        var assembler = SegmentAssembler(engineTag: "on_device:de-DE")

        let v1 = assembler.volatileUpdate(text: "hal", t0: 0, t1: 0.4, conf: nil)
        let v2 = assembler.volatileUpdate(text: "hallo", t0: 0, t1: 0.8, conf: nil)
        XCTAssertEqual(v1.id, v2.id)
        XCTAssertEqual(assembler.segments.count, 1)
        XCTAssertFalse(assembler.segments[0].isFinal)

        let final1 = assembler.finalize(text: "hallo welt", t0: 0, t1: 1.2, conf: nil)
        XCTAssertEqual(final1.id, v1.id)
        XCTAssertTrue(assembler.segments[0].isFinal)

        let v3 = assembler.volatileUpdate(text: "wie", t0: 1.5, t1: 1.9, conf: nil)
        XCTAssertNotEqual(v3.id, final1.id)
        XCTAssertEqual(assembler.segments.count, 2)

        _ = assembler.finalize(text: "wie geht's", t0: 1.5, t1: 2.4, conf: nil)
        XCTAssertEqual(assembler.finalSegments.count, 2)
    }

    func testMergeRemoteReplacesVolatileNotFinal() {
        var assembler = SegmentAssembler(engineTag: "mac_stream:x")
        let volatileRemote = LiveSegmentDTO(
            id: "ls-0000", t0: 0, t1: 1, text: "draft", isFinal: false, conf: nil,
            engine: "mac_stream:x", ts: "t"
        )
        assembler.merge(remote: volatileRemote)
        var final = volatileRemote
        final.isFinal = true
        final.text = "solid"
        assembler.merge(remote: final)
        XCTAssertEqual(assembler.segments[0].text, "solid")

        var late = final
        late.text = "should not overwrite"
        assembler.merge(remote: late)
        XCTAssertEqual(assembler.segments[0].text, "solid") // finals are frozen
    }
}
