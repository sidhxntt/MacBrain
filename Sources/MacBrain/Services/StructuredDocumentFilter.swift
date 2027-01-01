import Foundation

/// One metadata condition of a typed operation that SQLite can decide. Each
/// condition is evaluated the same way by SQLite (`sqlCondition`) and in
/// memory (`matches`), so the database-backed and in-memory repositories
/// return the same documents. Conditions SQLite cannot decide the same way
/// (names, which need Unicode folding) are `StructuredRefinement`s, applied
/// in Swift on both paths.
///
/// Dates are compared as text, which is only correct for the UTC instant form
/// every connector now writes (`2026-12-14T09:30:00Z`). A value in any other
/// form, such as a legacy locale string left from before a re-sync, never
/// matches a date condition.
enum StructuredDocumentPredicate: Equatable, Sendable {
    /// The instant under `key` is at or after `atOrAfter` and before `before`
    /// (each optional, both in the UTC instant form).
    case instant(key: String, atOrAfter: String?, before: String?)
    /// A calendar event that overlaps the bounds: an all-day event by its
    /// stored local days (`startDay` … `endDay`), a timed one by its `start`
    /// and `end` instants. Each bound is optional.
    case eventOverlaps(lower: String?, upper: String?, lowerDay: String?, upperDayExclusive: String?)
    case equals(key: String, value: String)
    /// Leaves out a repeating event's series document when the occurrence it
    /// describes has its own document (same event identifier and start).
    case notDuplicateSeries
}

/// A condition applied in Swift after the metadata conditions, on the
/// database-backed and the in-memory path alike.
enum StructuredRefinement: Equatable, Sendable {
    /// A person or folder the question named, matched by
    /// `StructuredNameMatcher` against `keys` and, whole tokens only, the
    /// title when `titleTokens` is set. Only the best-matching tier is kept.
    case names(query: String, keys: [String], titleTokens: Bool)
    /// Documents whose title holds every one of `words`, folded as
    /// `EvidencePresentation.matchKey` folds them ("flights", "Flight").
    case titleHolds(words: String)
    /// Leaves out a reminder whose `due` is a local midnight (a reminder with
    /// a date and no time) on or after `startOfToday`: due today is not
    /// overdue yet.
    case notDateOnlyFrom(startOfToday: Date, timeZone: TimeZone)
    /// Conversations in which the user wrote (`senders` includes "Me").
    case writtenByMe
    /// Mail inside the Sent mailbox (`.sent`) or outside it (`.received`),
    /// by the `mailboxKind` the Mail connector stores.
    case mailDirection(MailDirection)
}

/// The conditions, order and limit of one typed operation.
struct StructuredDocumentFilter: Equatable, Sendable {
    var predicates: [StructuredDocumentPredicate]
    var refinements: [StructuredRefinement] = []
    /// The metadata instant the results are ordered by. Documents without a
    /// UTC instant there come last.
    var orderKey: String
    var order: StructuredOrder
    /// An integer metadata value to total over every match (`messageCount`).
    var sumKey: String?
    /// Total the user's own messages (`myMessageMarker` in the text) instead
    /// of `sumKey`. The database counts them in SQL over the matches only.
    var sumsMessagesByMe = false
    /// A metadata value to count the matches by (`mediaType`), decided on
    /// the candidates' metadata on both paths.
    var breakdownKey: String?

    init(
        predicates: [StructuredDocumentPredicate],
        refinements: [StructuredRefinement] = [],
        orderKey: String,
        order: StructuredOrder,
        sumKey: String? = nil,
        sumsMessagesByMe: Bool = false,
        breakdownKey: String? = nil
    ) {
        self.predicates = predicates
        self.refinements = refinements
        self.orderKey = orderKey
        self.order = order
        self.sumKey = sumKey
        self.sumsMessagesByMe = sumsMessagesByMe
        self.breakdownKey = breakdownKey
    }

