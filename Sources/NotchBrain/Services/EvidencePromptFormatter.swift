import Foundation

/// Renders retrieved evidence as the source blocks of the model prompt.
///
/// Each block opens with one line that puts the record's title, source type,
/// dates and people next to its citation ID, so the model can answer "when",
/// "who" and "which" from what the connector knows about the record as well
/// as from the excerpt:
///
///     BEGIN SOURCE [S1] | Title: Kitchen quote | Source type: appleMail | Sent: 2026-12-18 (Friday) 09:14 | From: Dana
///     Reference (locates the record; not an answer): message://…
///     CONTENT (the facts you must answer from)
///     …
///     END SOURCE [S1]
///
/// Everything except the excerpt is bounded, so one block adds at most
/// `PromptBudgetPolicy.maximumEvidenceBlockOverheadCharacters` to the prompt.
struct EvidencePromptFormatter: Sendable {
    /// Time zone that ISO 8601 dates are shown in.
    let timeZone: TimeZone

    static let maximumHeaderCharacters = 360
    static let maximumTitleCharacters = 100
    static let maximumSourceTypeCharacters = 32
    static let maximumDetailCharacters = 80
    static let maximumReferenceCharacters = 120

    func blocks(for evidence: [RetrievalEvidence]) -> String {
        evidence.map(block).joined(separator: "\n\n")
    }

    func block(for evidence: RetrievalEvidence) -> String {
        """
        \(header(for: evidence))
        Reference (locates the record; not an answer): \(Self.tail(of: evidence.sourcePath, limit: Self.maximumReferenceCharacters))
        CONTENT (the facts you must answer from)
        \(evidence.excerpt)
        END SOURCE [\(evidence.citationID)]
        """
    }

    /// Citation ID, title and source type, then as many record details as fit
    /// `maximumHeaderCharacters`, dates first.
    func header(for evidence: RetrievalEvidence) -> String {
        let title = Self.head(of: evidence.sourceTitle, limit: Self.maximumTitleCharacters)
        let sourceType = Self.head(of: evidence.sourceType, limit: Self.maximumSourceTypeCharacters)
        var line = "BEGIN SOURCE [\(evidence.citationID)] | Title: \(title) | Source type: \(sourceType)"
        for detail in details(for: evidence) {
            let part = " | \(detail.label): \(detail.value)"
            if line.count + part.count <= Self.maximumHeaderCharacters {
                line += part
            }
        }
        return line
    }

    /// What the record's metadata says about when, who and where, in the
    /// order it is shown. A record with no date of its own in its metadata
    /// shows the document's date as `Item date`.
    func details(for evidence: RetrievalEvidence) -> [Detail] {
        var dates = Self.dateFields.compactMap { field in
            value(of: field.key, in: evidence).map { Detail(label: field.label, value: displayDate($0)) }
        }
        if dates.isEmpty, let date = evidence.sourceDate {
            dates = [Detail(label: "Item date", value: PromptDate(date, timeZone: timeZone).dateAndTime)]
        }
        return dates + Self.recordFields.compactMap { field in
            value(of: field.key, in: evidence).map { Detail(label: field.label, value: $0) }
        }
    }

    struct Detail: Equatable, Sendable {
        let label: String
        let value: String
    }

    private func value(of key: String, in evidence: RetrievalEvidence) -> String? {
        let value = Self.head(of: evidence.metadata[key] ?? "", limit: Self.maximumDetailCharacters)
        return value.isEmpty ? nil : value
    }

    /// ISO 8601 timestamps become local date, weekday and time; any other
    /// form is shown as the connector stored it.
    private func displayDate(_ value: String) -> String {
        let parsed = (try? Date(value, strategy: .iso8601))
            ?? (try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        return parsed.map { PromptDate($0, timeZone: timeZone).dateAndTime } ?? value
    }

    /// Metadata keys that hold a date, as the connectors name them.
    private static let dateFields: [(key: String, label: String)] = [
        ("start", "Starts"),
        ("end", "Ends"),
        ("due", "Due"),
        ("completedAt", "Completed on"),
        ("sentDate", "Sent"),
        ("date", "Date"),
        ("timestamp", "Date"),
        ("modified", "Modified"),
    ]

    /// Metadata keys that say who or where, as the connectors name them.
    private static let recordFields: [(key: String, label: String)] = [
        ("sender", "From"),
        ("senderOrHandle", "From"),
        ("recipients", "To"),
        ("attendees", "Attendees"),
        ("author", "Author"),
        ("location", "Location"),
        ("calendar", "Calendar"),
        ("list", "List"),
        ("completed", "Completed"),
        ("chat", "Chat"),
        ("mailbox", "Mailbox"),
        ("folder", "Folder"),
    ]

    /// One line, at most `limit` characters, keeping the beginning.
    private static func head(of text: String, limit: Int) -> String {
        String(singleLine(text).prefix(limit))
    }

    /// One line, at most `limit` characters, keeping the end: the file name of
    /// a long path says more than its root.
    private static func tail(of text: String, limit: Int) -> String {
        let line = singleLine(text)
        return line.count <= limit ? line : "…" + line.suffix(limit - 1)
    }

    private static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
