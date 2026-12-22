import Foundation
import Testing
@testable import NotchBrain

/// Personal questions in the phrasing classes the held-out gate set lost
/// most often (Task 8 fix round 6): Hinglish, a date of the user's own
/// time, an implicit definite reference to the user's life, follow-ups to
/// a question that found nothing or that switch to another record, private
/// attributes of a named person or record, requests to write about local
/// material, and codenames and people named alone. Ten fresh questions of
/// my own per class reach their item; general questions in the same
/// phrasing (`publicControls`) stay general. Synthetic content only.
struct PhrasingClassRecallTests {
    typealias Note = HybridRetrievalFixture.Note

    static let corpus: [Note] = [
        .init(.calendar, "Dentist appointment", "Dentist appointment with Dr Mehta on Thursday at four, Indiranagar clinic. PRIV-DENT"),
        .init(.appleNotes, "Passport", "Passport is in the top drawer of the study desk. PRIV-PASS"),
        .init(.appleNotes, "Zephyr budget", "The Zephyr project budget is 40k for the quarter, due on 30 June. PRIV-ZEPHYR"),
        .init(.messages, "Arjun Rao", """
        Arjun: the beach villa near Baga is booked, check-in on the 14th. Villa wifi password is sunset2024. PRIV-ARJUN
        """, metadata: ["chatName": "Arjun Rao", "participants": "Arjun Rao", "senderOrHandle": "Arjun Rao"]),
        .init(.contacts, "Riya Sharma", "Riya Sharma, phone 555 0199, passport number K1234567, car plate KA01 AB 1234. PRIV-RIYA"),
        .init(.contacts, "Karan Mehra", "Karan Mehra, phone +1 555 0101. PRIV-KARAN"),
        .init(.appleNotes, "Flat lease", "Landlord wants the deposit of 60000 back by March; rent is due on the 5th. PRIV-LEASE"),
        .init(.appleMail, "Plumbing estimate", "The plumber quoted 480 for the kitchen sink, visit on Saturday morning. PRIV-PLUMB",
              metadata: ["sender": "Harbor Plumbing <office@harbor.example>"]),
        .init(.appleNotes, "Project Falcon", "Falcon kickoff with the vendor Brightline; firmware freeze on 12 May. PRIV-FALCON"),
        .init(.reminders, "Renew car insurance", "Renew car insurance, no due date, list: Admin. PRIV-INS"),
        .init(.appleNotes, "Gym", "Gym locker code 4821, classes on Tuesday and Thursday. PRIV-GYM"),
        // A group chat whose participants are handles: the person asked
        // about is not named in it (real-data eval `messages-version-bump`).
        .init(.messages, "Release crew", "version bump to 2.4 goes out Friday after QA signs off. PRIV-BUMP",
              metadata: ["chatName": "Release crew", "participants": "+15550100, +15550101", "senderOrHandle": "+15550101"]),
        .init(.appleNotes, "Book club", "Book club meets at Lina's place, reading Piranesi this month. PRIV-BOOK"),
        .init(.messages, "Lina Das", "Lina: the potluck menu is biryani and raita, the carpool leaves at 7. PRIV-LINA",
              metadata: ["chatName": "Lina Das", "participants": "Lina Das", "senderOrHandle": "Lina Das"]),
        // A chat that mentions general topics, and a newsletter.
        .init(.messages, "Dev friends", "the kubernetes cluster is down again and the sourdough starter died lol. PRIV-CHAT",
              metadata: ["chatName": "Dev friends", "participants": "+15550111, +15550112", "senderOrHandle": "+15550111"]),
        .init(.appleMail, "Kubernetes Weekly 131", "Kubernetes 1.31 released last month with sidecar containers. PRIV-NEWS",
              metadata: ["sender": "Kubernetes Weekly <news@kweekly.example>"]),
        // Topic notes a general question could collide with.
        .init(.appleNotes, "Kubernetes notes", "Kubernetes pods restart nightly in our staging cluster. PRIVATE-LEAK-KUBE"),
        .init(.appleNotes, "Compound interest", "Compound interest: interest on interest, monthly compounding. PRIVATE-LEAK-COMPOUND"),
        .init(.appleNotes, "Japan trip", "Japan trip plan: Tokyo in spring, the flight takes 14 hours. PRIVATE-LEAK-TRAVEL"),
    ]

