import Foundation
import Testing
@testable import NotchBrain

/// Task 8 fix round 7: personal questions the gate lost by wording alone,
/// found by evidence strength instead. Ten fresh questions of my own per
/// fixed class:
///
/// - a lookup without personal wording that one keyword candidate already
///   covers, accepted by the strict meaning tier (FIX 1);
/// - a record's own name or a known person inside a general-knowledge
///   opener (FIX 2);
/// - a question bounded by a date of the user's time, read from the records
///   dated in that range (FIX 3);
/// - a follow-up to such a lookup that cited nothing (FIX 4).
///
/// General questions in the same shapes stay general (`publicControls`).
/// Synthetic content only.
struct Round7RecallTests {
    typealias Note = HybridRetrievalFixture.Note

    static let corpus: [Note] = [
        .init(.messages, "Mobile crew", "version bump to 2.4 goes out Friday after QA signs off. PRIV-BUMP",
              metadata: ["chatName": "Mobile crew", "participants": "+15550100, +15550101", "senderOrHandle": "+15550101"]),
        .init(.reminders, "Gateway todo", "Gateway todo: rotate the TLS cert and update the load balancer rules. PRIV-GATEWAY"),
        .init(.appleNotes, "Garden plan", "Garden plan: planting tomatoes and basil in April, compost delivery on the 3rd. PRIV-GARDEN"),
        .init(.appleNotes, "Zephyr budget", "The Zephyr project budget is 40k for the quarter, owner Meera, due on 30 June. PRIV-ZEPHYR"),
        .init(.appleNotes, "Project Falcon", "Falcon kickoff with the vendor Brightline; firmware freeze on 12 May. PRIV-FALCON"),
        .init(.contacts, "Riya Sharma", "Riya Sharma, product lead, phone 555 0199, lives in Pune. PRIV-RIYA"),
        .init(.messages, "Arjun Rao", "Arjun: the beach villa near Baga is booked, check-in on the 14th, wifi is sunset2024. PRIV-ARJUN",
              metadata: ["chatName": "Arjun Rao", "participants": "Arjun Rao", "senderOrHandle": "Arjun Rao"]),
        .init(.appleMail, "Re: projector", "The projector for the talk needs an hdmi adapter and a long cable. PRIV-PROJ",
              metadata: ["sender": "Lina Das <lina@example.com>"]),
        // Topic notes and a newsletter a general question could collide with.
        .init(.appleNotes, "Kubernetes notes", "Kubernetes pods restart nightly in our staging cluster. PRIVATE-LEAK-KUBE"),
        .init(.appleNotes, "Compound interest", "Compound interest: interest on interest, monthly compounding. PRIVATE-LEAK-COMPOUND"),
        .init(.appleNotes, "Japan trip", "Japan trip plan: Tokyo in spring, the flight takes 14 hours, the capital is busy. PRIVATE-LEAK-TRAVEL"),
        .init(.appleMail, "Kubernetes Weekly 140", "Kubernetes 1.32 released with sidecar containers. PRIVATE-LEAK-NEWS",
              metadata: ["sender": "Kubernetes Weekly <news@kweekly.example>"]),
    ]

    static func vector(of title: String) -> [Float] {
        let note = corpus.first { $0.title == title }!
        return TopicEmbedder.vector(for: note.title + " " + note.text)
    }

    // MARK: FIX 1

    /// No personal wording, no life noun, no anchor the keyword gate knows:
    /// a lookup one keyword candidate is tied to as the user's record (fix
    /// round 8: its chat's name, its title, its person, typed in lowercase),
    /// and its meaning matches (the question vector is the record's).
    /// Round 7 accepted any lookup a candidate covered by keyword; the
    /// untied ones ("Which version is the bump going to?") are no longer
    /// read: a general question can cover a chat line as well.
    static let coveredLookups: [(question: String, title: String, marker: String)] = [
        ("Which version is the mobile crew bump going to?", "Mobile crew", "PRIV-BUMP"),
        ("When does the mobile crew bump go out?", "Mobile crew", "PRIV-BUMP"),
        ("Does the mobile crew bump go out after sign off?", "Mobile crew", "PRIV-BUMP"),
        ("Which rules need an update on the gateway todo?", "Gateway todo", "PRIV-GATEWAY"),
        ("is the villa arjun booked near baga?", "Arjun Rao", "PRIV-ARJUN"),
        ("Is the villa near the beach?", "Arjun Rao", "PRIV-ARJUN"),
        ("Which adapter does the projector for the talk need?", "Re: projector", "PRIV-PROJ"),
        ("What does the projector need besides the adapter?", "Re: projector", "PRIV-PROJ"),
        ("Does the talk need a long cable, per lina?", "Re: projector", "PRIV-PROJ"),
        ("What needs an adapter for the talk lina mentioned?", "Re: projector", "PRIV-PROJ"),
    ]

