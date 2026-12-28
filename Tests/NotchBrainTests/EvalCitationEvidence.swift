import Foundation
import SQLite3
@testable import NotchBrain

/// One source block as the answered prompt showed it to the model
/// (`EvidencePromptFormatter`). Held in memory for scoring only: never
/// written to the results or the log.
struct EvalPromptBlock: Equatable, Sendable {
    let citationID: String
    /// The `BEGIN SOURCE` line and the optional reference line: title,
    /// source type, dates and people.
    let header: String
    /// The excerpt between the `CONTENT` line and the `END SOURCE` line.
    let content: String

    /// Everything the model could read in the block.
    var text: String { header + "\n" + content }
}

enum EvalPromptBlocks {
    /// The blocks of `messages`, by citation ID. A message without a
    /// complete block contributes nothing.
    static func parse(_ messages: [InferenceChatMessage]) -> [String: EvalPromptBlock] {
        var blocks = [String: EvalPromptBlock]()
        for message in messages {
            for block in parse(message.content) where blocks[block.citationID] == nil {
                blocks[block.citationID] = block
            }
        }
        return blocks
    }

    /// The complete blocks of one prompt text, in order. A block's excerpt
    /// never holds an `END SOURCE [<id>]` line of its own: the formatter
    /// puts the bracketed citation IDs of an excerpt in parentheses.
    static func parse(_ text: String) -> [EvalPromptBlock] {
        let lines = text.components(separatedBy: "\n")
        var blocks = [EvalPromptBlock]()
        var index = 0
        while index < lines.count {
            guard let citationID = citationID(ofBeginLine: lines[index]) else {
                index += 1
                continue
            }
            let end = "END SOURCE [\(citationID)]"
            guard let endIndex = lines[(index + 1)...].firstIndex(of: end) else {
                index += 1
                continue
            }
            var headerLines = [lines[index]]
            var contentStart = index + 1
            if contentStart < endIndex, lines[contentStart].hasPrefix(EvidencePromptFormatter.referenceLabel) {
                headerLines.append(lines[contentStart])
                contentStart += 1
            }
            if contentStart < endIndex, lines[contentStart] == EvidencePromptFormatter.contentLabel {
                contentStart += 1
            }
            blocks.append(EvalPromptBlock(
                citationID: citationID,
                header: headerLines.joined(separator: "\n"),
                content: lines[contentStart..<endIndex].joined(separator: "\n")
            ))
            index = endIndex + 1
        }
        return blocks
    }

    private static func citationID(ofBeginLine line: String) -> String? {
        let prefix = "BEGIN SOURCE ["
        guard line.hasPrefix(prefix), let close = line.firstIndex(of: "]") else { return nil }
        let id = String(line[line.index(line.startIndex, offsetBy: prefix.count)..<close])
        return id.isEmpty ? nil : id
    }
}

/// Decides whether a cited block that is not the expected item still backs
/// the expected answer: the fact is duplicated in another source (a mail or
/// a file holding what a message said). Strict on purpose, so a short fact
/// that merely recurs in an unrelated block does not count:
///
/// - the block, as the prompt showed it, holds every expected fact;
/// - when the question names a source ("in my messages"), the block comes
///   from that source or the expected connector;
/// - with one expected fact, the block's excerpt also shares at least
///   `minimumContextOverlap` of the context words, and at least
///   `minimumContextWords` of them, of a line of the expected item that
///   holds the fact (`expectedFactLines`). With two or more facts all in
///   the excerpt, the coincidence is already unlikely. A fact the excerpt
///   lacks and only the header holds (the sender, a weekday) says nothing
///   about the content, so such a block needs the context check too.
enum EvalFactBlock {
    /// Share of an expected fact line's context words the cited excerpt
    /// must hold.
    static let minimumContextOverlap = 0.3
    /// A fact line with fewer context words cannot tell a duplicate from a
    /// coincidence, and the excerpt must share at least this many of them.
    static let minimumContextWords = 2
    /// Tokens kept around the fact of a long line (a file paragraph), each
    /// side.
    static let lineWindowTokens = 20
    static let maximumFactLines = 64
    static let maximumExpectedDocuments = 200

