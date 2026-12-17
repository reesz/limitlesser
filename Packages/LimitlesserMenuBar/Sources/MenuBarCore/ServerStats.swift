import Foundation

/// Mirror of the server's GET /debug/stats.json payload.
public struct ServerStats: Codable, Equatable, Sendable {
    public struct Job: Codable, Equatable, Sendable, Identifiable {
        public let id: Int
        public let recordingId: String
        public let recordingTitle: String
        public let stage: String
        public let startedAt: String?
    }

    public struct Jobs: Codable, Equatable, Sendable {
        public let running: [Job]
        public let queued: [Job]
        public let blocked: Int
        public let failed: Int
    }

    public let users: Int
    public let recordings: Int
    public let jobs: Jobs

    public static func decode(_ data: Data) throws -> ServerStats {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(ServerStats.self, from: data)
    }
}
