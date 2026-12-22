import Testing
@testable import NotchBrain

struct LocalQueryPlannerTests {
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

    @Test
    func userVisibleConnectionNameCanSelectScope() {
        let record = ConnectorRecord(
            kind: .folder,
            displayName: "Project Atlas",
            configuration: .init()
        )
        let plan = LocalQueryPlanner().plan(
            prompt: "What does Project Atlas say about ORBIT?",
            records: [record],
            conversation: []
        )
        #expect(plan == .evidenceSearch(scope: [.folder]))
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
