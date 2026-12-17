import Foundation
import Security

/// The anonymous account identity: a random 256-bit key minted on first use and
/// kept in the iCloud-synced Keychain, so every device on the same iCloud
/// account presents the same identity to the server. The key never leaves the
/// Keychain except as the Authorization header; the server stores only a hash.
enum AccountKey {
    private static let service = "org.example.limitlesser"
    private static let account = "account-key"
    private static let lock = NSLock()
    /// Guarded by `lock`, not by the compiler — matches the pattern already
    /// used in this codebase (e.g. RecordingCoordinator, OnDeviceEngine) for
    /// state whose safety is externally synchronized.
    private nonisolated(unsafe) static var cached: String?

    static var token: String {
        lock.lock()
        defer { lock.unlock() }
        if let cached {
            return cached
        }
        let token = read() ?? persist(generate())
        cached = token
        return token
    }

    static func generate() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
        let body = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "llk_\(body)"
    }

    private static func read() -> String? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecAttrSynchronizable: kSecAttrSynchronizableAny,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let token = String(data: data, encoding: .utf8),
              token.hasPrefix("llk_") else { return nil }
        return token
    }

    private static func persist(_ token: String) -> String {
        let attrs: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecAttrSynchronizable: true,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock,
            kSecValueData: Data(token.utf8),
        ]
        let status = SecItemAdd(attrs as CFDictionary, nil)
        if status == errSecDuplicateItem, let existing = read() {
            return existing // lost a first-launch race with another thread/process
        }
        return token
    }
}
