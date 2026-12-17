import Foundation

/// ShareDocument → structured plain text: same layout as the Markdown
/// export, without any Markdown syntax.
enum PlainTextRenderer {
    static func render(_ document: ShareDocument) -> String {
        var chunks = [document.title]
        if !document.subtitle.isEmpty {
            chunks.append(document.subtitle)
        }
        for block in document.blocks {
            switch block {
            case let .heading(_, text):
                chunks.append(text)
            case let .paragraph(speaker, text):
                chunks.append(speaker.map { "\($0): \(text)" } ?? text)
            case let .bullets(items):
                chunks.append(items.map { "• \($0)" }.joined(separator: "\n"))
            }
        }
        return chunks.joined(separator: "\n\n")
    }
}
