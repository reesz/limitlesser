@testable import Limitlesser
import UIKit
import XCTest

final class ShareRenderersTests: XCTestCase {
    private let doc = ShareDocument(
        title: "Standup",
        subtitle: "Aug 9, 2026 · 2:05",
        blocks: [
            .heading(level: 2, text: "Summary"),
            .paragraph(speaker: nil, text: "Quick sync."),
            .heading(level: 2, text: "Key Points"),
            .bullets(["One", "Two"]),
            .heading(level: 3, text: "Kickoff — 0:00–1:00"),
            .paragraph(speaker: "Alex", text: "Hello."),
            .paragraph(speaker: nil, text: "Right."),
        ]
    )

    func testMarkdownRendering() {
        XCTAssertEqual(MarkdownRenderer.render(doc), """
        # Standup

        _Aug 9, 2026 · 2:05_

        ## Summary

        Quick sync.

        ## Key Points

        - One
        - Two

        ### Kickoff — 0:00–1:00

        **Alex:** Hello.

        Right.

        """)
    }

    func testPlainTextRendering() {
        XCTAssertEqual(PlainTextRenderer.render(doc), """
        Standup

        Aug 9, 2026 · 2:05

        Summary

        Quick sync.

        Key Points

        • One
        • Two

        Kickoff — 0:00–1:00

        Alex: Hello.

        Right.
        """)
    }

    func testHierarchyRendersTopicAndChapterLevelsInMarkdownAndPlainText() {
        let hierarchy = ShareDocument(
            title: "Standup",
            subtitle: "Aug 9, 2026 · 2:05",
            blocks: [
                .heading(level: 2, text: "Weekly Sync"),
                .paragraph(speaker: nil, text: "Weekly status and decisions."),
                .heading(level: 3, text: "Kickoff"),
                .paragraph(speaker: nil, text: "Opened the meeting."),
            ]
        )

        let markdown = MarkdownRenderer.render(hierarchy)
        XCTAssertTrue(markdown.contains("## Weekly Sync"))
        XCTAssertTrue(markdown.contains("### Kickoff"))
        XCTAssertTrue(markdown.contains("Weekly status and decisions."))
        XCTAssertTrue(markdown.contains("Opened the meeting."))

        let plainText = PlainTextRenderer.render(hierarchy)
        XCTAssertTrue(plainText.contains("Weekly Sync"))
        XCTAssertTrue(plainText.contains("Kickoff"))
        XCTAssertTrue(plainText.contains("Weekly status and decisions."))
        XCTAssertTrue(plainText.contains("Opened the meeting."))
    }
}
