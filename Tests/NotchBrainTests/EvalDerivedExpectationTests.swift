import Foundation
import XCTest
@testable import NotchBrain

/// `derive` in the questions file: expected counts and newest or oldest items
/// computed from the database under test, so ground truth written for one
/// snapshot does not score a correct answer on a later, larger one as wrong.
final class EvalDerivedExpectationTests: XCTestCase {
    private var temporaryDirectories = [URL]()

    override func tearDown() {
        for directory in temporaryDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        temporaryDirectories = []
        super.tearDown()
    }

    // MARK: Questions file

    func testDeriveDecodesAndFilesWithoutItStillDecode() throws {
        let json = """
        [
          {"id": "notes-count", "question": "How many notes do I have?", "connector": "appleNotes",
           "expectedItemTitle": "", "expectedFacts": ["26"], "category": "structured",
           "derive": {"operation": "count"}},
          {"id": "mail-newest", "question": "What is my newest email?", "connector": "appleMail",
           "expectedItemTitle": "", "expectedFacts": [], "category": "structured",
           "derive": {"operation": "newest", "limit": 2, "fields": ["title", "metadata.sender"]}},
          {"id": "plain", "question": "Who owns it?", "connector": "appleNotes",
           "expectedItemTitle": "Quartz", "expectedFacts": ["Nila"], "category": "lookup"}
        ]
        """
        let questions = try EvalQuestionPlan.decode(Data(json.utf8))

        XCTAssertEqual(questions[0].derive, EvalDerivedExpectation(.count))
        XCTAssertEqual(
            questions[1].derive,
            EvalDerivedExpectation(.newest, limit: 2, fields: ["title", "metadata.sender"])
        )
        XCTAssertNil(questions[2].derive)
        XCTAssertEqual(EvalQuestionPlan(questions: questions).runnableCount, 3)
        // Round trip: an entry without `derive` writes none.
        let encoded = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(questions[2])) as? [String: Any]
        )
        XCTAssertNil(encoded["derive"])
    }

    func testDeriveEntryNeedsNoWrittenFactsButStillHonoursPlaceholders() {
        let derived = EvalQuestion(
            id: "notes-count", question: "How many notes do I have?", connector: "appleNotes",
            expectedItemTitle: "", expectedFacts: [], category: .structured,
            derive: EvalDerivedExpectation(.count)
        )
        XCTAssertFalse(derived.isUnfilled, "derive gives the entry something to check")

        let staleFacts = EvalQuestion(
            id: "notes-count", question: "How many notes do I have?", connector: "appleNotes",
            expectedItemTitle: "", expectedFacts: [""], category: .structured,
            derive: EvalDerivedExpectation(.count)
        )
        XCTAssertFalse(staleFacts.isUnfilled, "written facts are replaced, so a blank one does not matter")

        for unfilled in [
            EvalQuestion(id: "a", question: "TODO", connector: "appleNotes", expectedItemTitle: "",
                         expectedFacts: [], category: .structured, derive: EvalDerivedExpectation(.count)),
            EvalQuestion(id: "b", question: "How many?", connector: "appleNotes", expectedItemTitle: "",
                         expectedFacts: ["TODO"], category: .structured, derive: EvalDerivedExpectation(.count)),
            EvalQuestion(id: "c", question: "How many?", connector: "appleNotes", expectedItemTitle: "",
                         expectedFacts: [], category: .structured,
                         derive: EvalDerivedExpectation(operation: "TODO")),
            EvalQuestion(id: "d", question: "How many?", connector: "appleNotes", expectedItemTitle: "",
                         expectedFacts: [], category: .structured,
                         derive: EvalDerivedExpectation(.count, connector: " TODO ")),
        ] {
            XCTAssertTrue(unfilled.isUnfilled, unfilled.id)
        }
    }

    func testPlanRejectsInvalidDeriveAndSkipsUnderivableEntriesWithTheirFollowUps() {
        func entry(
            _ id: String,
            connector: String = "appleMail",
            derive: EvalDerivedExpectation?,
            followUpOf: String? = nil
        ) -> EvalQuestion {
            EvalQuestion(
                id: id, question: "Question \(id)?", connector: connector,
                expectedItemTitle: "", expectedFacts: derive == nil ? ["x"] : [], category: .structured,
                followUpOf: followUpOf, derive: derive
            )
        }
        let plan = EvalQuestionPlan(
            questions: [
                entry("count", derive: EvalDerivedExpectation(.count)),
                entry("unknown-operation", derive: EvalDerivedExpectation(operation: "median")),
                entry("unknown-kind", derive: EvalDerivedExpectation(.count, connector: "fax")),
                entry("no-kind", connector: "", derive: EvalDerivedExpectation(.count)),
                entry("limit-zero", derive: EvalDerivedExpectation(.newest, limit: 0)),
                entry("limit-high", derive: EvalDerivedExpectation(.newest, limit: 21)),
                entry("no-fields", derive: EvalDerivedExpectation(.newest, fields: [])),
                entry("bad-field", derive: EvalDerivedExpectation(.oldest, fields: ["body"])),
                entry("bad-key", derive: EvalDerivedExpectation(.oldest, fields: ["metadata.a'b"])),
                entry("own-kind", connector: "", derive: EvalDerivedExpectation(.count, connector: "calendar")),
                entry("calendar-count", connector: "calendar", derive: EvalDerivedExpectation(.count)),
                entry("after-calendar", derive: nil, followUpOf: "calendar-count"),
            ],
            underivable: ["calendar-count"]
        )

        XCTAssertEqual(plan.conversations.map { $0.turns.map(\.question.id) }, [["count"], ["own-kind"]])
        XCTAssertEqual(plan.skipped, [
            "unknown-operation": .invalid,
            "unknown-kind": .invalid,
            "no-kind": .invalid,
            "limit-zero": .invalid,
            "limit-high": .invalid,
            "no-fields": .invalid,
            "bad-field": .invalid,
            "bad-key": .invalid,
            "calendar-count": .underivable,
            "after-calendar": .unrunnableParent,
        ])
    }

    func testOnlySearchableAuthorisedSourcesOfTheKindAreCounted() {
        let ready = ConnectorRecord(kind: .appleMail, displayName: "Mail", configuration: .init(), status: .ready)
        let locked = ConnectorRecord(kind: .appleMail, displayName: "Mail 2", configuration: .init(), status: .needsAuthorization)
        let unverified = ConnectorRecord(kind: .appleMail, displayName: "Mail 3", configuration: .init(), status: .syncing)
        let notes = ConnectorRecord(kind: .appleNotes, displayName: "Notes", configuration: .init(), status: .ready)
        let searchable = { (id: UUID) in
            ConnectorIndexHealth(sourceID: id, initialSyncCompleted: true, lastVerifiedAt: .now)
        }
        let health = [
            ready.id: searchable(ready.id),
            locked.id: searchable(locked.id),
            unverified.id: ConnectorIndexHealth(sourceID: unverified.id, initialSyncCompleted: false),
            notes.id: searchable(notes.id),
        ]

        XCTAssertEqual(
            EvalExpectationDeriver.searchableSourceIDs(
                kind: .appleMail, records: [ready, locked, unverified, notes], health: health
            ),
            [ready.id]
        )
    }

    // MARK: Derivation at scale

    /// A full-index shape: thousands of bulk mails next to a small Notes
    /// source, with undated, deleted and locked mail that must not count.
    func testDerivesCountsAndExtremesFromAnIndexWithThousandsOfMails() async throws {
        let directory = try temporaryDirectory("derive")
        let databaseURL = directory.appendingPathComponent("macbrain.sqlite")
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: try NotchBrainDatabase(url: databaseURL)
        )
        try await repository.bootstrap()
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        let mail = ConnectorRecord(
            kind: .appleMail, displayName: "Mail", configuration: .init(initialSyncCompleted: true),
            status: .ready, lastSuccessfulSync: .now
        )
        var mails = Self.bulkMails(connectorID: mail.id, count: Self.bulkMailCount, base: base)
        // Two mails share the newest date: external ID decides, as the index orders them.
        mails.append(Self.mail(mail.id, "mail-zz-tie", title: "Tied later id", at: base.addingTimeInterval(9_000_000)))
        mails.append(Self.mail(mail.id, "mail-aa-tie", title: "Tied earlier id", at: base.addingTimeInterval(9_000_000),
                               sender: "Ada Tie"))
        // Undated mail is neither newest nor oldest.
        mails.append(ConnectorDocument(connectorID: mail.id, externalID: "mail-undated", title: "Undated",
                                       text: "No date at all.", sourceLabel: "Inbox"))
        let removed = Self.mail(mail.id, "mail-removed", title: "Removed later", at: base.addingTimeInterval(-9_000_000))
        _ = try await repository.commitSourceGeneration(record: mail, documents: mails + [removed])
        // The next generation drops one mail: it is no longer live.
        _ = try await repository.commitSourceGeneration(record: mail, documents: mails)

        let locked = ConnectorRecord(
            kind: .appleMail, displayName: "Locked mail", configuration: .init(initialSyncCompleted: true),
            status: .ready, lastSuccessfulSync: .now
        )
        _ = try await repository.commitSourceGeneration(record: locked, documents: [
            Self.mail(locked.id, "locked-newest", title: "Locked newest", at: base.addingTimeInterval(99_000_000)),
        ])
        var lockedNow = locked
        lockedNow.status = .needsAuthorization
        try await repository.save(lockedNow)

        let notes = ConnectorRecord(
            kind: .appleNotes, displayName: "Notes", configuration: .init(initialSyncCompleted: true),
            status: .ready, lastSuccessfulSync: .now
        )
        _ = try await repository.commitSourceGeneration(
            record: notes,
            documents: (0..<26).map { index in
                ConnectorDocument(
                    connectorID: notes.id, externalID: "note-\(index)", title: "Note \(index)",
                    text: "A short note \(index).", sourceLabel: "Notes",
                    modifiedAt: base.addingTimeInterval(Double(index) * 60)
                )
            }
        )

        func question(_ id: String, _ connector: String, _ derive: EvalDerivedExpectation, written: [String] = ["9"])
            -> EvalQuestion {
            EvalQuestion(
                id: id, question: "Question \(id)?", connector: connector, expectedItemTitle: "",
                expectedFacts: written, category: .structured, derive: derive
            )
        }
        let questions = [
            question("mail-count", "appleMail", EvalDerivedExpectation(.count)),
            question("notes-count", "appleNotes", EvalDerivedExpectation(.count)),
            question("mail-newest", "appleMail", EvalDerivedExpectation(.newest)),
            question("mail-newest-3", "appleMail",
                     EvalDerivedExpectation(.newest, limit: 3, fields: ["title", "metadata.sender"])),
            question("mail-oldest", "appleMail", EvalDerivedExpectation(.oldest)),
            question("notes-oldest-label", "appleNotes", EvalDerivedExpectation(.oldest, fields: ["sourceLabel"])),
            question("calendar-count", "calendar", EvalDerivedExpectation(.count)),
            question("mail-missing-field", "appleMail",
                     EvalDerivedExpectation(.oldest, fields: ["metadata.nothere"])),
            EvalQuestion(id: "untouched", question: "Who?", connector: "appleNotes",
                         expectedItemTitle: "Note 1", expectedFacts: ["x"], category: .lookup),
        ]

        let started = ContinuousClock.now
        let resolution = try await EvalExpectationDeriver.resolve(
            questions, repository: repository, databaseURL: databaseURL
        )
        let elapsed = started.duration(to: .now)
        let byID = Dictionary(uniqueKeysWithValues: resolution.questions.map { ($0.id, $0) })

        let liveMail = Self.bulkMailCount + 3
        XCTAssertEqual(byID["mail-count"]?.expectedFacts, [String(liveMail)],
                       "Live mail of searchable sources: the removed and the locked mail are not counted.")
        XCTAssertEqual(byID["notes-count"]?.expectedFacts, ["26"])
        XCTAssertEqual(byID["mail-newest"]?.expectedFacts, ["Tied earlier id"])
        XCTAssertEqual(byID["mail-newest"]?.expectedItemTitle, "Tied earlier id")
        XCTAssertEqual(
            byID["mail-newest-3"]?.expectedFacts,
            ["Tied earlier id", "Ada Tie", "Tied later id", "Sender 0",
             "Bulk mail \(Self.bulkMailCount - 1)", "Sender \((Self.bulkMailCount - 1) % 40)"]
        )
        XCTAssertEqual(byID["mail-oldest"]?.expectedFacts, ["Bulk mail 0"],
                       "Undated and removed mail are left out of the oldest.")
        XCTAssertEqual(byID["mail-oldest"]?.expectedItemTitle, "Bulk mail 0")
        XCTAssertEqual(byID["notes-oldest-label"]?.expectedFacts, ["Notes"])
        XCTAssertEqual(byID["notes-oldest-label"]?.expectedItemTitle, "Note 0")
        XCTAssertEqual(byID["untouched"], questions.last)
        XCTAssertEqual(resolution.underivable, ["calendar-count", "mail-missing-field"])
        XCTAssertLessThan(elapsed, .seconds(5), "Derivation reads a few rows, not every document.")

        let plan = EvalQuestionPlan(questions: resolution.questions, underivable: resolution.underivable)
        XCTAssertEqual(plan.skipped, ["calendar-count": .underivable, "mail-missing-field": .underivable])
    }

    // MARK: End to end

    /// The harness on a data directory with thousands of mails: a count
    /// written for a smaller snapshot fails, the same question with `derive`
    /// is scored against this index, and nothing derived reaches the results.
    func testHarnessScoresDerivedExpectationsAgainstTheIndexUnderTest() async throws {
        let dataDirectory = try temporaryDirectory("data")
        let databaseURL = dataDirectory.appendingPathComponent("macbrain.sqlite")
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        do {
            let repository = LocalSourceRepository(
                fileURL: dataDirectory.appendingPathComponent("local-sources.json"),
                database: try NotchBrainDatabase(url: databaseURL)
            )
            try await repository.bootstrap()
            let mail = ConnectorRecord(
                kind: .appleMail, displayName: "Mail", configuration: .init(initialSyncCompleted: true),
                status: .ready, lastSuccessfulSync: .now
            )
            _ = try await repository.commitSourceGeneration(
                record: mail,
                documents: Self.bulkMails(connectorID: mail.id, count: Self.bulkMailCount, base: base)
            )
            let notes = ConnectorRecord(
                kind: .appleNotes, displayName: "Notes", configuration: .init(initialSyncCompleted: true),
                status: .ready, lastSuccessfulSync: .now
            )
            _ = try await repository.commitSourceGeneration(
                record: notes,
                documents: (0..<26).map { index in
                    ConnectorDocument(
                        connectorID: notes.id, externalID: "note-\(index)", title: "Note \(index)",
                        text: "A short note \(index).", sourceLabel: "Notes",
                        modifiedAt: base.addingTimeInterval(Double(index) * 60)
                    )
                }
            )
        }

        let workspace = try temporaryDirectory("workspace")
        let questionsFile = workspace.appendingPathComponent("questions.local.json")
        // Facts as written for an older, smaller snapshot.
        let questions = [
            EvalQuestion(id: "notes-count-stale", question: "How many notes do I have?",
                         connector: "appleNotes", expectedItemTitle: "", expectedFacts: ["9"], category: .structured),
            EvalQuestion(id: "notes-count", question: "How many notes do I have?",
                         connector: "appleNotes", expectedItemTitle: "", expectedFacts: ["9"], category: .structured,
                         derive: EvalDerivedExpectation(.count)),
            EvalQuestion(id: "mail-count", question: "How many emails do I have?",
                         connector: "appleMail", expectedItemTitle: "", expectedFacts: ["412"], category: .structured,
                         derive: EvalDerivedExpectation(.count)),
            EvalQuestion(id: "mail-newest", question: "What is my newest email?",
                         connector: "appleMail", expectedItemTitle: "Old newest", expectedFacts: ["Old newest"],
                         category: .structured, derive: EvalDerivedExpectation(.newest)),
            EvalQuestion(id: "mail-oldest", question: "What is my oldest email?",
                         connector: "appleMail", expectedItemTitle: "Old oldest", expectedFacts: [],
                         category: .structured, derive: EvalDerivedExpectation(.oldest)),
            EvalQuestion(id: "switch-to-count", question: "How many emails do I have?",
                         connector: "appleMail", expectedItemTitle: "", expectedFacts: ["412"],
                         category: .followUp, followUpOf: "mail-newest", derive: EvalDerivedExpectation(.count)),
            EvalQuestion(id: "calendar-count", question: "How many events are in my calendar?",
                         connector: "calendar", expectedItemTitle: "", expectedFacts: [],
                         category: .structured, derive: EvalDerivedExpectation(.count)),
        ]
        try JSONEncoder().encode(questions).write(to: questionsFile)

        let result = try await RealDataEvalRunner(
            configuration: RealDataEvalConfiguration(
                dataDirectory: dataDirectory,
                questionsFile: questionsFile,
                resultsDirectory: workspace.appendingPathComponent("results", isDirectory: true),
                chatModel: "qwen3:8b",
                embeddingModel: "nomic-embed-text",
                revision: "test123",
                questionTimeout: .seconds(30),
                workRoot: workspace
            ),
            provider: ScriptedEvalProvider(answers: [:])
        ).run()

        let scores = Dictionary(uniqueKeysWithValues: result.report.questions.map { ($0.id, $0) })
        XCTAssertEqual(
            result.report.questions.map(\.id),
            ["notes-count-stale", "notes-count", "mail-count", "mail-newest", "switch-to-count", "mail-oldest"]
        )
        XCTAssertEqual(result.report.skipped, ["calendar-count": .underivable])

        let stale = try XCTUnwrap(scores["notes-count-stale"])
        XCTAssertEqual(stale.terminal, "connector-query")
        XCTAssertFalse(stale.answerCorrect, "A count written for another snapshot no longer holds.")
        XCTAssertNil(stale.derivedExpectation)

        for id in ["notes-count", "mail-count", "switch-to-count"] {
            let score = try XCTUnwrap(scores[id])
            XCTAssertEqual(score.route, "connector-query", id)
            XCTAssertTrue(score.factsMatched, id)
            XCTAssertTrue(score.answerCorrect, id)
            XCTAssertEqual(score.derivedExpectation, "count", id)
        }
        for (id, operation) in [("mail-newest", "newest"), ("mail-oldest", "oldest")] {
            let score = try XCTUnwrap(scores[id])
            XCTAssertEqual(score.terminal, "connector-query", id)
            XCTAssertEqual(score.evidenceHit, true, id)
            XCTAssertEqual(score.citationHit, true, id)
            XCTAssertTrue(score.factsMatched, id)
            XCTAssertTrue(score.answerCorrect, id)
            XCTAssertEqual(score.derivedExpectation, operation, id)
        }

        let markdown = try String(contentsOf: result.markdownURL, encoding: .utf8)
        XCTAssertTrue(markdown.contains("- Expectations computed from this index: 5 (count 3, newest 1, oldest 1)"))
        XCTAssertTrue(markdown.contains("- Questions skipped: 1 (underivable 1)"))
        let written = markdown + (try String(contentsOf: result.jsonURL, encoding: .utf8))
        for content in ["Bulk mail", "Sender ", "Note 0", "Quarterly"] {
            XCTAssertFalse(written.contains(content), "Results must not contain derived titles or values.")
        }
    }

    // MARK: Fixtures

    static let bulkMailCount = 3_000

    /// `count` mails of about 950 characters, one minute apart, oldest first.
    static func bulkMails(connectorID: UUID, count: Int, base: Date) -> [ConnectorDocument] {
        let body = String(
            repeating: "Quarterly newsletter update with offers, receipts and shipping notices for your account. ",
            count: 11
        )
        return (0..<count).map { index in
            mail(connectorID, String(format: "mail-%05d", index), title: "Bulk mail \(index)",
                 at: base.addingTimeInterval(Double(index) * 60), sender: "Sender \(index % 40)", body: body)
        }
    }

    static func mail(
        _ connectorID: UUID,
        _ externalID: String,
        title: String,
        at date: Date,
        sender: String = "Sender 0",
        body: String = "A message."
    ) -> ConnectorDocument {
        ConnectorDocument(
            connectorID: connectorID, externalID: externalID, title: title, text: body,
            sourceLabel: "Inbox", createdAt: date, modifiedAt: date,
            metadata: ["sender": sender, "sentDate": ConnectorMetadataDate.instantString(date)]
        )
    }

    private func temporaryDirectory(_ name: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-eval-derive-\(name)-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        temporaryDirectories.append(directory)
        return directory
    }
}
