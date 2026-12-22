import Foundation

struct EvidenceAcceptance: Equatable, Sendable {
    let accepted: Bool
    let reason: String
    /// What let the evidence in; `.none` when rejected.
    var basis: Basis = .none

    enum Basis: Equatable, Sendable {
        case none
        /// An explicit source scope.
        case scope
        /// An exact identifier such as `AUR-042`. In a general-knowledge
        /// question only the chunks holding it may be used.
        case identifier
        /// The question's own words overlap a chunk (and the question is
        /// personal, names a local item, or matches a chunk strongly).
        case keyword
        /// A personal question about someone ("What did Karan send?") whose
        /// name a chunk holds: only the chunks naming them may be used.
        case namedPerson
    }
}

/// Decides whether retrieved local evidence may shape an answer, or whether
/// the question is answered from general knowledge.
///
/// The decision rests on the question's wording (`QuestionForm`) and on
/// absolute evidence, never on rank (even an unrelated result is always
/// ranked "first"):
///
/// - An explicit source scope with any evidence, or an exact distinctive
///   identifier, always lets it in.
/// - A general-knowledge form ("what is", "explain", "why does", "is it safe
///   to …", "best practices", "X vs Y", after any lead-in such as "So," or
///   "Can you") lets nothing in unless it names a local item: a proper noun
///   after "the" or a possessive that is a retrieved chunk's title and that
///   chunk matched every term ("Why is the Aurora launch delayed?"), a person
///   known from contacts or messages, or "Who is <contact>?".
/// - Any other question uses the per-chunk keyword rules when it is personal
///   ("my", "did I", "me"), asks for a private attribute ("the wifi
///   password"), or names a local item (`LocalAnchor`). Without any of these
///   ("Japan travel tips", "Kubernetes?") only a strong match counts: one
///   chunk matching every term, two at least, with a title or metadata hit.
/// - Meaning alone (`evaluateSemantic`, cosine ≥
///   `RetrievalConfiguration.semanticAcceptanceThreshold`) counts only for a
///   scoped question, or a non-general one that is personal or names a local
///   item.
struct EvidenceAcceptancePolicy: Sendable {
    /// - Parameter changedTopic: The question is a "what about …" follow-up
    ///   whose new words no evidence tied to the conversation. It is judged on
    ///   `overlapPrompt` (its new words), and only personal wording, a private
    ///   attribute, a known person or an identifier can make it local.
    func evaluate(
        prompt: String,
        scope: Set<SourceConnectorKind>?,
        lexical: EvidenceSearchResult,
        overlapPrompt: String? = nil,
        changedTopic: Bool = false
    ) -> EvidenceAcceptance {
        guard !lexical.evidence.isEmpty else {
            return EvidenceAcceptance(accepted: false, reason: "no lexical evidence")
        }
        if scope != nil {
            return EvidenceAcceptance(
                accepted: true,
                reason: "explicit source scope with available evidence",
                basis: .scope
            )
        }
        if hasMatchingDistinctiveIdentifier(prompt: prompt, evidence: lexical.evidence) {
            return EvidenceAcceptance(
                accepted: true,
                reason: "exact distinctive identifier matched",
                basis: .identifier
            )
        }
        let form = QuestionForm(prompt)
        let anchor = LocalAnchor(form: form, evidence: lexical.evidence)
        let overlap = overlapPrompt ?? prompt
        // "When is printer ink due?", "What's on the packing list?", "What
        // about the lasagna recipe?" after another topic: the question's
        // subject is the top candidate's title. Checked before every other
        // rule, follow-up topic changes included.
        if namesLocalRecord(form, top: lexical.evidence.first, changedTopic: changedTopic) {
            return EvidenceAcceptance(accepted: true, reason: "question names a local record by its title", basis: .keyword)
        }
        if form.isPublic {
            if let contact = anchor.contactAnswer {
                return EvidenceAcceptance(accepted: true, reason: "question names a known contact: \(contact)", basis: .keyword)
            }
            // "What is the Kubernetes cluster?": a definition of "the <name>
            // <thing>" is general unless the name is a person or the thing
            // is an attribute of a record ("the Zephyr budget").
            let definitionOfAThing = form.isDefinitionOfANamedThing && !anchor.personActor
            guard anchor.overridesPublicForm, !changedTopic, !definitionOfAThing else {
                return EvidenceAcceptance(
                    accepted: false,
                    reason: "public knowledge form has no distinctive local identifier"
                )
            }
            let implicit = evaluateImplicit(prompt: overlap, evidence: lexical.evidence, singleEntityNeedsTitle: true)
            if !implicit.accepted, anchor.definiteProperNoun {
                // "What does the Aurora plan cost?": the record is named by
                // its title even when the asked-for field is missing.
                return EvidenceAcceptance(accepted: true, reason: "named local item by title", basis: .keyword)
            }
            return implicit.marked(reasonPrefix: "named local item; ")
        }
        let isLocal = form.isLocalWording
            || anchor.person
            || (!changedTopic && anchor.namesLocalItem)
        if isLocal {
            // One long word alone ("vitamin") names a local item only in a
            // question about the user, or as the item's title.
            let implicit = evaluateImplicit(
                prompt: overlap,
                evidence: lexical.evidence,
                requiresSupportingTerm: changedTopic,
                singleEntityNeedsTitle: !form.isPersonal
            )
            // "What did Karan send?": the person the user asks about is in
            // the chunk, even when nothing else the question says is.
            if !implicit.accepted, form.isPersonal, !form.actorNames.isEmpty,
               lexical.evidence.contains(where: { Self.names(form.actorNames, in: $0) }) {
                return EvidenceAcceptance(accepted: true, reason: "personal question names a person in the evidence", basis: .namedPerson)
            }
            return implicit
        }
        return EvidenceAcceptance(
            accepted: false,
            reason: changedTopic
                ? "changed topic is neither personal nor tied to the conversation"
                : "no local anchor and no strong keyword match"
        )
    }

