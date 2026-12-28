import Foundation
import Testing
@testable import NotchBrain

/// "Which contact …" and "What reminder …": a question-shaped singular
/// record noun scopes the question to that noun's kind, as the plural does
/// ("contacts"), while compounds with a public meaning ("contact lens",
/// "contact sport") and other kinds' singular nouns set no scope (round 5,
/// RC-E). Synthetic content only.
struct RecordNounScopeTests {
    @Test("Which or what before a singular record noun names that kind", arguments: [
        ("Which contact handles the flat I rent?", SourceConnectorKind.contacts),
        ("Which contact is my landlord?", .contacts),
        ("What contact do I call about the boiler?", .contacts),
        ("What contact should I reach for the lease?", .contacts),
        ("Which contact manages the apartment?", .contacts),
        ("Which contact sent me the deposit receipt?", .contacts),
        ("Which contact's number ends in 42?", .contacts),
        ("Which contact for the rental?", .contacts),
        ("So, which contact?", .contacts),
        ("Which reminder is about the passport?", .reminders),
        ("What reminder did I set for the dentist?", .reminders),
        ("Which reminder mentions the plumber?", .reminders),
    ])
    func singularRecordNounScopes(prompt: String, kind: SourceConnectorKind) {
        #expect(SourceVocabulary().scope(in: prompt) == [kind], "\(prompt)")
    }

    @Test("A compound, a verb or another kind's singular noun sets no scope", arguments: [
        "What contact lens is best for dry eyes?",
        "Which contact lenses are best for astigmatism?",
        "Which contact sport has the most injuries?",
        "What contact sports are in the Olympics?",
        "What contact information should a resume include?",
        "Which contact details do recruiters want?",
        "What contact lens solution do opticians recommend?",
        "How do I contact Apple support?",
        "What is a contact?",
        "What is a contact lens made from?",
        "Who should I contact about a lost passport?",
        "What reminder app is best for students?",
        "Which note is middle C?",
        "What event started World War One?",
        "Which book should I read next?",
        "Which email provider is the most private?",
        "Which message did Lincoln deliver at Gettysburg?",
    ])
    func compoundsAndOtherNounsSetNoScope(prompt: String) {
        #expect(SourceVocabulary().scope(in: prompt) == nil, "\(prompt)")
    }

    @Test("The plan searches only the named kind")
    func planSearchesTheNamedKind() {
        let planner = LocalQueryPlanner()
        #expect(planner.plan(prompt: "Which contact handles the flat I rent?", records: [], conversation: [])
            == .evidenceSearch(scope: [.contacts]))
        #expect(planner.plan(prompt: "What contact lens is best for dry eyes?", records: [], conversation: [])
            == .evidenceSearch(scope: nil))
    }

    @Test("A follow-up keeps the kind its question named")
    func followUpKeepsTheNamedKind() {
        let planner = LocalQueryPlanner()
        let conversation = [
            ChatMessage(role: .user, text: "Which contact is my landlord?"),
            ChatMessage(role: .assistant, text: "Dana Whitfield [S1]"),
        ]
        #expect(planner.plan(prompt: "And what is her phone number?", records: [], conversation: conversation)
            == .evidenceSearch(scope: [.contacts]))
    }

    /// The contact shares no word with the question, and every mail is closer
    /// to it by meaning, so unscoped it would never reach the top of the
    /// fused list. Scoped to contacts, it is the evidence.
    @Test("A contact sharing no word with the question reaches the prompt")
    func contactSharingNoWordReachesThePrompt() async throws {
        let mails = (1...12).map { index in
            HybridRetrievalFixture.Note(
                .appleMail, "Rent statement \(index)",
                "The flat rent for month \(index) is due; the boiler and the kitchen sink were checked. Statement \(index).",
                vector: TopicEmbedder.atCosine(0.9),
                metadata: ["sender": "Billing <billing\(index)@example.com>"]
            )
        }
        let contact = HybridRetrievalFixture.Note(
            .contacts, "Dana Whitfield",
            "Dana Whitfield, Harbor Lane Properties, landlord. Phone 555 0142. CONTACT-MARKER-DANA",
            vector: TopicEmbedder.atCosine(0.6)
        )
        let question = "Which contact handles the flat I rent?"
        let fixture = try await HybridRetrievalFixture(
            notes: mails + [contact],
            answers: ["Dana Whitfield handles it [S1]."],
            queryVectors: [question: TopicEmbedder.axis0]
        )
        defer { fixture.removeTemporaryFiles() }

        _ = try await fixture.ask(question)
        let trace = try #require(fixture.traces.last)
        #expect(trace.plan == .evidenceSearch(scope: [.contacts]))
        #expect(trace.evidence.map(\.item.documentTitle).contains("Dana Whitfield"))
        #expect(trace.evidence.allSatisfy { $0.item.connectorKind == SourceConnectorKind.contacts.rawValue })
        #expect(fixture.lastPromptText.contains("CONTACT-MARKER-DANA"))
    }

    /// A general question with a "contact" compound reads no contact, even one
    /// about that very topic.
    @Test("A public contact-lens question reads no local contact")
    func publicContactLensQuestionReadsNoContact() async throws {
        let notes = [
            HybridRetrievalFixture.Note(
                .contacts, "Mira Optics",
                "Mira Optics, optician: daily contact lens for dry eyes, best fit. PRIVATE-LEAK-LENS"
            ),
            HybridRetrievalFixture.Note(.appleNotes, "Groceries", "Milk, eggs, bread. PRIVATE-LEAK-GROCERIES"),
        ]
        let fixture = try await HybridRetrievalFixture(notes: notes)
        defer { fixture.removeTemporaryFiles() }

        for question in [
            "What contact lens is best for dry eyes?",
            "Which contact lenses are best for astigmatism?",
            "Which contact sport has the most injuries?",
        ] {
            _ = try await fixture.ask(question)
            let trace = try #require(fixture.traces.last)
            #expect(trace.plan == .evidenceSearch(scope: nil), "\(question)")
            #expect(trace.evidence.isEmpty, "\(question) passed \(trace.evidence.map(\.item.documentTitle))")
            #expect(!fixture.lastPromptText.contains("PRIVATE-LEAK"), "\(question)")
        }
    }
}
