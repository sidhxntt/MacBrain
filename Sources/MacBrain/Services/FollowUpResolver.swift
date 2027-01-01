import Foundation

/// What a follow-up question takes from the conversation it continues.
struct FollowUpContext: Equatable, Sendable {
    /// The earlier user questions this one continues, oldest first: the
    /// question that named the topic, then the most recent follow-ups to it.
    let earlierQuestions: [String]
    /// The earlier questions followed by the new one: what retrieval searches
    /// for. Only user questions go in; never assistant text.
    let retrievalQuery: String
    /// Index chunks the previous answer cited, in citation order.
    let citedChunkIDs: [UUID]
    /// Content words of the new question that none of the earlier questions
    /// used (not request verbs, time words or source names): what this
    /// question adds. "What about the bathroom?" adds `bathroom`.
    var newContentTerms: [String] = []
    /// "What about <something new>?": the question may change the topic, so
    /// its new words must be tied to the conversation by evidence before the
    /// earlier questions and cited chunks are used
    /// (`EvidenceAcceptancePolicy.tiesNewTopic`).
    var shiftsTopic = false
    /// The user messages of the exchanges this question continues: the ones
    /// a prompt carries, each with its answer (`ConversationHistory`).
    var questionIDs: Set<UUID> = []
}

/// Decides whether a question continues the previous source-grounded answer
/// ("when is it due?") or stands on its own ("when is my dentist appointment?").
///
/// Retrieval runs afresh either way. A follow-up is searched together with the
/// questions it continues, because on its own it does not say what it is about.
/// The test is deliberately shallow (word lists, no parser): a short question
/// continues the conversation when it opens like a continuation, has no
/// content word of its own, or points back with a pronoun it does not resolve
/// itself.
///
/// A general-knowledge question never continues the conversation, whatever
/// pronoun it contains ("What is Kubernetes and how does it work?", "Is it safe
/// to eat raw eggs?"): it gets no merged query, no carried chunks and no
/// inherited source, so local content cannot reach its answer.
struct FollowUpResolver: Sendable {
    /// Longer questions carry enough words to be searched on their own.
    static let maximumTokens = 12
    /// Earlier questions a follow-up is searched with: the one that named the
    /// topic plus the most recent follow-ups to it.
    static let maximumEarlierQuestions = 3
    /// How far back a chain of follow-ups is walked to find the question that
    /// named the topic.
    static let maximumChainLength = 12
    /// Bounds what one earlier question adds to the retrieval query.
    static let maximumEarlierQuestionCharacters = 400

    /// `nil` when `question` stands on its own, or when the previous answer
    /// cited no local source and the question before it was not about the
    /// user either.
    ///
    /// A question about the user that found nothing ("When is my dentist
    /// appointment?" → not found) is still continued by its follow-ups
    /// ("What about next week?", "And Riya's?"): they are searched with its
    /// words, so they keep its personal wording and its source, and carry no
    /// chunks. A general question answered without sources ("Who was Ada
    /// Lovelace?") is not.
    ///
    /// - Parameter previousAsksAboutUser: The relevance gate's own reading of
    ///   the previous question (it may be accepted by meaning, or by the
    ///   strict tier, over what keyword search found for it), when the
    ///   caller has one; otherwise its wording decides (`asksAboutUser(_:)`).
    func resolve(
        question: String,
        conversation: [ChatMessage],
        previousAsksAboutUser: Bool? = nil
    ) -> FollowUpContext? {
        guard let previousAnswer = conversation.last(where: { $0.role == .assistant }) else { return nil }
        let asked = conversation.filter { $0.role == .user }.map(\.text)
        if previousAnswer.groundingSourceIDs.isEmpty {
            guard let previous = asked.last,
                  previousAsksAboutUser ?? Self.asksAboutUser(previous) else { return nil }
        }
        guard continuesConversation(question, after: asked.last) else { return nil }
        return context(question: question, conversation: conversation, previousAnswer: previousAnswer)
    }

    /// What `question` takes from `conversation`, once it is known to
    /// continue it.
    private func context(
        question: String,
        conversation: [ChatMessage],
        previousAnswer: ChatMessage
    ) -> FollowUpContext {
        let askedMessages = conversation.filter { $0.role == .user }
        let asked = askedMessages.map(\.text)
        // "When is it due?" then "Who approved it?": walk back through the
        // follow-ups to the question that stands on its own. That one named
        // the topic, so it is always kept; of the follow-ups in between only
        // the most recent are.
        var chain = [String]()
        var chainIDs = [UUID]()
        var seen: Set<String> = [SourceVocabulary.normalize(question).text]
        var topicIsNamed = false
        for index in asked.indices.reversed().prefix(Self.maximumChainLength) {
            let candidate = asked[index]
            if seen.insert(SourceVocabulary.normalize(candidate).text).inserted {
                chain.append(candidate)
                chainIDs.append(askedMessages[index].id)
            }
            let before = index > asked.startIndex ? asked[index - 1] : nil
            if !continuesConversation(candidate, after: before) {
                topicIsNamed = true
                break
            }
        }
        var earlier = Array(chain.prefix(Self.maximumEarlierQuestions))
        var questionIDs = Array(chainIDs.prefix(Self.maximumEarlierQuestions))
        if topicIsNamed, let topic = chain.last, let topicID = chainIDs.last, chain.count > Self.maximumEarlierQuestions {
            earlier[earlier.count - 1] = topic
            questionIDs[questionIDs.count - 1] = topicID
        }
        earlier.reverse()

        let query = earlier.map { String($0.prefix(Self.maximumEarlierQuestionCharacters)) } + [question]
        let newTerms = newContentTerms(of: question, after: chain)
        return FollowUpContext(
            earlierQuestions: earlier,
            retrievalQuery: query.joined(separator: "\n"),
            citedChunkIDs: previousAnswer.groundingChunkIDs,
            newContentTerms: newTerms,
            shiftsTopic: !newTerms.isEmpty && opensWithTopicShift(question)
                && SourceVocabulary().scope(in: question) == nil,
            questionIDs: Set(questionIDs)
        )
    }

