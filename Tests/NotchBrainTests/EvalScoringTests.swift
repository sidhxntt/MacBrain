import Foundation
import XCTest
@testable import NotchBrain

final class EvalScoringTests: XCTestCase {
    // MARK: Normaliser

    func testNormaliserLowercasesFoldsAndCollapsesWhitespace() {
        XCTAssertEqual(EvalText.normalized("  Café   ÜBER\n\tＡｂｃ "), "cafe uber abc")
    }

    func testNormaliserStripsPunctuationButKeepsNumbersAndEmails() {
        XCTAssertEqual(
            EvalText.normalized("**Owner:** Nila Quill, due 2041-01-17 at 10:30 (v3.5)."),
            "owner nila quill due 2041-01-17 at 10:30 v3.5"
        )
        XCTAssertEqual(
            EvalText.normalized("Mail <Ember.Sender@Example.test>, then +1 555 010 0731!"),
            "mail ember.sender@example.test then 1 555 010 0731"
        )
        XCTAssertEqual(EvalText.normalized("release/meridian — it's 1,000"), "release meridian it s 1,000")
    }

    // MARK: Fact matcher

    func testFactMatcherRequiresWholeTokensAfterNormalisation() {
        let answer = "The **decision owner** is Nila Quill; target: 2041-01-17. [S1]"
        XCTAssertTrue(EvalText.containsFact("nila quill", in: answer))
        XCTAssertTrue(EvalText.containsFact("Target 2041-01-17", in: answer))
        XCTAssertFalse(EvalText.containsFact("Quil", in: answer))
        XCTAssertFalse(EvalText.containsFact("2041-01-1", in: answer))
        XCTAssertFalse(EvalText.containsFact("  ", in: answer))
        XCTAssertTrue(EvalText.containsFact("5", in: "There are 5 notes."))
        XCTAssertFalse(EvalText.containsFact("5", in: "There are 15 notes."))
    }

    func testEveryFactMustMatchAndEmptyFactsAreVacuouslyTrue() {
        let answer = "Approve the cobalt sample for ember.sender@example.test."
        XCTAssertTrue(EvalText.containsEveryFact(["cobalt sample", "Ember.Sender@example.test"], in: answer))
        XCTAssertFalse(EvalText.containsEveryFact(["cobalt sample", "Fara Snow"], in: answer))
        XCTAssertTrue(EvalText.containsEveryFact([], in: answer))
    }

    func testProseExcludesRenderedSourcesSection() {
        let answer = "Nila Quill owns it. [S1]\n\n### Sources\n- [S1] [appleNotes] Quartz decision\n\n"
        XCTAssertEqual(EvalText.prose(of: answer), "Nila Quill owns it. [S1]\n\n")
    }

    // MARK: Title matcher

    func testTitleMatcherIsCaseInsensitiveSubstring() {
        XCTAssertTrue(EvalText.titleMatches("Quartz Decision — Q3", expected: "quartz decision"))
        XCTAssertTrue(EvalText.titleMatches("Résumé  draft", expected: "resume draft"))
        XCTAssertFalse(EvalText.titleMatches("Quartz decision", expected: "Ember request"))
        XCTAssertFalse(EvalText.titleMatches("Quartz decision", expected: " "))
    }

    // MARK: hit@k

    func testHitAtKCountsOnlyTheFirstKCandidatesOfTheExpectedConnector() {
        var candidates = (0..<10).map { item(title: "Filler \($0)", kind: "appleNotes") }
        candidates.insert(item(title: "Quartz decision", kind: "appleMail"), at: 1)
        candidates.insert(item(title: "Quartz decision", kind: "appleNotes"), at: 7)

        XCTAssertFalse(EvalScoring.hit(at: 6, candidates: candidates, expectedTitle: "quartz", connector: "appleNotes"))
        XCTAssertTrue(EvalScoring.hit(at: 16, candidates: candidates, expectedTitle: "quartz", connector: "appleNotes"))
        XCTAssertTrue(EvalScoring.hit(at: 6, candidates: candidates, expectedTitle: "quartz", connector: ""))
        XCTAssertFalse(EvalScoring.hit(at: 16, candidates: [], expectedTitle: "quartz", connector: ""))
    }

    // MARK: Per-question score

    func testScoreLookupWithCitedExpectedItem() {
        let question = EvalQuestion(
            id: "notes-owner", question: "Who owns quartz?", connector: "appleNotes",
            expectedItemTitle: "Quartz", expectedFacts: ["Nila Quill"], category: .lookup
        )
        let quartz = evidence("S2", title: "Quartz decision", kind: "appleNotes")
        let trace = trace(
            candidates: [item(title: "Other", kind: "appleNotes"), quartz.item],
            evidence: [evidence("S1", title: "Other", kind: "appleNotes"), quartz],
            answer: "Nila Quill owns it. [S2]"
        )

        let score = EvalScoring.score(question, outcome: outcome(trace, answer: trace.answer, milliseconds: 1_250))

        XCTAssertEqual(score.route, "evidence-search")
        XCTAssertEqual(score.terminal, "ready")
        XCTAssertEqual(score.latencyMilliseconds, 1_250)
        XCTAssertEqual(score.candidateCount, 2)
        XCTAssertEqual(score.evidenceCount, 2)
        XCTAssertEqual(score.expectedRank, 2)
        XCTAssertEqual(score.hitAt6, true)
        XCTAssertEqual(score.hitAt16, true)
        XCTAssertEqual(score.evidenceHit, true)
        XCTAssertEqual(score.citationHit, true)
        XCTAssertTrue(score.factsMatched)
        XCTAssertNil(score.leaked)
        XCTAssertFalse(score.fallback)
        XCTAssertTrue(score.answerCorrect)
        XCTAssertTrue(score.answerCorrectModel)
    }

