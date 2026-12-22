import Foundation

struct EvidenceAcceptance: Equatable, Sendable {
    let accepted: Bool
    let reason: String
}

/// Decides whether retrieved local evidence may shape an answer, or whether
/// the question is answered from general knowledge.
///
/// Two ways in, both on absolute evidence rather than rank (even an
/// unrelated result is always ranked "first"):
///
/// - **Keyword**: an explicit source scope with any evidence, an exact
///   distinctive identifier, or one chunk whose own words overlap the
///   question's distinctively (`evaluate(prompt:scope:lexical:)`).
/// - **Meaning**: a chunk at or above
///   `RetrievalConfiguration.semanticAcceptanceThreshold` cosine, and only
///   for a question that is personal ("my", "did I", "told me") or names a
///   source (`evaluateSemantic`). A general question ("What is
///   Kubernetes?") never activates local content by meaning, however close
///   a local note is.
///
/// A question in a general-knowledge form ("what is", "explain", "why does",
/// "is it safe to …", contractions included) with no personal word, no local
/// word and no identifier activates nothing.
struct EvidenceAcceptancePolicy: Sendable {
    func evaluate(
        prompt: String,
        scope: Set<SourceConnectorKind>?,
        lexical: EvidenceSearchResult,
        requiresSupportingTerm: Bool = false
    ) -> EvidenceAcceptance {
        guard !lexical.evidence.isEmpty else {
            return EvidenceAcceptance(accepted: false, reason: "no lexical evidence")
        }
        if scope != nil {
            return EvidenceAcceptance(
                accepted: true,
                reason: "explicit source scope with available evidence"
            )
        }
        if hasMatchingDistinctiveIdentifier(prompt: prompt, evidence: lexical.evidence) {
            return EvidenceAcceptance(
                accepted: true,
                reason: "exact distinctive identifier matched"
            )
        }
        if Self.isPublicKnowledgeForm(prompt),
           !containsDistinctiveIdentifier(in: prompt) {
            return EvidenceAcceptance(
                accepted: false,
                reason: "public knowledge form has no distinctive local identifier"
            )
        }
        // One long word alone ("vitamin", "kubernetes") names a local item
        // only in a question about the user, or as the item's title; in any
        // other question it is a topic, and a topic needs a second word.
        return evaluateImplicit(
            prompt: prompt,
            evidence: lexical.evidence,
            requiresSupportingTerm: requiresSupportingTerm,
            singleEntityNeedsTitle: !Self.isPersonal(Self.canonicalTokens(prompt))
        )
    }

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

    // MARK: Meaning

    /// Whether meaning alone may activate local evidence for this question:
    /// it names a source, or it is about the user and is not in a
    /// general-knowledge form.
    func allowsSemanticAcceptance(prompt: String, scope: Set<SourceConnectorKind>?) -> Bool {
        if scope != nil { return true }
        let tokens = Self.canonicalTokens(prompt)
        return Self.isPersonal(tokens) && !Self.isPublicKnowledgeForm(tokens: tokens)
    }