    /// The user messages of the exchanges a question answered without local
    /// evidence continues: the previous one and those it continues in turn,
    /// or none when the question stands on its own.
    func continuedQuestionIDs(question: String, conversation: [ChatMessage]) -> Set<UUID> {
        let asked = conversation.filter { $0.role == .user }
        guard let previousAnswer = conversation.last(where: { $0.role == .assistant }) else { return [] }
        if Self.asksAboutTheChat(question) { return Set(asked.map(\.id)) }
        guard continuesConversation(question, after: asked.last?.text) || Self.reworksAnswer(question) else { return [] }
        return context(question: question, conversation: conversation, previousAnswer: previousAnswer).questionIDs
    }

    /// A follow-up whose wording does not say so, or whose subject lies
    /// behind an unrelated turn. The caller confirms it with the intent check
    /// before using it: the words alone cannot.
    enum Tentative: Equatable, Sendable {
        /// "Is parking included?" after an answer about a booking: a short
        /// question with a noun of its own and no source, person or date to
        /// look up on its own.
        case ownNoun(FollowUpContext)
        /// "What's the deadline on that?" after an unrelated general turn:
        /// it may point past it, to the last answer from the user's sources.
        case earlierRecord(FollowUpContext)

        var context: FollowUpContext {
            switch self {
            case .ownNoun(let context), .earlierRecord(let context): context
            }
        }
    }

    /// Unrelated turns a pronoun may point past.
    static let maximumTurnsPointedPast = 3
    /// Longer questions say enough to be searched on their own.
    static let maximumOwnNounTokens = 8

    func tentative(question: String, conversation: [ChatMessage]) -> Tentative? {
        let exchanges = PromptBudgetPolicy.exchanges(in: conversation)
        let answersFromRecord = { (message: ChatMessage) in
            !message.groundingChunkIDs.isEmpty && !ConversationHistory.isFallback(message.text)
        }
        guard let recordIndex = exchanges.lastIndex(where: { $0.contains(where: answersFromRecord) }),
              let answer = exchanges[recordIndex].last(where: answersFromRecord),
              let recordQuestion = exchanges[recordIndex].first, recordQuestion.role == .user else { return nil }
        let turnsPast = exchanges.count - 1 - recordIndex
        let upToRecord = exchanges[...recordIndex].flatMap { $0 }
        if turnsPast > 0 {
            guard turnsPast <= Self.maximumTurnsPointedPast,
                  continuesConversation(question, after: recordQuestion.text),
                  !Self.opensWithTopicShiftOrFragment(question), !Self.asksForAnExplanation(question) else { return nil }
            return .earlierRecord(context(question: question, conversation: upToRecord, previousAnswer: answer))
        }
        let form = QuestionForm(question)
        guard SourceVocabulary.normalize(question).tokens.count <= Self.maximumOwnNounTokens,
              form.isQuestionShaped || Self.opensWithPreposition(question),
              // Not advice, a judgement, a claim to check or what people in
              // general do: those are not asked of a record.
              form.asksToLookSomethingUp, !form.isPublic, !form.isGenerativeRequest,
              SourceVocabulary().scope(in: question) == nil,
              // "What did Apple announce last week?": a date of its own.
              !form.refersToUserTime,
              // "Which note mentions paint?": asks for a record, whichever it is.
              !(form.tokens.count > 1 && ["which", "what"].contains(form.tokens[0]) && Self.sourceWords.contains(form.tokens[1])),
              !continuesConversation(question, after: recordQuestion.text) else { return nil }
        // A name the exchange has not used is a subject of its own.
        let said = Set(SourceVocabulary.normalize(recordQuestion.text + "\n" + answer.text).tokens)
        guard form.properNouns.allSatisfy({ $0.isSentenceInitial || said.contains($0.word) }) else { return nil }
        return .ownNoun(context(question: question, conversation: upToRecord, previousAnswer: answer))
    }

    private static func opensWithTopicShiftOrFragment(_ question: String) -> Bool {
        let tokens = SourceVocabulary.normalize(question).tokens
        let text = tokens.drop(while: leadIns.contains).joined(separator: " ")
        return topicShiftOpeners.contains { text.hasPrefix($0 + " ") } || isFragmentFollowUp(tokens)
    }