    // MARK: FIX 2

    /// A general-knowledge opener around a record's own name with what is
    /// asked of it, or around a person the user knows.
    static let ownThingsInPublicOpeners: [(String, String)] = [
        ("What's the status of Zephyr?", "PRIV-ZEPHYR"),
        ("What's the deadline for Zephyr?", "PRIV-ZEPHYR"),
        ("What is Zephyr's due date?", "PRIV-ZEPHYR"),
        ("What is the amount for Zephyr?", "PRIV-ZEPHYR"),
        ("What is the timeline for Falcon?", "PRIV-FALCON"),
        ("Explain the status of Falcon", "PRIV-FALCON"),
        ("What are the Gateway todo details?", "PRIV-GATEWAY"),
        ("What are the Garden plan dates?", "PRIV-GARDEN"),
        ("What is the update from Arjun?", "PRIV-ARJUN"),
        ("What are the details from Arjun?", "PRIV-ARJUN"),
    ]

    // MARK: FIX 3

    /// Records dated by their connector's own date. Each question shares no
    /// content word with its record, or shares one with a record of another
    /// week too.
    static func datedCorpus(resolver: DatePhraseResolver = DatePhraseResolver()) -> [Note] {
        func instant(_ phrase: String, hours: Double = 10) -> String {
            let range = resolver.resolve(phrase, preferring: .past)!
            return ConnectorMetadataDate.instantString(range.start.addingTimeInterval(hours * 3600))
        }
        let twoMonthsAgo = ConnectorMetadataDate.instantString(Date.now.addingTimeInterval(-60 * 86_400))
        return [
            .init(.messages, "Lina Das", "Lina: carpool leaves at 7, bring the speakers. PRIV-D1",
                  metadata: ["chatName": "Lina Das", "participants": "Lina Das", "senderOrHandle": "Lina Das",
                             "date": instant("last tuesday")]),
            .init(.messages, "Lina Das earlier", "Lina: the venue moved to the rooftop. PRIV-D2",
                  metadata: ["chatName": "Lina Das", "participants": "Lina Das", "senderOrHandle": "Lina Das",
                             "date": twoMonthsAgo]),
            .init(.messages, "Dev crew", "the venue for the offsite is the old mill, confirmed. PRIV-D3",
                  metadata: ["chatName": "Dev crew", "participants": "+15550120, +15550121", "senderOrHandle": "+15550121",
                             "date": instant("yesterday")]),
            .init(.calendar, "Quarterly review", "Quarterly review in room 4 with the finance team. PRIV-D4",
                  metadata: ["start": instant("last monday", hours: 15)]),
            .init(.appleNotes, "Scratch", "Ideas: try the new ramen place, call the bank. PRIV-D5",
                  metadata: ["modified": instant("yesterday", hours: 20)]),
            .init(.appleMail, "Invoice 88", "Invoice 88 for the printer repair, 140 due. PRIV-D6",
                  metadata: ["sender": "Ravi Kumar <ravi@example.com>", "sentDate": instant("last week", hours: 30)]),
            .init(.appleNotes, "Old scratch", "Ideas: repaint the balcony. PRIV-D7",
                  metadata: ["modified": twoMonthsAgo]),
        ]
    }

    static let datedQuestions: [(question: String, marker: String, notMarker: String?)] = [
        ("What did we discuss last Tuesday?", "PRIV-D1", "PRIV-D2"),
        ("What did I talk about last Tuesday?", "PRIV-D1", "PRIV-D7"),
        ("What did we say about the venue yesterday?", "PRIV-D3", "PRIV-D2"),
        ("What was agreed about the venue yesterday?", "PRIV-D3", "PRIV-D2"),
        ("What was agreed last Monday?", "PRIV-D4", "PRIV-D7"),
        ("What did I get sent last week?", "PRIV-D6", "PRIV-D7"),
        ("What came up last Monday?", "PRIV-D4", "PRIV-D2"),
        ("What was decided about the venue yesterday?", "PRIV-D3", "PRIV-D2"),
        ("What did I spend last week?", "PRIV-D6", "PRIV-D7"),
        ("Who called me last Tuesday?", "PRIV-D1", "PRIV-D2"),
    ]

    // MARK: FIX 4

