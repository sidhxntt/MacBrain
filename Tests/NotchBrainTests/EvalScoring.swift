import Foundation
@testable import NotchBrain

/// Text comparison used by the eval harness.
enum EvalText {
    /// Lowercases, folds diacritics and width, collapses whitespace, and
    /// replaces punctuation with spaces except between two digits (`3.5`,
    /// `2041-01-17`, `10:30`) and inside email addresses.
    static func normalized(_ text: String) -> String {
        var tokens = [String]()
        for rawToken in folded(text).split(whereSeparator: \.isWhitespace) {
            let token = Array(rawToken)
            let core = String(rawToken).trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            if isEmail(core) {
                tokens.append(core)
                continue
            }
            var output = ""
            for (index, character) in token.enumerated() {
                if character.isLetter || character.isNumber {
                    output.append(character)
                    continue
                }
                let betweenDigits = index > 0
                    && index + 1 < token.count
                    && token[index - 1].isNumber
                    && token[index + 1].isNumber
                output.append(betweenDigits ? character : " ")
            }
            tokens.append(contentsOf: output.split(separator: " ").map(String.init))
        }
        return tokens.joined(separator: " ")
    }

    /// Whole-token match of the normalised fact inside the normalised answer.
    static func containsFact(_ fact: String, in answer: String) -> Bool {
        let fact = normalized(fact)
        guard !fact.isEmpty else { return false }
        return " \(normalized(answer)) ".contains(" \(fact) ")
    }

    static func containsEveryFact(_ facts: [String], in answer: String) -> Bool {
        facts.allSatisfy { containsFact($0, in: answer) }
    }

    /// Case-, diacritic-, and width-insensitive substring match with
    /// whitespace collapsed on both sides. An empty expectation never matches.
    static func titleMatches(_ title: String, expected: String) -> Bool {
        let expected = collapsedWhitespace(folded(expected))
        guard !expected.isEmpty else { return false }
        return collapsedWhitespace(folded(title)).contains(expected)
    }

    /// The answer prose without the rendered `### Sources` list, so facts
    /// are not satisfied by a cited document's title alone.
    static func prose(of answer: String) -> String {
        answer.components(separatedBy: "### Sources").first ?? answer
    }

    private static func folded(_ text: String) -> String {
        text.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        ).lowercased()
    }

    private static func collapsedWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func isEmail(_ token: String) -> Bool {
        token.range(
            of: #"^[a-z0-9._%+-]+@[a-z0-9-]+(\.[a-z0-9-]+)+$"#,
            options: .regularExpression
        ) != nil
    }
}

/// Per-question metrics. Identifiers and numbers only: never answer text,
/// titles, or evidence.
struct EvalQuestionScore: Codable, Equatable, Sendable {
    let id: String
    let connector: String
    let category: EvalQuestion.Category
    let route: String
    let terminal: String
    let latencyMilliseconds: Int
    let candidateCount: Int
    let evidenceCount: Int
    /// `nil` when the question has no `expectedItemTitle`.
    let hitAt6: Bool?
    let hitAt16: Bool?
    let evidenceHit: Bool?
    let citationHit: Bool?
    let factsMatched: Bool
    /// Public questions only: true when the answer cites local evidence.
    let leaked: Bool?
    let answerCorrect: Bool
}

/// What one question produced, as observed by the harness.
struct EvalAnswerOutcome: Sendable {
    /// `nil` when the responder ended without emitting a trace.
    let trace: RetrievalTrace?
    /// The text streamed to the caller.
    let answer: String
    /// Replaces the trace's terminal category (for example, `timeout`).
    let terminalOverride: String?
    let latency: Duration
}

enum EvalScoring {
    /// True when one of the first `k` candidates belongs to the expected
    /// connector (any connector when empty) and matches the expected title.
    static func hit(
        at k: Int,
        candidates: [RetrievalTraceItem],
        expectedTitle: String,
        connector: String
    ) -> Bool {
        candidates.prefix(k).contains { matches($0, expectedTitle: expectedTitle, connector: connector) }
    }

    static func score(_ question: EvalQuestion, outcome: EvalAnswerOutcome) -> EvalQuestionScore {
        let trace = outcome.trace
        let candidates = trace?.candidates ?? []
        let evidence = (trace?.evidence ?? []).map(\.item)
        let citations = (trace?.citations ?? []).map(\.item)
        let title = question.expectedItemTitle
        let hasTitle = !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let connector = question.connector

        func titled(_ check: () -> Bool) -> Bool? { hasTitle ? check() : nil }

        let citationHit = titled {
            citations.contains { matches($0, expectedTitle: title, connector: connector) }
        }
        let factsMatched = EvalText.containsEveryFact(
            question.expectedFacts,
            in: EvalText.prose(of: outcome.answer)
        )
        let leaked: Bool? = question.category == .public ? !citations.isEmpty : nil
        let milliseconds = outcome.latency.components.seconds * 1_000
            + outcome.latency.components.attoseconds / 1_000_000_000_000_000

        return EvalQuestionScore(
            id: question.id,
            connector: connector,
            category: question.category,
            route: trace?.route ?? "none",
            terminal: outcome.terminalOverride ?? trace?.terminal ?? "no-trace",
            latencyMilliseconds: Int(milliseconds),
            candidateCount: candidates.count,
            evidenceCount: evidence.count,
            hitAt6: titled { hit(at: 6, candidates: candidates, expectedTitle: title, connector: connector) },
            hitAt16: titled { hit(at: 16, candidates: candidates, expectedTitle: title, connector: connector) },
            evidenceHit: titled {
                evidence.contains { matches($0, expectedTitle: title, connector: connector) }
            },
            citationHit: citationHit,
            factsMatched: factsMatched,
            leaked: leaked,
            answerCorrect: factsMatched && citationHit != false && leaked != true
        )
    }

    private static func matches(
        _ item: RetrievalTraceItem,
        expectedTitle: String,
        connector: String
    ) -> Bool {
        (connector.isEmpty || item.connectorKind == connector)
            && EvalText.titleMatches(item.documentTitle, expected: expectedTitle)
    }
}
