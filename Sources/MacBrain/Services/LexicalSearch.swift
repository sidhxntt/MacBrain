import Foundation

/// The text indexed for one chunk in `chunks_fts`. Keeping the columns apart
/// lets ranking weigh a title or sender match above a body match, and keeps
/// metadata keys, identifiers and absolute paths out of the index.
struct LexicalIndexFields: Equatable, Sendable {
    let title: String
    let body: String
    let meta: String

    /// Metadata whose values name people, places and containers. Keys that
    /// hold identifiers, dates, flags or paths are deliberately absent.
    static let metadataValueKeys = [
        "sender", "senderOrHandle", "recipients", "attendees", "participants", "location",
        "folder", "mailbox", "list", "calendar", "chatName", "author",
    ]

    init(chunkText: String, documentTitle: String, metadata: [String: String]) {
        func value(_ key: String) -> String? {
            guard let value = metadata[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { return nil }
            return value
        }
        var title = documentTitle
        var values = Self.metadataValueKeys.compactMap(value)
        // Messages names an unnamed conversation "chat" plus digits, or by
        // phone number. Only a name someone would search for is indexed.
        if let chat = value("chat"), Self.isDisplayName(chat) {
            values.append(chat)
        }
        if let host = value("url").flatMap(Self.host(of:)) {
            values.append(host)
        }
        // People ask for files by name, and a file's title is often its first
        // heading, so the file name counts as title. Its folders and
        // extension are shared with many other files and count as metadata.
        // The absolute path, shared by every file of a source, is not indexed.
        if let relativePath = value("relativePath") as NSString? {
            let fileName = (relativePath.lastPathComponent as NSString).deletingPathExtension
            if !fileName.isEmpty, title.range(of: fileName, options: .caseInsensitive) == nil {
                title += "\n" + fileName
            }
            values.append(contentsOf: [relativePath.deletingLastPathComponent, relativePath.pathExtension]
                .filter { !$0.isEmpty })
        }
        self.title = title
        body = chunkText
        meta = values.joined(separator: "\n")
    }

    init(chunk: StoredChunk, document: StoredDocument) {
        self.init(chunkText: chunk.text, documentTitle: document.title, metadata: document.metadata)
    }

    private static func isDisplayName(_ chat: String) -> Bool {
        chat.contains(where: \.isLetter)
            && chat.range(of: #"^(\w+;[-+];)?chat\d+$"#, options: [.regularExpression, .caseInsensitive]) == nil
    }

    private static func host(of value: String) -> String? {
        guard let host = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines))?.host,
              !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

/// Turns a question into FTS5 match expressions.
enum LexicalQuery {
    /// A long question is not made more precise by its twentieth word.
    static let maximumTermCount = 16
    /// When fewer chunks than this contain every term, chunks containing any
    /// term are added after them.
    static let minimumAllTermsMatches = 3

    /// The distinct, significant words of `query` in their original order.
    static func terms(in query: String) -> [String] {
        var seen = Set<String>()
        var terms: [String] = []
        for token in query.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            let normalized = token
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .lowercased()
            guard normalized.count > 1,
                  !stopWords.contains(normalized),
                  seen.insert(normalized).inserted else { continue }
            terms.append(String(token))
            if terms.count == maximumTermCount { break }
        }
        return terms
    }

    /// Each term is quoted so FTS5 reads it as text, never as query syntax.
    static func matchExpression(for terms: [String], requiringAllTerms: Bool) -> String {
        terms
            .map { "\"\($0.replacingOccurrences(of: "\"", with: ""))\"" }
            .joined(separator: requiringAllTerms ? " AND " : " OR ")
    }

    /// Whether search leaves `word` (lowercased) out of a question.
    static func isStopWord(_ word: String) -> Bool { stopWords.contains(word) }

    private static let stopWords: Set<String> = [
        "a", "an", "and", "are", "about", "can", "could", "do", "does", "for", "from", "give", "how",
        "i", "in", "is", "it", "me", "my", "of", "on", "please", "show", "tell", "that", "the", "there",
        "this", "to", "what", "whats", "when", "where", "which", "who", "why", "with", "would", "you", "your",
        "did", "was", "were", "search", "find", "look", "read", "use", "according",
        "all", "also", "am", "any", "as", "at", "be", "been", "but", "by", "had", "has", "have",
        "he", "her", "his", "if", "into", "its", "just", "not", "or", "our", "she", "so", "some",
        "than", "their", "them", "then", "these", "they", "those", "we",
        // "How much is the deposit?": no receipt says "much".
        "much", "many",
    ]
}

/// How many of the query's terms a chunk matched in each indexed column.
struct LexicalColumnMatches: Equatable, Sendable {
    let titleTerms: Int
    let bodyTerms: Int
    let metaTerms: Int
    /// Distinct query terms matched anywhere in the chunk.
    let matchedTerms: Int
}

/// The function that produced a match's score. Scores from different scorers
/// are on different scales and must not be compared or fused as one.
enum LexicalScorer: String, Equatable, Sendable {
    /// `LexicalRankFunction`, the field-weighted BM25 this app installs.
    case bm25f
    /// SQLite's `bm25()` with column weights, used only when the app's
    /// function could not be installed on the connection.
    case builtInBM25
}

/// One keyword-search hit with the evidence behind its rank.
struct LexicalChunkMatch: Equatable, Sendable {
    let chunk: StoredChunk
    /// The chunk's score for the query from `scorer`; zero or greater, higher
    /// is better. The same chunk scores the same whether it was found by the
    /// all-terms pass or the any-term pass, so scores are comparable across
    /// one result list. They are not comparable across different queries.
    let bm25: Double
    /// Which function computed `bm25`. One result list has one scorer.
    let scorer: LexicalScorer
    /// Number of significant terms in the query.
    let queryTermCount: Int
    /// Whether the chunk contains every query term.
    let matchedAllTerms: Bool
    /// Available with `LexicalScorer.bm25f` only.
    let columns: LexicalColumnMatches?
}