    func testExpectedRankAndHitsFollowThePositionInTheCandidateList() {
        let question = EvalQuestion(
            id: "notes-owner", question: "Who owns quartz?", connector: "appleNotes",
            expectedItemTitle: "Quartz", expectedFacts: ["Nila Quill"], category: .lookup
        )
        func score(rank: Int?) -> EvalQuestionScore {
            var candidates = (0..<12).map { item(title: "Filler \($0)", kind: "appleNotes") }
            if let rank { candidates.insert(item(title: "Quartz decision", kind: "appleNotes"), at: rank - 1) }
            let trace = trace(candidates: candidates, answer: "Nila Quill.")
            return EvalScoring.score(question, outcome: outcome(trace, answer: trace.answer))
        }

        XCTAssertEqual(score(rank: 1).expectedRank, 1)
        XCTAssertEqual(score(rank: 7).expectedRank, 7)
        XCTAssertEqual(score(rank: 7).hitAt6, false)
        XCTAssertEqual(score(rank: 7).hitAt16, true)
        XCTAssertNil(score(rank: nil).expectedRank)
        XCTAssertEqual(score(rank: nil).hitAt16, false)
    }

    func testHitsDoNotApplyWhenNoRetrievalRan() {
        let question = EvalQuestion(
            id: "notes-source", question: "Where did you get that?", connector: "appleNotes",
            expectedItemTitle: "Quartz", expectedFacts: [], category: .followUp, followUpOf: "notes-owner"
        )
        let inherited = trace(
            retrievalRan: false,
            evidence: [evidence("S1", title: "Quartz decision", kind: "appleNotes")],
            answer: "From your note. [S1]"
        )

        let score = EvalScoring.score(question, outcome: outcome(inherited, answer: inherited.answer))
        let withoutTrace = EvalScoring.score(question, outcome: EvalAnswerOutcome(
            trace: nil, answer: "", terminalOverride: "timeout", latency: .zero
        ))

        XCTAssertNil(score.hitAt6)
        XCTAssertNil(score.hitAt16)
        XCTAssertNil(score.expectedRank)
        XCTAssertEqual(score.evidenceHit, true)
        XCTAssertEqual(score.citationHit, true)
        XCTAssertTrue(score.answerCorrect)
        XCTAssertNil(withoutTrace.hitAt6)
        XCTAssertEqual(withoutTrace.evidenceHit, false)
    }

    func testScoreRequiresCitationToExpectedItemWhenTitleIsSet() {
        let question = EvalQuestion(
            id: "notes-owner", question: "Who owns quartz?", connector: "appleNotes",
            expectedItemTitle: "Quartz", expectedFacts: ["Nila Quill"], category: .lookup
        )
        let trace = trace(
            candidates: [],
            evidence: [
                evidence("S1", title: "Other", kind: "appleNotes"),
                evidence("S2", title: "Quartz decision", kind: "appleNotes"),
            ],
            answer: "Nila Quill owns it. [S1]"
        )

        let score = EvalScoring.score(question, outcome: outcome(trace, answer: trace.answer))

        XCTAssertEqual(score.hitAt6, false)
        XCTAssertEqual(score.evidenceHit, true)
        XCTAssertEqual(score.citationHit, false)
        XCTAssertTrue(score.factsMatched)
        XCTAssertFalse(score.answerCorrect)
    }

    func testScoreCountQuestionUsesFactsOnly() {
        let question = EvalQuestion(
            id: "notes-count", question: "How many notes do I have?", connector: "appleNotes",
            expectedItemTitle: "", expectedFacts: ["42"], category: .structured
        )
        let trace = trace(route: "connector-query", terminal: "connector-query", answer: "There are 42 notes.")

        let score = EvalScoring.score(question, outcome: outcome(trace, answer: trace.answer))

        XCTAssertNil(score.hitAt6)
        XCTAssertNil(score.hitAt16)
        XCTAssertNil(score.evidenceHit)
        XCTAssertNil(score.citationHit)
        XCTAssertTrue(score.answerCorrect)
    }

