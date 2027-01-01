import Foundation
@testable import MacBrain

/// Interleaves the single questions of an eval file into conversations drawn
/// from a seed, to look for one topic leaking into the next. The same seed
/// and questions always give the same conversations.
///
/// Only raw dumps and stale topics are checked
/// (`ConversationScoring.Scope.dumpsAndStaleTopics`): each turn's `none`
/// holds the distinctive facts and item titles of the questions before it.
enum ConversationMixer {
    /// - Parameter turns: How many questions a conversation holds. A
    ///   follow-up always comes right after its parent.
    static func conversations(
        from questions: [EvalQuestion],
        seed: UInt64,
        count: Int,
        turns: ClosedRange<Int> = 4...8
    ) -> [ConversationEval] {
        let chains = EvalQuestionPlan(questions: questions).conversations.map { $0.turns.map(\.question) }
            // A chain with two follow-ups to one parent is two chains.
            .flatMap(linear)
            .filter { !$0.isEmpty && $0.count <= turns.upperBound }
        guard !chains.isEmpty else { return [] }
        var random = SplitMix64(seed: seed)
        var pool = [[EvalQuestion]]()
        return (0..<max(0, count)).map { index in
            let length = Int.random(in: turns, using: &random)
            var picked = [EvalQuestion]()
            var attempts = 0
            while picked.count < length, attempts < chains.count * 2 {
                attempts += 1
                if pool.isEmpty { pool = chains.shuffled(using: &random) }
                let chain = pool.removeLast()
                guard picked.count + chain.count <= turns.upperBound,
                      !chain.contains(where: { next in picked.contains { $0.id == next.id } }) else { continue }
                picked += chain
            }
            return conversation(id: "mixed-\(seed)-\(index + 1)", picked)
        }
    }

    private static func linear(_ chain: [EvalQuestion]) -> [[EvalQuestion]] {
        guard let root = chain.first else { return [] }
        let followUps = chain.dropFirst().filter { $0.parentID == root.id }
        return followUps.isEmpty ? [[root]] : followUps.map { [root, $0] }
    }

    private static func conversation(id: String, _ questions: [EvalQuestion]) -> ConversationEval {
        ConversationEval(id: id, tags: ["mixed"], turns: questions.enumerated().map { position, question in
            let own = markers(of: question) + [question.question]
            let earlier = questions[..<position]
                .filter { $0.id != question.parentID }
                .flatMap(markers)
                // Text the question or its own answer holds anyway.
                .filter { marker in !own.contains { ConversationText.contains(marker, in: $0) || ConversationText.contains($0, in: marker) } }
            return ConversationEvalTurn(
                id: question.id,
                ask: question.question,
                kind: kind(of: question),
                expect: ConversationExpectation(none: earlier)
            )
        })
    }

    /// Facts and titles that would not turn up in an unrelated answer by
    /// chance: several words, or one long word or number.
    static func markers(of question: EvalQuestion) -> [String] {
        guard question.category != .public else { return [] }
        return ([question.expectedItemTitle] + question.expectedFacts).filter { text in
            let words = ConversationText.tokens(text)
            return words.count >= 3 || words.contains { word in
                word.count >= 9 || word.count >= 5 && word.contains(where: \.isNumber)
            }
        }
    }

    private static func kind(of question: EvalQuestion) -> ConversationEvalTurn.Kind {
        switch question.category {
        case .public: .general
        case .structured: .count
        case .followUp: .followUp
        case .lookup: .personal
        }
    }
}

/// A small seeded generator: the standard library's is not reproducible.
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
