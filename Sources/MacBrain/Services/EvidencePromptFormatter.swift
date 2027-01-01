import Foundation

/// Renders retrieved evidence as the source blocks of the model prompt.
///
/// Each block opens with one line that puts the record's title, source type,
/// dates and people next to its citation ID, so the model can answer "when",
/// "who" and "which" from what the connector knows about the record as well
/// as from the excerpt:
///
///     BEGIN SOURCE [S1] | Title: Kitchen quote | Source type: appleNotes | Last edited: 2026-12-18 (Friday) 09:14
///     Reference (not an answer): /Users/…/Kitchen quote.md
///     CONTENT
///     …
///     END SOURCE [S1]
///
/// The Reference line appears only for a reference the model can read, a
/// file path or web address; an opaque one (`message://…`, a raw record ID)
/// would only cost tokens.
///
/// Everything except the excerpt is bounded, so one block adds at most
/// `PromptBudgetPolicy.maximumEvidenceBlockOverheadCharacters` to the prompt.
struct EvidencePromptFormatter: Sendable {
    /// Time zone that dates are shown in.
    let timeZone: TimeZone
    /// `false` leaves the day a record was itself written, sent or opened
    /// (`ownDayLabels`) out of its header, for `CitationSupportCheck`.
    var showsOwnDay = true

    static let maximumHeaderCharacters = 360
    static let maximumTitleCharacters = 100
    static let maximumSourceTypeCharacters = 32
    static let maximumDetailCharacters = 80
    static let maximumSenderNameCharacters = 60
    static let maximumReferenceCharacters = 120

    func blocks(for evidence: [RetrievalEvidence]) -> String {
        let citationIDs = Set(evidence.map(\.citationID))
        return evidence.map { block(for: $0, citationIDs: citationIDs) }.joined(separator: "\n\n")
    }

    /// One source block on its own.
    func block(for evidence: RetrievalEvidence) -> String {
        block(for: evidence, citationIDs: [evidence.citationID])
    }

    /// One source block.
    ///
    /// - Parameter citationIDs: Every citation ID of the prompt the block is
    ///   part of. Where the excerpt itself contains one of them in brackets,
    ///   the brackets become parentheses, so the model cannot echo a citation
    ///   it did not take from a block's first line.
    func block(for evidence: RetrievalEvidence, citationIDs: Set<String>) -> String {
        let reference = Self.isReadableReference(evidence.sourcePath)
            ? "\(Self.referenceLabel) \(Self.field(Self.tail(of: evidence.sourcePath, limit: Self.maximumReferenceCharacters)))\n"
            : ""
        return """
        \(header(for: evidence))
        \(reference)\(Self.contentLabel)
        \(Self.quoted(evidence.excerpt, citationIDs: citationIDs))
        END SOURCE [\(evidence.citationID)]
        """
    }

    static let referenceLabel = "Reference (not an answer):"
    static let contentLabel = "CONTENT"

    /// A file path or web address. Mail, Notes, Messages and Reminders
    /// references are record IDs that say nothing to the model.
    static func isReadableReference(_ reference: String) -> Bool {
        let lowered = reference.lowercased()
        return reference.hasPrefix("/") || reference.hasPrefix("~/")
            || ["file://", "http://", "https://"].contains { lowered.hasPrefix($0) }
    }

