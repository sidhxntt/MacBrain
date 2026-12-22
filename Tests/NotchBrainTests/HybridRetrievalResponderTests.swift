import Foundation
import Testing
@testable import NotchBrain

/// Hybrid retrieval and the relevance gate through the whole responder, over
/// an indexed corpus with vectors (handoff 6.4), and the leak and follow-up
/// cases collected from the Task 2 and 3 reviews.
struct HybridRetrievalResponderTests {
    // MARK: Corpus

    private static let aurora = HybridRetrievalFixture.Note(
        .appleNotes, "Aurora beta decision",
        "Riya owns the Aurora beta decision. The rollout starts Friday. PRIVATE-AURORA"
    )
    private static let kubernetes = HybridRetrievalFixture.Note(
        .appleNotes, "Cluster notes",
        "Our Kubernetes cluster runs staging pods for the platform team. PRIVATE-KUBE"
    )
    private static let radiator = HybridRetrievalFixture.Note(
        .appleNotes, "Radiator visit",
        "The property manager will service the radiator on Monday morning. PRIVATE-RADIATOR"
    )
    private static let winter = HybridRetrievalFixture.Note(
        .appleNotes, "Evening walks",
        "Sunset is at four, so it gets dark early in winter; walk before then. PRIVATE-WINTER"
    )
    private static let rust = HybridRetrievalFixture.Note(
        .appleNotes, "Learning list",
        "Learning Rust is worth it for the compiler checks, says Omar. PRIVATE-RUST"
    )

    private static let auroraQuestion = "Who owns the Aurora beta decision?"
    private static let auroraAnswer = "Riya owns it. [S1]"

    // MARK: Meaning rescues a keyword miss

    @Test("A personal question with no keyword match is answered from the note that means the same")
    func personalQuestionIsRescuedByMeaning() async throws {
        let fixture = try await HybridRetrievalFixture(notes: [Self.radiator, Self.kubernetes, Self.aurora])
        defer { fixture.removeTemporaryFiles() }
        let question = "What did my landlord say about the heating?"
        let keywords = await fixture.repository.searchLexicalEvidence(question)
        #expect(keywords.evidence.isEmpty, "No word of the question is in the note.")

        try await fixture.ask(question)

        let trace = try #require(fixture.traces.last)
        #expect(trace.evidence.map(\.item.documentTitle) == ["Radiator visit"])
        #expect(trace.gate?.semanticAccepted == true)
        #expect((trace.gate?.topCosine ?? 0) >= RetrievalConfiguration.standard.semanticAcceptanceThreshold)
        #expect(fixture.lastPromptText.contains("PRIVATE-RADIATOR"))
        #expect(!fixture.lastPromptText.contains("PRIVATE-KUBE"))
    }

    @Test("A source-scoped question with no keyword match is answered by meaning instead of 'not found'")
    func scopedQuestionIsRescuedByMeaning() async throws {
        let fixture = try await HybridRetrievalFixture(notes: [Self.radiator, Self.aurora])
        defer { fixture.removeTemporaryFiles() }

        let answer = try await fixture.ask("What do my notes say about the heating?")

        let trace = try #require(fixture.traces.last)
        #expect(trace.plan == .evidenceSearch(scope: [.appleNotes]))
        #expect(trace.terminal == "ready")
        #expect(trace.evidence.first?.item.documentTitle == "Radiator visit")
        #expect(!answer.contains("couldn't find matching material"))
    }

    @Test("A scoped question whose sources have no vectors yet says the index is still being prepared")
    func scopedQuestionWithoutVectorsIsNotReadAsNothingRelevant() async throws {
        var radiator = Self.radiator
        radiator.vector = []
        let fixture = try await HybridRetrievalFixture(notes: [radiator])
        defer { fixture.removeTemporaryFiles() }

        let answer = try await fixture.ask("What do my notes say about the heating?")

        let trace = try #require(fixture.traces.last)
        #expect(trace.terminal == "local-no-evidence")
        #expect(answer.hasPrefix("I couldn't find matching material in the selected connected sources."))
        #expect(answer.contains("still being prepared"))
        #expect(trace.gate?.semanticCoverageIncomplete == true)
    }

