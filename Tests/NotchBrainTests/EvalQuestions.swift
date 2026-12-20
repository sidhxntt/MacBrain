import Foundation
@testable import NotchBrain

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
    let expectedFacts: [String]
    let category: Category
    let followUpOf: String?
    let notes: String?

    init(
        id: String,
        question: String,
        connector: String,
        expectedItemTitle: String,
        expectedFacts: [String],
        category: Category,
        followUpOf: String? = nil,
        notes: String? = nil
    ) {
        self.id = id
        self.question = question
        self.connector = connector
        self.expectedItemTitle = expectedItemTitle
        self.expectedFacts = expectedFacts
        self.category = category
        self.followUpOf = followUpOf
        self.notes = notes
    }

    static let placeholder = "TODO"

    /// `followUpOf`, treating a blank value as no parent.
    var parentID: String? {
        guard let followUpOf, !followUpOf.trimmed.isEmpty else { return nil }
        return followUpOf
    }

    /// True when a field is exactly the `TODO` placeholder, a required field
    /// is blank, or a non-public entry has nothing to check (no expected
    /// title and no expected facts). `notes` is free text and ignored.
    var isUnfilled: Bool {
        let fields = [id, question, connector, expectedItemTitle] + expectedFacts + [followUpOf ?? ""]
        if fields.contains(where: { $0.trimmed == Self.placeholder }) { return true }
        if id.trimmed.isEmpty || question.trimmed.isEmpty { return true }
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

    init(questions: [EvalQuestion]) {
        var skipped = [String: SkipReason]()
        var seenIDs = Set<String>()
        var candidates = [EvalQuestion]()
        let knownConnectors = Set(SourceConnectorKind.allCases.map(\.rawValue))
        for (index, question) in questions.enumerated() {
            let key = question.id.trimmed.isEmpty ? "#\(index + 1)" : question.id
            if question.isUnfilled {
                skipped[key] = skipped[key] ?? .unfilled
            } else if !seenIDs.insert(question.id).inserted
                        || (!question.connector.isEmpty && !knownConnectors.contains(question.connector)) {
                skipped[key] = .invalid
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