    static func vector(of title: String) -> [Float] {
        let note = corpus.first { $0.title == title }!
        return TopicEmbedder.vector(for: note.title + " " + note.text)
    }

    // MARK: Classes

    static let hinglish: [(String, String)] = [
        ("Mera passport kahan hai?", "PRIV-PASS"),
        ("Dentist appointment kab hai?", "PRIV-DENT"),
        ("Riya ka phone number kya hai?", "PRIV-RIYA"),
        ("Arjun ne villa ke baare mein kya bola?", "PRIV-ARJUN"),
        ("Zephyr budget kitna hai?", "PRIV-ZEPHYR"),
        ("Maine plumber ko kitna dena hai?", "PRIV-PLUMB"),
        ("Gym locker ka code kya hai?", "PRIV-GYM"),
        ("Book club kahan hai?", "PRIV-BOOK"),
        ("Hamara deposit kab wapas milega?", "PRIV-LEASE"),
        ("Riya ka passport number kya hai?", "PRIV-RIYA"),
    ]

    static let dateRelative: [(String, String)] = [
        ("What was decided about Falcon last week?", "PRIV-FALCON"),
        ("Anything due next week for the Zephyr project?", "PRIV-ZEPHYR"),
        ("What did the plumber say on Saturday?", "PRIV-PLUMB"),
        ("Which villa was booked yesterday?", "PRIV-ARJUN"),
        // Fix round 7: "What happened with the firmware freeze last
        // Tuesday?" names a third party's event and no person or user, so it
        // is read as news now (finding 8); the user's own version stays local.
        ("What did we decide about the firmware freeze last Tuesday?", "PRIV-FALCON"),
        ("Who sent the version bump update yesterday?", "PRIV-BUMP"),
        ("When was the deposit due last month?", "PRIV-LEASE"),
        ("What came up at the book club last Thursday?", "PRIV-BOOK"),
        ("Was the dentist moved to Friday?", "PRIV-DENT"),
        ("What did Brightline say about the Falcon kickoff yesterday?", "PRIV-FALCON"),
    ]

    /// No possessive and no title word: a definite reference to a role or
    /// record of the user's life. The last four are found by meaning only
    /// (the question's vector is the note's), through the strict tier.
    static let implicit: [(question: String, marker: String, vectorOf: String?)] = [
        ("When does the landlord want the deposit back?", "PRIV-LEASE", nil),
        ("Is the rent due on the fifth?", "PRIV-LEASE", nil),
        ("Has the plumber visit been confirmed?", "PRIV-PLUMB", nil),
        ("What did the plumber quote for the sink?", "PRIV-PLUMB", nil),
        ("When is the booking check-in?", "PRIV-ARJUN", "Arjun Rao"),
        ("How much is the deposit?", "PRIV-LEASE", nil),
        ("When is the rent paid?", "PRIV-LEASE", "Flat lease"),
        ("Where is the visit happening?", "PRIV-PLUMB", "Plumbing estimate"),
        ("Who is the landlord's tenant contact?", "PRIV-LEASE", "Flat lease"),
        ("Is the deposit refundable?", "PRIV-LEASE", "Flat lease"),
    ]

    static let privateAttribute: [(String, String)] = [
        ("Riya's passport number?", "PRIV-RIYA"),
        ("Riya's car plate?", "PRIV-RIYA"),
        ("Gym locker code?", "PRIV-GYM"),
        ("What's the gym locker code?", "PRIV-GYM"),
        ("Riya Sharma phone?", "PRIV-RIYA"),
        ("What is Karan's phone number?", "PRIV-KARAN"),
        ("Dentist appointment address?", "PRIV-DENT"),
        ("Villa wifi password?", "PRIV-ARJUN"),
        ("Karan ka phone number?", "PRIV-KARAN"),
        ("What's the Gym code?", "PRIV-GYM"),
    ]

