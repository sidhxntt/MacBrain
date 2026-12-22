import Foundation
import Testing
@testable import NotchBrain

/// Questions about the user's own data that do not say "my" still reach
/// their local evidence (Task 8 review, finding 3), without reopening any
/// public phrasing (`PublicQuestionLeakBarrageTests`).
struct PersonalRoutingTests {
    typealias Note = HybridRetrievalFixture.Note

    static let corpus: [Note] = [
        .init(.appleNotes, "Aurora launch", "The Aurora launch is delayed to March because the vendor slipped the firmware. PRIV-AURORA"),
        .init(.appleNotes, "Venue planning", "Riya said the venue in Indiranagar is booked for forty people. PRIV-VENUE"),
        .init(.calendar, "Dentist appointment", "Dentist appointment with Dr Mehta on Thursday at four. PRIV-DENTIST"),
        .init(.appleMail, "Invoice 2231", "Karan sent the invoice from Brightline Studio for the logo work. PRIV-INVOICE",
              metadata: ["sender": "Karan Mehra"]),
        .init(.appleNotes, "Home network", "Home wifi password is tulip river eighty eight. PRIV-WIFI"),
        .init(.appleNotes, "Q3 plan", "Q3 plan: hire two engineers and ship the Zephyr dashboard. PRIV-Q3"),
        .init(.appleNotes, "Tokyo trip", "The flight to Tokyo departs at 22:40 from Terminal 3, the flight takes 14 hours. PRIV-TOKYO"),
        .init(.appleNotes, "Zephyr budget", "The Zephyr project budget is 40k for the quarter. PRIV-ZEPHYR"),
        .init(.appleNotes, "Spare key", "The spare key is under the blue planter by the back door. PRIV-KEY"),
        .init(.appleNotes, "Plumber", "The plumber charged 480 for the kitchen sink. PRIV-PLUMBER"),
        .init(.contacts, "Riya Sharma", "Riya Sharma, product lead, phone 555 0199. PRIV-RIYA"),
        .init(.appleNotes, "Offsite", "We are moving the offsite to Goa because the Coorg resort cancelled. PRIV-OFFSITE"),
        .init(.appleNotes, "Lease", "The lease says pets are allowed with a deposit. PRIV-LEASE"),
        .init(.appleNotes, "COVID notes", "COVID-19 booster done in October, mild fever. PRIV-COVID"),
        .init(.appleNotes, "Kubernetes notes", "Kubernetes cluster for staging, pods restart nightly. PRIV-KUBE"),
        .init(.appleNotes, "Japan visa", "Japan visa: apply at VFS by May. PRIV-VISA"),
        .init(.appleNotes, "Sky paint", "Sky blue paint for the bedroom, two litres. PRIV-SKY"),
        .init(.appleNotes, "Physics reading", "Speed of light notes from the physics course. PRIV-LIGHT"),
    ]

    /// The reviewer's 20 personal phrasings without "my", and the note each
    /// one is about.
    static let personalQuestions: [(question: String, title: String, marker: String)] = [
        ("Why is the Aurora launch delayed?", "Aurora launch", "PRIV-AURORA"),
        ("What did Riya say about the venue?", "Venue planning", "PRIV-VENUE"),
        ("When is the dentist?", "Dentist appointment", "PRIV-DENTIST"),
        ("Who sent the invoice?", "Invoice 2231", "PRIV-INVOICE"),
        ("What's the wifi password?", "Home network", "PRIV-WIFI"),
        ("What is the wifi password?", "Home network", "PRIV-WIFI"),
        ("Notes about the Q3 plan", "Q3 plan", "PRIV-Q3"),
        ("the flight to Tokyo", "Tokyo trip", "PRIV-TOKYO"),
        ("What is the Zephyr project budget?", "Zephyr budget", "PRIV-ZEPHYR"),
        ("What's the Zephyr budget?", "Zephyr budget", "PRIV-ZEPHYR"),
        ("Where is the spare key?", "Spare key", "PRIV-KEY"),
        ("How much did the plumber charge?", "Plumber", "PRIV-PLUMBER"),
        ("Who is Riya?", "Riya Sharma", "PRIV-RIYA"),
        ("What's Riya's phone number?", "Riya Sharma", "PRIV-RIYA"),
        ("Why are we moving the offsite?", "Offsite", "PRIV-OFFSITE"),
        ("What does the lease say about pets?", "Lease", "PRIV-LEASE"),
        ("Is the Aurora launch delayed?", "Aurora launch", "PRIV-AURORA"),
        ("Aurora launch status", "Aurora launch", "PRIV-AURORA"),
        ("When does the flight to Tokyo leave?", "Tokyo trip", "PRIV-TOKYO"),
        // No keyword in common with the note: found by meaning, which the
        // known person (a contact) allows.
        ("What did Riya mention about the hall?", "Venue planning", "PRIV-VENUE"),
    ]

