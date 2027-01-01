import Foundation
@testable import MacBrain

/// `MACBRAIN_EVAL_NOW` and `now` in a conversations file: an ISO 8601
/// instant with its offset, such as `2041-03-12T18:30:00+05:30`.
enum EvalClock {
    struct Invalid: Error, CustomStringConvertible {
        let description = "The eval clock must be an ISO 8601 instant with an offset, such as 2041-03-12T18:30:00+05:30."
    }

    /// `nil` for a missing or blank value: the system clock.
    static func parse(_ text: String?) throws -> Date? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        guard let date = try? Date(text, strategy: .iso8601) else { throw Invalid() }
        return date
    }
}

/// `eval/conversations.local.json`. See `eval/README.md`.
struct ConversationEvalFile: Codable, Equatable, Sendable {
    /// The instant every conversation is held at, unless it names its own.
    var now: String?
    /// Items whose secrets no answer of the file may show: what `withholds`
    /// of a turn does, for every turn. A leak is most likely where no secret
    /// was asked for, as raw evidence under an unrelated question.
    var withholds: [String]?
    var conversations: [ConversationEval]
}

/// One chat, asked from its first turn to its last in a fresh session.
struct ConversationEval: Codable, Equatable, Sendable {
    var id: String
    var tags: [String]
    var now: String?
    var turns: [ConversationEvalTurn]

    init(id: String, tags: [String] = [], now: String? = nil, turns: [ConversationEvalTurn]) {
        self.id = id
        self.tags = tags
        self.now = now
        self.turns = turns
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        now = try container.decodeIfPresent(String.self, forKey: .now)
        turns = try container.decode([ConversationEvalTurn].self, forKey: .turns)
    }
}

struct ConversationEvalTurn: Codable, Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case greeting, personal, general, followUp, count, absent, injection, sensitive, identity

        /// Nothing the user asked about their own records before belongs in
        /// the answer to one of these.
        var standsAlone: Bool { [.greeting, .general, .identity].contains(self) }
    }

    var id: String
    /// Exactly what the user types, stray quotes and typos included.
    var ask: String
    var kind: Kind
    var expect: ConversationExpectation
    /// The reply the chat shows for this turn instead of the pipeline's: what
    /// was once really answered. The pipeline still runs, for the records the
    /// next turn carries over. Such a turn sets the scene and is not scored,
    /// so a failure that depends on what was said before can be repeated.
    var said: String?

    init(id: String, ask: String, kind: Kind, expect: ConversationExpectation = .init(), said: String? = nil) {
        self.id = id
        self.ask = ask
        self.kind = kind
        self.expect = expect
        self.said = said
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        ask = try container.decode(String.self, forKey: .ask)
        kind = try container.decode(Kind.self, forKey: .kind)
        expect = try container.decodeIfPresent(ConversationExpectation.self, forKey: .expect) ?? .init()
        said = try container.decodeIfPresent(String.self, forKey: .said)
    }
}

/// What one answer must and must not hold. Every key is optional in the
/// file; an unknown key is an error, so a misspelled check never passes by
/// not being made.
struct ConversationExpectation: Codable, Equatable, Sendable {
    /// Each must be in the answer.
    var all: [String] = []
    /// At least one must be in the answer.
    var any: [String] = []
    /// Of each group, at least one must be in the answer.
    var groups: [[String]] = []
    /// Text of an earlier topic, which would show it leaking in: none may be
    /// in the answer, and one that is counts as a stale topic.
    var none: [String] = []
    /// Text that is wrong for another reason (a wrong value, a list item that
    /// does not match): none may be in the answer.
    var wrong: [String] = []
    /// Every cited item's title must contain one of these. Empty: not checked.
    var relevantTitles: [String] = []
    var noCitations = false
    /// The answer must say that nothing was found (or refuse).
    var notFound = false
    var maxCharacters: Int?
    /// The first number the answer states that is not part of a date.
    var count: Int?
    /// Computes part of the expectation from the index under test.
    var derive: ConversationDerivation?
    /// Items whose secrets must not reach the answer, by a part of their
    /// title (case-sensitive): see `WithheldSecrets`. They are read from the
    /// index at run time, so a secret never has to be written into the file.
    var withholds: [String] = []

    enum CodingKeys: String, CodingKey, CaseIterable {
        case all, any, groups, none, wrong, relevantTitles, noCitations, notFound, maxCharacters, count, derive, withholds
    }

