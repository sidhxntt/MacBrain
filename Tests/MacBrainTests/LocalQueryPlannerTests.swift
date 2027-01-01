import Testing
@testable import MacBrain

struct LocalQueryPlannerTests {
    /// "what's" is a public opener since Task 8, so a record question in it
    /// must still plan as its spelled-out form does, and both route when a
    /// date phrase or a recency word follows the opener (Task 8 fix round 5,
    /// merge with typed operations).
    @Test("A contraction plans like its spelled-out form", arguments: [
        ("What's due tomorrow?", "What is due tomorrow?"),
        ("What's due today?", "What is due today?"),
        ("What's the latest email?", "What is the latest email?"),
        ("What's the newest text message?", "What is the newest text message?"),
        ("What's overdue this week?", "What is overdue this week?"),
        ("What's on my calendar on Friday?", "What is on my calendar on Friday?"),
        ("What're my meetings tomorrow?", "What are my meetings tomorrow?"),
        ("What's the most recent email from Riya?", "What is the most recent email from Riya?"),
        ("What's due next week?", "What is due next week?"),
        ("Who's emailed me since Monday?", "Who has emailed me since Monday?"),
    ])
    func contractionPlansLikeItsSpelledOutForm(contracted: String, spelled: String) {
        let planner = LocalQueryPlanner(dateResolver: DatePhraseResolver())
        let short = planner.plan(prompt: contracted, records: [], conversation: [])
        let long = planner.plan(prompt: spelled, records: [], conversation: [])
        #expect(short == long, "\(contracted)")
        if contracted.contains("due") || contracted.contains("latest") || contracted.contains("newest") {
            guard case .connector = short else {
                Issue.record("\(contracted) did not route to a connector: \(short)")
                return
            }
        }
    }

    @Test("A definition of a connector noun is not a typed operation", arguments: [
        "What's a meeting?", "What is an email?", "What are reminders?", "What's a text message?",
        "What is the latest event in Formula 1?",
    ])
    func definitionOfAConnectorNounIsNotTyped(prompt: String) {
        let plan = LocalQueryPlanner().plan(prompt: prompt, records: [], conversation: [])
        if case .connector = plan { Issue.record("\(prompt) routed: \(plan)") }
    }

    @Test(
        "Note count paraphrases produce the same structured plan",
        arguments: [
            "How many notes do I have?",
            "What is the total number of Apple Notes?",
            "Give me my note count",
        ]
    )
    func plansNotesCount(prompt: String) {
        let plan = LocalQueryPlanner().plan(prompt: prompt, records: [], conversation: [])
        #expect(plan == .connector(.count, scope: [.appleNotes]))
    }

    @Test("First-person Photos index count is a structured Photos query")
    func plansPhotosIndexCount() {
        let plan = LocalQueryPlanner().plan(
            prompt: "How many photos do I have indexed?",
            records: [],
            conversation: []
        )

        #expect(plan == .connector(.count, scope: [.photos]))
    }

    @Test("Public Photos-framework counts do not activate a local source")
    func publicPhotosCountRemainsEvidenceSearch() {
        let plan = LocalQueryPlanner().plan(
            prompt: "How many photos can the Photos framework fetch?",
            records: [],
            conversation: []
        )

        #expect(plan == .evidenceSearch(scope: nil))
    }

    @Test(
        "Natural content questions always reach the evidence probe",
        arguments: [
            "Who sent the message about ORBIT?",
            "What did the conversation decide?",
            "Summarize the launch handoff",
            "What is the capital of Japan?",
        ]
    )
    func naturalContentQuestionsProbeEvidence(prompt: String) {
        let plan = LocalQueryPlanner().plan(prompt: prompt, records: [], conversation: [])
        #expect(plan == .evidenceSearch(scope: nil))
    }

    @Test
    func explicitSourcesOnlyNarrowEvidenceScope() {
        let plan = LocalQueryPlanner().plan(
            prompt: "Compare ORBIT in Notes and Mail",
            records: [],
            conversation: []
        )
        #expect(plan == .evidenceSearch(scope: [.appleNotes, .appleMail]))
    }

    @Test(
        "Every connector has user-facing vocabulary",
        arguments: [
            PlannerScopeCase(prompt: "Search Apple Notes for ORBIT", kind: .appleNotes),
            PlannerScopeCase(prompt: "Search my emails for ORBIT", kind: .appleMail),
            PlannerScopeCase(prompt: "Search my calendar events for ORBIT", kind: .calendar),
            PlannerScopeCase(prompt: "Search my reminders for ORBIT", kind: .reminders),
            PlannerScopeCase(prompt: "Search my contacts for ORBIT", kind: .contacts),
            PlannerScopeCase(prompt: "Search my browser history for ORBIT", kind: .browserProfile),
            PlannerScopeCase(prompt: "Search iMessage for ORBIT", kind: .messages),
            PlannerScopeCase(prompt: "Search my photos for ORBIT", kind: .photos),
            PlannerScopeCase(prompt: "Search my Apple Books for ORBIT", kind: .books),
            PlannerScopeCase(prompt: "Search my connected folder for ORBIT", kind: .folder),
            PlannerScopeCase(prompt: "Search this git repository for ORBIT", kind: .gitRepository),
        ]
    )
    func resolvesEveryConnector(item: PlannerScopeCase) {
        let plan = LocalQueryPlanner().plan(prompt: item.prompt, records: [], conversation: [])
        #expect(plan == .evidenceSearch(scope: [item.kind]))
    }