    /// "Why does that happen?", "How does it work?": about what was just
    /// explained, not about a record further back.
    private static func asksForAnExplanation(_ question: String) -> Bool {
        let tokens = Array(SourceVocabulary.normalize(question).tokens.drop(while: leadIns.contains))
        guard let first = tokens.first else { return false }
        return first == "why" || (first == "how" && !["much", "many", "long"].contains(tokens.dropFirst().first ?? ""))
    }

    /// "For how many people?", "by which company?".
    private static func opensWithPreposition(_ question: String) -> Bool {
        let tokens = Array(SourceVocabulary.normalize(question).tokens.drop(while: leadIns.contains))
        return tokens.count >= 2 && linkingPrepositions.contains(tokens[0])
            && ["how", "which", "what", "who", "whom", "whose"].contains(tokens[1])
    }

    /// "What did I ask before?", "Summarize this chat": about the
    /// conversation itself.
    static func asksAboutTheChat(_ question: String) -> Bool {
        let text = " " + SourceVocabulary.normalize(question).text + " "
        return chatPhrases.contains { text.contains(" \($0) ") }
    }

    /// "Give me an example", "Shorter please", "In simpler words": asks for
    /// the previous answer in another form and names nothing of its own.
    static func reworksAnswer(_ question: String) -> Bool {
        let tokens = SourceVocabulary.normalize(question).tokens
        guard tokens.count <= maximumOwnNounTokens, tokens.contains(where: reworkWords.contains) else { return false }
        return tokens.allSatisfy {
            reworkWords.contains($0) || functionWords.contains($0) || speakerWords.contains($0)
                || requestVerbs.contains($0) || leadIns.contains($0) || ["make", "put", "say", "another"].contains($0)
        }
    }

    private static let chatPhrases = [
        "this chat", "our chat", "this conversation", "our conversation", "did i ask", "did i just ask",
        "i asked you", "did you say", "did you just say", "you said", "you told me", "your last answer",
        "your previous answer", "my last question", "my previous question", "my first question",
    ]

    private static let reworkWords: Set<String> = [
        "example", "examples", "shorter", "longer", "simpler", "simple", "simply", "briefly", "brief", "detail",
        "details", "detailed", "bullets", "bullet", "points", "table", "sentence", "sentences", "words", "steps",
        "step", "terms", "summary", "clearer", "differently", "rephrase", "shorten", "expand", "simplify",
    ]

    /// The previous question when the previous answer cited nothing: the
    /// one `previousAsksAboutUser` is about.
    static func uncitedPreviousQuestion(in conversation: [ChatMessage]) -> String? {
        guard let previousAnswer = conversation.last(where: { $0.role == .assistant }),
              previousAnswer.groundingSourceIDs.isEmpty else { return nil }
        return conversation.last(where: { $0.role == .user })?.text
    }

    /// A question about the user's own material: personal wording, a
    /// private attribute or a date of the user's time, or a named source,
    /// and not a general-knowledge form.
    static func asksAboutUser(_ question: String) -> Bool {
        let form = QuestionForm(question)
        guard !form.isPublic else { return false }
        return form.isLocalWording || form.refersToUserLife || SourceVocabulary().scope(in: question) != nil
    }

    /// Content words of `question` that the earlier questions did not use.
    func newContentTerms(of question: String, after earlierQuestions: [String]) -> [String] {
        let earlier = Set(earlierQuestions.flatMap { SourceVocabulary.normalize($0).tokens })
        var seen = Set<String>()
        return SourceVocabulary.normalize(question).tokens.filter { token in
            Self.isContentWord(token)
                && !earlier.contains(token)
                && !Self.requestVerbs.contains(token)
                && !Self.leadIns.contains(token)
                && token != "same"
                && !Self.reflexives.contains(token)
                && !Self.timeWords.contains(token)
                && !Self.sourceWords.contains(token)
                && seen.insert(token).inserted
        }
    }

    /// "What about …", "How about …", "Same for …", and bare phrases ("And
    /// Kubernetes?", "Docker images?").
    private func opensWithTopicShift(_ question: String) -> Bool {
        let all = SourceVocabulary.normalize(question).tokens
        let tokens = all.drop(while: Self.leadIns.contains)
        let text = tokens.joined(separator: " ")
        return Self.topicShiftOpeners.contains { text.hasPrefix($0 + " ") }
            || Self.isFragmentFollowUp(all)
    }

    /// A phrase of content words only: at most three after "and"/"also"/
    /// "same for", at most two on its own.
    static func isFragmentFollowUp(_ allTokens: [String]) -> Bool {
        var tokens = allTokens[...]
        var joined = false
        if tokens.starts(with: ["same", "for"]) {
            tokens = tokens.dropFirst(2)
            joined = true
        }
        while let first = tokens.first, leadIns.contains(first) {
            if ["and", "also", "plus"].contains(first) { joined = true }
            tokens = tokens.dropFirst()
        }
        guard !tokens.isEmpty, tokens.count <= (joined ? 3 : 2) else { return false }
        return tokens.allSatisfy { isContentWord($0) && !requestVerbs.contains($0) || $0 == "the" }
            && tokens.contains(where: isContentWord)
    }