    /// Whether the question's subject is `top`'s title: every subject word
    /// (its content words without question, attribute, time and source
    /// words) is in the title, and there are two at least, or one for a
    /// reminder, event, contact or conversation, whose titles are short.
    /// Question and source words the title itself holds stay subject words
    /// ("the packing list" → "Packing list", "the lasagna recipe").
    ///
    /// A question in a general-knowledge form, or a follow-up that changed
    /// the topic, names a record only when its wording points at a record
    /// and not at the topic a note is named after ("What is Rust ownership?"
    /// over a note titled "Rust ownership"): the record is a reminder,
    /// event, contact or conversation; or the question uses a record word
    /// the title holds ("list", "recipe", "note"); or, outside a changed
    /// topic, it refers to the record with a determiner that is not merely
    /// part of a definition ("What's on the packing list?", "What's in the
    /// book club note?", but not "What is the Kubernetes cluster?").
    func namesLocalRecord(_ form: QuestionForm, top: RetrievalEvidence?, changedTopic: Bool = false) -> Bool {
        guard let top else { return false }
        let title = SourceVocabulary.normalize(top.sourceTitle).tokens
        let titleWords = Set(title)
        func inTitle(_ word: String) -> Bool {
            titleWords.contains(word) || title.contains { titleWord in
                min(titleWord.count, word.count) >= 4 && (titleWord.hasPrefix(word) || word.hasPrefix(titleWord))
                    && abs(titleWord.count - word.count) <= 3
            }
        }
        func isSubjectWord(_ word: String) -> Bool {
            guard word.count > 1, !FollowUpResolver.functionWords.contains(word) else { return false }
            // A frame or request word the title itself holds is part of the
            // record's name ("Packing list", "Lasagna recipe").
            if Self.recordStopWords.contains(word) || Self.recordFrameWords.contains(word) {
                return inTitle(word) && !Self.recordFrameExclusions.contains(word)
            }
            return true
        }
        let subject = form.tokens.filter(isSubjectWord)
        guard !subject.isEmpty, subject.allSatisfy(inTitle) else { return false }
        let shortTitled = Self.shortTitledKinds.contains(top.sourceType)
        guard Set(subject).count >= 2 || shortTitled else { return false }

        let restricted = form.isPublic || (changedTopic && !form.isLocalWording)
        guard restricted else { return true }
        if shortTitled { return true }
        if form.tokens.contains(where: { Self.recordNouns.contains($0) && inTitle($0) }) { return true }
        if changedTopic { return false }
        let tokens = form.tokens
        let refersByDeterminer = tokens.indices.contains { index in
            Self.definiteDeterminers.contains(tokens[index]) && index + 1 < tokens.count
                && isSubjectWord(tokens[index + 1])
        }
        guard refersByDeterminer else { return false }
        // "What is the Kubernetes cluster?", "Tell me about the Rust
        // ownership": a definition opener, then only a determiner and the
        // title's words.
        if let opener = Self.publicKnowledgeOpener(in: tokens.joined(separator: " ")) {
            let tail = tokens.dropFirst(opener.split(separator: " ").count)
            if tail.allSatisfy({ Self.definiteDeterminers.contains($0) || isSubjectWord($0) }) { return false }
        }
        return true
    }

    private static let shortTitledKinds: Set<String> = [
        SourceConnectorKind.reminders.rawValue, SourceConnectorKind.calendar.rawValue,
        SourceConnectorKind.contacts.rawValue, SourceConnectorKind.messages.rawValue,
    ]

    /// Words that name a kind of record, not a topic: "the packing list",
    /// "the lasagna recipe", "the book club note".
    private static let recordNouns: Set<String> = FollowUpResolver.sourceWords.union([
        "list", "lists", "checklist", "recipe", "reminder", "event", "meeting", "document", "doc", "memo",
    ])

    private static let definiteDeterminers: Set<String> = ["the", "this", "that", "these", "those", "your"]

    /// Never a subject word.
    private static let recordStopWords: Set<String> = FollowUpResolver.functionWords
        .union(FollowUpResolver.speakerWords)
        .union(FollowUpResolver.requestVerbs)
        .union(FollowUpResolver.timeWords)
        .union([
            "about", "on", "in", "for", "anything", "something", "any", "some", "there", "the",
            "should", "need", "supposed", "happening", "else", "soon", "yet", "still",
        ])

    /// Never a subject word, even in a title.
    private static let recordFrameExclusions: Set<String> = [
        "about", "on", "in", "for", "the", "anything", "something", "i", "me", "my", "we", "our", "you",
    ]

    /// Asked about a record, a subject word only when the title holds it.
    private static let recordFrameWords: Set<String> = FollowUpResolver.attributeQuestionWords
        .union(FollowUpResolver.sourceWords)
        .union([
            "due", "deadline", "date", "time", "when", "where", "cost", "price", "status", "left",
            "recipe", "list", "reminder", "event", "meeting", "file", "document",
        ])

    func evaluate(
        prompt: String,
        intent: ChatQueryIntent,
        lexical: EvidenceSearchResult
    ) -> EvidenceAcceptance {
        guard !lexical.evidence.isEmpty else {
            return EvidenceAcceptance(accepted: false, reason: "no lexical evidence")
        }

        switch intent {
        case .explicitLocal:
            return EvidenceAcceptance(accepted: true, reason: "explicit local request with available evidence")
        case .implicitLocal:
            return evaluateImplicit(prompt: prompt, evidence: lexical.evidence)
        case .general:
            guard containsDistinctiveIdentifier(in: prompt) else {
                return EvidenceAcceptance(
                    accepted: false,
                    reason: "general request has no distinctive local identifier"
                )
            }
            return evaluateImplicit(prompt: prompt, evidence: lexical.evidence)
        case .casual, .liveMac, .restricted:
            return EvidenceAcceptance(accepted: false, reason: "intent does not permit local evidence")
        }
    }

    /// In a general-knowledge question accepted by identifier, only the
    /// chunks that hold the identifier ("What is COVID-19?").
    func chunksHoldingIdentifier(prompt: String, in result: EvidenceSearchResult) -> EvidenceSearchResult {
        let identifiers = distinctiveIdentifiers(in: prompt).map { $0.lowercased() }
        let kept = result.evidence.filter { item in
            let text = [item.sourceTitle, item.sourcePath, item.excerpt].joined(separator: " ").lowercased()
            return identifiers.contains { text.contains($0) }
        }
        return result.replacing(evidence: kept.enumerated().map { index, item in item.withCitationID("S\(index + 1)") })
    }

    // MARK: Meaning

    /// Whether meaning alone may activate local evidence for this question:
    /// it names a source; or it is not a general-knowledge form and is
    /// personal, asks for a private attribute, or names a local item found in
    /// `lexical` (`LocalAnchor`).
    func allowsSemanticAcceptance(
        prompt: String,
        scope: Set<SourceConnectorKind>?,
        lexical: EvidenceSearchResult = .empty,
        changedTopic: Bool = false
    ) -> Bool {
        if scope != nil { return true }
        let form = QuestionForm(prompt)
        guard !form.isPublic else { return false }
        if form.isLocalWording { return true }
        // Meaning may rescue a question that names a person or a local item
        // by its proper name ("What did Riya mention about the hall?"), not
        // one that only shares a common word with a title.
        let anchor = LocalAnchor(form: form, evidence: lexical.evidence)
        return anchor.personActor || (!changedTopic && anchor.definiteProperNoun)
    }

    /// A general-knowledge question that names nothing local: one accepted
    /// only by its identifier reads only the chunks holding it.
    func isGeneralQuestionNamingNothingLocal(prompt: String, lexical: EvidenceSearchResult) -> Bool {
        let form = QuestionForm(prompt)
        return form.isPublic && !LocalAnchor(form: form, evidence: lexical.evidence).overridesPublicForm
    }