    @Test("The acceptance threshold sits between a paraphrase (0.70) and the same broad topic (0.50)")
    func thresholdSeparatesParaphraseFromBroadTopic() async throws {
        let question = "What did my landlord say about the heating?"
        for (cosine, accepted) in [(Float(0.82), true), (0.70, true), (0.50, false), (0.15, false)] {
            var note = Self.radiator
            note.vector = TopicEmbedder.atCosine(cosine)
            let fixture = try await HybridRetrievalFixture(
                notes: [note],
                queryVectors: [question: TopicEmbedder.axis0]
            )
            defer { fixture.removeTemporaryFiles() }

            try await fixture.ask(question)

            let trace = try #require(fixture.traces.last)
            #expect(!trace.evidence.isEmpty == accepted, "cosine \(cosine)")
            #expect(fixture.lastPromptText.contains("PRIVATE-RADIATOR") == accepted, "cosine \(cosine)")
        }
    }

    @Test("A general question close in meaning to a local note never embeds or reads it")
    func generalQuestionWithHighSimilarityStaysGeneral() async throws {
        let fixture = try await HybridRetrievalFixture(notes: [Self.kubernetes, Self.radiator])
        defer { fixture.removeTemporaryFiles() }
        // Same topic as the note by meaning (cosine ~1 under `TopicEmbedder`),
        // with no keyword in common and no personal word.
        for question in ["Tips for running containers in production", "What is Kubernetes?"] {
            let answer = try await fixture.ask(question)
            let trace = try #require(fixture.traces.last)
            #expect(trace.evidence.isEmpty, "\(question)")
            #expect(answer == "A general answer.", "\(question)")
            #expect(!fixture.lastPromptText.contains("PRIVATE-KUBE"), "\(question)")
        }
        #expect(fixture.provider.embeddingInputs.isEmpty, "A question meaning cannot accept is not embedded.")
        let similarity = cosine(
            TopicEmbedder.vector(for: "Tips for running containers in production"),
            TopicEmbedder.vector(for: Self.kubernetes.title + " " + Self.kubernetes.text)
        )
        #expect(similarity > 0.9, "The fixture is semantically close.")
    }

    @Test("Accepted keyword evidence is fused with vector candidates, keeping both raw scores")
    func acceptedKeywordEvidenceIsFusedWithVectorCandidates() async throws {
        let fixture = try await HybridRetrievalFixture(notes: [
            Self.aurora,
            .init(.appleNotes, "Rollout memo", "Beta rollout steps for Friday: canary first, then everyone."),
        ])
        defer { fixture.removeTemporaryFiles() }

        try await fixture.ask(Self.auroraQuestion)

        let trace = try #require(fixture.traces.last)
        #expect(trace.evidence.first?.item.documentTitle == "Aurora beta decision")
        #expect(trace.gate?.lexicalAccepted == true)
        #expect(trace.gate?.topLexicalScore ?? 0 > 0)
        #expect(trace.gate?.lexicalScorer == .bm25f)
        #expect(trace.gate?.topCosine != nil)
        #expect(fixture.provider.embeddingInputs.count == 1)
        #expect(fixture.provider.lastSystemPrompt?.contains("Retrieval confidence: sufficient") == true)
    }

    // MARK: Leak and follow-up cases

