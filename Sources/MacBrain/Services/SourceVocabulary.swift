import Foundation

struct NormalizedSourcePrompt: Equatable, Sendable {
    let text: String
    let paddedText: String
    let tokens: [String]

    func containsPhrase(_ phrase: String) -> Bool {
        paddedText.contains(" \(SourceVocabulary.normalize(phrase).text) ")
    }

    func containsAnyPhrase(_ phrases: [String]) -> Bool {
        phrases.contains(where: containsPhrase)
    }
}

struct SourceVocabulary: Sendable {
    private let records: [ConnectorRecord]

    init(records: [ConnectorRecord] = []) {
        self.records = records
    }

    func scope(in prompt: String) -> Set<SourceConnectorKind>? {
        let normalized = Self.normalize(prompt)
        var kinds = Set<SourceConnectorKind>()

        for (kind, phrases) in Self.phrasesByKind where normalized.containsAnyPhrase(phrases) {
            kinds.insert(kind)
        }
        for (kind, nouns) in Self.recordNounsByKind where Self.asksWhichRecord(nouns, in: normalized.tokens) {
            kinds.insert(kind)
        }
        for record in records {
            let displayName = Self.normalize(record.displayName).text
            guard displayName.count >= 3,
                  normalized.paddedText.contains(" \(displayName) ") else {
                continue
            }
            kinds.insert(record.kind)
        }
        return kinds.isEmpty ? nil : kinds
    }

    static func normalize(_ prompt: String) -> NormalizedSourcePrompt {
        let tokens = prompt
            .lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
        let text = tokens.joined(separator: " ")
        return NormalizedSourcePrompt(
            text: text,
            paddedText: " \(text) ",
            tokens: tokens
        )
    }

    /// Resolves first-person inventory questions without turning generic nouns
    /// such as “photos” into an always-local retrieval signal.
    static func firstPersonCountScope(in prompt: NormalizedSourcePrompt) -> Set<SourceConnectorKind>? {
        guard prompt.containsAnyPhrase([
            "how many", "total number", "number of", "count", "item count"
        ]),
        !Set(prompt.tokens).isDisjoint(with: ["i", "my", "we", "our"]) else {
            return nil
        }

        let kinds = Set(Self.countNounsByKind.compactMap { kind, nouns in
            prompt.containsAnyPhrase(nouns) ? kind : nil
        })
        return kinds.isEmpty ? nil : kinds
    }

    /// "Which contact is my landlord?", "What contact do I call about the
    /// rent?", "Which contact manages the flat?": "which" or "what" right
    /// before a kind's singular record noun asks for one of the user's
    /// records of that kind, as the plural noun does ("contacts").
    ///
    /// The noun must head its phrase, so a compound with a public meaning
    /// ("which contact lens", "what contact sport", "what contact
    /// information") sets no scope. It does when the question ends after it,
    /// or the next word is one that cannot continue a compound
    /// (`recordNounContinuations`: "is", "do", "for", "my" …), or the word
    /// after that one opens an object (`recordNounObjects`: "manages the",
    /// "handles my"), which makes the word between a verb.
    static func asksWhichRecord(_ nouns: Set<String>, in tokens: [String]) -> Bool {
        for index in tokens.indices.dropLast()
        where ["which", "what"].contains(tokens[index]) && nouns.contains(tokens[index + 1]) {
            let next = index + 2
            guard next < tokens.count else { return true }
            if recordNounContinuations.contains(tokens[next]) { return true }
            if next + 1 < tokens.count, recordNounObjects.contains(tokens[next + 1]) { return true }
        }
        return false
    }

    /// Singular nouns that, after "which" or "what", name one record of
    /// their kind (`asksWhichRecord`). Only nouns with no common public
    /// sense in that position: "what note is middle C", "what event started
    /// the war", "which book should I read" and "which email is safest" ask
    /// general questions, so notes, calendar, books and mail have none.
    private static let recordNounsByKind: [SourceConnectorKind: Set<String>] = [
        .contacts: ["contact"],
        .reminders: ["reminder"],
    ]

    /// Words that end a record noun's phrase: auxiliaries and modals, the
    /// possessive "s", relative words, prepositions and first-person words.
    private static let recordNounContinuations: Set<String> = [
        "is", "s", "was", "are", "were", "do", "does", "did", "should", "would", "could",
        "can", "will", "has", "have", "had", "might", "must",
        "that", "who", "whose",
        "of", "for", "from", "in", "at", "on", "about", "with", "to", "by",
        "i", "my", "me", "we", "our", "you",
    ]

    /// Words that open an object: after "which contact <word>", they make
    /// that word a verb ("manages the", "sent me").
    private static let recordNounObjects: Set<String> = [
        "my", "me", "the", "a", "an", "our", "us", "this", "that", "these", "those",
        "his", "her", "their", "them", "him", "it", "your",
    ]

    private static let phrasesByKind: [SourceConnectorKind: [String]] = [
        .appleNotes: [
            "apple notes", "my note", "my notes", "connected notes", "notes"
        ],
        .appleMail: [
            "apple mail", "my mail", "my email", "my emails", "connected mail",
            "emails", "notes and mail", "and mail"
        ],
        .calendar: [
            "apple calendar", "my calendar", "my work calendar", "connected calendar",
            "calendar event", "calendar events", "calendar meeting"
        ],
        .reminders: [
            "apple reminders", "my reminders", "connected reminders", "reminders"
        ],
        .contacts: [
            "apple contacts", "my contacts", "connected contacts", "contacts"
        ],
        .browserProfile: [
            "my browser", "browser profile", "browser history", "my bookmarks",
            "my reading list", "my open tabs", "my downloads"
        ],
        .messages: [
            "apple messages", "my messages", "in messages", "imessage"
        ],
        .photos: [
            "apple photos", "my photos", "photos metadata"
        ],
        .books: [
            "apple books", "my books", "books library"
        ],
        .folder: [
            "my folder", "connected folder", "test folder", "my files", "my documents"
        ],
        .gitRepository: [
            "git repository", "git repo", "my repository", "my repo",
            "this repository", "this repo", "this git repository", "this git repo"
        ],
    ]

    private static let countNounsByKind: [SourceConnectorKind: [String]] = [
        .appleNotes: ["note", "notes"],
        .appleMail: ["email", "emails", "mail"],
        .calendar: ["event", "events", "meeting", "meetings"],
        .reminders: ["reminder", "reminders"],
        .contacts: ["contact", "contacts"],
        .browserProfile: ["browser item", "browser items", "bookmark", "bookmarks"],
        .messages: ["message", "messages", "imessage", "imessages"],
        .photos: ["photo", "photos"],
        .books: ["book", "books"],
        .folder: ["file", "files", "document", "documents"],
        .gitRepository: ["repository item", "repository items"],
    ]
}
