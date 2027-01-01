import Foundation

/// An answer as plain text, for Copy and VoiceOver: no citation markers, no
/// Markdown, no list of sources.
enum AnswerPlainText {
    /// - Parameter includesCollapsedRecords: Whether records behind a
    ///   "Show emails" button are part of the text: when they are open.
    static func text(
        of presentation: AnswerPresentation,
        names: ContactDirectory,
        includesCollapsedRecords: Bool
    ) -> String {
        presentation.blocks
            .map { text(of: $0, names: names, includesCollapsedRecords: includesCollapsedRecords) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    static func inline(_ markdown: String) -> String {
        let rendered = ChatMarkdownRenderer.render(markdown)
        return rendered.runs.reduce(into: "") { text, run in
            if run.link.flatMap(AnswerSourceReference.number(in:)) == nil {
                text += String(rendered[run.range].characters)
            }
        }.replacingOccurrences(of: AnswerSourceReference.space, with: "")
    }

    private static func text(
        of block: AnswerBlock,
        names: ContactDirectory,
        includesCollapsedRecords: Bool
    ) -> String {
        switch block {
        case .heading(_, let text), .paragraph(let text), .quote(let text):
            return inline(text)
        case .code(_, let text):
            return text
        case .rule:
            return ""
        case .table(let table):
            return ([table.header] + table.rows)
                .map { $0.map { inline($0).trimmingCharacters(in: .whitespaces) }.joined(separator: "\t") }.joined(separator: "\n")
        case .list(let list):
            return list.items.enumerated().map { index, item in
                let mark = list.start.map { "\($0 + index)." } ?? "-"
                let children = item.children.map {
                    text(of: $0, names: names, includesCollapsedRecords: includesCollapsedRecords)
                        .split(separator: "\n", omittingEmptySubsequences: false).map { "  \($0)" }.joined(separator: "\n")
                }
                return (["\(mark) \(inline(item.text))"] + children).joined(separator: "\n")
            }.joined(separator: "\n")
        case .records(let list):
            guard list.disclosureTitle == nil || includesCollapsedRecords else { return "" }
            let rows = list.records.map { record in
                "- " + [record.displayTitle(names: names), record.displayDetail(names: names), record.time]
                    .compactMap { $0 }.joined(separator: AnswerRecordParser.separator)
            }
            return ((list.caption.map { ["\($0):"] } ?? []) + rows).joined(separator: "\n")
        }
    }
}

extension AnswerRecord {
    func displayTitle(names: ContactDirectory) -> String {
        AnswerRecordTitle.display(title, kind: kind, names: names)
    }

    func displayDetail(names: ContactDirectory) -> String? {
        detail.map(names.replacingHandles(in:))
    }
}