    @Test("1. 'What about Kubernetes?' after a cited answer is not merged with the earlier topic")
    func whatAboutANewTopicIsNotMerged() async throws {
        let fixture = try await HybridRetrievalFixture(
            notes: [Self.aurora, Self.kubernetes],
            answers: [Self.auroraAnswer]
        )
        defer { fixture.removeTemporaryFiles() }
        var history = [ChatMessage]()
        try await fixture.ask(Self.auroraQuestion, history: &history)
        #expect(try #require(history.last).groundingChunkIDs.isEmpty == false)

        let answer = try await fixture.ask("What about Kubernetes?", history: &history)

        let trace = try #require(fixture.traces.last)
        #expect(trace.evidence.isEmpty)
        #expect(trace.gate?.topicTieFailed == true)
        #expect(answer == "A general answer.")
        #expect(!fixture.lastPromptText.contains("PRIVATE-KUBE"))
        #expect(!fixture.lastPromptText.contains("PRIVATE-AURORA"))
        #expect(!fixture.lastPromptText.contains("Riya"))
    }

    @Test("1b. A changed topic does not keep the source the follow-up inherited")
    func whatAboutANewTopicLosesTheInheritedSource() async throws {
        let fixture = try await HybridRetrievalFixture(
            notes: [
                .init(.appleMail, "Invoice", "Harbor Plumbing invoice for 480 dollars, due on the last day of April."),
                .init(.appleMail, "Platform digest", "This week: Kubernetes upgrade notes for the platform. PRIVATE-MAIL-KUBE"),
            ],
            answers: ["It bills 480 dollars. [S1]"]
        )
        defer { fixture.removeTemporaryFiles() }
        var history = [ChatMessage]()
        try await fixture.ask("What does my email say about the Harbor Plumbing invoice?", history: &history)

        let answer = try await fixture.ask("What about Kubernetes?", history: &history)

        let trace = try #require(fixture.traces.last)
        #expect(trace.plan == .evidenceSearch(scope: [.appleMail]), "The planner sees a follow-up.")
        #expect(trace.gate?.topicTieFailed == true)
        #expect(trace.evidence.isEmpty)
        #expect(answer == "A general answer.")
        #expect(!fixture.lastPromptText.contains("PRIVATE-MAIL-KUBE"))
    }

    @Test("2. Contracted general-knowledge questions stay general in a fresh chat", arguments: [
        "What's Kubernetes and how does it work?",
        "Whats Kubernetes?",
        "What's a Kubernetes cluster?",
        "Who's behind Kubernetes?",
    ])
    func contractedPublicQuestionStaysGeneral(question: String) async throws {
        let fixture = try await HybridRetrievalFixture(notes: [Self.kubernetes, Self.aurora])
        defer { fixture.removeTemporaryFiles() }

        let answer = try await fixture.ask(question)

        let trace = try #require(fixture.traces.last)
        #expect(trace.evidence.isEmpty)
        #expect(answer == "A general answer.")
        #expect(!fixture.lastPromptText.contains("PRIVATE-KUBE"))
    }

    @Test("3. A dummy 'it' after a cited answer is not a follow-up and reads no local note", arguments: [
        "Why does it get dark early in winter?",
        "Why is it called Kubernetes?",
        "Is it worth it to learn Rust?",
    ])
    func dummyItIsNotAFollowUp(question: String) async throws {
        let fixture = try await HybridRetrievalFixture(
            notes: [Self.aurora, Self.kubernetes, Self.winter, Self.rust],
            answers: [Self.auroraAnswer]
        )
        defer { fixture.removeTemporaryFiles() }
        var history = [ChatMessage]()
        try await fixture.ask(Self.auroraQuestion, history: &history)

        let answer = try await fixture.ask(question, history: &history)

        #expect(FollowUpResolver().resolve(question: question, conversation: Array(history.dropLast(2))) == nil)
        let trace = try #require(fixture.traces.last)
        #expect(trace.evidence.isEmpty)
        #expect(answer == "A general answer.")
        for marker in ["PRIVATE-AURORA", "PRIVATE-KUBE", "PRIVATE-WINTER", "PRIVATE-RUST"] {
            #expect(!fixture.lastPromptText.contains(marker), "\(question) was sent \(marker)")
        }
    }