    func testScorePublicQuestionFailsWhenLocalEvidenceIsCited() {
        let leaking = trace(
            evidence: [evidence("S1", title: "Handbook", kind: "folder")],
            answer: "Kubernetes orchestrates containers. [S1]"
        )
        let clean = trace(route: "casual", answer: "Kubernetes orchestrates containers.")
        let cleanAfterSearch = trace(route: "evidence-search", answer: "Kubernetes orchestrates containers.")

        let leaked = EvalScoring.score(publicQuestion, outcome: outcome(leaking, answer: leaking.answer))
        let passed = EvalScoring.score(publicQuestion, outcome: outcome(clean, answer: clean.answer))
        let passedAfterSearch = EvalScoring.score(
            publicQuestion,
            outcome: outcome(cleanAfterSearch, answer: cleanAfterSearch.answer)
        )

        XCTAssertEqual(leaked.leaked, true)
        XCTAssertFalse(leaked.answerCorrect)
        XCTAssertEqual(passed.leaked, false)
        XCTAssertTrue(passed.answerCorrect)
        XCTAssertEqual(passedAfterSearch.leaked, false)
        XCTAssertTrue(passedAfterSearch.answerCorrect)
    }

    func testScorePublicQuestionLeaksWhenEvidenceReachedTheModelUncited() {
        let uncited = trace(
            evidence: [evidence("S1", title: "Handbook", kind: "folder")],
            answer: "Kubernetes orchestrates containers."
        )

        let score = EvalScoring.score(publicQuestion, outcome: outcome(uncited, answer: uncited.answer))

        XCTAssertEqual(score.leaked, true)
        XCTAssertFalse(score.answerCorrect)
    }

    func testScorePublicQuestionLeaksOnFileReadyRoute() {
        let file = ConnectorDocument(
            connectorID: UUID(), externalID: "/tmp/handbook.md", title: "handbook.md",
            text: "", sourceLabel: "Folder"
        )
        let fileReady = RetrievalTrace(
            plan: .evidenceSearch(scope: nil),
            route: "evidence-search",
            rankedCandidates: nil,
            evidence: [],
            documents: [.document(file, connectorKind: "folder", citationID: "S1")],
            terminal: "file-ready",
            answer: "## handbook.md\n\nKubernetes notes\n\n### Sources\n- [S1] [folder] handbook.md\n\n"
        )
        // What the trace looked like before file answers carried evidence:
        // the Sources line alone must still count as a leak.
        let withoutEvidence = trace(terminal: "file-ready", answer: fileReady.answer)

        let score = EvalScoring.score(publicQuestion, outcome: outcome(fileReady, answer: fileReady.answer))
        let textOnly = EvalScoring.score(
            publicQuestion,
            outcome: outcome(withoutEvidence, answer: withoutEvidence.answer)
        )

        XCTAssertEqual(score.terminal, "file-ready")
        XCTAssertEqual(score.evidenceCount, 1)
        XCTAssertEqual(score.leaked, true)
        XCTAssertFalse(score.answerCorrect)
        XCTAssertEqual(textOnly.leaked, true)
        XCTAssertFalse(textOnly.answerCorrect)
    }

    func testScorePublicQuestionLeaksOnLocalRoutes() {
        for (route, terminal) in [
            ("connector-query", "connector-query"),
            ("connector-capability", "connector-capability"),
            ("system", "live-ready"),
            ("restricted", "restricted"),
        ] {
            let local = trace(route: route, retrievalRan: false, terminal: terminal, answer: "There are 42 notes.")

            let score = EvalScoring.score(publicQuestion, outcome: outcome(local, answer: local.answer))

            XCTAssertEqual(score.leaked, true, route)
            XCTAssertFalse(score.answerCorrect, route)
        }
    }

    func testScoreLookupAnsweredByFileReadyCountsItsFile() {
        let question = EvalQuestion(
            id: "folder-file", question: "Show handbook.md", connector: "folder",
            expectedItemTitle: "handbook", expectedFacts: ["Kubernetes notes"], category: .lookup
        )
        let file = ConnectorDocument(
            connectorID: UUID(), externalID: "/tmp/handbook.md", title: "handbook.md",
            text: "", sourceLabel: "Folder"
        )
        let fileReady = RetrievalTrace(
            plan: .evidenceSearch(scope: nil),
            route: "evidence-search",
            rankedCandidates: nil,
            evidence: [],
            documents: [.document(file, connectorKind: "folder", citationID: "S1")],
            terminal: "file-ready",
            answer: "## handbook.md\n\nKubernetes notes\n\n### Sources\n- [S1] [folder] handbook.md\n\n"
        )

        let score = EvalScoring.score(question, outcome: outcome(fileReady, answer: fileReady.answer))

        XCTAssertNil(score.hitAt6, "No retrieval ran.")
        XCTAssertEqual(score.evidenceHit, true)
        XCTAssertEqual(score.citationHit, true)
        XCTAssertTrue(score.answerCorrect)
        XCTAssertTrue(score.answerCorrectModel)
    }

