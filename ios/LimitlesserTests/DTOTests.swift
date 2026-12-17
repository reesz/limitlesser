@testable import Limitlesser
import XCTest

/// Decode tests against fixtures exported verbatim from the real server
/// (scripts/export-api-fixtures.sh) — the wire-contract safety net.
final class DTOTests: XCTestCase {
    private func fixture(_ name: String) throws -> Data {
        let bundle = Bundle(for: DTOTests.self)
        guard let url = bundle.url(forResource: name, withExtension: "json") else {
            throw XCTSkip("fixture \(name).json missing — run scripts/export-api-fixtures.sh")
        }
        return try Data(contentsOf: url)
    }

    func testTimelineDecodes() throws {
        let timeline = try JSONDecoder().decode(TimelineDTO.self, from: fixture("timeline"))
        XCTAssertFalse(timeline.topics.isEmpty)
        XCTAssertEqual(timeline.summaryKind, "final")
        XCTAssertFalse(timeline.mergedSegments.isEmpty)
        XCTAssertFalse(timeline.blocks.isEmpty)

        let chapter = timeline.topics[0].chapters[0]
        XCTAssertEqual(chapter.title, "Edited Title")
        XCTAssertEqual(chapter.originalTitle, "Kapitel")
        XCTAssertFalse(chapter.blockIDs.isEmpty)

        let segment = timeline.liveSegments.first
        XCTAssertEqual(segment?.isFinal, true) // "final" key maps to isFinal
    }

    func testRecordingListDecodes() throws {
        let list = try JSONDecoder().decode(RecordingListDTO.self, from: fixture("recordings"))
        XCTAssertFalse(list.recordings.isEmpty)
        let rec = list.recordings[0]
        XCTAssertEqual(rec.jobsTotal, 8)
        XCTAssertEqual(rec.jobsDone, 8)
        XCTAssertEqual(rec.status, "ready")
    }

    func testRecordingWithStagesDecodes() throws {
        let rec = try JSONDecoder().decode(RecordingDTO.self, from: fixture("recording"))
        XCTAssertEqual(rec.stages?.count, 8)
        XCTAssertTrue(rec.stages?.allSatisfy { $0.state == "done" } ?? false)
    }

    func testEnginesDecodes() throws {
        let engines = try JSONDecoder().decode(EnginesDTO.self, from: fixture("engines"))
        XCTAssertEqual(engines.live, ["on_device", "mac_stream", "mac_batch"])
        XCTAssertTrue(engines.llm.ok)
    }

