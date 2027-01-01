import Foundation

/// Finds an answer about something else than what was asked: "When is my
/// pottery class?" answered from "Class cancelled today". The date is in the
/// cited record, so `CitationSupportCheck` has nothing to object to, but the
/// record is not about pottery.
///
/// Only for a question that asks when or where one thing of the user's is.
/// A cited record that names the thing is about it. One that does not is no
/// proof of anything: people write "Salon 4pm" for a haircut and a flight by
/// its number, and neither shared words nor the distance between embeddings
/// tells those from another class or another tournament (2026-12-31, 42
/// invented pairs). So the local model is asked about that record, and only
/// its clear no rejects the answer (`QuestionIntentClassifying.isAbout`).
enum AbsentThingCheck {
    /// The records to ask the model about: those the answer cites when none
    /// of them names the thing the question asks for. Empty when there is
    /// nothing to ask.
    static func recordsInDoubt(_ answer: String, question: String, evidence: [RetrievalEvidence]) -> [RecordMatchInput] {
        let thing = thing(namedIn: question)
        guard !thing.isEmpty else { return [] }
        let names = thing.filter { !generalWords.contains($0) }
        let cited = CitationValidator.citationIDs(in: answer)
        let records = evidence.filter { cited.contains($0.citationID) }
        guard !names.isEmpty, !records.contains(where: { holds(names, $0) }) else { return [] }
        return records.prefix(maximumRecords).map { record in
            RecordMatchInput(
                thing: thing.joined(separator: " "), record: record,
                sharesAWord: names.contains { holds([$0], record) }
            )
        }
    }

    /// An answer that cites more records than this is a list, not one thing's
    /// time or place; its first ones are asked about.
    static let maximumRecords = 2

    /// The words that name the thing in "when is my <thing>"; empty for any
    /// other question.
    static func thing(namedIn question: String) -> [String] {
        var tokens = QuestionForm.strippingLeadIns(SourceVocabulary.normalize(question).tokens)
        guard let opener = openers.first(where: { tokens.starts(with: $0) }) else { return [] }
        tokens.removeFirst(opener.count)
        // The thing ends at the first word that says more about it.
        let thing = tokens.prefix { !LexicalQuery.isStopWord($0) && !endings.contains($0) }
        return (1...3).contains(thing.count) ? Array(thing) : []
    }

    /// Words are compared by how they begin, so "swimming" finds "swim".
    private static func holds(_ names: [String], _ item: RetrievalEvidence) -> Bool {
        let words = Set(ContentFreeReplyCheck.words(
            in: ([item.sourceTitle, item.excerpt] + item.metadata.values).joined(separator: "\n")
        ))
        return names.allSatisfy { name in words.contains { matches(name, $0) } }
    }

    private static func matches(_ asked: String, _ written: String) -> Bool {
        if asked == written { return true }
        let shared = max(4, min(asked.count, written.count) - 2)
        return asked.count >= 4 && written.count >= 4 && asked.prefix(shared) == written.prefix(shared)
    }

    private static let openers: [[String]] = [
        ["when", "is", "my"], ["when", "s", "my"], ["whens", "my"], ["where", "is", "my"], ["where", "s", "my"],
        ["which", "day", "is", "my"], ["what", "day", "is", "my"], ["what", "time", "is", "my"], ["what", "date", "is", "my"],
    ]
    private static let endings: Set<String> = [
        "today", "tomorrow", "tonight", "next", "this", "week", "month", "year", "again", "scheduled", "due", "supposed", "happening",
    ]
    /// Named in a question, seldom in the record itself.
    private static let generalWords: Set<String> = [
        "appointment", "appointments", "meeting", "event", "booking", "reservation", "visit", "session", "slot", "date",
        "time", "deadline", "plan", "trip", "thing", "next", "upcoming", "new", "big", "first", "last", "final",
        "birthday", "anniversary", "holiday", "vacation", "stay", "delivery", "order", "ticket",
    ]
}

/// What the local model is shown to say whether a record is about a thing.
struct RecordMatchInput: Equatable, Sendable {
    let thing: String
    let title: String
    let kind: String
    let text: String
    /// The record holds one of the words that name the thing, not all.
    let sharesAWord: Bool

    /// Enough of a record to tell what it is about.
    static let maximumTextCharacters = 500

    init(thing: String, record: RetrievalEvidence, sharesAWord: Bool) {
        self.thing = thing
        self.sharesAWord = sharesAWord
        title = Self.quoted(record.sourceTitle).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        kind = SourceConnectorKind(rawValue: record.sourceType)?.displayName ?? record.sourceType
        text = Self.quoted(record.excerpt)
    }

    /// The beginning of `text`, under the same rules as a source block's
    /// content: it is data in a prompt here too.
    private static func quoted(_ text: String) -> String {
        let limit = maximumTextCharacters
        let head = text.prefix(limit).unicodeScalars.prefix(limit * EvidencePromptFormatter.maximumScalarsPerCharacter)
        return EvidencePromptFormatter.quoted(String(String.UnicodeScalarView(head)), citationIDs: [])
    }
}
