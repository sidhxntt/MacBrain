import Foundation

/// Rated answers as candidates for `eval/questions.local.json`. An entry's
/// expected facts say `TODO`, so the eval skips it until the user, who knows
/// the right answer, has filled it in.
enum AnswerFeedbackExport {
    struct Candidate: Codable, Equatable, Sendable {
        let id: String
        let question: String
        let connector: String
        let expectedItemTitle: String
        let expectedFacts: [String]
        let category: String
        let notes: String
        /// What was answered and how it was rated; the eval ignores these.
        let rating: AnswerFeedback.Rating
        let answer: String
        let earlierQuestions: [String]
    }

    static func candidates(sessions: [ChatSession], feedback: [AnswerFeedback]) -> [Candidate] {
        let rated = Dictionary(feedback.map { ($0.messageID, $0) }, uniquingKeysWith: { first, _ in first })
        return sessions.flatMap { session in
            session.messages.indices.compactMap { index -> Candidate? in
                let message = session.messages[index]
                guard message.role == .assistant, let feedback = rated[message.id],
                      let asked = session.messages[..<index].lastIndex(where: { $0.role == .user })
                else { return nil }
                let card = ChatCitationCard.parse(from: message.text).first
                return Candidate(
                    id: "feedback-\(message.id.uuidString.prefix(8).lowercased())",
                    question: session.messages[asked].text,
                    connector: card.flatMap { SourceConnectorKind(rawValue: $0.sourceType)?.rawValue } ?? "",
                    // A liked answer's source is a good guess; a disliked one's is not.
                    expectedItemTitle: feedback.rating == .up ? card?.title ?? "" : "",
                    expectedFacts: ["TODO"],
                    category: "lookup",
                    notes: feedback.note,
                    rating: feedback.rating,
                    answer: message.text,
                    earlierQuestions: session.messages[..<asked].filter { $0.role == .user }.map(\.text)
                )
            }
        }
    }

    static func data(for candidates: [Candidate]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(candidates)
    }
}
