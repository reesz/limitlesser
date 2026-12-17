import Foundation

public final class TemporaryDirectory {
    public let url: URL

    public init(fileManager: FileManager = .default) throws {
        url = fileManager.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}