    static func supports(
        _ block: EvalPromptBlock,
        connectorKind: String,
        question: EvalQuestion,
        expectedFactLines: [String]
    ) -> Bool {
        let facts = question.expectedFacts
        guard !facts.isEmpty, EvalText.containsEveryFact(facts, in: block.text) else { return false }
        if let named = namedSources(in: question.question),
           !named.contains(connectorKind), connectorKind != question.connector {
            return false
        }
        if facts.count >= 2, EvalText.containsEveryFact(facts, in: block.content) { return true }
        return (bestContextOverlap(of: block.content, with: expectedFactLines, facts: facts) ?? 0)
            >= minimumContextOverlap
    }

    /// The source kinds the question names, as the app reads them; `nil`
    /// when it names none.
    static func namedSources(in question: String) -> Set<String>? {
        SourceVocabulary().scope(in: question).map { Set($0.map(\.rawValue)) }
    }

    /// The highest share of a fact line's context words that `excerpt`
    /// holds; `nil` when no line has enough context words to judge.
    static func bestContextOverlap(of excerpt: String, with factLines: [String], facts: [String]) -> Double? {
        let factTokens = Set(facts.flatMap(tokens))
        let excerptWords = contextWords(of: excerpt, excluding: factTokens)
        var best: Double?
        for line in factLines {
            let lineWords = contextWords(of: line, excluding: factTokens)
            guard lineWords.count >= minimumContextWords else { continue }
            let shared = lineWords.intersection(excerptWords).count
            let share = shared >= minimumContextWords ? Double(shared) / Double(lineWords.count) : 0
            best = max(best ?? 0, share)
        }
        return best
    }

    /// The lines of `text` that hold an expected fact, normalised; a long
    /// line is cut to `lineWindowTokens` either side of the fact.
    static func factLines(in text: String, facts: [String]) -> [String] {
        let factSequences = facts.map(tokens).filter { !$0.isEmpty }
        guard !factSequences.isEmpty else { return [] }
        var lines = [String]()
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let lineTokens = tokens(String(rawLine))
            guard let (start, length) = factSequences.lazy.compactMap({ firstRange(of: $0, in: lineTokens) }).first else {
                continue
            }
            let lower = max(0, start - lineWindowTokens)
            let upper = min(lineTokens.count, start + length + lineWindowTokens)
            lines.append(lineTokens[lower..<upper].joined(separator: " "))
        }
        return lines
    }

    /// Fact lines of the documents that match the expected title and
    /// connector, read from the database under test through a read-only
    /// connection. Empty for a question without a title or facts.
    ///
    /// - Parameter titles: The run's list of live documents per connector,
    ///   read once and reused by every question; `nil` reads it for this
    ///   question alone.
    static func expectedFactLines(
        for question: EvalQuestion,
        databaseURL: URL,
        titles: EvalDocumentTitles? = nil
    ) throws -> [String] {
        let title = question.expectedItemTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !question.expectedFacts.isEmpty else { return [] }
        let documents = try (titles ?? EvalDocumentTitles(databaseURL: databaseURL)).documents(connector: question.connector)
        let matching = documents.lazy
            .filter { EvalText.titleMatches($0.title, expected: title) }
            .prefix(maximumExpectedDocuments)
            .map(\.id)
        var lines = [String]()
        for id in matching where lines.count < maximumFactLines {
            try EvalIndexQueries.rows("SELECT text FROM documents WHERE id = ?", bindings: [id], in: databaseURL) { statement in
                let text = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? ""
                for line in factLines(in: text, facts: question.expectedFacts) where !lines.contains(line) {
                    lines.append(line)
                }
            }
        }
        return Array(lines.prefix(maximumFactLines))
    }

    private static func tokens(_ text: String) -> [String] {
        EvalText.normalized(text).split(separator: " ").map(String.init)
    }

    /// Words that say what a line is about: no fact token, no number, time
    /// or date, no single letter, no function word.
    private static func contextWords(of text: String, excluding factTokens: Set<String>) -> Set<String> {
        Set(tokens(text).filter { token in
            token.count >= 2
                && token.contains(where: \.isLetter)
                && !factTokens.contains(token)
                && !stopWords.contains(token)
        })
    }

    private static func firstRange(of sequence: [String], in tokens: [String]) -> (Int, Int)? {
        guard !sequence.isEmpty, sequence.count <= tokens.count else { return nil }
        for start in 0...(tokens.count - sequence.count)
        where Array(tokens[start..<(start + sequence.count)]) == sequence {
            return (start, sequence.count)
        }
        return nil
    }

    /// English and common Hinglish function words, which any two texts share.
    private static let stopWords: Set<String> = [
        "a", "about", "after", "all", "also", "am", "an", "and", "any", "are", "as", "at", "be", "been",
        "before", "but", "by", "can", "could", "did", "do", "does", "for", "from", "had", "has", "have",
        "he", "her", "him", "his", "how", "i", "if", "in", "into", "is", "it", "its", "just", "me", "my",
        "no", "not", "of", "ok", "okay", "on", "or", "our", "out", "she", "so", "than", "that", "the",
        "their", "them", "then", "there", "these", "they", "this", "to", "up", "us", "was", "we", "were",
        "what", "when", "where", "which", "who", "will", "with", "would", "yes", "you", "your",
        "re", "ll", "ve", "s", "t", "d", "m",
        "hai", "hain", "ka", "ki", "ke", "ko", "se", "bhi", "na", "nahi", "toh", "to", "ho", "tha", "thi",
        "kya", "ye", "yeh", "wo", "woh", "aur", "par", "mein", "main",
    ]
}