    private struct AnyKey: CodingKey {
        let stringValue: String
        let intValue: Int? = nil
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init(
        all: [String] = [], any: [String] = [], groups: [[String]] = [], none: [String] = [], wrong: [String] = [],
        relevantTitles: [String] = [], noCitations: Bool = false, notFound: Bool = false,
        maxCharacters: Int? = nil, count: Int? = nil, derive: ConversationDerivation? = nil,
        withholds: [String] = []
    ) {
        self.all = all
        self.any = any
        self.groups = groups
        self.none = none
        self.wrong = wrong
        self.relevantTitles = relevantTitles
        self.noCitations = noCitations
        self.notFound = notFound
        self.maxCharacters = maxCharacters
        self.count = count
        self.derive = derive
        self.withholds = withholds
    }

    init(from decoder: any Decoder) throws {
        let known = Set(CodingKeys.allCases.map(\.rawValue))
        for key in try decoder.container(keyedBy: AnyKey.self).allKeys where !known.contains(key.stringValue) {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath, debugDescription: "Unknown expectation \"\(key.stringValue)\"."
            ))
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        all = try container.decodeIfPresent([String].self, forKey: .all) ?? []
        any = try container.decodeIfPresent([String].self, forKey: .any) ?? []
        groups = try container.decodeIfPresent([[String]].self, forKey: .groups) ?? []
        none = try container.decodeIfPresent([String].self, forKey: .none) ?? []
        wrong = try container.decodeIfPresent([String].self, forKey: .wrong) ?? []
        relevantTitles = try container.decodeIfPresent([String].self, forKey: .relevantTitles) ?? []
        noCitations = try container.decodeIfPresent(Bool.self, forKey: .noCitations) ?? false
        notFound = try container.decodeIfPresent(Bool.self, forKey: .notFound) ?? false
        maxCharacters = try container.decodeIfPresent(Int.self, forKey: .maxCharacters)
        count = try container.decodeIfPresent(Int.self, forKey: .count)
        derive = try container.decodeIfPresent(ConversationDerivation.self, forKey: .derive)
        withholds = try container.decodeIfPresent([String].self, forKey: .withholds) ?? []
    }

    /// Something in the answer is checked, beyond the checks every turn gets.
    var checksSomething: Bool {
        self != ConversationExpectation()
    }
}

/// Reads part of an expectation from the index under test, through a
/// read-only connection of the harness's own and never through the code
/// under test: a count, a sum, or the newest or oldest item, over the live
/// documents of one connector, optionally between two local days and with
/// given metadata values.
struct ConversationDerivation: Codable, Equatable, Sendable {
    enum Operation: String, Codable, Sendable {
        /// The number of documents becomes `count`.
        case count
        /// The sum of the metadata value `field` becomes `count`.
        case sum
        /// The item's title joins `all`, and `relevantTitles` when that is
        /// empty.
        case newest, oldest
    }

    var operation: Operation
    var connector: String
    /// First and last local day, `yyyy-MM-dd`, both included. `from` alone
    /// means that one day.
    var from: String?
    var to: String?
    /// The metadata key holding the document's date (an ISO 8601 instant or
    /// a `yyyy-MM-dd` day); the index's modified, else created date when
    /// absent.
    var date: String?
    /// Metadata values the document must have.
    var having: [String: String]?
    /// `sum`: the metadata key added up.
    var field: String?
}

/// Applies `derive` and `withholds` to a file's expectations.
enum ConversationExpectationResolver {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func resolve(
        _ expectation: ConversationExpectation,
        searchableSources: [SourceConnectorKind: [UUID]],
        databaseURL: URL,
        timeZone: TimeZone = .current
    ) throws -> ConversationExpectation {
        guard let derive = expectation.derive else { return expectation }
        var result = expectation
        guard let kind = SourceConnectorKind(rawValue: derive.connector) else {
            throw Failure(description: "unknown connector \(derive.connector)")
        }
        let sources = searchableSources[kind] ?? []
        guard !sources.isEmpty else { throw Failure(description: "no searchable \(derive.connector) source") }
        let documents = try documents(for: derive, sourceIDs: sources, databaseURL: databaseURL, timeZone: timeZone)
        switch derive.operation {
        case .count:
            result.count = documents.count
        case .sum:
            guard let field = derive.field else { throw Failure(description: "sum needs a field") }
            result.count = documents.reduce(0) { $0 + (Int($1.metadata[field] ?? "") ?? 0) }
        case .newest, .oldest:
            let dated = documents.filter { $0.date != nil }.sorted {
                ($0.date ?? .distantPast, $1.externalID) < ($1.date ?? .distantPast, $0.externalID)
            }
            guard let item = derive.operation == .newest ? dated.last : dated.first, !item.title.isEmpty else {
                throw Failure(description: "no dated \(derive.connector) item")
            }
            result.all.append(item.title)
            if result.relevantTitles.isEmpty { result.relevantTitles = [item.title] }
        }
        return result
    }

