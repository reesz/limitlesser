import Foundation

/// One row of GET /debug/recordings.json — every recording on the server
/// with the user who owns it.
public struct RecordingSummary: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let createdAt: String
    public let status: String
    public let durationS: Double?
    public let userId: Int?
    public let userName: String?

    public init(
        id: String, title: String, createdAt: String, status: String,
        durationS: Double?, userId: Int?, userName: String?
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.status = status
        self.durationS = durationS
        self.userId = userId
        self.userName = userName
    }
}

public struct RecordingGroup: Equatable, Sendable, Identifiable {
    public let id: String
    public let label: String
    public let recordings: [RecordingSummary]
}

public struct ServerRecordings: Codable, Equatable, Sendable {
    public let recordings: [RecordingSummary]

    public static func decode(_ data: Data) throws -> ServerRecordings {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(ServerRecordings.self, from: data)
    }

    /// Recordings bucketed by owner. Groups keep the order in which their
    /// owner first appears in the (newest-first) list; NULL-owned legacy
    /// recordings come last as "Unassigned".
    public func grouped() -> [RecordingGroup] {
        var order: [String] = []
        var byKey: [String: (label: String, recordings: [RecordingSummary])] = [:]
        for rec in recordings {
            let key = rec.userId.map(String.init) ?? "unassigned"
            let label = rec.userName ?? rec.userId.map { "User \($0)" } ?? "Unassigned"
            if byKey[key] == nil {
                order.append(key)
                byKey[key] = (label, [])
            }
            byKey[key]?.recordings.append(rec)
        }
        if let i = order.firstIndex(of: "unassigned"), i != order.count - 1 {
            order.remove(at: i)
            order.append("unassigned")
        }
        var labelCounts: [String: Int] = [:]
        for key in order {
            if let label = byKey[key]?.label { labelCounts[label, default: 0] += 1 }
        }
        return order.compactMap { key in
            byKey[key].map { entry in
                // Two users can share a display name ("Pat" twice) — make
                // the groups tellable-apart by appending the user id.
                let label =
                    labelCounts[entry.label, default: 0] > 1 && key != "unassigned"
                    ? "\(entry.label) #\(key)" : entry.label
                return RecordingGroup(id: key, label: label, recordings: entry.recordings)
            }
        }
    }
}

/// Mirror of GET /debug/users.json, for the "who owns this recording?" prompt.
public struct ServerUsers: Codable, Equatable, Sendable {
    public struct User: Codable, Equatable, Sendable, Identifiable {
        public let id: Int
        public let displayName: String
        public let isAdmin: Int
        public let recordings: Int

        /// Users materialized from a bare key have no display name yet.
        public var label: String { displayName.isEmpty ? "User \(id)" : displayName }
    }

    public let users: [User]

    public static func decode(_ data: Data) throws -> ServerUsers {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(ServerUsers.self, from: data)
    }
}