    /// Accepts the evidence of a hybrid search by meaning: some chunk's raw
    /// cosine reaches `configuration.semanticAcceptanceThreshold`, and the
    /// question allows it (`allowsSemanticAcceptance`). The caller keeps only
    /// the vector-supported evidence (`semanticallySupported`).
    func evaluateSemantic(
        prompt: String,
        scope: Set<SourceConnectorKind>?,
        result: EvidenceSearchResult,
        configuration: RetrievalConfiguration = .standard
    ) -> EvidenceAcceptance {
        guard allowsSemanticAcceptance(prompt: prompt, scope: scope) else {
            return EvidenceAcceptance(
                accepted: false,
                reason: "question is neither personal nor source-scoped"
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

    /// The evidence a meaning-only acceptance may keep: chunks the vector
    /// search returned above the candidate floor. Keyword-only chunks were
    /// already judged too weak.
    func semanticallySupported(
        _ result: EvidenceSearchResult,
        configuration: RetrievalConfiguration = .standard
    ) -> EvidenceSearchResult {
        let kept = result.evidence.filter {
            ($0.signals.cosineSimilarity ?? -1) >= configuration.semanticCandidateFloor
        }
        let isConfident = kept.contains {
            ($0.signals.cosineSimilarity ?? -1) >= configuration.confidentSemanticSimilarity
        }
        return result.replacing(
            evidence: kept.enumerated().map { index, item in item.withCitationID("S\(index + 1)") },
            isLowConfidence: kept.isEmpty || !isConfident || result.semanticCoverageIncomplete
        )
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
    /// - Parameter normalizedText: `SourceVocabulary.normalize(_:).text`.
    static func publicKnowledgeOpener(in normalizedText: String) -> String? {
        publicKnowledgeOpeners.first { normalizedText.hasPrefix($0 + " ") }
    }

    /// Openers of a general-knowledge request. Contractions are listed as
    /// `SourceVocabulary.normalize` writes them ("what's" is "what s").
    /// Past-tense openers ("why did", "when was") are left out: they ask
    /// about events, and the user's own events are local.
    private static let publicKnowledgeOpeners = [
        "what is", "what are", "who is", "who are", "define", "explain",
        "how does", "how do", "teach me", "write", "translate",
        "what s", "whats", "what re", "who s", "who re",
        "why is", "why are", "why does", "why do", "why s",
        "what does", "what do",
        "who invented", "who discovered", "who founded", "what causes",
    ]

    /// Openers that are general-knowledge only with a closing word that asks
    /// for a meaning or function ("What does UTF-8 mean?", "What does a VPN
    /// do?"); "What does the contract say about notice?" is about a record.
    private static let conditionalOpeners: [String: Set<String>] = [
        "what does": ["mean", "means", "do", "for", "stand", "work", "cost"],
        "what do": ["mean", "do", "for", "stand", "call", "eat", "need"],
    ]

    /// True when `prompt` is a general-knowledge request: a public opener,
    /// and no word that makes it about the user or their sources.
    static func isPublicKnowledgeForm(_ prompt: String) -> Bool {
        isPublicKnowledgeForm(tokens: canonicalTokens(prompt))
    }

    static func isPublicKnowledgeForm(tokens: [String]) -> Bool {
        let text = tokens.joined(separator: " ")
        if let opener = publicKnowledgeOpener(in: text) {
            if let closers = conditionalOpeners[opener],
               !(tokens.last.map(closers.contains) ?? false) {
                return false
            }
        } else if !FollowUpResolver.opensWithDummyIt(tokens) {
            return false
        }
        return !isPersonal(tokens) && !mentionsLocalMaterial(text)
    }

    /// The question's words as `SourceVocabulary.normalize` gives them.
    static func canonicalTokens(_ prompt: String) -> [String] {
        SourceVocabulary.normalize(prompt).tokens
    }

    /// Words that put the user in the question: "my", "our", "did I", "I
    /// sent", "told me". "How do I …" and "Can I …" are generic and do not.
    static func isPersonal(_ tokens: [String]) -> Bool {
        if tokens.contains(where: possessives.contains) { return true }
        for index in tokens.indices {
            let token = tokens[index]
            let previous = index > 0 ? tokens[index - 1] : nil
            let next = index + 1 < tokens.count ? tokens[index + 1] : nil
            switch token {
            case "i", "we":
                if let previous, pastAuxiliaries.contains(previous) { return true }
                // "Do I have a meeting?", not "Do I have to pay tax?".
                if let previous, genericAuxiliaries.contains(previous) {
                    if previous == "do", next == "have",
                       index + 2 >= tokens.count || tokens[index + 2] != "to" {
                        return true
                    }
                    continue
                }
                if let next, pastAuxiliaries.contains(next) || personalVerbs.contains(next)
                    || (next.count > 4 && next.hasSuffix("ed")) {
                    return true
                }
            case "me", "us":
                if let previous, objectVerbs.contains(previous) { return true }
            default:
                continue
            }
        }
        return false
    }

    private static func mentionsLocalMaterial(_ normalizedText: String) -> Bool {
        let padded = " \(normalizedText) "
        return localMaterialPhrases.contains { padded.contains(" \($0) ") }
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
        "chose", "lent", "lost", "found", "bring", "brought", "drove", "flew", "ate",
    ]

    /// "told me", "sent us": someone did something to the user.
    private static let objectVerbs: Set<String> = [
        "told", "sent", "emailed", "texted", "messaged", "wrote", "gave", "asked", "ask",
        "asks", "owe", "owes", "invited", "called", "forwarded", "recommended", "reminded",
        "booked", "paid", "showed", "promised", "offered", "quoted", "charged", "billed",
    ]

    private static let localMaterialPhrases = [
        "connected", "local", "indexed", "this repo", "this file", "this folder",
        "search", "find", "according to",
    ]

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
                reason: "exact distinctive identifier matched"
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
            return EvidenceAcceptance(accepted: true, reason: reason)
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

    private func contentTokens(in text: String) -> [String] {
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
