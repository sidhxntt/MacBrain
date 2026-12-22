import Foundation
import Testing
@testable import NotchBrain

/// Task 8 fix round 8. Ten fresh questions of my own per fixed class,
/// written before measuring:
///
/// - a lookup tied to one of the user's records by something that is not a
///   topic word (a person of the record typed in lowercase, its title, its
///   chat's name), read by the strict meaning tier (`tiedLookups`);
/// - a record named by its own name inside a general-knowledge opener,
///   read only by the strict tier (`ownRecordsInPublicOpeners`);
/// - a question bounded by a date whose keyword evidence the gate accepted
///   keeps that evidence (`acceptedWithDates`), and records are dated only
///   by their connector's own date;
/// - something that happened about a topic at a recent date, nobody named
///   as doing it, read as the user's time when a dated record of the user's
///   holds the topic (`topicalDates`), and as news otherwise
///   (`topicalDateControls`).
///
/// Synthetic content only.
struct Round8GateTests {
    typealias Note = HybridRetrievalFixture.Note

    static func instant(_ phrase: String, hours: Double = 10) -> String {
        let range = DatePhraseResolver().resolve(phrase, preferring: .past)!
        return ConnectorMetadataDate.instantString(range.start.addingTimeInterval(hours * 3600))
    }

    static let corpus: [Note] = [
        .init(.messages, "Neha Kapoor", "Neha: mortgage rates are up to 7 percent, lock ours before the 20th. PRIV-NEHA",
              metadata: ["chatName": "Neha Kapoor", "participants": "Neha Kapoor", "senderOrHandle": "Neha Kapoor"]),
        .init(.messages, "Baking club", "sourdough starter needs feeding twice a day; bring yours Saturday. PRIV-BAKE",
              metadata: ["chatName": "Baking club", "participants": "+15550140, +15550141", "senderOrHandle": "+15550141"]),
        .init(.appleMail, "Re: liveness probe", "A short liveness probe timeout causes the crash loop on payments. PRIV-OMAR",
              metadata: ["sender": "Omar Siddiqui <omar@example.com>"]),
        .init(.appleMail, "Savings question", "Monthly compounding makes compound interest grow faster than yearly. PRIV-PRIYA",
              metadata: ["sender": "Priya Nair <priya@example.com>"]),
        .init(.reminders, "Renew passport", "Renew passport: photos need a white background, form at the post office. PRIV-PASS"),
        .init(.calendar, "Marathon training", "Long run 18 km on Sunday, hydrate every 20 minutes. PRIV-RUN"),
        .init(.messages, "Kabir Shah", "Kabir: the Tokyo flight is 14 hours, jet lag hits hard. PRIV-KABIR",
              metadata: ["chatName": "Kabir Shah", "participants": "Kabir Shah", "senderOrHandle": "Kabir Shah"]),
        .init(.appleNotes, "Project Falcon", "Falcon kickoff on 12 May, budget 40k, status on track. PRIV-FALCON"),
        .init(.reminders, "Paris todo", "Paris todo: book Louvre tickets for 3 May. PRIV-PARIS"),
        .init(.calendar, "Tesla service", "Tesla service appointment at 9 am on 14 June, cost 300 dollars. PRIV-TESLA"),
        .init(.appleNotes, "Japan trip", "Japan trip: flights booked for 3 April, budget 2400 dollars. PRIV-JAPAN"),
        // A topic note and a newsletter a general question is closer to.
        .init(.appleNotes, "Compound interest", "Compound interest: interest on interest. PRIVATE-LEAK-COMPOUND"),
        .init(.appleMail, "Kubernetes Weekly 140", "Kubernetes pods scheduling changed. PRIVATE-LEAK-NEWS",
              metadata: ["sender": "Kubernetes Weekly <news@kweekly.example>"]),
    ]

    static func vector(of title: String, in notes: [Note] = corpus) -> [Float] {
        let note = notes.first { $0.title == title }!
        return TopicEmbedder.vector(for: note.title + " " + note.text)
    }

    // MARK: Tied lookups

    /// (question, record title, marker): no personal wording, no name typed
    /// with a capital; the tie is the record's person, title or chat name.
    static let tiedLookups: [(question: String, title: String, marker: String)] = [
        ("What did neha say about locking the rate?", "Neha Kapoor", "PRIV-NEHA"),
        ("is omar's crash loop on payments fixed yet?", "Re: liveness probe", "PRIV-OMAR"),
        ("When is the baking club bringing starters?", "Baking club", "PRIV-BAKE"),
        ("Which day does the baking club meet?", "Baking club", "PRIV-BAKE"),
        ("What did priya write about monthly compounding?", "Savings question", "PRIV-PRIYA"),
        ("Which photos does renew passport need?", "Renew passport", "PRIV-PASS"),
        ("How far is the marathon training long run?", "Marathon training", "PRIV-RUN"),
        ("did kabir say the flight is 14 hours?", "Kabir Shah", "PRIV-KABIR"),
        ("When are the paris todo tickets for?", "Paris todo", "PRIV-PARIS"),
        ("What does the tesla service cost?", "Tesla service", "PRIV-TESLA"),
    ]