    /// Accepts the evidence of a hybrid search by meaning: some chunk's raw
    /// cosine reaches `configuration.semanticAcceptanceThreshold`, and the
    /// question allows it (`allowed`, from `allowsSemanticAcceptance`). The
    /// caller keeps only the vector-supported evidence
    /// (`semanticallySupported`).
    func evaluateSemantic(
        allowed: Bool,
        result: EvidenceSearchResult,
        configuration: RetrievalConfiguration = .standard
    ) -> EvidenceAcceptance {
        guard allowed else {
            return EvidenceAcceptance(
                accepted: false,
                reason: "question is neither personal, about a local item, nor source-scoped"
            )
        }
        let best = result.evidence.compactMap(\.signals.cosineSimilarity).max()
        guard let best, best >= configuration.semanticAcceptanceThreshold else {
            return EvidenceAcceptance(
                accepted: false,
                reason: result.semanticCoverageIncomplete
                    ? "no semantic match; meaning-based index incomplete"
                    : "semantic similarity below threshold"
            )
        }
        return EvidenceAcceptance(
            accepted: true,
            reason: "semantic match on a personal or scoped question"
        )
    }

    func evaluateSemantic(
        prompt: String,
        scope: Set<SourceConnectorKind>?,
        result: EvidenceSearchResult,
        configuration: RetrievalConfiguration = .standard
    ) -> EvidenceAcceptance {
        evaluateSemantic(
            allowed: allowsSemanticAcceptance(prompt: prompt, scope: scope, lexical: result),
            result: result,
            configuration: configuration
        )
    }

    /// The evidence a meaning-only acceptance may keep: chunks the vector
    /// search scored at the acceptance threshold. Keyword-only chunks were
    /// already judged too weak.
    func semanticallySupported(
        _ result: EvidenceSearchResult,
        configuration: RetrievalConfiguration = .standard
    ) -> EvidenceSearchResult {
        let kept = result.evidence.filter {
            ($0.signals.cosineSimilarity ?? -1) >= configuration.semanticAcceptanceThreshold
        }
        let isConfident = kept.contains {
            ($0.signals.cosineSimilarity ?? -1) >= configuration.confidentSemanticSimilarity
        }
        return result.replacing(
            evidence: kept.enumerated().map { index, item in item.withCitationID("S\(index + 1)") },
            isLowConfidence: kept.isEmpty || !isConfident || result.semanticCoverageIncomplete
        )
    }

    /// Accepted keyword evidence enriched by the vector search, for a
    /// question that is neither personal nor scoped: a chunk only the vector
    /// search found stays only at the acceptance threshold ("same broad
    /// topic" chunks do not ride along).
    func keepingKeywordOrCloseChunks(
        _ result: EvidenceSearchResult,
        configuration: RetrievalConfiguration = .standard
    ) -> EvidenceSearchResult {
        let kept = result.evidence.filter { item in
            guard item.signals.lexicalScore == nil, let cosine = item.signals.cosineSimilarity else { return true }
            return cosine >= configuration.semanticAcceptanceThreshold
        }
        guard kept.count != result.evidence.count else { return result }
        return result.replacing(evidence: kept.enumerated().map { index, item in item.withCitationID("S\(index + 1)") })
    }

    // MARK: Follow-ups

    /// Whether the evidence ties a follow-up's new words to the conversation
    /// it continues: one chunk holds a new word and either a word of the
    /// earlier questions or belongs to a document the previous answer cited.
    /// "What about Kubernetes?" after a question about the Aurora launch is
    /// not tied by a Kubernetes note that never mentions Aurora.
    func tiesNewTopic(
        newTerms: [String],
        earlierQuestions: [String],
        evidence: [RetrievalEvidence],
        cited: [RetrievalEvidence]
    ) -> Bool {
        let newStems = Set(newTerms.map(Self.stem))
        guard !newStems.isEmpty else { return true }
        let earlierStems = Set(earlierQuestions.flatMap(contentTokens).map(Self.stem))
            .subtracting(newStems)
        let citedTitles = Set(cited.map(\.sourceTitle))
        let citedPaths = Set(cited.map(\.sourcePath).filter { !$0.isEmpty })
        if cited.contains(where: { !stems(of: $0).isDisjoint(with: newStems) }) { return true }
        return evidence.contains { item in
            let words = stems(of: item)
            guard !words.isDisjoint(with: newStems) else { return false }
            let fromCitedDocument = citedTitles.contains(item.sourceTitle)
                && (item.sourcePath.isEmpty || citedPaths.isEmpty || citedPaths.contains(item.sourcePath))
            return fromCitedDocument || !words.isDisjoint(with: earlierStems)
        }
    }

    private func stems(of item: RetrievalEvidence) -> Set<String> {
        Set(contentTokens(in: [item.sourceTitle, item.excerpt].joined(separator: " ")).map(Self.stem))
    }

    /// Crude plural folding, enough to match "invoice" with "invoices".
    private static func stem(_ token: String) -> String {
        if token.count > 4, token.hasSuffix("ies") { return String(token.dropLast(3)) + "y" }
        if token.count > 4, token.hasSuffix("es"), !token.hasSuffix("ses") { return String(token.dropLast(2)) }
        if token.count > 3, token.hasSuffix("s"), !token.hasSuffix("ss") { return String(token.dropLast()) }
        return token
    }

    // MARK: Identifiers

    /// True when `prompt` names something by an identifier such as `AUR-042`,
    /// which only local sources can know.
    func containsDistinctiveIdentifier(in prompt: String) -> Bool {
        !distinctiveIdentifiers(in: prompt).isEmpty
    }

    private func hasMatchingDistinctiveIdentifier(
        prompt: String,
        evidence: [RetrievalEvidence]
    ) -> Bool {
        let identifiers = distinctiveIdentifiers(in: prompt)
        guard !identifiers.isEmpty else { return false }
        let evidenceText = evidence.map {
            [$0.sourceTitle, $0.sourcePath, $0.excerpt].joined(separator: " ")
        }.joined(separator: " ").lowercased()
        return identifiers.contains { evidenceText.contains($0.lowercased()) }
    }