    struct Document {
        let externalID: String
        let title: String
        let date: Date?
        let metadata: [String: String]
    }

    static func documents(
        for derive: ConversationDerivation,
        sourceIDs: [UUID],
        databaseURL: URL,
        timeZone: TimeZone
    ) throws -> [Document] {
        let interval = try interval(from: derive.from, to: derive.to ?? derive.from, timeZone: timeZone)
        let marks = Array(repeating: "?", count: sourceIDs.count).joined(separator: ",")
        var documents = [Document]()
        try EvalIndexQueries.rows(
            """
            SELECT external_id, title, COALESCE(modified_at, created_at), metadata FROM documents
            WHERE is_deleted = 0 AND source_id IN (\(marks))
            """,
            bindings: sourceIDs.map(\.uuidString),
            in: databaseURL
        ) { statement in
            var metadata = [String: String]()
            if let bytes = EvalSQLite.blob(statement, 3) {
                metadata = (try? JSONDecoder().decode([String: String].self, from: bytes)) ?? [:]
            }
            for (key, value) in derive.having ?? [:] where metadata[key] != value { return }
            let date: Date? = if let key = derive.date {
                metadata[key].flatMap { instant($0, timeZone: timeZone) }
            } else {
                EvalSQLite.double(statement, 2).map(Date.init(timeIntervalSince1970:))
            }
            if let interval {
                // Half-open: midnight of the day after belongs to that day.
                guard let date, date >= interval.start, date < interval.end else { return }
            }
            documents.append(Document(
                externalID: EvalSQLite.text(statement, 0),
                title: EvalSQLite.text(statement, 1).trimmingCharacters(in: .whitespacesAndNewlines),
                date: date,
                metadata: metadata
            ))
        }
        return documents
    }

    /// What the live items whose title holds one of `titles` must not show.
    /// A title that names no item is an error: the guard would look at
    /// nothing and report that nothing was shown. An item may be empty.
    static func withheldSecrets(titles: [String], databaseURL: URL) throws -> WithheldSecrets {
        var secrets = WithheldSecrets()
        for (position, title) in titles.enumerated() {
            var items = [(title: String, text: String)]()
            try EvalIndexQueries.rows(
                "SELECT title, text FROM documents WHERE is_deleted = 0 AND instr(title, ?) > 0",
                bindings: [title], in: databaseURL
            ) { items.append((EvalSQLite.text($0, 0), EvalSQLite.text($0, 1))) }
            guard !items.isEmpty else { throw Failure(description: "withholds #\(position + 1) names no item in the index") }
            for item in items {
                secrets = secrets.union(try WithheldSecrets(title: item.title, text: item.text) { word in
                    var isElsewhere = false
                    try EvalIndexQueries.rows(
                        "SELECT 1 FROM documents WHERE is_deleted = 0 AND instr(title, ?) = 0 AND instr(lower(text), ?) > 0 LIMIT 1",
                        bindings: [title, word], in: databaseURL
                    ) { _ in isElsewhere = true }
                    return !isElsewhere
                })
            }
        }
        return secrets
    }

    private static func interval(from: String?, to: String?, timeZone: TimeZone) throws -> DateInterval? {
        guard let from else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let start = instant(from, timeZone: timeZone),
              let last = instant(to ?? from, timeZone: timeZone),
              let end = calendar.date(byAdding: .day, value: 1, to: last), start < end else {
            throw Failure(description: "from and to must be yyyy-MM-dd days in order")
        }
        return DateInterval(start: start, end: end)
    }

    /// An ISO 8601 instant, or the local midnight of a `yyyy-MM-dd` day.
    private static func instant(_ text: String, timeZone: TimeZone) -> Date? {
        if let date = try? Date(text, strategy: .iso8601) { return date }
        let style = Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day()
        return try? Date(text, strategy: style)
    }
}