    // MARK: Own records in public openers

    static let ownRecordsInPublicOpeners: [(question: String, title: String, marker: String)] = [
        ("What's the status of Project Falcon?", "Project Falcon", "PRIV-FALCON"),
        ("What is the Falcon budget?", "Project Falcon", "PRIV-FALCON"),
        ("What is the deadline for the Paris todo?", "Paris todo", "PRIV-PARIS"),
        ("What is the time of the Tesla service?", "Tesla service", "PRIV-TESLA"),
        ("What's the cost of the Tesla service?", "Tesla service", "PRIV-TESLA"),
        ("What are the details of the Paris todo?", "Paris todo", "PRIV-PARIS"),
        ("What is the date of the Tesla service?", "Tesla service", "PRIV-TESLA"),
        ("What is the Japan trip budget?", "Japan trip", "PRIV-JAPAN"),
        ("Explain the status of the Paris todo", "Paris todo", "PRIV-PARIS"),
        ("What's the timeline for Project Falcon?", "Project Falcon", "PRIV-FALCON"),
    ]

    // MARK: Dates

    /// Undated or out-of-range records a question names by keyword, beside
    /// records dated in its range that share none of its topic.
    static var datedCorpus: [Note] {
        [
            .init(.reminders, "Call insurer about the claim", "Call insurer about the windscreen claim, policy 7781. PRIV-K1"),
            .init(.appleNotes, "Boiler service quote", "Boiler service quote from Heatwise: 180 for the annual check. PRIV-K2",
                  metadata: ["modified": ConnectorMetadataDate.instantString(Date.now.addingTimeInterval(-60 * 86_400))]),
            .init(.messages, "Dev crew", "the offsite venue is the old mill, confirmed. PRIV-K3",
                  metadata: ["chatName": "Dev crew", "participants": "+15550120, +15550121", "senderOrHandle": "+15550121",
                             "date": instant("yesterday")]),
            .init(.calendar, "Quarterly review", "Quarterly review in room 4 with finance. PRIV-K4",
                  metadata: ["start": instant("last monday", hours: 15)]),
            .init(.appleMail, "Invoice 88", "Invoice 88 for the printer repair, 140 due. PRIV-K5",
                  metadata: ["sender": "Ravi Kumar <ravi@example.com>", "sentDate": instant("last week", hours: 30)]),
            .init(.reminders, "Pay electricity bill", "Pay electricity bill, 62 due. PRIV-K6",
                  metadata: ["due": instant("next week", hours: 30)]),
            .init(.appleNotes, "Scratch", "Ideas: try the ramen place. PRIV-K7",
                  metadata: ["modified": ConnectorMetadataDate.instantString(Date.now)]),
            .init(.reminders, "Water plants", "Water the balcony plants. PRIV-K8"),
        ]
    }

    /// (question, the record the gate accepted by keyword).
    static let acceptedWithDates: [(question: String, marker: String)] = [
        ("Is the windscreen claim call due this week?", "PRIV-K1"),
        ("What did the Heatwise boiler quote say last week?", "PRIV-K2"),
        ("Has the insurer windscreen claim been handled since yesterday?", "PRIV-K1"),
        ("Did I note the boiler service quote yesterday?", "PRIV-K2"),
        ("What's due next week for the windscreen claim?", "PRIV-K1"),
        ("Was the Heatwise quote 180 last month?", "PRIV-K2"),
        ("Did we confirm the old mill venue yesterday?", "PRIV-K3"),
        ("Which room was the quarterly review in last Monday?", "PRIV-K4"),
        ("Is printer repair invoice 88 due next week?", "PRIV-K5"),
        ("Is the electricity bill due next week?", "PRIV-K6"),
    ]

    /// (question, markers that must not be read): records are dated only by
    /// their connector's own date. A reminder with no due date is not due
    /// this week; a note edited today is not what was discussed today.
    static let ownDateOnly: [(question: String, never: [String])] = [
        ("What's due this week?", ["PRIV-K1", "PRIV-K8"]),
        ("Anything due today?", ["PRIV-K1", "PRIV-K8"]),
        ("What did we discuss today?", ["PRIV-K7"]),
        ("What was said today?", ["PRIV-K7"]),
    ]

