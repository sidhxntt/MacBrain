import Foundation

/// One visible block of an answer. Text is inline Markdown; a source
/// reference in it is a link with the `AnswerSourceReference` scheme.
enum AnswerBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case list(AnswerList)
    case code(language: String?, text: String)
    case table(AnswerTable)
    case quote(String)
    case rule
    case records(AnswerRecordList)
}

struct AnswerList: Equatable, Sendable {
    struct Item: Equatable, Sendable {
        let text: String
        var children: [AnswerBlock] = []
    }

    /// The first number of a numbered list; `nil` for a bulleted one.
    let start: Int?
    var items: [Item]
}

struct AnswerTable: Equatable, Sendable {
    let header: [String]
    let rows: [[String]]
}

/// The records a typed answer lists (emails, events, …), one row each.
struct AnswerRecordList: Equatable, Sendable {
    /// What the button that shows a collapsed list says ("Show emails");
    /// `nil` when the list is shown directly.
    let disclosureTitle: String?
    /// Which of the matching records are listed ("The 20 most recent").
    let caption: String?
    let records: [AnswerRecord]
}

struct AnswerRecord: Equatable, Sendable {
    let citationID: String
    let title: String
    /// Who or where: the sender, the place, the list.
    let detail: String?
    let time: String?
    let sourceType: String
    let url: URL?

    var kind: SourceConnectorKind? { SourceConnectorKind(rawValue: sourceType) }
}