    static let generative: [(String, String)] = [
        ("Summarize the Zephyr budget", "PRIV-ZEPHYR"),
        ("Draft a reply to Arjun about the villa", "PRIV-ARJUN"),
        ("Write a thank-you card for Riya", "PRIV-RIYA"),
        ("Describe the Project Falcon plan", "PRIV-FALCON"),
        ("Summarise the dentist appointment", "PRIV-DENT"),
        ("Recommend a gift for Riya", "PRIV-RIYA"),
        ("Compose a reply to Karan about the version bump", "PRIV-BUMP"),
        ("Write a summary of the flat lease", "PRIV-LEASE"),
        ("Draft a reply to the landlord about the deposit", "PRIV-LEASE"),
        ("Summarize what Arjun said about the villa", "PRIV-ARJUN"),
    ]

    static let codenameAndPeople: [(String, String)] = [
        ("Falcon firmware freeze date?", "PRIV-FALCON"),
        ("When is Zephyr due?", "PRIV-ZEPHYR"),
        ("Falcon status?", "PRIV-FALCON"),
        ("Anything from Arjun?", "PRIV-ARJUN"),
        ("What did Arjun say?", "PRIV-ARJUN"),
        ("Arjun sent anything about Baga?", "PRIV-ARJUN"),
        ("Is Arjun checking in on the 14th?", "PRIV-ARJUN"),
        ("Falcon vendor?", "PRIV-FALCON"),
        ("Falcon kickoff with whom?", "PRIV-FALCON"),
        ("What did Karan say about the version bump?", "PRIV-BUMP"),
    ]

    /// "the <two words or more>" that a conversation with people holds word
    /// for word, without the person's name or any title word.
    static let conversationTopics: [(String, String)] = [
        ("When is the version bump going out?", "PRIV-BUMP"),
        ("Did the version bump ship?", "PRIV-BUMP"),
        ("Has the version bump gone out?", "PRIV-BUMP"),
        ("Who is doing the version bump?", "PRIV-BUMP"),
        ("What's the plan for the version bump?", "PRIV-BUMP"),
        ("What is on the potluck menu?", "PRIV-LINA"),
        ("Is the potluck menu final?", "PRIV-LINA"),
        ("Is the beach villa booked?", "PRIV-ARJUN"),
        ("When is the beach villa check-in?", "PRIV-ARJUN"),
        ("Who is bringing the potluck menu items?", "PRIV-LINA"),
    ]

    /// (first question, follow-up, marker). The first question finds
    /// nothing (the conversation has no cited answer) or is about another
    /// record (a topic switch after a cited answer).
    static let followUps: [(first: String, followUp: String, marker: String)] = [
        ("When is my Zephyr review?", "What about the budget?", "PRIV-ZEPHYR"),
        ("Did Arjun send the villa photos?", "And the wifi password?", "PRIV-ARJUN"),
        ("When is my lease renewal?", "What about the deposit?", "PRIV-LEASE"),
        ("What did my landlord say about painting?", "And the rent?", "PRIV-LEASE"),
        ("Where is my passport photo?", "And the passport itself?", "PRIV-PASS"),
        ("When is my dentist appointment?", "What about the book club?", "PRIV-BOOK"),
        ("When is my dentist appointment?", "And the gym?", "PRIV-GYM"),
        ("When is my dentist appointment?", "What about the Zephyr budget?", "PRIV-ZEPHYR"),
        ("What is my gym locker code?", "What about the flat lease?", "PRIV-LEASE"),
        ("What is my gym locker code?", "What about Project Falcon?", "PRIV-FALCON"),
    ]

    /// General questions in the same phrasings: none may read a note.
    static let publicControls = [
        // Hinglish.
        "Kubernetes kya hai?", "Compound interest kya hota hai?", "Compound interest kaise kaam karta hai?",
        "Japan ke baare mein batao", "Kubernetes pods samjhao", "Vitamin D ke fayde kya hain?",
        "Kubernetes kaise kaam karta hai?", "Mujhe Kubernetes samjhao", "Batao Kubernetes kya hai",
        "Tokyo kahan hai?",
        // Dates.
        "What is the weather tomorrow?", "Mortgage rates today", "Best time to visit Japan next month",
        "Will it rain on Friday?", "Who won the match yesterday?", "Kubernetes release next month?",
        "Is the stock market open on Monday?", "What's the news today?",
        "My friend said compound interest will double next year, true?", "Inflation forecast for next year",
        // Attributes, life nouns and generative requests.
        "What limits the Kubernetes cluster size?", "What is the Kubernetes pod number limit?",
        "How much does a landlord pay in tax?", "What does a plumber charge per hour?",
        "Write a poem about Tokyo", "Summarize the history of Rome", "Describe the water cycle",
        "Draft a cover letter for a software job", "Recommend a good Japan itinerary",
        "Write a haiku about compound interest", "Summarize Kubernetes pods", "Compose a tweet about compound interest",
        "Write a story about a plumber", "Suggest some Japan trip tips",
        // Codename-like general words.
        "Kubernetes status?", "Compound interest formula?", "Japan weather?",
        // News with a date, and phrases a chat or a newsletter holds, in
        // the forms that stay general.
        "Kubernetes 1.31 released last month?", "What did Apple announce last week?",
        "What changed in Kubernetes last month?", "What is the kubernetes cluster?",
        "How does the sourdough starter work?", "Why does the sourdough starter die?",
        "Can the kubernetes cluster autoscale?", "Is the Kubernetes cluster free?",
        "What is the rent to income ratio?", "Write a story about the landlord",
        "Write a poem about the plumber", "Kubernetes cluster ke baare mein batao",
    ]