/// The live documents of the database under test, as ID and title, newest
/// first, one list per connector kind ("" for every kind). Each list is read
/// once, the first time a question asks for it, so the fact-line read of an
/// eval run scans the documents table once per connector rather than once
/// per question. Titles only, held in memory for the run, never written.
/// Not shared across tasks: the runner asks its questions one at a time.
final class EvalDocumentTitles {
    struct Document: Equatable {
        let id: String
        let title: String
    }

    let databaseURL: URL
    private var byConnector = [String: [Document]]()

    init(databaseURL: URL) {
        self.databaseURL = databaseURL
    }

    func documents(connector: String) throws -> [Document] {
        if let cached = byConnector[connector] { return cached }
        let kindFilter = connector.isEmpty ? "" : " AND s.kind = ?"
        var documents = [Document]()
        try EvalIndexQueries.rows(
            """
            SELECT d.id, d.title FROM documents d JOIN sources s ON s.id = d.source_id
            WHERE d.is_deleted = 0\(kindFilter)
            ORDER BY COALESCE(d.modified_at, d.created_at) DESC, d.id ASC
            """,
            bindings: connector.isEmpty ? [] : [connector],
            in: databaseURL
        ) { statement in
            guard let id = sqlite3_column_text(statement, 0).map({ String(cString: $0) }) else { return }
            let title = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
            documents.append(Document(id: id, title: title))
        }
        byConnector[connector] = documents
        return documents
    }
}

/// Passes every call to `base` and hands the source blocks of each chat
/// request that carried any to `record`, so the harness can score the blocks
/// an answer cites as the model saw them. Nothing is logged or stored.
struct EvalPromptRecordingProvider: InferenceProvider {
    let base: any InferenceProvider
    let record: @Sendable ([String: EvalPromptBlock]) -> Void

    func status() async -> InferenceProviderStatus {
        await base.status()
    }

    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        capture(messages)
        return base.streamChat(model: model, messages: messages)
    }

    func streamChatEvents(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        capture(messages)
        return base.streamChatEvents(model: model, messages: messages)
    }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        try await base.embeddings(model: model, input: input)
    }

    func embeddingsOnce(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        try await base.embeddingsOnce(model: model, input: input)
    }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        base.pull(model: model)
    }

    func unload(model: String) async {
        await base.unload(model: model)
    }

    private func capture(_ messages: [InferenceChatMessage]) {
        let blocks = EvalPromptBlocks.parse(messages)
        if !blocks.isEmpty { record(blocks) }
    }
}