    /// Citation ID, title and source type, then as many record details as fit
    /// `maximumHeaderCharacters`, dates first. Values never carry `[`, `]` or
    /// `|`, so a title cannot hold a citation ID or forge a field.
    func header(for evidence: RetrievalEvidence) -> String {
        let title = Self.field(Self.head(of: evidence.sourceTitle, limit: Self.maximumTitleCharacters))
        let sourceType = Self.field(Self.head(of: evidence.sourceType, limit: Self.maximumSourceTypeCharacters))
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
    /// order it is shown. A date that cannot be read is left out, never shown
    /// as stored, and a record with no readable date of its own shows the
    /// document's date as `Saved`.
    func details(for evidence: RetrievalEvidence) -> [Detail] {
        let isAllDay = evidence.metadata["allDay"] == "true"
        var dates = Self.dateFields.compactMap { field -> Detail? in
            let text = isAllDay && Self.allDayKeys.contains(field.key)
                ? allDayDate(evidence.metadata[field.key + "Day"])
                : value(of: field.key, in: evidence).flatMap { value in
                    displayDate(value)
                        ?? (Self.localTextKeys.contains(field.key) ? Self.localDateText(value) : nil)
                }
            return text.map { Detail(label: Self.label(of: field, sourceType: evidence.sourceType), value: $0) }
        }
        if dates.isEmpty, let date = evidence.sourceDate {
            dates = [Detail(label: "Saved", value: PromptDate(date, timeZone: timeZone).dateAndTime)]
        }
        let details = dates + Self.recordFields.compactMap { field in
            (field.key == "sender" ? sender(of: evidence) : value(of: field.key, in: evidence))
                .map { Detail(label: field.label, value: Self.field($0)) }
        }
        // Keys that mean the same (`sender` and `senderOrHandle`, `chatName`
        // and `chat`) show once, the first that has a value.
        var labels = Set<String>()
        return details.filter { labels.insert($0.label).inserted && (showsOwnDay || !Self.ownDayLabels.contains($0.label)) }
    }

    struct Detail: Equatable, Sendable {
        let label: String
        let value: String
    }

    private func value(of key: String, in evidence: RetrievalEvidence) -> String? {
        let value = Self.head(of: evidence.metadata[key] ?? "", limit: Self.maximumDetailCharacters)
        return value.isEmpty ? nil : value
    }

    /// Who sent a mail: the name it was sent under, with the address. The
    /// Mail connector stores them apart (`senderName`), and an address alone
    /// often does not say who it is.
    private func sender(of evidence: RetrievalEvidence) -> String? {
        guard let sender = value(of: "sender", in: evidence) else { return nil }
        let name = Self.head(of: evidence.metadata["senderName"] ?? "", limit: Self.maximumSenderNameCharacters)
        guard !name.isEmpty, !sender.localizedCaseInsensitiveContains(name) else { return sender }
        return "\(name) (\(sender))"
    }

    /// A stored date as local date, weekday and time in `timeZone`, or `nil`
    /// when it is in none of the forms the connectors store:
    ///
    /// - an ISO 8601 instant with `Z` or an offset (`2026-12-18T03:44:00Z`);
    /// - SQLite's `datetime(…, 'unixepoch')`, which is UTC without saying so
    ///   (`2026-12-18 03:44:00`);
    /// - a calendar day (`2026-12-18`), shown as that day.
    func displayDate(_ value: String) -> String? {
        if value.wholeMatch(of: Self.isoInstant) != nil {
            let instant = (try? Date(value, strategy: .iso8601))
                ?? (try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            return instant.map { PromptDate($0, timeZone: timeZone).dateAndTime }
        }
        if value.wholeMatch(of: Self.sqliteUTC) != nil {
            return (try? Date(value, strategy: Self.sqliteUTCStrategy))
                .map { PromptDate($0, timeZone: timeZone).dateAndTime }
        }
        return Self.day(value).map { "\($0.isoDate) (\($0.weekday))" }
    }

    /// The local day of an all-day event as `allDay` records store it
    /// (`startDay`, `endDay`). The day is never derived from the instant,
    /// whose UTC date can be another day.
    private func allDayDate(_ value: String?) -> String? {
        value.flatMap(Self.day).map { "\($0.isoDate) (\($0.weekday)), all day" }
    }

    /// `yyyy-MM-dd` read as a calendar day, with its weekday.
    private static func day(_ value: String) -> PromptDate? {
        guard value.wholeMatch(of: calendarDay) != nil,
              let date = try? Date(value, strategy: dayStrategy)
        else { return nil }
        let day = PromptDate(date, timeZone: utc)
        // Rejects days the parser rolls over, such as 2026-02-30.
        return day.isoDate == value ? day : nil
    }

    private static let utc = TimeZone(identifier: "UTC")!
    nonisolated(unsafe) private static let isoInstant =
        /\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:?\d{2})/
    nonisolated(unsafe) private static let sqliteUTC = /\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}/
    nonisolated(unsafe) private static let calendarDay = /\d{4}-\d{2}-\d{2}/
    private static let sqliteUTCStrategy = Date.ISO8601FormatStyle(
        dateSeparator: .dash,
        dateTimeSeparator: .space,
        timeZone: utc
    ).year().month().day().time(includingFractionalSeconds: false)
    private static let dayStrategy = Date.ISO8601FormatStyle(timeZone: utc).year().month().day()

    /// Date keys a connector may fill with the date as local text: Notes and
    /// Mail through AppleScript's `date as text`, in the user's own locale.
    private static let localTextKeys: Set<String> = ["modified", "sentDate"]

    /// `value` shown as stored, marked as local time, when it reads as a
    /// date: it names a year and has a time or a word (a month or weekday)
    /// in it. Anything else is junk and is left out.
    static func localDateText(_ value: String) -> String? {
        // A machine format that did not parse is broken, not local text.
        guard value.prefixMatch(of: /\d{4}-\d{2}-\d{2}/) == nil,
              value.firstMatch(of: /(^|\D)(19|20|21)\d{2}(\D|$)/) != nil,
              value.firstMatch(of: /\d{1,2}[:.]\d{2}|\p{L}{3,}/) != nil
        else { return nil }
        return "\(field(value)) (local time)"
    }

    /// Date keys that an all-day event (`allDay` = "true") also stores as a
    /// local day under `<key>Day`.
    private static let allDayKeys: Set<String> = ["start", "end"]

    /// A record's own day is labelled as what it is, so that the model does
    /// not take it for the day of what the record is about. `date` is the
    /// day a mail came, a chat was written or a commit was made.
    private static func label(of field: (key: String, label: String), sourceType: String) -> String {
        guard field.key == "date" else { return field.label }
        return switch SourceConnectorKind(rawValue: sourceType) {
        case .appleMail: "Received"
        case .messages: "Sent"
        default: field.label
        }
    }