    /// Whether `question` reads as a continuation, judged by its wording alone.
    /// `previousQuestion` tells which of its nouns are new to the conversation.
    func continuesConversation(_ question: String, after previousQuestion: String?) -> Bool {
        let prompt = SourceVocabulary.normalize(question)
        guard prompt.tokens.count <= Self.maximumTokens else { return false }
        let tokens = Array(prompt.tokens.drop(while: Self.leadIns.contains))
        guard !tokens.isEmpty, !prompt.containsAnyPhrase(Self.selfContainedIdioms) else { return false }

        let wording = Wording(
            tokens: tokens,
            earlierTokens: Set(previousQuestion.map { SourceVocabulary.normalize($0).tokens } ?? [])
        )
        // Checked first: nothing below may turn a general-knowledge question
        // into a follow-up.
        let hasIdentifier = EvidenceAcceptancePolicy().containsDistinctiveIdentifier(in: question)
        if wording.isGeneralKnowledgeQuestion(hasIdentifier: hasIdentifier) { return false }
        if wording.opensLikeContinuation { return true }
        // "And Kubernetes?", "Also the bathroom?", "Same for Riya?", "Docker
        // images?": a bare phrase after an answer asks the same about it.
        if Self.isFragmentFollowUp(prompt.tokens) { return true }
        // "When?", "How much?", "Why not?": nothing here can be searched for.
        if tokens.allSatisfy(Self.functionWords.contains) { return true }

        guard let reference = wording.references.first else { return false }
        return !wording.namesItsOwnAntecedent(before: reference)
    }

    /// One question's words, with the positions that point back at the
    /// conversation.
    private struct Wording {
        let tokens: [String]
        /// Words of the previous question; anything else is new.
        let earlierTokens: Set<String>
        /// Positions of pronouns and demonstratives that refer outside the
        /// question. A dummy `it` ("is it safe to …") is not one.
        let references: [Int]

        init(tokens: [String], earlierTokens: Set<String>) {
            self.tokens = tokens
            self.earlierTokens = earlierTokens
            references = tokens.indices.filter { FollowUpResolver.pointsBack(at: $0, in: tokens) }
        }

        private func isNew(_ token: String) -> Bool {
            FollowUpResolver.isContentWord(token) && !earlierTokens.contains(token)
        }

        /// A content word that says something of the question's own, rather
        /// than naming a property of what the question points back to.
        private func isFreeContentWord(at index: Int) -> Bool {
            let token = tokens[index]
            return FollowUpResolver.isContentWord(token)
                && !FollowUpResolver.requestVerbs.contains(token)
                && !isAnchored(at: index)
        }

        /// "his phone number", "that email", "the status of it": the words
        /// describe the thing the question points back to.
        private func isAnchored(at index: Int) -> Bool {
            // The run of content words containing `index`.
            var start = index
            while start > 0, FollowUpResolver.isContentWord(tokens[start - 1]) { start -= 1 }
            var end = index
            while end + 1 < tokens.count, FollowUpResolver.isContentWord(tokens[end + 1]) { end += 1 }

            let followsReference = start > 0
                && references.contains(start - 1)
                && FollowUpResolver.referenceDeterminers.contains(tokens[start - 1])
            let precedesReference = end + 2 < tokens.count
                && FollowUpResolver.linkingPrepositions.contains(tokens[end + 1])
                && references.contains(end + 2)
            return followsReference || precedesReference
        }

        /// "What is Kubernetes and how does it work?", "How do they make
        /// cheese?": the form the acceptance policy treats as general knowledge
        /// (`EvidenceAcceptancePolicy.publicKnowledgeOpener`), saying something
        /// of its own. Such a question is answered without local sources even
        /// right after a cited answer.
        ///
        /// A question in that form that only points back stays a follow-up,
        /// because it cannot be a general-knowledge question: "What is it?",
        /// "Explain that email", "What is his phone number?", "How does it
        /// work?".
        func isGeneralKnowledgeQuestion(hasIdentifier: Bool) -> Bool {
            guard !hasIdentifier,
                  let opener = EvidenceAcceptancePolicy.publicKnowledgeOpener(in: tokens.joined(separator: " ")) else {
                return false
            }
            let bodyStart = opener.split(separator: " ").count
            guard bodyStart < tokens.count else { return false }
            let free = (bodyStart..<tokens.count).filter(isFreeContentWord)
            if free.isEmpty { return false }

            // "Explain that in simpler terms": a request about the thing just
            // shown, whatever else it says.
            if FollowUpResolver.requestOpeners.contains(opener),
               references.contains(bodyStart),
               FollowUpResolver.demonstratives.contains(tokens[bodyStart]) {
                return false
            }
            // "How do I contact him?", "Who is she meeting on Friday?", "What
            // are they charging?": a person the question does not introduce.
            // A plural with more to say is generic: "How do they make cheese?".
            if let person = references.first(where: { FollowUpResolver.personalPronouns.contains(tokens[$0]) }),
               !namesItsOwnAntecedent(before: person) {
                let isPlural = FollowUpResolver.pluralPronouns.contains(tokens[person])
                if !isPlural || free.count <= 1 { return false }
            }

            // "How does it work?", "What is it called?": one closing word
            // about a single thing the question points back to.
            let subject = tokens[bodyStart]
            let subjectIsOneThing = references.contains(bodyStart) && (
                FollowUpResolver.singularSubjects.contains(subject)
                    || (["that", "this"].contains(subject)
                        && bodyStart + 1 < tokens.count
                        && !FollowUpResolver.isContentWord(tokens[bodyStart + 1]))
            )
            return !(subjectIsOneThing && free == [tokens.count - 1])
        }

