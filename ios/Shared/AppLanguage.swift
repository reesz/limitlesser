import Foundation
import Observation
import SwiftUI

enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case english = "en"
    case german = "de"

    var id: String {
        rawValue
    }

    var title: LocalizedStringKey {
        switch self {
        case .system: "System Default"
        case .english: "English"
        case .german: "Deutsch"
        }
    }

    func resolvedLocale(deviceLocale: Locale = .autoupdatingCurrent) -> Locale {
        guard self != .system else { return deviceLocale }
        guard let region = deviceLocale.region?.identifier else {
            return Locale(identifier: rawValue)
        }
        return Locale(identifier: "\(rawValue)_\(region)")
    }
}

@Observable @MainActor
final class AppLanguagePreferences {
    static let storageKey = "app.uiLanguage"

    private let defaults: UserDefaults

    var selection: AppLanguage {
        didSet {
            defaults.set(selection.rawValue, forKey: Self.storageKey)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        selection = AppLanguage(rawValue: defaults.string(forKey: Self.storageKey) ?? "") ?? .system
    }

    var locale: Locale {
        selection.resolvedLocale()
    }
}
