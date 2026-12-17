import Foundation

public enum ServerEndpoints {
    public static func statsURL(base: URL) -> URL {
        base.appendingPathComponent("debug/stats.json")
    }

    public static func debugUIURL(base: URL) -> URL {
        base.appendingPathComponent("debug")
    }

    public static func recordingsURL(base: URL) -> URL {
        base.appendingPathComponent("debug/recordings.json")
    }

    public static func usersURL(base: URL) -> URL {
        base.appendingPathComponent("debug/users.json")
    }

    public static func timelineURL(base: URL, recordingID: String) -> URL {
        base.appendingPathComponent("debug/recordings/\(recordingID)/timeline")
    }

    public static func ingestURL(base: URL) -> URL {
        base.appendingPathComponent("v1/ingest")
    }

    public static func recordingOwnerURL(base: URL, recordingID: String) -> URL {
        base.appendingPathComponent("debug/recordings/\(recordingID)/owner")
    }

    public static func deleteRecordingURL(base: URL, recordingID: String) -> URL {
        base.appendingPathComponent("v1/recordings/\(recordingID)")
    }

    public static func renameUserURL(base: URL, userID: Int) -> URL {
        base.appendingPathComponent("debug/users/\(userID)/rename")
    }

    public static func deleteEmptyUsersURL(base: URL) -> URL {
        base.appendingPathComponent("debug/users/delete_empty")
    }

    public static func deleteUserURL(base: URL, userID: Int) -> URL {
        base.appendingPathComponent("debug/users/\(userID)/delete")
    }

    public static func eventsURL(base: URL) -> URL? {
        guard var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return nil
        }
        comps.scheme = comps.scheme == "https" ? "wss" : "ws"
        comps.path = "/v1/events"
        return comps.url
    }
}