    func testOverviewDecodesHighlightItemsAndOriginalSummary() throws {
        let json = Data("""
        {
          "summary": "Meine Zusammenfassung.",
          "original_summary": "Generierte Zusammenfassung.",
          "highlights": ["Punkt eins"],
          "highlight_items": [
            {"id": "kp-1", "text": "Punkt eins", "original_text": "Alter Punkt"},
            {"id": "kp-2", "text": "", "original_text": "Weg damit", "deleted": true}
          ]
        }
        """.utf8)
        let overview = try JSONDecoder().decode(OverviewDTO.self, from: json)
        XCTAssertEqual(overview.originalSummary, "Generierte Zusammenfassung.")
        XCTAssertEqual(overview.keyPoints.count, 2)
        XCTAssertEqual(overview.keyPoints[1].deleted, true)

        // Legacy shape (older server) still decodes; keyPoints falls back.
        let legacy = Data(#"{"summary": "S", "highlights": ["a", "b"]}"#.utf8)
        let old = try JSONDecoder().decode(OverviewDTO.self, from: legacy)
        XCTAssertNil(old.highlightItems)
        XCTAssertEqual(old.keyPoints.map(\.id), ["kp-1", "kp-2"])

        let topic = Data(
            #"{"id":"tp-1","title":"T","original_one_liner":"Alt","one_liner":"Neu","t0":0,"t1":1,"chapters":[]}"#
                .utf8
        )
        XCTAssertEqual(try JSONDecoder().decode(TopicDTO.self, from: topic).originalOneLiner, "Alt")
    }

    func testMergedSegmentDecodesOriginalSpeaker() throws {
        let json = Data(
            #"{"id":"ms-0001","t0":0,"t1":1,"speaker":"manual-x","original_speaker":"SPEAKER_00","text":"Hallo"}"#
                .utf8
        )
        let segment = try JSONDecoder().decode(MergedSegmentDTO.self, from: json)
        XCTAssertEqual(segment.speaker, "manual-x")
        XCTAssertEqual(segment.originalSpeaker, "SPEAKER_00")

        let plain = Data(#"{"id":"ms-0002","t0":0,"t1":1,"speaker":"SPEAKER_01","text":"x"}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(MergedSegmentDTO.self, from: plain).originalSpeaker)
    }

    func testLiveSegmentEncodesFinalKey() throws {
        let segment = LiveSegmentDTO(
            id: "ls-0000", t0: 0, t1: 1, text: "x", isFinal: true, conf: 0.5,
            engine: "on_device:de-DE", ts: "2026-08-08T12:00:00"
        )
        let object = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(segment)
        ) as? [String: Any]
        XCTAssertEqual(object?["final"] as? Bool, true)
        XCTAssertNil(object?["isFinal"])
    }

    /// Real server output (fixture exported from a pipeline run over the DE
    /// podcast clip) — the wire contract test for the tree in the timeline.
    func testRealTimelineWithTreeDecodes() throws {
        let bundle = Bundle(for: DTOTests.self)
        guard let url = bundle.url(forResource: "timeline-tree", withExtension: "json") else {
            throw XCTSkip("timeline-tree fixture missing")
        }
        let timeline = try JSONDecoder().decode(TimelineDTO.self, from: Data(contentsOf: url))
        let tree = try XCTUnwrap(timeline.tree)
        XCTAssertEqual(tree.kind, "final")
        XCTAssertFalse(tree.degraded)
        XCTAssertGreaterThan(tree.nodes.count, 1)
        XCTAssertEqual(tree.nodes[0].kind, .root)
        // a continuation-merged node carries multiple chapter refs and spans
        let merged = tree.nodes.first { $0.refChapterIDs.count > 1 }
        XCTAssertNotNil(merged)
        XCTAssertEqual(merged?.refChapterIDs.count, merged?.spans.count)
        // every edge endpoint resolves to a node
        let ids = Set(tree.nodes.map(\.id))
        for edge in tree.edges {
            XCTAssertTrue(ids.contains(edge.src) && ids.contains(edge.dst))
        }
    }

    func testTreeDTODecoding() throws {
        let json = Data("""
        {"kind": "final", "degraded": false,
         "nodes": [
           {"id": "tn-root", "kind": "root", "ref_chapter_ids": [], "title": "R",
            "one_liner": "", "spans": [], "block_ids": []},
           {"id": "tn-1", "kind": "chapter", "ref_chapter_ids": ["ch-1-1", "ch-3-1"],
            "title": "Budget", "one_liner": "", "spans": [[0.0, 10.0], [60.0, 70.0]],
            "block_ids": []}
         ],
         "edges": [
           {"src": "tn-root", "dst": "tn-1", "kind": "branch", "label": "",
            "dst_recording_id": null},
           {"src": "tn-1", "dst": "tn-root", "kind": "loopback", "label": "zurück",
            "dst_recording_id": null}
         ]}
        """.utf8)
        let tree = try JSONDecoder().decode(TreeDTO.self, from: json)
        XCTAssertEqual(tree.nodes.count, 2)
        XCTAssertEqual(tree.nodes[1].refChapterIDs, ["ch-1-1", "ch-3-1"])
        XCTAssertEqual(tree.nodes[1].spans, [[0.0, 10.0], [60.0, 70.0]])
        XCTAssertEqual(tree.edges[1].kind, .loopback)
        XCTAssertEqual(tree.edges[1].label, "zurück")
    }
}