        /// "Tell me more", "What about the bathroom?".
        var opensLikeContinuation: Bool {
            let text = tokens.joined(separator: " ")
            if FollowUpResolver.continuationOpeners.contains(where: { text == $0 || text.hasPrefix($0 + " ") }) {
                return true
            }
            let padded = " \(text) "
            if FollowUpResolver.continuationPhrases.contains(where: { padded.contains(" \($0) ") }) {
                return true
            }
            // "Tell me more about that" continues; "tell me more about black
            // holes" names a topic of its own and is searched alone.
            guard let phrase = FollowUpResolver.topicTakingPhrases.first(where: { padded.contains(" \($0) ") }) else {
                return false
            }
            let phraseLength = phrase.split(separator: " ").count
            guard let phraseStart = tokens.indices.first(where: { index in
                tokens[index...].prefix(phraseLength).joined(separator: " ") == phrase
            }) else { return false }
            let topic = (phraseStart + phraseLength)..<tokens.count
            return !topic.contains { isNew(tokens[$0]) && isFreeContentWord(at: $0) }
        }

        /// True when the pronoun at `reference` refers to something the
        /// question itself introduced, in words the previous question did not
        /// use.
        func namesItsOwnAntecedent(before reference: Int) -> Bool {
            // "When is my dentist appointment and who booked it?": a new noun
            // phrase, then a new clause before the pronoun. A phrase that
            // repeats a word of the previous question ("the plumber") is
            // still about it.
            for index in 0..<reference where FollowUpResolver.determiners.contains(tokens[index]) {
                var end = index + 1
                while end < reference, FollowUpResolver.isContentWord(tokens[end]) { end += 1 }
                let nounPhrase = tokens[(index + 1)..<end]
                guard !nounPhrase.isEmpty, nounPhrase.allSatisfy(isNew) else { continue }
                if tokens[end..<reference].contains(where: FollowUpResolver.clauseBreaks.contains) { return true }
            }

            // "Rust ownership: is it like RAII?", "Kubernetes pods - are they
            // VMs?", "Tokyo in winter - what is it like?": a phrase in new
            // words opens the question and the pronoun's clause follows it.
            if let clauseStart = (1..<max(1, reference)).first(where: { FollowUpResolver.topicClauseOpeners.contains(tokens[$0]) }),
               reference - clauseStart <= 2,
               tokens[..<clauseStart].contains(where: isNew),
               tokens[..<clauseStart].allSatisfy({ isNew($0) || FollowUpResolver.topicLinkers.contains($0) }) {
                return true
            }
            // "People keep telling me Rust is hard, is it?": a tag after a
            // claim the question makes in new words.
            if reference == tokens.count - 1, reference >= 2,
               FollowUpResolver.topicClauseOpeners.contains(tokens[reference - 1]),
               tokens[..<(reference - 1)].contains(where: ["is", "are", "s", "re"].contains),
               tokens[..<(reference - 1)].contains(where: isNew) {
                return true
            }
            // "What's Kubernetes and how does it work?", "Did Sam reply and
            // what did he say?": a clause in new words only, then a conjunction
            // before the pronoun. Not a bare request ("summarize and explain
            // it") and not the attribute asked for ("what time and where is
            // it?").
            guard let conjunction = tokens[..<reference].lastIndex(where: FollowUpResolver.conjunctions.contains) else {
                return false
            }
            let clause = (0..<conjunction).filter { index in
                FollowUpResolver.isContentWord(tokens[index])
                    && !FollowUpResolver.requestVerbs.contains(tokens[index])
                    && !(index > 0 && FollowUpResolver.attributeQuestionWords.contains(tokens[index - 1]))
            }
            return !clause.isEmpty && clause.allSatisfy { isNew(tokens[$0]) }
        }
    }

    /// "Is it safe to eat raw eggs?", "Does it rain a lot in Seattle?", "How
    /// much does it cost to rent a car?": the question opens on an `it` that
    /// stands for nothing or for the clause that follows, a general-knowledge
    /// frame (`EvidenceAcceptancePolicy.isPublicKnowledgeForm`).
    static func opensWithDummyIt(_ tokens: [String]) -> Bool {
        guard let index = tokens.prefix(4).firstIndex(of: "it"), index > 0,
              tokens[..<index].allSatisfy(dummyItOpeners.contains) else { return false }
        return isDummyIt(at: index, in: tokens)
    }

    private static let dummyItOpeners: Set<String> = [
        "is", "does", "will", "would", "can", "could", "should", "was",
        "how", "long", "much", "why", "what", "when", "where",
    ]

