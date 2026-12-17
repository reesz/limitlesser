import Foundation

public struct IngestFile: Equatable, Sendable {
    public let name: String
    public let url: URL

    public init(name: String, url: URL) {
        self.name = name
        self.url = url
    }
}

public struct UploadItem: Equatable, Sendable, Identifiable {
    public enum State: Equatable, Sendable {
        case waiting
        case uploading
        case done(recordingID: String?)
        case failed(String)
    }

    public let file: IngestFile
    public var state: State

    public var id: String { file.url.absoluteString }

    public init(file: IngestFile, state: State = .waiting) {
        self.file = file
        self.state = state
    }
}

public enum IngestFlow: Equatable {
    case idle
    case choosing(files: [IngestFile], users: [ServerUsers.User])
    /// Files are being sent; items update one by one.
    case uploading([UploadItem])
    /// Every file was sent — the server is processing. Shown as a banner
    /// over the normal tabs so Status/Recordings stay reachable.
    case tracking([UploadItem])
}

/// Drives the drop-to-ingest flow. Lives outside the view so both entry
/// points — a drop on the open panel and a drop on the menu bar icon —
/// feed the same state machine.
@MainActor
public final class IngestFlowModel: ObservableObject {
    @Published public private(set) var flow: IngestFlow = .idle

    /// Performs one upload. The app wires this to ServerMonitor; tests
    /// inject a stub.
    public var uploader:
        (IngestFile, Int, String) async -> ServerMonitor.IngestResult = { file, _, _ in
            ServerMonitor.IngestResult(
                fileName: file.name, ok: false, detail: "no uploader configured",
                recordingID: nil)
        }

    public init() {}

    public nonisolated static let audioExtensions: Set<String> = [
        "wav", "mp3", "m4a", "aac", "ogg", "oga", "opus", "flac", "aiff", "aif", "caf", "mp4",
        "webm",
    ]

    public nonisolated static func audioFiles(from urls: [URL]) -> [IngestFile] {
        urls.filter { audioExtensions.contains($0.pathExtension.lowercased()) }
            .map { IngestFile(name: $0.lastPathComponent, url: $0) }
    }

    /// Filters the dropped URLs, loads the user list and shows the
    /// attribution prompt. Returns false when nothing droppable was there.
    @discardableResult
    public func begin(urls: [URL], monitor: ServerMonitor) async -> Bool {
        let files = Self.audioFiles(from: urls)
        guard !files.isEmpty else { return false }
        let users = await monitor.fetchUsers()
        present(files: files, users: users)
        return true
    }

    public func present(files: [IngestFile], users: [ServerUsers.User]) {
        flow = .choosing(files: files, users: users)
    }

    /// Uploads sequentially, publishing per-file progress, then switches to
    /// tracking so the server-side jobs stay visible.
    public func upload(files: [IngestFile], userID: Int, languageHint: String) async {
        var items = files.map { UploadItem(file: $0) }
        flow = .uploading(items)
        for index in items.indices {
            items[index].state = .uploading
            flow = .uploading(items)
            let result = await uploader(items[index].file, userID, languageHint)
            items[index].state =
                result.ok ? .done(recordingID: result.recordingID) : .failed(result.detail)
            flow = .uploading(items)
        }
        flow = .tracking(items)
    }

    /// Recording ids that made it to the server (for live job tracking).
    public nonisolated static func recordingIDs(of items: [UploadItem]) -> [String] {
        items.compactMap {
            if case .done(let id) = $0.state { return id }
            return nil
        }
    }

    public func cancel() {
        flow = .idle
    }
}
