import Foundation
@testable import MacBrain

/// One entry of `eval/questions.local.json`. See `eval/README.md`.
struct EvalQuestion: Codable, Equatable, Sendable {
    enum Category: String, Codable, CaseIterable, Sendable {
        case lookup
        case structured
        case followUp
        case `public`
    }

    let id: String
    let question: String
    /// `SourceConnectorKind.rawValue`, or empty when no connector applies.
    let connector: String
    /// Case-insensitive substring of the expected document title; empty for
    /// count, capability, and public questions.
    let expectedItemTitle: String
    /// Optional. Titles of other items that hold the same answer (a mail
    /// repeating what a message said), each a case-insensitive substring of
    /// a title of any connector. Citing one counts as a citation hit, though
    /// not for `citationHitExpected`; retrieval metrics still look for
    /// `expectedItemTitle` only.
    let alternateItemTitles: [String]?
    let expectedFacts: [String]
    let category: Category
    let followUpOf: String?
    let notes: String?
    /// Computes the expected facts (and, for newest and oldest, the expected
    /// item) from the database under test instead of taking them from the
    /// file, so a count or a newest item written for one snapshot still
    /// scores correctly on a later one. See `EvalDerivedExpectation`.
    let derive: EvalDerivedExpectation?
    /// Optional. Titles (case-insensitive substrings, any connector) of
    /// every item that is about the question; `[]` when none is, as for a
    /// general question. Any other item cited or shown to the model counts
    /// as irrelevant (`EvalRelevanceScore`). Absent: not scored.
    let relevantTitles: [String]?
    /// Optional. The longest the answer may take, in milliseconds.
    let latencyBudgetMs: Int?

    init(
        id: String,
        question: String,
        connector: String,
        expectedItemTitle: String,
        alternateItemTitles: [String]? = nil,
        expectedFacts: [String],
        category: Category,
        followUpOf: String? = nil,
        notes: String? = nil,
        derive: EvalDerivedExpectation? = nil,
        relevantTitles: [String]? = nil,
        latencyBudgetMs: Int? = nil
    ) {
        self.id = id
        self.question = question
        self.connector = connector
        self.expectedItemTitle = expectedItemTitle
        self.alternateItemTitles = alternateItemTitles
        self.expectedFacts = expectedFacts
        self.category = category
        self.followUpOf = followUpOf
        self.notes = notes
        self.derive = derive
        self.relevantTitles = relevantTitles
        self.latencyBudgetMs = latencyBudgetMs
    }

    /// The same entry with the expectations `derive` computed: `facts`
    /// replace `expectedFacts`, and `itemTitle`, when given, replaces
    /// `expectedItemTitle`. `derive` is kept so the score says where the
    /// expectation came from.
    func resolved(facts: [String], itemTitle: String?) -> EvalQuestion {
        EvalQuestion(
            id: id,
            question: question,
            connector: connector,
            expectedItemTitle: itemTitle ?? expectedItemTitle,
            alternateItemTitles: alternateItemTitles,
            expectedFacts: facts,
            category: category,
            followUpOf: followUpOf,
            notes: notes,
            derive: derive,
            relevantTitles: relevantTitles,
            latencyBudgetMs: latencyBudgetMs
        )
    }

    /// The connector kind `derive` reads: its own, else the entry's.
    var deriveConnector: String {
        let own = derive?.connector?.trimmed ?? ""
        return own.isEmpty ? connector : own
    }

    /// `alternateItemTitles` without blank entries.
    var alternateTitles: [String] {
        (alternateItemTitles ?? []).filter { !$0.trimmed.isEmpty }
    }

    static let placeholder = "TODO"

    /// `followUpOf`, treating a blank value as no parent.
    var parentID: String? {
        guard let followUpOf, !followUpOf.trimmed.isEmpty else { return nil }
        return followUpOf
    }