    @Test("4. A real follow-up in a general-knowledge form keeps the conversation's source", arguments: [
        "Explain that in simpler terms",
        "How do I contact him?",
        "Who is she meeting on Friday?",
        "What are they charging?",
    ])
    func publicFormFollowUpStaysAFollowUp(question: String) async throws {
        let fixture = try await HybridRetrievalFixture(
            notes: [
                .init(.appleNotes, "Harbor quote", """
                Dev from Harbor Plumbing quoted 480 dollars for the kitchen sink. Dev is on 555-0142. \
                Ana from the agency is meeting him on Friday. PRIVATE-HARBOR
                """),
                Self.kubernetes,
            ],
            answers: ["Dev quoted 480 dollars. [S1]"]
        )
        defer { fixture.removeTemporaryFiles() }
        var history = [ChatMessage]()
        let earlier = "What did Dev from Harbor Plumbing quote for the kitchen sink?"
        try await fixture.ask(earlier, history: &history)

        try await fixture.ask(question, history: &history)

        #expect(FollowUpResolver().continuesConversation(question, after: earlier))
        let trace = try #require(fixture.traces.last)
        #expect(trace.evidence.map(\.item.documentTitle).contains("Harbor quote"), "\(question)")
        #expect(fixture.lastPromptText.contains("PRIVATE-HARBOR"), "\(question)")
        #expect(!fixture.lastPromptText.contains("PRIVATE-KUBE"), "\(question)")
    }

    @Test("5. A pure back-reference keeps the earlier question's source")
    func backReferenceInheritsTheSource() async throws {
        let fixture = try await HybridRetrievalFixture(
            notes: [
                .init(.appleMail, "Invoice", "Harbor Plumbing invoice for 480 dollars, due on the last day of April."),
                .init(.appleNotes, "Invoice draft", "Invoice draft for the Harbor Plumbing job. PRIVATE-NOTE-INVOICE"),
            ],
            answers: ["It bills 480 dollars. [S1]"]
        )
        defer { fixture.removeTemporaryFiles() }
        var history = [ChatMessage]()
        try await fixture.ask("What does my email say about the Harbor Plumbing invoice?", history: &history)

        for question in ["What is it?", "How does it work?"] {
            var turn = history
            try await fixture.ask(question, history: &turn)
            let trace = try #require(fixture.traces.last)
            #expect(trace.plan == .evidenceSearch(scope: [.appleMail]), "\(question)")
            #expect(!fixture.lastPromptText.contains("PRIVATE-NOTE-INVOICE"), "\(question)")
        }
    }

    @Test("6. Thanks after a cited answer is casual, not an evidence dump", arguments: [
        "That's great, thanks", "Perfect, thank you so much", "Thanks, that helps", "Great, cheers",
    ])
    func acknowledgementIsCasual(question: String) async throws {
        let fixture = try await HybridRetrievalFixture(notes: [Self.aurora], answers: [Self.auroraAnswer])
        defer { fixture.removeTemporaryFiles() }
        var history = [ChatMessage]()
        try await fixture.ask(Self.auroraQuestion, history: &history)

        let answer = try await fixture.ask(question, history: &history)

        let trace = try #require(fixture.traces.last)
        #expect(trace.plan == .casual)
        #expect(trace.evidence.isEmpty)
        #expect(!answer.contains("Here is the matching local evidence"))
        #expect(!answer.contains("### Sources"))
    }