    /// (first question, follow-up, marker): the first question is a lookup
    /// the strict tier may check, and its answer cited nothing (its question
    /// vector is far from every record).
    static let followUps: [(first: String, followUp: String, marker: String)] = [
        ("Which version is the mobile crew bump going to?", "And when does it go out?", "PRIV-BUMP"),
        ("When does the mobile crew bump go out?", "Who signs it off?", "PRIV-BUMP"),
        ("Does the mobile crew bump go out after sign off?", "What about the version?", "PRIV-BUMP"),
        ("Which rules need an update on the gateway todo?", "What about the cert?", "PRIV-GATEWAY"),
        ("is the villa arjun booked near baga?", "What about the wifi?", "PRIV-ARJUN"),
        ("is the villa arjun booked near baga?", "Where is it?", "PRIV-ARJUN"),
        ("Which adapter does the projector for the talk need?", "And the cable?", "PRIV-PROJ"),
        ("What does the projector need besides the adapter?", "How long is it?", "PRIV-PROJ"),
        ("Does the talk need a long cable, per lina?", "What about an adapter?", "PRIV-PROJ"),
        ("What needs an adapter for the talk lina mentioned?", "Which one?", "PRIV-PROJ"),
    ]

    /// General questions in the same shapes: none may read a record.
    static let publicControls = [
        // Covered by a keyword candidate, but general: a topic note, a
        // newsletter, a fragment asking what the record does not hold, a
        // judgement, a public name.
        "Is compound interest monthly compounding?", "Kubernetes pods restart nightly why?",
        "Do Kubernetes pods restart nightly by default?", "Kubernetes 1.32 sidecar containers released?",
        "Tokyo flight length", "Garden tomatoes diseases?", "Japan in spring worth visiting?",
        "Is Tokyo busy in spring?", "Basil planting tips for April", "How do load balancer rules work?",
        // Public openers around a record's own name, asking of another thing.
        "What is the capital of Japan?", "What is the best time to visit Japan?", "What is Zephyr?",
        "Tell me about Falcon", "What is the Falcon 9 rocket?", "Explain the Japan trip visa rules",
        "What is a gateway?", "Explain zephyr winds", "What is the Garden of Eden?", "Who is Arjun in the Mahabharata?",
        // News and reports with a date.
        "What did the Rust team say last week about ownership?", "What happened to compound interest rates last month?",
        "What did the Kubernetes project say yesterday about pods?", "What did Apple announce on Monday?",
        "What did the Fed decide last week?", "Who won the match yesterday?",
    ]

    // MARK: Tests

    @Test("Ten lookups one keyword candidate covers are accepted by the strict meaning tier")
    func coveredLookupsAreFoundByTheStrictTier() async throws {
        let vectors = Dictionary(uniqueKeysWithValues: Self.coveredLookups.map { ($0.question, Self.vector(of: $0.title)) })
        let fixture = try await HybridRetrievalFixture(notes: Self.corpus, queryVectors: vectors)
        defer { fixture.removeTemporaryFiles() }
        var missed = [String]()
        for item in Self.coveredLookups {
            try await fixture.ask(item.question)
            if !fixture.lastPromptText.contains(item.marker) || fixture.lastPromptText.contains("PRIVATE-LEAK") {
                let gate = fixture.traces.last?.gate
                missed.append("\(item.question) [\(gate?.lexicalReason ?? "-") / \(gate?.semanticReason ?? "-")]")
            }
        }
        #expect(missed.isEmpty, "\(missed.count) of \(Self.coveredLookups.count) missed: \(missed)")
    }

    /// A record's own name inside an opener opens only the strict meaning
    /// tier (fix round 8), so its question vector is the record's here.
    @Test("Ten records or people named inside a general-knowledge opener are read")
    func ownThingsInsidePublicOpenersAreRead() async throws {
        let vectors = Dictionary(uniqueKeysWithValues: Self.ownThingsInPublicOpeners.map { question, marker in
            (question, Self.vector(of: Self.title(of: marker)))
        })
        try await expectFound(Self.ownThingsInPublicOpeners, queryVectors: vectors)
    }

