@testable import Limitlesser
import XCTest

final class ShareSupportTests: XCTestCase {
    func testSanitizedFilenameStripsForbiddenCharacters() {
        XCTAssertEqual(
            ShareFiles.sanitizedFilename("Q3: Plan / Review?", fallback: "rec"),
            "Q3 Plan Review"
        )
        XCTAssertEqual(ShareFiles.sanitizedFilename("///", fallback: "rec-42"), "rec-42")
        XCTAssertEqual(
            ShareFiles.sanitizedFilename(String(repeating: "a", count: 200), fallback: "r").count,
            80
        )
    }

    func testWriteMarkdownRoundtrip() throws {
        let url = try ShareFiles.writeMarkdown("# Hi\n", filename: "test-note")
        defer { ShareFiles.cleanup() }
        XCTAssertEqual(url.lastPathComponent, "test-note.md")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "# Hi\n")
    }

    func testDeveloperExportTogglePersists() throws {
        let suite = try XCTUnwrap(UserDefaults(suiteName: "share-config-tests"))
        suite.removePersistentDomain(forName: "share-config-tests")
        let config = ServerConfig(defaults: suite)
        XCTAssertFalse(config.developerExportEnabled)
        config.developerExportEnabled = true
        XCTAssertTrue(ServerConfig(defaults: suite).developerExportEnabled)
    }
}