    private func distinctiveIdentifiers(in text: String) -> [String] {
        let pattern = #"\b(?=[A-Za-z0-9_-]*[A-Za-z])(?=[A-Za-z0-9_-]*\d)[A-Za-z0-9]+(?:[-_][A-Za-z0-9]+)+\b"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return expression.matches(in: text, range: range).compactMap { match in
            guard let matchRange = Range(match.range, in: text) else { return nil }
            return String(text[matchRange])
        }
    }

    // MARK: Question form

    /// The opening words that make a question a general-knowledge request
    /// ("what is", "explain", "what's", "why does", …), or `nil` when it does
    /// not open like one. The opener is returned as written, so its word
    /// count is the number of tokens it covers.
    ///
    /// - Parameter normalizedText: `SourceVocabulary.normalize(_:).text`,
    ///   lead-ins removed (`QuestionForm.strippingLeadIns`).
    static func publicKnowledgeOpener(in normalizedText: String) -> String? {
        publicKnowledgeOpeners.first { normalizedText.hasPrefix($0 + " ") }
    }

    /// Openers of a general-knowledge request. Contractions are listed as
    /// `SourceVocabulary.normalize` writes them ("what's" is "what s").
    /// Past-tense openers ("why did", "when was") are left out: they ask
    /// about events, and the user's own events are local.
    static let publicKnowledgeOpeners = [
        "what is", "what are", "who is", "who are", "define", "explain",
        "how does", "how do", "teach me", "write", "translate",
        "what s", "whats", "what re", "who s", "who re",
        "why is", "why are", "why does", "why do", "why s",
        "what does", "what do",
        "who invented", "who discovered", "who founded", "what causes",
        "tell me about", "tell me how", "tell me why", "describe", "summarize", "summarise",
        "recommend", "suggest", "show me how",
    ]

    /// Openers that are general-knowledge only with a closing word that asks
    /// for a meaning or function ("What does UTF-8 mean?", "What does a VPN
    /// do?"); "What does the contract say about notice?" is about a record.
    static let conditionalOpeners: [String: Set<String>] = [
        "what does": ["mean", "means", "do", "for", "stand", "work", "cost"],
        "what do": ["mean", "do", "for", "stand", "call", "eat", "need"],
    ]

    /// Phrases that ask for general advice or comparison wherever they stand:
    /// "Kubernetes best practices", "Rust vs Python", "Japan travel tips".
    static let generalAdvicePhrases = [
        "best practice", "best practices", "best time to", "best way to", "best place to",
        "tips", "tip for", "tips for", "how to", "vs", "versus", "explained", "for beginners",
        "for kids", "for dummies", "recipe", "recipes", "formula", "benefits", "benefits of",
        "pros and cons", "which is better", "difference between", "learn about", "want to learn",
        "want to know", "guide to", "tutorial", "examples of", "definition of", "meaning of",
        "history of", "facts about", "overview of", "introduction to", "is it worth", "worth it",
        "should i", "should we", "examples", "example of",
    ]

    /// True when `prompt` is a general-knowledge request: a public opener,
    /// a dummy-`it` frame or an advice phrase, and no word that makes it
    /// about the user or their sources.
    static func isPublicKnowledgeForm(_ prompt: String) -> Bool {
        QuestionForm(prompt).isPublic
    }

    static func isPublicKnowledgeForm(tokens: [String]) -> Bool {
        QuestionForm(tokens: tokens).isPublic
    }

    /// The question's words as `SourceVocabulary.normalize` gives them.
    static func canonicalTokens(_ prompt: String) -> [String] {
        SourceVocabulary.normalize(prompt).tokens
    }

    /// Words that put the user in the question: "my", "our", "did I", "I
    /// sent", "am I", "are we meeting", "when do I", "do I have", "do I owe",
    /// "did Karan send me", "will Riya call". "How do I call a function?",
    /// "Can I fly with a power bank?", "Explain it to me", "Is it safe for
    /// me?" and "Tell me about …" are generic and do not.
    static func isPersonal(_ rawTokens: [String]) -> Bool {
        let tokens = QuestionForm.strippingLeadIns(rawTokens)
        if tokens.contains(where: possessives.contains) { return true }
        for index in tokens.indices {
            let token = tokens[index]
            let previous = index > 0 ? tokens[index - 1] : nil
            let next = index + 1 < tokens.count ? tokens[index + 1] : nil
            switch token {
            case "i", "we":
                if let previous, pastAuxiliaries.contains(previous) { return true }
                if previous == "am" { return true }
                // "Are we meeting Riya?", "Were we staying there?"
                if let previous, ["are", "were"].contains(previous),
                   let next, next.count > 4, next.hasSuffix("ing") {
                    return true
                }
                // "We're meeting at noon".
                if token == "we", next == "re", index + 2 < tokens.count,
                   tokens[index + 2].count > 4, tokens[index + 2].hasSuffix("ing") {
                    return true
                }
                if let previous, genericAuxiliaries.contains(previous) {
                    // "Do I have a meeting?" (not "Do I have to pay tax?"),
                    // "Do I owe him?"; nothing else after "how/can/should do I".
                    if next == "have", index + 2 >= tokens.count || tokens[index + 2] != "to" { return true }
                    if next == "owe" { return true }
                    // "When do I fly?", "Where do I stay?".
                    if previous == "do", index >= 2, ["when", "where", "what"].contains(tokens[index - 2]) {
                        return true
                    }
                    continue
                }
                if let next, pastAuxiliaries.contains(next) || personalVerbs.contains(next)
                    || (next.count > 4 && next.hasSuffix("ed")) {
                    return true
                }
            case "am":
                if next == "i" { return true }
            case "me", "us":
                if isUserAsRecordObject(at: index, in: tokens) { return true }
            default:
                // "Did Karan send the invoice?", "Will Riya call?": someone
                // else doing something the user is waiting on.
                if objectVerbs.contains(token), index >= 2,
                   thirdPersonAuxiliaries.contains(tokens[index - 2]),
                   !FollowUpResolver.functionWords.contains(tokens[index - 1]),
                   !["i", "we", "you"].contains(tokens[index - 1]) {
                    return true
                }
            }
        }
        return false
    }

    /// Whether the "me"/"us" at `index` is the user on the receiving end of
    /// a record: "Who emailed me?", "Riya told me", "Karan owes us", "Did
    /// Karan send me the invoice?", "Did Riya recommend me a place?",
    /// "Remind me what Riya said". A request to the assistant is not, whatever
    /// its verb: "Tell me about …", "Recommend me a recipe", "Find me the
    /// best time to …", "Can you write me a haiku?", "Explain it to me".
    static func isUserAsRecordObject(at index: Int, in tokens: [String]) -> Bool {
        guard index > 0 else { return false }
        let verb = tokens[index - 1]
        // "Remind me what Riya said": recalling the user's own record.
        if verb == "remind" { return true }
        // "Did Riya <verb> me", "Has Karan sent me", "Does Karan owe us",
        // "Will Sam call me": someone other than the assistant does it to
        // the user. After "does/will" only a record verb counts ("Will it
        // make me sleepy?" is generic).
        if index >= 3, !Self.nonRecordSubjects.contains(tokens[index - 2]),
           !FollowUpResolver.functionWords.contains(verb) {
            let auxiliary = tokens[index - 3]
            if pastAuxiliaries.contains(auxiliary) && auxiliary != "was" && auxiliary != "were" { return true }
            if ["does", "do", "will", "would"].contains(auxiliary), baseRecordVerbs.contains(verb) { return true }
        }
        // "Who sent me …", "Riya told me", "Karan owes us": a past or
        // third-person record verb, never an imperative.
        return pastRecordVerbs.contains(verb)
    }

    static func mentionsLocalMaterial(_ normalizedText: String) -> Bool {
        let padded = " \(normalizedText) "
        if localMaterialPhrases.contains(where: { padded.contains(" \($0) ") }) { return true }
        // "Find the email from Karan", "Search my notes": a search of the
        // user's sources, not "Find me the best time to visit Japan".
        let tokens = normalizedText.split(separator: " ").map(String.init)
        return tokens.contains(where: searchVerbs.contains)
            && tokens.contains(where: FollowUpResolver.sourceWords.contains)
    }

    /// Whether a chunk holds one of `names`, in its title, text or metadata
    /// (a mail's sender, a conversation's participants).
    static func names(_ names: [String], in item: RetrievalEvidence) -> Bool {
        let text = ([item.sourceTitle, item.excerpt] + item.metadata.values).joined(separator: " ")
        let words = Set(SourceVocabulary.normalize(text).tokens)
        return names.contains(where: words.contains)
    }

    /// Only the chunks that name one of `names`.
    func keepingChunksNaming(_ names: [String], in result: EvidenceSearchResult) -> EvidenceSearchResult {
        guard !names.isEmpty else { return result }
        let kept = result.evidence.filter { Self.names(names, in: $0) }
        guard kept.count != result.evidence.count else { return result }
        return result.replacing(evidence: kept.enumerated().map { index, item in item.withCitationID("S\(index + 1)") })
    }

    private static let possessives: Set<String> = [
        "my", "mine", "myself", "our", "ours", "ourselves",
    ]

    /// "did I", "have we", "I was", "we had".
    private static let pastAuxiliaries: Set<String> = [
        "did", "have", "had", "was", "were", "ve",
    ]

    /// "How do I …", "Can I …", "Should we …": a generic person.
    private static let genericAuxiliaries: Set<String> = [
        "do", "does", "can", "could", "should", "would", "will", "may", "might", "must", "shall",
    ]

    /// "I sent", "we agreed": what the user did or holds.
    private static let personalVerbs: Set<String> = [
        "got", "sent", "said", "told", "wrote", "saved", "paid", "bought", "put", "left",
        "owe", "met", "made", "took", "gave", "read", "set", "kept", "spent", "heard", "saw",
        "chose", "lent", "lost", "found", "brought", "drove", "flew", "ate",
    ]

    /// Base-form verbs of someone doing something for the user; personal
    /// only after "did/does/will/has <someone>".
    private static let objectVerbs: Set<String> = [
        "send", "email", "text", "message", "tell", "remind", "invite", "pay", "call", "reply",
        "replied", "sent", "emailed", "texted", "messaged", "called", "invited", "paid",
    ]

    private static let thirdPersonAuxiliaries: Set<String> = ["did", "does", "will", "has"]

    /// Not someone doing something to the user: the assistant, the user,
    /// or a dummy subject.
    private static let nonRecordSubjects: Set<String> = [
        "you", "u", "i", "we", "it", "this", "that", "there",
    ]

    /// "Does Karan owe me", "Will Riya call us".
    private static let baseRecordVerbs: Set<String> = [
        "owe", "send", "email", "text", "call", "phone", "pay", "invite", "message", "tell",
        "remind", "ask", "lend", "charge", "bill", "forward", "reply", "ping", "mail", "cc",
    ]

    /// Verbs of something done to the user, in forms that are never an
    /// imperative: "Who emailed me?", "Riya told me", "Karan owes us".
    private static let pastRecordVerbs: Set<String> = [
        "told", "sent", "emailed", "texted", "called", "phoned", "paid", "invited", "messaged",
        "owes", "owed", "gave", "asked", "lent", "promised", "charged", "billed", "forwarded",
        "wrote", "showed", "reminded", "pinged", "mailed", "offered", "cc", "ccd", "replied",
        "sends", "emails", "texts", "calls", "pays", "invites", "messages", "tells",
    ]

    private static let localMaterialPhrases = [
        "connected", "local", "indexed", "this repo", "this file", "this folder", "according to",
    ]

    private static let searchVerbs: Set<String> = ["search", "find", "look", "lookup"]

    // MARK: Keyword overlap

    /// Each chunk is judged on its own words. Pooling the words of every
    /// retrieved chunk would make acceptance easier the more chunks a source
    /// contributes (up to six whole chunks since evidence is per document).
    private func evaluateImplicit(
        prompt: String,
        evidence: [RetrievalEvidence],
        requiresSupportingTerm: Bool = false,
        singleEntityNeedsTitle: Bool = false
    ) -> EvidenceAcceptance {
        if hasMatchingDistinctiveIdentifier(prompt: prompt, evidence: evidence) {
            return EvidenceAcceptance(
                accepted: true,
                reason: "exact distinctive identifier matched",
                basis: .identifier
            )
        }
        let queryTokens = contentTokens(in: prompt)
        guard !queryTokens.isEmpty else {
            return EvidenceAcceptance(accepted: false, reason: "no significant query terms")
        }
        let reasons = evidence.compactMap { item in
            acceptanceReason(
                queryTokens: queryTokens,
                evidenceText: [item.sourceTitle, item.sourcePath, item.excerpt].joined(separator: " "),
                title: singleEntityNeedsTitle ? Set(contentTokens(in: item.sourceTitle)) : nil,
                requiresSupportingTerm: requiresSupportingTerm
            )
        }
        if let reason = reasons.first {
            return EvidenceAcceptance(accepted: true, reason: reason, basis: .keyword)
        }
        return EvidenceAcceptance(accepted: false, reason: "lexical overlap below absolute threshold")
    }

    /// - Parameter title: When given, a single long word counts only if the
    ///   chunk's title holds it.
    private func acceptanceReason(
        queryTokens: [String],
        evidenceText: String,
        title: Set<String>?,
        requiresSupportingTerm: Bool
    ) -> String? {
        let evidenceTokens = Set(contentTokens(in: evidenceText))
        let overlap = Set(queryTokens).intersection(evidenceTokens)
        let distinctiveOverlap = overlap.filter {
            $0.count >= 4 && !Self.genericInternalTerms.contains($0)
        }

        if !distinctiveOverlap.isEmpty && overlap.count >= 2 {
            return "distinctive entity and supporting term matched"
        }
        if !requiresSupportingTerm,
           distinctiveOverlap.contains(where: { $0.count >= 7 && (title?.contains($0) ?? true) }) {
            return "distinctive entity matched"
        }
        if containsSignificantPhrase(queryTokens: queryTokens, in: evidenceText) {
            return "significant lexical phrase matched"
        }
        return nil
    }

    private func containsSignificantPhrase(queryTokens: [String], in evidenceText: String) -> Bool {
        guard queryTokens.count >= 2 else { return false }
        let normalizedEvidence = contentTokens(in: evidenceText).joined(separator: " ")
        for index in 0..<(queryTokens.count - 1) {
            let first = queryTokens[index]
            let second = queryTokens[index + 1]
            guard first.count + second.count >= 11 else { continue }
            if normalizedEvidence.contains("\(first) \(second)") {
                return true
            }
        }
        return false
    }

    func contentTokens(in text: String) -> [String] {
        text.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { $0.count > 1 && !Self.stopWords.contains($0) }
    }

    private static let stopWords: Set<String> = [
        "a", "an", "and", "are", "as", "at", "be", "by", "did", "do", "does", "for",
        "from", "give", "how", "i", "in", "is", "it", "me", "my", "of", "on", "our",
        "the", "this", "to", "was", "we", "were", "what", "when", "where", "which", "who",
        "why", "with", "you"
    ]

    private static let genericInternalTerms: Set<String> = [
        "action", "approved", "attended", "beta", "blockers", "changed", "codename", "customer",
        "date", "deadline", "decision", "design", "document", "handoff", "index", "internal",
        "launch", "local", "make", "migration", "owner", "owns", "plan", "planning", "project",
        "recorded", "release", "review", "rollback", "ship", "status", "summary", "team", "target",
        "upcoming"
    ]
}

