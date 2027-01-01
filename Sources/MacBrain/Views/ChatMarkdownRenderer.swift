import SwiftUI

/// Renders the inline Markdown of one block. Blocks are split beforehand
/// (`AnswerBlockParser`), so line breaks inside one are kept.
enum ChatMarkdownRenderer {
    /// Links an answer may open. Its text comes from a model that reads the
    /// user's records, so no other scheme becomes clickable.
    private static let linkSchemes: Set<String> = ["http", "https", "mailto", AnswerSourceReference.scheme]

    static func render(_ source: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        var text = (try? AttributedString(markdown: source, options: options)) ?? AttributedString(source)
        // An image in an answer can come from a record someone else wrote; its
        // address is dropped, so no view can load it.
        text.imageURL = nil
        for run in text.runs {
            if let link = run.link {
                if AnswerSourceReference.number(in: link) != nil {
                    text[run.range].font = .caption2.weight(.medium).monospacedDigit()
                    text[run.range].baselineOffset = 4
                    text[run.range].foregroundColor = .secondary
                } else if !linkSchemes.contains(link.scheme?.lowercased() ?? "") {
                    text[run.range].link = nil
                }
            }
            if run.inlinePresentationIntent?.contains(.code) == true {
                text[run.range].font = .body.monospaced()
                text[run.range].backgroundColor = .primary.opacity(0.07)
            }
        }
        return text
    }
}