    /// How many of `documents` hold each non-empty value of `breakdownKey`.
    func breakdown(of documents: [ConnectorDocument]) -> [String: Int] {
        guard let breakdownKey else { return [:] }
        var counts: [String: Int] = [:]
        for document in documents {
            let value = (document.metadata[breakdownKey] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            counts[value, default: 0] += 1
        }
        return counts
    }

    /// Applies `refinements` to documents that passed `predicates`, in order.
    func refine(_ documents: [ConnectorDocument]) -> [ConnectorDocument] {
        var documents = documents
        for refinement in refinements {
            switch refinement {
            case let .names(query, keys, titleTokens):
                documents = StructuredNameMatcher.bestMatches(documents) { document in
                    StructuredNameMatcher.tier(
                        query: query,
                        fields: keys.map { document.metadata[$0] ?? "" },
                        exactOnlyFields: titleTokens ? [document.title] : []
                    )
                }
            case .titleHolds(let words):
                let asked = HybridEvidenceRetriever.wordKeys(of: words)
                documents = documents.filter { asked.isSubset(of: HybridEvidenceRetriever.wordKeys(of: $0.title)) }
            case let .notDateOnlyFrom(startOfToday, timeZone):
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = timeZone
                documents = documents.filter { document in
                    guard let due = ConnectorMetadataDate.instant(document.metadata["due"]) else { return true }
                    return !(due >= startOfToday && calendar.startOfDay(for: due) == due)
                }
            case .writtenByMe:
                documents = documents.filter { document in
                    (document.metadata["senders"] ?? "")
                        .split(separator: ",")
                        .contains { $0.trimmingCharacters(in: .whitespaces) == "Me" }
                }
            case .mailDirection(let direction):
                guard direction != .any else { continue }
                documents = documents.filter { document in
                    (document.metadata["mailboxKind"] == "sent") == (direction == .sent)
                }
            }
        }
        return documents
    }

    /// The total `sumKey` or `sumsMessagesByMe` asks for over `documents`,
    /// which for `sumsMessagesByMe` must hold their text (the in-memory
    /// path; the database path uses `MacBrainDatabase.messagesWrittenByMe`).
    func total(of documents: [ConnectorDocument]) -> Int? {
        if sumsMessagesByMe {
            return documents.reduce(0) { $0 + Self.messagesByMe(in: $1.text) }
        }
        return sumKey.map { key in documents.reduce(0) { $0 + (Int($1.metadata[key] ?? "") ?? 0) } }
    }

    /// What marks a message the user wrote in a conversation document: its
    /// line reads `[HH:mm] Me: …`. Both paths count occurrences of this
    /// text, the database with `replace` in SQL, so they agree; a message
    /// whose own text contains it would be counted too.
    static let myMessageMarker = "] Me: "

    /// Messages of a conversation document the user wrote.
    static func messagesByMe(in text: String) -> Int {
        text.components(separatedBy: myMessageMarker).count - 1
    }

    /// Every metadata key the filter names. A key must be letters, digits or
    /// `_`, as `MacBrainDatabase` requires of structured keys.
    var keys: [String] {
        var keys = [orderKey]
        if let sumKey { keys.append(sumKey) }
        for predicate in predicates {
            switch predicate {
            case .instant(let key, _, _), .equals(let key, _): keys.append(key)
            case .eventOverlaps, .notDuplicateSeries: keys += ["allDay", "startDay", "endDay", "start", "end", "series"]
            }
        }
        return keys
    }

    // MARK: In memory

    /// Whether `document` passes every condition. `externalIDs` holds the
    /// external IDs of the documents of `document`'s source.
    func matches(_ document: ConnectorDocument, externalIDs: Set<String>) -> Bool {
        predicates.allSatisfy { predicate in
            Self.matches(predicate, document: document, externalIDs: externalIDs)
        }
    }

    /// Orders matching documents as SQLite does.
    func sorted(_ documents: [ConnectorDocument]) -> [ConnectorDocument] {
        documents.sorted { lhs, rhs in
            let left = Self.instantValue(lhs.metadata[orderKey])
            let right = Self.instantValue(rhs.metadata[orderKey])
            switch (left, right) {
            case let (left?, right?) where left != right:
                return order == .oldestFirst ? left < right : left > right
            case (.some, nil): return true
            case (nil, .some): return false
            case (nil, nil):
                // As SQLite orders the rest: by the stored text, then ID.
                let left = lhs.metadata[orderKey] ?? "", right = rhs.metadata[orderKey] ?? ""
                if left != right { return order == .oldestFirst ? left < right : left > right }
                return lhs.externalID < rhs.externalID
            default: return lhs.externalID < rhs.externalID
            }
        }
    }

    private static func matches(
        _ predicate: StructuredDocumentPredicate,
        document: ConnectorDocument,
        externalIDs: Set<String>
    ) -> Bool {
        let metadata = document.metadata
        switch predicate {
        case let .instant(key, atOrAfter, before):
            guard let value = instantValue(metadata[key]) else { return false }
            return (atOrAfter.map { value >= $0 } ?? true) && (before.map { value < $0 } ?? true)
        case let .eventOverlaps(lower, upper, lowerDay, upperDayExclusive):
            if metadata["allDay"] == "true",
               let startDay = dayValue(metadata["startDay"]),
               let endDay = dayValue(metadata["endDay"]) {
                return (upperDayExclusive.map { startDay < $0 } ?? true)
                    && (lowerDay.map { endDay >= $0 } ?? true)
            }
            guard let start = instantValue(metadata["start"]) else { return false }
            let end = instantValue(metadata["end"])
            return (upper.map { start < $0 } ?? true)
                && (lower.map { lower in start >= lower || (end.map { $0 > lower } ?? false) } ?? true)
        case let .equals(key, value):
            return metadata[key] == value
        case .notDuplicateSeries:
            guard metadata["series"] == "true" else { return true }
            let suffix = "|series"
            guard document.externalID.hasSuffix(suffix), let start = metadata["start"] else { return true }
            let base = document.externalID.dropLast(suffix.count)
            return !externalIDs.contains("\(base)|\(start)")
        }
    }

    /// The value when it is a UTC instant (`yyyy-MM-ddTHH:mm:ssZ`), else nil.
    static func instantValue(_ value: String?) -> String? {
        guard let value, value.utf8.count == 20 else { return nil }
        let bytes = Array(value.utf8)
        for (index, byte) in bytes.enumerated() {
            switch index {
            case 4, 7: guard byte == UInt8(ascii: "-") else { return nil }
            case 10: guard byte == UInt8(ascii: "T") else { return nil }
            case 13, 16: guard byte == UInt8(ascii: ":") else { return nil }
            case 19: guard byte == UInt8(ascii: "Z") else { return nil }
            default: guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) else { return nil }
            }
        }
        return value
    }

