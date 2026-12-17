import Foundation
import Observation

enum GeneratedOutputLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case english = "en"
    case german = "de"

    var id: String {
        rawValue
    }

    func resolved(preferredLanguages: [String] = Locale.preferredLanguages) -> String {
        switch self {
        case .english:
            return "en"
        case .german:
            return "de"
        case .system:
            guard let identifier = preferredLanguages.first else { return "en" }
            return Locale(identifier: identifier).language.languageCode?.identifier == "de"
                ? "de"
                : "en"
        }
    }
}

enum TextOutputLanguage: String, CaseIterable, Identifiable, Sendable {
    case automatic
    case english = "en"
    case german = "de"

    var id: String {
        rawValue
    }

    func resolvedLocaleIdentifier(
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> String {
        switch self {
        case .english:
            return "en-US"
        case .german:
            return "de-DE"
        case .automatic:
            guard let first = preferredLanguages.first else { return "en-US" }
            return Locale(identifier: first).language.languageCode?.identifier == "de"
                ? "de-DE"
                : "en-US"
        }
    }
}

/// Server connection settings — preconfigured for the dev Mac, editable in Settings.
@Observable
final class ServerConfig: @unchecked Sendable {
    static let defaultURLString = "http://limitlesser.local:8420"

    private let defaults: UserDefaults

    /// Ordered server candidates: first is the preferred (usually the LAN
    /// address), the rest are fallbacks (e.g. a Tailscale address). The sync
    /// engine probes them in order and activates the first reachable one.
    var serverURLStrings: [String] {
        didSet { defaults.set(serverURLStrings, forKey: "serverURLs") }
    }

    /// Which candidate is currently in use (runtime state, not persisted).
    var activeServerIndex: Int = 0

    var serverURLs: [URL] {
        serverURLStrings.compactMap(URL.init(string:))
    }

    /// The URL every request uses right now.
    var baseURL: URL {
        let urls = serverURLs
        if urls.indices.contains(activeServerIndex) {
            return urls[activeServerIndex]
        }
        return urls.first ?? URL(string: Self.defaultURLString)!
    }

    /// Stable identity ("host:port") of the active server — scopes cached
    /// library mirrors so one server's recordings never surface on another.
    var activeServerKey: String {
        let url = baseURL
        let host = (url.host ?? "").lowercased()
        let port = url.port ?? (url.scheme == "https" ? 443 : 80)
        return "\(host):\(port)"
    }

    /// Replace the preferred server, keeping fallbacks.
    func setPrimary(_ url: URL) {
        var list = serverURLStrings
        if list.isEmpty {
            list = [url.absoluteString]
        } else {
            list[0] = url.absoluteString
        }
        serverURLStrings = list
        activeServerIndex = 0
    }

    func addFallback(_ url: URL) {
        guard !serverURLStrings.contains(url.absoluteString) else { return }
        serverURLStrings.append(url.absoluteString)
    }

    /// Turn loose user input ("100.101.102.103", "mac.ts.net:8420") into a
    /// server URL: prefixes http:// when no scheme is given and fills in the
    /// pipeline port 8420 when a plain-http URL has none.
    static func normalize(_ text: String) -> URL? {
        var trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let lowered = trimmed.lowercased()
        if !lowered.hasPrefix("http://"), !lowered.hasPrefix("https://") {
            trimmed = "http://" + trimmed
        }
        guard var components = URLComponents(string: trimmed),
              let host = components.host, !host.isEmpty else { return nil }
        if components.scheme == "http", components.port == nil {
            components.port = 8420
        }
        return components.url
    }

    func removeServer(at index: Int) {
        guard serverURLStrings.indices.contains(index), serverURLStrings.count > 1 else { return }
        serverURLStrings.remove(at: index)
        if activeServerIndex >= serverURLStrings.count {
            activeServerIndex = 0
        }
    }

    var languageHint: String {
        didSet { defaults.set(languageHint, forKey: "languageHint") }
    }

    var generatedOutputLanguage: GeneratedOutputLanguage {
        didSet {
            defaults.set(generatedOutputLanguage.rawValue, forKey: "generatedOutputLanguage")
        }
    }

    var liveEngine: String {
        didSet { defaults.set(liveEngine, forKey: "liveEngine") }
    }

    var textOutputLanguage: TextOutputLanguage {
        didSet { defaults.set(textOutputLanguage.rawValue, forKey: "onDeviceLocale") }
    }

    var onDeviceLocale: String {
        textOutputLanguage.resolvedLocaleIdentifier()
    }

    /// "builtin" (conversations; default) or "bluetooth" (headset, solo notes).
    var micSource: String {
        didSet { defaults.set(micSource, forKey: "micSource") }
    }

    /// Unlocks the full-artifact zip export in the share sheet.
    var developerExportEnabled: Bool {
        didSet { defaults.set(developerExportEnabled, forKey: "developerExportEnabled") }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let list = defaults.stringArray(forKey: "serverURLs"), !list.isEmpty {
            serverURLStrings = list
        } else if let legacy = defaults.string(forKey: "serverBaseURL") {
            serverURLStrings = [legacy] // migrate the single-server setting
        } else {
            serverURLStrings = [Self.defaultURLString]
        }
        languageHint = defaults.string(forKey: "languageHint") ?? "mixed"
        generatedOutputLanguage = GeneratedOutputLanguage(
            rawValue: defaults.string(forKey: "generatedOutputLanguage") ?? ""
        ) ?? .system
        liveEngine = defaults.string(forKey: "liveEngine") ?? "mac_batch"
        let persistedTextOutputLanguage: TextOutputLanguage = switch defaults
            .string(forKey: "onDeviceLocale") {
        case "de-DE", "de": .german
        case "en-US", "en": .english
        default: .automatic
        }
        textOutputLanguage = persistedTextOutputLanguage
        defaults.set(persistedTextOutputLanguage.rawValue, forKey: "onDeviceLocale")
        micSource = defaults.string(forKey: "micSource") ?? "builtin"
        developerExportEnabled = defaults.bool(forKey: "developerExportEnabled")
    }

    func wsURL(path: String) -> URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.scheme = components.scheme == "https" ? "wss" : "ws"
        components.path = path
        return components.url!
    }

    func httpURL(path: String) -> URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.path = path
        return components.url!
    }
}