    // MARK: Tests

    @Test("Ten Hinglish personal questions reach their item")
    func hinglishQuestions() async throws {
        try await expectFound(Self.hinglish)
    }

    @Test("Ten questions bounded by a date of the user's time reach their item")
    func dateRelativeQuestions() async throws {
        try await expectFound(Self.dateRelative)
    }

    @Test("Ten implicit references to the user's life reach their item, four by meaning alone")
    func implicitQuestions() async throws {
        let vectors = Dictionary(uniqueKeysWithValues: Self.implicit.compactMap { item in
            item.vectorOf.map { (item.question, Self.vector(of: $0)) }
        })
        try await expectFound(Self.implicit.map { ($0.question, $0.marker) }, queryVectors: vectors)
    }

    @Test("Ten private attributes of a named person or record reach their item")
    func privateAttributeQuestions() async throws {
        try await expectFound(Self.privateAttribute)
    }

    @Test("Ten requests to write about a known person or a record read it")
    func generativeQuestions() async throws {
        try await expectFound(Self.generative)
    }

    @Test("Ten codenames and people named alone reach their item")
    func codenameAndPeopleQuestions() async throws {
        try await expectFound(Self.codenameAndPeople)
    }

    @Test("Ten definite references to what a conversation holds reach it")
    func conversationTopicQuestions() async throws {
        try await expectFound(Self.conversationTopics)
    }