    static var topicalCorpus: [Note] {
        [
            .init(.messages, "Dev crew", "firmware freeze moved to Thursday, QA needs two more days. PRIV-T1",
                  metadata: ["chatName": "Dev crew", "participants": "+15550120, +15550121", "senderOrHandle": "+15550121",
                             "date": instant("last tuesday")]),
            .init(.calendar, "Payroll sync", "payroll migration cutover checklist reviewed. PRIV-T2",
                  metadata: ["start": instant("yesterday", hours: 11)]),
            .init(.appleMail, "Boiler", "the boiler inspection went fine, certificate attached. PRIV-T3",
                  metadata: ["sender": "Ravi Kumar <ravi@example.com>", "sentDate": instant("last week", hours: 30)]),
            // Topics of the controls, held only by a newsletter dated in
            // range, a note edited in range, and an undated chat.
            .init(.appleMail, "Kubernetes Weekly 141", "Kubernetes pods scheduling changed; the Fed rate cut hit markets. PRIVATE-LEAK-KW",
                  metadata: ["sender": "Kubernetes Weekly <news@kweekly.example>", "sentDate": instant("yesterday")]),
            .init(.appleNotes, "Rates", "mortgage rates and inflation notes. PRIVATE-LEAK-RATES",
                  metadata: ["modified": instant("yesterday")]),
            .init(.messages, "Sam Lee", "climate change talk was great, the Mars rover too. PRIVATE-LEAK-SAM",
                  metadata: ["chatName": "Sam Lee", "participants": "Sam Lee", "senderOrHandle": "Sam Lee"]),
        ]
    }

    static let topicalDates: [(question: String, marker: String)] = [
        ("What happened with the firmware freeze last Tuesday?", "PRIV-T1"),
        ("What happened with the payroll migration yesterday?", "PRIV-T2"),
        ("What happened about the boiler inspection last week?", "PRIV-T3"),
        ("What was discussed about the firmware freeze last Tuesday?", "PRIV-T1"),
        ("What was said on the payroll cutover yesterday?", "PRIV-T2"),
        ("What happened regarding the firmware freeze last Tuesday?", "PRIV-T1"),
        ("What got said about the boiler certificate last week?", "PRIV-T3"),
        ("What came up about the payroll checklist yesterday?", "PRIV-T2"),
        ("What was discussed with the boiler inspection last week?", "PRIV-T3"),
        ("What happened with the QA days last Tuesday?", "PRIV-T1"),
    ]

    static let topicalDateControls = [
        "What happened with Kubernetes pods scheduling yesterday?", "What was said about mortgage rates yesterday?",
        "What happened with the Fed rate cut yesterday?", "What happened on Wall Street yesterday?",
        "What was discussed about climate change last week?", "What happened with the Mars rover yesterday?",
        "What was said about inflation yesterday?", "What happened regarding the Champions League final last week?",
        "What came up about Kubernetes pods yesterday?", "What happened with the iPhone launch last week?",
    ]

    // MARK: Tests

    @Test("Ten lookups tied to a record by its person, title or chat name are read by the strict tier")
    func tiedLookupsAreRead() async throws {
        try await expectFound(Self.tiedLookups.map { ($0.question, $0.title, $0.marker) })
    }

    @Test("Ten records named inside a general-knowledge opener are read by the strict tier only")
    func ownRecordsInPublicOpenersAreRead() async throws {
        // Accepted by keyword where an older rule names the record ("the
        // Falcon budget"); enrichment may then add what is close by meaning.
        try await expectFound(Self.ownRecordsInPublicOpeners.map { ($0.question, $0.title, $0.marker) }, forbidsOthers: false)
        // Never by keyword or by the wider meaning tier.
        let fixture = try await HybridRetrievalFixture(notes: Self.corpus)
        defer { fixture.removeTemporaryFiles() }
        for (question, _, _) in Self.ownRecordsInPublicOpeners where QuestionForm(question).isPublic {
            try await fixture.ask(question)
            let gate = try #require(fixture.traces.last?.gate)
            if gate.allowsStrictSemantic {
                #expect(!gate.lexicalAccepted && !gate.allowsSemantic, "\(question)")
                #expect(gate.strictTierClause == "own-record-in-public-form", "\(question): \(gate.strictTierClause)")
            }
        }
    }

