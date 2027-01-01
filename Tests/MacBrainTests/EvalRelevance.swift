import Foundation
@testable import MacBrain

/// Which items are about one question: titles (case-insensitive substrings,
/// any connector) and document IDs. Both empty means no item is, as for a
/// general question.
struct EvalRelevanceLabel: Codable, Equatable, Sendable {
    let titles: [String]
    let ids: [String]

    init(titles: [String] = [], ids: [String] = []) {
        self.titles = titles
        self.ids = ids
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        titles = try container.decodeIfPresent([String].self, forKey: .titles) ?? []
        ids = try container.decodeIfPresent([String].self, forKey: .ids) ?? []
    }

    func covers(_ item: RetrievalTraceItem) -> Bool {
        if let documentID = item.documentID,
           ids.contains(where: { $0.caseInsensitiveCompare(documentID.uuidString) == .orderedSame }) {
            return true
        }
        return titles.contains { EvalText.titleMatches(item.documentTitle, expected: $0) }
    }
}

/// The labels of a run: `eval/relevance.local.json`, an object from question
/// ID to label, which keeps the questions file itself unchanged. A label in
/// the questions file (`relevantTitles`) wins.
struct EvalRelevanceLabels: Equatable, Sendable {
    let byQuestionID: [String: EvalRelevanceLabel]

    static let none = Self(byQuestionID: [:])

    /// Empty when `file` is `nil` or does not exist; a file that cannot be
    /// decoded throws.
    static func load(_ file: URL?) throws -> Self {
        guard let file, FileManager.default.fileExists(atPath: file.path) else { return .none }
        return Self(byQuestionID: try JSONDecoder().decode([String: EvalRelevanceLabel].self, from: Data(contentsOf: file)))
    }

    func label(for question: EvalQuestion) -> EvalRelevanceLabel? {
        question.relevantTitles.map { EvalRelevanceLabel(titles: $0) } ?? byQuestionID[question.id]
    }
}

/// How much of what an answer cites, and of what the model was shown, is not
/// about the question. Counts only.
struct EvalRelevanceScore: Codable, Equatable, Sendable {
    let citations: Int
    let irrelevantCitations: Int
    let evidence: Int
    let irrelevantEvidence: Int

    init(citations: Int, irrelevantCitations: Int, evidence: Int, irrelevantEvidence: Int) {
        self.citations = citations
        self.irrelevantCitations = irrelevantCitations
        self.evidence = evidence
        self.irrelevantEvidence = irrelevantEvidence
    }

    /// `nil` without a label. Items a direct answer lists without a marker
    /// count as cited, as for the citation check.
    init?(label: EvalRelevanceLabel?, trace: RetrievalTrace?) {
        guard let label else { return nil }
        let evidence = (trace?.evidence ?? []).map(\.item)
        let cited = EvalScoring.uncitedDocumentTerminals.contains(trace?.terminal ?? "")
            ? evidence
            : (trace?.citations ?? []).map(\.item)
        self.init(
            citations: cited.count,
            irrelevantCitations: cited.count { !label.covers($0) },
            evidence: evidence.count,
            irrelevantEvidence: evidence.count { !label.covers($0) }
        )
    }

    /// The sum over the scored questions; `nil` when none was labelled.
    static func total(_ scores: [Self?]) -> Self? {
        let scores = scores.compactMap { $0 }
        guard !scores.isEmpty else { return nil }
        return Self(
            citations: scores.reduce(0) { $0 + $1.citations },
            irrelevantCitations: scores.reduce(0) { $0 + $1.irrelevantCitations },
            evidence: scores.reduce(0) { $0 + $1.evidence },
            irrelevantEvidence: scores.reduce(0) { $0 + $1.irrelevantEvidence }
        )
    }
}
