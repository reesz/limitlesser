import SwiftUI
import UIKit

/// Temp-file handling for share payloads (markdown, audio, zip).
enum ShareFiles {
    static func sanitizedFilename(_ title: String, fallback: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        let cleaned = title.components(separatedBy: forbidden).joined(separator: " ")
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let trimmed = String(cleaned.prefix(80)).trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? fallback : trimmed
    }

    static func shareDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("share", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func writeMarkdown(_ text: String, filename: String) throws -> URL {
        let url = try shareDirectory().appendingPathComponent("\(filename).md")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    static func cleanup() {
        guard let dir = try? shareDirectory() else { return }
        try? FileManager.default.removeItem(at: dir)
    }
}

/// Native share sheet.
struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context _: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_: UIActivityViewController, context _: Context) {}
}
