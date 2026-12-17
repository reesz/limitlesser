import Foundation

/// Display formatting for server data. The server writes naive local
/// timestamps (`datetime.now().isoformat()`), so parsing must not assume UTC.
public enum Format {
    public static func recordingDate(
        _ createdAt: String, timeZone: TimeZone = .current, locale: Locale = .current
    ) -> String {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = timeZone
        parser.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        guard let date = parser.date(from: String(createdAt.prefix(19))) else {
            return String(createdAt.prefix(16)).replacingOccurrences(of: "T", with: " ")
        }
        var style = Date.FormatStyle(date: .abbreviated, time: .shortened)
            .day().month().hour().minute()
        style.locale = locale
        style.timeZone = timeZone
        return date.formatted(style)
    }

    /// `m:ss`, splitting into `h:mm:ss` from an hour up — same convention
    /// as the iOS app's session meta row.
    public static func duration(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "—" }
        let total = Int(seconds)
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
