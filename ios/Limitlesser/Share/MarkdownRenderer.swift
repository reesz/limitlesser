import Foundation

/// ShareDocument → GitHub-flavored Markdown.
enum MarkdownRenderer {
    static func render(_ document: ShareDocument) -> String {
        var chunks = ["# \(document.title)"]
        if !document.subtitle.isEmpty {
            chunks.append("_\(document.subtitle)_")
        }
        for block in document.blocks {
            switch block {
            case let .heading(level, text):
                chunks.append("\(String(repeating: "#", count: level)) \(text)")
            case let .paragraph(speaker, text):
                chunks.append(speaker.map { "**\($0):** \(text)" } ?? text)
            case let .bullets(items):
                chunks.append(items.map { "- \($0)" }.joined(separator: "\n"))
            }
        }
        return chunks.joined(separator: "\n\n") + "\n"
    }
}