private extension EvidenceAcceptance {
    func marked(reasonPrefix: String) -> EvidenceAcceptance {
        EvidenceAcceptance(accepted: accepted, reason: reasonPrefix + reason, basis: basis)
    }
}

extension RetrievalEvidence {
    /// The same evidence under another citation ID.
    func withCitationID(_ citationID: String) -> RetrievalEvidence {
        RetrievalEvidence(
            citationID: citationID,
            chunkID: chunkID,
            sourceTitle: sourceTitle,
            sourceType: sourceType,
            sourcePath: sourcePath,
            sourceDate: sourceDate,
            excerpt: excerpt,
            startOffset: startOffset,
            endOffset: endOffset,
            pageNumber: pageNumber,
            score: score,
            sourceURL: sourceURL,
            metadata: metadata,
            signals: signals
        )
    }
}

/// What a question's wording says about where its answer lives. Lead-ins
/// ("So,", "OK,", "Hey,", "Please", "Quick question:", "Can you", "And") are
/// removed before any rule looks at it, so they cannot hide a
/// general-knowledge opener.
struct QuestionForm: Sendable {
    /// Normalised words, lead-ins removed.
    let tokens: [String]
    /// "my", "did I", "am I", "me", … (`EvidenceAcceptancePolicy.isPersonal`).
    let isPersonal: Bool
    /// Asks for a private attribute: "the wifi password", "Riya's phone
    /// number", "the booking reference".
    let asksPrivateAttribute: Bool
    /// Opens like, or reads as, a general-knowledge request.
    let opensPublic: Bool
    /// Mentions local material ("connected", "according to", …).
    let mentionsLocal: Bool
    /// Capitalised words of the question as typed.
    let properNouns: [ProperNoun]
    /// The words after each "the": "the dentist", "the spare key".
    let definiteWords: [String]
    /// "Who is X?": X's words.
    let whoIsName: [String]?

