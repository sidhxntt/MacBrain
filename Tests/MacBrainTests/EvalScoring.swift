import Foundation
@testable import MacBrain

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

    /// How a date in an expected fact may be written in the answer.
    enum DateMatching: Sendable {
        /// Only as the fact writes it (the strict, literal match).
        case literal
        /// As the fact writes it, or, for a date the fact writes with a
        /// month name, as an ISO date (`EvalDateFact`).
        case isoEquivalent
    }

    /// Whole-token match of the normalised fact inside the normalised answer.
    /// With `.isoEquivalent`, a fact holding a month-name date ("March 15",
    /// "15 March 2041", "March 2041", "March") also matches when the answer
    /// writes that date as an ISO date (`2041-03-15`, `2041-03`) agreeing on
    /// every part the fact gives, with the rest of the fact around it.
    static func containsFact(_ fact: String, in answer: String, dates: DateMatching = .literal) -> Bool {
        let fact = normalized(fact)
        guard !fact.isEmpty else { return false }
        let answer = normalized(answer)
        if " \(answer) ".contains(" \(fact) ") { return true }
        guard dates == .isoEquivalent, let dateFact = EvalDateFact(tokens: fact.split(separator: " ").map(String.init)) else {
            return false
        }
        return dateFact.isMatched(byTokens: answer.split(separator: " ").map(String.init))
    }

    static func containsEveryFact(_ facts: [String], in answer: String, dates: DateMatching = .literal) -> Bool {
        facts.allSatisfy { containsFact($0, in: answer, dates: dates) }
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
        [ChatCitationCard.sourcesHeading, ChatCitationCard.closestMatchesHeading]
            .reduce(answer) { prose, heading in
                prose.components(separatedBy: heading).first ?? prose
            }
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

/// An expected fact holding a calendar date written with a month name, split
/// into the tokens around the date and the date's parts. Built from
/// normalised tokens (`EvalText.normalized`). Recognised forms: `march 15`,
/// `march 15 2041`, `15 march`, `15 march 2041`, `15th of march`,
/// `march 2041`, and a full month name alone (`march`; `may` alone only
/// when it is the whole fact, since it is also a verb). Abbreviations
/// (`mar`, `sept`) count only with a day or a year.
struct EvalDateFact: Equatable, Sendable {
    let prefix: [String]
    let suffix: [String]
    let year: Int?
    let month: Int
    let day: Int?

    private static let fullMonths = [
        "january", "february", "march", "april", "may", "june",
        "july", "august", "september", "october", "november", "december",
    ]
    private static let abbreviatedMonths: [String: Int] = [
        "jan": 1, "feb": 2, "mar": 3, "apr": 4, "jun": 6, "jul": 7,
        "aug": 8, "sep": 9, "sept": 9, "oct": 10, "nov": 11, "dec": 12,
    ]

    init(prefix: [String], suffix: [String], year: Int?, month: Int, day: Int?) {
        self.prefix = prefix
        self.suffix = suffix
        self.year = year
        self.month = month
        self.day = day
    }

    /// The first month-name date in `tokens`; `nil` when there is none.
    init?(tokens: [String]) {
        for index in tokens.indices {
            guard let (month, isFullName) = Self.month(tokens[index]) else { continue }
            let next = index + 1 < tokens.count ? tokens[index + 1] : nil
            let afterNext = index + 2 < tokens.count ? tokens[index + 2] : nil
            let previous = index > 0 ? tokens[index - 1] : nil
            let beforePrevious = index > 1 ? tokens[index - 2] : nil
            var start = index
            var end = index + 1
            var day: Int?
            var year: Int?
            if let day1 = next.flatMap(Self.day) {
                // march 15 [2041]
                day = day1
                end = index + 2
                if let year1 = afterNext.flatMap(Self.year) {
                    year = year1
                    end = index + 3
                }
            } else {
                // 15 march, 15th of march
                if let day1 = previous.flatMap(Self.day) {
                    day = day1
                    start = index - 1
                } else if previous == "of", let day1 = beforePrevious.flatMap(Self.day) {
                    day = day1
                    start = index - 2
                }
                if let year1 = next.flatMap(Self.year) {
                    year = year1
                    end = index + 2
                }
            }
            if day == nil, year == nil {
                guard isFullName, tokens[index] != "may" || tokens.count == 1 else { continue }
            }
            self.init(prefix: Array(tokens[..<start]), suffix: Array(tokens[end...]), year: year, month: month, day: day)
            return
        }
        return nil
    }

    /// Some ISO date token of `tokens` agrees with the date, with the fact's
    /// other tokens right before and after it.
    func isMatched(byTokens tokens: [String]) -> Bool {
        tokens.indices.contains { index in
            guard index >= prefix.count,
                  index + 1 + suffix.count <= tokens.count,
                  isMatched(byISODate: tokens[index])
            else { return false }
            return Array(tokens[(index - prefix.count)..<index]) == prefix
                && Array(tokens[(index + 1)..<(index + 1 + suffix.count)]) == suffix
        }
    }

    /// `token` is `yyyy-mm` or `yyyy-mm-dd` (optionally followed by a `t`
    /// time) with the same month, and the same year and day where the fact
    /// gives them. A fact with a day needs an ISO date with a day.
    func isMatched(byISODate token: String) -> Bool {
        guard let match = token.wholeMatch(of: #/(\d{4})-(\d{2})(?:-(\d{2}))?(?:t[0-9:.]*)?/#),
              let isoYear = Int(match.1),
              let isoMonth = Int(match.2),
              isoMonth == month
        else { return false }
        if let year, year != isoYear { return false }
        if let day {
            guard let isoDay = match.3.flatMap({ Int($0) }), isoDay == day else { return false }
        }
        return true
    }

    private static func month(_ token: String) -> (Int, isFullName: Bool)? {
        if let index = fullMonths.firstIndex(of: token) { return (index + 1, true) }
        return abbreviatedMonths[token].map { ($0, false) }
    }

    /// `15`, `15th`, `1st`, `2nd`, `3rd`: 1–31.
    private static func day(_ token: String) -> Int? {
        guard let match = token.wholeMatch(of: #/(\d{1,2})(?:st|nd|rd|th)?/#),
              let value = Int(match.1),
              (1...31).contains(value)
        else { return nil }
        return value
    }

    private static func year(_ token: String) -> Int? {
        guard token.wholeMatch(of: #/\d{4}/#) != nil else { return nil }
        return Int(token)
    }
}

/// Per-question metrics. Identifiers and numbers only: never answer text,
/// titles, or evidence.
struct EvalQuestionScore: Codable, Equatable, Sendable {
    let id: String
    let category: EvalQuestion.Category
    let connector: String
    let route: String
    let terminal: String
    let candidateCount: Int
    let evidenceCount: Int
    let latencyMilliseconds: Int
    /// 1-based rank of the expected item among the traced candidates; `nil`
    /// when it is absent or ranking does not apply (see `hitAt6`).
    let expectedRank: Int?
    /// `nil` when the question has no `expectedItemTitle` or no retrieval
    /// stage ran for it (follow-ups on inherited evidence, connector and
    /// file routes, runs that ended without a trace).
    let hitAt6: Bool?
    let hitAt16: Bool?
    /// `nil` when the question has no `expectedItemTitle`.
    let evidenceHit: Bool?
    /// The answer cites a block that backs it: the expected item, an
    /// alternate item, or a block holding the expected facts
    /// (`citationHitBasis`). `nil` when the question has no
    /// `expectedItemTitle`.
    let citationHit: Bool?
    let factsMatched: Bool
    /// Public questions only: true unless the answer came from general
    /// knowledge alone.
    let leaked: Bool?
    /// The answer is raw evidence excerpts instead of a model answer.
    let fallback: Bool
    let answerCorrect: Bool
    /// `answerCorrect` and not a fallback.
    let answerCorrectModel: Bool
    /// What the semantic (vector) step of the last retrieval stage covered;
    /// `nil` when no semantic step ran.
    var semanticSearch: EvalSemanticSearch? = nil
    /// Vector search contributed at least one candidate; `nil` when no
    /// semantic step ran.
    var semantic: Bool? = nil
    /// Why the relevance gate let local evidence in or kept it out: fixed
    /// reason codes and scores, no text. `nil` when no retrieval stage ran.
    var gate: EvalGateReason? = nil
    /// How many of the model answer's cited sentences their blocks back,
    /// counts only. `nil` when no cited model answer was checked.
    var citationSupport: EvalCitationSupport? = nil
    /// The `derive` operation (`count`, `newest`, `oldest`) whose result,
    /// read from the database under test, replaced the written expected
    /// facts; `nil` when they came from the questions file.
    var derivedExpectation: String? = nil
    /// Strict: the answer cites the expected item itself. `nil` when the
    /// question has no `expectedItemTitle`.
    var citationHitExpected: Bool? = nil
    /// What made `citationHit` true, or `none`; `nil` when the question has
    /// no `expectedItemTitle`.
    var citationHitBasis: EvalCitationBasis? = nil
    /// Strict: every expected fact appears in the answer as written, with
    /// no date written another way (`EvalText.DateMatching.literal`).
    /// `factsMatched` also takes an ISO date for a month-name date. `nil`
    /// only in a score not built by `EvalScoring.score`.
    var factsMatchedLiteral: Bool? = nil
    /// `answerCorrect` with `factsMatchedLiteral` in place of `factsMatched`.
    var answerCorrectLiteral: Bool? = nil
    /// `answerCorrectModel` with `factsMatchedLiteral` in place of
    /// `factsMatched`.
    var answerCorrectModelLiteral: Bool? = nil
    /// How many cited and shown items are not about the question; `nil`
    /// when the question has no relevance label.
    var relevance: EvalRelevanceScore? = nil
    /// The answer came within the question's `latencyBudgetMs`; `nil` when
    /// it has none.
    var withinLatencyBudget: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case id, category, connector, route, terminal, candidateCount, evidenceCount
        case latencyMilliseconds = "latencyMs"
        case expectedRank, hitAt6, hitAt16, evidenceHit, citationHit, citationHitExpected, citationHitBasis
        case factsMatched, factsMatchedLiteral, leaked
        case fallback, answerCorrect, answerCorrectModel, answerCorrectLiteral, answerCorrectModelLiteral
        case semanticSearch, semantic, gate, citationSupport, derivedExpectation
        case relevance, withinLatencyBudget
    }

    /// Writes every key; a metric that does not apply is an explicit `null`.
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(category, forKey: .category)
        try container.encode(connector, forKey: .connector)
        try container.encode(route, forKey: .route)
        try container.encode(terminal, forKey: .terminal)
        try container.encode(candidateCount, forKey: .candidateCount)
        try container.encode(evidenceCount, forKey: .evidenceCount)
        try container.encode(latencyMilliseconds, forKey: .latencyMilliseconds)
        try container.encode(expectedRank, forKey: .expectedRank)
        try container.encode(hitAt6, forKey: .hitAt6)
        try container.encode(hitAt16, forKey: .hitAt16)
        try container.encode(evidenceHit, forKey: .evidenceHit)
        try container.encode(citationHit, forKey: .citationHit)
        try container.encode(citationHitExpected, forKey: .citationHitExpected)
        try container.encode(citationHitBasis, forKey: .citationHitBasis)
        try container.encode(factsMatched, forKey: .factsMatched)
        try container.encode(factsMatchedLiteral, forKey: .factsMatchedLiteral)
        try container.encode(leaked, forKey: .leaked)
        try container.encode(fallback, forKey: .fallback)
        try container.encode(answerCorrect, forKey: .answerCorrect)
        try container.encode(answerCorrectModel, forKey: .answerCorrectModel)
        try container.encode(answerCorrectLiteral, forKey: .answerCorrectLiteral)
        try container.encode(answerCorrectModelLiteral, forKey: .answerCorrectModelLiteral)
        try container.encode(semanticSearch, forKey: .semanticSearch)
        try container.encode(semantic, forKey: .semantic)
        try container.encode(gate, forKey: .gate)
        try container.encode(citationSupport, forKey: .citationSupport)
        try container.encode(derivedExpectation, forKey: .derivedExpectation)
        try container.encode(relevance, forKey: .relevance)
        try container.encode(withinLatencyBudget, forKey: .withinLatencyBudget)
    }
}

/// Why an answer's citations count as a citation hit, in the order checked.
enum EvalCitationBasis: String, Codable, Sendable {
    /// It cites the expected item (title and connector).
    case expectedItem = "expected-item"
    /// It cites an item named in `alternateItemTitles`.
    case alternateItem = "alternate-item"
    /// It cites a block that, as the prompt showed it, holds the expected
    /// facts and is tied to the expected item (`EvalFactBlock`).
    case factBlock = "fact-block"
    /// None of these.
    case noHit = "none"
}

/// `CitationSupportTrace` as the results file writes it: numbers, flags and
/// claim-kind codes, never a claim.
struct EvalCitationSupport: Codable, Equatable, Sendable {
    /// Cited sentences of the model's first answer.
    let citedSentences: Int
    /// Of those, the ones whose every claim their blocks hold.
    let supportedSentences: Int
    /// `supportedSentences / citedSentences`; `nil` with no cited sentence.
    let supportedRate: Double?
    /// `CitationSupportCheck.ClaimKind` codes of the first answer's
    /// unsupported claims.
    let unsupportedKinds: [String]
    let unknownCitationIDs: Int
    /// A corrective request was sent.
    let retried: Bool
    /// The corrected answer's supported rate; `nil` when no retry ran or it
    /// cited nothing.
    let retrySupportedRate: Double?
    /// The answer shown was checked and supported.
    let finalSupported: Bool

    init(_ trace: CitationSupportTrace) {
        citedSentences = trace.first.citedSentences
        supportedSentences = trace.first.supportedSentences
        supportedRate = Self.rate(trace.first)
        unsupportedKinds = trace.first.unsupportedKinds
        unknownCitationIDs = trace.first.unknownCitationIDs
        retried = trace.retried
        retrySupportedRate = trace.retry.flatMap(Self.rate)
        finalSupported = trace.finalSupported
    }

    /// The first answer was fully supported.
    var firstSupported: Bool { citedSentences > 0 && supportedSentences == citedSentences && unknownCitationIDs == 0 }

    private static func rate(_ attempt: CitationSupportTrace.Attempt) -> Double? {
        attempt.citedSentences == 0 ? nil : Double(attempt.supportedSentences) / Double(attempt.citedSentences)
    }

    enum CodingKeys: String, CodingKey {
        case citedSentences, supportedSentences, supportedRate, unsupportedKinds, unknownCitationIDs
        case retried, retrySupportedRate, finalSupported
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(citedSentences, forKey: .citedSentences)
        try container.encode(supportedSentences, forKey: .supportedSentences)
        try container.encode(supportedRate, forKey: .supportedRate)
        try container.encode(unsupportedKinds, forKey: .unsupportedKinds)
        try container.encode(unknownCitationIDs, forKey: .unknownCitationIDs)
        try container.encode(retried, forKey: .retried)
        try container.encode(retrySupportedRate, forKey: .retrySupportedRate)
        try container.encode(finalSupported, forKey: .finalSupported)
    }
}

/// `RetrievalGateTrace` as the results file writes it: the gate's fixed
/// reason strings, flags and raw scores, so a lost question says which
/// rule turned its evidence away. No question or evidence text: the reason
/// strings are constants of `EvidenceAcceptancePolicy`.
struct EvalGateReason: Codable, Equatable, Sendable {
    let lexicalAccepted: Bool
    let lexicalReason: String
    /// "none", "scope", "identifier", "keyword" or "named-person".
    let basis: String
    let topicTieFailed: Bool
    let followUp: Bool
    let changedTopic: Bool
    let publicForm: Bool
    let localWording: Bool
    let allowsSemantic: Bool
    let allowsStrictSemantic: Bool
    /// The strict tier's fixed clause code (`RetrievalGateTrace.strictTierClause`).
    let strictTierClause: String
    let semanticAccepted: Bool?
    let semanticReason: String?
    let asksForUserRecord: Bool
    let topCosine: Double?
    let topLexicalCoverage: Double?
    let semanticCoverageIncomplete: Bool
    /// "personal", "general", "unavailable", or `null` when the intent
    /// check was not asked (`RetrievalGateTrace.Intent`).
    let intent: String?
    /// Milliseconds the intent check took; `null` when it did not run.
    let intentLatencyMs: Int?
    /// "classifier", "fallback" or "rules" (`RetrievalGateTrace.IntentDecision`).
    let intentDecision: String

    /// Writes every key; a score that does not apply is an explicit `null`.
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(lexicalAccepted, forKey: .lexicalAccepted)
        try container.encode(lexicalReason, forKey: .lexicalReason)
        try container.encode(basis, forKey: .basis)
        try container.encode(topicTieFailed, forKey: .topicTieFailed)
        try container.encode(followUp, forKey: .followUp)
        try container.encode(changedTopic, forKey: .changedTopic)
        try container.encode(publicForm, forKey: .publicForm)
        try container.encode(localWording, forKey: .localWording)
        try container.encode(allowsSemantic, forKey: .allowsSemantic)
        try container.encode(allowsStrictSemantic, forKey: .allowsStrictSemantic)
        try container.encode(strictTierClause, forKey: .strictTierClause)
        try container.encode(semanticAccepted, forKey: .semanticAccepted)
        try container.encode(semanticReason, forKey: .semanticReason)
        try container.encode(asksForUserRecord, forKey: .asksForUserRecord)
        try container.encode(topCosine, forKey: .topCosine)
        try container.encode(topLexicalCoverage, forKey: .topLexicalCoverage)
        try container.encode(semanticCoverageIncomplete, forKey: .semanticCoverageIncomplete)
        try container.encode(intent, forKey: .intent)
        try container.encode(intentLatencyMs, forKey: .intentLatencyMs)
        try container.encode(intentDecision, forKey: .intentDecision)
    }

    private enum CodingKeys: String, CodingKey {
        case lexicalAccepted, lexicalReason, basis, topicTieFailed, followUp, changedTopic, publicForm
        case localWording, allowsSemantic, allowsStrictSemantic, strictTierClause, semanticAccepted, semanticReason
        case asksForUserRecord, topCosine, topLexicalCoverage, semanticCoverageIncomplete
        case intent, intentLatencyMs, intentDecision
    }

    init(_ gate: RetrievalGateTrace) {
        lexicalAccepted = gate.lexicalAccepted
        lexicalReason = gate.lexicalReason
        basis = gate.basis
        topicTieFailed = gate.topicTieFailed
        followUp = gate.followUp
        changedTopic = gate.changedTopic
        publicForm = gate.publicForm
        localWording = gate.localWording
        allowsSemantic = gate.allowsSemantic
        allowsStrictSemantic = gate.allowsStrictSemantic
        strictTierClause = gate.strictTierClause
        semanticAccepted = gate.semanticAccepted
        semanticReason = gate.semanticReason
        asksForUserRecord = gate.asksForUserRecord
        topCosine = gate.topCosine
        topLexicalCoverage = gate.topLexicalCoverage
        semanticCoverageIncomplete = gate.semanticCoverageIncomplete
        intent = gate.intent?.rawValue
        intentLatencyMs = gate.intentLatencyMs
        intentDecision = gate.intentDecision.rawValue
    }
}

/// `VectorSearchSummary` as the results file writes it: counts only.
struct EvalSemanticSearch: Codable, Equatable, Sendable {
    /// Vector matches returned (each one is a retrieval candidate).
    let matches: Int
    /// Sources whose vectors were scored.
    let searched: Int
    /// Sources still being read when the search stopped waiting.
    let pending: Int
    /// Sources left out by the vector index's memory cap.
    let skipped: Int
    /// The question could not be embedded or searched.
    let failed: Bool

    init(_ summary: VectorSearchSummary) {
        matches = summary.matchCount
        searched = summary.searchedSourceCount
        pending = summary.pendingSourceCount
        skipped = summary.skippedSourceCount
        failed = summary.failed
    }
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
    /// Index chunks the responder reported as cited, as `ChatStore` stores
    /// them with the assistant message for the next turn.
    var citedChunkIDs: [UUID] = []
    /// Sources the answer was read from without citing index chunks.
    var usedSourceIDs: Set<UUID> = []
    /// The source blocks of the last chat request that carried any, by
    /// citation ID, as the model saw them. Empty when no request did.
    var promptBlocks: [String: EvalPromptBlock] = [:]
}

enum EvalScoring {
    /// Terminals that mean the pipeline delivered an answer. Anything else
    /// (`failed`, `cancelled`, `timeout`, `no-trace`, `provider-unavailable`,
    /// `local-no-evidence`, `restricted`, or a terminal added later and not
    /// listed here) can never score as correct.
    static let completedTerminals: Set<String> = [
        "ready", "citation-fallback", "lexical-fallback", "local-not-found", "file-ready",
        "connector-query", "connector-capability", "live-ready",
    ]
    /// Terminals whose answer is raw evidence excerpts, not a model answer.
    static let fallbackTerminals: Set<String> = ["citation-fallback", "lexical-fallback"]
    /// Routes a general-knowledge question may take. Every other route
    /// answers from local data.
    static let publicRoutes: Set<String> = ["casual", "evidence-search"]
    /// Terminals whose answer lists its documents without citation markers,
    /// so the listed documents count as cited.
    static let uncitedDocumentTerminals: Set<String> = ["connector-query"]

    /// 1-based position of the first candidate that belongs to the expected
    /// connector (any connector when empty) and matches the expected title.
    static func rank(
        in candidates: [RetrievalTraceItem],
        expectedTitle: String,
        connector: String
    ) -> Int? {
        candidates
            .firstIndex { matches($0, expectedTitle: expectedTitle, connector: connector) }
            .map { $0 + 1 }
    }

    /// True when the expected item is among the first `k` candidates.
    static func hit(
        at k: Int,
        candidates: [RetrievalTraceItem],
        expectedTitle: String,
        connector: String
    ) -> Bool {
        rank(in: candidates, expectedTitle: expectedTitle, connector: connector).map { $0 <= k } ?? false
    }

    /// - Parameter expectedFactLines: Lines of the expected item that hold an
    ///   expected fact (`EvalFactBlock.expectedFactLines`), read from the
    ///   database under test. Lines of expected-item blocks in the prompt
    ///   are added here.
    static func score(
        _ question: EvalQuestion,
        outcome: EvalAnswerOutcome,
        expectedFactLines: [String] = []
    ) -> EvalQuestionScore {
        let trace = outcome.trace
        let candidates = trace?.candidates ?? []
        let evidence = (trace?.evidence ?? []).map(\.item)
        let citations = (trace?.citations ?? []).map(\.item)
        let title = question.expectedItemTitle
        let hasTitle = !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let connector = question.connector
        let terminal = outcome.terminalOverride ?? trace?.terminal ?? "no-trace"

        func isExpected(_ item: RetrievalTraceItem) -> Bool {
            matches(item, expectedTitle: title, connector: connector)
        }

        let isRanked = hasTitle && trace?.retrievalRan == true
        let expectedRank = isRanked
            ? rank(in: candidates, expectedTitle: title, connector: connector)
            : nil
        func hit(at k: Int) -> Bool? {
            isRanked ? expectedRank.map { $0 <= k } ?? false : nil
        }

        let evidenceHit = hasTitle ? evidence.contains(where: isExpected) : nil
        let listsDocumentsUncited = uncitedDocumentTerminals.contains(trace?.terminal ?? "")
        // Documents a direct answer lists count as cited.
        let cited = listsDocumentsUncited ? evidence : citations
        let citationHitExpected = hasTitle ? cited.contains(where: isExpected) : nil
        let citationHitBasis: EvalCitationBasis? = hasTitle
            ? citationBasis(
                question,
                outcome: outcome,
                citedExpected: citationHitExpected == true,
                cited: cited,
                expectedFactLines: expectedFactLines
            )
            : nil
        let citationHit = citationHitBasis.map { $0 != .noHit }
        let prose = EvalText.prose(of: outcome.answer)
        // A deadline the source writes "March 15" is still right when the
        // answer writes it 2041-03-15; the literal figure is kept alongside.
        let factsMatched = EvalText.containsEveryFact(question.expectedFacts, in: prose, dates: .isoEquivalent)
        let factsMatchedLiteral = EvalText.containsEveryFact(question.expectedFacts, in: prose, dates: .literal)
        let leaked = question.category == .public ? !isGeneralKnowledgeOnly(outcome) : nil
        let fallback = fallbackTerminals.contains(terminal)
        let delivered = completedTerminals.contains(terminal)
            && citationHit != false
            && leaked != true
        let answerCorrect = delivered && factsMatched
        let answerCorrectLiteral = delivered && factsMatchedLiteral
        let milliseconds = outcome.latency.components.seconds * 1_000
            + outcome.latency.components.attoseconds / 1_000_000_000_000_000

        return EvalQuestionScore(
            id: question.id,
            category: question.category,
            connector: connector,
            route: trace?.route ?? "none",
            terminal: terminal,
            candidateCount: candidates.count,
            evidenceCount: evidence.count,
            latencyMilliseconds: Int(milliseconds),
            expectedRank: expectedRank,
            hitAt6: hit(at: 6),
            hitAt16: hit(at: 16),
            evidenceHit: evidenceHit,
            citationHit: citationHit,
            factsMatched: factsMatched,
            leaked: leaked,
            fallback: fallback,
            answerCorrect: answerCorrect,
            answerCorrectModel: answerCorrect && !fallback,
            semanticSearch: trace?.semanticSearch.map(EvalSemanticSearch.init),
            // Every vector match is fused into the ranked candidates, so a
            // match means vector search contributed a candidate.
            semantic: trace?.semanticSearch.map { $0.matchCount > 0 },
            gate: trace?.gate.map(EvalGateReason.init),
            citationSupport: trace?.citationSupport.map(EvalCitationSupport.init),
            derivedExpectation: question.derive?.operation,
            citationHitExpected: citationHitExpected,
            citationHitBasis: citationHitBasis,
            factsMatchedLiteral: factsMatchedLiteral,
            answerCorrectLiteral: answerCorrectLiteral,
            answerCorrectModelLiteral: answerCorrectLiteral && !fallback,
            withinLatencyBudget: question.latencyBudgetMs.map { Int(milliseconds) <= $0 }
        )
    }

    /// The first rule that makes the citations a hit: the expected item, an
    /// alternate item, then a cited block holding the expected facts.
    private static func citationBasis(
        _ question: EvalQuestion,
        outcome: EvalAnswerOutcome,
        citedExpected: Bool,
        cited: [RetrievalTraceItem],
        expectedFactLines: [String]
    ) -> EvalCitationBasis {
        if citedExpected { return .expectedItem }
        let alternates = question.alternateTitles
        if cited.contains(where: { item in
            alternates.contains { EvalText.titleMatches(item.documentTitle, expected: $0) }
        }) {
            return .alternateItem
        }
        guard let trace = outcome.trace, !question.expectedFacts.isEmpty, !outcome.promptBlocks.isEmpty else {
            return .noHit
        }
        // Expected-item blocks the model was shown also tell what the fact
        // line says.
        let shownExpectedLines = trace.evidence
            .filter { matches($0.item, expectedTitle: question.expectedItemTitle, connector: question.connector) }
            .compactMap { outcome.promptBlocks[$0.citationID] }
            .flatMap { EvalFactBlock.factLines(in: $0.content, facts: question.expectedFacts) }
        let factLines = expectedFactLines + shownExpectedLines
        let backed = trace.citations.contains { citation in
            guard let block = outcome.promptBlocks[citation.citationID] else { return false }
            return EvalFactBlock.supports(
                block,
                connectorKind: citation.item.connectorKind,
                question: question,
                expectedFactLines: factLines
            )
        }
        return backed ? .factBlock : .noHit
    }

    /// True when nothing local reached the answer: the route is one a
    /// general-knowledge question may take, no local content was used, and
    /// the text carries no citation ID. Without a trace only the text can be
    /// checked.
    private static func isGeneralKnowledgeOnly(_ outcome: EvalAnswerOutcome) -> Bool {
        guard CitationValidator.citationIDs(in: outcome.answer).isEmpty else { return false }
        guard let trace = outcome.trace else { return true }
        return publicRoutes.contains(trace.route)
            && trace.evidence.isEmpty
            && CitationValidator.citationIDs(in: trace.answer).isEmpty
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
