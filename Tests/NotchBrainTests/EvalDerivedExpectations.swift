import Foundation
import SQLite3
@testable import NotchBrain

/// How an entry's expected facts are computed from the database under test
/// (`derive` in `eval/questions.local.json`), for questions whose right
/// answer changes with the index: how many items a connector holds, and
/// which items are its newest or oldest.
///
/// A count or a newest item written down for one snapshot is wrong for the
/// next one, so such an entry would score a correct answer as wrong. With
/// `derive`, the harness reads the answer from the copy it runs on, through
/// its own read-only SQLite connection (never through the code under test),
/// just before the questions are asked:
///
/// - `count`: the live documents of every searchable source of the kind.
///   The expected fact is the number, written without grouping (`18199`).
/// - `newest`, `oldest`: the `limit` (default 1) live documents with the
///   latest or earliest date, where a document's date is its modified date,
///   else its created date, as the index stores it; undated documents are
///   left out, and equal dates are ordered by external ID. The expected facts
///   are each item's `fields` (default `title`), and the first item's title
///   becomes `expectedItemTitle`.
///
/// "Searchable" is the rule the app applies to every question: the source is
/// not waiting for permission and has a verified, searchable index.
///
/// Derived values are personal content: they stay in memory for scoring and
/// are never written to the results or the log.
struct EvalDerivedExpectation: Codable, Equatable, Sendable {
    enum Operation: String, CaseIterable, Sendable {
        case count
        case newest
        case oldest
    }

    /// `count`, `newest` or `oldest`. Kept as text so an unknown value marks
    /// the one entry `invalid` instead of failing to decode the whole file.
    let operation: String
    /// The connector kind to read; the entry's `connector` when absent.
    let connector: String?
    /// `newest` and `oldest`: how many items the answer should list (1–20).
    let limit: Int?
    /// `newest` and `oldest`: what of each item must appear in the answer:
    /// `title`, `sourceLabel`, or `metadata.<key>`. Default `["title"]`.
    let fields: [String]?

    static let maximumLimit = 20

    init(operation: String, connector: String? = nil, limit: Int? = nil, fields: [String]? = nil) {
        self.operation = operation
        self.connector = connector
        self.limit = limit
        self.fields = fields
    }

    init(_ operation: Operation, connector: String? = nil, limit: Int? = nil, fields: [String]? = nil) {
        self.init(operation: operation.rawValue, connector: connector, limit: limit, fields: fields)
    }

    var parsedOperation: Operation? { Operation(rawValue: operation) }
    var resolvedLimit: Int { limit ?? 1 }
    var resolvedFields: [String] { fields ?? ["title"] }

    /// The written values a `TODO` placeholder may stand in.
    var placeholderFields: [String] {
        [operation, connector ?? ""] + (fields ?? [])
    }

    /// The operation is known, `connector` (the kind it reads) is a known
    /// connector kind, and `limit` and `fields` are in range.
    func isValid(connector: String) -> Bool {
        guard parsedOperation != nil,
              SourceConnectorKind(rawValue: connector) != nil else { return false }
        if let limit, !(1...Self.maximumLimit).contains(limit) { return false }
        if let fields, fields.isEmpty { return false }
        return resolvedFields.allSatisfy { Field($0) != nil }
    }

    /// One value of a listed item.
    enum Field: Equatable, Sendable {
        case title
        case sourceLabel
        case metadata(String)

        init?(_ text: String) {
            switch text {
            case "title": self = .title
            case "sourceLabel": self = .sourceLabel
            default:
                let prefix = "metadata."
                guard text.hasPrefix(prefix) else { return nil }
                let key = String(text.dropFirst(prefix.count))
                guard !key.isEmpty,
                      key.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "_" }) else {
                    return nil
                }
                self = .metadata(key)
            }
        }
    }
}

/// Computes the `derive` expectations of a questions file from the working
/// copy of the database.
enum EvalExpectationDeriver {
    struct Resolution: Sendable {
        /// The questions in file order, each `derive` entry with its
        /// computed expectations.
        let questions: [EvalQuestion]
        /// IDs whose `derive` found nothing to expect.
        let underivable: Set<String>
    }

    /// One live, dated document as the derivation reads it.
    struct Item: Equatable, Sendable {
        let title: String
        let sourceLabel: String
        let metadata: [String: String]

        func value(of field: EvalDerivedExpectation.Field) -> String {
            switch field {
            case .title: title
            case .sourceLabel: sourceLabel
            case .metadata(let key): metadata[key] ?? ""
            }
        }
    }