    /// Capitalised names that act in the question ("What did Karan send?",
    /// "Riya said", "Riya's"), not a sentence's first word.
    var actorNames: [String] {
        properNouns.filter { $0.isActor && (!$0.isSentenceInitial || $0.isDefiniteOrPossessive) }.map(\.word)
    }

    struct ProperNoun: Equatable, Sendable {
        /// Lowercased, without a possessive "'s".
        let word: String
        /// After "the" or with a possessive: "the Aurora launch", "Riya's".
        let isDefiniteOrPossessive: Bool
        /// First word of a sentence, where capitals say nothing.
        let isSentenceInitial: Bool
        /// The noun does something in the question: "did Arjun …", "Riya
        /// said", "Arjun picked", "Riya's …". Not a name inside the thing
        /// asked about ("What is GitHub Copilot?").
        var isActor = false
    }

    /// "What is the Kubernetes cluster?": a pure definition opener followed
    /// only by "the <Name> <thing>", with no verb and no record attribute.
    var isDefinitionOfANamedThing: Bool {
        guard let opener = EvidenceAcceptancePolicy.publicKnowledgeOpener(in: tokens.joined(separator: " ")) else {
            return false
        }
        let tail = Array(tokens.dropFirst(opener.split(separator: " ").count))
        guard tail.count >= 3, tail[0] == "the",
              properNouns.contains(where: { $0.isDefiniteOrPossessive && $0.word == tail[1] }) else { return false }
        let things = tail.dropFirst(2)
        return things.allSatisfy { word in
            !Self.recordAttributeWords.contains(word) && !Self.verbLike(word)
        }
    }

    private static let recordAttributeWords: Set<String> = [
        "budget", "cost", "price", "date", "deadline", "owner", "status", "address", "number",
        "time", "location", "schedule", "agenda", "total", "amount", "balance", "password",
        "code", "plan", "timeline", "due", "phone", "email", "result", "results", "decision",
    ]

    private static func verbLike(_ word: String) -> Bool {
        ["is", "are", "was", "were", "do", "does", "did", "has", "have"].contains(word)
            || (word.count > 4 && (word.hasSuffix("ed") || word.hasSuffix("ing")))
    }

    /// Opens like a question ("what", "when", "did", "is", …), not like a
    /// request ("write", "help", "translate", "check", "plan").
    var isQuestionShaped: Bool {
        guard let first = tokens.first else { return false }
        return Self.questionOpeners.contains(first)
    }

    /// A lookup in the user's records: question-shaped, asking for a private
    /// attribute or what happened ("did", "has", "was", "said", "sent").
    /// "What should I cook for my kids?" is not one.
    var isLookup: Bool {
        guard isQuestionShaped else { return false }
        return asksPrivateAttribute
            || tokens.contains(where: Self.pastAuxiliaryWords.contains)
            || tokens.contains(where: Self.lookupVerbs.contains)
    }

    private static let questionOpeners: Set<String> = [
        "what", "whats", "when", "where", "who", "whom", "whose", "which", "how", "why",
        "did", "does", "do", "has", "have", "had", "is", "are", "was", "were", "am",
    ]

    private static let pastAuxiliaryWords: Set<String> = ["did", "has", "have", "had", "was", "were"]

    private static let lookupVerbs: Set<String> = [
        "said", "say", "says", "sent", "told", "wrote", "asked", "mentioned", "paid", "booked",
        "bought", "owe", "owes", "replied", "emailed", "texted", "called", "decided", "agreed",
        "scheduled", "due", "saved", "noted", "promised", "quoted", "charged",
    ]

    /// A general-knowledge request that nothing ties to the user.
    var isPublic: Bool {
        opensPublic && !isPersonal && !asksPrivateAttribute && !mentionsLocal
    }

    /// Wording that is about the user whatever was retrieved.
    var isLocalWording: Bool { isPersonal || asksPrivateAttribute }

    init(_ prompt: String) {
        self.init(tokens: SourceVocabulary.normalize(prompt).tokens, properNouns: Self.properNouns(in: prompt))
    }

    init(tokens rawTokens: [String], properNouns: [ProperNoun] = []) {
        let tokens = Self.strippingLeadIns(rawTokens)
        self.tokens = tokens
        self.properNouns = properNouns
        isPersonal = EvidenceAcceptancePolicy.isPersonal(tokens)
        let text = tokens.joined(separator: " ")
        mentionsLocal = EvidenceAcceptancePolicy.mentionsLocalMaterial(text)
        asksPrivateAttribute = Self.asksPrivateAttribute(tokens)
        opensPublic = Self.opensPublic(tokens)
        definiteWords = tokens.indices.flatMap { index -> [String] in
            guard tokens[index] == "the" else { return [] }
            return Array(tokens[(index + 1)...].prefix(2))
        }
        if tokens.count > 2, tokens[0] == "who", ["is", "s"].contains(tokens[1]) {
            whoIsName = Array(tokens[2...])
        } else {
            whoIsName = nil
        }
    }

