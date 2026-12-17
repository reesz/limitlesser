import Foundation
@testable import Limitlesser
import XCTest

@MainActor
final class LocalizationTests: XCTestCase {
    func testAppLanguageDefaultsInvalidStoredValueToSystemAndPersistsSelection() throws {
        let suiteName = "LocalizationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("unsupported", forKey: AppLanguagePreferences.storageKey)
        let preferences = AppLanguagePreferences(defaults: defaults)

        XCTAssertEqual(preferences.selection, .system)
        preferences.selection = .german
        XCTAssertEqual(defaults.string(forKey: AppLanguagePreferences.storageKey), "de")
    }

    func testExplicitLanguageKeepsDeviceRegionWhileChangingLanguage() {
        let german = AppLanguage.german.resolvedLocale(
            deviceLocale: Locale(identifier: "en_US")
        )
        let english = AppLanguage.english.resolvedLocale(
            deviceLocale: Locale(identifier: "de_DE")
        )

        XCTAssertEqual(german.language.languageCode?.identifier, "de")
        XCTAssertEqual(german.region?.identifier, "US")
        XCTAssertEqual(english.language.languageCode?.identifier, "en")
        XCTAssertEqual(english.region?.identifier, "DE")
    }
}
