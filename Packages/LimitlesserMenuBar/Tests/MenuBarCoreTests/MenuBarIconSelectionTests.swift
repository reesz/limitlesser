import MenuBarCore
import XCTest

final class MenuBarIconSelectionTests: XCTestCase {
    @MainActor
    func testSelectionSurvivesRelaunchAndCanReturnToSpool() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let selection = MenuBarIconSelection(defaults: defaults)
        XCTAssertEqual(selection.icon, .spool)
        selection.icon = .lucid
        let restored = MenuBarIconSelection(defaults: defaults)
        XCTAssertEqual(restored.icon, .lucid)
        restored.icon = .spool
        XCTAssertEqual(MenuBarIconSelection(defaults: defaults).icon, .spool)
    }
}