    private static func opensPublic(_ tokens: [String]) -> Bool {
        let text = tokens.joined(separator: " ")
        if let opener = EvidenceAcceptancePolicy.publicKnowledgeOpener(in: text) {
            if let closers = EvidenceAcceptancePolicy.conditionalOpeners[opener] {
                return tokens.last.map(closers.contains) ?? false
            }
            return true
        }
        if FollowUpResolver.opensWithDummyIt(tokens) { return true }
        let padded = " \(text) "
        return EvidenceAcceptancePolicy.generalAdvicePhrases.contains { padded.contains(" \($0) ") }
    }

    /// The words with leading hand-over words and politeness removed.
    static func strippingLeadIns(_ tokens: [String]) -> [String] {
        var rest = tokens[...]
        var changed = true
        while changed, !rest.isEmpty {
            changed = false
            if let phrase = leadInPhrases.first(where: { phrase in
                rest.count > phrase.count && Array(rest.prefix(phrase.count)) == phrase
            }) {
                rest = rest.dropFirst(phrase.count)
                changed = true
            } else if rest.count > 1, let first = rest.first, leadInWords.contains(first) {
                rest = rest.dropFirst()
                changed = true
            }
        }
        return Array(rest)
    }

    private static let leadInWords: Set<String> = [
        "so", "ok", "okay", "hey", "hi", "hello", "please", "um", "uh", "umm", "well", "now",
        "and", "also", "oh", "hmm", "alright", "right", "yo", "btw", "but", "then", "plus",
    ]

    private static let leadInPhrases: [[String]] = [
        ["quick", "question"], ["can", "you"], ["could", "you"], ["would", "you"], ["will", "you"],
        ["can", "u"], ["do", "you", "know"], ["i", "wonder"], ["i", "was", "wondering"],
        ["same", "for"], ["one", "more", "thing"], ["by", "the", "way"], ["just", "curious"],
    ]

    /// Private attributes: a question asking for one is about the user's
    /// own record, unless it asks about one in general ("a strong password").
    private static func asksPrivateAttribute(_ tokens: [String]) -> Bool {
        for (index, token) in tokens.enumerated() {
            let pair = index + 1 < tokens.count ? token + " " + tokens[index + 1] : ""
            guard privateAttributeWords.contains(token) || privateAttributePairs.contains(pair) else { continue }
            let before = tokens[max(0, index - 3)..<index]
            if before.contains("a") || before.contains("an") { continue }
            return true
        }
        return false
    }

    private static let privateAttributeWords: Set<String> = [
        "password", "pin", "passcode", "wifi", "address", "seat", "gate", "balance",
        "reservation", "appointment",
    ]

    private static let privateAttributePairs: Set<String> = [
        "phone number", "wi fi", "booking number", "confirmation number", "reference number",
        "booking reference", "confirmation code", "booking code",
    ]

    private static let actorAuxiliaries: Set<String> = [
        "did", "does", "has", "have", "had", "will", "would", "was", "can", "could", "should",
    ]

    private static let actorVerbs: Set<String> = [
        "said", "say", "says", "sent", "send", "sends", "told", "tell", "tells", "wrote", "write",
        "writes", "picked", "mentioned", "mention", "suggested", "suggest", "asked", "ask", "asks",
        "wants", "want", "wanted", "replied", "reply", "booked", "paid", "called", "texted",
        "emailed", "think", "thinks", "thought", "recommended", "recommend", "chose", "decided",
        "needs", "need", "owes", "owe", "shared", "share", "planned", "promised", "agreed", "left",
    ]

    /// Capitalised words as typed, with whether "the" or a possessive
    /// introduces them and whether they open a sentence.
    static func properNouns(in prompt: String) -> [ProperNoun] {
        guard let expression = try? NSRegularExpression(pattern: #"[\p{L}\p{N}]+(?:['’][sS])?"#) else { return [] }
        let text = prompt as NSString
        var words = [(raw: String, isInitial: Bool)]()
        var previousEnd = 0
        for match in expression.matches(in: prompt, range: NSRange(location: 0, length: text.length)) {
            let raw = text.substring(with: match.range)
            let gap = text.substring(with: NSRange(location: previousEnd, length: match.range.location - previousEnd))
            words.append((raw, words.isEmpty || gap.contains(where: { ".!?:\n".contains($0) })))
            previousEnd = match.range.location + match.range.length
        }
        var nouns = [ProperNoun]()
        for (index, item) in words.enumerated() {
            let raw = item.raw
            guard let first = raw.unicodeScalars.first, CharacterSet.uppercaseLetters.contains(first),
                  raw != "I", !raw.hasPrefix("I'"), !raw.hasPrefix("I’") else { continue }
            let isPossessive = raw.hasSuffix("'s") || raw.hasSuffix("’s") || raw.hasSuffix("'S")
            let word = (isPossessive ? String(raw.dropLast(2)) : raw).lowercased()
            // "What's", "It's", "Let's": a contraction, not a name.
            if isPossessive, FollowUpResolver.functionWords.contains(word) || ["let", "here", "there"].contains(word) {
                continue
            }
            let previous = index > 0 ? words[index - 1].raw.lowercased() : nil
            let next = index + 1 < words.count ? words[index + 1].raw.lowercased() : nil
            let actsBefore = previous.map(actorAuxiliaries.contains) ?? false
            let actsAfter = next.map { actorVerbs.contains($0) || ($0.count > 4 && $0.hasSuffix("ed")) } ?? false
            nouns.append(ProperNoun(
                word: word,
                isDefiniteOrPossessive: isPossessive || previous == "the",
                isSentenceInitial: item.isInitial,
                isActor: isPossessive || actsBefore || actsAfter
            ))
        }
        return nouns
    }
}

/// Signs in the retrieved chunks that the question names something only the
/// user's sources know.
struct LocalAnchor: Sendable {
    /// A proper noun of the question is a person in the user's contacts or
    /// messages, or a mail or message sender or participant.
    let person: Bool
    /// A known person who acts in the question ("did Arjun …", "Riya
    /// said", "Riya's …"): the only person that may override the
    /// general-knowledge form or allow acceptance by meaning.
    let personActor: Bool
    /// "Who is X?" with X a known contact: that contact's title.
    let contactAnswer: String?
    /// A proper noun after "the" or with a possessive is a retrieved chunk's
    /// title and that chunk matched every term ("the Aurora launch").
    let definiteProperNoun: Bool
    /// "the dentist" is a retrieved chunk's title; "the flight to Tokyo"
    /// names a chunk's subject and its title; "Aurora launch status" holds
    /// a whole title.
    let namesLocalItemByWording: Bool

