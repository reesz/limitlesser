import AVFoundation
import Foundation
import SwiftData

/// Everything needed to reopen a take without starting another recording on the Mac.
struct RecordingSession: Codable {
    let id: String
    let startedAt: Date
    let serverKey: String?
    let languageHint: String
    let outputLanguage: String
    let localeIdentifier: String
    let liveEngine: String
    var durationS: TimeInterval = 0
    var partCount = 0
    var title: String?
    var highlightCount = 0
    var segments: [LiveSegmentDTO] = []
    var topics: [TopicDTO] = []

    var localOnly: Bool {
        serverKey == nil
    }

    func partURL(_ index: Int, in directory: URL) -> URL {
        let name = index == 0 ? id : "\(id)-part-\(index)"
        return directory.appendingPathComponent(name).appendingPathExtension("m4a")
    }

    func audioURLs(in directory: URL) -> [URL] {
        (0 ..< partCount).map { partURL($0, in: directory) }
    }
}

/// Separate from the server mirror so refreshes can neither overwrite a pause nor prune an offline draft.
@Model
final class PausedRecordingEntity {
    @Attribute(.unique) var id: String
    var startedAt: Date
    var title: String?
    var durationS: Double
    var serverKey: String?
    var snapshot: Data

    init(_ session: RecordingSession) throws {
        id = session.id
        startedAt = session.startedAt
        title = session.title
        durationS = session.durationS
        serverKey = session.serverKey
        snapshot = try JSONEncoder().encode(session)
    }
}

/// Each microphone run ends in a closed M4A. Only the final stop needs to join them.
/// Export to a fresh URL so any error leaves every input available for a retry.
enum RecordingAudio {
    static func join(_ parts: [URL]) async throws -> URL? {
        guard let first = parts.first else { return nil }
        guard parts.count > 1 else {
            guard FileManager.default.fileExists(atPath: first.path) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            return first
        }
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(
            withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
        ) else { throw CocoaError(.fileWriteUnknown) }
        for url in parts {
            let asset = AVURLAsset(url: url)
            guard let source = try await asset.loadTracks(withMediaType: .audio).first else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let range = try await source.load(.timeRange)
            try track.insertTimeRange(range, of: source, at: composition.duration)
        }
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A)
        else { throw CocoaError(.fileWriteUnknown) }
        let output = first.deletingLastPathComponent().appendingPathComponent("\(UUID()).m4a")
        do {
            try await export.export(to: output, as: .m4a)
            return output
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }
}