    /// True when the word at `index` refers to something outside the question.
    private static func pointsBack(at index: Int, in tokens: [String]) -> Bool {
        let previous = index > 0 ? tokens[index - 1] : nil
        let next = index + 1 < tokens.count ? tokens[index + 1] : nil
        switch tokens[index] {
        case "it":
            return !isDummyIt(at: index, in: tokens)
        case "they":
            // "They told me sourdough is gluten free, really?", "They say
            // Rust is hard": people in general reporting a claim.
            return !isGenericThey(at: index, in: tokens)
        case "its", "them", "their", "theirs", "he", "him", "his",
             "she", "her", "hers", "those",
             // Hinglish: "uska number kya hai?", "unhone kya bola?".
             "uska", "uski", "uske", "usko", "usne", "unka", "unki", "unke", "unko", "unhe", "unhone", "iska", "iski", "iske":
            return true
        case "this", "these":
            // "this week" and "this Mac" point at the present, not at the conversation.
            return next.map { !presentNouns.contains($0) } ?? true
        case "that":
            // "Somebody emailed me that Kubernetes pods are deprecated":
            // `that` opens the clause reported to the user.
            if let previous, ["me", "us"].contains(previous), let next, isContentWord(next),
               tokens[(index + 1)...].prefix(4).contains(where: reportedClauseVerbs.contains) {
                return false
            }
            return !introducesClause(thatAt: index, in: tokens)
        case "there":
            // "Who else was there?" refers back; "is there a meeting" does not.
            return next == nil
        case "one", "ones":
            return previous.map(oneSelectors.contains) ?? false
        default:
            return false
        }
    }

    /// An `it` that refers to nothing: weather ("does it rain a lot in
    /// Seattle"), and `it` standing in for a clause that follows ("is it safe
    /// to eat raw eggs", "how long does it take to fly to Tokyo", "is it true
    /// that the earth is flat", "what does it mean to be idempotent").
    ///
    /// The clause must say something of its own: "is it safe to eat?" and "how
    /// long does it take?" are still about the thing just discussed.
    private static func isDummyIt(at index: Int, in tokens: [String]) -> Bool {
        let rest = Array(tokens[(index + 1)...])

        // Weather: "it rains", "is it going to snow", "it is cold in Oslo".
        if let weather = rest.prefix(5).firstIndex(where: weatherWords.contains),
           rest[..<weather].allSatisfy(weatherLinkers.contains) {
            return true
        }
        // "is it cold in Oslo", "why does it get dark early in winter".
        if let temperature = rest.prefix(3).firstIndex(where: temperatureWords.contains),
           rest[..<temperature].allSatisfy(weatherLinkers.contains),
           rest[(temperature + 1)...].prefix(3).contains(where: weatherSettings.contains) {
            return true
        }
        // "why is it called Kubernetes": `it` is the name that follows.
        if let naming = rest.prefix(2).firstIndex(where: namingWords.contains),
           rest[..<naming].allSatisfy(predicateLinkers.contains),
           rest[(naming + 1)...].contains(where: isContentWord) {
            return true
        }
        // "Is GitHub Copilot worth it?": `it` is the subject named before.
        if index > 0, tokens[index - 1] == "worth", index == tokens.count - 1,
           tokens[..<(index - 1)].contains(where: isContentWord) {
            return true
        }
        // "Kubernetes autoscaler how it works", "Rust borrow checker why it
        // fails": `it` is the subject the question named just before the
        // question word. Not "I don't know how it works" or "Explain why it
        // failed", where nothing is named.
        if index >= 2, index + 1 < tokens.count, embeddedQuestionWords.contains(tokens[index - 1]),
           isContentWord(tokens[index - 2]), !requestVerbs.contains(tokens[index - 2]),
           !knowingWords.contains(tokens[index - 2]) {
            return true
        }
        // "is it worth it to learn Rust": the second `it` is the clause too.
        if index > 0, tokens[index - 1] == "worth",
           let infinitive = rest.prefix(2).firstIndex(of: "to"), infinitive + 2 < rest.count {
            return rest[(infinitive + 2)...].contains(where: isContentWord)
        }

        guard let predicate = rest.prefix(3).firstIndex(where: { !predicateLinkers.contains($0) }),
              dummyPredicates.contains(rest[predicate]) else {
            return false
        }
        let after = Array(rest[(predicate + 1)...])
        // "… to eat raw eggs": an infinitive with something after its verb.
        if let infinitive = after.prefix(3).firstIndex(of: "to"), infinitive + 2 < after.count {
            return after[(infinitive + 2)...].contains(where: isContentWord)
        }
        // "… true that the earth is flat".
        if after.first == "that" {
            return after.count >= 3
        }
        // "is it worth buying a house".
        return rest[predicate] == "worth" && after.contains(where: isContentWord)
    }

    /// "They told me X is Y", "They say X causes Y": `they` opens the
    /// question, a reporting verb follows, and the claim has a verb of its own.
    private static func isGenericThey(at index: Int, in tokens: [String]) -> Bool {
        guard index == 0, tokens.count > 3, genericReportingVerbs.contains(tokens[1]) else { return false }
        let claim = tokens[2...].drop(while: { ["me", "us", "that"].contains($0) })
        return claim.contains(where: isContentWord) && claim.contains(where: reportedClauseVerbs.contains)
    }

    private static let genericReportingVerbs: Set<String> = [
        "say", "said", "says", "told", "tell", "claim", "claimed", "reckon", "think", "thought",
    ]

    private static let reportedClauseVerbs: Set<String> = [
        "is", "are", "was", "were", "s", "re", "will", "can", "causes", "cause", "makes", "make",
    ]