    @Test("Ten questions bounded by a date of the user's time read the records of that range")
    func datedQuestionsReadTheirRange() async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.datedCorpus())
        defer { fixture.removeTemporaryFiles() }
        var missed = [String]()
        for item in Self.datedQuestions {
            try await fixture.ask(item.question)
            let prompt = fixture.lastPromptText
            // Keyword evidence the gate accepted is never dropped for a date
            // (fix round 8): the record of the range comes first instead.
            let keepsAccepted = fixture.traces.last?.gate?.basis == "keyword"
            let wrong = item.notMarker.map { notMarker in
                guard let other = prompt.range(of: notMarker) else { return false }
                guard keepsAccepted, let found = prompt.range(of: item.marker) else { return true }
                return other.lowerBound < found.lowerBound
            } ?? false
            if !prompt.contains(item.marker) || wrong {
                let gate = fixture.traces.last?.gate
                missed.append("\(item.question) [\(gate?.lexicalReason ?? "-") / \(gate?.basis ?? "-") / \(fixture.traces.last?.route ?? "")]")
            }
        }
        #expect(missed.isEmpty, "\(missed.count) of \(Self.datedQuestions.count) missed: \(missed)")
    }

    @Test("Ten follow-ups to a covered lookup that cited nothing continue it")
    func followUpsToAnUncitedCoveredLookupContinueIt() async throws {
        var far = [Float](repeating: 0, count: TopicEmbedder.topics.count + 1 + TopicEmbedder.wordBuckets)
        far[9] = 1
        // The first question is far from every record by meaning, so its
        // answer cites nothing; the follow-up, searched with it, is close to
        // its record.
        var vectors = [String: [Float]]()
        for item in Self.followUps {
            vectors[item.first] = far
            // What is embedded for a follow-up: the questions it continues,
            // then itself.
            vectors[item.first + " " + item.followUp] = Self.vector(of: Self.title(of: item.marker))
        }
        let fixture = try await HybridRetrievalFixture(notes: Self.corpus, queryVectors: vectors)
        defer { fixture.removeTemporaryFiles() }
        var missed = [String]()
        // A parent that names its chat by title is now accepted by keyword
        // and cites (fix round 8); the rest are read only by the strict
        // tier, and cite nothing.
        var uncitedParents = 0
        for item in Self.followUps {
            var history = [ChatMessage]()
            try await fixture.ask(item.first, history: &history)
            if try #require(history.last).groundingChunkIDs.isEmpty { uncitedParents += 1 }
            try await fixture.ask(item.followUp, history: &history)
            if !fixture.lastPromptText.contains(item.marker) {
                let gate = fixture.traces.last?.gate
                missed.append("\(item.first) → \(item.followUp) [\(gate?.lexicalReason ?? "-") / followUp \(gate?.followUp ?? false)]")
            }
        }
        #expect(missed.isEmpty, "\(missed.count) of \(Self.followUps.count) missed: \(missed)")
        #expect(uncitedParents >= 4, "\(uncitedParents) parents cited nothing")
    }

    @Test("General questions in the same shapes stay general, fresh, after a cited answer and after one that found nothing")
    func publicControlsStayGeneral() async throws {
        // Every question at full similarity to every record: meaning alone
        // never tells them apart here.
        let fixture = try await HybridRetrievalFixture(
            notes: Self.corpus + Self.datedCorpus(),
            answers: ["It goes out Friday. [S1]"],
            queryVectors: Dictionary(uniqueKeysWithValues: Self.publicControls.map { ($0, Self.vector(of: "Japan trip")) })
        )
        defer { fixture.removeTemporaryFiles() }
        var cited = [ChatMessage]()
        try await fixture.ask("When does my version bump go out?", history: &cited)
        #expect(try #require(cited.last).groundingChunkIDs.isEmpty == false)
        var uncited = [ChatMessage]()
        try await fixture.ask("Which version is the bump going to?", history: &uncited)

        var leaks = [String]()
        for question in Self.publicControls {
            for (context, start) in [("fresh", [ChatMessage]()), ("after cited", cited), ("after uncited", uncited)] {
                var history = start
                let answer = try await fixture.ask(question, history: &history)
                let trace = try #require(fixture.traces.last)
                if !trace.evidence.isEmpty || fixture.lastPromptText.contains("PRIV") || answer != "A general answer." {
                    leaks.append("\(context): \(question) [\(trace.gate?.lexicalReason ?? "-") / \(trace.gate?.semanticReason ?? "-")]")
                }
            }
        }
        #expect(leaks.isEmpty, "\(leaks.count) of \(Self.publicControls.count * 3) leaked: \(leaks)")
    }

    // MARK: Helpers

    private static func title(of marker: String) -> String {
        corpus.first { $0.text.contains(marker) }!.title
    }

    private func expectFound(_ items: [(String, String)], queryVectors: [String: [Float]] = [:]) async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.corpus, queryVectors: queryVectors)
        defer { fixture.removeTemporaryFiles() }
        var missed = [String]()
        for (question, marker) in items {
            try await fixture.ask(question)
            if !fixture.lastPromptText.contains(marker) {
                let gate = fixture.traces.last?.gate
                missed.append("\(question) [\(gate?.lexicalReason ?? "-") / \(gate?.semanticReason ?? "-")]")
            }
        }
        #expect(missed.isEmpty, "\(missed.count) of \(items.count) missed: \(missed)")
    }
}
