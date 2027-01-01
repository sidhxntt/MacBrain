import Foundation
import NaturalLanguage

struct EvidenceAcceptance: Equatable, Sendable {
    let accepted: Bool
    let reason: String
    /// What let the evidence in; `.none` when rejected.
    var basis: Basis = .none
    /// For `.namedPerson`: the people asked about, as the question's words.
    /// Only the chunks naming one of them may be used.
    var names: [String] = []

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
        /// A question bounded by a date of the user's time ("What did we
        /// discuss last Tuesday?"): the records dated inside that range.
        case dateRange

        /// A fixed name for traces and the eval.
        var code: String {
            switch self {
            case .none: "none"
            case .scope: "scope"
            case .identifier: "identifier"
            case .keyword: "keyword"
            case .namedPerson: "named-person"
            case .dateRange: "date-range"
            }
        }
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
/// - A question that refers by "the" to a role or record of the user's
///   life ("When does the landlord want the deposit?") is local; by meaning
///   it is accepted only at the stricter
///   `strictSemanticAcceptanceThreshold`, from a chunk holding one of its
///   distinctive words (`evaluateStrictSemantic`). So is any other lookup
///   tied to one of the user's records by more than a shared topic word
///   (its person, its title, its date: `tiesToRecord`), from that record
///   only, and only when no note named after a topic or newsletter is as
///   close (`strictTier`).
/// - Hinglish wording is read as its English translation
///   (`HinglishWording`), and a date of the user's own time that bounds a
///   record or event counts as personal wording
///   (`QuestionForm.refersToUserTime`).
/// - A request to write about a known person or about a record named by
///   its whole title ("Summarize the Aurora launch", "Draft a reply to
///   Riya") is about the user's material, whatever its opener.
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
        if hasMatchingDistinctiveIdentifier(
            prompt: prompt, evidence: lexical.evidence, isAboutUser: QuestionForm(prompt).isPersonal
        ) {
            return EvidenceAcceptance(
                accepted: true,
                reason: "exact distinctive identifier matched",
                basis: .identifier
            )
        }
        let form = questionForm(prompt, evidence: lexical.evidence)
        let anchor = LocalAnchor(form: form, evidence: lexical.evidence)
        let overlap = overlapPrompt ?? prompt
        // "When is printer ink due?", "What's on the packing list?", "What
        // about the lasagna recipe?" after another topic: the question's
        // subject is a candidate's title. Checked before every other rule,
        // follow-up topic changes included, for every candidate: its rank
        // says nothing.
        if namesLocalRecord(form, evidence: lexical.evidence, changedTopic: changedTopic) {
            return EvidenceAcceptance(accepted: true, reason: "question names a local record by its title", basis: .keyword)
        }
        // "Summarize the Aurora launch", "Draft a reply to Riya": a request
        // to write about a person the user knows or a record named by its
        // whole title is about the user's material.
        let writesAboutLocalMaterial = form.writesAboutSomething && !changedTopic
            && (anchor.person || (form.worksOnARecord && anchor.namesWholeRecordTitle) || form.mentionsUserLife)
        // "Who is the landlord's contact?", "What is the rent?", "Explain the
        // lease", "What is the update from Arjun?": the thing asked about is
        // a role or record of the user's life, or a person the user knows.
        // A record's own name inside such an opener ("What's the status of
        // Zephyr?") opens only the strict meaning tier
        // (`strictTier(prompt:scope:lexical:changedTopic:)`): "Falcon" and
        // "Japan" are public names too.
        let asksAboutUserLife = form.isPublic && !changedTopic
            && (form.namesUserLifeAsSubject || anchor.namesConversationTopic || anchor.namesKnownPersonInPublicForm)
        if form.isPublic, !writesAboutLocalMaterial, !asksAboutUserLife {
            if anchor.contactAnswer != nil {
                return EvidenceAcceptance(accepted: true, reason: "question names a known contact", basis: .keyword)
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
            || form.refersToUserLife
            || writesAboutLocalMaterial
            || asksAboutUserLife
            || (!changedTopic && anchor.namesLocalItem)
        if isLocal {
            // One long word alone ("vitamin") names a local item only in a
            // question about the user, or as the item's title. A word the
            // anchor found to be a record's own name ("Zephyr" of "Zephyr
            // budget") counts at any length.
            let implicit = evaluateImplicit(
                prompt: overlap,
                evidence: lexical.evidence,
                requiresSupportingTerm: changedTopic,
                singleEntityNeedsTitle: !form.isPersonal,
                titleSupportsTerm: changedTopic && form.isLocalWording,
                // "How much is the deposit?": the role or record referred to
                // is itself the name of what is asked about.
                recordNames: changedTopic ? [] : anchor.recordNames,
                lifeReferences: form.lifeReferences
            )
            // "What did Karan send?", "Anything from Arjun?": the person the
            // user asks about is in the chunk, even when nothing else the
            // question says is. A person known from contacts or messages
            // counts whatever the wording; another capitalised actor only in
            // a personal question.
            let people = Array(Set(anchor.personNames + (form.isPersonal ? form.actorNames : [])))
            if !implicit.accepted, !people.isEmpty,
               lexical.evidence.contains(where: { Self.names(people, in: $0) }) {
                return EvidenceAcceptance(
                    accepted: true,
                    reason: "question names a person in the evidence",
                    basis: .namedPerson,
                    names: people
                )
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

    /// The keyword checks a question about the user gets, for a question
    /// the intent check labelled personal whatever its wording: an
    /// identifier, a record named by its title, the question's terms
    /// (`evaluateImplicit`, as for personal wording), or a person it names.
    /// No general-knowledge-form rule applies: the label already says the
    /// answer lives in the user's records.
    func evaluateAsPersonal(
        prompt: String,
        lexical: EvidenceSearchResult,
        overlapPrompt: String? = nil,
        changedTopic: Bool = false
    ) -> EvidenceAcceptance {
        guard !lexical.evidence.isEmpty else {
            return EvidenceAcceptance(accepted: false, reason: "no lexical evidence")
        }
        if hasMatchingDistinctiveIdentifier(prompt: prompt, evidence: lexical.evidence, isAboutUser: true) {
            return EvidenceAcceptance(accepted: true, reason: "exact distinctive identifier matched", basis: .identifier)
        }
        let form = questionForm(prompt, evidence: lexical.evidence)
        let anchor = LocalAnchor(form: form, evidence: lexical.evidence)
        if namesLocalRecord(form, evidence: lexical.evidence, changedTopic: changedTopic) {
            return EvidenceAcceptance(accepted: true, reason: "question names a local record by its title", basis: .keyword)
        }
        let implicit = evaluateImplicit(
            prompt: overlapPrompt ?? prompt,
            evidence: lexical.evidence,
            requiresSupportingTerm: changedTopic,
            singleEntityNeedsTitle: false,
            titleSupportsTerm: changedTopic,
            recordNames: changedTopic ? [] : anchor.recordNames,
            lifeReferences: form.lifeReferences
        )
        let people = Array(Set(anchor.personNames + form.actorNames))
        if !implicit.accepted, !people.isEmpty, lexical.evidence.contains(where: { Self.names(people, in: $0) }) {
            return EvidenceAcceptance(
                accepted: true,
                reason: "question names a person in the evidence",
                basis: .namedPerson,
                names: people
            )
        }
        return implicit
    }

    /// For a question the intent check labelled general: of what the rule
    /// gate accepted, only what rests on a tie to the user's own record,
    /// never on a topic both share or on closeness in meaning. The label
    /// overrides the gate's reading of the topic, not a tie the question
    /// makes itself:
    ///
    /// - an exact identifier the chunk holds;
    /// - the record named by its title (`namesLocalRecord(_:top:changedTopic:context:)`);
    /// - a person of the record the question names as a person
    ///   (`LocalAnchor.namesPersonOf`), or the record's title named as a
    ///   record's (`tiesToRecord(_:form:countsLifeReferences:)`);
    /// - a date of the user's own time the record is dated in, or records
    ///   the gate read by that date alone (`.dateRange`);
    /// - first-person wording about the user's own items
    ///   (`QuestionForm.asksAboutOwnItems`: "How many reminders do I have?",
    ///   "List my notes about Zephyr").
    ///
    /// A definite reference to a role of the user's life ("the landlord")
    /// is not enough here: a public question uses the same words ("Is the
    /// landlord responsible for repairs?").
    ///
    /// - Returns: The tied chunks, renumbered, or `.empty`.
    func keepingRecordTied(
        _ result: EvidenceSearchResult,
        prompt: String,
        acceptance: EvidenceAcceptance,
        changedTopic: Bool = false
    ) -> EvidenceSearchResult {
        guard !result.evidence.isEmpty else { return .empty }
        let form = questionForm(prompt, evidence: result.evidence)
        let kept: [RetrievalEvidence]
        if acceptance.basis == .dateRange || form.asksAboutOwnItems {
            kept = result.evidence
        } else {
            kept = result.evidence.filter { item in
                hasMatchingDistinctiveIdentifier(prompt: prompt, evidence: [item])
                    || namesLocalRecord(form, top: item, changedTopic: changedTopic, context: result.evidence)
                    || tiesToRecord(item, form: form, countsLifeReferences: false)
            }
        }
        guard !kept.isEmpty else { return .empty }
        return result.replacing(evidence: kept.enumerated().map { index, item in item.withCitationID("S\(index + 1)") })
    }

    /// For a question the intent check labelled personal that the rule
    /// gate accepted nothing for (`StreamingChatResponder`): the candidates
    /// tied to it as the user's own record, by something that is not a
    /// topic word both share. The label is a vote: it lifts the gate's
    /// reading that the question names nothing local, never what the gate
    /// requires of the evidence, since a public question the check gets
    /// wrong ("Is a credit card grace period usually 21 days?") shares its
    /// topic with the user's records as much as a personal one does.
    ///
    /// A candidate is kept when it is tied (`tiesToRecord(_:form:)`: a
    /// person the question names as a person, a title it names as a
    /// record's, a date of the user's time, a definite reference to the
    /// user's life; inside a general-knowledge opener also the record's own
    /// name with what is asked of it, `LocalAnchor.namesOwnRecordInPublicForm`;
    /// for a definition only a person) and holds one of the question's distinctive words in its title, text
    /// or metadata. Neither closeness in meaning nor keyword coverage counts:
    /// cosine does not separate the two kinds of question, and a general
    /// question can repeat a friend's message word for word.
    ///
    /// - Parameter hybrid: The hybrid search's result, whose order is kept;
    ///   keyword candidates it lost follow it.
    func evaluateRecordTied(
        prompt: String,
        lexical: EvidenceSearchResult,
        hybrid: EvidenceSearchResult?
    ) -> (acceptance: EvidenceAcceptance, result: EvidenceSearchResult) {
        let base = hybrid.flatMap { $0.evidence.isEmpty ? nil : $0 } ?? lexical
        var seen = Set<UUID>()
        let candidates = (base.evidence + lexical.evidence).filter { seen.insert($0.chunkID).inserted }
        guard !candidates.isEmpty else {
            return (EvidenceAcceptance(accepted: false, reason: "no lexical evidence"), .empty)
        }
        let form = questionForm(prompt, evidence: candidates)
        let words = distinctiveWords(in: prompt)
        let tied = candidates.filter { item in
            let isTied: Bool
            if form.isPublic, form.isDefinitionOfANamedThing {
                // "What is the Aurora beta?": a definition asks what the
                // thing is in general, which no record of the user's says;
                // only a person it names as a person ties it.
                isTied = LocalAnchor.namesPersonOf(item, form: form)
            } else {
                isTied = tiesToRecord(item, form: form) || (form.isPublic
                    && LocalAnchor(form: form, evidence: [item], context: candidates).namesOwnRecordInPublicForm)
            }
            guard isTied else { return false }
            let held = distinctiveWords(in: ([item.sourceTitle, item.excerpt] + item.metadata.values).joined(separator: " "))
            return !held.isDisjoint(with: words)
        }
        guard !tied.isEmpty else {
            return (EvidenceAcceptance(accepted: false, reason: "no candidate tied to the question as the user's record"), .empty)
        }
        let result = base.replacing(
            evidence: tied.enumerated().map { index, item in item.withCitationID("S\(index + 1)") },
            isLowConfidence: base.semanticCoverageIncomplete
        )
        return (EvidenceAcceptance(accepted: true, reason: "candidate tied to the question as the user's record", basis: .keyword), result)
    }

    /// `namesLocalRecord(_:top:changedTopic:)` for any of `evidence`.
    func namesLocalRecord(_ form: QuestionForm, evidence: [RetrievalEvidence], changedTopic: Bool = false) -> Bool {
        evidence.contains { namesLocalRecord(form, top: $0, changedTopic: changedTopic, context: evidence) }
    }

    /// Whether the question's subject is `top`'s title: every subject word
    /// (its content words without question, attribute, time and source
    /// words) is in the title, and there are two at least, or one for a
    /// reminder, event, contact or conversation, whose titles are short.
    /// Question and source words the title itself holds stay subject words
    /// ("the packing list" → "Packing list", "the lasagna recipe").
    ///
    /// A question without personal wording or a private attribute (whatever
    /// its form: "Can you tell me what Rust ownership is?" is not caught by
    /// any opener list), or a follow-up that changed the topic, names a
    /// record only when its wording points at a record
    /// and not at the topic a note is named after ("What is Rust ownership?"
    /// over a note titled "Rust ownership"): the record is a reminder,
    /// event, contact or conversation; or the question uses a record word
    /// the title holds ("list", "recipe", "note"); or, outside a changed
    /// topic, it refers to the record with a determiner that is not merely
    /// part of a definition ("What's on the packing list?", "What's in the
    /// book club note?", but not "What is the Kubernetes cluster?").
    /// - Parameter context: Every candidate of the search, which tells a
    ///   public name from the record's own (`LocalAnchor.isPublicName`).
    func namesLocalRecord(
        _ form: QuestionForm,
        top: RetrievalEvidence?,
        changedTopic: Bool = false,
        context: [RetrievalEvidence] = []
    ) -> Bool {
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
        // "And the gym?" over "Gym": a one-word record title, named whole.
        let wholeOneWordRecord = Set(subject) == titleWords.subtracting(["the", "a", "an", "my"])
            && LocalAnchor.isRecordTitle(top, title: titleWords)
        guard Set(subject).count >= 2 || shortTitled || wholeOneWordRecord else { return false }

        // Only personal wording or a private attribute ties the question to
        // the user whatever its form: any other question ("Can you tell me
        // what Rust ownership is?", "Rust ownership - what is it?") names a
        // record only under the rules below.
        let restricted = !form.isLocalWording || changedTopic
        guard restricted else { return true }
        // "What is the time in Paris?" over a reminder "Paris todo", "What
        // is the price of a Tesla?" over an event "Tesla service": the
        // title's word names a public thing of the same name.
        let kindWords = LocalAnchor.titleKindWords
        if subject.contains(where: { !kindWords.contains($0) && !LocalAnchor.usesOwnNameAsRecord($0, in: form.tokens, item: top) }) {
            return false
        }
        // "What is a gateway?", "Define standup" over a reminder titled
        // "Gateway todo" or an event "Standup": a definition, with no
        // determiner pointing at the user's record, of the title's words.
        // "What does vitamin D do?" over "Buy vitamin D": the same, whatever
        // function words or letters of the title the definition holds.
        if let opener = Self.publicKnowledgeOpener(in: form.tokens.joined(separator: " ")) {
            let tail = form.tokens.dropFirst(opener.split(separator: " ").count)
            if tail.allSatisfy({ word in
                ["a", "an"].contains(word) || isSubjectWord(word) || titleWords.contains(word)
                    || (FollowUpResolver.functionWords.contains(word) && !Self.definiteDeterminers.contains(word))
            }) { return false }
            // "What is the cost of Paris?" over "Paris todo": a one-word own
            // name without the rest of the title, which may be the public
            // place or brand (`LocalAnchor.asksOwnRecord`'s rule).
            let named = Set(subject).subtracting(kindWords)
            let restOfTitle = titleWords.filter { $0.count > 1 && !FollowUpResolver.functionWords.contains($0) }
            if named.count == 1, let name = named.first, !restOfTitle.isSubset(of: Set(form.tokens)),
               !LocalAnchor.followsDefiniteDeterminer(name, in: form.tokens),
               LocalAnchor.isPublicName(name, form: form, context: context.isEmpty ? [top] : context) {
                return false
            }
        }
        if shortTitled { return true }
        if form.tokens.contains(where: { Self.recordNouns.contains($0) && inTitle($0) }) { return true }
        // "What about the Japan trip?" after another topic: a record's title
        // ("trip", "budget", "lease") names the record; a topic's title
        // ("What about the Kubernetes cluster?") stays the topic.
        if changedTopic { return LocalAnchor.isRecordTitle(top, title: titleWords) }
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

    /// In a general-knowledge question accepted by identifier, only the
    /// chunks that hold the identifier ("What is COVID-19?").
    func chunksHoldingIdentifier(prompt: String, in result: EvidenceSearchResult) -> EvidenceSearchResult {
        guard let identifiers = DistinctiveIdentifiers(in: prompt) else { return result.replacing(evidence: []) }
        let kept = result.evidence.filter { identifiers.tiesQuestion(to: [$0.sourceTitle, $0.sourcePath, $0.excerpt]) }
        return result.replacing(evidence: kept.enumerated().map { index, item in item.withCitationID("S\(index + 1)") })
    }

    // MARK: Dates

    /// The range a question bounded by a date of the user's own time names
    /// (`QuestionForm.refersToUserTime`): "last Tuesday" in "What did we
    /// discuss last Tuesday?". `nil` for any other question, "What happened
    /// to interest rates last month?" included.
    func userTimeRange(of prompt: String, evidence: [RetrievalEvidence] = []) -> DatePhraseRange? {
        userTimeReadings(of: prompt, evidence: evidence).first
    }

    /// `userTimeRange(of:evidence:)` with the other day an undated one may
    /// mean (`dateReadings(of:)`).
    func userTimeReadings(of prompt: String, evidence: [RetrievalEvidence] = []) -> [DatePhraseRange] {
        let form = questionForm(prompt, evidence: evidence)
        return form.refersToUserTime ? dateReadings(of: form) : []
    }

    /// The day or week a question about the user names, whatever its verb
    /// ("Which form did the bank ask me for on 3 May?"), in the order of
    /// `dateReadings(of:)`. It only orders evidence the gate has already
    /// accepted; what it accepts is `userTimeRange(of:evidence:)`'s to say.
    func ownDayReadings(of prompt: String) -> [DatePhraseRange] {
        let form = QuestionForm(prompt)
        guard !Set(form.tokens).isDisjoint(with: ["i", "me", "my", "we", "us", "our"]) else { return [] }
        return dateReadings(of: form).filter { [.day, .week].contains($0.granularity) }
    }

    /// The question's form, with a date that bounds something about a
    /// topic (`QuestionForm.userTimeNeedsRecord`) read as the user's time
    /// when one of the user's own records dated in that range holds the
    /// topic ("What happened with the firmware freeze last Tuesday?" over
    /// a chat of that Tuesday about it). A newsletter, a service's mail or
    /// a note edited then does not count.
    func questionForm(_ prompt: String, evidence: [RetrievalEvidence]) -> QuestionForm {
        let form = QuestionForm(prompt)
        guard form.userTimeNeedsRecord else { return form }
        let readings = dateReadings(of: form)
        let topic = topicWords(of: form)
        guard !topic.isEmpty else { return form }
        let confirmed = evidence.contains { item in
            isDatedRecordOfTheUser(item, form: form)
                && readings.contains { item.documentDate.map($0.contains) == true }
                && !distinctiveWords(in: Self.text(of: item)).isDisjoint(with: topic)
        }
        return confirmed ? form.confirmingUserTime() : form
    }

    /// `prompt` without its date phrases, whose words ("3", "May")
    /// every record of that day holds.
    func withoutDates(_ prompt: String) -> String {
        var text = prompt
        for match in DatePhraseResolver().allMatches(in: prompt, preferring: .past).reversed() {
            text.replaceSubrange(match.phraseRange, with: " ")
        }
        return text
    }

    /// The days the question's date may mean, the likelier one first; none
    /// without a date.
    ///
    /// A date without a year is the latest one, unless the main verb looks
    /// ahead (`verbLookingAhead`). Wording cannot settle it then: "What
    /// am I paying for the car on 3 May?" may be about a mail of that day or
    /// about a booking for it. So both days are given and the caller reads
    /// the one the user's records are of. The past one leads when the
    /// question names something that carries the day it was written.
    ///
    /// When the question holds nothing but its date and that verb ("What am
    /// I doing on Friday?") nothing tells a record that answers it from any
    /// other of the past day, so only the coming day is given.
    private func dateReadings(of form: QuestionForm) -> [DatePhraseRange] {
        let text = form.tokens.joined(separator: " ")
        let dates = DatePhraseResolver()
        guard let past = dates.bestMatch(in: text, preferring: .past)?.range else { return [] }
        guard let verb = Self.verbLookingAhead(form.tokens),
              let coming = dates.bestMatch(in: text, preferring: .upcoming)?.range, coming.interval != past.interval
        else { return [past] }
        guard Self.datedRecordNouns.isDisjoint(with: form.tokens) else { return [past, coming] }
        let topic = topicWords(of: form).subtracting(Self.futureFillers.union([verb, "will", "shall"]).map(Self.stem))
        return topic.isEmpty ? [coming] : [coming, past]
    }

    /// The question's main verb when it looks ahead: "doing" in "What am I
    /// doing on 3 May?", "meet" in "Who will I meet on Friday?". A day without
    /// a year is then as a rule the coming one (`dateReadings(of:)`).
    ///
    /// Only the verb decides. "Upcoming", "planned" and "scheduled" describe
    /// a thing, and the day is as often the one of the mail about it ("Who
    /// wrote to me on 3 May about the planned works?"). A verb in the past
    /// anywhere, or a statement ("I am looking for …"), keeps the latest day.
    private static func verbLookingAhead(_ tokens: [String]) -> String? {
        guard !tokens.contains(where: isPastVerb) else { return nil }
        for (index, word) in tokens.enumerated() {
            if ["will", "shall"].contains(word) {
                // "my will", "the will": a document.
                if index == 0 || !["a", "the", "my", "his", "her", "their", "our"].contains(tokens[index - 1]) {
                    return tokens[(index + 1)...].first { !futureFillers.contains($0) } ?? word
                }
                continue
            }
            // "am I flying", "are we still meeting", "who is visiting": the
            // subject of a question follows its verb, or is its question word.
            guard let subjects = progressSubjects[word] else { continue }
            var verb = tokens[(index + 1)...]
            if let next = verb.first, subjects.contains(next) {
                verb = verb.dropFirst()
            } else if index == 0 || !["who", "what"].contains(tokens[index - 1]) {
                continue
            }
            verb = verb.drop { ["still", "also", "even", "actually"].contains($0) }
            guard let state = verb.first else { continue }
            if ["free", "busy", "away"].contains(state) { return state }
            if state.count > 4, state.hasSuffix("ing"), !searchingVerbs.contains(state) { return state }
        }
        return nil
    }

    /// Records that carry the day they were written, sent or taken; not a
    /// ticket or a booking, whose day is the one it is for.
    private static let datedRecordNouns: Set<String> = [
        "mail", "mails", "email", "emails", "message", "messages", "text", "texts", "note", "notes", "invoice", "invoices",
        "receipt", "receipts", "bill", "letter", "photo", "photos", "picture", "pictures", "screenshot", "chat", "conversation",
        "newsletter", "statement", "reply", "memo", "entry", "document", "file", "report", "attachment",
    ]

    /// Between "will" and its verb: "will I still be sending".
    private static let futureFillers: Set<String> = ["i", "we", "they", "you", "he", "she", "it", "be", "still", "also", "even", "actually"]
    private static let progressSubjects: [String: Set<String>] = [
        "am": ["i"], "are": ["we", "they", "you"], "is": ["he", "she", "it"],
    ]
    /// Said of the search itself: "Am I missing a mail from 3 May?"
    private static let searchingVerbs: Set<String> = [
        "looking", "searching", "missing", "forgetting", "thinking", "remembering", "asking", "trying", "wondering",
    ]

    /// A verb in the past, regular ones by their ending; not a word that
    /// describes what lies ahead ("the planned trip", "am I booked").
    private static func isPastVerb(_ word: String) -> Bool {
        if pastWords.contains(word) { return true }
        return word.count > 4 && word.hasSuffix("ed") && !word.hasSuffix("eed") && !aheadDescribingWords.contains(word)
    }

    private static let pastWords: Set<String> = [
        "did", "was", "were", "had", "been", "last", "ago", "yesterday", "sent", "wrote", "written", "said", "told", "got",
        "paid", "bought", "made", "went", "came", "met", "gave", "took", "left", "spoke", "found", "saw", "heard",
    ]
    private static let aheadDescribingWords: Set<String> = [
        "scheduled", "planned", "booked", "supposed", "expected", "invited", "reserved", "required", "related",
    ]

    /// A record the user's own life dates: a conversation, event, reminder
    /// or a person's mail; a note (dated only by its edits) only when the
    /// question asks about notes.
    private func isDatedRecordOfTheUser(_ item: RetrievalEvidence, form: QuestionForm) -> Bool {
        if item.isEditDated { return Self.namesEditDatedRecords(form) }
        if item.sourceType == SourceConnectorKind.appleMail.rawValue { return LocalAnchor.isFromAPerson(item) }
        return true
    }

    /// "What did I note yesterday?", "Which notes did I write last week?":
    /// the question is about what was written, so an edit date dates it.
    static func namesEditDatedRecords(_ form: QuestionForm) -> Bool {
        form.tokens.contains(where: editRecordWords.contains)
    }

    private static let editRecordWords: Set<String> = [
        "note", "notes", "noted", "wrote", "written", "write", "jot", "jotted", "edited", "edit",
    ]

    /// The question's distinctive words besides its dates and the words
    /// that only ask for a record or event ("discuss", "say", "meeting").
    private func topicWords(of form: QuestionForm) -> Set<String> {
        let dateWords = Set(DatePhraseResolver().allMatches(in: form.tokens.joined(separator: " "), preferring: .past)
            .flatMap { SourceVocabulary.normalize($0.phrase).tokens })
        return distinctiveWords(in: form.tokens.filter { word in
            !dateWords.contains(word) && !FollowUpResolver.timeWords.contains(word) && !QuestionForm.isDateCueWord(word)
        }.joined(separator: " "))
    }

    /// The candidates dated inside `range` (`RetrievalEvidence.documentDate`)
    /// that hold one of the question's topic words (`topicWords(of:)`). A
    /// question that is only its date ("What did we discuss last
    /// Tuesday?") keeps every dated candidate, unless `requiresTopic`. A
    /// note is dated by its edits, so it counts only in a question about
    /// notes.
    func keepingDated(
        _ result: EvidenceSearchResult,
        in range: DatePhraseRange,
        prompt: String,
        requiresTopic: Bool = false
    ) -> EvidenceSearchResult {
        let form = QuestionForm(prompt)
        let topic = topicWords(of: form)
        guard !(requiresTopic && topic.isEmpty) else { return result.replacing(evidence: []) }
        let kept = result.evidence.filter { item in
            guard isInRange(item, range, form: form) else { return false }
            return topic.isEmpty || !distinctiveWords(in: Self.text(of: item)).isDisjoint(with: topic)
        }
        return result.replacing(evidence: kept.enumerated().map { index, item in item.withCitationID("S\(index + 1)") })
    }

    /// Whether some candidate is dated inside `range` (a note only in a
    /// question about notes).
    func holdsRecordDated(in range: DatePhraseRange, _ result: EvidenceSearchResult, prompt: String) -> Bool {
        let form = QuestionForm(prompt)
        return result.evidence.contains { isInRange($0, range, form: form) }
    }

    /// `dated` (at most `limit` of them) in front of `accepted`, every
    /// accepted chunk kept after them.
    func insertingDated(
        _ dated: EvidenceSearchResult,
        before accepted: EvidenceSearchResult,
        limit: Int
    ) -> EvidenceSearchResult {
        let acceptedIDs = Set(accepted.evidence.map(\.chunkID))
        let front = dated.evidence.filter { !acceptedIDs.contains($0.chunkID) }.prefix(max(0, limit))
        guard !front.isEmpty else { return accepted }
        let ordered = Array(front) + accepted.evidence
        return accepted.replacing(evidence: ordered.enumerated().map { index, item in item.withCitationID("S\(index + 1)") })
    }

    // MARK: Dated records against accepted evidence (scale fix RC2)

    /// Records of one kind a question with a topic may put ahead of other
    /// accepted evidence for its dates. Every Messages day and every mail
    /// carries a date, so on a full index the records of a week are mostly
    /// day transcripts and mail: uncapped, they took every slot from the
    /// reminder the question asked about.
    static let maximumPromotedDatedPerKind = 2

    /// Accepted candidates at these fused ranks are never pushed out of the
    /// evidence by a record put in front of them for its date.
    static let protectedFusedRanks = 3

    /// Dated records put ahead of the protected candidates: half the
    /// evidence budget, so those candidates stay inside it.
    static let maximumDatedAheadOfProtected = PromptBudgetPolicy.standard.maximumEvidenceItems / 2

    /// The date is the whole question ("What did we discuss on 3 March?",
    /// "my messages yesterday"): it names no topic besides its dates, the
    /// words that ask for a record and the names of sources. Such a question
    /// reads every record of its dates, first.
    func isWholeDateQuestion(_ prompt: String) -> Bool {
        isWholeDateQuestion(QuestionForm(prompt))
    }

    private func isWholeDateQuestion(_ form: QuestionForm) -> Bool {
        let sourceStems = Set(FollowUpResolver.sourceWords.map(Self.stem))
        return topicWords(of: form).subtracting(sourceStems).isEmpty
    }

    /// Whether `item` matches the question's topic in its own right: it
    /// shares a content word with it, or vector search found it at the
    /// semantic candidate floor.
    private func holdsTopic(
        _ item: RetrievalEvidence,
        topic: Set<String>,
        configuration: RetrievalConfiguration = .standard
    ) -> Bool {
        if !distinctiveWords(in: Self.text(of: item)).isDisjoint(with: topic) { return true }
        return (item.signals.cosineSimilarity ?? -1) >= configuration.semanticCandidateFloor
    }

    /// Of `items` (dated inside the question's range), those a question
    /// with a topic may put ahead of other accepted evidence, in order: each
    /// holds the topic (`holdsTopic`), at most
    /// `maximumPromotedDatedPerKind` of one kind. For a question that is
    /// only its date, every item, unchanged.
    func promotableDated(_ items: [RetrievalEvidence], prompt: String) -> [RetrievalEvidence] {
        guard !isWholeDateQuestion(prompt) else { return items }
        let topic = topicWords(of: QuestionForm(prompt))
        var perKind = [String: Int]()
        return items.filter { item in
            guard holdsTopic(item, topic: topic) else { return false }
            let count = perKind[item.sourceType, default: 0]
            guard count < Self.maximumPromotedDatedPerKind else { return false }
            perKind[item.sourceType] = count + 1
            return true
        }
    }

    /// The dated records fetched for a question whose accepted evidence
    /// holds none of its dates, as they may go in front of that evidence
    /// (`insertingDated`): those that hold the topic (`keepingDated`), at
    /// most `maximumPromotedDatedPerKind` of one kind unless the date is the
    /// whole question.
    func datedForInsertion(
        _ candidates: EvidenceSearchResult,
        in range: DatePhraseRange,
        prompt: String
    ) -> EvidenceSearchResult {
        let dated = keepingDated(candidates, in: range, prompt: prompt)
        guard !isWholeDateQuestion(prompt) else { return dated }
        let kept = promotableDated(dated.evidence, prompt: prompt)
        guard kept.count != dated.evidence.count else { return dated }
        return dated.replacing(evidence: kept.enumerated().map { index, item in item.withCitationID("S\(index + 1)") })
    }

    /// `promoted` ahead of `protected` (at most
    /// `maximumDatedAheadOfProtected` of them), then `protected`, then the
    /// rest of `promoted`, then `rest`, each chunk once.
    private static func ordering(
        promoted: [RetrievalEvidence],
        protected: [RetrievalEvidence],
        rest: [[RetrievalEvidence]]
    ) -> [RetrievalEvidence] {
        let ahead = promoted.prefix(maximumDatedAheadOfProtected)
        let groups = [Array(ahead), protected, Array(promoted.dropFirst(ahead.count))] + rest
        var seen = Set<UUID>()
        return groups.joined().filter { seen.insert($0.chunkID).inserted }
    }

    /// Whether `item` is a record of `range`, as the gate dates records for
    /// `prompt` (an edit date counts only when the question names such
    /// records).
    func isDated(_ item: RetrievalEvidence, in range: DatePhraseRange, prompt: String) -> Bool {
        isInRange(item, range, form: QuestionForm(prompt))
    }

    private func isInRange(_ item: RetrievalEvidence, _ range: DatePhraseRange, form: QuestionForm) -> Bool {
        guard !item.isEditDated || Self.namesEditDatedRecords(form) else { return false }
        return item.isDated(in: range.interval)
    }

    /// What a hybrid search adds to keyword evidence the gate accepted for a
    /// question bounded by the user's time: every accepted keyword chunk
    /// stays, whatever its date, and meaning adds only chunks dated inside
    /// `range` that hold the question's topic (`keepingDated`). The dated
    /// ones come first (`puttingDatedFirst`).
    ///
    /// Every accepted chunk is kept, also one the hybrid search did not
    /// rank (a record the dated fetch put in front of the keyword
    /// evidence). The order is: accepted chunks dated in `range`, then
    /// what meaning found dated in it holding the topic, then the other
    /// accepted chunks, then, when `keepsMeaningFound` (a scoped or
    /// personal question), everything else meaning found.
    ///
    /// Unless the date is the whole question (`isWholeDateQuestion`), the
    /// dated chunks put first must hold the topic or have been found by
    /// meaning (`promotableDated`), at most two of a kind, and at most
    /// `maximumDatedAheadOfProtected` go ahead of the hybrid search's top
    /// `protectedFusedRanks` candidates that are kept: the reminder the
    /// fused ranking put second is not pushed out by six Messages days of
    /// the same week. Then come the accepted chunks, then what meaning found
    /// (dated or, when `keepsMeaningFound`, all of it).
    func enrichingWithinDates(
        _ hybrid: EvidenceSearchResult,
        accepted: EvidenceSearchResult,
        in range: DatePhraseRange,
        prompt: String,
        keepsMeaningFound: Bool = false
    ) -> EvidenceSearchResult {
        let form = QuestionForm(prompt)
        let ranked = Dictionary(hybrid.evidence.map { ($0.chunkID, $0) }, uniquingKeysWith: { first, _ in first })
        // The hybrid copy of a chunk carries its meaning scores.
        let acceptedItems = accepted.evidence.map { ranked[$0.chunkID] ?? $0 }
        let datedFound = keepingDated(hybrid, in: range, prompt: prompt).evidence.compactMap { ranked[$0.chunkID] }
        let ordered: [RetrievalEvidence]
        if isWholeDateQuestion(prompt) {
            let groups = [
                acceptedItems.filter { isInRange($0, range, form: form) },
                datedFound,
                acceptedItems,
                keepsMeaningFound ? hybrid.evidence : [],
            ]
            var seen = Set<UUID>()
            ordered = groups.joined().filter { seen.insert($0.chunkID).inserted }
        } else {
            // A question with a topic: only dated records that hold it go
            // first, a few of each kind, and the accepted candidates of the
            // fused top ranks stay inside the evidence. The dated records
            // over the cap keep their own rank, behind the accepted chunks.
            let promoted = promotableDated(
                acceptedItems.filter { isInRange($0, range, form: form) } + datedFound,
                prompt: prompt
            )
            let eligible = Set((acceptedItems + datedFound + (keepsMeaningFound ? hybrid.evidence : [])).map(\.chunkID))
            let protected = hybrid.evidence.prefix(Self.protectedFusedRanks).filter { eligible.contains($0.chunkID) }
            ordered = Self.ordering(
                promoted: promoted,
                protected: Array(protected),
                rest: [acceptedItems, keepsMeaningFound ? hybrid.evidence : datedFound]
            )
        }
        guard ordered.map(\.chunkID) != hybrid.evidence.map(\.chunkID) else { return hybrid }
        return hybrid.replacing(evidence: ordered.enumerated().map { index, item in item.withCitationID("S\(index + 1)") })
    }

    /// Accepted evidence for a question bounded by the user's time, with
    /// every candidate kept: those dated inside `range` first, in their
    /// order, then the rest. Keyword evidence the gate accepted is never
    /// dropped for a date ("When is the priority reminder due this week?"
    /// stays on the reminder it names, whatever its date).
    ///
    /// Unless the date is the whole question, only candidates that hold its
    /// topic go first, at most two of a kind and at most
    /// `maximumDatedAheadOfProtected` ahead of the top
    /// `protectedFusedRanks` candidates (`enrichingWithinDates`).
    func puttingDatedFirst(_ result: EvidenceSearchResult, in range: DatePhraseRange, prompt: String) -> EvidenceSearchResult {
        let form = QuestionForm(prompt)
        let inRange = result.evidence.filter { isInRange($0, range, form: form) }
        guard !inRange.isEmpty, inRange.count != result.evidence.count || !isWholeDateQuestion(prompt) else { return result }
        let ordered: [RetrievalEvidence]
        if isWholeDateQuestion(prompt) {
            let ids = Set(inRange.map(\.chunkID))
            ordered = inRange + result.evidence.filter { !ids.contains($0.chunkID) }
        } else {
            // A question with a topic: only dated candidates that hold it go
            // first, a few of each kind, never past the top-ranked ones.
            ordered = Self.ordering(
                promoted: promotableDated(inRange, prompt: prompt),
                protected: Array(result.evidence.prefix(Self.protectedFusedRanks)),
                rest: [result.evidence]
            )
        }
        guard ordered.map(\.chunkID) != result.evidence.map(\.chunkID) else { return result }
        return result.replacing(evidence: ordered.enumerated().map { index, item in item.withCitationID("S\(index + 1)") })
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
        let form = questionForm(prompt, evidence: lexical.evidence)
        let anchor = LocalAnchor(form: form, evidence: lexical.evidence)
        if form.isPublic {
            // "Summarize the Aurora launch", "Draft a reply to Riya", "Who is
            // the landlord's contact?", "What is the update from Arjun?".
            return !changedTopic && (form.namesUserLifeAsSubject || anchor.namesConversationTopic
                || anchor.namesKnownPersonInPublicForm
                || (form.writesAboutSomething
                    && (anchor.person || (form.worksOnARecord && anchor.namesWholeRecordTitle) || form.mentionsUserLife)))
        }
        if form.isLocalWording { return true }
        // Meaning may rescue a question that names a person or a local item
        // by its proper name ("What did Riya mention about the hall?"), not
        // one that only shares a common word with a title.
        return anchor.person || (!changedTopic && (anchor.definiteProperNoun || anchor.asksAttributeOfRecord))
    }

    /// The gate's own reading of whether `prompt` is about the user's
    /// material, over what keyword search found for it: meaning may accept
    /// evidence for it, in either tier. A follow-up continues such a
    /// question even when its answer cited nothing.
    func asksAboutUser(
        prompt: String,
        scope: Set<SourceConnectorKind>?,
        lexical: EvidenceSearchResult
    ) -> Bool {
        if FollowUpResolver.asksAboutUser(prompt) { return true }
        if allowsSemanticAcceptance(prompt: prompt, scope: scope, lexical: lexical) { return true }
        return allowsStrictSemanticAcceptance(prompt: prompt, scope: scope, lexical: lexical)
    }

    /// The stricter meaning tier's decision for one question, with a fixed
    /// code for the clause that decided it (traces and the eval).
    struct StrictTier: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case denied
            /// A definite reference to the user's life ("When does the
            /// landlord want the deposit?"): any chunk holding one of the
            /// question's distinctive words.
            case lifeReference
            /// A lookup tied to one of the user's records by something that
            /// is not a topic word (`tiesToRecord(_:form:)`): only chunks of
            /// such a record, closer in meaning than any note named after a
            /// topic or any newsletter.
            case recordTie
        }

        let kind: Kind
        /// A constant: "scoped", "changed-topic", "public-form", "advice",
        /// "not-a-lookup", "public-name", "no-tie", "life-reference",
        /// "record-tie" or "own-record-in-public-form"; the responder adds
        /// "follow-up" and "not-needed".
        let clause: String

        var allowed: Bool { kind != .denied }

        static func denied(_ clause: String) -> StrictTier { StrictTier(kind: .denied, clause: clause) }
    }

    /// Whether the stricter meaning tier may accept evidence for a question
    /// that `allowsSemanticAcceptance` turned down
    /// (`strictTier(prompt:scope:lexical:changedTopic:)`).
    func allowsStrictSemanticAcceptance(
        prompt: String,
        scope: Set<SourceConnectorKind>?,
        lexical: EvidenceSearchResult,
        changedTopic: Bool = false
    ) -> Bool {
        strictTier(prompt: prompt, scope: scope, lexical: lexical, changedTopic: changedTopic).allowed
    }

    /// The stricter meaning tier, for a question that is not scoped and did
    /// not change the topic:
    ///
    /// - a question (not a general-knowledge form) that refers by a definite
    ///   noun to something of the user's life ("When does the landlord want
    ///   the deposit?", `QuestionForm.refersToUserLife`), with a distinctive
    ///   word some keyword candidate holds;
    /// - any other lookup in question or fragment form that asks for no
    ///   advice and checks no claim (`QuestionForm.asksToLookSomethingUp`),
    ///   when a keyword candidate is tied to it as the user's record by
    ///   something that is not a topic word (`tiesToRecord(_:form:)`);
    /// - inside a general-knowledge opener, a record named by its own name
    ///   with what is asked of it, which the record holds
    ///   (`LocalAnchor.namesOwnRecordInPublicForm`: "What's the status of
    ///   Zephyr?").
    ///
    /// How much the question's words cover a candidate is no part of it:
    /// a general question can repeat a chat line word for word ("Are
    /// mortgage rates up to 7 percent?"), and a paraphrase of a record can
    /// share almost none of its words.
    func strictTier(
        prompt: String,
        scope: Set<SourceConnectorKind>?,
        lexical: EvidenceSearchResult,
        changedTopic: Bool = false
    ) -> StrictTier {
        guard scope == nil else { return .denied("scoped") }
        guard !changedTopic else { return .denied("changed-topic") }
        let form = questionForm(prompt, evidence: lexical.evidence)
        if form.isPublic {
            return LocalAnchor(form: form, evidence: lexical.evidence).namesOwnRecordInPublicForm
                ? StrictTier(kind: .recordTie, clause: "own-record-in-public-form")
                : .denied("public-form")
        }
        if form.refersToUserLife, !form.asksForAdvice {
            let words = distinctiveWords(in: prompt)
            if lexical.evidence.contains(where: { !distinctiveWords(in: Self.text(of: $0)).isDisjoint(with: words) }) {
                return StrictTier(kind: .lifeReference, clause: "life-reference")
            }
        }
        guard !form.asksForAdvice else { return .denied("advice") }
        guard form.asksToLookSomethingUp else { return .denied("not-a-lookup") }
        if lexical.evidence.contains(where: { tiesToRecord($0, form: form) }) {
            return StrictTier(kind: .recordTie, clause: "record-tie")
        }
        let namedElsewhere = lexical.evidence.contains { !holdsEveryTypedName($0, form: form) }
            && !lexical.evidence.contains { holdsEveryTypedName($0, form: form) }
        return .denied(namedElsewhere ? "public-name" : "no-tie")
    }

    /// Whether `item` is the user's own record the question is about, by
    /// something that is not a topic word both happen to share:
    ///
    /// - a person of the record the question names as a person
    ///   (`LocalAnchor.namesPersonOf`): a conversation's participant or
    ///   sender, a person's mail's sender, a contact, an event's attendee;
    /// - the record's title: its whole title when that names a record
    ///   ("the Garden plan", "Gateway todo", not "a Japan trip"), or its
    ///   own name after "the", "this", "my", … ("the Zephyr deadline");
    /// - a date of the user's time the record is dated in;
    /// - a definite reference to the user's life the record holds ("the
    ///   deposit").
    ///
    /// Every name the question types with a capital mid-sentence must be
    /// the record's: in its title or metadata, or for a person or title
    /// tie also in its text ("Is the Kubernetes cluster free?" over a chat
    /// that mentions it names a public thing). A mail from a service or a
    /// newsletter is never tied. "Are mortgage rates up to 7 percent?" over
    /// a friend's chat that says so word for word is not tied either.
    ///
    /// - Parameter countsLifeReferences: Whether a definite reference to
    ///   the user's life ties the record; not for a question the intent
    ///   check labelled general (`keepingRecordTied`).
    func tiesToRecord(_ item: RetrievalEvidence, form: QuestionForm, countsLifeReferences: Bool = true) -> Bool {
        let isMail = item.sourceType == SourceConnectorKind.appleMail.rawValue
        if isMail, !LocalAnchor.isFromAPerson(item) { return false }
        // A record tied by its person or its title may hold the other names
        // the question types in its text ("Did Riya say Zephyr moved?" over
        // Riya's chat that names Zephyr only in a message).
        if holdsEveryTypedName(item, form: form, inText: true) {
            if LocalAnchor.namesPersonOf(item, form: form) { return true }
            if LocalAnchor.namesRecordByTitle(item, form: form), asksOnlyWhatItHolds(item, form: form) { return true }
        }
        guard holdsEveryTypedName(item, form: form) else { return false }
        if form.refersToUserTime, dateReadings(of: form).contains(where: { isInRange(item, $0, form: form) }) { return true }
        guard countsLifeReferences else { return false }
        let held = Set(SourceVocabulary.normalize(Self.text(of: item)).tokens)
        return !form.lifeReferences.isDisjoint(with: held)
    }

    /// A fragment ("Japan trip ideas for a week", "Garden tomatoes
    /// diseases?") is a search for something: what the record does not
    /// hold is the topic asked about, unless it only asks for what a
    /// record holds ("Zephyr budget deadline?"). A question names what it
    /// asks in its own frame.
    private func asksOnlyWhatItHolds(_ item: RetrievalEvidence, form: QuestionForm) -> Bool {
        guard !form.isQuestionShaped else { return true }
        let held = Set(contentTokens(in: Self.text(of: item)).map(Self.stem))
        return contentTokens(in: form.tokens.joined(separator: " ")).allSatisfy { word in
            held.contains(Self.stem(word)) || LocalAnchor.isRecordFrame(word)
        }
    }

    /// Every name typed with a capital mid-sentence is in `item`'s title or
    /// metadata (a participant, a sender), or with `inText` also in its
    /// text.
    private func holdsEveryTypedName(_ item: RetrievalEvidence, form: QuestionForm, inText: Bool = false) -> Bool {
        let itemNames = Set(SourceVocabulary.normalize(
            ([item.sourceTitle] + item.metadata.values + (inText ? [item.excerpt] : [])).joined(separator: " ")
        ).tokens)
        return form.properNouns.filter { !$0.isSentenceInitial }.map(\.word).allSatisfy(itemNames.contains)
    }

    /// A note or file named after a topic ("Consistent hashing", "Kubernetes
    /// notes"), or a mail from a service or a newsletter: what a general
    /// question about that topic is closest to.
    private func isTopicSource(_ item: RetrievalEvidence) -> Bool {
        LocalAnchor.isTopicSource(item)
    }

    /// The stricter meaning tier: only chunks the vector search scored at
    /// `strictSemanticAcceptanceThreshold` that also hold one of the
    /// question's distinctive words. For `.recordTie`, only chunks of a
    /// record tied to the question (`tiesToRecord(_:form:)`, or the record a
    /// general-knowledge opener names), and only when they are closer in
    /// meaning than every topic note or newsletter by
    /// `strictTopicMargin`: a question whose nearest source is a note about
    /// its topic is about the topic.
    func evaluateStrictSemantic(
        prompt: String,
        result: EvidenceSearchResult,
        kind: StrictTier.Kind = .lifeReference,
        configuration: RetrievalConfiguration = .standard
    ) -> (acceptance: EvidenceAcceptance, result: EvidenceSearchResult) {
        let words = distinctiveWords(in: prompt)
        var kept = result.evidence.filter { item in
            (item.signals.cosineSimilarity ?? -1) >= configuration.strictSemanticAcceptanceThreshold
                && !distinctiveWords(in: Self.text(of: item)).isDisjoint(with: words)
        }
        var reason = result.semanticCoverageIncomplete
            ? "no strict semantic match; meaning-based index incomplete"
            : "no strict semantic match holding a question word"
        if kind == .recordTie, !kept.isEmpty {
            let form = questionForm(prompt, evidence: result.evidence)
            let tied = kept.filter { item in
                form.isPublic
                    ? LocalAnchor(form: form, evidence: [item], context: result.evidence).namesOwnRecordInPublicForm
                    : tiesToRecord(item, form: form)
            }
            let topicCosine = result.evidence.filter(isTopicSource).compactMap(\.signals.cosineSimilarity).max()
            kept = tied.filter { item in
                guard let topicCosine else { return true }
                return (item.signals.cosineSimilarity ?? -1) >= topicCosine + configuration.strictTopicMargin
            }
            if kept.isEmpty {
                reason = tied.isEmpty
                    ? "no strict semantic match on a record tied to the question"
                    : "a topic note or newsletter is as close in meaning"
            }
        }
        guard !kept.isEmpty else {
            return (EvidenceAcceptance(accepted: false, reason: reason), .empty)
        }
        let accepted = result.replacing(
            evidence: kept.enumerated().map { index, item in item.withCitationID("S\(index + 1)") },
            isLowConfidence: result.semanticCoverageIncomplete
        )
        return (EvidenceAcceptance(accepted: true, reason: "strict semantic match holding a question word"), accepted)
    }

    /// Content words of four letters or more that are not generic work
    /// words, by crude stem.
    private func distinctiveWords(in text: String) -> Set<String> {
        Set(contentTokens(in: text).filter { $0.count >= 4 && !Self.genericInternalTerms.contains($0) }.map(Self.stem))
    }

    private static func text(of item: RetrievalEvidence) -> String {
        [item.sourceTitle, item.excerpt].joined(separator: " ")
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

    /// True when `prompt` names something by an identifier such as `AUR-042`
    /// or a booking code (`DistinctiveIdentifiers`), which only local
    /// sources can know.
    func containsDistinctiveIdentifier(in prompt: String) -> Bool {
        !distinctiveIdentifiers(in: prompt).isEmpty
    }

    /// - Parameter isAboutUser: The question is known to be about the user's
    ///   records. A bare code or number then counts wherever it is held;
    ///   otherwise only as a reference, because standards, products and
    ///   plain numbers look the same (`DistinctiveIdentifiers.tiesQuestion`).
    private func hasMatchingDistinctiveIdentifier(
        prompt: String,
        evidence: [RetrievalEvidence],
        isAboutUser: Bool = false
    ) -> Bool {
        guard let identifiers = DistinctiveIdentifiers(in: prompt) else { return false }
        return evidence.contains { item in
            let parts = [item.sourceTitle, item.sourcePath, item.excerpt]
            return isAboutUser ? identifiers.isHeld(by: parts) : identifiers.tiesQuestion(to: parts)
        }
    }

    private func distinctiveIdentifiers(in text: String) -> [String] {
        DistinctiveIdentifiers(in: text)?.values ?? []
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
        "recommend", "suggest", "show me how", "draft", "compose",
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
        HinglishWording.englishTokens(
            SourceVocabulary.normalize(prompt).tokens,
            typedAsNames: QuestionForm.namesTypedMidSentence(QuestionForm.properNouns(in: prompt))
        )
    }

    /// Words that put the user in the question: "my", "our", "did I", "I
    /// sent", "am I", "are we meeting", "when do I", "do I have", "do I owe",
    /// "did Karan send me", "will Riya call". "How do I call a function?",
    /// "Can I fly with a power bank?", "Explain it to me", "Is it safe for
    /// me?" and "Tell me about …" are generic and do not.
    static func isPersonal(_ rawTokens: [String]) -> Bool {
        let tokens = QuestionForm.strippingLeadIns(rawTokens)
        // "My friend said Kubernetes pods are dead, is that true?": the
        // possessive only introduces who made a general claim to check.
        if tokens.indices.contains(where: { possessives.contains(tokens[$0]) && !introducesReportedClaim(possessiveAt: $0, in: tokens) }) {
            return true
        }
        for index in tokens.indices {
            let token = tokens[index]
            let previous = index > 0 ? tokens[index - 1] : nil
            let next = index + 1 < tokens.count ? tokens[index + 1] : nil
            switch token {
            case "i", "we":
                // "I heard sourdough bread is easier to digest, true?": a
                // general claim to check, not what the user did.
                if index == 0, let next, hearsayVerbs.contains(next), statesAClaim(after: index + 1, in: tokens) {
                    continue
                }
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
                // "Did Karan send the invoice?", "Will Riya call?", "What did
                // Harbor Plumbing quote?": someone else, named in up to three
                // words, doing something the user is waiting on.
                // "How much does Netflix charge?" asks a price, not a record:
                // longer names and deal verbs count only in the past.
                func namedSubject(_ distance: Int, _ auxiliaries: Set<String>) -> Bool {
                    index >= distance && auxiliaries.contains(tokens[index - distance])
                        && tokens[(index - distance + 1)..<index].allSatisfy { word in
                            !FollowUpResolver.functionWords.contains(word) && !["i", "we", "you"].contains(word)
                        }
                }
                if objectVerbs.contains(token), namedSubject(2, thirdPersonAuxiliaries) { return true }
                if objectVerbs.contains(token) || transactionVerbs.contains(token),
                   (2...4).contains(where: { namedSubject($0, ["did", "has", "have", "had"]) }) {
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
        // "Someone told me Kubernetes pods are deprecated, true?", "A friend
        // sent me a recipe, is 75 percent hydration too wet?": an indefinite
        // someone, then a general claim to check. The user is not the point.
        if hasIndefiniteSubject(before: index - 1, in: tokens), statesAClaim(after: index, in: tokens) {
            return false
        }
        // "My doctor told me vitamin D helps sleep, true?", "Our landlord
        // told us inflation will drop": someone of the user's reports a
        // general claim to check, the same as "My friend said …".
        if reportingVerbs.contains(verb), hasPossessiveSubject(before: index - 1, in: tokens),
           statesAClaim(after: index, in: tokens) {
            return false
        }
        // "When's Dr Mehta seeing me?", "Who's picking me up?": someone is
        // doing it to the user.
        if progressiveRecordVerbs.contains(verb), index >= 2,
           !nonRecordSubjects.contains(tokens[index - 2]), !hasIndefiniteSubject(before: index - 1, in: tokens) {
            return true
        }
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

    /// "My friend said …", "My mom told me …" followed by a general claim
    /// to check.
    /// "Our landlord told us …" and "My new boss says …" too: a possessive,
    /// one or two words naming the speaker, then a reporting verb.
    private static func introducesReportedClaim(possessiveAt index: Int, in tokens: [String]) -> Bool {
        guard ["my", "our"].contains(tokens[index]),
              let verbIndex = [index + 2, index + 3].first(where: { $0 < tokens.count && reportingVerbs.contains(tokens[$0]) }),
              tokens[(index + 1)..<verbIndex].allSatisfy({ !FollowUpResolver.functionWords.contains($0) }) else {
            return false
        }
        let next = verbIndex + 1 < tokens.count ? tokens[verbIndex + 1] : nil
        let afterVerb = next.map(["me", "us"].contains) == true ? verbIndex + 1 : verbIndex
        guard afterVerb < tokens.count else { return false }
        return statesAClaim(after: afterVerb, in: tokens)
    }

    /// "I heard …", "I read …" before a claim.
    private static let hearsayVerbs: Set<String> = ["heard", "read", "saw", "hear", "think", "thought"]

    private static let reportingVerbs: Set<String> = [
        "said", "says", "told", "tells", "thinks", "claims", "claimed", "insists", "swears", "reckons",
    ]

    /// "my doctor told", "our new landlord told": a possessive and up to two
    /// words before the verb.
    private static func hasPossessiveSubject(before verbIndex: Int, in tokens: [String]) -> Bool {
        (2...3).contains { distance in
            verbIndex >= distance && possessives.contains(tokens[verbIndex - distance])
                && tokens[(verbIndex - distance + 1)..<verbIndex].allSatisfy { !FollowUpResolver.functionWords.contains($0) }
        }
    }

    /// "someone told", "people sent", "a friend sent", "they told".
    private static func hasIndefiniteSubject(before verbIndex: Int, in tokens: [String]) -> Bool {
        guard verbIndex >= 1 else { return false }
        if indefiniteSubjects.contains(tokens[verbIndex - 1]) { return true }
        return verbIndex >= 2 && ["a", "an", "some"].contains(tokens[verbIndex - 2])
    }

    /// The words after "me" assert something general to check ("Kubernetes
    /// pods are deprecated, true?", "sourdough is healthier, is it?") rather
    /// than ask what was sent or said ("… who was it?").
    private static func statesAClaim(after index: Int, in tokens: [String]) -> Bool {
        let rest = tokens[(index + 1)...]
        guard rest.contains(where: claimVerbs.contains) || rest.last.map(claimTags.contains) == true else { return false }
        return !rest.contains(where: claimQuestionWords.contains)
    }

    private static let indefiniteSubjects: Set<String> = [
        "someone", "somebody", "people", "everyone", "everybody", "anyone", "anybody", "they", "folks",
    ]

    private static let claimVerbs: Set<String> = [
        "is", "are", "was", "were", "s", "re", "causes", "cause", "can", "will", "makes", "make",
        "helps", "works", "has", "have",
    ]

    private static let claimTags: Set<String> = ["true", "right", "really", "correct", "myth", "fact"]

    private static let claimQuestionWords: Set<String> = [
        "who", "whom", "whose", "which", "when", "where", "what", "my", "our",
    ]

    /// "Dr Mehta is seeing me", "Riya is picking us up".
    private static let progressiveRecordVerbs: Set<String> = [
        "seeing", "meeting", "calling", "picking", "visiting", "paying", "sending", "emailing",
        "texting", "messaging", "inviting", "joining", "driving", "collecting", "interviewing",
    ]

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

    /// The chunks that name one of `names`; when none does, the chunks that
    /// hold two of the question's distinctive words besides the names ("the
    /// version bump" in a group chat whose participants are handles, for
    /// "What did Karan say about the version bump?"). "What did Karan send?"
    /// has no such words, so a chunk that never names Karan stays out.
    func keepingChunksNaming(
        _ names: [String],
        orHoldingTopicOf prompt: String,
        in result: EvidenceSearchResult
    ) -> EvidenceSearchResult {
        let naming = keepingChunksNaming(names, in: result)
        guard naming.evidence.isEmpty else { return naming }
        let topic = distinctiveWords(in: prompt).subtracting(names.map(Self.stem))
        guard topic.count >= 2 else { return naming }
        let kept = result.evidence.filter { distinctiveWords(in: Self.text(of: $0)).intersection(topic).count >= 2 }
        return result.replacing(evidence: kept.enumerated().map { index, item in item.withCitationID("S\(index + 1)") })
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

    /// `genericAuxiliaries`, for `QuestionForm`.
    static var genericAuxiliaryWords: Set<String> { genericAuxiliaries }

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

    /// What a business or person does in a deal with the user: "What did
    /// Harbor Plumbing quote?", "Did the garage charge VAT?" is not one
    /// ("the" is no name).
    private static let transactionVerbs: Set<String> = [
        "quote", "quoted", "charge", "charged", "bill", "billed", "refund", "refunded", "estimate",
    ]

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
        singleEntityNeedsTitle: Bool = false,
        titleSupportsTerm: Bool = false,
        recordNames: Set<String> = [],
        lifeReferences: Set<String> = []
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
        let form = QuestionForm(prompt)
        let reasons = evidence.compactMap { item in
            let title = Set(contentTokens(in: item.sourceTitle))
            return acceptanceReason(
                queryTokens: queryTokens,
                evidenceText: [item.sourceTitle, item.sourcePath, item.excerpt].joined(separator: " "),
                title: singleEntityNeedsTitle ? title : nil,
                requiresSupportingTerm: requiresSupportingTerm,
                // "What about my gym?": a new word the chunk's title holds
                // needs no second word.
                supportingTitle: titleSupportsTerm ? title : [],
                // "When is Zephyr due?": the record's own name, in its title;
                // "the deposit", wherever the chunk holds it.
                recordNames: recordNames.intersection(title).union(lifeReferences),
                // "a grace period" over a chat with Grace Lee: the word is
                // that record's person only when the question names her.
                notEntities: LocalAnchor.personWordsUsedAsCommonWords(of: item, form: form)
            )
        }
        if let reason = reasons.first {
            return EvidenceAcceptance(accepted: true, reason: reason, basis: .keyword)
        }
        return EvidenceAcceptance(accepted: false, reason: "lexical overlap below absolute threshold")
    }

    /// - Parameters:
    ///   - title: When given, a single long word counts only if the chunk's
    ///     title holds it.
    ///   - supportingTitle: A word of the chunk's title that stands alone
    ///     even when a supporting term is required.
    ///   - recordNames: Words that name this chunk's record by its title
    ///     (`LocalAnchor.recordNames`): one is enough at any length.
    ///   - notEntities: Words of the question that name a person of this
    ///     chunk's record, which the question does not use as that person
    ///     (`LocalAnchor.personWordsUsedAsCommonWords`): a supporting term
    ///     at most, never the distinctive entity.
    private func acceptanceReason(
        queryTokens: [String],
        evidenceText: String,
        title: Set<String>?,
        requiresSupportingTerm: Bool,
        supportingTitle: Set<String> = [],
        recordNames: Set<String> = [],
        notEntities: Set<String> = []
    ) -> String? {
        let evidenceTokens = Set(contentTokens(in: evidenceText))
        let overlap = Set(queryTokens).intersection(evidenceTokens)
        let distinctiveOverlap = overlap.filter {
            $0.count >= 4 && !Self.genericInternalTerms.contains($0) && !notEntities.contains($0)
        }

        if !distinctiveOverlap.isEmpty && overlap.count >= 2 {
            return "distinctive entity and supporting term matched"
        }
        if !overlap.isDisjoint(with: recordNames) {
            return "record named by its title matched"
        }
        if !distinctiveOverlap.isDisjoint(with: supportingTitle) {
            return "distinctive title word matched"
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
    /// A date of the user's own time bounds a record or event: "What did
    /// we discuss last Tuesday?", "Anything due next week?", "What's on
    /// Friday?" (`refersToUserTime(_:)`).
    private(set) var refersToUserTime: Bool
    /// A date bounds something that happened about a topic, and nobody does
    /// it (`UserTimeReading.ifARecordHoldsTopic`): the user's time only if
    /// a dated record of the user's holds the topic.
    let userTimeNeedsRecord: Bool
    /// A definite reference to a role or record of the user's life, in a
    /// question: "When does the landlord want the deposit?", "Did the
    /// plumber send the quote?" (`refersToUserLife(_:)`).
    let refersToUserLife: Bool
    /// Asks the assistant to write something: "Summarize …", "Draft …",
    /// "Write …", "Describe …", "Recommend …", "Reply to …".
    let isGenerativeRequest: Bool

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
        /// "Riya's", "Riya ka": the name owns what follows.
        var isPossessive = false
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

    /// First-person wording that asks about the user's own items as items:
    /// "my" or "our" before a kind of item ("my notes", "our calendar"),
    /// or a count or list of a kind of item ("How many reminders do I
    /// have?", "List the emails I sent Lina"). A question the intent check
    /// labelled general still reads them (`EvidenceAcceptancePolicy.keepingRecordTied`).
    var asksAboutOwnItems: Bool {
        guard isPersonal, tokens.contains(where: Self.ownItemKinds.contains) else { return false }
        let ownsKind = tokens.indices.dropLast().contains { index in
            ["my", "our"].contains(tokens[index]) && Self.ownItemKinds.contains(tokens[index + 1])
        }
        if ownsKind { return true }
        return tokens.first.map(["list", "show", "count"].contains) == true
            || zip(tokens, tokens.dropFirst()).contains { $0 == "how" && $1 == "many" }
    }

    /// Kinds of the user's items, as a count or list asks for them.
    private static let ownItemKinds: Set<String> = [
        "notes", "emails", "mails", "messages", "texts", "chats", "reminders", "events", "meetings",
        "appointments", "files", "documents", "docs", "photos", "pictures", "contacts", "bookmarks",
        "calendar", "inbox", "lists", "todos", "tasks",
    ]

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
        opensPublic && !isPersonal && !asksPrivateAttribute && !mentionsLocal && !refersToUserTime
    }

    /// Wording that is about the user whatever was retrieved.
    var isLocalWording: Bool { isPersonal || asksPrivateAttribute || refersToUserTime }

    init(_ prompt: String) {
        self.init(tokens: SourceVocabulary.normalize(prompt).tokens, properNouns: Self.properNouns(in: prompt))
    }

    init(tokens rawTokens: [String], properNouns: [ProperNoun] = []) {
        let english = HinglishWording.englishTokens(rawTokens, typedAsNames: Self.namesTypedMidSentence(properNouns))
        let tokens = Self.directQuestionOrder(Self.strippingLeadIns(english))
        self.tokens = tokens
        self.properNouns = properNouns
        isPersonal = EvidenceAcceptancePolicy.isPersonal(tokens)
        let text = tokens.joined(separator: " ")
        mentionsLocal = EvidenceAcceptancePolicy.mentionsLocalMaterial(text)
        asksPrivateAttribute = Self.asksPrivateAttribute(tokens)
        opensPublic = Self.opensPublic(tokens)
        let userTime = Self.userTimeReading(tokens)
        refersToUserTime = userTime == .userTime
        userTimeNeedsRecord = userTime == .ifARecordHoldsTopic
        refersToUserLife = Self.refersToUserLife(tokens)
        isGenerativeRequest = tokens.first.map(Self.generativeVerbs.contains) ?? false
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

    /// The same form, read as bounded by the user's own time: a dated
    /// record of the user's holds the topic (`userTimeNeedsRecord`).
    func confirmingUserTime() -> QuestionForm {
        var form = self
        form.refersToUserTime = true
        return form
    }

    /// Words typed with a capital inside a sentence ("the capital of
    /// Maine", "Who is Kal Penn?"): names, never read as Hinglish.
    static func namesTypedMidSentence(_ properNouns: [ProperNoun]) -> Set<String> {
        Set(properNouns.filter { !$0.isSentenceInitial }.map(\.word))
    }

    private static func opensPublic(_ tokens: [String]) -> Bool {
        let text = tokens.joined(separator: " ")
        if let opener = EvidenceAcceptancePolicy.publicKnowledgeOpener(in: text) {
            if let closers = EvidenceAcceptancePolicy.conditionalOpeners[opener] {
                return tokens.last.map(closers.contains) ?? false
            }
            return !asksWhatSomethingIsDoing(Array(tokens.dropFirst(opener.split(separator: " ").count)), opener: opener)
        }
        if FollowUpResolver.opensWithDummyIt(tokens) { return true }
        let padded = " \(text) "
        return EvidenceAcceptancePolicy.generalAdvicePhrases.contains { padded.contains(" \($0) ") }
    }

    /// "What is the book club reading?", "Who is the plumber bringing?":
    /// "what is" opens a progressive clause about a definite thing, not a
    /// definition. "What is the meaning of life?" and "What is machine
    /// learning?" are definitions: the -ing word must close the question,
    /// up to function and time words, after "the <thing>".
    private static func asksWhatSomethingIsDoing(_ tail: [String], opener: String) -> Bool {
        // "Who is doing the version bump?", "Who's bringing the cake?",
        // "What is happening with the venue?": who or what does something,
        // not what a thing is.
        if progressiveOpeners.contains(opener), tail.count >= 2, let first = tail.first,
           first.count > 5, first.hasSuffix("ing"), !nonVerbIngWords.contains(first) {
            return true
        }
        guard progressiveOpeners.contains(opener), tail.count >= 3,
              ["the", "this", "that", "these", "those", "your"].contains(tail[0]) else { return false }
        guard let verb = tail.indices.dropFirst(2).first(where: { index in
            let word = tail[index]
            return word.count > 5 && word.hasSuffix("ing") && !nonVerbIngWords.contains(word)
        }) else { return false }
        // "the book club reading", not "the benefits of running".
        return tail[1..<verb].allSatisfy { !FollowUpResolver.functionWords.contains($0) }
            && tail[(verb + 1)...].allSatisfy {
                FollowUpResolver.functionWords.contains($0) || FollowUpResolver.timeWords.contains($0) || closingTimeWords.contains($0)
            }
    }

    /// "… this winter", "… now".
    private static let closingTimeWords: Set<String> = [
        "now", "currently", "lately", "winter", "summer", "spring", "autumn", "fall", "season", "term",
    ]

    private static let progressiveOpeners: Set<String> = [
        "what is", "what s", "whats", "what are", "what re", "who is", "who s", "who are", "who re",
    ]

    /// Nouns that end in -ing.
    private static let nonVerbIngWords: Set<String> = [
        "nothing", "something", "anything", "everything", "morning", "evening", "string", "strings",
        "spring", "building", "setting", "settings", "thing", "things", "meaning", "wedding",
        "ceiling", "feeling", "beginning", "ending", "clothing", "pudding", "during", "according",
        "earring", "duckling", "sibling", "pricing", "scheduling", "learning", "computing",
        "programming", "engineering", "marketing", "funding", "parking", "housing", "lightning",
    ]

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

    /// An embedded or trailing definition put back in the order a public
    /// opener reads: "(Can you tell me / Do you know) what Rust ownership
    /// is" → "what is Rust ownership", "how Docker images work" → "how does
    /// Docker images work", "Rust ownership - what is it?" → "what is Rust
    /// ownership". Any other question is returned unchanged.
    static func directQuestionOrder(_ tokens: [String]) -> [String] {
        var tokens = tokens
        // "Tell me what X is": the request frames an embedded question.
        if tokens.count > 3, tokens[0] == "tell", tokens[1] == "me", ["what", "who", "how"].contains(tokens[2]) {
            let embedded = Array(tokens.dropFirst(2))
            let reordered = directQuestionOrder(embedded)
            if reordered != embedded { return reordered }
        }
        func hasContent(_ words: ArraySlice<String>) -> Bool {
            words.contains { $0.count > 1 && !FollowUpResolver.functionWords.contains($0) && !FollowUpResolver.speakerWords.contains($0) }
        }
        // "what X is", "who X are": the verb closes the embedded question.
        if tokens.count >= 3, ["what", "who"].contains(tokens[0]), let last = tokens.last, ["is", "are"].contains(last) {
            let body = tokens[1..<(tokens.count - 1)]
            if hasContent(body), !body.contains(where: embeddedVerbs.contains) {
                return [tokens[0], last] + body
            }
        }
        // "what X does": what it is for ("Tell me what vitamin D does").
        if tokens.count >= 3, tokens[0] == "what", let last = tokens.last, ["does", "do"].contains(last) {
            let body = tokens[1..<(tokens.count - 1)]
            if hasContent(body), !body.contains(where: embeddedVerbs.contains) {
                return ["what", last] + body + ["do"]
            }
        }
        // "how X works".
        if tokens.count >= 3, tokens[0] == "how", let last = tokens.last, ["work", "works"].contains(last) {
            let body = tokens[1..<(tokens.count - 1)]
            if hasContent(body), !body.contains(where: embeddedVerbs.contains) {
                return ["how", "does"] + body + ["work"]
            }
        }
        // "X - what is it?", "X: how does it work?", and with a closing
        // adverb: "X, what is it exactly?", "X - how does it work again?".
        var closed = tokens[...]
        while closed.count > 1, let last = closed.last, closingAdverbs.contains(last) { closed = closed.dropLast() }
        for (tail, opener) in trailingDefinitions where closed.count > tail.count {
            let split = closed.count - tail.count
            guard Array(closed[split...]) == tail else { continue }
            let body = tokens[..<split]
            guard hasContent(body), !body.contains(where: embeddedVerbs.contains) else { continue }
            tokens = opener + body + (opener.first == "how" ? ["work"] : [])
            return tokens
        }
        return tokens
    }

    /// Verbs that would make the words before a closing "is" a clause of
    /// their own ("what time does it start is …").
    private static let embeddedVerbs: Set<String> = [
        "is", "are", "was", "were", "s", "re", "do", "does", "did", "has", "have", "had",
    ]

    /// Words that only close a question: "…, what is it exactly?".
    private static let closingAdverbs: Set<String> = [
        "exactly", "again", "actually", "really", "even", "anyway", "anyways", "precisely", "then",
    ]

    private static let trailingDefinitions: [(tail: [String], opener: [String])] = [
        (["what", "is", "it"], ["what", "is"]), (["what", "s", "it"], ["what", "is"]),
        (["what", "is", "that"], ["what", "is"]), (["what", "s", "that"], ["what", "is"]),
        (["what", "are", "they"], ["what", "are"]), (["what", "are", "those"], ["what", "are"]),
        (["how", "does", "it", "work"], ["how", "does"]), (["how", "do", "they", "work"], ["how", "does"]),
        (["what", "re", "they"], ["what", "are"]),
    ]

    private static let leadInWords: Set<String> = [
        "so", "ok", "okay", "hey", "hi", "hello", "please", "um", "uh", "umm", "well", "now",
        "and", "also", "oh", "hmm", "alright", "right", "yo", "btw", "but", "then", "plus",
    ]

    private static let leadInPhrases: [[String]] = [
        ["quick", "question"], ["can", "you"], ["could", "you"], ["would", "you"], ["will", "you"],
        ["can", "u"], ["do", "you", "know"], ["i", "wonder"], ["i", "was", "wondering"],
        ["same", "for"], ["one", "more", "thing"], ["by", "the", "way"], ["just", "curious"],
    ]

    /// Asks what to do rather than what is recorded: a modal ("What should
    /// I cook?", "Can I fly with a power bank?") or an advice phrase.
    var asksForAdvice: Bool {
        let padded = " \(tokens.joined(separator: " ")) "
        return tokens.contains(where: Self.adviceModals.contains)
            || EvidenceAcceptancePolicy.generalAdvicePhrases.contains { padded.contains(" \($0) ") }
    }

    /// A lookup the strict meaning tier may check: a question ("Which
    /// gateway is on the todo?") or a bare fragment ("version bump
    /// status?"), not a request ("Plan me a trip"), asking for no advice
    /// ("How do I …", "What should …") and checking no claim ("…, true?").
    var asksToLookSomethingUp: Bool {
        guard let first = tokens.first, !asksForAdvice, !tokens.contains(where: Self.evaluativeWords.contains),
              !(tokens.last.map(Self.claimTags.contains) ?? false) else { return false }
        if isQuestionShaped { return !asksAsAGenericPerson }
        // A fragment: a few words, not opening with a request.
        return tokens.filter { $0.count > 1 }.count <= 6 && !Self.imperativeOpeners.contains(first)
            && !FollowUpResolver.requestVerbs.contains(first) && !Self.generativeVerbs.contains(first)
    }

    /// Words that ask for a judgement, not a record: "Japan in spring
    /// worth visiting?", "Is Rust ownership hard?", "Is it safe?".
    private static let evaluativeWords: Set<String> = [
        "worth", "worthwhile", "good", "bad", "better", "worse", "best", "worst", "safe", "unsafe",
        "healthy", "unhealthy", "hard", "easy", "difficult", "overrated", "underrated", "popular",
        "recommended", "advisable", "ideal", "enough",
    ]

    /// "How do I …", "Do I need a visa for Japan?", "Can we fly with a
    /// power bank?", "Does one tip in Tokyo?": anyone asking, in the
    /// present, what applies to them (`EvidenceAcceptancePolicy.isPersonal`
    /// reads these as generic too).
    private var asksAsAGenericPerson: Bool {
        tokens.indices.dropFirst().contains { index in
            ["i", "we", "you", "u", "one"].contains(tokens[index])
                && EvidenceAcceptancePolicy.genericAuxiliaryWords.contains(tokens[index - 1])
        }
    }

    private static let imperativeOpeners: Set<String> = [
        "make", "help", "plan", "give", "get", "create", "build", "search", "look", "send", "book", "set",
        "remind", "add", "open", "play", "call", "text", "email", "buy", "order", "convert", "calculate",
    ]

    /// A general-knowledge request to write something that asks for no
    /// advice ("Summarize the Aurora launch", not "Suggest me some Japan
    /// visa tips"): its object decides whether it is about the user.
    var writesAboutSomething: Bool { isGenerativeRequest && !asksForAdvice }

    /// Verbs that open a request to write something.
    private static let generativeVerbs: Set<String> = [
        "write", "draft", "compose", "summarize", "summarise", "reply", "describe", "recommend", "suggest",
    ]

    /// Attributes a person, place or record has (finding E): "Riya's car
    /// plate", "the Goa villa wifi", "Mom's shoe size".
    static let attributeNouns: Set<String> = [
        "password", "passcode", "code", "pin", "number", "address", "account", "dose", "dosage",
        "size", "plate", "wifi", "username", "login", "phone",
    ]

    /// Whether a date of the user's own time bounds what is asked: a date
    /// near today (not "in 2018"), and either a record or event word ("What
    /// did we discuss last Tuesday?", "Meetings next week?", "Anything due
    /// tomorrow?"), or only the date to ask about ("What's on Friday?",
    /// "Friday?"). "What is the weather tomorrow?", "Mortgage rates today",
    /// "Best time to visit Japan next month" and a claim to check ("…
    /// inflation will drop next year, true?") are general.
    static func refersToUserTime(_ tokens: [String]) -> Bool {
        userTimeReading(tokens) == .userTime
    }

    /// How a date in the question bounds it.
    enum UserTimeReading: Equatable, Sendable {
        /// No date of the user's own time ("What happened to interest rates
        /// last month?", "What is the weather tomorrow?").
        case none
        /// A date of the user's own time ("What did we discuss last
        /// Tuesday?", "Anything due tomorrow?").
        case userTime
        /// Something happened at a recent date, about a topic, and nobody
        /// does it ("What happened with the firmware freeze last
        /// Tuesday?"): the user's time only when one of the user's own
        /// records dated in that range holds the topic
        /// (`EvidenceAcceptancePolicy.questionForm(_:evidence:)`); news
        /// otherwise.
        case ifARecordHoldsTopic
    }

    /// `refersToUserTime(_:)`, with the case a dated record decides.
    static func userTimeReading(_ tokens: [String]) -> UserTimeReading {
        let text = tokens.joined(separator: " ")
        let padded = " \(text) "
        guard !tokens.isEmpty,
              !EvidenceAcceptancePolicy.generalAdvicePhrases.contains(where: { padded.contains(" \($0) ") }),
              !(tokens.last.map(claimTags.contains) ?? false) else { return .none }
        let resolver = DatePhraseResolver()
        let match = resolver.bestMatch(in: text, preferring: .past)
        let cue = recordOrEventCue(tokens, dateWords: Set(SourceVocabulary.normalize(match?.phrase ?? "").tokens))
        guard let match else {
            // "What's the latest email?", "What is the next meeting?": a
            // recency word right after the opener, and a record word.
            guard cue == .userTime, let opener = EvidenceAcceptancePolicy.publicKnowledgeOpener(in: text) else { return .none }
            let body = tokens.dropFirst(opener.split(separator: " ").count).drop { $0 == "the" }
            return body.first.map(recencyWords.contains) == true ? .userTime : .none
        }
        let horizon: TimeInterval = 400 * 86_400
        let now = resolver.currentDate
        guard match.range.end > now.addingTimeInterval(-horizon),
              match.range.start < now.addingTimeInterval(horizon) else { return .none }
        if cue != .none { return cue }
        let dateWords = Set(SourceVocabulary.normalize(match.phrase).tokens)
        // "What's on Friday?": the opener asks only about the date.
        if let opener = EvidenceAcceptancePolicy.publicKnowledgeOpener(in: text) {
            let body = tokens.dropFirst(opener.split(separator: " ").count)
                .drop { ["the", "on", "in", "for", "at", "planned", "happening"].contains($0) }
            return body.first.map(dateWords.contains) == true ? .userTime : .none
        }
        // "Friday?", "Anything tomorrow?": nothing but the date.
        return tokens.allSatisfy { word in
            dateWords.contains(word) || FollowUpResolver.functionWords.contains(word)
                || FollowUpResolver.speakerWords.contains(word) || ["anything", "something", "on", "planned"].contains(word)
        } ? .userTime : .none
    }

    /// A record or happening of the user's: a source, record or attribute
    /// noun or a record's state ("email", "meeting", "due", "booked"), or an
    /// event noun ("plans", "flight") or a reporting or event verb ("said",
    /// "decided", "happened", "moved") said of the user. Not any past
    /// tense: "What did Apple announce last week?", "Kubernetes 1.31
    /// released last month?" are news.
    ///
    /// An event or a verb counts only when the user is in the question
    /// ("What did we discuss last Tuesday?") or nobody else is ("Who called
    /// yesterday?", "What was decided on Monday?"). Someone else is a word
    /// that does or undergoes it: the verb's subject ("What did the Rust
    /// team say last week?", "What did Apple charge yesterday?") or what it
    /// happened to ("What happened to compound interest rates last
    /// month?"). That makes it news; a person the user knows makes the
    /// question local through `LocalAnchor.person` instead.
    ///
    /// Words after "about", "with", "on", … are only the topic: "What
    /// happened with the firmware freeze last Tuesday?" is the user's time
    /// when one of the user's records dated then holds the topic
    /// (`UserTimeReading.ifARecordHoldsTopic`), and news otherwise.
    private static func recordOrEventCue(_ tokens: [String], dateWords: Set<String>) -> UserTimeReading {
        // A record or source noun, or a record's state, is the user's: "the
        // invoice", "emails", "Anything due tomorrow?", "Which villa was
        // booked yesterday?".
        if tokens.contains(where: { word in
            LocalAnchor.questionRecordWords.contains(word) || FollowUpResolver.sourceWords.contains(word)
                || recordStateWords.contains(word)
        }) {
            return .userTime
        }
        // An event ("flight", "plans") or a verb is the user's only when the
        // user is in the question or nobody else is: "What happened to Tokyo
        // flight prices last week?" is news.
        guard tokens.contains(where: { verbCue($0) || eventNouns.contains($0) }) else { return .none }
        if tokens.contains(where: userWords.contains) { return .userTime }
        func namesSomething(_ word: String) -> Bool {
            word.count > 1 && !verbCue(word) && !eventNouns.contains(word) && !dateWords.contains(word)
                && !FollowUpResolver.functionWords.contains(word) && !FollowUpResolver.speakerWords.contains(word)
                && !FollowUpResolver.timeWords.contains(word) && !thirdPartyFillers.contains(word)
                && !lifeNouns.contains(word)
        }
        var inTopic = false
        var topical = false
        for word in tokens {
            if topicPrepositions.contains(word) {
                inTopic = true
            } else if verbCue(word) || ["to", "by", "from", "for"].contains(word) {
                // A new verb or "happened to …": who it concerns, not the topic.
                inTopic = false
            } else if namesSomething(word) {
                if !inTopic { return .none }
                topical = true
            }
        }
        return topical ? .ifARecordHoldsTopic : .userTime
    }

    /// Introduce what something was about, not who did it: "What happened
    /// with the firmware freeze …", "What was said about the venue …".
    private static let topicPrepositions: Set<String> = [
        "about", "with", "on", "regarding", "re", "around", "concerning", "over",
    ]

    /// A word that only asks for a record or event of the user's time:
    /// "discuss", "said", "meeting", "due".
    static func isDateCueWord(_ word: String) -> Bool {
        recordNounCue(word) || verbCue(word)
    }

    /// A noun of a record or event: "email", "meeting", "due", "plans".
    private static func recordNounCue(_ word: String) -> Bool {
        LocalAnchor.questionRecordWords.contains(word) || FollowUpResolver.sourceWords.contains(word)
            || recordStateWords.contains(word) || eventNouns.contains(word)
    }

    /// A verb of reporting or of something done: "said", "happened", "paid".
    private static func verbCue(_ word: String) -> Bool {
        (lookupVerbs.contains(word) && !recordStateWords.contains(word)) || LocalAnchor.isUserRecordVerb(word)
            || eventVerbs.contains(word)
    }

    /// The user in the question, Hinglish read as English.
    private static let userWords: Set<String> = ["i", "we", "me", "us", "my", "our", "mine", "ours", "myself", "ourselves"]

    /// Words that name nobody: "anything", "anyone", "something new".
    private static let thirdPartyFillers: Set<String> = [
        "anything", "anyone", "anybody", "something", "someone", "somebody", "everything", "everyone",
        "nothing", "new", "else", "up", "out", "over", "into", "any", "some", "all", "get", "got",
    ]

    /// Lookup words that say a record's state, not that someone reported
    /// or did something: "What's due tomorrow?", "Anything scheduled on
    /// Friday?".
    private static let recordStateWords: Set<String> = ["due", "scheduled", "booked", "saved", "noted"]

    private static let eventNouns: Set<String> = [
        "plans", "plan", "schedule", "agenda", "call", "calls", "meetings", "events", "appointments",
        "lunch", "dinner", "party", "trip", "flight", "busy", "free",
    ]

    private static let eventVerbs: Set<String> = [
        "happening", "happened", "discuss", "discussed", "talk", "talked", "spend", "spent", "sent", "got",
        "say", "says",
    ]

    private static let claimTags: Set<String> = ["true", "right", "really", "correct", "myth", "fact"]

    private static let recencyWords: Set<String> = [
        "latest", "newest", "last", "next", "recent", "upcoming", "most", "earliest", "oldest", "first",
    ]

    /// "When does the landlord want the deposit?", "Did the plumber send
    /// the quote?", "Is the rent due?": a question (not a request) that
    /// refers by "the/this/that" to a role or record of the user's own
    /// life. A modal ("When should the plumber be called?") asks for
    /// advice and does not count.
    static func refersToUserLife(_ tokens: [String]) -> Bool {
        guard let first = tokens.first, questionOpeners.contains(first),
              !tokens.contains(where: adviceModals.contains) else { return false }
        return definitelyNamesLifeNoun(tokens)
    }

    /// "Draft a reply to the landlord about the deposit", "Summarize the
    /// lease": a request to correspond about or sum up a definite role or
    /// record of the user's life. "Write a story about the plumber" is
    /// creative writing.
    var mentionsUserLife: Bool {
        guard let first = tokens.first, Self.correspondenceVerbs.contains(first) else { return false }
        return Self.definitelyNamesLifeNoun(tokens)
    }

    private static let correspondenceVerbs: Set<String> = ["draft", "compose", "reply", "summarize", "summarise"]

    /// Works on an existing record ("Summarize the Aurora launch", "Describe
    /// the Project Falcon plan", "Draft a reply about the Zephyr budget"),
    /// rather than creating something new or advising ("Write a Japan trip
    /// packing list", "Recommend a Japan trip itinerary").
    var worksOnARecord: Bool {
        guard let first = tokens.first else { return false }
        if Self.correspondenceVerbs.contains(first) || first == "describe" { return true }
        // "Write a summary of …", "Give me a recap of …": a summary.
        return tokens.prefix(4).contains(where: ["summary", "recap", "rundown", "overview"].contains)
            && ["write", "give", "make"].contains(first)
    }

    /// "Summarize what my landlord said", "Give me a recap of the emails
    /// Karan sent": the summary of something the user's records say, so a
    /// lookup in them. "Summarize the French Revolution" is not one.
    var summarizesOwnRecords: Bool {
        let summarizes = tokens.first.map(["summarize", "summarise"].contains) == true
            || tokens.prefix(4).contains(where: ["summary", "recap", "rundown"].contains)
        guard summarizes else { return false }
        return isPersonal || refersToUserTime || Self.definitelyNamesLifeNoun(tokens)
            || (!actorNames.isEmpty && tokens.contains(where: Self.lookupVerbs.contains))
    }

    /// The noun phrases after "the/this/that" of two content words or more,
    /// none of them typed with a capital: "version bump" in "When is the
    /// version bump going out?".
    var definiteLowercasePhrases: [[String]] {
        let capitalised = Set(properNouns.map(\.word))
        // "What is the version bump?" defines the phrase; "What's the plan
        // for the version bump?" asks about it.
        let openerLength = EvidenceAcceptancePolicy.publicKnowledgeOpener(in: tokens.joined(separator: " "))
            .map { $0.split(separator: " ").count }
        return tokens.indices.compactMap { index -> [String]? in
            guard ["the", "this", "that"].contains(tokens[index]), index != openerLength else { return nil }
            let phrase = Array(tokens[(index + 1)...].prefix {
                $0.count > 1 && !FollowUpResolver.functionWords.contains($0) && !FollowUpResolver.speakerWords.contains($0)
                    && !LocalAnchor.isParticiple($0)
            }.prefix(4))
            guard phrase.count >= 2, phrase.prefix(2).contains(where: { $0.count >= 4 }),
                  phrase.allSatisfy({ !capitalised.contains($0) }) else { return nil }
            return phrase
        }
    }

    /// The life nouns a definite reference names: "deposit" in "How much is
    /// the deposit?".
    var lifeReferences: Set<String> {
        Set(tokens.indices.flatMap { index -> [String] in
            guard ["the", "this", "that"].contains(tokens[index]) else { return [] }
            return tokens[(index + 1)...].prefix { !FollowUpResolver.functionWords.contains($0) }.prefix(3)
                .filter(Self.lifeNouns.contains)
        })
    }

    /// A general-knowledge opener whose subject is a definite role or record
    /// of the user's life, as the head of its phrase: "What is the rent?",
    /// "Who is the landlord's contact?", "Explain the lease". "What is the
    /// deposit insurance scheme?" asks about a scheme.
    var namesUserLifeAsSubject: Bool {
        guard let opener = EvidenceAcceptancePolicy.publicKnowledgeOpener(in: tokens.joined(separator: " ")) else {
            return false
        }
        let body = Array(tokens.dropFirst(opener.split(separator: " ").count))
        guard body.first.map(["the", "this", "that"].contains) == true else { return false }
        let phrase = Array(body.dropFirst().prefix { !FollowUpResolver.functionWords.contains($0) && $0 != "s" })
        guard let head = phrase.last, Self.lifeNouns.contains(head) else { return false }
        // What follows the phrase: nothing, a possessive ("the landlord's
        // contact"), or a place or time ("the deposit for the flat", "the
        // rent this month"). "the rent to income ratio" asks about a ratio.
        let rest = Array(body.dropFirst(1 + phrase.count))
        guard let next = rest.first else { return true }
        if next == "s" || ["this", "next", "last"].contains(next) { return true }
        // "the deposit for the flat", "the rent in March": what the role or
        // record belongs to is the user's own or a time. "the deadline for
        // filing taxes", "the deadline for Tesla tax credits" ask about a
        // public thing's.
        guard ["for", "on", "at", "in", "with"].contains(next), let owner = rest.dropFirst().first else { return false }
        return ["the", "this", "that", "my", "our", "your", "next", "last"].contains(owner)
            || FollowUpResolver.timeWords.contains(owner)
            || DatePhraseResolver().bestMatch(in: rest.dropFirst().joined(separator: " ")) != nil
    }

    private static func definitelyNamesLifeNoun(_ tokens: [String]) -> Bool {
        tokens.indices.contains { index in
            guard ["the", "this", "that"].contains(tokens[index]) else { return false }
            let phrase = tokens[(index + 1)...].prefix { !FollowUpResolver.functionWords.contains($0) }.prefix(3)
            return phrase.contains(where: lifeNouns.contains)
        }
    }

    private static let adviceModals: Set<String> = ["should", "could", "would", "might", "can", "must", "shall"]

    /// Roles and records of a person's own life: "the landlord", "the
    /// deposit". Not general topics ("the vaccine", "the exam") and not
    /// generic work words ("the team").
    static let lifeNouns: Set<String> = [
        // People the user deals with.
        "landlord", "landlady", "plumber", "electrician", "mechanic", "dentist", "physio", "therapist",
        "vet", "lawyer", "accountant", "broker", "contractor", "builder", "cleaner", "maid", "nanny",
        "babysitter", "tutor", "coach", "trainer", "boss", "recruiter", "interviewer", "roommate",
        "flatmate", "neighbour", "neighbor", "tenant", "caterer", "photographer", "florist", "decorator",
        "doctor", "agent", "courier", "driver", "host", "guests",
        // Their records and events.
        "rent", "deposit", "bill", "invoice", "payment", "refund", "order", "delivery", "package", "parcel",
        "booking", "reservation", "ticket", "tickets", "flight", "hotel", "appointment", "meeting",
        "interview", "party", "dinner", "lunch", "wedding", "trip", "visit", "lease", "contract",
        "subscription", "renewal", "warranty", "repair", "repairs", "quote", "estimate", "insurance",
        "loan", "emi", "salary", "bonus", "offer", "standup", "offsite", "venue", "checkup",
        "prescription", "receipt", "itinerary", "deck", "presentation", "demo", "deadline", "handover",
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
            // "Is Riya meeting us?", "Was Karan calling?": a progressive verb.
            let actsInProgress = previous.map(["is", "was", "are", "were"].contains) == true
                && next.map { $0.count > 5 && $0.hasSuffix("ing") } == true
            // Hinglish: "Riya ne bheja" (Riya sent), "Riya ka number" (Riya's).
            let hinglishActor = next == "ne"
            // "Japan ke baare mein" is "about Japan", not "Japan's".
            let afterNext = index + 2 < words.count ? words[index + 2].raw.lowercased() : nil
            let hinglishPossessive = next.map(["ka", "ki", "ke"].contains) == true
                && !["baare", "bare"].contains(afterNext ?? "")
            nouns.append(ProperNoun(
                word: word,
                isDefiniteOrPossessive: isPossessive || previous == "the" || hinglishPossessive,
                isSentenceInitial: item.isInitial,
                isActor: isPossessive || actsBefore || actsAfter || actsInProgress || hinglishActor || hinglishPossessive,
                isPossessive: isPossessive || hinglishPossessive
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

    /// The question's words that are known people (`person`): only the
    /// chunks naming one of them ground a question about them.
    let personNames: [String]
    /// The question's words that are a record's own name in a title the
    /// question refers to ("zephyr" for "When is Zephyr due?" over "Zephyr
    /// budget"): one is enough keyword overlap at any length.
    let recordNames: Set<String>
    /// The question holds a record's whole title ("Summarize the Aurora
    /// launch" → "Aurora launch"), whatever its other words.
    let namesWholeRecordTitle: Bool

    /// The question asks for an attribute of a record it names by a title
    /// word ("Gym locker code?", "What's the gym locker code?" over "Gym",
    /// "Zephyr budget account number?"): the attribute follows a word of a
    /// record's title within two words.
    let asksAttributeOfRecord: Bool

    /// May turn a general-knowledge form into a local question.
    var overridesPublicForm: Bool { personActor || definiteProperNoun || asksAttributeOfRecord }

    /// Inside a general-knowledge opener that asks for no advice and writes
    /// nothing, the thing asked about is a person the user knows (a
    /// contact, a conversation's participant, a contact who sent a mail):
    /// "Tell me about the plan with Riya", "What is the update from Arjun?",
    /// but not "Who is Arjun in the Mahabharata?".
    let namesKnownPersonInPublicForm: Bool

    /// Inside such an opener, a record by its own name with what is asked
    /// of it, which the record holds: "What's the status of Zephyr?" over a
    /// "Zephyr budget" note that holds a date, "What are the Garden plan
    /// dates?". This opens only the strict meaning tier: a record's own
    /// name may be a public one ("What is the time in Japan?" over "Japan
    /// trip", "What is the status of Falcon 9?" over "Project Falcon").
    /// A bare name or title stays a definition ("What is Zephyr?"), and so
    /// does a name asked of as a place ("… in Japan"), as an instance ("a
    /// Japan trip"), or with a number or code beside it ("Falcon 9").
    let namesOwnRecordInPublicForm: Bool

    /// "When is the version bump going out?": a question refers by "the"
    /// to a thing of two words or more, typed in lowercase, that a
    /// conversation with people holds word for word (a Messages chat, or a
    /// mail from a known contact). The user's own conversation is what
    /// "the" points at.
    let namesConversationTopic: Bool

    /// Makes a question that is not in a general-knowledge form local.
    var namesLocalItem: Bool { person || overridesPublicForm || namesLocalItemByWording || namesConversationTopic }

    /// - Parameter context: Every candidate of the search, when `evidence`
    ///   is only some of them: what tells a public name from a record's
    ///   own (`namesOwnRecordInPublicForm`). `evidence` by default.
    init(form: QuestionForm, evidence: [RetrievalEvidence], context: [RetrievalEvidence]? = nil) {
        let questionWords = Set(form.tokens)
        let contactNames = Set(evidence.filter { $0.sourceType == SourceConnectorKind.contacts.rawValue }
            .flatMap { SourceVocabulary.normalize($0.sourceTitle).tokens })
        let people = evidence.map { Self.personWords(of: $0, contactNames: contactNames) }
        let titles = evidence.map { Set(SourceVocabulary.normalize($0.sourceTitle).tokens) }

        let named = form.properNouns.filter { !$0.isSentenceInitial || $0.isDefiniteOrPossessive }
        // "Karan sent anything?": a sentence-initial name that acts counts as
        // a person when the user's contacts or messages know it.
        let knownPeople = form.properNouns.filter { !$0.isSentenceInitial || $0.isDefiniteOrPossessive || $0.isActor }
            .filter { noun in people.contains { $0.contains(noun.word) } }
        person = !knownPeople.isEmpty
        personActor = knownPeople.contains(where: \.isActor)
        personNames = Array(Set(knownPeople.map(\.word))).sorted()

        let phrases = form.isQuestionShaped && !form.asksForAdvice ? form.definiteLowercasePhrases : []
        namesConversationTopic = !phrases.isEmpty && zip(evidence, people).contains { item, words in
            let isConversation = item.sourceType == SourceConnectorKind.messages.rawValue
                || (item.sourceType == SourceConnectorKind.appleMail.rawValue && !words.isEmpty)
            guard isConversation else { return false }
            // "Is the grace period 21 days?" over a chat with Grace Lee,
            // "Did gold price rise after the rate cut?" over one with Alex
            // Price: a question that uses a name of the conversation's
            // person as a common word does not point at that conversation,
            // whatever phrase the two share.
            guard Self.personWordsUsedAsCommonWords(of: item, form: form).isEmpty else { return false }
            let text = " " + SourceVocabulary.normalize(item.excerpt).text + " "
            // The phrase or its first words: "the version bump going out".
            return phrases.contains { phrase in
                (2...phrase.count).contains { text.contains(" " + phrase.prefix($0).joined(separator: " ") + " ") }
            }
        }

        if let name = form.whoIsName, !name.isEmpty {
            contactAnswer = zip(evidence, people).first { item, words in
                Set(name).isSubset(of: words) && Self.personKinds.contains(item.sourceType)
            }?.0.sourceTitle
        } else {
            contactAnswer = nil
        }

        // A note named after a topic ("Kubernetes pods", "Rust ownership")
        // is referred to as a record only when the question asks for
        // something a record holds: "the Kubernetes cluster notes", "Where
        // does the book club meet?", not "Give me the Kubernetes pods
        // lifecycle" or "How big can the Kubernetes cluster get?".
        func refersToRecord(_ item: RetrievalEvidence, title: Set<String>) -> Bool {
            if Self.isRecordTitle(item, title: title) { return true }
            let use = Self.titleUse(of: title, in: form.tokens)
            // "the Rust ownership model", "the Kubernetes pods API": the
            // title only describes another thing, which is what is asked.
            if use?.modifiesAnotherNoun == true { return false }
            if questionWords.subtracting(title).allSatisfy(Self.isRecordFrameWord)
                || !questionWords.isDisjoint(with: Self.questionRecordWords) {
                return true
            }
            // "Where does the book club meet?", "When is the plumber coming to
            // fix the kitchen sink?": something happened or will happen. The
            // verb is one of the user's own dealings, or the chunk tells of it.
            // When the question holds only part of the title, only the
            // user's own dealings count ("Kubernetes 1.31 released" in a
            // newsletter tells nothing about "the Kubernetes cluster
            // autoscaler").
            guard Self.asksAboutAnEvent(form.tokens) else { return false }
            if let verb = use?.eventVerb {
                return Self.isUserRecordVerb(verb) || Self.chunk(item, tellsOf: verb, besides: title)
            }
            return form.tokens.contains { !title.contains($0) && Self.isUserRecordVerb($0) }
        }

        // "the Aurora launch": the name is in a title, and that chunk matched
        // every term or its title is more than the name ("Aurora launch",
        // not "Kubernetes notes").
        // A possessive names a record only as a person's ("Riya's"):
        // "Japan's capital city population?", "Rust's ownership rules?" ask
        // about the country and the language.
        definiteProperNoun = form.properNouns.contains { noun in
            let isPerson = people.contains { $0.contains(noun.word) }
            guard noun.isDefiniteOrPossessive, !noun.isPossessive || isPerson else { return false }
            return zip(evidence, titles).contains { item, title in
                title.contains(noun.word) && (item.signals.matchedAllTerms
                    || title.subtracting(Self.genericTitleWords).filter { $0.count > 1 }.count >= 2)
                    && (noun.isActor || refersToRecord(item, title: title))
            }
        }

        let definite = Set(form.definiteWords).subtracting(Self.genericTitleWords)
        let namedInText = Set(named.map(\.word))
        // "the flight to Tokyo" refers to a record; "Make me a Kubernetes
        // study plan" and "What year was Kubernetes released?" do not.
        let refersToARecord = form.tokens.contains(where: Self.definiteDeterminers.contains)
        var namesItem = false
        var names = Set<String>()
        var wholeRecordTitle = false
        var attributeOfRecord = false
        for (item, title) in zip(evidence, titles) {
            let titleWords = title.subtracting(Self.genericTitleWords).filter { $0.count > 1 }
            // A record titled by a person's name ("Ben Rice", a chat or a
            // contact) is named only as that person: "Does rice need
            // soaking?" is about rice (`namesPersonOf`).
            if !titleWords.isEmpty, titleWords.isSubset(of: Self.peopleOf(item)),
               !Self.namesPersonOf(item, form: form) {
                continue
            }
            let isRecord = Self.isRecordTitle(item, title: title)
            // The record's own name, not its kind: "Zephyr" of "Zephyr budget".
            let ownName = titleWords.subtracting(Self.titleRecordWords)
            // A mail subject is written by its sender, newsletters included:
            // a name in it says nothing about the user.
            let namesByTitle = item.sourceType != SourceConnectorKind.appleMail.rawValue
            if isRecord, namesByTitle {
                // In a question already about the user, the record's own
                // name identifies it at any length ("When is Zephyr due?").
                // Not a public thing of the same name ("Tesla tax credits").
                names.formUnion(ownName.intersection(questionWords).filter { name in
                    name.count >= 3 && Self.usesOwnNameAsRecord(name, in: form.tokens, item: item)
                })
                if !titleWords.isEmpty, titleWords.isSubset(of: questionWords),
                   titleWords.count >= 2 || Self.recordTitleKinds.contains(item.sourceType) || ownName.isEmpty {
                    wholeRecordTitle = true
                }
                if Self.asksAttribute(after: titleWords, in: form.tokens) { attributeOfRecord = true }
            }
            // "Aurora launch status", "Zephyr budget when", "Riya's car
            // plate", "the Goa villa wifi": words around a record's title
            // that ask for something it holds, attributes included.
            func isFrame(_ word: String) -> Bool {
                Self.isRecordFrameWord(word) || (isRecord && QuestionForm.attributeNouns.contains(word))
            }
            // "the flight to Tokyo" → "Tokyo trip": a bare name counts only
            // in a title that is more than the name ("Tokyo trip", not
            // "Kubernetes notes", a note about a topic), and only when the
            // question refers to a record ("the flight").
            // A whole title counts when the rest asks for a record's
            // attribute ("Aurora launch status", not "Is Rust ownership
            // hard?" over a note titled "Rust ownership"). A topic's title
            // needs one such word: alone or with only function words it is
            // the topic ("Sourdough bread?", "Rust ownership, what is it
            // exactly?").
            let frame = questionWords.subtracting(titleWords)
            let wholeTitle = titleWords.count >= 2 && titleWords.isSubset(of: questionWords)
                && frame.allSatisfy(isFrame)
                && (isRecord || frame.contains(where: Self.asksForRecordContent))
            // "the dentist" → "Dentist appointment"; a name after "the"
            // ("the Kubernetes cluster") never names a topic note such as
            // "Kubernetes notes".
            // A record's kind alone ("the project" of "Project Falcon", "the
            // trip" of "Japan trip") names no record: its own name must be
            // there too, when it has one.
            let definiteMatch = isRecord && !ownName.isEmpty && definite.isDisjoint(with: ownName)
                ? [] : definite.intersection(titleWords)
            // "the plumber" → "Plumber" keeps the one-word rule; a title cut
            // down to one word ("Kubernetes notes", a note about a topic)
            // also needs a reference to a record, typed in any case.
            let oneWordRule = definiteMatch.isDisjoint(with: namedInText)
                && (title.filter { $0.count > 1 }.count == titleWords.count || refersToRecord(item, title: title))
            let namesByDefinite = !definiteMatch.isEmpty
                && (titleWords.count >= 2 ? refersToRecord(item, title: title) : oneWordRule)
            let namesByName = namesByTitle && refersToARecord && titleWords.count >= 2
                && !namedInText.isDisjoint(with: titleWords) && refersToRecord(item, title: title)
            // "Lasagna baking time?" → "Lasagna recipe", "Tokyo flight when?"
            // → "Tokyo trip": part of a record's title, and every other word
            // asks for something the record holds or is in the chunk itself.
            // A question holding the whole title is judged by `wholeTitle`.
            // The shared title word is the record's own name ("Lasagna",
            // "Tokyo"), not its kind ("Plan me a trip to Tokyo" shares only
            // "trip" with "Japan trip").
            // "Falcon status?", "Zephyr deadline?": with only frame words
            // besides the name, a record attribute is enough ("Lasagna
            // history?" names a source word, not an attribute).
            let rest = questionWords.subtracting(title)
            let partialRecordTitle = namesByTitle && isRecord
                && !ownName.isDisjoint(with: questionWords)
                && !title.filter({ $0.count > 1 }).isSubset(of: questionWords)
                && (Self.restIsHeldBy(item, rest: rest, title: title, isFrame: isFrame)
                    || (rest.allSatisfy(isFrame) && rest.contains(where: Self.recordAttributeWords.contains)))
            if namesByDefinite || namesByName || wholeTitle || partialRecordTitle { namesItem = true }
        }
        namesLocalItemByWording = namesItem || attributeOfRecord
        recordNames = names
        namesWholeRecordTitle = wholeRecordTitle
        asksAttributeOfRecord = attributeOfRecord

        // The words after a general-knowledge opener.
        let opener = EvidenceAcceptancePolicy.publicKnowledgeOpener(in: form.tokens.joined(separator: " "))
        let body = opener.map { Array(form.tokens.dropFirst($0.split(separator: " ").count)) } ?? []
        if opener != nil, !form.isGenerativeRequest, !form.asksForAdvice {
            let bodyWords = Set(body).filter { $0.count > 1 && !FollowUpResolver.functionWords.contains($0) }
            // People only by a contact card, a participant or a known
            // sender: a group chat's own name may be a topic ("Rust meetup").
            let strictPeople = evidence.map { Self.strictPersonWords(of: $0, contactNames: contactNames) }
            namesKnownPersonInPublicForm = zip(evidence, strictPeople).contains { item, people in
                let named = form.properNouns.map(\.word).filter { bodyWords.contains($0) && people.contains($0) }
                guard !named.isEmpty else { return false }
                // "Tell me about Riya", "What is the update from Arjun?", but
                // not "Who is Arjun in the Mahabharata?".
                let held = Set(SourceVocabulary.normalize(item.excerpt).tokens)
                return bodyWords.subtracting(named).subtracting(people).allSatisfy { word in
                    Self.isRecordFrame(word) || Self.isRecordFrame(Self.singular(word)) || Self.isParticiple(word)
                        || held.contains(word)
                }
            }
            namesOwnRecordInPublicForm = zip(evidence, titles).contains { item, title in
                Self.asksOwnRecord(item, title: title, body: body, form: form, context: context ?? evidence)
            }
        } else {
            namesKnownPersonInPublicForm = false
            namesOwnRecordInPublicForm = false
        }
    }

    /// `namesOwnRecordInPublicForm` for one record: the body of a
    /// general-knowledge opener names `item`, a record that is not a mail,
    /// by its own name, and asks only for what the record holds.
    private static func asksOwnRecord(
        _ item: RetrievalEvidence,
        title: Set<String>,
        body: [String],
        form: QuestionForm,
        context: [RetrievalEvidence]
    ) -> Bool {
        guard item.sourceType != SourceConnectorKind.appleMail.rawValue, isRecordTitle(item, title: title) else {
            return false
        }
        let titleWords = title.subtracting(genericTitleWords).filter { $0.count > 1 }
        let ownName = titleWords.subtracting(titleRecordWords).filter { $0.count >= 3 }
        let named = ownName.filter { body.contains($0) }
        // "the time in Japan" (a place), "a Japan trip" (any one), "Falcon
        // 9" (a number beside it): a public thing of the same name.
        guard !named.isEmpty, named.allSatisfy({ usesOwnNameAsRecord($0, in: body, item: item) }) else { return false }
        // "the budget of Zephyr airlines": the name's noun phrase names
        // another thing, which the record is not.
        guard named.allSatisfy({ nounPhraseStaysInFrame(of: $0, in: body, title: title) }) else { return false }
        let asked = body.filter { !title.contains($0) && !FollowUpResolver.functionWords.contains($0) }
        guard !asked.isEmpty, !asked.contains(where: { $0.count <= 2 || $0.contains(where: \.isNumber) }) else {
            return false
        }
        let wholeTitle = titleWords.isSubset(of: Set(body))
        // "What's the cost of Japan?" over a "Japan trip" note that holds a
        // budget: a one-word own name may be the public thing of that name.
        // It names the record only after "the", "our", … inside the noun
        // phrase ("the Falcon budget"), with the rest of the title ("the
        // Japan trip cost", "the Paris todo dates"), or when nothing says it
        // is public.
        let holdsRestOfTitle = title.filter { $0.count > 1 && !FollowUpResolver.functionWords.contains($0) }
            .isSubset(of: Set(body))
        if named.count == 1, let name = named.first, !holdsRestOfTitle,
           !followsDefiniteDeterminer(name, in: body), isPublicName(name, form: form, context: context) {
            return false
        }
        // Each word asks for something a record holds, and this one holds
        // it: a date for "when" or "deadline", an amount for "cost", a state
        // or date for "status". "details" or "summary" ask for anything, so
        // only of a record named by its whole title.
        let held = RecordContent(item)
        return asked.allSatisfy { word in
            let singular = singular(word)
            guard isRecordFrame(word) || isRecordFrame(singular) || questionRecordWords.contains(word) else { return false }
            return held.holds(frame: word) || held.holds(frame: singular) || (wholeTitle && openFrameWords.contains(singular))
        }
    }

    /// Every use of `name` follows "the", "our", "my", … ("the Falcon
    /// budget", "our Japan budget").
    static func followsDefiniteDeterminer(_ name: String, in tokens: [String]) -> Bool {
        let uses = tokens.indices.filter { tokens[$0] == name }
        return !uses.isEmpty && uses.allSatisfy { index in
            index > 0 && (definiteDeterminers.contains(tokens[index - 1])
                || ["my", "our", "his", "her", "their"].contains(tokens[index - 1]))
        }
    }

    /// Whether something says `name`, a record's one-word own name, is
    /// also a public name: the on-device name tagger reads it, in the
    /// question, as a place or an organisation; a note named after a
    /// topic, a newsletter or a service's mail among the candidates holds
    /// it; or a candidate uses it as a place ("in Japan", "flight to
    /// Japan").
    static func isPublicName(_ name: String, form: QuestionForm, context: [RetrievalEvidence]) -> Bool {
        if taggedAsPlaceOrOrganization(name, form: form) { return true }
        let placeUse = placePrepositions.union(["to"])
        return context.contains { item in
            let text = SourceVocabulary.normalize(item.sourceTitle + " " + item.excerpt).tokens
            if isTopicSource(item), text.contains(name) { return true }
            return text.indices.contains { index in
                text[index] == name && index > 0 && placeUse.contains(text[index - 1])
            }
        }
    }

    /// The question's words with its capitalised words typed back, read by
    /// `NLTagger`'s name types.
    private static func taggedAsPlaceOrOrganization(_ name: String, form: QuestionForm) -> Bool {
        let capitalised = Set(form.properNouns.map(\.word))
        let words = form.tokens.map { word in
            capitalised.contains(word) || word == name ? word.prefix(1).uppercased() + word.dropFirst() : word
        }
        let text = words.joined(separator: " ")
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        var found = false
        tagger.enumerateTags(
            in: text.startIndex..<text.endIndex,
            unit: .word,
            scheme: .nameType,
            options: [.omitWhitespace, .omitPunctuation, .joinNames]
        ) { tag, range in
            if let tag, tag == .placeName || tag == .organizationName,
               SourceVocabulary.normalize(String(text[range])).tokens.contains(name) {
                found = true
                return false
            }
            return true
        }
        return found
    }

    /// A note or file named after a topic, a newsletter or a service's
    /// mail (`EvidenceAcceptancePolicy.isTopicSource`).
    static func isTopicSource(_ item: RetrievalEvidence) -> Bool {
        if item.sourceType == SourceConnectorKind.appleMail.rawValue { return !isFromAPerson(item) }
        if personTitledKinds.contains(item.sourceType) { return false }
        return !isRecordTitle(item, title: Set(SourceVocabulary.normalize(item.sourceTitle).tokens))
    }

    /// Before a name that is asked about as a place. Not "to", which also
    /// opens an infinitive ("How to reset the router?").
    private static let placePrepositions: Set<String> = ["in", "at", "from", "near", "around", "into", "across"]

    /// Whether every use of `name`, a word of `item`'s title that is its own
    /// name ("paris" of "Paris todo"), refers to that record and not to a
    /// public thing of the same name: not as a place ("the time in Paris"),
    /// not as any instance ("the price of a Tesla"), not with a number or
    /// code beside it ("Falcon 9"), and not describing another noun the
    /// record never mentions ("Tesla tax credits", "the japan rail pass").
    /// The words after the name may be the rest of its title, what a record
    /// holds ("Zephyr deadline"), or a word of the record ("the projector
    /// need …"). A reporting verb ("What does the Zephyr budget say …?")
    /// asks what the record holds too, when the question asks the record
    /// itself and only for what it holds (`reportsOnRecord`).
    static func usesOwnNameAsRecord(_ name: String, in tokens: [String], item: RetrievalEvidence) -> Bool {
        let title = Set(SourceVocabulary.normalize(item.sourceTitle).tokens)
        let chunk = SourceVocabulary.normalize(item.excerpt).tokens
        let held = Set(chunk).union(chunk.map(singular))
        let uses = tokens.indices.filter { tokens[$0] == name }
        guard !uses.isEmpty else { return false }
        return uses.allSatisfy { index in
            if index > 0, placePrepositions.contains(tokens[index - 1]) || ["a", "an"].contains(tokens[index - 1]) {
                return false
            }
            guard let nextIndex = tokens[(index + 1)...].firstIndex(where: { !title.contains($0) }) else { return true }
            let next = tokens[nextIndex]
            if next.contains(where: \.isNumber) || (next.count <= 2 && !FollowUpResolver.functionWords.contains(next)) {
                return false
            }
            if reportsOnRecord(verbAt: nextIndex, nameAt: index, in: tokens, title: title, item: item) { return true }
            return FollowUpResolver.functionWords.contains(next) || FollowUpResolver.speakerWords.contains(next)
                || isRecordFrame(next) || isRecordFrame(singular(next)) || questionRecordWords.contains(next)
                || isParticiple(next) || held.contains(next) || held.contains(singular(next))
        }
    }

    /// Verbs that ask what a record holds when its name is their subject:
    /// "What does the Zephyr budget say about travel?", "Which owner does
    /// my Zephyr budget mention?". Their past participles ("stated",
    /// "mentioned", "showed") already read as a record's (`isParticiple`).
    /// "shows" and "states" are left out: after a name they are nouns
    /// ("the Golden Globes shows", "the Baltic states").
    private static let reportingVerbs: Set<String> = [
        "say", "says", "said", "state", "mention", "mentions", "show", "shown",
    ]

    /// Reporting verbs that are also nouns ("the Golden Globes show", "the
    /// state"): a verb only after "do", "does" or "did" and with no verb
    /// after them ("What does the Zephyr budget show for travel?", not
    /// "When does the Golden Globes show start?").
    private static let nounReportingVerbs: Set<String> = ["show", "state"]

    /// Whether the reporting verb at `verbIndex`, the first word after the
    /// use of a title word at `index`, asks what `item` holds (`usesOwnNameAsRecord`):
    ///
    /// - the question refers to the record itself: the run of title words
    ///   around the name holds two or more of the title's content words
    ///   ("the Zephyr budget"), or a possessive opens it ("my Zephyr"). One
    ///   word after "the" may name a public thing that shares it ("the
    ///   Bible" for "Bible study", "the Constitution" for an event
    ///   "Constitution");
    /// - every other content word of the question is a frame word or a word
    ///   of the record's chunk ("say about the owner" over the Zephyr
    ///   budget), not a subject the record never holds ("What does the
    ///   Paris agreement say about emissions?" over a talk event "Paris
    ///   agreement talk");
    /// - and, without a possessive, the run holds the whole title or one of
    ///   those words is the chunk's: "What did the Paris agreement say?"
    ///   asks the public thing, not the talk.
    private static func reportsOnRecord(
        verbAt verbIndex: Int,
        nameAt index: Int,
        in tokens: [String],
        title: Set<String>,
        item: RetrievalEvidence
    ) -> Bool {
        let verb = tokens[verbIndex]
        guard reportingVerbs.contains(verb) else { return false }
        var start = index
        while start > 0, title.contains(tokens[start - 1]) { start -= 1 }
        var end = index + 1
        while end < tokens.count, title.contains(tokens[end]) { end += 1 }
        if nounReportingVerbs.contains(verb) {
            let doSupport = tokens[..<start].contains { ["do", "does", "did"].contains($0) }
            let after = verbIndex + 1 < tokens.count ? tokens[verbIndex + 1] : nil
            guard doSupport, after.map({ FollowUpResolver.functionWords.contains($0) }) ?? true else { return false }
        }
        let run = Set(tokens[start..<end])
        let possessives: Set<String> = ["my", "our", "your"]
        let possessive = (start > 0 && possessives.contains(tokens[start - 1])) || !run.isDisjoint(with: possessives)
        let content = title.filter { $0.count > 1 && !genericTitleWords.contains($0) }
        guard possessive || content.intersection(run).count >= 2 else { return false }

        let chunk = SourceVocabulary.normalize(item.excerpt).tokens.filter { !title.contains($0) }
        let chunkWords = Set(chunk).union(chunk.map(singular))
        let chunkStems = Set(chunk.map(verbStem))
        var holdsAsked = false
        for word in Set(tokens) where !title.contains(word) && !reportingVerbs.contains(word) && word.count > 1
            && !FollowUpResolver.functionWords.contains(word) && !FollowUpResolver.speakerWords.contains(word) {
            if word.count > 2, chunkWords.contains(word) || chunkWords.contains(singular(word))
                || chunkStems.contains(verbStem(word)) {
                holdsAsked = true
            } else if !(isRecordFrame(word) || isRecordFrame(singular(word)) || questionRecordWords.contains(word)) {
                return false
            }
        }
        return possessive || holdsAsked || content.isSubset(of: run)
    }

    /// Frame words any record holds: what it says.
    private static let openFrameWords: Set<String> = [
        "detail", "details", "summary", "note", "notes", "info", "information", "content", "contents",
    ]

    /// What a record's chunk holds, as the frame words a question asks for.
    struct RecordContent {
        let words: Set<String>
        let hasDate: Bool
        let hasAmount: Bool
        let hasState: Bool

        init(_ item: RetrievalEvidence) {
            let text = item.excerpt
            let tokens = SourceVocabulary.normalize(text).tokens
            words = Set(tokens)
            let resolver = DatePhraseResolver()
            hasDate = !resolver.allMatches(in: tokens.joined(separator: " "), preferring: .upcoming).isEmpty
                || text.range(of: #"\b\d{1,2}[:.]\d{2}\b|\b\d{1,2}\s?(am|pm)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
            hasAmount = text.range(of: #"[$€£₹¥]|\b\d+(\.\d+)?\s?[kKmM]\b"#, options: .regularExpression) != nil
                || !words.isDisjoint(with: Self.amountWords)
            hasState = hasDate || tokens.contains { word in
                Self.stateWords.contains(word) || (word.count > 4 && word.hasSuffix("ed"))
            }
        }

        /// Whether the chunk holds what `frame` asks for.
        func holds(frame: String) -> Bool {
            if Self.timeFrames.contains(frame) { return hasDate }
            if Self.amountFrames.contains(frame) { return hasAmount }
            if Self.stateFrames.contains(frame) { return hasState }
            return words.contains(frame)
        }

        private static let timeFrames: Set<String> = [
            "time", "date", "when", "deadline", "due", "schedule", "timeline", "agenda", "day",
        ]
        private static let amountFrames: Set<String> = [
            "cost", "price", "budget", "amount", "total", "balance", "fee", "rent",
        ]
        private static let stateFrames: Set<String> = ["status", "update", "progress", "latest", "decision", "result"]
        private static let amountWords: Set<String> = [
            "budget", "cost", "costs", "price", "paid", "fee", "fees", "total", "amount", "balance", "rs", "inr",
            "usd", "eur", "gbp", "dollars", "rupees", "euros", "pounds", "lakh", "lakhs",
        ]
        private static let stateWords: Set<String> = [
            "due", "done", "booked", "pending", "blocked", "confirmed", "cancelled", "canceled", "freeze",
            "kickoff", "shipped", "approved", "signed", "delayed", "scheduled", "moved", "postponed",
        ]
    }

    /// Whether the question names one of `item`'s people (`peopleOf`) as a
    /// person, not only a word that is also a name ("a grace period" over
    /// a chat with Grace Lee, "gold price" over Alex Price, "rose water"
    /// over a mail from Rose Martin):
    ///
    /// - typed with a capital mid-sentence ("Did I tell Grace …");
    /// - a full first and last name of one person ("grace lee");
    /// - in a person's place: after "from", "with" or "per" and ending the
    ///   phrase ("the plan with grace", "per lina"), before "said",
    ///   "sent", "asked" and their kin ("grace said", "lina mentioned"),
    ///   or with a possessive ("grace's").
    static func namesPersonOf(_ item: RetrievalEvidence, form: QuestionForm) -> Bool {
        let people = peopleOf(item)
        guard !people.isEmpty else { return false }
        if form.properNouns.contains(where: { !$0.isSentenceInitial && people.contains($0.word) }) { return true }
        let names = personNameSequences(of: item)
        let tokens = form.tokens
        for index in tokens.indices where people.contains(tokens[index]) {
            let next = index + 1 < tokens.count ? tokens[index + 1] : nil
            if let next, names.contains(where: { name in
                zip(name, name.dropFirst()).contains { $0 == tokens[index] && $1 == next }
            }) {
                return true
            }
            if let next, next == "s" || personPositionVerbs.contains(next) { return true }
            if index > 0, ["from", "with", "per"].contains(tokens[index - 1]),
               next.map({ FollowUpResolver.functionWords.contains($0) || people.contains($0) }) ?? true {
                return true
            }
        }
        return false
    }

    /// The question's content words that are a name of one of `item`'s
    /// people (`peopleOf`), when the question does not use any of them as
    /// that person (`namesPersonOf`): "grace" in "Is the grace
    /// period 21 days?" over a chat with Grace Lee, "price" in "Did gold
    /// price rise?" over a chat with Alex Price. Empty when the question
    /// names the person ("What did Grace say about the grace period?").
    static func personWordsUsedAsCommonWords(of item: RetrievalEvidence, form: QuestionForm) -> Set<String> {
        let people = peopleOf(item)
        guard !people.isEmpty else { return [] }
        let used = Set(form.tokens.filter { people.contains($0) && !FollowUpResolver.functionWords.contains($0) })
        guard !used.isEmpty, !namesPersonOf(item, form: form) else { return [] }
        return used
    }

    /// What follows a person who did something the user asks about ("grace
    /// said", "did priya write").
    private static let personPositionVerbs: Set<String> = [
        "said", "say", "says", "sent", "send", "sends", "asked", "ask", "asks", "told", "tell", "wrote", "write",
        "mentioned", "mention", "replied", "reply", "texted", "emailed", "booked", "shared",
    ]

    /// Each person of `item` (`peopleOf`) as the words of their name, in
    /// order.
    private static func personNameSequences(of item: RetrievalEvidence) -> [[String]] {
        let keys: [String]
        switch item.sourceType {
        case SourceConnectorKind.contacts.rawValue:
            return [SourceVocabulary.normalize(item.sourceTitle).tokens]
        case SourceConnectorKind.messages.rawValue: keys = ["participants", "senderOrHandle"]
        case SourceConnectorKind.appleMail.rawValue: keys = mailPersonKeys
        case SourceConnectorKind.calendar.rawValue: keys = ["attendees", "organizer"]
        default: return []
        }
        return keys.compactMap { item.metadata[$0] }.flatMap { $0.split(separator: ",") }.map { person in
            SourceVocabulary.normalize(person.split(separator: "<").first.map(String.init) ?? "").tokens
        }
    }

    /// Words of the people of one record: a conversation's participants and
    /// sender, a person's mail sender, a contact's name, an event's
    /// attendees. Never a group chat's own name or a service's.
    static func peopleOf(_ item: RetrievalEvidence) -> Set<String> {
        var words = Set<String>()
        switch item.sourceType {
        case SourceConnectorKind.contacts.rawValue:
            words.formUnion(SourceVocabulary.normalize(item.sourceTitle).tokens)
        case SourceConnectorKind.messages.rawValue:
            for key in ["participants", "senderOrHandle"] {
                if let value = item.metadata[key] { words.formUnion(SourceVocabulary.normalize(value).tokens) }
            }
        case SourceConnectorKind.appleMail.rawValue:
            guard isFromAPerson(item) else { return [] }
            for key in mailPersonKeys {
                guard let value = item.metadata[key] else { continue }
                for person in value.split(separator: ",") {
                    // The name, not the address: "Lina Das <lina@…>".
                    let name = person.split(separator: "<").first.map(String.init) ?? ""
                    let tokens = SourceVocabulary.normalize(name).tokens
                    guard !tokens.contains(where: bulkSenderWords.contains) else { continue }
                    words.formUnion(tokens)
                }
            }
        case SourceConnectorKind.calendar.rawValue:
            for key in ["attendees", "organizer"] {
                if let value = item.metadata[key] { words.formUnion(SourceVocabulary.normalize(value).tokens) }
            }
        default:
            break
        }
        return words.filter { $0.count >= 3 && !$0.allSatisfy(\.isNumber) && !["and", "the", "com", "me"].contains($0) }
    }

    /// Whether the question names `item` by its title, as the user's
    /// record: its whole title when the title names a record ("the Garden
    /// plan", "Gateway todo", "Zephyr budget deadline?", not "a Japan
    /// trip"), or its own name after "the", "this", "my", … ("the Zephyr
    /// deadline", "my Falcon notes"). A note named after a topic
    /// ("Consistent hashing") never is: a question about the topic repeats
    /// it. A mail counts by its subject only from a person, and only by
    /// such a definite reference ("the projector" for "Re: projector").
    static func namesRecordByTitle(_ item: RetrievalEvidence, form: QuestionForm) -> Bool {
        let title = Set(SourceVocabulary.normalize(item.sourceTitle).tokens)
        // A title word that is a name of the record's person names the
        // record only as that person ("the mark on the screen" never names
        // the chat with Mark Chen, `personWordsUsedAsCommonWords`).
        let titleWords = title.subtracting(genericTitleWords).filter { $0.count > 1 }
            .subtracting(personWordsUsedAsCommonWords(of: item, form: form))
        guard !titleWords.isEmpty else { return false }
        let isMail = item.sourceType == SourceConnectorKind.appleMail.rawValue
        if isMail { guard isFromAPerson(item) else { return false } } else if !isRecordTitle(item, title: title) { return false }
        let tokens = form.tokens
        let ownName = titleWords.subtracting(titleRecordWords).filter { $0.count >= 3 }
        // An own-name word inside a noun phrase a definite determiner or a
        // possessive pronoun opens, used as the record's name
        // (`usesOwnNameAsRecord`): "the Zephyr deadline", "the mobile crew
        // bump", not "the japan rail pass". "Japan's capital" names the
        // country.
        for index in tokens.indices where definiteOrPossessive.contains(tokens[index]) {
            let phrase = Array(tokens[(index + 1)...].prefix { word in
                !FollowUpResolver.functionWords.contains(word) && !placePrepositions.contains(word) && !isParticiple(word)
            }.prefix(4))
            if phrase.contains(where: { ownName.contains($0) && usesOwnNameAsRecord($0, in: tokens, item: item) }) {
                return true
            }
        }
        // The whole title, not after "a/an", when it holds a record word
        // ("Gateway todo", "Japan trip"). A reminder or event the user
        // titled by its topic ("Marathon training") is named only by a
        // definite reference, above: "Does marathon training need …?" asks
        // about the topic.
        guard !isMail, titleWords.isSubset(of: Set(tokens)), !titleWords.isDisjoint(with: titleRecordWords) else {
            return false
        }
        // "What's the budget of Zephyr airlines?" holds every word of
        // "Zephyr budget", but its "Zephyr" names the airline
        // (`nounPhraseStaysInFrame`).
        guard ownName.allSatisfy({ !tokens.contains($0) || nounPhraseStaysInFrame(of: $0, in: tokens, title: title) }) else {
            return false
        }
        return !tokens.indices.contains { index in
            ["a", "an"].contains(tokens[index]) && index + 1 < tokens.count && titleWords.contains(tokens[index + 1])
        }
    }

    private static let definiteOrPossessive: Set<String> = [
        "the", "this", "that", "these", "those", "my", "our", "your",
    ]

    /// Whether every noun phrase holding `name`, a record's own name, holds
    /// besides it only words of the record's `title` or words that ask for
    /// what a record holds ("the Zephyr budget deadline", "Zephyr status"),
    /// not a content word that makes the phrase another thing ("the budget
    /// of Zephyr airlines", "the Zephyr airlines budget"). The phrase is the
    /// run of words around the name up to a function word, a place
    /// preposition or a participle.
    static func nounPhraseStaysInFrame(of name: String, in tokens: [String], title: Set<String>) -> Bool {
        func bounds(_ word: String) -> Bool {
            FollowUpResolver.functionWords.contains(word) || placePrepositions.contains(word) || isParticiple(word)
                || FollowUpResolver.speakerWords.contains(word)
        }
        return tokens.indices.filter { tokens[$0] == name }.allSatisfy { index in
            var start = index
            while start > 0, !bounds(tokens[start - 1]) { start -= 1 }
            var end = index
            while end + 1 < tokens.count, !bounds(tokens[end + 1]) { end += 1 }
            return tokens[start...end].allSatisfy { word in
                word == name || title.contains(word) || title.contains(singular(word))
                    || isRecordFrame(word) || isRecordFrame(singular(word)) || questionRecordWords.contains(word)
            }
        }
    }

    /// Records titled by a person or a chat, never by a topic.
    static let personTitledKinds: Set<String> = [
        SourceConnectorKind.messages.rawValue, SourceConnectorKind.reminders.rawValue,
        SourceConnectorKind.calendar.rawValue, SourceConnectorKind.contacts.rawValue,
    ]

    /// `personWords(of:contactNames:)` without a conversation's own title or
    /// chat name.
    private static func strictPersonWords(of item: RetrievalEvidence, contactNames: Set<String>) -> Set<String> {
        guard item.sourceType == SourceConnectorKind.messages.rawValue else {
            return personWords(of: item, contactNames: contactNames)
        }
        var words = Set<String>()
        for key in ["participants", "senderOrHandle"] {
            if let value = item.metadata[key] { words.formUnion(SourceVocabulary.normalize(value).tokens) }
        }
        return words.filter { $0.count > 1 && !["me", "and", "the", "com"].contains($0) }
    }

    /// An attribute noun (`QuestionForm.attributeNouns`) one or two words
    /// after a word of `titleWords`: "gym locker code", "Riya car plate".
    private static func asksAttribute(after titleWords: Set<String>, in tokens: [String]) -> Bool {
        tokens.indices.contains { index in
            guard QuestionForm.attributeNouns.contains(tokens[index]) else { return false }
            // "gym locker code", "gym locker of code" (Hinglish "ka"), "Riya s plate".
            var cursor = index - 1
            var words = 0
            while cursor >= 0, words < 2 {
                let word = tokens[cursor]
                if titleWords.contains(word) { return true }
                if ["s", "of"].contains(word) { cursor -= 1; continue }
                guard !FollowUpResolver.functionWords.contains(word) else { return false }
                words += 1
                cursor -= 1
            }
            return false
        }
    }

    private static let definiteDeterminers: Set<String> = ["the", "this", "that", "these", "those"]

    /// A reminder, event, contact or conversation, or a title holding a
    /// record or event word ("Zephyr budget", "Plumber quote", "Tokyo
    /// trip"): its title names the record, not a topic.
    static func isRecordTitle(_ item: RetrievalEvidence, title: Set<String>) -> Bool {
        recordTitleKinds.contains(item.sourceType) || !title.isDisjoint(with: titleRecordWords)
    }

    /// How a question uses a topic title it repeats.
    struct TitleUse: Equatable {
        /// Another noun follows the title, which only describes it: "the Rust
        /// ownership model", "Is the Kubernetes pods API changing?", "Will
        /// the sourdough bread starter die?".
        let modifiesAnotherNoun: Bool
        /// The verb said of the titled thing after an auxiliary: "Where does
        /// the book club meet?" → "meet", "Did the Rust ownership change?" →
        /// "change", "Is the chess club meeting?" → "meeting".
        let eventVerb: String?
    }

    /// The run of the question's words that holds the most content words of
    /// `title` ("the kitchen sink" for "Kitchen sink repair"), and what
    /// follows it.
    static func titleUse(of title: Set<String>, in tokens: [String]) -> TitleUse? {
        let content = title.filter { $0.count > 1 && !genericTitleWords.contains($0) }
        var best: Range<Int>?
        var bestCount = 0
        var cursor = 0
        while cursor < tokens.count {
            guard title.contains(tokens[cursor]) else { cursor += 1; continue }
            var end = cursor
            while end < tokens.count, title.contains(tokens[end]) { end += 1 }
            let count = content.intersection(tokens[cursor..<end]).count
            if count > bestCount { best = cursor..<end; bestCount = count }
            cursor = end
        }
        guard let run = best else { return nil }
        let start = run.lowerBound, end = run.upperBound
        let next = end < tokens.count ? tokens[end] : nil
        let afterNext = end + 1 < tokens.count ? tokens[end + 1] : nil
        // The auxiliary that opens the clause, before any determiner.
        var index = start - 1
        while index >= 0, nounPhraseLeaders.contains(tokens[index]) { index -= 1 }
        let auxiliary = index >= 0 ? tokens[index] : nil
        let wordBefore = index >= 1 ? tokens[index - 1] : nil
        guard let next, !isRecordFrameWord(next), !FollowUpResolver.functionWords.contains(next) || next == "come" else {
            return TitleUse(modifiesAnotherNoun: false, eventVerb: nil)
        }
        let participle = isParticiple(next) || isUserRecordVerb(next)
        if let auxiliary, copulas.contains(auxiliary) {
            // "Is the chess club meeting?"; "Was the sourdough bread fad …?"
            return participle
                ? TitleUse(modifiesAnotherNoun: false, eventVerb: next)
                : TitleUse(modifiesAnotherNoun: true, eventVerb: nil)
        }
        let opensEvent = auxiliary.map { eventAuxiliaries.contains($0)
            || (["does", "do"].contains($0) && wordBefore.map(["where", "when"].contains) == true) } ?? false
        // After "did/will/has <title>" the next word is the verb unless
        // another verb follows it ("Did the Rust ownership model come …").
        let verbFollows = afterNext.map { word in
            !(FollowUpResolver.functionWords.contains(word) && !functionVerbs.contains(word))
                && !FollowUpResolver.speakerWords.contains(word) && !word.allSatisfy(\.isNumber)
        } ?? false
        if let auxiliary, opensEvent || auxiliaryVerbs.contains(auxiliary), participle || !verbFollows {
            return TitleUse(modifiesAnotherNoun: false, eventVerb: opensEvent ? next : nil)
        }
        return TitleUse(modifiesAnotherNoun: !participle, eventVerb: nil)
    }

    /// Every word of `rest` is a frame word or, by stem, a word of the
    /// chunk, and one at least is the chunk's.
    private static func restIsHeldBy(
        _ item: RetrievalEvidence,
        rest: Set<String>,
        title: Set<String>,
        isFrame: (String) -> Bool
    ) -> Bool {
        let chunkStems = Set(SourceVocabulary.normalize(item.excerpt).tokens.filter { !title.contains($0) }.map(verbStem))
        var held = false
        for word in rest {
            if word.count > 2, !FollowUpResolver.functionWords.contains(word), chunkStems.contains(verbStem(word)) {
                held = true
            } else if !isFrame(word) {
                return false
            }
        }
        return held
    }

    /// Something happened or will happen: "What did the plumber quote?",
    /// "When is the plumber coming?", "Has the venue been booked?", "Where
    /// does the book club meet?". "How big can the Kubernetes cluster get?"
    /// asks about no event.
    static func asksAboutAnEvent(_ tokens: [String]) -> Bool {
        if tokens.contains(where: eventAuxiliaries.contains) { return true }
        if tokens.count >= 2, ["when", "where"].contains(tokens[0]),
           ["is", "s", "was", "are", "re", "does", "do"].contains(tokens[1]) {
            return true
        }
        // "is the plumber coming", "was the venue booked".
        guard let copula = tokens.firstIndex(where: copulas.contains) else { return false }
        return tokens[(copula + 1)...].contains(where: isParticiple)
    }

    /// "coming", "booked": an -ing or -ed form, not a noun such as
    /// "morning" or "pricing".
    static func isParticiple(_ word: String) -> Bool {
        word.count > 4 && (word.hasSuffix("ing") && word.count > 5 || word.hasSuffix("ed"))
            && !nonEventIngWords.contains(word)
    }

    private static let nonEventIngWords: Set<String> = [
        "nothing", "something", "anything", "everything", "morning", "evening", "string", "strings",
        "spring", "building", "setting", "settings", "thing", "things", "during", "according",
        "scheduling", "pricing", "learning", "computing", "programming", "baking", "cooking", "meaning",
        "wedding", "ceiling", "feeling", "beginning", "ending", "clothing", "funding", "parking", "housing",
        "need", "speed", "seed", "feed", "breed", "bed", "red", "shed",
    ]

    /// The user's own dealings with a record's subject: "Did the plumber
    /// quote?", "Where does the book club meet?", "When is it held?".
    static func isUserRecordVerb(_ word: String) -> Bool {
        userRecordVerbForms.contains(word) || userRecordVerbs.contains { verb in
            let base = verb.hasSuffix("e") ? String(verb.dropLast()) : verb
            let doubled = base + String(base.last.map { [$0] } ?? [])
            return [verb, verb + "s", verb + "d", base + "ed", base + "ing", base + "es", doubled + "ed", doubled + "ing"]
                .contains(word)
        }
    }

    /// The chunk tells of `verb` happening ("Choir rehearsal starts at
    /// seven" for "When does the choir rehearsal start?"), by stem, not
    /// counting words of the title.
    private static func chunk(_ item: RetrievalEvidence, tellsOf verb: String, besides title: Set<String>) -> Bool {
        let stem = verbStem(verb)
        guard stem.count >= 3, !title.contains(verb) else { return false }
        return SourceVocabulary.normalize(item.excerpt).tokens.contains { word in
            !title.contains(word) && verbStem(word) == stem
        }
    }

    private static func verbStem(_ word: String) -> String {
        var stem = word
        for suffix in ["ing", "ed", "es", "s", "e"] where stem.count > suffix.count + 2 && stem.hasSuffix(suffix) {
            stem.removeLast(suffix.count)
            break
        }
        return stem
    }

    private static let userRecordVerbs: [String] = [
        "quote", "charge", "book", "pay", "send", "move", "cancel", "arrive", "come", "meet", "hold",
    ]

    private static let userRecordVerbForms: Set<String> = [
        "paid", "sent", "came", "met", "held",
    ]

    /// Before a title: "the", "this", "your", …
    private static let nounPhraseLeaders: Set<String> = ["the", "this", "that", "these", "those", "your", "a", "an"]

    private static let copulas: Set<String> = ["is", "s", "are", "re", "was", "were", "am"]

    /// Past or future: something happened or will happen to it.
    private static let eventAuxiliaries: Set<String> = ["did", "has", "have", "had", "will", "ll"]

    /// Auxiliaries a bare verb follows ("Can the Kubernetes cluster scale?").
    private static let auxiliaryVerbs: Set<String> = [
        "does", "do", "can", "could", "should", "may", "might", "must", "shall",
    ]

    /// Verbs among the function words: "the Kubernetes pods spec been
    /// stable", "the Rust ownership model come from".
    private static let functionVerbs: Set<String> = ["be", "been", "being", "come", "do", "does", "did", "has", "have", "had"]

    /// A time, source or record attribute word: what a record holds.
    private static func asksForRecordContent(_ word: String) -> Bool {
        word.count > 1 && !FollowUpResolver.functionWords.contains(word) && !FollowUpResolver.speakerWords.contains(word)
            && isRecordFrameWord(word)
    }

    /// Records whose titles name the record, not a topic.
    private static let recordTitleKinds: Set<String> = [
        SourceConnectorKind.reminders.rawValue, SourceConnectorKind.calendar.rawValue,
        SourceConnectorKind.contacts.rawValue, SourceConnectorKind.messages.rawValue,
    ]

    /// Nouns of a record, asked for in a question: "the Kubernetes cluster
    /// notes", "the Aurora launch budget". Request verbs ("List the …")
    /// are left out.
    static let questionRecordWords: Set<String> = recordAttributeWords
        .union(FollowUpResolver.sourceWords)
        .union([
            "checklist", "recipe", "reminder", "event", "meeting", "document", "doc", "memo",
            "appointment", "booking", "invoice", "receipt", "quote", "quotes", "estimate", "estimates",
        ])
        .subtracting(FollowUpResolver.requestVerbs)
        .subtracting(recordEventVerbs)

    /// Verbs among the record attribute words: they may frame a title
    /// ("Aurora launch why it slipped") but are no record noun ("My friend
    /// said Kubernetes pods are dead").
    private static let recordEventVerbs: Set<String> = [
        "delayed", "moved", "cancelled", "canceled", "booked", "paid", "sent", "said", "left",
        "slipped", "slip", "postponed", "rescheduled", "approved", "signed", "decided", "agreed",
        "confirmed", "owns", "owned",
    ]

    /// Words that make a title a record's ("Zephyr budget", "Dentist
    /// appointment", "Tokyo trip", "Spare key"), not a topic's ("Kubernetes
    /// pods"). "notes" is not one: "Kubernetes notes" is about a topic.
    private static let titleRecordWords: Set<String> = questionRecordWords
        .union([
            "list", "lists", "plan", "log", "todo",
            // Events of the user's life.
            "trip", "flight", "launch", "visit", "party", "wedding", "interview", "dinner", "holiday",
            "vacation", "offsite", "project", "renewal", "reservation", "birthday", "planning", "visa",
            "move", "review", "sync", "standup", "call", "order", "delivery", "lease", "contract",
            // Things the user keeps.
            "key", "keys", "passport", "wallet", "card", "car", "insurance", "bill", "account",
            "subscription",
            // Places and routines of the user's week.
            "gym", "club", "class", "classes", "school", "office", "locker", "villa", "flat", "apartment",
            "house", "routine", "rehearsal", "practice", "lesson", "lessons",
        ])
        .subtracting(["notes", "note", "reading", "ideas", "misc", "memo", "draft"])

    /// Title words that name a kind of record ("trip", "todo", "budget"),
    /// not the record's own name.
    static var titleKindWords: Set<String> { titleRecordWords.union(genericTitleWords) }

    /// "dates" → "date": enough to read a plural frame word.
    private static func singular(_ word: String) -> String {
        word.count > 3 && word.hasSuffix("s") && !word.hasSuffix("ss") ? String(word.dropLast()) : word
    }

    /// A word that only asks for something a record holds: a frame word
    /// ("status", "when", "notes") or an attribute ("code", "number").
    static func isRecordFrame(_ word: String) -> Bool {
        isRecordFrameWord(word) || QuestionForm.attributeNouns.contains(word)
    }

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
        // Something that happened to the record: "Aurora launch why it slipped".
        "slipped", "slip", "postponed", "rescheduled", "approved", "signed", "decided", "agreed",
        "confirmed", "owns", "owned",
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

    static let genericTitleWords: Set<String> = [
        "notes", "note", "log", "list", "plan", "reading", "draft", "memo", "misc", "todo",
        "ideas", "re", "fwd", "fw", "the", "a", "an", "and", "of", "for", "to", "my",
    ]

    /// A mail whose sender is a person: named, and not a service address
    /// ("Kubernetes Weekly <news@…>", "Uber Receipts <noreply@…>").
    static func isFromAPerson(_ item: RetrievalEvidence) -> Bool {
        guard let sender = item.metadata["sender"], !sender.isEmpty else { return false }
        let tokens = SourceVocabulary.normalize(sender).tokens
        return !tokens.isEmpty && !tokens.contains(where: bulkSenderWords.contains)
    }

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