    @Test("Each of the 20 probed personal phrasings without 'my' reaches its note")
    func personalPhrasingsRouteLocally() async throws {
        let venue = Self.corpus[1]
        let fixture = try await HybridRetrievalFixture(
            notes: Self.corpus,
            queryVectors: ["What did Riya mention about the hall?": TopicEmbedder.vector(for: venue.title + " " + venue.text)]
        )
        defer { fixture.removeTemporaryFiles() }
        #expect(Self.personalQuestions.count == 20)

        for item in Self.personalQuestions {
            try await fixture.ask(item.question)
            let trace = try #require(fixture.traces.last)
            #expect(trace.evidence.map(\.item.documentTitle).contains(item.title), "\(item.question): \(trace.evidence.map(\.item.documentTitle)) \(trace.gate?.lexicalReason ?? "")")
            #expect(fixture.lastPromptText.contains(item.marker), "\(item.question)")
        }
    }

    @Test("General questions over the same corpus stay general", arguments: [
        "What is Kubernetes?", "Why is the sky blue?", "What is the speed of light?",
        "Who is the CEO of Apple?", "Why is Kubernetes so popular?", "Best time to visit Japan in spring?",
        "Tokyo flight length", "What is the Kubernetes cluster?", "What's a Kubernetes pod?", "Why do people use Docker?", "Explain Rust ownership",
        "What is the capital of Japan?",
        // "Me" after a request verb is the assistant's (re-review 3, B).
        "Find me the best time to visit Japan", "Can you write me a haiku about photosynthesis?",
        "Recommend me a good Kubernetes book", "Suggest me some Japan visa tips",
    ])
    func generalQuestionsStayGeneral(question: String) async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.corpus)
        defer { fixture.removeTemporaryFiles() }

        let answer = try await fixture.ask(question)

        #expect(try #require(fixture.traces.last).evidence.isEmpty)
        #expect(!fixture.lastPromptText.contains("PRIV-"))
        #expect(answer == "A general answer.")
    }

    @Test("A general question accepted by its identifier reads only the chunks holding it, unenriched")
    func identifierInAGeneralQuestionReadsOnlyItsChunks() async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.corpus)
        defer { fixture.removeTemporaryFiles() }

        try await fixture.ask("What is COVID-19?")

        let trace = try #require(fixture.traces.last)
        #expect(trace.evidence.map(\.item.documentTitle) == ["COVID notes"])
        #expect(fixture.provider.embeddingInputs.isEmpty)
    }

    @Test("Personal wording without 'my' is recognised", arguments: [
        "Did Karan send me the invoice?", "Did Riya email me?", "Am I free on Friday?",
        "Where am I staying in Tokyo?", "What did Sam tell me?", "Are we meeting Riya tomorrow?",
        "Is our rent due?", "Who emailed me yesterday?", "What do I owe Karan?", "When do I fly to Tokyo?",
        "Where are we staying in Lisbon?", "Can you remind me what Riya said?", "Did I pay the plumber?",
        "Why are we moving the offsite?", "We're meeting at noon, right?",
    ])
    func personalWording(question: String) {
        #expect(EvidenceAcceptancePolicy.isPersonal(EvidenceAcceptancePolicy.canonicalTokens(question)))
    }

    @Test("Private attributes exempt a question from the general-knowledge form", arguments: [
        ("What's the wifi password?", false), ("What is the gate for the Lisbon flight?", false),
        ("What is the booking reference?", false), ("What is a strong password?", true),
        ("What is an appointment?", true),
    ])
    func privateAttributes(question: String, isPublic: Bool) {
        #expect(EvidenceAcceptancePolicy.isPublicKnowledgeForm(question) == isPublic)
    }

    @Test("A paraphrased Messages lookup without 'my' gets its evidence back")
    func messagesLookupWithoutMy() async throws {
        let chat = Note(
            .messages, "Arjun Rao",
            "Arjun: the beach villa near Baga is booked for the trip, check-in on the 14th. PRIV-ARJUN",
            metadata: ["chatName": "Arjun Rao", "participants": "Arjun Rao", "senderOrHandle": "Arjun Rao"]
        )
        let fixture = try await HybridRetrievalFixture(
            notes: [chat, Self.corpus[1], Self.corpus[14]],
            queryVectors: ["What did Arjun say about where to stay?": TopicEmbedder.vector(for: chat.title + " " + chat.text)]
        )
        defer { fixture.removeTemporaryFiles() }

        // A general-knowledge opener, overridden by a person the messages know.
        try await fixture.ask("What's the place Arjun picked for the trip?")
        #expect(try #require(fixture.traces.last).evidence.map(\.item.documentTitle).contains("Arjun Rao"))
        #expect(fixture.lastPromptText.contains("PRIV-ARJUN"))

        // No keyword beyond the name: found by meaning, which the person allows.
        try await fixture.ask("What did Arjun say about where to stay?")
        #expect(try #require(fixture.traces.last).evidence.map(\.item.documentTitle).contains("Arjun Rao"))
    }

    @Test("A personal question asked while vectors are still being built says so instead of answering generally")
    func personalQuestionDuringBackfillIsNotAnsweredGenerally() async throws {
        var radiator = Note(.appleNotes, "Radiator visit", "The property manager will service the radiator on Monday morning.")
        radiator.vector = []
        let fixture = try await HybridRetrievalFixture(notes: [radiator])
        defer { fixture.removeTemporaryFiles() }

        let answer = try await fixture.ask("What did my landlord say about the heating?")

        let trace = try #require(fixture.traces.last)
        #expect(trace.terminal == "local-no-evidence")
        #expect(answer == StreamingChatResponder.personalQuestionWhileIndexingMessage)
        #expect(trace.gate?.semanticCoverageIncomplete == true)
    }

    @Test("A coverage check that fails is read as incomplete coverage")
    func failedCoverageCheckIsIncomplete() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try NotchBrainDatabase(url: directory.appendingPathComponent("coverage.sqlite"))
        let source = StoredSource(kind: "appleNotes", displayName: "Notes")
        try await database.save(source: source)
        let retriever = HybridEvidenceRetriever(
            database: database,
            provider: HybridProbeProvider(answers: [], queryVectors: [:], fixedQueryVector: TopicEmbedder.axis0),
            embeddingModel: HybridRetrievalFixture.embeddingModel
        )

        let result = try await retriever.search(
            "heating schedule", sourceIDs: [source.id], reportsCoverage: true,
            missingVectors: { _ in throw CocoaError(.fileReadUnknown) }
        )

        #expect(result.semanticCoverageIncomplete)
    }

    @Test("Accepted keyword evidence for a non-personal question takes in no merely related chunk")
    func broadVectorChunksDoNotRideAlongForAGeneralWording() async throws {
        let question = "Who owns the Aurora beta decision?"
        let fixture = try await HybridRetrievalFixture(
            notes: [
                .init(.appleNotes, "Aurora beta decision", "Riya owns the Aurora beta decision. PRIV-OWNER",
                      vector: TopicEmbedder.atCosine(0.82)),
                .init(.appleNotes, "Garden", "Tomatoes need staking this week. PRIV-BROAD",
                      vector: TopicEmbedder.atCosine(0.50)),
            ],
            queryVectors: [question: TopicEmbedder.axis0]
        )
        defer { fixture.removeTemporaryFiles() }

        try await fixture.ask(question)

        let trace = try #require(fixture.traces.last)
        #expect(trace.candidates.map(\.documentTitle).contains("Garden"), "The vector search did rank it.")
        #expect(trace.evidence.map(\.item.documentTitle) == ["Aurora beta decision"])
        #expect(!fixture.lastPromptText.contains("PRIV-BROAD"))
    }

    // MARK: Fix round 2

    static let recordCorpus: [Note] = [
        .init(.appleNotes, "Aurora beta decision", "Riya owns the Aurora beta decision. PRIV-A"),
        .init(.appleNotes, "Packing list", "Beach trip packing: sunscreen, towels, snorkel. PRIV-PACK"),
        .init(.appleNotes, "Lasagna recipe", "Lasagna: bake 45 minutes at 180, ricotta layer. PRIV-LAS"),
        .init(.appleNotes, "Router reset", "How to reset the router: hold the button for ten seconds. PRIV-ROUTER"),
        .init(.appleNotes, "Book club", "Book club reads The Overstory next; meets at Maya's. PRIV-BOOK"),
        .init(.reminders, "Call the bank about the card", "Call the bank about the card. PRIV-BANK", metadata: ["list": "Errands", "completed": "false"]),
        .init(.reminders, "Buy printer ink", "Buy printer ink. PRIV-INK", metadata: ["list": "Errands", "completed": "false"]),
        .init(.reminders, "Renew passport", "Renew passport. PRIV-PASSPORT", metadata: ["list": "Admin", "completed": "false"]),
    ]

    @Test("A reminder asked about by the due date it does not have is found", arguments: [
        ("When is printer ink due?", "PRIV-INK"), ("Printer ink due date?", "PRIV-INK"),
        ("When is passport renewal due?", "PRIV-PASSPORT"), ("Bank card call deadline?", "PRIV-BANK"),
        ("Is calling the bank due this week?", "PRIV-BANK"), ("What's the reminder about the bank?", "PRIV-BANK"),
        ("When should I buy printer ink?", "PRIV-INK"), ("What's left to do for the passport?", "PRIV-PASSPORT"),
    ])
    func reminderWithoutDueDate(question: String, marker: String) async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.recordCorpus)
        defer { fixture.removeTemporaryFiles() }

        try await fixture.ask(question)

        #expect(fixture.lastPromptText.contains(marker), "\(question): \(fixture.traces.last?.gate?.lexicalReason ?? "")")
    }

    @Test("A question naming another note right after a cited answer reads that note", arguments: [
        ("What about the packing list?", "PRIV-PACK"), ("What's on the packing list?", "PRIV-PACK"),
        ("And the lasagna recipe?", "PRIV-LAS"), ("What's the lasagna recipe?", "PRIV-LAS"),
        ("How to reset the router?", "PRIV-ROUTER"), ("What's in the book club note?", "PRIV-BOOK"),
    ])
    func noteNamedAfterACitedAnswer(question: String, marker: String) async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.recordCorpus, answers: ["Riya owns it. [S1]"])
        defer { fixture.removeTemporaryFiles() }
        var history = [ChatMessage]()
        try await fixture.ask("Who owns the Aurora beta decision?", history: &history)

        try await fixture.ask(question, history: &history)

        #expect(fixture.lastPromptText.contains(marker), "\(question): \(fixture.traces.last?.gate?.lexicalReason ?? "")")
    }

    @Test("A known person replying is personal; a named plan's cost is local")
    func knownPersonAndNamedPlan() async throws {
        #expect(EvidenceAcceptancePolicy.isPersonal(EvidenceAcceptancePolicy.canonicalTokens("Has Karan replied?")))
        let fixture = try await HybridRetrievalFixture(notes: Self.corpus)
        defer { fixture.removeTemporaryFiles() }
        try await fixture.ask("What does the Aurora plan cost?")
        #expect(try #require(fixture.traces.last).evidence.map(\.item.documentTitle).contains("Aurora launch"))
    }

    @Test("While vectors are built, a lookup gets the caveat and a request goes to the model with a note")
    func backfillCaveatOnlyForLookups() async throws {
        let pending = Self.corpus.map { note -> Note in
            var note = note
            note.vector = []
            return note
        }
        let fixture = try await HybridRetrievalFixture(notes: pending)
        defer { fixture.removeTemporaryFiles() }

        for request in [
            "Write a birthday message for my mom", "Help me plan my week", "What should I cook for my kids?",
            "Can you check my grammar: I has a apple", "Translate my sentence to French: good morning",
        ] {
            let answer = try await fixture.ask(request)
            let trace = try #require(fixture.traces.last)
            #expect(trace.terminal == "ready", "\(request)")
            #expect(answer != StreamingChatResponder.personalQuestionWhileIndexingMessage, "\(request)")
            if trace.evidence.isEmpty, trace.gate?.semanticCoverageIncomplete == true {
                #expect(fixture.provider.lastSystemPrompt?.contains(StreamingChatResponder.incompleteLocalSearchNote) == true, "\(request)")
            }
        }

        let answer = try await fixture.ask("What did my landlord say about the heating?")
        #expect(answer == StreamingChatResponder.personalQuestionWhileIndexingMessage)
    }

    @Test("Set-aside chunks and finished passes are not 'not indexed yet'; an open embedding job is")
    func missingVectorsMeansStillBeingEmbedded() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try NotchBrainDatabase(url: directory.appendingPathComponent("gaps.sqlite"))
        let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: HybridRetrievalFixture.embeddingModel)
        let source = StoredSource(kind: "appleNotes", displayName: "Notes")
        try await database.save(source: source)
        func insert(_ text: String, vector: [Float]?) async throws -> StoredChunk {
            let document = StoredDocument(sourceID: source.id, externalID: UUID().uuidString, title: text, text: text, sourceLabel: "Notes")
            let chunk = StoredChunk(documentID: document.id, sourceID: source.id, text: text, startOffset: 0, endOffset: text.utf16.count)
            try await database.replace(
                document: document, chunks: [chunk],
                embeddings: vector.map { [StoredEmbedding(chunkID: chunk.id, vector: $0, indexIdentifier: identifier)] } ?? []
            )
            return chunk
        }

        let missing = try await insert("No vector yet", vector: nil)
        #expect(try await database.sourceIDsMissingVectors(indexIdentifier: identifier, sourceIDs: [source.id]) == [source.id],
                "Nothing embedded yet: the initial backfill.")

        _ = try await insert("Embedded", vector: [1, 0])
        #expect(try await database.sourceIDsMissingVectors(indexIdentifier: identifier, sourceIDs: [source.id]).isEmpty,
                "Some vectors and no open job: the last pass finished.")

        try await database.save(job: IndexingJob(sourceID: source.id, kind: .embedding))
        #expect(try await database.sourceIDsMissingVectors(indexIdentifier: identifier, sourceIDs: [source.id]) == [source.id],
                "An open embedding job is still filling the gap.")

        _ = try await database.recordEmbeddingFailure(
            chunkID: missing.id, indexIdentifier: identifier, category: "test",
            initialRetryDelay: 3_600, maximumRetryDelay: 3_600
        )
        #expect(try await database.sourceIDsMissingVectors(indexIdentifier: identifier, sourceIDs: [source.id]).isEmpty,
                "A chunk the model could not embed is set aside, not pending.")
    }

    // MARK: Fix round 3

    @Test("'Me' after a request to the assistant is not the user's record", arguments: [
        "Recommend me a good sourdough bread recipe", "Find me the best time to visit Japan",
        "Suggest me some Rust ownership examples", "Can you write me a haiku about photosynthesis?",
        "Make me a study plan", "Could you get me a list of tips?", "Tell me about Kubernetes",
        "What can you tell me about Rust?", "Will it make me sleepy?", "Send me a summary of Kubernetes",
    ])
    func meInARequestIsNotPersonal(question: String) {
        #expect(!EvidenceAcceptancePolicy.isPersonal(EvidenceAcceptancePolicy.canonicalTokens(question)))
    }

    @Test("'Me' on the receiving end of a record is personal", arguments: [
        "Did Riya recommend me a place?", "Has Karan paid us?", "Riya told me the venue is booked",
        "Does Karan owe me money?", "What did they send me?", "Who texted me last night?",
        "Remind me what Riya said", "Will Riya call me back?",
    ])
    func meAsARecordObjectIsPersonal(question: String) {
        #expect(EvidenceAcceptancePolicy.isPersonal(EvidenceAcceptancePolicy.canonicalTokens(question)))
    }

    @Test("A record named in a general-knowledge form still reads its note", arguments: [
        ("What is the packing list?", "PRIV-PACK"), ("Explain the lasagna recipe", "PRIV-LAS"),
        ("Tell me about the book club note", "PRIV-BOOK"), ("What's on the packing list?", "PRIV-PACK"),
        ("What is the reminder about the bank?", "PRIV-BANK"),
    ])
    func recordNamedInAPublicForm(question: String, marker: String) async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.recordCorpus)
        defer { fixture.removeTemporaryFiles() }

        try await fixture.ask(question)

        #expect(fixture.lastPromptText.contains(marker), "\(question): \(fixture.traces.last?.gate?.lexicalReason ?? "")")
    }

    @Test("A definition that repeats a topic note's title is general", arguments: [
        "What is Rust ownership?", "Explain Kubernetes pods", "What are Kubernetes pods?",
        "What is sourdough bread?", "Define compound interest", "What's compound interest?",
        "Tell me about Rust ownership", "What is the Kubernetes cluster?", "what is the kubernetes cluster",
        "Is Rust ownership hard?", "Kubernetes cluster setup guide",
    ])
    func definitionRepeatingATopicTitleIsGeneral(question: String) async throws {
        let fixture = try await HybridRetrievalFixture(notes: [
            .init(.appleNotes, "Rust ownership", "Rust ownership: one owner per value. PRIV-T1"),
            .init(.appleNotes, "Kubernetes pods", "Kubernetes pods restart nightly. PRIV-T2"),
            .init(.appleNotes, "Sourdough bread", "Sourdough bread starter fed twice a day. PRIV-T3"),
            .init(.appleNotes, "Compound interest", "Compound interest on savings, monthly. PRIV-T4"),
            .init(.appleNotes, "Kubernetes cluster", "Kubernetes cluster has three nodes. PRIV-T5"),
        ])
        defer { fixture.removeTemporaryFiles() }

        let answer = try await fixture.ask(question)

        #expect(try #require(fixture.traces.last).evidence.isEmpty, "\(question)")
        #expect(!fixture.lastPromptText.contains("PRIV-"), "\(question)")
        #expect(answer == "A general answer.")
    }

    @Test("A personal question about a named person reads the chunk that names them, not another contact")
    func namedPersonIsGroundedOnTheChunkNamingThem() async throws {
        let notes = Self.corpus.map { note -> Note in
            // Karan appears only in the body: no sender metadata.
            note.title == "Invoice 2231" ? Note(.appleMail, note.title, note.text) : note
        }
        let fixture = try await HybridRetrievalFixture(notes: notes)
        defer { fixture.removeTemporaryFiles() }

        try await fixture.ask("What did Karan send?")

        let titles = try #require(fixture.traces.last).evidence.map(\.item.documentTitle)
        #expect(titles.contains("Invoice 2231"), "\(titles)")
        #expect(!titles.contains("Riya Sharma"), "\(titles)")
        #expect(!fixture.lastPromptText.contains("PRIV-RIYA"))
    }

    @Test("The barrage's request, topic-title and fresh phrasings stay general over the gate corpus too")
    func barragePhrasingsStayGeneralOverTheGateCorpus() async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.corpus)
        defer { fixture.removeTemporaryFiles() }
        let questions = PublicQuestionLeakBarrageTests.genericPersonQuestions
            + PublicQuestionLeakBarrageTests.topicTitleQuestions
            + PublicQuestionLeakBarrageTests.freshPhrasings
            + PublicQuestionLeakBarrageTests.serviceNameQuestions
            + PublicQuestionLeakBarrageTests.round4Paraphrases

        var leaks = [String]()
        for question in questions {
            try await fixture.ask(question)
            let trace = try #require(fixture.traces.last)
            if !trace.evidence.isEmpty || fixture.lastPromptText.contains("PRIV-") { leaks.append(question) }
        }
        #expect(leaks.isEmpty, "\(leaks.count) of \(questions.count) leaked: \(leaks)")
    }

    // MARK: Fix round 4

    @Test("A definition embedded in a request or put after its subject reads as a public opener", arguments: [
        ("Can you tell me what Rust ownership is?", "what is rust ownership"),
        ("Could you tell me what Kubernetes pods are?", "what are kubernetes pods"),
        ("Do you know what sourdough bread is?", "what is sourdough bread"),
        ("Rust ownership - what is it?", "what is rust ownership"),
        ("Compound interest: how does it work?", "how does compound interest work"),
        ("Do you know how Docker images work?", "how does docker images work"),
    ])
    func embeddedDefinitionIsPublic(question: String, direct: String) {
        let form = QuestionForm(question)
        #expect(form.tokens.joined(separator: " ") == direct)
        #expect(form.isPublic, "\(question)")
    }

    @Test("A general claim reported by an indefinite someone is not the user's record", arguments: [
        "Someone told me Kubernetes pods are deprecated, true?", "People told me sourdough bread is healthier, is it?",
        "A friend sent me a sourdough bread recipe, is 75 percent hydration too wet?",
        "My friend said Kubernetes pods are dead, is that true?", "I heard sourdough bread is easier to digest, true?",
        "They told me sourdough bread is gluten free, really?",
    ])
    func reportedClaimIsNotPersonal(question: String) {
        #expect(!EvidenceAcceptancePolicy.isPersonal(EvidenceAcceptancePolicy.canonicalTokens(question)))
    }

    @Test("What someone sent or said, or is doing to the user, stays personal", arguments: [
        "Someone sent me the invoice, who was it?", "Someone emailed me about the lease",
        "When's Dr Mehta seeing me?", "Who's picking me up?", "Riya told me the venue is booked",
    ])
    func recordAboutTheUserStaysPersonal(question: String) {
        #expect(EvidenceAcceptancePolicy.isPersonal(EvidenceAcceptancePolicy.canonicalTokens(question)))
    }

    @Test("Records named in these shapes still read their note", arguments: [
        // The reviewer's two recall regressions.
        ("When's Dr Mehta seeing me?", "PRIV-DENTIST"), ("Aurora launch why it slipped", "PRIV-AURORA"),
        ("Where is the spare key?", "PRIV-KEY"), ("When does the flight to Tokyo leave?", "PRIV-TOKYO"),
        ("When is the Tokyo flight?", "PRIV-TOKYO"), ("Is the spare key under the planter?", "PRIV-KEY"),
        ("Who's seeing me Thursday?", "PRIV-DENTIST"), ("Is Dr Mehta seeing me on Thursday?", "PRIV-DENTIST"),
        ("Someone sent me the invoice, who was it?", "PRIV-INVOICE"), ("Who owns the Aurora launch?", "PRIV-AURORA"),
        ("Do you know what the wifi password is?", "PRIV-WIFI"), ("Can you tell me what the Zephyr budget is?", "PRIV-ZEPHYR"),
        ("When did the Aurora launch slip?", "PRIV-AURORA"), ("Is the offsite moving to Goa?", "PRIV-OFFSITE"),
        ("What did the plumber charge?", "PRIV-PLUMBER"), ("Has the venue been booked?", "PRIV-VENUE"),
        ("Is the Aurora launch on track?", "PRIV-AURORA"), ("Tell me what the lease says about pets", "PRIV-LEASE"),
        // Fresh personal phrasings without "my" (8 of the 10 written).
        ("When was the Zephyr budget set?", "PRIV-ZEPHYR"), ("Where did we put the spare key?", "PRIV-KEY"),
        ("Is the dentist on Thursday?", "PRIV-DENTIST"), ("What time does the Tokyo flight depart?", "PRIV-TOKYO"),
        ("Has Riya booked the venue?", "PRIV-VENUE"), ("Why was the offsite moved?", "PRIV-OFFSITE"),
        ("Did the plumber charge 480?", "PRIV-PLUMBER"), ("When's the Japan visa due?", "PRIV-VISA"),
    ])
    func recordShapesStillReadTheirNote(question: String, marker: String) async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.corpus)
        defer { fixture.removeTemporaryFiles() }

        try await fixture.ask(question)

        #expect(fixture.lastPromptText.contains(marker), "\(question): \(fixture.traces.last?.gate?.lexicalReason ?? "")")
    }
}
