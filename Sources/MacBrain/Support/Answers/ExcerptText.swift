import Foundation

enum ExcerptText {
    /// `text` as a short excerpt: markup and blank runs removed, cut between
    /// words and never inside one.
    static func shortened(_ text: String, limit: Int) -> String {
        let lines = text
            .replacingOccurrences(of: #"<[^>\n]+>"#, with: " ", options: .regularExpression)
            .components(separatedBy: .newlines)
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty }
        let clean = lines.joined(separator: "\n")
        guard clean.count > limit else { return clean }
        let cut = clean.prefix(limit)
        let end = clean[cut.endIndex].isWhitespace ? cut.endIndex : cut.lastIndex(where: \.isWhitespace) ?? cut.endIndex
        return cut[..<end].trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)) + "…"
    }
}