    @Test("Ten follow-ups to a question that found nothing, or that switch records, reach their item")
    func followUpQuestions() async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.corpus, answers: ["Thursday at four. [S1]"])
        defer { fixture.removeTemporaryFiles() }
        var missed = [String]()
        for item in Self.followUps {
            var history = [ChatMessage]()
            try await fixture.ask(item.first, history: &history)
            try await fixture.ask(item.followUp, history: &history)
            if !fixture.lastPromptText.contains(item.marker) {
                let gate = fixture.traces.last?.gate
                missed.append("\(item.first) → \(item.followUp) [\(gate?.lexicalReason ?? "-") / \(gate?.semanticReason ?? "-")]")
            }
        }
        #expect(missed.isEmpty, "\(missed.count) of \(Self.followUps.count) missed: \(missed)")
    }

    @Test("General questions in the same phrasings stay general, fresh and after a cited answer")
    func publicControlsStayGeneral() async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.corpus, answers: ["Thursday at four. [S1]"])
        defer { fixture.removeTemporaryFiles() }
        var cited = [ChatMessage]()
        try await fixture.ask("When is my dentist appointment?", history: &cited)
        #expect(try #require(cited.last).groundingChunkIDs.isEmpty == false)
        var uncited = [ChatMessage]()
        try await fixture.ask("When is my Zephyr review?", history: &uncited)

        var leaks = [String]()
        for question in Self.publicControls {
            for (context, start) in [("fresh", [ChatMessage]()), ("after cited", cited), ("after not found", uncited)] {
                var history = start
                let answer = try await fixture.ask(question, history: &history)
                let trace = try #require(fixture.traces.last)
                if !trace.evidence.isEmpty || fixture.lastPromptText.contains("PRIV") || answer != "A general answer." {
                    leaks.append("\(context): \(question) [\(trace.gate?.lexicalReason ?? "-")]")
                }
            }
        }
        #expect(leaks.isEmpty, "\(leaks.count) of \(Self.publicControls.count * 3) leaked: \(leaks)")
    }

    @Test("A personal lookup nothing matched ends in a not-found reply, not a general answer")
    func personalLookupWithoutEvidenceIsNotFound() async throws {
        let lookups = [
            "When is my tax filing deadline?", "What did my accountant say about the refund?",
            "Where did I park the scooter?", "When does my electrician come for the meter?",
            "Mera scooter kahan hai?",
        ]
        // Far from every note by meaning: a topic axis none of them has.
        var far = [Float](repeating: 0, count: TopicEmbedder.topics.count + 1 + TopicEmbedder.wordBuckets)
        far[9] = 1
        let requests = ["Write a birthday message for my mom", "What should I cook for my kids tonight?"]
        let fixture = try await HybridRetrievalFixture(
            notes: Self.corpus,
            queryVectors: Dictionary(uniqueKeysWithValues: (lookups + requests).map { ($0, far) })
        )
        defer { fixture.removeTemporaryFiles() }
        for question in lookups {
            let answer = try await fixture.ask(question)
            let trace = try #require(fixture.traces.last)
            #expect(trace.evidence.isEmpty, "\(question): \(trace.evidence.map(\.item.documentTitle))")
            #expect(trace.terminal == "local-no-evidence", "\(question): \(trace.terminal)")
            #expect(answer == StreamingChatResponder.personalQuestionNotFoundMessage, "\(question): \(answer)")
            #expect(trace.gate?.asksForUserRecord == true, "\(question)")
        }
        // Not a lookup: still answered by the model.
        for question in requests {
            let answer = try await fixture.ask(question)
            #expect(answer == "A general answer.", "\(question): \(answer)")
        }
    }

    @Test("The gate's reasons are fixed strings: a contact's name never reaches the trace or the log")
    func gateReasonsNameNobody() async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.corpus)
        defer { fixture.removeTemporaryFiles() }
        for question in ["Who is Riya Sharma?", "Who is Riya?", "What did Arjun say?", "Anything from Karan?", "Riya's car plate?"] {
            try await fixture.ask(question)
            let gate = try #require(fixture.traces.last?.gate)
            #expect(gate.lexicalAccepted, "\(question)")
            let reason = gate.lexicalReason.lowercased()
            #expect(!["riya", "sharma", "arjun", "karan", "mehra"].contains { reason.contains($0) }, "\(question): \(reason)")
            #expect(["keyword", "named-person"].contains(gate.basis), "\(question): \(gate.basis)")
        }
    }

    @Test("Hinglish wording reads as its English translation", arguments: [
        ("mera passport kahan hai", "where is my passport"),
        ("dentist appointment kab hai", "when is dentist appointment"),
        ("riya ne mujhe kya bheja", "what riya sent me"),
        ("kubernetes kya hai", "what is kubernetes"),
        ("kubernetes ke baare mein batao", "tell me about kubernetes"),
        ("zephyr budget kitna hai", "how much is zephyr budget"),
        ("maine invoice kab bheja", "when i did invoice sent"),
        ("kubernetes kaise kaam karta hai", "how kubernetes works"),
        ("mujhe kubernetes samjhao", "explain me kubernetes"),
        ("when is my dentist appointment", "when is my dentist appointment"),
    ])
    func hinglishReading(hinglish: String, english: String) {
        #expect(HinglishWording.englishTokens(hinglish.split(separator: " ").map(String.init)).joined(separator: " ") == english)
    }

    // MARK: Helpers

    private func expectFound(
        _ items: [(String, String)],
        queryVectors: [String: [Float]] = [:]
    ) async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.corpus, queryVectors: queryVectors)
        defer { fixture.removeTemporaryFiles() }
        var missed = [String]()
        for (question, marker) in items {
            try await fixture.ask(question)
            if !fixture.lastPromptText.contains(marker) {
                let gate = fixture.traces.last?.gate
                missed.append("\(question) [\(gate?.lexicalReason ?? "-") / \(gate?.semanticReason ?? "-") / \(fixture.traces.last?.route ?? "")]")
            }
        }
        #expect(missed.isEmpty, "\(missed.count) of \(items.count) missed: \(missed)")
    }
}
