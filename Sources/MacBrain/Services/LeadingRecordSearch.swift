import Foundation

/// A record the question points at by something ranking cannot see: who
/// wrote it to whom, or that it is the user's own and not a visited page.
struct LeadingRecord: Sendable {
    let match: LexicalChunkMatch
    /// The record's document without its text.
    let header: StoredDocument
    /// `StoredSource.kind`.
    let kind: String
    /// Question words (`EvidencePresentation.matchKey`) the record answers
    /// to in another form: "complain" and "helpdesk" when it is the user's
    /// mail to that helpdesk.
    let metWords: Set<String>
}

/// What a question's wording says about the record it wants.
///
/// A follow-up is searched together with the questions it continues, one per
/// line (`FollowUpContext.retrievalQuery`). What it asks for is in its own
/// line, the last one: "why did I write to Norda?" two questions ago does
/// not make "which plumber was it?" a question about that mail.
struct LeadingRecordWording: Sendable {
    /// The question's own line, and the lines of those it continues.
    let own: String
    let earlier: [String]
    private let ownWords: [String]

    init(query: String) {
        let lines = query.split(whereSeparator: \.isNewline).map(String.init)
            .filter { $0.contains { $0.isLetter || $0.isNumber } }
        own = lines.last ?? query
        earlier = Array(lines.dropLast())
        ownWords = SourceVocabulary.normalize(own).tokens
    }

    /// The question's own line, when it continues others and names something
    /// of its own: two content words they do not have ("and what about the
    /// kiln deposit?"). With one, or one and a property, it asks for
    /// more of the same record ("when does it end?").
    var ownWordsToSearch: String? {
        guard !earlier.isEmpty else { return nil }
        // "aur uska number kya hai?" names nothing either.
        let new = EvidencePresentation.matchTerms(in: HinglishWording.englishTokens(ownWords).joined(separator: " "))
            .subtracting(EvidencePresentation.matchTerms(in: earlier.joined(separator: "\n")))
            .subtracting(Self.subjectlessWords.map(EvidencePresentation.matchKey))
        return new.count >= 2 ? own : nil
    }

    /// Ask for a property of a record, for one of several or how it came:
    /// they name no subject.
    private static let subjectlessWords: Set<String> = [
        "time", "date", "day", "price", "cost", "long", "last", "name", "number", "address", "place", "status",
        "will", "should",
        "version", "build", "beta", "release", "update", "edition", "issue", "copy", "one", "most",
        "sent", "send", "got", "get", "getting", "received", "receive", "come", "came", "out", "email", "mail", "message",
        "take", "taking", "go", "going", "doing", "happening", "planned", "scheduled", "supposed",
    ]

    // MARK: Mail the user sent

    /// Verbs of writing that take whom it was written to after "to", …
    private static let writingVerbs: Set<String> = [
        "complain", "complained", "write", "wrote", "written", "say", "said", "send", "sent", "reply", "replied", "respond",
        "responded", "report", "reported", "apply", "applied", "suggest", "suggested", "promise", "promised",
        "email", "emailed", "mail", "mailed",
    ]
    /// … and those that take it directly.
    private static let addressingVerbs: Set<String> = [
        "email", "emailed", "mail", "mailed", "ask", "asked", "tell", "told", "promise", "promised",
    ]
    private static let writtenNouns: Set<String> = ["complaint", "email", "mail", "reply", "request", "application"]
    /// End the name of whom it was written to.
    private static let recipientEnds: Set<String> = [
        "about", "regarding", "for", "that", "if", "whether", "to", "in", "on", "at", "last", "this", "yesterday", "today",
        "when", "before", "after", "since", "because", "what", "how", "why", "and", "with", "as", "from",
    ]

    /// Whom the user wrote to: "norda", "helpdesk" in "why did I complain to
    /// the Norda helpdesk?". `nil` when the question is not about something
    /// the user wrote to someone.
    var writtenTo: [String]? {
        // "Did I ever reply to …"
        let words = ownWords.filter { !["ever", "even", "actually", "already"].contains($0) }
        func name(from start: Int) -> [String]? {
            let name = words[start...].prefix { !Self.recipientEnds.contains($0) }
                .filter { !LexicalQuery.isStopWord($0) && $0.count > 1 }
            return name.isEmpty || name.count > 4 ? nil : Array(name)
        }
        /// "to X" within the next few words: "say in my mail to X".
        func addressee(after verb: Int) -> [String]? {
            guard let to = words[(verb + 1)...].prefix(6).firstIndex(of: "to"), to + 1 < words.count else { return nil }
            return name(from: to + 1)
        }
        for index in words.indices {
            let previous = index > 0 ? words[index - 1] : ""
            let isMine = ["i", "we"].contains(previous) && (
                index < 2 || ["did", "have", "had"].contains(words[index - 2]) || Self.pastForms.contains(words[index])
            )
            if isMine, Self.writingVerbs.contains(words[index]), let name = addressee(after: index) { return name }
            if isMine, Self.addressingVerbs.contains(words[index]), index + 1 < words.count { return name(from: index + 1) }
            if ["my", "our"].contains(previous), Self.writtenNouns.contains(words[index]),
               index + 1 < words.count, words[index + 1] == "to" { return addressee(after: index) }
        }
        return nil
    }

    /// "the mail I sent to X": without "did".
    private static let pastForms: Set<String> = Set(writingVerbs.union(addressingVerbs).filter { $0.hasSuffix("ed") })
        .union(["wrote", "said", "sent", "told", "replied"])

    /// The question's words besides those that say who wrote to whom.
    func topic(besides name: [String]) -> Set<String> {
        let spoken = Self.writingVerbs.union(Self.addressingVerbs).union(Self.writtenNouns).union(name)
        return EvidencePresentation.matchTerms(in: own).subtracting(spoken.map(EvidencePresentation.matchKey))
    }