    private static let ownDayLabels: Set<String> = ["Sent", "Received", "Until", "Visited", "Last edited", "Saved"]

    /// Metadata keys that hold a date, as the connectors name them.
    private static let dateFields: [(key: String, label: String)] = [
        ("start", "Starts"),
        ("end", "Ends"),
        ("due", "Due"),
        ("completedAt", "Completed on"),
        ("sentDate", "Sent"),
        ("date", "Date"),
        ("endDate", "Until"),
        ("timestamp", "Visited"),
        ("modified", "Last edited"),
    ]

    /// Metadata keys that say who or where, as the connectors name them.
    private static let recordFields: [(key: String, label: String)] = [
        ("sender", "From"),
        ("senderOrHandle", "From"),
        ("participants", "Participants"),
        ("recipients", "To"),
        ("attendees", "Attendees"),
        ("author", "Author"),
        ("location", "Location"),
        ("calendar", "Calendar"),
        ("list", "List"),
        ("completed", "Completed"),
        ("chatName", "Chat"),
        ("chat", "Chat"),
        ("mailbox", "Mailbox"),
        ("folder", "Folder"),
    ]

    /// How many Unicode scalars a header value may hold for each character of
    /// its limit. One character can carry thousands of accents, so a limit in
    /// characters alone bounds nothing.
    static let maximumScalarsPerCharacter = 4

    /// One line, at most `limit` characters, keeping the beginning.
    private static func head(of text: String, limit: Int) -> String {
        let scalars = singleLine(text).prefix(limit).unicodeScalars
        return String(String.UnicodeScalarView(scalars.prefix(limit * maximumScalarsPerCharacter)))
    }

    /// One line, at most `limit` characters, keeping the end: the file name of
    /// a long path says more than its root.
    private static func tail(of text: String, limit: Int) -> String {
        let line = singleLine(text)
        let end = line.count <= limit ? line : "…" + line.suffix(limit - 1)
        return String(String.UnicodeScalarView(end.unicodeScalars.suffix(limit * maximumScalarsPerCharacter)))
    }

    /// A header value that cannot open or close a citation ID or start a
    /// new header field.
    private static func field(_ text: String) -> String {
        replacingScalars(of: neutralizingDelimiters(in: maskingSecrets(in: text))) { scalar in
            switch scalar {
            case "[": "("
            case "]": ")"
            case "|": "/"
            default: scalar
            }
        }
    }

    /// `excerpt` with every bracketed citation ID of `citationIDs` put in
    /// parentheses instead. Other bracketed text is left alone.
    static func neutralizingCitations(in excerpt: String, citationIDs: Set<String>) -> String {
        guard excerpt.unicodeScalars.contains("[") else { return excerpt }
        return excerpt.replacing(citationPattern) { match in
            let id = String(match.output.1)
            return citationIDs.contains(id) ? "(\(id))" : String(match.output.0)
        }
    }

    /// `excerpt` as a block's content: secrets masked, and nothing in it that
    /// reads as a block line, a chat-template token or a citation.
    static func quoted(_ excerpt: String, citationIDs: Set<String>) -> String {
        neutralizingCitations(
            in: neutralizingDelimiters(in: maskingSecrets(in: excerpt)),
            citationIDs: citationIDs
        )
    }

    /// An earlier message as the model sees it again. An answer may repeat
    /// what a record says, so the rules for an excerpt hold for it: secrets
    /// masked, no block line, no chat-template token. It loses its citation
    /// markers too: its IDs named that turn's source blocks, and the model
    /// would copy one into this answer (handoff 9.1).
    static func historyText(of message: ChatMessage) -> String {
        guard message.role == .assistant else { return neutralizingDelimiters(in: message.text) }
        // Twice: hidden characters can hide a marker, and a removed marker
        // can join the halves of a token.
        let uncited = CitationValidator.removingCitationMarkers(from: neutralizingDelimiters(in: message.text))
        return neutralizingDelimiters(in: SecretRedactor.redact(uncited))
    }

    /// `text` in which nothing opens or closes a source block, and no
    /// chat-template token survives, however it is spaced, cased or split
    /// by invisible characters or accents.
    static func neutralizingDelimiters(in text: String) -> String {
        PromptDelimiterScanner.neutralized(HiddenCharacters.removed(from: text))
    }

    /// Secrets are looked for in the text as the model will read it: a
    /// zero-width space inside `password` would hide the label from the rule
    /// and be gone again from the prompt.
    private static func maskingSecrets(in text: String) -> String {
        SecretRedactor.redact(HiddenCharacters.removed(from: text))
    }

    private static func replacingScalars(
        of text: some StringProtocol,
        _ replacement: (Unicode.Scalar) -> Unicode.Scalar
    ) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map(replacement)))
    }

    nonisolated(unsafe) private static let citationPattern =
        /\[([A-Za-z]\d+)\]/.matchingSemantics(.unicodeScalar)

    private static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
