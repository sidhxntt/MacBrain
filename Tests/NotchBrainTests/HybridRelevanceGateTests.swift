import Foundation
import Testing
@testable import NotchBrain

/// Candidate union, rank fusion, raw scores, the relevance gate's rules and
/// graph expansion, below the responder.
///
/// Threshold fixtures (`RetrievalConfiguration`): cosines 0.82 (states the
/// fact asked for), 0.70 (paraphrase), 0.50 (same broad topic), 0.15
/// (unrelated). Acceptance 0.60, candidate floor 0.45, confident 0.72.
struct HybridRelevanceGateTests {
    // MARK: Fusion and raw scores

    @Test("Keyword and vector candidates are fused by rank, each keeping its raw score")
    func fusionKeepsRawScores() async throws {
        let store = try await Store()
        let keyword = try await store.insert("Launch decision", "The launch checklist requires citation validation.", vector: TopicEmbedder.atCosine(0.2))
        let meaning = try await store.insert("Grounding policy", "Answers must be supported by local evidence.", vector: TopicEmbedder.atCosine(0.82))
        let both = try await store.insert("Validation memo", "Citation validation is supported by evidence checks.", vector: TopicEmbedder.atCosine(0.70))

        let result = try await store.retriever(query: TopicEmbedder.axis0).search("citation validation", limit: 6)

        let byID = Dictionary(uniqueKeysWithValues: result.evidence.map { ($0.chunkID, $0) })
        #expect(result.evidence.first?.chunkID == both.id, "Found by both searches, it ranks first.")
        #expect(byID[keyword.id]?.signals.lexicalScore ?? 0 > 0)
        #expect(byID[keyword.id]?.signals.cosineSimilarity == nil, "Below the candidate floor, not a vector candidate.")
        #expect(abs((byID[meaning.id]?.signals.cosineSimilarity ?? 0) - 0.82) < 0.01)
        #expect(byID[meaning.id]?.signals.lexicalScore == nil)
        #expect(byID[both.id]?.signals.lexicalScorer == .bm25f)
        #expect(byID[both.id]?.signals.matchedAllTerms == true)
        let fused = try #require(byID[both.id]?.score)
        #expect(fused > (byID[keyword.id]?.score ?? 0) && fused > (byID[meaning.id]?.score ?? 0))
        let k = RetrievalConfiguration.standard.fusionRankConstant
        #expect(fused <= 2 / (k + 1) + 1e-12, "Reciprocal rank fusion: at most 1/(k+1) per list.")
        #expect(abs((result.topCosine ?? 0) - 0.82) < 0.01)
    }

    @Test("A vector match below the candidate floor is not a candidate")
    func unrelatedVectorMatchesAreNotCandidates() async throws {
        let store = try await Store()
        let unrelated = try await store.insert("Bird list", "Robins and wrens at the feeder.", vector: TopicEmbedder.atCosine(0.15))
        let broad = try await store.insert("Topic memo", "Nothing in common by keyword.", vector: TopicEmbedder.atCosine(0.50))

        let result = try await store.retriever(query: TopicEmbedder.axis0).search("heating schedule", limit: 6)

        #expect(!result.rankedCandidates.contains { $0.chunkID == unrelated.id })
        #expect(result.rankedCandidates.contains { $0.chunkID == broad.id })
        #expect(result.isLowConfidence, "0.50 is not a confident match.")
    }

    @Test("The confidence flag follows raw scores, not rank")
    func confidenceFollowsRawScores() async throws {
        let store = try await Store()
        _ = try await store.insert("Kitchen", "The kitchen tap drips.", vector: TopicEmbedder.atCosine(0.1))
        let weak = try await store.retriever(query: TopicEmbedder.axis0).search("kitchen sink plumber invoice due date", limit: 6)
        #expect(!weak.evidence.isEmpty)
        #expect(weak.isLowConfidence, "One of five terms, and no close vector: ranked first but not confident.")

        let strong = try await store.retriever(query: TopicEmbedder.axis0).search("kitchen tap", limit: 6)
        #expect(!strong.isLowConfidence, "Every term matched.")

        let close = try await Store()
        _ = try await close.insert("Memo", "Unrelated words entirely.", vector: TopicEmbedder.atCosine(0.82))
        let semantic = try await close.retriever(query: TopicEmbedder.axis0).search("heating schedule", limit: 6)
        #expect(!semantic.isLowConfidence, "A cosine of 0.82 is confident.")
    }