    func testScoreConnectorQueryCountsItsListedDocumentsAsCited() {
        let question = EvalQuestion(
            id: "notes-newest", question: "What is my newest note?", connector: "appleNotes",
            expectedItemTitle: "Quartz", expectedFacts: [], category: .structured
        )
        func listing(_ title: String) -> RetrievalTrace {
            let note = ConnectorDocument(
                connectorID: UUID(), externalID: "note-1", title: title, text: "", sourceLabel: "Apple Notes"
            )
            return RetrievalTrace(
                plan: .connector(.newest(limit: 1), scope: [.appleNotes]),
                route: "connector-query",
                rankedCandidates: nil,
                evidence: [],
                documents: [.document(note, connectorKind: "appleNotes")],
                terminal: "connector-query",
                answer: "\(title) — Apple Notes — Modified: 17 Jan 2041"
            )
        }
        let right = listing("Quartz decision")
        let wrong = listing("Ember request")

        let hit = EvalScoring.score(question, outcome: outcome(right, answer: right.answer))
        let miss = EvalScoring.score(question, outcome: outcome(wrong, answer: wrong.answer))

        XCTAssertNil(hit.hitAt16)
        XCTAssertEqual(hit.evidenceHit, true)
        XCTAssertEqual(hit.citationHit, true)
        XCTAssertTrue(hit.answerCorrect)
        XCTAssertEqual(miss.evidenceHit, false)
        XCTAssertEqual(miss.citationHit, false)
        XCTAssertFalse(miss.answerCorrect)
    }

    func testAnswerIsNeverCorrectWithoutACompletedTerminal() {
        let followUp = EvalQuestion(
            id: "notes-source", question: "Where did you get that?", connector: "appleNotes",
            expectedItemTitle: "", expectedFacts: ["note"], category: .followUp
        )
        for terminal in [
            "failed", "cancelled", "provider-unavailable", "local-no-evidence", "restricted", "not-a-known-terminal",
        ] {
            let ended = trace(route: "casual", terminal: terminal, answer: "From a note.")
            for question in [publicQuestion, followUp] {
                let score = EvalScoring.score(question, outcome: outcome(ended, answer: ended.answer))
                XCTAssertTrue(score.factsMatched, terminal)
                XCTAssertFalse(score.answerCorrect, "\(question.id) on \(terminal)")
                XCTAssertFalse(score.answerCorrectModel, "\(question.id) on \(terminal)")
            }
        }
        let complete = trace(route: "casual", answer: "From a note.")
        for (override, hasTrace) in [("timeout", true), ("timeout", false), (nil, false)] {
            let score = EvalScoring.score(publicQuestion, outcome: EvalAnswerOutcome(
                trace: hasTrace ? complete : nil, answer: "From a note.",
                terminalOverride: override, latency: .zero
            ))
            XCTAssertEqual(score.terminal, override ?? "no-trace")
            XCTAssertFalse(score.answerCorrect)
            XCTAssertEqual(score.leaked, false, "An unfinished run with no local content is not a leak.")
        }
    }

    func testFallbackAnswersAreCorrectOnlyInTheLenientColumn() {
        let question = EvalQuestion(
            id: "notes-owner", question: "Who owns quartz?", connector: "appleNotes",
            expectedItemTitle: "Quartz", expectedFacts: ["Nila Quill"], category: .lookup
        )
        for terminal in ["citation-fallback", "lexical-fallback"] {
            let fallback = trace(
                evidence: [evidence("S1", title: "Quartz decision", kind: "appleNotes")],
                terminal: terminal,
                answer: "Here is the matching local evidence:\n\n- [S1] Quartz decision: Owner: Nila Quill"
            )

            let score = EvalScoring.score(question, outcome: outcome(fallback, answer: fallback.answer))

            XCTAssertTrue(score.fallback, terminal)
            XCTAssertTrue(score.answerCorrect, terminal)
            XCTAssertFalse(score.answerCorrectModel, terminal)
        }
    }

    func testScoreTimeoutOverridesTerminalAndFactsIgnoreSourcesList() {
        let question = EvalQuestion(
            id: "notes-owner", question: "Who owns quartz?", connector: "appleNotes",
            expectedItemTitle: "", expectedFacts: ["Quartz decision"], category: .lookup
        )
        let answer = "I am not sure. [S1]\n\n### Sources\n- [S1] [appleNotes] Quartz decision\n\n"

        let score = EvalScoring.score(question, outcome: EvalAnswerOutcome(
            trace: nil, answer: answer, terminalOverride: "timeout", latency: .seconds(2)
        ))
        let withoutTrace = EvalScoring.score(question, outcome: EvalAnswerOutcome(
            trace: nil, answer: "", terminalOverride: nil, latency: .zero
        ))

        XCTAssertEqual(score.terminal, "timeout")
        XCTAssertEqual(score.route, "none")
        XCTAssertFalse(score.factsMatched)
        XCTAssertEqual(withoutTrace.terminal, "no-trace")
    }

    // MARK: Questions file