    /// True when a field is exactly the `TODO` placeholder, a required field
    /// is blank, or a non-public entry has nothing to check (no expected
    /// title, no expected facts and no `derive`). `notes` is free text and
    /// ignored. With `derive`, the written title and facts are replaced at
    /// run time, so only their `TODO` placeholders still count.
    var isUnfilled: Bool {
        let fields = [id, question, connector, expectedItemTitle] + (alternateItemTitles ?? []) + expectedFacts
            + [followUpOf ?? ""]
            + (derive?.placeholderFields ?? [])
        if fields.contains(where: { $0.trimmed == Self.placeholder }) { return true }
        if id.trimmed.isEmpty || question.trimmed.isEmpty { return true }
        if derive != nil { return false }
        if expectedFacts.contains(where: { $0.trimmed.isEmpty }) { return true }
        return category != .public && expectedItemTitle.trimmed.isEmpty && expectedFacts.isEmpty
    }
}

/// The questions file split into the entries to run, in conversation order,
/// and the entries skipped (by ID only).
struct EvalQuestionPlan: Equatable, Sendable {
    enum SkipReason: String, Codable, Sendable {
        /// A field is `TODO` or blank, or the entry has nothing to check.
        case unfilled
        /// Unknown connector kind or duplicate ID.
        case invalid
        /// `followUpOf` names an entry that is missing, skipped, or circular.
        case unrunnableParent
        /// `derive` could not compute an expectation from the database under
        /// test (no searchable source of the kind, no dated item, or an
        /// empty value).
        case underivable
    }

    struct Conversation: Equatable, Sendable {
        /// Entries asked in order in one conversation; each entry after the
        /// first has `followUpOf` naming an earlier entry of the same chain.
        let turns: [Turn]
    }

    struct Turn: Equatable, Sendable {
        let question: EvalQuestion
        /// Index into `turns` of the turn whose conversation this one
        /// continues, or `nil` for a fresh conversation.
        let parentTurn: Int?
    }

    let conversations: [Conversation]
    let skipped: [String: SkipReason]

    var runnableCount: Int { conversations.reduce(0) { $0 + $1.turns.count } }

    static func decode(_ data: Data) throws -> [EvalQuestion] {
        try JSONDecoder().decode([EvalQuestion].self, from: data)
    }

    /// - Parameter underivable: IDs whose `derive` found nothing in the
    ///   database under test; they are skipped as `underivable`, and their
    ///   follow-ups as `unrunnableParent`.
    init(questions: [EvalQuestion], underivable: Set<String> = []) {
        var skipped = [String: SkipReason]()
        var seenIDs = Set<String>()
        var candidates = [EvalQuestion]()
        let knownConnectors = Set(SourceConnectorKind.allCases.map(\.rawValue))
        for (index, question) in questions.enumerated() {
            let key = question.id.trimmed.isEmpty ? "#\(index + 1)" : question.id
            if question.isUnfilled {
                skipped[key] = skipped[key] ?? .unfilled
            } else if !seenIDs.insert(question.id).inserted
                        || (!question.connector.isEmpty && !knownConnectors.contains(question.connector))
                        || question.derive.map({ !$0.isValid(connector: question.deriveConnector) }) == true {
                skipped[key] = .invalid
            } else if underivable.contains(question.id) {
                skipped[key] = .underivable
            } else {
                candidates.append(question)
            }
        }
        // A duplicate ID invalidates every entry using it.
        candidates.removeAll { skipped[$0.id] == .invalid }

        let children = Dictionary(grouping: candidates.filter { $0.parentID != nil }) {
            $0.parentID ?? ""
        }
        var conversations = [Conversation]()
        var placed = Set<String>()
        for root in candidates where root.parentID == nil {
            var turns = [Turn]()
            func append(_ question: EvalQuestion, parentTurn: Int?) {
                guard placed.insert(question.id).inserted else { return }
                turns.append(Turn(question: question, parentTurn: parentTurn))
                let index = turns.count - 1
                for child in children[question.id] ?? [] {
                    append(child, parentTurn: index)
                }
            }
            append(root, parentTurn: nil)
            conversations.append(Conversation(turns: turns))
        }
        for question in candidates where !placed.contains(question.id) {
            skipped[question.id] = .unrunnableParent
        }
        self.conversations = conversations
        self.skipped = skipped
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
