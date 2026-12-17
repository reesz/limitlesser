import Foundation

/// One-line live status of an ingested recording, derived from the same
/// stats and recordings feeds the rest of the menu already refreshes.
public enum IngestActivity {
    public static func summary(
        recordingID: String, jobs: ServerStats.Jobs?, recordings: [RecordingGroup]
    ) -> String {
        let running = jobs?.running.filter { $0.recordingId == recordingID } ?? []
        let queued = jobs?.queued.filter { $0.recordingId == recordingID } ?? []
        if let active = running.first {
            var text = "\(active.stage) running"
            if !queued.isEmpty { text += " · \(queued.count) queued" }
            return text
        }
        if !queued.isEmpty {
            return "\(queued.count) job\(queued.count == 1 ? "" : "s") queued"
        }
        let recording = recordings.lazy.flatMap(\.recordings).first { $0.id == recordingID }
        switch recording?.status {
        case "ready": return "done"
        case "error": return "failed"
        case .some(let other): return other
        case nil: return "queued"
        }
    }
}