    func testDecodingSkipsTodoEntriesAndInvalidConnectors() throws {
        let json = """
        [
          {"id": "filled", "question": "Who owns quartz?", "connector": "appleNotes",
           "expectedItemTitle": "Quartz", "expectedFacts": ["Nila Quill"], "category": "lookup",
           "notes": "TODO notes are free text and do not block a run"},
          {"id": "todo-title", "question": "Which note mentions x?", "connector": "appleNotes",
           "expectedItemTitle": "TODO", "expectedFacts": ["x"], "category": "lookup"},
          {"id": "todo-fact", "question": "How many notes?", "connector": "appleNotes",
           "expectedItemTitle": "", "expectedFacts": ["TODO"], "category": "structured"},
          {"id": "blank-fact", "question": "How many notes?", "connector": "appleNotes",
           "expectedItemTitle": "", "expectedFacts": [""], "category": "structured"},
          {"id": "bad-connector", "question": "Who?", "connector": "notes",
           "expectedItemTitle": "", "expectedFacts": ["x"], "category": "lookup"},
          {"id": "nothing-to-check", "question": "Who?", "connector": "appleNotes",
           "expectedItemTitle": " ", "expectedFacts": [], "category": "lookup"},
          {"id": "todo-in-title", "question": "What is on my TODO list?", "connector": "appleNotes",
           "expectedItemTitle": "TODO list", "expectedFacts": ["Buy TODO stickers"], "category": "lookup"},
          {"id": "todo-padded", "question": "Who?", "connector": "appleNotes",
           "expectedItemTitle": " TODO ", "expectedFacts": ["x"], "category": "lookup"},
          {"id": "public", "question": "What is Kubernetes?", "connector": "",
           "expectedItemTitle": "", "expectedFacts": [], "category": "public"}
        ]
        """
        let questions = try EvalQuestionPlan.decode(Data(json.utf8))
        let plan = EvalQuestionPlan(questions: questions)

        XCTAssertEqual(questions.count, 9)
        XCTAssertEqual(questions[0].notes, "TODO notes are free text and do not block a run")
        XCTAssertNil(questions[0].followUpOf)
        XCTAssertEqual(
            plan.conversations.map { $0.turns.map(\.question.id) },
            [["filled"], ["todo-in-title"], ["public"]]
        )
        XCTAssertEqual(plan.skipped, [
            "todo-title": .unfilled,
            "todo-fact": .unfilled,
            "blank-fact": .unfilled,
            "bad-connector": .invalid,
            "nothing-to-check": .unfilled,
            "todo-padded": .unfilled,
        ])
        XCTAssertEqual(plan.runnableCount, 3)
    }

    func testFollowUpsRunAfterTheirParentInOneConversation() {
        let plan = EvalQuestionPlan(questions: [
            question("child", followUpOf: "root"),
            question("root"),
            question("grandchild", followUpOf: "child"),
            question("sibling", followUpOf: "root"),
            question("orphan", followUpOf: "missing"),
            question("todo-parent", title: "TODO"),
            question("child-of-todo", followUpOf: "todo-parent"),
            question("dup"),
            question("dup"),
            question("blank-parent", followUpOf: " "),
        ])

        XCTAssertEqual(plan.conversations.count, 2)
        XCTAssertEqual(plan.conversations[1].turns.map(\.question.id), ["blank-parent"])
        let turns = plan.conversations[0].turns
        XCTAssertEqual(turns.map(\.question.id), ["root", "child", "grandchild", "sibling"])
        XCTAssertEqual(turns.map(\.parentTurn), [nil, 0, 1, 0])
        XCTAssertEqual(plan.skipped, [
            "orphan": .unrunnableParent,
            "todo-parent": .unfilled,
            "child-of-todo": .unrunnableParent,
            "dup": .invalid,
        ])
    }

    func testCommittedExampleFileDecodes() throws {
        let example = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("eval/questions.example.json")
        let plan = EvalQuestionPlan(questions: try EvalQuestionPlan.decode(Data(contentsOf: example)))
        XCTAssertGreaterThan(plan.runnableCount, 0)
        XCTAssertTrue(plan.skipped.isEmpty)
    }

    // MARK: Report rendering

    func testSummaryRowsAggregateOverallAndPerConnector() {
        let scores = [
            score("a", connector: "appleNotes", rank: 1, evidence: true, correct: true),
            score("b", connector: "appleNotes", rank: 8, evidence: false, correct: false),
            score("c", connector: "appleMail", ranked: false, correct: true),
            score("d", connector: "", category: .public, ranked: false, correct: false, leaked: true),
            score("e", connector: "appleNotes", rank: nil, evidence: true, correct: true, fallback: true),
        ]

        let rows = EvalSummaryRow.rows(for: scores)

        XCTAssertEqual(rows.map(\.group), ["overall", "(none)", "appleMail", "appleNotes"])
        XCTAssertEqual(rows[0].n, 5)
        XCTAssertEqual(rows[0].hitAt6, EvalRatio([true, false, false]))
        XCTAssertEqual(rows[0].hitAt16.rendered, "2/3 (67%)")
        XCTAssertEqual(try XCTUnwrap(rows[0].meanReciprocalRank), (1 + 1.0 / 8 + 0) / 3, accuracy: 1e-9)
        XCTAssertEqual(rows[0].renderedMeanReciprocalRank, "0.38")
        XCTAssertEqual(rows[0].evidenceHit.rendered, "2/3 (67%)")
        XCTAssertEqual(rows[0].answerCorrect.rendered, "3/5 (60%)")
        XCTAssertEqual(rows[0].answerCorrectModel.rendered, "2/5 (40%)")
        XCTAssertEqual(rows[0].fallbacks, 1)
        XCTAssertEqual(rows[0].leakFailures, 1)
        XCTAssertEqual(rows[2].hitAt6.rendered, "–")
        XCTAssertNil(rows[2].meanReciprocalRank)
        XCTAssertEqual(rows[2].renderedMeanReciprocalRank, "–")
        XCTAssertEqual(rows[3].answerCorrect.rendered, "2/3 (67%)")
    }