    // MARK: The user's own things

    private static let userWords: Set<String> = ["i", "my", "me", "mine", "we", "our", "us"]
    private static let browsingWords: Set<String> = [
        "site", "sites", "website", "websites", "page", "pages", "web", "browser", "browse", "browsed", "browsing", "safari",
        "chrome", "visit", "visited", "history", "link", "links", "url", "tab", "tabs", "open", "opened", "bookmark",
        "bookmarked", "read", "reading", "article", "articles", "blog", "search", "searched", "look", "looked", "looking",
        "video", "videos", "watch", "watched", "app", "tool", "use", "used", "using", "online", "google", "googled",
    ]

    /// The question is about the user and names nothing they do in a
    /// browser: their own records are searched beside visited pages.
    var isAboutUserNotBrowsing: Bool {
        !Self.userWords.isDisjoint(with: ownWords) && Self.browsingWords.isDisjoint(with: ownWords)
    }
}

/// Reads the records a question's wording points at
/// (`LeadingRecordWording`), for `HybridEvidenceRetriever` to put in front
/// of what words and meaning found. Every read stays inside `sourceIDs`.
struct LeadingRecordSearch: Sendable {
    let database: MacBrainDatabase
    let wording: LeadingRecordWording
    /// The sources in scope and their connector kinds.
    let kindOfSource: [UUID: String]

    static let recordsPerReading = 3
    static let sentRecords = 2
    /// Newest mails to a person read to find those about the question.
    private static let documentsRead = 40

    private func sources(where isWanted: (String) -> Bool) -> Set<UUID> {
        Set(kindOfSource.filter { isWanted($0.value) }.keys)
    }

    private var mailSources: Set<UUID> { sources { $0 == SourceConnectorKind.appleMail.rawValue } }

    // MARK: Mail the user sent

    /// The user's own mails to the person or company the question says they
    /// wrote to: those that hold the most of the rest of the question, then
    /// the newest.
    func sentByUser() async -> [LeadingRecord] {
        guard let name = wording.writtenTo else { return [] }
        let mail = mailSources
        guard let own = try? await database.ownMailAddresses(sourceIDs: mail), !own.isEmpty,
              let chunks = try? await database.newestChunks(
                  holding: name, senders: own, limit: Self.documentsRead, sourceIDs: mail
              ),
              let headers = try? await database.documentHeaders(ids: chunks.map(\.documentID)) else { return [] }
        let addressed = Set(name.map(EvidencePresentation.matchKey))
        let topic = wording.topic(besides: name)
        let sent = chunks.compactMap { chunk -> (chunk: StoredChunk, held: Int)? in
            guard let header = headers[chunk.documentID],
                  addressed.isSubset(of: HybridEvidenceRetriever.wordKeys(of: header.metadata["recipients"] ?? ""))
            else { return nil }
            return (chunk, topic.intersection(HybridEvidenceRetriever.wordKeys(of: header.title + " " + chunk.text)).count)
        }
        let best = sent.enumerated().sorted {
            $0.element.held != $1.element.held ? $0.element.held > $1.element.held : $0.offset < $1.offset
        }
        // Who wrote to whom is met by the mail itself.
        let met = EvidencePresentation.matchTerms(in: wording.own).subtracting(topic)
        return best.prefix(Self.sentRecords).compactMap {
            record(LexicalChunkMatch(unscored: $0.element.chunk), headers: headers, metWords: met)
        }
    }

    // MARK: Records other than visited pages

    /// Records that hold every word of the question, when a page the user
    /// once visited leads the keyword list and the question is not about
    /// browsing. Thousands of pages about a place push the one mail about
    /// the trip there out of every list.
    ///
    /// The user's own notes, chats, events and reminders come first. When
    /// there are none, the best mail or file does, and only one: newsletters
    /// about the place hold the words too, and the pages may be what the
    /// user asks about ("which hostels did I find in Porto?").
    func besidesPages(leading: LexicalChunkMatch?) async -> [LeadingRecord] {
        let page = SourceConnectorKind.browserProfile.rawValue
        guard let leading, kindOfSource[leading.chunk.sourceID] == page, wording.isAboutUserNotBrowsing else { return [] }
        guard LexicalQuery.terms(in: wording.own).count > 1,
              let found = try? await database.searchLexicalChunks(
                  matching: wording.own, limit: Self.recordsPerReading * 2, sourceIDs: sources { $0 != page }
              ),
              let headers = try? await database.documentHeaders(ids: found.map(\.chunk.documentID)) else { return [] }
        var seen = Set<UUID>()
        let records = found.filter { $0.matchedAllTerms && seen.insert($0.chunk.documentID).inserted }
            .compactMap { record($0, headers: headers, metWords: []) }
        let own = records.filter { SourceConnectorKind(rawValue: $0.kind)?.holdsBulkArchive == false }
        return Array(own.isEmpty ? records.prefix(1) : own.prefix(Self.recordsPerReading))
    }

    private func record(_ match: LexicalChunkMatch, headers: [UUID: StoredDocument], metWords: Set<String>) -> LeadingRecord? {
        guard let header = headers[match.chunk.documentID], !header.isDeleted, let kind = kindOfSource[match.chunk.sourceID]
        else { return nil }
        return LeadingRecord(match: match, header: header, kind: kind, metWords: metWords)
    }
}

private extension LexicalChunkMatch {
    /// A chunk found by whom it was written to, not by a keyword score.
    init(unscored chunk: StoredChunk) {
        self.init(chunk: chunk, bm25: 0, scorer: .bm25f, queryTermCount: 0, matchedAllTerms: false, columns: nil)
    }
}