    @Test("Chunks with no vector yet are reported, so absence is not read as irrelevance")
    func missingVectorsAreReported() async throws {
        let store = try await Store()
        _ = try await store.insert("Memo", "Unrelated words entirely.", vector: nil)
        let result = try await store.retriever(query: TopicEmbedder.axis0)
            .search("heating schedule", limit: 6, sourceIDs: [store.source.id], reportsCoverage: true)
        #expect(result.semanticCoverageIncomplete)
        #expect(result.semanticSearch?.isComplete == true, "The vector search alone cannot see it.")

        let covered = try await Store()
        _ = try await covered.insert("Memo", "Unrelated words entirely.", vector: TopicEmbedder.atCosine(0.15))
        let complete = try await covered.retriever(query: TopicEmbedder.axis0)
            .search("heating schedule", limit: 6, sourceIDs: [covered.source.id], reportsCoverage: true)
        #expect(!complete.semanticCoverageIncomplete)
    }

    @Test("Graph expansion is off in ranking unless the configuration turns it on")
    func graphExpansionIsBehindAFlag() async throws {
        let store = try await Store()
        let seed = try await store.insert("Orbit plan", "ORBIT kickoff is on Monday.", vector: nil)
        let related = try await store.insert("Weekly sync", "Agenda for the weekly sync.", vector: nil)
        let entity = GraphEntity(sourceID: store.source.id, type: .topic, name: "ORBIT", confidence: 1)
        try await store.database.save(graph: GraphMutation(
            entities: [entity],
            mentions: [seed, related].map {
                GraphMention(entityID: entity.id, provenanceChunkID: $0.id, startOffset: 0, endOffset: 5, confidence: 1)
            }
        ))

        #expect(RetrievalConfiguration().graphExpansionEnabled == false)
        let off = try await store.retriever(query: TopicEmbedder.axis0).search("ORBIT kickoff", limit: 6)
        #expect(!off.rankedCandidates.contains { $0.chunkID == related.id })

        let on = try await store.retriever(
            query: TopicEmbedder.axis0,
            configuration: .init(graphExpansionEnabled: true)
        ).search("ORBIT kickoff", limit: 6)
        #expect(on.rankedCandidates.contains { $0.chunkID == related.id })
    }