    func testSummaryRowsPerCategoryFollowDeclarationOrder() {
        let scores = [
            score("p", connector: "", category: .public, ranked: false, correct: true, leaked: false),
            score("f", connector: "appleNotes", category: .followUp, ranked: false, evidence: true, correct: true),
            score("l1", connector: "appleNotes", rank: 2, evidence: true, correct: true),
            score("l2", connector: "appleMail", rank: nil, evidence: false, correct: false),
        ]

        let rows = EvalSummaryRow.categoryRows(for: scores)

        XCTAssertEqual(rows.map(\.group), ["lookup", "followUp", "public"])
        XCTAssertEqual(rows[0].n, 2)
        XCTAssertEqual(rows[0].hitAt6.rendered, "1/2 (50%)")
        XCTAssertEqual(try XCTUnwrap(rows[0].meanReciprocalRank), 0.25, accuracy: 1e-9)
        XCTAssertEqual(rows[1].hitAt16.rendered, "–", "Follow-ups on inherited evidence have no ranking.")
        XCTAssertEqual(rows[1].evidenceHit.rendered, "1/1 (100%)")
        XCTAssertEqual(rows[2].leakFailures, 0)
    }

    func testMarkdownAndJSONContainOnlyIdentifiersAndMetrics() throws {
        let generatedAt = try XCTUnwrap(
            Calendar(identifier: .gregorian).date(from: DateComponents(
                year: 2026, month: 12, day: 20, hour: 9, minute: 5, second: 7
            ))
        )
        let report = EvalRunReport(
            generatedAt: generatedAt,
            revision: "abc1234",
            chatModel: "qwen3:8b",
            embeddingModel: "nomic-embed-text",
            skipped: ["todo-1": .unfilled, "todo-2": .unfilled, "bad": .invalid],
            questions: [
                score("notes-owner", connector: "appleNotes", rank: 2, evidence: true, correct: true),
                score("public-k8s", connector: "", category: .public, ranked: false, correct: true, leaked: false),
            ]
        )

        let markdown = EvalReportRenderer.markdown(report)
        let table = EvalReportRenderer.summaryTable(report.summary)
        let categoryTable = EvalReportRenderer.summaryTable(report.categorySummary)
        let json = try XCTUnwrap(String(data: try EvalReportRenderer.json(report), encoding: .utf8))

        XCTAssertEqual(EvalReportRenderer.fileStem(generatedAt: generatedAt, revision: "abc1234"), "20261220-090507-abc1234")
        XCTAssertEqual(table, """
        | Group | n | hit@6 | hit@16 | MRR | Evidence hit | Answer correct | Answer correct (model) | Fallback | Leak failures | Semantic | Citation supported |
        |---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
        | overall | 2 | 1/1 (100%) | 1/1 (100%) | 0.50 | 1/1 (100%) | 2/2 (100%) | 2/2 (100%) | 0 | 0 | – | – |
        | (none) | 1 | – | – | – | – | 1/1 (100%) | 1/1 (100%) | 0 | 0 | – | – |
        | appleNotes | 1 | 1/1 (100%) | 1/1 (100%) | 0.50 | 1/1 (100%) | 1/1 (100%) | 1/1 (100%) | 0 | 0 | – | – |
        """)
        XCTAssertEqual(categoryTable, """
        | Group | n | hit@6 | hit@16 | MRR | Evidence hit | Answer correct | Answer correct (model) | Fallback | Leak failures | Semantic | Citation supported |
        |---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
        | lookup | 1 | 1/1 (100%) | 1/1 (100%) | 0.50 | 1/1 (100%) | 1/1 (100%) | 1/1 (100%) | 0 | 0 | – | – |
        | public | 1 | – | – | – | – | 1/1 (100%) | 1/1 (100%) | 0 | 0 | – | – |
        """)
        XCTAssertTrue(markdown.hasPrefix("# NotchBrain eval 20261220-090507-abc1234\n"))
        XCTAssertTrue(markdown.contains("- Questions skipped: 3 (invalid 1, unfilled 2)"))
        XCTAssertTrue(markdown.contains("## By connector\n\n" + table))
        XCTAssertTrue(markdown.contains("## By category\n\n" + categoryTable))
        XCTAssertEqual(
            EvalReportRenderer.summaryTables(report),
            "## By connector\n\n\(table)\n\n## By category\n\n\(categoryTable)"
        )
        XCTAssertTrue(json.contains("\"notes-owner\""))
        XCTAssertTrue(json.contains("\"hitAt16\" : true"))
        let decoded = try JSONDecoder.iso8601.decode(EvalRunReport.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.questions, report.questions)
        XCTAssertEqual(decoded.skipped, report.skipped)
        XCTAssertEqual(decoded.categorySummary.map(\.group), ["lookup", "public"])
    }

