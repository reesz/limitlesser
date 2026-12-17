import Foundation
import Network
import Observation

struct DiscoveredServer: Identifiable, Equatable, Sendable {
    let name: String
    let url: URL
    var id: String {
        url.absoluteString
    }
}

/// Browses for `_limitlesser._tcp` servers on the LAN via Bonjour.
@Observable @MainActor
final class Discovery {
    private(set) var servers: [DiscoveredServer] = []
    private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(
            for: .bonjour(type: "_limitlesser._tcp", domain: nil),
            using: NWParameters()
        )
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in
                self?.resolve(results: results)
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }

    private func resolve(results: Set<NWBrowser.Result>) {
        var found: [DiscoveredServer] = []
        for result in results {
            guard case let .service(name, _, _, _) = result.endpoint else { continue }
            // Server registers as "<host>.local." — derive a stable http URL from the
            // service name convention "Limitlesser on <host>".
            let host = name
                .replacingOccurrences(of: "Limitlesser on ", with: "") // i18n-exempt: protocol string
            if let url = URL(string: "http://\(host).local:8420") {
                found.append(DiscoveredServer(name: name, url: url))
            }
        }
        servers = found.sorted { $0.name < $1.name }
    }
}