    /// "the email that Sam sent", "did Sam say that the launch moved": `that`
    /// joins a clause to the words before it instead of pointing back.
    private static func introducesClause(thatAt index: Int, in tokens: [String]) -> Bool {
        guard index > 0, isContentWord(tokens[index - 1]) else { return false }
        let followsNounPhrase = (max(0, index - 3)..<(index - 1)).contains { determiners.contains(tokens[$0]) }
        let precedesSubject = index + 1 < tokens.count && clauseSubjects.contains(tokens[index + 1])
        return followsNounPhrase || precedesSubject
    }

    private static func isContentWord(_ token: String) -> Bool {
        token.count > 1 && !functionWords.contains(token) && !speakerWords.contains(token)
    }

    /// Open an embedded question: "… how it works".
    private static let embeddedQuestionWords: Set<String> = ["how", "why", "what", "where", "when"]

    /// Say what the speaker knows or wants about the clause, not name its
    /// subject: "not sure how it works", "remember why it failed".
    private static let knowingWords: Set<String> = [
        "know", "knows", "knew", "understand", "see", "wonder", "wondering", "sure", "idea", "clue",
        "remember", "forgot", "forget", "learn", "ask", "asked", "unclear", "confused", "curious",
        "figure", "care", "matter", "matters", "decide", "decided", "said", "says", "mentioned",
        "told", "wrote", "remind", "don", "dont", "didn", "doesn", "isn", "wasn", "out", "guess",
    ]

    /// Say nothing new about the topic: "And the passport itself?", "What
    /// about them instead?".
    private static let reflexives: Set<String> = [
        "itself", "themselves", "himself", "herself", "yourself", "myself", "ourselves",
        "instead", "though", "either", "anyway", "now",
    ]

    /// Words that only hand the turn over; ignored at the start of a question.
    private static let leadIns: Set<String> = [
        "and", "but", "so", "ok", "okay", "also", "well", "now", "oh", "hmm", "right",
        "great", "thanks", "please",
    ]

    /// Openers that ask for more of the same, matched at the start.
    private static let continuationOpeners = [
        "what about", "how about", "go on", "keep going", "continue",
    ]

    /// Requests for more of the same, matched anywhere.
    private static let continuationPhrases = ["what else", "anything else"]

    /// Requests for more that may name what they want more about. They
    /// continue the conversation unless that names a new topic.
    private static let topicTakingPhrases = [
        "tell me more", "say more", "explain more", "explain further", "more details",
        "more detail", "more about", "more on", "elaborate",
    ]

    /// `it` without a referent; these questions stand on their own.
    private static let selfContainedIdioms = [
        "what time is it", "what day is it", "what date is it",
        "how is it going", "how s it going",
    ]

    /// Words that carry no topic. A question made only of these is elliptical.
    static let functionWords: Set<String> = [
        "what", "when", "where", "who", "whom", "whose", "which", "why", "how",
        "is", "are", "was", "were", "be", "been", "do", "does", "did", "can", "could",
        "will", "would", "should", "shall", "may", "might", "must", "has", "have", "had",
        "it", "its", "that", "this", "these", "those", "they", "them", "their", "theirs",
        "he", "him", "his", "she", "her", "hers", "one", "ones", "there", "here",
        "a", "an", "the", "and", "or", "but", "so", "if", "of", "for", "to", "in", "on",
        "at", "by", "with", "about", "from", "than", "as", "since", "until",
        "much", "many", "more", "most", "else", "also", "too", "not", "no", "yes",
        "then", "again", "really", "exactly", "long", "often", "far", "soon", "old", "come",
        "please", "thanks", "s", "t", "re", "ve", "ll", "d", "m",
    ]

    /// The user and the assistant. Not topics, but a question about them
    /// ("what can you do") is not elliptical either.
    static let speakerWords: Set<String> = [
        "i", "me", "my", "mine", "we", "us", "our", "you", "your",
    ]

    /// What the user asks the assistant to do; not a topic.
    static let requestVerbs: Set<String> = [
        "summarize", "summarise", "explain", "define", "describe", "translate", "rewrite",
        "write", "teach", "tell", "show", "list", "give", "find", "check", "compare", "read",
    ]

    private static let determiners: Set<String> = ["the", "a", "an", "my", "our", "your"]

    /// Back-references that introduce a noun phrase: "his phone number".
    private static let referenceDeterminers: Set<String> = [
        "its", "their", "his", "her", "that", "this", "these", "those",
    ]

    /// Join a noun phrase to what it belongs to: "the status of it".
    private static let linkingPrepositions: Set<String> = [
        "of", "for", "about", "on", "from", "with", "to", "in", "at", "by",
    ]

    /// Subject pronouns that stand for one particular thing or person.
    private static let singularSubjects: Set<String> = ["it", "he", "she"]

    private static let clauseSubjects: Set<String> = [
        "the", "a", "an", "my", "our", "i", "we", "you", "he", "she", "they", "it", "there",
    ]

    /// Words that start a new clause after a noun phrase.
    private static let clauseBreaks: Set<String> = [
        "and", "but", "or", "so", "because", "if", "while", "whether",
        "is", "are", "was", "were", "does", "did", "can", "could", "will", "would", "should",
    ]