    @Test("A near-duplicate chunk of another document gives its slot away")
    func nearDuplicatesAcrossDocumentsAreSuppressed() async throws {
        let store = try await Store()
        let body = "The quarterly budget review moved to Thursday at ten in the large meeting room, bring the spreadsheet."
        let original = try await store.insert("Budget review", body, vector: nil)
        let reply = try await store.insert("Re: Budget review", "Thanks. > " + body, vector: nil)
        let other = try await store.insert("Budget owners", "The budget review owner is Lena.", vector: nil)

        let result = try await store.retriever(query: TopicEmbedder.axis0).searchLexical("budget review", limit: 6)

        let ids = result.evidence.map(\.chunkID)
        #expect(ids.contains(original.id) != ids.contains(reply.id), "Only one copy is kept.")
        #expect(ids.contains(other.id))
        #expect(result.rankedCandidates.count == 3, "The trace still ranks every candidate.")
        #expect(HybridEvidenceRetriever.isContained(
            HybridEvidenceRetriever.shingles(of: body),
            in: HybridEvidenceRetriever.shingles(of: "Thanks. > " + body),
            threshold: 0.8
        ))
        let longer = "Thanks. > " + body + " Also, the venue changed to the third floor and lunch is at noon for everyone attending."
        #expect(!HybridEvidenceRetriever.isContained(
            HybridEvidenceRetriever.shingles(of: longer),
            in: HybridEvidenceRetriever.shingles(of: body),
            threshold: 0.8
        ), "A reply that adds a paragraph of its own is not a copy of the message it quotes.")
    }

    /// Task 8 fix round 5: with every vector equal (the eval preparation
    /// fixture) the vector order was arbitrary and moved fused ranks; and a
    /// reply that is mostly a quote was kept when the quoted message ranked
    /// first.
    @Test("Tied raw scores share a fused rank, and a mostly-quote reply is a copy whichever ranks first")
    func tiesShareARankAndQuotesAreCopiesEitherWay() {
        #expect(HybridEvidenceRetriever.sharedRanks([0.9, 0.9, 0.8, 0.8, 0.8, 0.1]) == [0, 0, 2, 2, 2, 5])
        #expect(HybridEvidenceRetriever.sharedRanks([1, 1, 1]) == [0, 0, 0])
        #expect(HybridEvidenceRetriever.sharedRanks([3, 2, 1]) == [0, 1, 2])
        #expect(HybridEvidenceRetriever.sharedRanks([]) == [])

        let body = "The quarterly budget review moved to Thursday at ten in the large meeting room, bring the spreadsheet."
        let message = HybridEvidenceRetriever.shingles(of: body)
        let reply = HybridEvidenceRetriever.shingles(of: "Signed and sent. > Sounds good, I will sign it. > " + body)
        #expect(HybridEvidenceRetriever.quotesMostly(reply, message, threshold: 0.8))
        #expect(!HybridEvidenceRetriever.quotesMostly(message, reply, threshold: 0.8))
        let answer = HybridEvidenceRetriever.shingles(of: "Can you send the report? > " + """
        Here is the report: revenue grew eleven percent, churn fell to two percent, the hiring plan adds four \
        engineers in March and the office move is scheduled for the second week of May after the audit.
        """)
        #expect(!HybridEvidenceRetriever.quotesMostly(answer, HybridEvidenceRetriever.shingles(of: "Can you send the report?"), threshold: 0.8),
                "A long answer to a short question it quotes is not a copy.")
    }

    @Test("A follow-up's new words, searched on their own, rank above the earlier question's words")
    func focusQueryRaisesTheNewWords() async throws {
        let store = try await Store()
        for index in 1...3 {
            _ = try await store.insert("Kitchen \(index)", "Kitchen sink plumber kitchen sink repair kitchen sink \(index).", vector: nil)
        }
        let bathroom = try await store.insert("Visit list", "The plumber checks the bathroom tap.", vector: nil)
        let query = "When is the plumber coming to fix the kitchen sink?\nWhat about the bathroom?"

        let plain = try await store.retriever(query: TopicEmbedder.axis0).searchLexical(query, limit: 6)
        let focused = try await store.retriever(query: TopicEmbedder.axis0).searchLexical(query, limit: 6, focusQuery: "bathroom")

        #expect(plain.evidence.first?.chunkID != bathroom.id)
        #expect(focused.evidence.first?.chunkID == bathroom.id)
    }

    // MARK: Gate rules

    @Test("Meaning accepts only at the threshold and only for a personal or scoped question")
    func semanticGateNeedsAPersonalOrScopedQuestion() {
        let policy = EvidenceAcceptancePolicy()
        func result(cosine: Double) -> EvidenceSearchResult {
            EvidenceSearchResult(evidence: [evidence("Memo", "Words", cosine: cosine)], isLowConfidence: false)
        }
        let personal = "What did my landlord say about the heating?"
        #expect(policy.evaluateSemantic(prompt: personal, scope: nil, result: result(cosine: 0.82)).accepted)
        #expect(policy.evaluateSemantic(prompt: personal, scope: nil, result: result(cosine: 0.70)).accepted)
        #expect(!policy.evaluateSemantic(prompt: personal, scope: nil, result: result(cosine: 0.50)).accepted)
        #expect(policy.evaluateSemantic(prompt: "Heating schedule", scope: [.appleNotes], result: result(cosine: 0.70)).accepted)
        for general in ["What is Kubernetes?", "Heating schedule", "How do I bleed a radiator?", "Why do we need sleep?"] {
            #expect(!policy.evaluateSemantic(prompt: general, scope: nil, result: result(cosine: 0.99)).accepted, "\(general)")
        }
    }

    @Test("Personal wording is recognised; generic 'I' and 'you' are not", arguments: [
        ("When is my dentist appointment?", true),
        ("What did I write about the boiler?", true),
        ("Have we paid the invoice?", true),
        ("What did Sam tell me?", true),
        ("Tell me about Kubernetes", false),
        ("Teach me recursion", false),
        ("What has Sam told me about the lease?", true),
        ("Do I have a meeting tomorrow?", true),
        ("Do I have to pay tax on crypto?", false),
        ("How do I reset a router?", false),
        ("Can I eat raw eggs?", false),
        ("I booked a table, when is it?", true),
        ("Why do we need sleep?", false),
    ])
    func personalWording(question: String, isPersonal: Bool) {
        #expect(EvidenceAcceptancePolicy.isPersonal(EvidenceAcceptancePolicy.canonicalTokens(question)) == isPersonal)
    }

    @Test("General-knowledge forms, contractions and dummy-it frames included", arguments: [
        "What's Kubernetes and how does it work?", "Whats Kubernetes?", "Who's the CEO of Apple?",
        "Why does it get dark early in winter?", "Is it worth it to learn Rust?",
        "Is it safe to eat raw eggs?", "Does it rain a lot in Seattle?", "What does UTF-8 mean?",
        "How much does it cost to rent a car?", "Who invented the telephone?",
    ])
    func publicForms(question: String) {
        #expect(EvidenceAcceptancePolicy.isPublicKnowledgeForm(question))
    }

    @Test("Questions about the user or a record are not general-knowledge forms", arguments: [
        "What is my dentist's phone number?", "What does the contract say about notice?",
        "Is it due on Friday?", "What's in my notes about Aurora?", "Why did the Aurora launch slip?",
        "Where is the spare key?",
    ])
    func notPublicForms(question: String) {
        #expect(!EvidenceAcceptancePolicy.isPublicKnowledgeForm(question))
    }

    @Test("A contraction does not open a path past the public-knowledge rule")
    func contractionIsRejected() {
        let lexical = EvidenceSearchResult(
            evidence: [evidence("Kubernetes handbook", "Kubernetes is a container orchestrator.")],
            isLowConfidence: false
        )
        for question in ["What's Kubernetes and how does it work?", "Whats Kubernetes?"] {
            #expect(!EvidenceAcceptancePolicy().evaluate(prompt: question, scope: nil, lexical: lexical).accepted)
        }
    }

    @Test("Acceptance is judged per chunk, never on words pooled across chunks")
    func acceptanceIsPerChunk() {
        let policy = EvidenceAcceptancePolicy()
        let spread = EvidenceSearchResult(evidence: [
            evidence("Living room", "The sofa is blue."),
            evidence("Study", "The lamp is broken."),
        ], isLowConfidence: false)
        let together = EvidenceSearchResult(evidence: [
            evidence("Living room", "The sofa and the lamp are blue."),
        ], isLowConfidence: false)
        #expect(!policy.evaluate(prompt: "Did my sofa and lamp ship?", scope: nil, lexical: spread).accepted)
        #expect(policy.evaluate(prompt: "Did my sofa and lamp ship?", scope: nil, lexical: together).accepted)
    }

    @Test("One long word alone activates local evidence only for a personal question or a title")
    func singleLongWordNeedsATitleOrAPersonalQuestion() {
        let policy = EvidenceAcceptancePolicy()
        let health = EvidenceSearchResult(
            evidence: [evidence("Health log", "Vitamin D dose 1000 IU.")],
            isLowConfidence: false
        )
        let titled = EvidenceSearchResult(
            evidence: [evidence("Vitamin plan", "Take it with breakfast.")],
            isLowConfidence: false
        )
        #expect(!policy.evaluate(prompt: "How much vitamin should adults take?", scope: nil, lexical: health).accepted)
        #expect(policy.evaluate(prompt: "How much vitamin did my doctor prescribe?", scope: nil, lexical: health).accepted)
        #expect(policy.evaluate(prompt: "When does the vitamin plan start?", scope: nil, lexical: titled).accepted)
    }

    @Test("A follow-up's new word is tied by a chunk that also holds the conversation's words")
    func topicTie() {
        let policy = EvidenceAcceptancePolicy()
        let earlier = ["When is the plumber coming to fix the kitchen sink?"]
        let tied = evidence("Visit list", "The plumber also checks the bathroom tap.")
        let untied = evidence("Kubernetes handbook", "Kubernetes is a container orchestrator.")
        let cited = evidence("Kitchen sink repair", "The plumber fixes the kitchen sink Tuesday.")
        #expect(policy.tiesNewTopic(newTerms: ["bathroom"], earlierQuestions: earlier, evidence: [tied], cited: [cited]))
        #expect(!policy.tiesNewTopic(newTerms: ["kubernetes"], earlierQuestions: earlier, evidence: [untied, cited], cited: [cited]))
        #expect(policy.tiesNewTopic(newTerms: [], earlierQuestions: earlier, evidence: [], cited: []))
    }

    @Test("Follow-up wording: dummy-it frames, people without antecedents, topic shifts")
    func followUpWording() {
        let resolver = FollowUpResolver()
        let earlier = "What did Dev from Harbor Plumbing quote for the kitchen sink?"
        for general in ["Why does it get dark early in winter?", "Why is it called Kubernetes?", "Is it worth it to learn Rust?"] {
            #expect(!resolver.continuesConversation(general, after: earlier), "\(general)")
        }
        for followUp in ["Explain that in simpler terms", "How do I contact him?", "Who is she meeting on Friday?", "What are they charging?", "Is it worth it?"] {
            #expect(resolver.continuesConversation(followUp, after: earlier), "\(followUp)")
        }
        let conversation = [
            ChatMessage(role: .user, text: earlier),
            ChatMessage(role: .assistant, text: "480 dollars. [S1]", groundingSourceIDs: ["S1"]),
        ]
        let shift = resolver.resolve(question: "What about the bathroom?", conversation: conversation)
        #expect(shift?.newContentTerms == ["bathroom"])
        #expect(shift?.shiftsTopic == true)
        #expect(resolver.resolve(question: "How about next week?", conversation: conversation)?.shiftsTopic == false)
        #expect(resolver.resolve(question: "What about in my notes?", conversation: conversation)?.shiftsTopic == false)
        #expect(resolver.resolve(question: "When is he coming?", conversation: conversation)?.shiftsTopic == false)
        // Bare phrases ask the same about something else: tied by evidence or treated as new.
        for fragment in ["And Kubernetes?", "Also the bathroom?", "Same for Docker?", "Kubernetes?"] {
            #expect(resolver.resolve(question: fragment, conversation: conversation)?.shiftsTopic == true, "\(fragment)")
        }
        #expect(resolver.resolve(question: "Tomorrow?", conversation: conversation)?.shiftsTopic == false)
        #expect(resolver.resolve(question: "And what is Kubernetes?", conversation: conversation) == nil)
    }

    // MARK: Fixtures

    private func evidence(_ title: String, _ excerpt: String, cosine: Double? = nil) -> RetrievalEvidence {
        RetrievalEvidence(
            citationID: "S1", chunkID: UUID(), sourceTitle: title, sourceType: "appleNotes",
            sourcePath: "", sourceDate: nil, excerpt: excerpt, startOffset: 0,
            endOffset: excerpt.utf16.count, pageNumber: nil, score: 1,
            signals: RetrievalSignals(cosineSimilarity: cosine)
        )
    }

    private struct Store {
        let database: NotchBrainDatabase
        let source = StoredSource(kind: "appleNotes", displayName: "Notes")

        init() async throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            database = try NotchBrainDatabase(url: directory.appendingPathComponent("gate.sqlite"))
            try await database.save(source: source)
        }

        func insert(_ title: String, _ text: String, vector: [Float]?) async throws -> StoredChunk {
            let document = StoredDocument(
                sourceID: source.id, externalID: UUID().uuidString, title: title, text: text,
                sourceLabel: source.displayName, modifiedAt: .now
            )
            let chunk = StoredChunk(documentID: document.id, sourceID: source.id, text: text, startOffset: 0, endOffset: text.utf16.count)
            let embeddings = vector.map {
                [StoredEmbedding(chunkID: chunk.id, vector: $0, indexIdentifier: EmbeddingIndex.currentIdentifier(embeddingModel: HybridRetrievalFixture.embeddingModel))]
            } ?? []
            try await database.replace(document: document, chunks: [chunk], embeddings: embeddings)
            return chunk
        }

        func retriever(query: [Float], configuration: RetrievalConfiguration = .init()) -> HybridEvidenceRetriever {
            HybridEvidenceRetriever(
                database: database,
                provider: HybridProbeProvider(answers: [], queryVectors: [:], fixedQueryVector: query),
                embeddingModel: HybridRetrievalFixture.embeddingModel,
                configuration: configuration
            )
        }
    }
}