    /// May turn a general-knowledge form into a local question.
    var overridesPublicForm: Bool { personActor || definiteProperNoun }

    /// Makes a question that is not in a general-knowledge form local.
    var namesLocalItem: Bool { person || overridesPublicForm || namesLocalItemByWording }

    init(form: QuestionForm, evidence: [RetrievalEvidence]) {
        let questionWords = Set(form.tokens)
        let contactNames = Set(evidence.filter { $0.sourceType == SourceConnectorKind.contacts.rawValue }
            .flatMap { SourceVocabulary.normalize($0.sourceTitle).tokens })
        let people = evidence.map { Self.personWords(of: $0, contactNames: contactNames) }
        let titles = evidence.map { Set(SourceVocabulary.normalize($0.sourceTitle).tokens) }

        let named = form.properNouns.filter { !$0.isSentenceInitial || $0.isDefiniteOrPossessive }
        person = named.contains { noun in people.contains { $0.contains(noun.word) } }
        personActor = named.contains { noun in noun.isActor && people.contains { $0.contains(noun.word) } }

        if let name = form.whoIsName, !name.isEmpty {
            contactAnswer = zip(evidence, people).first { item, words in
                Set(name).isSubset(of: words) && Self.personKinds.contains(item.sourceType)
            }?.0.sourceTitle
        } else {
            contactAnswer = nil
        }

        // "the Aurora launch": the name is in a title, and that chunk matched
        // every term or its title is more than the name ("Aurora launch",
        // not "Kubernetes notes").
        definiteProperNoun = form.properNouns.contains { noun in
            noun.isDefiniteOrPossessive && zip(evidence, titles).contains { item, title in
                title.contains(noun.word) && (item.signals.matchedAllTerms
                    || title.subtracting(Self.genericTitleWords).filter { $0.count > 1 }.count >= 2)
            }
        }

        let definite = Set(form.definiteWords).subtracting(Self.genericTitleWords)
        let namedInText = Set(named.map(\.word))
        // "the flight to Tokyo" refers to a record; "Make me a Kubernetes
        // study plan" and "What year was Kubernetes released?" do not.
        let refersToARecord = form.tokens.contains(where: Self.definiteDeterminers.contains)
        namesLocalItemByWording = zip(evidence, titles).contains { item, title in
            let titleWords = title.subtracting(Self.genericTitleWords).filter { $0.count > 1 }
            // A mail subject is written by its sender, newsletters included:
            // a name in it says nothing about the user.
            let namesByTitle = item.sourceType != SourceConnectorKind.appleMail.rawValue
            // "the flight to Tokyo" → "Tokyo trip": a bare name counts only
            // in a title that is more than the name ("Tokyo trip", not
            // "Kubernetes notes", a note about a topic), and only when the
            // question refers to a record ("the flight").
            // A whole title counts when the rest asks for a record's
            // attribute ("Aurora launch status", not "Is Rust ownership
            // hard?" over a note titled "Rust ownership").
            let wholeTitle = titleWords.count >= 2 && titleWords.isSubset(of: questionWords)
                && questionWords.subtracting(titleWords).allSatisfy(Self.isRecordFrameWord)
            // "the dentist" → "Dentist appointment"; a name after "the"
            // ("the Kubernetes cluster") never names a topic note such as
            // "Kubernetes notes".
            let definiteMatch = definite.intersection(titleWords)
            let namesByDefinite = !definiteMatch.isEmpty
                && (titleWords.count >= 2 || definiteMatch.isDisjoint(with: namedInText))
            return namesByDefinite
                || (namesByTitle && refersToARecord && titleWords.count >= 2 && !namedInText.isDisjoint(with: titleWords))
                || wholeTitle
        }
    }

    private static let definiteDeterminers: Set<String> = ["the", "this", "that", "these", "those"]

    /// Words around a record's title that ask for something it holds:
    /// "Aurora launch status", "Zephyr budget when", "Q3 plan notes".
    private static func isRecordFrameWord(_ word: String) -> Bool {
        word.count <= 1 || FollowUpResolver.functionWords.contains(word) || FollowUpResolver.speakerWords.contains(word)
            || FollowUpResolver.timeWords.contains(word) || FollowUpResolver.sourceWords.contains(word)
            || recordAttributeWords.contains(word)
    }

    private static let recordAttributeWords: Set<String> = [
        "status", "update", "updates", "progress", "date", "deadline", "due", "budget", "cost", "price",
        "owner", "time", "location", "schedule", "agenda", "total", "amount", "balance", "address",
        "number", "details", "summary", "decision", "result", "results", "timeline", "notes",
        "delayed", "moved", "cancelled", "canceled", "booked", "paid", "sent", "said", "left",
    ]

    private static let personKinds: Set<String> = [
        SourceConnectorKind.contacts.rawValue, SourceConnectorKind.messages.rawValue,
    ]

    /// Messages metadata naming the people in a conversation.
    private static let messagesPersonKeys = ["participants", "chatName", "senderOrHandle"]

    /// Mail metadata naming people; a value counts only as a known contact.
    private static let mailPersonKeys = ["sender", "recipients", "attendees"]

    /// Senders that are services, not people.
    private static let bulkSenderWords: Set<String> = [
        "noreply", "no", "reply", "notifications", "notification", "newsletter", "news", "digest",
        "info", "support", "billing", "receipts", "receipt", "team", "hello", "mailer", "updates",
        "alerts", "marketing", "donotreply", "do", "not",
    ]

    private static let genericTitleWords: Set<String> = [
        "notes", "note", "log", "list", "plan", "reading", "draft", "memo", "misc", "todo",
        "ideas", "re", "fwd", "fw", "the", "a", "an", "and", "of", "for", "to", "my",
    ]

    /// Words naming people in one chunk: a contact's title; a Messages
    /// conversation's title and participants; a mail sender or recipient only
    /// when it is a known contact and not a service address ("Kubernetes
    /// Weekly <news@…>", "Uber Receipts <noreply@…>" never are).
    private static func personWords(of item: RetrievalEvidence, contactNames: Set<String>) -> Set<String> {
        var words = Set<String>()
        switch item.sourceType {
        case SourceConnectorKind.contacts.rawValue:
            words.formUnion(SourceVocabulary.normalize(item.sourceTitle).tokens)
        case SourceConnectorKind.messages.rawValue:
            words.formUnion(SourceVocabulary.normalize(item.sourceTitle).tokens)
            for key in messagesPersonKeys {
                if let value = item.metadata[key] { words.formUnion(SourceVocabulary.normalize(value).tokens) }
            }
        default:
            for key in mailPersonKeys {
                guard let value = item.metadata[key] else { continue }
                for person in value.split(separator: ",") {
                    let tokens = SourceVocabulary.normalize(String(person)).tokens
                    guard !tokens.contains(where: bulkSenderWords.contains) else { continue }
                    words.formUnion(tokens.filter(contactNames.contains))
                }
            }
        }
        return words.filter { $0.count > 1 && !["me", "and", "the", "com"].contains($0) }
    }
}