    /// The value when it is a local day (`yyyy-MM-dd`), else nil.
    static func dayValue(_ value: String?) -> String? {
        guard let value, value.utf8.count == 10 else { return nil }
        for (index, byte) in value.utf8.enumerated() {
            if index == 4 || index == 7 {
                guard byte == UInt8(ascii: "-") else { return nil }
            } else {
                guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) else { return nil }
            }
        }
        return value
    }

    // MARK: SQLite

    static let instantPattern = "[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z"
    static let dayPattern = "[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]"

    /// The `WHERE` conditions for documents aliased `d`, with their text
    /// bindings in order. Keys must already be validated.
    func sqlConditions() -> (sql: [String], bindings: [String]) {
        var conditions: [String] = []
        var bindings: [String] = []
        for predicate in predicates {
            let (sql, values) = Self.sqlCondition(predicate)
            conditions.append(sql)
            bindings += values
        }
        return (conditions, bindings)
    }

    /// `ORDER BY` for documents aliased `d`, with its bindings.
    func sqlOrdering() -> (sql: String, bindings: [String]) {
        let direction = order == .oldestFirst ? "ASC" : "DESC"
        let field = Self.field(orderKey)
        return (
            "CASE WHEN \(field) GLOB ? THEN 0 ELSE 1 END, \(field) \(direction), d.external_id ASC",
            ["$.\(orderKey)", Self.instantPattern, "$.\(orderKey)"]
        )
    }

    /// The metadata value under a bound path, or '' when missing.
    static func field(_ key: String) -> String {
        "COALESCE(json_extract(CAST(d.metadata AS TEXT), ?), '')"
    }

    private static func sqlCondition(_ predicate: StructuredDocumentPredicate) -> (String, [String]) {
        switch predicate {
        case let .instant(key, atOrAfter, before):
            var parts = ["\(field(key)) GLOB ?"]
            var values = ["$.\(key)", instantPattern]
            if let atOrAfter {
                parts.append("\(field(key)) >= ?")
                values += ["$.\(key)", atOrAfter]
            }
            if let before {
                parts.append("\(field(key)) < ?")
                values += ["$.\(key)", before]
            }
            return ("(" + parts.joined(separator: " AND ") + ")", values)

        case let .eventOverlaps(lower, upper, lowerDay, upperDayExclusive):
            let allDay = "(\(field("allDay")) = 'true' AND \(field("startDay")) GLOB ? AND \(field("endDay")) GLOB ?)"
            let allDayValues = ["$.allDay", "$.startDay", dayPattern, "$.endDay", dayPattern]
            var dayParts = [allDay]
            var dayValues = allDayValues
            if let upperDayExclusive {
                dayParts.append("\(field("startDay")) < ?")
                dayValues += ["$.startDay", upperDayExclusive]
            }
            if let lowerDay {
                dayParts.append("\(field("endDay")) >= ?")
                dayValues += ["$.endDay", lowerDay]
            }
            var timedParts = ["NOT \(allDay)", "\(field("start")) GLOB ?"]
            var timedValues = allDayValues + ["$.start", instantPattern]
            if let upper {
                timedParts.append("\(field("start")) < ?")
                timedValues += ["$.start", upper]
            }
            if let lower {
                timedParts.append("(\(field("start")) >= ? OR (\(field("end")) GLOB ? AND \(field("end")) > ?))")
                timedValues += ["$.start", lower, "$.end", instantPattern, "$.end", lower]
            }
            return (
                "((" + dayParts.joined(separator: " AND ") + ") OR (" + timedParts.joined(separator: " AND ") + "))",
                dayValues + timedValues
            )

        case let .equals(key, value):
            return ("\(field(key)) = ?", ["$.\(key)", value])

        case .notDuplicateSeries:
            return (
                """
                NOT (\(field("series")) = 'true' AND d.external_id LIKE '%|series' AND EXISTS (
                    SELECT 1 FROM documents o
                    WHERE o.source_id = d.source_id AND o.is_deleted = 0
                      AND o.external_id = substr(d.external_id, 1, length(d.external_id) - 7) || '|' || \(field("start"))
                ))
                """,
                ["$.series", "$.start"]
            )
        }
    }
}