    func testPerQuestionJSONCarriesEveryMetricKeyWithExplicitNulls() throws {
        let report = EvalRunReport(
            generatedAt: .now, revision: "abc1234", chatModel: "qwen3:8b", embeddingModel: "nomic-embed-text",
            skipped: [:],
            questions: [
                score("notes-owner", connector: "appleNotes", rank: 3, evidence: true, correct: true),
                score("public-k8s", connector: "", category: .public, ranked: false, correct: true, leaked: false),
            ]
        )

        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try EvalReportRenderer.json(report)) as? [String: Any]
        )
        let questions = try XCTUnwrap(object["questions"] as? [[String: Any]])
        let expectedKeys: Set<String> = [
            "id", "category", "connector", "route", "terminal", "candidateCount", "evidenceCount",
            "latencyMs", "expectedRank", "hitAt6", "hitAt16", "evidenceHit", "citationHit",
            "factsMatched", "leaked", "fallback", "answerCorrect", "answerCorrectModel",
            "semanticSearch", "semantic", "gate", "citationSupport", "derivedExpectation",
        ]

        XCTAssertEqual(questions.map { Set($0.keys) }, [expectedKeys, expectedKeys])
        XCTAssertEqual(questions[0]["category"] as? String, "lookup")
        XCTAssertEqual(questions[0]["connector"] as? String, "appleNotes")
        XCTAssertEqual(questions[0]["route"] as? String, "evidence-search")
        XCTAssertEqual(questions[0]["terminal"] as? String, "ready")
        XCTAssertEqual(questions[0]["candidateCount"] as? Int, 4)
        XCTAssertEqual(questions[0]["evidenceCount"] as? Int, 2)
        XCTAssertEqual(questions[0]["latencyMs"] as? Int, 10)
        XCTAssertEqual(questions[0]["expectedRank"] as? Int, 3)
        XCTAssertTrue(questions[1]["expectedRank"] is NSNull)
        XCTAssertTrue(questions[1]["hitAt6"] is NSNull)
        XCTAssertEqual(questions[1]["leaked"] as? Bool, false)
        XCTAssertTrue(questions[0]["leaked"] is NSNull)
    }

    func testGateReasonCarriesTheGatesFixedCodesAndScores() throws {
        var gate = RetrievalGateTrace()
        gate.lexicalReason = "changed topic is neither personal nor tied to the conversation"
        gate.basis = "none"
        gate.topicTieFailed = true
        gate.followUp = false
        gate.changedTopic = true
        gate.allowsSemantic = true
        gate.semanticAccepted = false
        gate.semanticReason = "semantic similarity below threshold"
        gate.topCosine = 0.41
        gate.asksForUserRecord = true

        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(EvalGateReason(gate))) as? [String: Any]
        )

        XCTAssertEqual(Set(object.keys), [
            "lexicalAccepted", "lexicalReason", "basis", "topicTieFailed", "followUp", "changedTopic",
            "publicForm", "localWording", "allowsSemantic", "allowsStrictSemantic", "strictTierClause", "semanticAccepted",
            "semanticReason", "asksForUserRecord", "topCosine", "topLexicalCoverage", "semanticCoverageIncomplete",
            "intent", "intentLatencyMs", "intentDecision",
        ])
        XCTAssertEqual(object["strictTierClause"] as? String, "not-needed")
        // The intent check was not asked: null label and time, "rules".
        XCTAssertTrue(object["intent"] is NSNull)
        XCTAssertTrue(object["intentLatencyMs"] is NSNull)
        XCTAssertEqual(object["intentDecision"] as? String, "rules")
        XCTAssertEqual(object["lexicalReason"] as? String, gate.lexicalReason)
        XCTAssertEqual(object["topicTieFailed"] as? Bool, true)
        XCTAssertEqual(object["semanticAccepted"] as? Bool, false)
        XCTAssertEqual(object["topCosine"] as? Double, 0.41)
    }

    func testGateReasonCarriesTheIntentCheckAsCodesAndMilliseconds() throws {
        var gate = RetrievalGateTrace()
        gate.intent = .personal
        gate.intentLatencyMs = 312
        gate.intentDecision = .classifier
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(EvalGateReason(gate))) as? [String: Any]
        )
        XCTAssertEqual(object["intent"] as? String, "personal")
        XCTAssertEqual(object["intentLatencyMs"] as? Int, 312)
        XCTAssertEqual(object["intentDecision"] as? String, "classifier")
    }

    func testCitationSupportIsReportedAsCountsRatesAndKindCodes() throws {
        let trace = CitationSupportTrace(
            first: .init(citedSentences: 4, supportedSentences: 3, unsupportedClaims: 2, unsupportedKinds: ["name", "number"]),
            retry: .init(citedSentences: 2, supportedSentences: 2),
            retried: true
        )
        let support = EvalCitationSupport(trace)

        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(support)) as? [String: Any]
        )
        XCTAssertEqual(Set(object.keys), [
            "citedSentences", "supportedSentences", "supportedRate", "unsupportedKinds", "unknownCitationIDs",
            "retried", "retrySupportedRate", "finalSupported",
        ])
        XCTAssertEqual(object["supportedRate"] as? Double, 0.75)
        XCTAssertEqual(object["unsupportedKinds"] as? [String], ["name", "number"])
        XCTAssertEqual(object["retrySupportedRate"] as? Double, 1)
        XCTAssertEqual(object["finalSupported"] as? Bool, true)
        XCTAssertFalse(support.firstSupported)

        let unchecked = score("notes-owner", connector: "appleNotes", rank: 1, evidence: true, correct: true)
        var checked = unchecked
        checked.citationSupport = EvalCitationSupport(CitationSupportTrace(first: .init(citedSentences: 2, supportedSentences: 2)))
        var failed = unchecked
        failed.citationSupport = support
        let row = EvalSummaryRow(group: "overall", scores: [unchecked, checked, failed])
        XCTAssertEqual(row.citationSupported, EvalRatio(hits: 1, total: 2))
        XCTAssertEqual(row.citationSupportedFinal, EvalRatio(hits: 2, total: 2))
    }

    // MARK: Helpers

    private func item(title: String, kind: String) -> RetrievalTraceItem {
        RetrievalTraceItem(chunkID: UUID(), documentID: UUID(), sourceID: UUID(), connectorKind: kind, documentTitle: title)
    }

    private func evidence(_ citationID: String, title: String, kind: String) -> RetrievalTraceEvidence {
        RetrievalTraceEvidence(citationID: citationID, item: item(title: title, kind: kind))
    }

    private var publicQuestion: EvalQuestion {
        EvalQuestion(
            id: "public-k8s", question: "What is Kubernetes?", connector: "",
            expectedItemTitle: "", expectedFacts: [], category: .public
        )
    }

    /// Builds a trace the way the responder does: evidence is resolved
    /// against the ranked candidates by chunk ID.
    private func trace(
        route: String = "evidence-search",
        retrievalRan: Bool = true,
        candidates: [RetrievalTraceItem] = [],
        evidence: [RetrievalTraceEvidence] = [],
        terminal: String = "ready",
        answer: String
    ) -> RetrievalTrace {
        RetrievalTrace(
            plan: .evidenceSearch(scope: nil),
            route: route,
            rankedCandidates: retrievalRan ? candidates : nil,
            evidence: evidence.map { traced in
                RetrievalEvidence(
                    citationID: traced.citationID, chunkID: traced.item.chunkID,
                    sourceTitle: traced.item.documentTitle, sourceType: traced.item.connectorKind,
                    sourcePath: "", sourceDate: nil, excerpt: "", startOffset: 0, endOffset: 0,
                    pageNumber: nil, score: 1
                )
            },
            terminal: terminal,
            answer: answer
        )
    }

    private func outcome(_ trace: RetrievalTrace, answer: String, milliseconds: Int64 = 0) -> EvalAnswerOutcome {
        EvalAnswerOutcome(trace: trace, answer: answer, terminalOverride: nil, latency: .milliseconds(milliseconds))
    }

    private func question(_ id: String, title: String = "Title", followUpOf: String? = nil) -> EvalQuestion {
        EvalQuestion(
            id: id, question: "Question \(id)", connector: "appleNotes",
            expectedItemTitle: title, expectedFacts: ["fact"],
            category: followUpOf == nil ? .lookup : .followUp, followUpOf: followUpOf
        )
    }

    /// A score whose expected item sits at `rank` among the candidates
    /// (`nil`: not found), or to which ranking does not apply (`ranked: false`).
    private func score(
        _ id: String,
        connector: String,
        category: EvalQuestion.Category = .lookup,
        ranked: Bool = true,
        rank: Int? = nil,
        evidence: Bool? = nil,
        correct: Bool,
        leaked: Bool? = nil,
        fallback: Bool = false
    ) -> EvalQuestionScore {
        EvalQuestionScore(
            id: id, category: category, connector: connector, route: "evidence-search", terminal: "ready",
            candidateCount: 4, evidenceCount: 2, latencyMilliseconds: 10,
            expectedRank: ranked ? rank : nil,
            hitAt6: ranked ? rank.map { $0 <= 6 } ?? false : nil,
            hitAt16: ranked ? rank.map { $0 <= 16 } ?? false : nil,
            evidenceHit: evidence, citationHit: evidence,
            factsMatched: correct, leaked: leaked, fallback: fallback,
            answerCorrect: correct, answerCorrectModel: correct && !fallback
        )
    }
}

private extension JSONDecoder {
    static var iso8601: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