    /// Resolves every runnable `derive` entry. Entries that are unfilled or
    /// invalid are returned unchanged: the plan skips them anyway.
    static func resolve(
        _ questions: [EvalQuestion],
        repository: LocalSourceRepository,
        databaseURL: URL
    ) async throws -> Resolution {
        guard questions.contains(where: { $0.derive != nil }) else {
            return Resolution(questions: questions, underivable: [])
        }
        let records = await repository.allRecords()
        let health = await repository.sourceHealth()
        var resolved = [EvalQuestion]()
        var underivable = Set<String>()
        for question in questions {
            guard let derive = question.derive,
                  !question.isUnfilled,
                  derive.isValid(connector: question.deriveConnector),
                  let operation = derive.parsedOperation,
                  let kind = SourceConnectorKind(rawValue: question.deriveConnector) else {
                resolved.append(question)
                continue
            }
            let sourceIDs = searchableSourceIDs(kind: kind, records: records, health: health)
            let expectation = try expectation(
                operation: operation,
                derive: derive,
                sourceIDs: sourceIDs,
                databaseURL: databaseURL
            )
            if let expectation {
                resolved.append(question.resolved(facts: expectation.facts, itemTitle: expectation.itemTitle))
            } else {
                underivable.insert(question.id)
                resolved.append(question)
            }
        }
        return Resolution(questions: resolved, underivable: underivable)
    }

    /// Sources of `kind` a question may read: not waiting for permission,
    /// with a verified, searchable index.
    static func searchableSourceIDs(
        kind: SourceConnectorKind,
        records: [ConnectorRecord],
        health: [UUID: ConnectorIndexHealth]
    ) -> [UUID] {
        records
            .filter { $0.kind == kind && $0.status != .needsAuthorization && health[$0.id]?.isSearchable == true }
            .map(\.id)
            .sorted { $0.uuidString < $1.uuidString }
    }

    /// The facts and expected item for one entry, or `nil` when there is
    /// nothing to expect: no searchable source, no dated item, or a blank
    /// value the answer could not be checked for.
    static func expectation(
        operation: EvalDerivedExpectation.Operation,
        derive: EvalDerivedExpectation,
        sourceIDs: [UUID],
        databaseURL: URL
    ) throws -> (facts: [String], itemTitle: String?)? {
        guard !sourceIDs.isEmpty else { return nil }
        switch operation {
        case .count:
            let count = try documentCount(sourceIDs: sourceIDs, in: databaseURL)
            return ([String(count)], nil)
        case .newest, .oldest:
            let items = try datedItems(
                sourceIDs: sourceIDs,
                newestFirst: operation == .newest,
                limit: derive.resolvedLimit,
                in: databaseURL
            )
            guard let first = items.first,
                  !first.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let fields = derive.resolvedFields.compactMap(EvalDerivedExpectation.Field.init)
            var facts = [String]()
            for item in items {
                for field in fields {
                    let value = item.value(of: field).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !value.isEmpty else { return nil }
                    if !facts.contains(value) { facts.append(value) }
                }
            }
            return (facts, first.title)
        }
    }

    /// Live documents of `sourceIDs`.
    static func documentCount(sourceIDs: [UUID], in databaseURL: URL) throws -> Int {
        var count = 0
        try EvalIndexQueries.rows(
            "SELECT COUNT(*) FROM documents WHERE is_deleted = 0 AND source_id IN (\(placeholders(sourceIDs.count)))",
            bindings: sourceIDs.map(\.uuidString),
            in: databaseURL
        ) { statement in
            count = Int(sqlite3_column_int64(statement, 0))
        }
        return count
    }

    /// The `limit` live documents of `sourceIDs` with the latest
    /// (`newestFirst`) or earliest date, undated documents left out, equal
    /// dates by external ID.
    static func datedItems(
        sourceIDs: [UUID],
        newestFirst: Bool,
        limit: Int,
        in databaseURL: URL
    ) throws -> [Item] {
        let direction = newestFirst ? "DESC" : "ASC"
        let bounded = min(max(limit, 1), EvalDerivedExpectation.maximumLimit)
        var items = [Item]()
        try EvalIndexQueries.rows(
            """
            SELECT title, source_label, metadata FROM documents
            WHERE is_deleted = 0 AND source_id IN (\(placeholders(sourceIDs.count)))
              AND COALESCE(modified_at, created_at) IS NOT NULL
            ORDER BY COALESCE(modified_at, created_at) \(direction), external_id ASC
            LIMIT \(bounded)
            """,
            bindings: sourceIDs.map(\.uuidString),
            in: databaseURL
        ) { statement in
            let title = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? ""
            let label = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
            var metadata = [String: String]()
            if let bytes = sqlite3_column_blob(statement, 2) {
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 2)))
                metadata = (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
            }
            items.append(Item(title: title, sourceLabel: label, metadata: metadata))
        }
        return items
    }

    private static func placeholders(_ count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ",")
    }
}
