import Foundation

/// What the answer to a question should give, read from the question's form
/// alone: the number, the amount or the date asked for, or what is known of
/// an outcome. A yes/no question gets no line: told to open with Yes or No,
/// the model says "No" when the records do not say.
enum AnswerForm: Equatable, Sendable {
    /// "Has the order been refunded?": whether something has happened.
    case outcome
    case count
    case amount
    case date

    init?(_ question: String) {
        let tokens = QuestionForm(question).tokens
        guard let first = tokens.first else { return nil }
        let text = " " + tokens.joined(separator: " ") + " "
        if text.contains(" how many ") {
            self = .count
        } else if text.contains(" how much ") {
            self = .amount
        } else if first == "when" || text.contains(" me when ") || Self.datePhrases.contains(where: { text.contains(" \($0) ") }) {
            self = .date
        } else if ["has", "have", "had", "did"].contains(first), !tokens.contains("or"),
                  !Self.embeddedQuestionWords.contains(where: tokens.contains) {
            self = .outcome
        } else {
            return nil
        }
    }

    /// "When is the party?", not "When did I write it?": asks for a date
    /// that the day of a record cannot give.
    static func asksWhenItIs(_ question: String) -> Bool {
        AnswerForm(question) == .date
            && !QuestionForm(question).tokens.contains { ["did", "was", "were", "has", "have", "had"].contains($0) }
    }

    /// One line for the system message. No sample answer: the model copies
    /// one out.
    var instruction: String {
        switch self {
        case .outcome: "The question asks whether something has happened. A block that says it will happen, or promises it, does not show that it did or that it did not: then say what was promised, and that nothing confirms it yet."
        case .count: "The question asks how many: open the answer with the number."
        case .amount: "The question asks how much: open the answer with the amount."
        case .date: "The question asks for a date or time: give it in one short sentence. A title may state it: then give only the date, not the whole title. Last edited, Sent, Received and Visited tell when the record was written, sent or opened, never when an event takes place."
        }
    }

    private static let datePhrases = [
        "deadline", "due date", "what date", "which date", "what day", "which day", "what time", "by when", "until when",
    ]

    private static let embeddedQuestionWords: Set<String> = ["what", "when", "where", "who", "which", "how", "why"]
}