    @Test("Ten dated questions keep the record the gate accepted by keyword")
    func acceptedKeywordEvidenceSurvivesTheDate() async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.datedCorpus)
        defer { fixture.removeTemporaryFiles() }
        var missed = [String]()
        for (question, marker) in Self.acceptedWithDates {
            try await fixture.ask(question)
            if !fixture.lastPromptText.contains(marker) {
                let gate = fixture.traces.last?.gate
                missed.append("\(question) [\(gate?.lexicalReason ?? "-") / \(gate?.basis ?? "-")]")
            }
        }
        #expect(missed.isEmpty, "\(missed.count) of \(Self.acceptedWithDates.count) missed: \(missed)")
    }

    @Test("A record is dated only by its connector's own date")
    func recordsAreDatedOnlyByTheirOwnDate() async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.datedCorpus)
        defer { fixture.removeTemporaryFiles() }
        for (question, never) in Self.ownDateOnly {
            try await fixture.ask(question)
            for marker in never {
                #expect(!fixture.lastPromptText.contains(marker), "\(question) read \(marker)")
            }
        }
        // The fixture writes every document as modified now: only the
        // connector's own key dates it.
        let undated = RetrievalEvidence(
            citationID: "S1", chunkID: UUID(), sourceTitle: "Water plants", sourceType: SourceConnectorKind.reminders.rawValue,
            sourcePath: "", sourceDate: .now, excerpt: "", startOffset: 0, endOffset: 0, pageNumber: nil, score: 1,
            sourceURL: nil, metadata: ["due": "", "modified": ConnectorMetadataDate.instantString(.now)]
        )
        #expect(undated.documentDate == nil)
    }

    @Test("Ten topical date questions read the user's record of that date")
    func topicalDatesReadTheDatedRecord() async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.topicalCorpus)
        defer { fixture.removeTemporaryFiles() }
        var missed = [String]()
        for (question, marker) in Self.topicalDates {
            #expect(QuestionForm(question).userTimeNeedsRecord || QuestionForm(question).refersToUserTime, "\(question)")
            try await fixture.ask(question)
            // The dated record comes first. A question about the user keeps
            // what meaning found after it (Task 8 redesign, round-8
            // breakage 1c), so other chunks may follow.
            let first = fixture.traces.last?.evidence.first?.item.documentTitle
            let dated = Self.topicalCorpus.first { $0.text.contains(marker) }?.title
            if !fixture.lastPromptText.contains(marker) || first != dated {
                let gate = fixture.traces.last?.gate
                missed.append("\(question) [\(gate?.lexicalReason ?? "-") / \(gate?.basis ?? "-")]")
            }
        }
        #expect(missed.isEmpty, "\(missed.count) of \(Self.topicalDates.count) missed: \(missed)")
    }

    @Test("The same shapes stay news when only a newsletter, a note's edit or an undated chat holds the topic")
    func topicalDateControlsStayGeneral() async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.topicalCorpus)
        defer { fixture.removeTemporaryFiles() }
        var leaks = [String]()
        for question in Self.topicalDateControls {
            let answer = try await fixture.ask(question)
            let trace = try #require(fixture.traces.last)
            if !trace.evidence.isEmpty || fixture.lastPromptText.contains("PRIV") || answer != "A general answer." {
                leaks.append("\(question) [\(trace.gate?.lexicalReason ?? "-") / \(trace.gate?.basis ?? "-")]")
            }
        }
        #expect(leaks.isEmpty, "\(leaks.count) of \(Self.topicalDateControls.count) leaked: \(leaks)")
    }

    @Test("Third parties doing something at a date stay news; a topic after about/with/on waits for a record")
    func userTimeReadingNarrowsSomeoneElseToTheSubject() {
        for question in [
            "What did the Rust team say last week?", "What happened to compound interest rates last month?",
            "What did Apple charge yesterday?", "What did scientists discuss about photosynthesis last month?",
        ] {
            let form = QuestionForm(question)
            #expect(!form.refersToUserTime && !form.userTimeNeedsRecord, "\(question)")
        }
        for (question, _) in Self.topicalDates.prefix(5) {
            #expect(QuestionForm(question).userTimeNeedsRecord, "\(question)")
        }
    }

    // MARK: Helpers

    /// Each question at the cosine of its record, fresh.
    private func expectFound(_ items: [(String, String, String)], forbidsOthers: Bool = true) async throws {
        let vectors = Dictionary(uniqueKeysWithValues: items.map { ($0.0, Self.vector(of: $0.1)) })
        let fixture = try await HybridRetrievalFixture(notes: Self.corpus, queryVectors: vectors)
        defer { fixture.removeTemporaryFiles() }
        var missed = [String]()
        for (question, _, marker) in items {
            try await fixture.ask(question)
            if !fixture.lastPromptText.contains(marker) || (forbidsOthers && fixture.lastPromptText.contains("PRIVATE-LEAK")) {
                let gate = fixture.traces.last?.gate
                missed.append("\(question) [\(gate?.lexicalReason ?? "-") / \(gate?.strictTierClause ?? "-") / \(gate?.semanticReason ?? "-")]")
            }
        }
        #expect(missed.isEmpty, "\(missed.count) of \(items.count) missed: \(missed)")
    }
}