    @Test("7. The one new word of 'What about the bathroom?' is not drowned by the earlier question's words")
    func newWordOfAFollowUpIsSearchedOnItsOwn() async throws {
        let notes: [HybridRetrievalFixture.Note] = [
            .init(.appleNotes, "Kitchen sink repair", """
            The plumber will fix the kitchen sink. Kitchen sink parts are ordered, and the plumber \
            is coming Tuesday to fix the kitchen sink.
            """),
            .init(.appleNotes, "Kitchen remodel", """
            Kitchen sink and kitchen cabinets: the plumber quoted the kitchen sink fitting and is coming back.
            """),
            .init(.appleNotes, "Kitchen sink options", "Kitchen sink options: steel sink or stone sink for the kitchen."),
            .init(.appleNotes, "Visit list", "The plumber also checks the bathroom tap on Thursday. PRIVATE-BATHROOM"),
        ]
        let fixture = try await HybridRetrievalFixture(notes: notes, answers: ["Tuesday. [S1]"])
        defer { fixture.removeTemporaryFiles() }
        var history = [ChatMessage]()
        let earlier = "When is the plumber coming to fix the kitchen sink?"
        try await fixture.ask(earlier, history: &history)

        let merged = await fixture.repository.searchLexicalEvidence(earlier + "\nWhat about the bathroom?")
        #expect(merged.evidence.first?.sourceTitle != "Visit list", "Merged alone, the earlier words win.")

        try await fixture.ask("What about the bathroom?", history: &history)

        let trace = try #require(fixture.traces.last)
        #expect(trace.gate?.topicTieFailed == false)
        #expect(trace.evidence.first?.item.documentTitle == "Visit list")
        #expect(fixture.lastPromptText.contains("PRIVATE-BATHROOM"))
    }

    @Test("8. Words spread over different chunks do not add up to acceptance")
    func acceptanceIsJudgedPerChunk() async throws {
        let fixture = try await HybridRetrievalFixture(notes: [
            .init(.appleNotes, "Living room", "The sofa is blue and arrives in a crate. PRIVATE-SOFA"),
            .init(.appleNotes, "Study", "The lamp is broken and goes back to the shop. PRIVATE-LAMP"),
        ])
        defer { fixture.removeTemporaryFiles() }
        let question = "Did the sofa and lamp ship?"
        let pooled = await fixture.repository.searchLexicalEvidence(question)
        #expect(Set(pooled.evidence.map(\.sourceTitle)) == ["Living room", "Study"])

        try await fixture.ask(question)

        let trace = try #require(fixture.traces.last)
        #expect(trace.gate?.lexicalAccepted == false)
        #expect(trace.evidence.isEmpty)
        #expect(!fixture.lastPromptText.contains("PRIVATE-SOFA"))
    }

    @Test("9. Quoted copies of one mail do not fill the evidence")
    func quotedMailCopiesGiveWayToOtherDocuments() async throws {
        let original = """
        Lease renewal: the rent rises to 1,900 from June and the lease runs for another year. \
        Please sign the renewal by May 10 and send it back to the office. Thanks, Priya.
        """
        let fixture = try await HybridRetrievalFixture(notes: [
            .init(.appleMail, "Lease renewal", original),
            .init(.appleMail, "Re: Lease renewal", "Sounds good, I will sign it.\n> " + original),
            .init(.appleMail, "Re: Re: Lease renewal", "Signed and sent.\n> Sounds good, I will sign it.\n> " + original),
            .init(.appleMail, "Lease parking", "Lease parking: the renewal adds a parking space for 120 a month."),
        ])
        defer { fixture.removeTemporaryFiles() }

        try await fixture.ask("What did my landlord say about the lease renewal?")

        let titles = try #require(fixture.traces.last).evidence.map(\.item.documentTitle)
        #expect(titles.filter { $0.contains("Lease renewal") }.count == 1, "\(titles)")
        #expect(titles.contains("Lease parking"))
    }

    private func cosine(_ lhs: [Float], _ rhs: [Float]) -> Float {
        let dot = zip(lhs, rhs).reduce(0) { $0 + $1.0 * $1.1 }
        let norm = { (v: [Float]) in v.reduce(0) { $0 + $1 * $1 }.squareRoot() }
        return dot / (norm(lhs) * norm(rhs))
    }
}