    private static let conjunctions: Set<String> = ["and", "but", "or", "because"]

    /// Open the clause after a topic phrase: "Rust ownership: is it …",
    /// "Tokyo in winter - what is it like".
    private static let topicClauseOpeners: Set<String> = [
        "is", "are", "was", "were", "does", "do", "did", "can", "will", "isn", "aren",
        "what", "how", "why", "where", "when", "who",
    ]

    /// Join the words of a topic phrase: "Tokyo in winter".
    private static let topicLinkers: Set<String> = ["in", "of", "for", "on", "at", "with", "the", "a", "an"]

    /// After these, a noun is the attribute asked for: "what time", "how many
    /// people".
    static let attributeQuestionWords: Set<String> = [
        "what", "which", "whose", "much", "many",
    ]

    private static let oneSelectors: Set<String> = [
        "which", "that", "this", "first", "second", "third", "last", "other", "same", "another",
    ]

    /// After `this`/`these`: the present moment or the Mac itself.
    private static let presentNouns: Set<String> = [
        "week", "weekend", "month", "year", "morning", "afternoon", "evening", "quarter",
        "summer", "winter", "spring", "fall", "autumn", "monday", "tuesday", "wednesday",
        "thursday", "friday", "saturday", "sunday", "mac", "macbook", "computer", "machine",
        "laptop", "device", "repo", "repository", "folder", "project", "app",
    ]

    private static let weatherWords: Set<String> = [
        "rain", "rains", "rained", "raining", "rainy", "snow", "snows", "snowed", "snowing",
        "snowy", "hail", "hails", "hailing", "sunny", "cloudy", "windy", "foggy", "stormy",
        "humid", "drizzle", "drizzling", "freezing",
    ]

    /// Weather only with a place or time after them: "is it cold in Oslo".
    private static let temperatureWords: Set<String> = ["cold", "hot", "warm", "cool", "dark", "light"]

    private static let weatherSettings: Set<String> = [
        "in", "outside", "today", "tomorrow", "tonight", "now", "during", "at",
        "winter", "summer", "night", "evening", "morning",
    ]

    /// `it` before these stands for the name that follows.
    private static let namingWords: Set<String> = ["called", "named", "spelled", "pronounced"]

    /// General-knowledge openers that ask the assistant to do something.
    private static let requestOpeners: Set<String> = ["explain", "define", "translate", "write", "teach me"]

    private static let demonstratives: Set<String> = ["that", "this", "those", "these"]

    /// Pronouns that stand for people.
    private static let personalPronouns: Set<String> = [
        "he", "him", "his", "she", "her", "hers", "they", "them", "their", "theirs",
    ]

    /// Often generic ("how do they make cheese").
    private static let pluralPronouns: Set<String> = ["they", "them", "their", "theirs"]

    /// Openers that may move to a new topic.
    private static let topicShiftOpeners = ["what about", "how about"]

    /// Dates and times: they narrow a topic, they do not change it.
    static let timeWords: Set<String> = [
        "today", "tomorrow", "tonight", "yesterday", "week", "weekend", "month", "year",
        "morning", "afternoon", "evening", "night", "next", "last", "earlier", "later",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "june", "july", "august", "september",
        "october", "november", "december", "time", "date", "day",
    ]

    /// Names of sources; a question that names one switches source, not topic.
    static let sourceWords: Set<String> = [
        "notes", "note", "mail", "email", "emails", "inbox", "calendar", "reminders",
        "reminder", "contacts", "contact", "messages", "message", "photos", "books",
        "files", "file", "folder", "documents", "repo", "repository", "browser",
        "bookmarks", "history",
    ]

    /// May stand between `it` and a weather word.
    private static let weatherLinkers: Set<String> = [
        "is", "s", "was", "be", "been", "will", "going", "to", "gonna", "ever", "always",
        "often", "usually", "still", "really", "so", "very", "too", "not", "t", "get", "gets",
        "getting", "start", "starts", "stop", "stops",
    ]

    /// May stand between `it` and the word that says what is true of the
    /// clause it stands for.
    private static let predicateLinkers: Set<String> = [
        "is", "s", "was", "be", "been", "not", "t", "really", "so", "too", "very", "ever",
        "always", "still", "even", "actually",
    ]

    /// Said of a clause, with `it` standing in for the clause: "it is safe
    /// to …", "it takes … to …", "it is true that …".
    private static let dummyPredicates: Set<String> = [
        "safe", "unsafe", "true", "false", "possible", "impossible", "ok", "okay", "fine",
        "legal", "illegal", "allowed", "worth", "worthwhile", "hard", "harder", "easy",
        "easier", "difficult", "normal", "common", "rare", "unusual", "weird", "strange",
        "bad", "good", "better", "best", "wrong", "right", "rude", "polite", "wise", "smart",
        "advisable", "acceptable", "appropriate", "dangerous", "harmful", "healthy",
        "unhealthy", "necessary", "important", "required", "mandatory", "useful", "helpful",
        "expensive", "cheap", "cheaper", "faster", "fun", "like",
        "mean", "means", "meant", "take", "takes", "took", "cost", "costs", "feel", "feels",
        "help", "helps", "hurt", "hurts", "matter", "matters", "pay", "pays", "make", "makes",
    ]
}