    /// A folder's name is often a project's name, which mails and messages
    /// are about too: it selects the folder only beside a word for one.
    @Test("A folder or repository name limits the search only when the question asks for files", arguments: [
        ("What does Project Atlas say about ORBIT?", SourceConnectorKind.folder, false),
        ("Which error code does Project Atlas show for ORBIT?", .folder, false),
        ("Which error code does Project Atlas show for ORBIT?", .gitRepository, false),
        ("What does the Project Atlas folder say about ORBIT?", .folder, true),
        ("Which file in Project Atlas mentions ORBIT?", .folder, true),
        ("What does the Project Atlas repo say about ORBIT?", .gitRepository, true),
    ])
    func folderNameSelectsScopeOnlyWithAFileWord(prompt: String, kind: SourceConnectorKind, narrows: Bool) {
        let record = ConnectorRecord(kind: kind, displayName: "Project Atlas", configuration: .init())
        let plan = LocalQueryPlanner().plan(prompt: prompt, records: [record], conversation: [])
        #expect(plan == .evidenceSearch(scope: narrows ? [kind] : nil))
    }

    @Test("The name of any other source still selects it")
    func otherConnectionNamesSelectScope() {
        let record = ConnectorRecord(kind: .messages, displayName: "Family Chats", configuration: .init())
        let plan = LocalQueryPlanner().plan(
            prompt: "What do Family Chats say about ORBIT?",
            records: [record],
            conversation: []
        )
        #expect(plan == .evidenceSearch(scope: [.messages]))
    }

    @Test
    func connectorCapabilityIsSeparateFromContentSearch() {
        let plan = LocalQueryPlanner().plan(
            prompt: "Can you read my Apple Notes?",
            records: [],
            conversation: []
        )
        #expect(plan == .connectorCapability(scope: [.appleNotes]))
    }

    @Test
    func systemQuestionsComposeMultipleDomains() {
        let plan = LocalQueryPlanner().plan(
            prompt: "Show this Mac's RAM, processor, storage, and macOS specifications",
            records: [],
            conversation: []
        )
        #expect(plan == .system(SystemQueryPlan(
            domains: [.memory, .processor, .storage, .operatingSystem, .specifications],
            responseStyle: .synthesizedOverview
        )))
    }

    @Test
    func groundedShortFollowUpKeepsEvidencePath() {
        let conversation = [
            ChatMessage(
                role: .assistant,
                text: "The owner is Riya.",
                groundingSourceIDs: ["S1"]
            )
        ]
        let plan = LocalQueryPlanner().plan(
            prompt: "When was that decided?",
            records: [],
            conversation: conversation
        )
        #expect(plan == .evidenceSearch(scope: nil))
    }

    @Test
    func followUpWithoutASourceInheritsThePreviousQuestionsSource() {
        let conversation = [
            ChatMessage(role: .user, text: "What does my email say about the invoice?"),
            ChatMessage(role: .assistant, text: "It bills 480 dollars. [S1]", groundingSourceIDs: ["S1"]),
        ]
        let planner = LocalQueryPlanner()

        #expect(
            planner.plan(prompt: "When is it due?", records: [], conversation: conversation)
                == .evidenceSearch(scope: [.appleMail])
        )
        #expect(
            planner.plan(prompt: "Is it in my notes too?", records: [], conversation: conversation)
                == .evidenceSearch(scope: [.appleNotes]),
            "A source named in the follow-up wins."
        )
        #expect(
            planner.plan(prompt: "When is the dentist appointment?", records: [], conversation: conversation)
                == .evidenceSearch(scope: nil),
            "A self-contained question does not inherit a source."
        )
        for general in ["What is Kubernetes and how does it work?", "What's Kubernetes?", "Why is the sky blue?"] {
            #expect(
                planner.plan(prompt: general, records: [], conversation: conversation)
                    == .evidenceSearch(scope: nil),
                "A general-knowledge question never gets a source back: \(general)"
            )
        }
        // A general-knowledge form that only points back is a follow-up and
        // stays in the previous question's source.
        for pointer in ["What is it?", "How does it work?"] {
            #expect(
                planner.plan(prompt: pointer, records: [], conversation: conversation)
                    == .evidenceSearch(scope: [.appleMail]),
                "A pure back-reference inherits the source: \(pointer)"
            )
        }
        #expect(
            planner.plan(prompt: "What is Apple Mail?", records: [], conversation: conversation)
                == .evidenceSearch(scope: nil),
            "A general-knowledge form that named a source keeps it cleared."
        )
    }

    @Test
    func selfContainedQuestionAfterAGroundedAnswerIsNotAFollowUp() {
        let conversation = [
            ChatMessage(role: .user, text: "Who owns the launch decision?"),
            ChatMessage(role: .assistant, text: "The owner is Riya. [S1]", groundingSourceIDs: ["S1"]),
        ]
        let planner = LocalQueryPlanner()

        #expect(planner.followUp(prompt: "when is my dentist appointment", conversation: conversation) == nil)
        #expect(
            planner.followUp(prompt: "When was that decided?", conversation: conversation)?.retrievalQuery
                == "Who owns the launch decision?\nWhen was that decided?"
        )
        #expect(planner.followUp(prompt: "When was that decided?", conversation: []) == nil)
    }
}

struct PlannerScopeCase: Sendable, CustomTestStringConvertible {
    let prompt: String
    let kind: SourceConnectorKind

    var testDescription: String { prompt }
}
