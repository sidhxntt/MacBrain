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
        XCTAssertEqual(score.hitAt6, true)
        XCTAssertEqual(score.hitAt16, true)
        XCTAssertEqual(score.evidenceHit, true)
        XCTAssertEqual(score.citationHit, true)
        XCTAssertTrue(score.factsMatched)
        XCTAssertNil(score.leaked)
        XCTAssertTrue(score.answerCorrect)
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
        let question = EvalQuestion(
            id: "public-k8s", question: "What is Kubernetes?", connector: "",
            expectedItemTitle: "", expectedFacts: [], category: .public
        )
        let leaking = trace(
            evidence: [evidence("S1", title: "Handbook", kind: "folder")],
            answer: "Kubernetes orchestrates containers. [S1]"
        )
        let clean = trace(route: "casual", answer: "Kubernetes orchestrates containers.")

        let leaked = EvalScoring.score(question, outcome: outcome(leaking, answer: leaking.answer))
        let passed = EvalScoring.score(question, outcome: outcome(clean, answer: clean.answer))

        XCTAssertEqual(leaked.leaked, true)
        XCTAssertFalse(leaked.answerCorrect)
        XCTAssertEqual(passed.leaked, false)
        XCTAssertTrue(passed.answerCorrect)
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
           "expectedItemTitle": "", "expectedFacts": [], "category": "lookup"},
          {"id": "public", "question": "What is Kubernetes?", "connector": "",
           "expectedItemTitle": "", "expectedFacts": [], "category": "public"}
        ]
        """
        let questions = try EvalQuestionPlan.decode(Data(json.utf8))
        let plan = EvalQuestionPlan(questions: questions)

        XCTAssertEqual(questions.count, 6)
        XCTAssertEqual(questions[0].notes, "TODO notes are free text and do not block a run")
        XCTAssertNil(questions[0].followUpOf)
        XCTAssertEqual(plan.conversations.map { $0.turns.map(\.question.id) }, [["filled"], ["public"]])
        XCTAssertEqual(plan.skipped, [
            "todo-title": .unfilled,
            "todo-fact": .unfilled,
            "blank-fact": .unfilled,
            "bad-connector": .invalid,
        ])
        XCTAssertEqual(plan.runnableCount, 2)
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
            score("a", connector: "appleNotes", hit6: true, hit16: true, evidence: true, correct: true),
            score("b", connector: "appleNotes", hit6: false, hit16: true, evidence: false, correct: false),
            score("c", connector: "appleMail", hit6: nil, hit16: nil, evidence: nil, correct: true),
            score("d", connector: "", category: .public, correct: false, leaked: true),
        ]

        let rows = EvalSummaryRow.rows(for: scores)

        XCTAssertEqual(rows.map(\.group), ["overall", "(none)", "appleMail", "appleNotes"])
        XCTAssertEqual(rows[0].n, 4)
        XCTAssertEqual(rows[0].hitAt6, EvalRatio([true, false]))
        XCTAssertEqual(rows[0].hitAt16.rendered, "2/2 (100%)")
        XCTAssertEqual(rows[0].evidenceHit.rendered, "1/2 (50%)")
        XCTAssertEqual(rows[0].answerCorrect.rendered, "2/4 (50%)")
        XCTAssertEqual(rows[0].leakFailures, 1)
        XCTAssertEqual(rows[2].hitAt6.rendered, "–")
        XCTAssertEqual(rows[3].answerCorrect.rendered, "1/2 (50%)")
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
                score("notes-owner", connector: "appleNotes", hit6: true, hit16: true, evidence: true, correct: true),
            ]
        )

        let markdown = EvalReportRenderer.markdown(report)
        let table = EvalReportRenderer.summaryTable(report.summary)
        let json = try XCTUnwrap(String(data: try EvalReportRenderer.json(report), encoding: .utf8))

        XCTAssertEqual(EvalReportRenderer.fileStem(generatedAt: generatedAt, revision: "abc1234"), "20261220-090507-abc1234")
        XCTAssertEqual(table, """
        | Group | n | hit@6 | hit@16 | Evidence hit | Answer correct | Leak failures |
        |---|---:|---:|---:|---:|---:|---:|
        | overall | 1 | 1/1 (100%) | 1/1 (100%) | 1/1 (100%) | 1/1 (100%) | 0 |
        | appleNotes | 1 | 1/1 (100%) | 1/1 (100%) | 1/1 (100%) | 1/1 (100%) | 0 |
        """)
        XCTAssertTrue(markdown.hasPrefix("# NotchBrain eval 20261220-090507-abc1234\n"))
        XCTAssertTrue(markdown.contains("- Questions skipped: 3 (invalid 1, unfilled 2)"))
        XCTAssertTrue(markdown.contains(table))
        XCTAssertTrue(json.contains("\"notes-owner\""))
        XCTAssertTrue(json.contains("\"hitAt16\" : true"))
        let decoded = try JSONDecoder.iso8601.decode(EvalRunReport.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.questions, report.questions)
        XCTAssertEqual(decoded.skipped, report.skipped)
    }

    // MARK: Helpers

    private func item(title: String, kind: String) -> RetrievalTraceItem {
        RetrievalTraceItem(chunkID: UUID(), documentID: UUID(), sourceID: UUID(), connectorKind: kind, documentTitle: title)
    }

    private func evidence(_ citationID: String, title: String, kind: String) -> RetrievalTraceEvidence {
        RetrievalTraceEvidence(citationID: citationID, item: item(title: title, kind: kind))
    }

    /// Builds a trace the way the responder does: evidence is resolved
    /// against the ranked candidates by chunk ID.
    private func trace(
        route: String = "evidence-search",
        candidates: [RetrievalTraceItem] = [],
        evidence: [RetrievalTraceEvidence] = [],
        terminal: String = "ready",
        answer: String
    ) -> RetrievalTrace {
        RetrievalTrace(
            plan: .evidenceSearch(scope: nil),
            route: route,
            rankedCandidates: candidates,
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

    private func score(
        _ id: String,
        connector: String,
        category: EvalQuestion.Category = .lookup,
        hit6: Bool? = nil,
        hit16: Bool? = nil,
        evidence: Bool? = nil,
        correct: Bool,
        leaked: Bool? = nil
    ) -> EvalQuestionScore {
        EvalQuestionScore(
            id: id, connector: connector, category: category, route: "evidence-search", terminal: "ready",
            latencyMilliseconds: 10, candidateCount: 0, evidenceCount: 0,
            hitAt6: hit6, hitAt16: hit16, evidenceHit: evidence, citationHit: evidence,
            factsMatched: correct, leaked: leaked, answerCorrect: correct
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
