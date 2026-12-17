import SwiftUI

/// Consistent per-person label colors everywhere a speaker name appears:
/// an explicit choice from the registry wins, otherwise a deterministic
/// palette pick from the speaker id (stable across launches and devices).
enum SpeakerPalette {
    static let hexes = [
        "#E4573D", "#E8A33D", "#3DA45C", "#3D9FE8",
        "#8E6CEF", "#E85DA0", "#2FBFBF", "#B0813B",
    ]

    static func defaultHex(for speakerID: String) -> String {
        var hash: UInt64 = 5381
        for byte in speakerID.utf8 {
            hash = hash &* 33 &+ UInt64(byte)
        }
        return hexes[Int(hash % UInt64(hexes.count))]
    }

    static func color(explicit: String?, speakerID: String?) -> Color? {
        if let explicit, let chosen = Color(hexString: explicit) {
            return chosen
        }
        guard let speakerID else { return nil }
        return Color(hexString: defaultHex(for: speakerID))
    }
}

extension Color {
    init?(hexString: String) {
        let trimmed = hexString.hasPrefix("#") ? String(hexString.dropFirst()) : hexString
        var value: UInt64 = 0
        guard trimmed.count == 6, Scanner(string: trimmed).scanHexInt64(&value) else {
            return nil
        }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }
}
