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
        "What is Kubernetes?", "Why is the sky blue?", "What is the speed of light?", "What is Riya?",
        "Who is the CEO of Apple?", "Why is Kubernetes so popular?", "Best time to visit Japan in spring?",
        "Tokyo flight length", "What's a Kubernetes pod?", "Why do people use Docker?", "Explain Rust ownership",
        "What is the capital of Japan?",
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
}
