import Foundation

/// One source shown under an answer: a cited record, however many of its
/// parts the answer cites.
struct AnswerSource: Equatable, Identifiable, Sendable {
    /// Its number in the answer, from 1.
    let id: Int
    let title: String
    let sourceType: String
    let url: URL?
    let citationIDs: [String]
    /// The cited parts in the local index, when the message recorded them.
    let chunkIDs: [UUID]

    var kind: SourceConnectorKind? { SourceConnectorKind(rawValue: sourceType) }
    var sourceName: String { kind?.friendlyName ?? "On this Mac" }
    var symbolName: String { kind?.symbolName ?? "doc.text" }

    /// Whether `recordTitle`, as the index holds it, is this source's title,
    /// which leaves out the part and may name the page.
    func isTitled(_ recordTitle: String) -> Bool {
        let whole = AnswerRecordTitle.withoutPart(
            recordTitle.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        )
        return title == whole || title.hasPrefix(whole + " (page ")
    }

    /// The title as shown: contact names for numbers and addresses, and a
    /// conversation named by its person and day.
    func displayTitle(names: ContactDirectory) -> String {
        AnswerRecordTitle.display(title, kind: kind, names: names)
    }
}

extension SourceConnectorKind {
    /// What the source is called next to an answer.
    var friendlyName: String {
        switch self {
        case .appleNotes: "Apple Notes"
        case .appleMail: "Mail"
        case .calendar: "Calendar"
        case .reminders: "Reminders"
        case .contacts: "Contacts"
        case .browserProfile: "Browser"
        case .messages: "Messages"
        case .photos: "Photos"
        case .books: "Books"
        case .folder: "Files"
        case .gitRepository: "Git repository"
        }
    }
}

/// How a record's stored title is shown.
enum AnswerRecordTitle {
    private static let part = #"\s*\(part \d+\)$"#
    private static let conversation = #"^Messages with (.+) on (.+)$"#

    /// The title without the marker of which part of the record it is, so
    /// two cited parts count as one source.
    static func withoutPart(_ title: String) -> String {
        title.replacingOccurrences(of: part, with: "", options: .regularExpression)
    }

    static func display(_ title: String, kind: SourceConnectorKind?, names: ContactDirectory) -> String {
        guard kind == .messages else { return title }
        let whole = withoutPart(title)
        guard let expression = try? NSRegularExpression(pattern: conversation),
              let match = expression.firstMatch(in: whole, range: NSRange(whole.startIndex..., in: whole)),
              let person = Range(match.range(at: 1), in: whole),
              let day = Range(match.range(at: 2), in: whole)
        else { return names.replacingHandles(in: whole) }
        return "\(names.replacingHandles(in: String(whole[person]))), \(whole[day])"
    }
}
