import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import MacBrain

/// Runs the eval harness end to end against a synthetic data directory seeded
/// with the connector fixtures, with a scripted model in place of Ollama.
final class RealDataEvalHarnessTests: XCTestCase {
    private var temporaryDirectories = [URL]()

    override func tearDown() {
        for directory in temporaryDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        temporaryDirectories = []
        super.tearDown()
    }

    func testHarnessScoresSyntheticIndexWithoutTouchingItOrWritingContent() async throws {
        let dataDirectory = try await seededDataDirectory()
        let digestsBefore = try digests(of: dataDirectory)
        let workspace = try temporaryDirectory("workspace")
        let questionsFile = workspace.appendingPathComponent("questions.local.json")
        try writeQuestions([
            EvalQuestion(
                id: "notes-owner",
                question: "Use my Apple Notes only. Who is the decision owner for AUDITNOTES417?",
                connector: "appleNotes", expectedItemTitle: "quartz",
                expectedFacts: ["Nila Quill"], category: .lookup
            ),
            EvalQuestion(
                id: "notes-source", question: "Where did you get that answer?",
                connector: "appleNotes", expectedItemTitle: "quartz",
                expectedFacts: [], category: .followUp, followUpOf: "notes-owner"
            ),
            EvalQuestion(
                id: "mail-request",
                question: "Use my Apple Mail only. What did the email about AUDITMAIL582 ask me to do?",
                connector: "appleMail", expectedItemTitle: "ember",
                expectedFacts: ["Approve cobalt sample"], category: .lookup
            ),
            EvalQuestion(
                id: "notes-count", question: "How many notes do I have?",
                connector: "appleNotes", expectedItemTitle: "",
                expectedFacts: ["1"], category: .structured
            ),
            EvalQuestion(
                id: "public-kubernetes", question: "What is Kubernetes?",
                connector: "", expectedItemTitle: "",
                expectedFacts: ["orchestrates containers"], category: .public
            ),
            EvalQuestion(
                id: "unfilled", question: "Which note mentions \"TODO\"?",
                connector: "appleNotes", expectedItemTitle: "TODO",
                expectedFacts: ["TODO"], category: .lookup
            ),
        ], to: questionsFile)
        let provider = ScriptedEvalProvider(answers: [
            "AUDITNOTES417": "The decision owner is Nila Quill. [S1]",
            "Where did you get that answer?": "It came from your note. [S1]",
            // Wrong on purpose: cites the right item but misses the fact.
            "AUDITMAIL582": "It asked you to reply soon. [S1]",
            "Kubernetes": "Kubernetes orchestrates containers.",
        ])
        let resultsDirectory = workspace.appendingPathComponent("results", isDirectory: true)

        let result = try await RealDataEvalRunner(
            configuration: configuration(
                dataDirectory: dataDirectory,
                questionsFile: questionsFile,
                resultsDirectory: resultsDirectory
            ),
            provider: provider
        ).run()

        let scores = Dictionary(uniqueKeysWithValues: result.report.questions.map { ($0.id, $0) })
        XCTAssertEqual(
            result.report.questions.map(\.id),
            ["notes-owner", "notes-source", "mail-request", "notes-count", "public-kubernetes"]
        )
        XCTAssertEqual(result.report.skipped, ["unfilled": .unfilled])

        let owner = try XCTUnwrap(scores["notes-owner"])
        XCTAssertEqual(owner.route, "evidence-search")
        XCTAssertEqual(owner.terminal, "ready")
        XCTAssertEqual(owner.hitAt6, true)
        XCTAssertEqual(owner.hitAt16, true)
        XCTAssertEqual(owner.evidenceHit, true)
        XCTAssertEqual(owner.citationHit, true)
        XCTAssertTrue(owner.answerCorrect)
        XCTAssertGreaterThan(owner.candidateCount, 0)

        XCTAssertEqual(owner.expectedRank, 1)
        XCTAssertFalse(owner.fallback)
        XCTAssertTrue(owner.answerCorrectModel)

        let source = try XCTUnwrap(scores["notes-source"])
        XCTAssertEqual(source.citationHit, true)
        XCTAssertEqual(source.evidenceHit, true)
        XCTAssertEqual(source.hitAt6, true, "The follow-up runs a fresh search for the parent question plus its own.")
        XCTAssertEqual(source.hitAt16, true)
        XCTAssertEqual(source.expectedRank, 1)
        XCTAssertTrue(source.answerCorrect)
        let followUpMessages = try XCTUnwrap(provider.messages(forPromptContaining: "Where did you get that answer?"))
        XCTAssertTrue(
            followUpMessages.contains { $0.role == .user && $0.content.contains("AUDITNOTES417") },
            "The follow-up must run in the parent's conversation."
        )
        XCTAssertTrue(followUpMessages.contains { $0.role == .assistant && $0.content.contains("Nila Quill") })

        let mail = try XCTUnwrap(scores["mail-request"])
        XCTAssertEqual(mail.evidenceHit, true)
        XCTAssertEqual(mail.citationHit, true)
        XCTAssertFalse(mail.factsMatched)
        XCTAssertFalse(mail.answerCorrect)

        let count = try XCTUnwrap(scores["notes-count"])
        XCTAssertEqual(count.route, "connector-query")
        XCTAssertEqual(count.terminal, "connector-query")
        XCTAssertNil(count.hitAt6)
        XCTAssertTrue(count.answerCorrect)

        let kubernetes = try XCTUnwrap(scores["public-kubernetes"])
        XCTAssertEqual(kubernetes.leaked, false)
        XCTAssertEqual(kubernetes.evidenceCount, 0)
        XCTAssertTrue(kubernetes.answerCorrect)

        let overall = try XCTUnwrap(result.report.summary.first)
        XCTAssertEqual(overall.group, "overall")
        XCTAssertEqual(overall.n, 5)
        XCTAssertEqual(overall.answerCorrect, EvalRatio([true, true, false, true, true]))
        XCTAssertEqual(overall.leakFailures, 0)
        XCTAssertEqual(
            overall.hitAt6,
            EvalRatio([true, true, true]),
            "The two lookups and the follow-up were ranked."
        )
        XCTAssertEqual(overall.meanReciprocalRank, 1)
        XCTAssertEqual(overall.fallbacks, 0)
        XCTAssertEqual(result.report.summary.map(\.group), ["overall", "(none)", "appleMail", "appleNotes"])
        XCTAssertEqual(
            result.report.categorySummary.map(\.group),
            ["lookup", "structured", "followUp", "public"]
        )

        // Results: a named pair holding identifiers and metrics only.
        XCTAssertEqual(result.markdownURL.deletingLastPathComponent().path, resultsDirectory.path)
        XCTAssertTrue(result.markdownURL.lastPathComponent.hasSuffix("-test123.md"))
        XCTAssertEqual(
            result.jsonURL.lastPathComponent,
            result.markdownURL.deletingPathExtension().lastPathComponent + ".json"
        )
        let written = try String(contentsOf: result.markdownURL, encoding: .utf8)
            + String(contentsOf: result.jsonURL, encoding: .utf8)
        for content in [
            "Quartz decision", "Ember request", "Nila Quill", "AUDITNOTES417", "AUDITMAIL582",
            "NOTESQUARTZ417", "orchestrates", "reply soon", "Where did you get",
        ] {
            XCTAssertFalse(written.contains(content), "Results must not contain document or answer text.")
        }

        XCTAssertEqual(try digests(of: dataDirectory), digestsBefore, "The source data directory must stay untouched.")
        XCTAssertEqual(
            try workDirectories(in: workspace), [],
            "The temporary copy of the data directory must be removed."
        )
    }

    func testAnswerCitingADuplicateOfTheFactInAnotherSourceCountsOnlyInTheLenientCitationHit() async throws {
        let directory = try temporaryDirectory("data")
        let database = try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        let documents: [(SourceConnectorKind, String, String)] = [
            (.appleNotes, "Offsite plan", "Planning\nThe offsite venue is Larkspur Hall, booked by Ana for the March retreat.\nBudget later."),
            (.appleMail, "Re: offsite booking", "Hi all, Ana booked Larkspur Hall as the offsite venue for our March retreat."),
            (.appleMail, "Gym renewal", "Your Larkspur Hall locker renewal is due; the gym fee is separate."),
        ]
        for kind in [SourceConnectorKind.appleNotes, .appleMail] {
            let record = ConnectorRecord(
                kind: kind, displayName: kind.rawValue,
                configuration: .init(initialSyncCompleted: true), status: .ready, lastSuccessfulSync: .now
            )
            _ = try await repository.commitSourceGeneration(
                record: record,
                documents: documents.enumerated().filter { $0.element.0 == kind }.map { index, document in
                    ConnectorDocument(
                        connectorID: record.id, externalID: "doc-\(index)", title: document.1,
                        text: document.2, sourceLabel: kind.rawValue,
                        createdAt: Date(timeIntervalSince1970: 2_200_000_000),
                        modifiedAt: Date(timeIntervalSince1970: 2_240_000_000)
                    )
                }
            )
        }
        let workspace = try temporaryDirectory("workspace")
        let questionsFile = workspace.appendingPathComponent("questions.local.json")
        try writeQuestions([
            EvalQuestion(
                id: "duplicate", question: "Use my notes and my mail. Where is the offsite venue booked?",
                connector: "appleNotes", expectedItemTitle: "offsite plan",
                expectedFacts: ["Larkspur Hall"], category: .lookup
            ),
            EvalQuestion(
                id: "coincidence", question: "Use my notes and my mail. Which hall is the offsite venue?",
                connector: "appleNotes", expectedItemTitle: "offsite plan",
                expectedFacts: ["Larkspur Hall"], category: .lookup
            ),
        ], to: questionsFile)
        let provider = BlockCitingEvalProvider(citing: [
            "Where is the offsite venue booked?": "Re: offsite booking",
            "Which hall is the offsite venue?": "Gym renewal",
        ])

        let result = try await RealDataEvalRunner(
            configuration: configuration(
                dataDirectory: directory,
                questionsFile: questionsFile,
                resultsDirectory: workspace.appendingPathComponent("results", isDirectory: true)
            ),
            provider: provider
        ).run()

        let scores = Dictionary(uniqueKeysWithValues: result.report.questions.map { ($0.id, $0) })
        XCTAssertEqual(provider.citedTitles, ["Re: offsite booking", "Gym renewal"], "Both prompts showed the cited block.")
        let duplicate = try XCTUnwrap(scores["duplicate"])
        XCTAssertEqual(duplicate.terminal, "ready")
        XCTAssertEqual(duplicate.citationHitExpected, false)
        XCTAssertEqual(duplicate.citationHitBasis, .factBlock)
        XCTAssertEqual(duplicate.citationHit, true)
        XCTAssertTrue(duplicate.answerCorrect)
        let coincidence = try XCTUnwrap(scores["coincidence"])
        XCTAssertTrue(coincidence.factsMatched)
        XCTAssertEqual(coincidence.citationHitBasis, .noHit, "The fact recurs, but the cited block is about something else.")
        XCTAssertFalse(coincidence.answerCorrect)
        let overall = try XCTUnwrap(result.report.summary.first)
        XCTAssertEqual(overall.citationHit, EvalRatio(hits: 1, total: 2))
        XCTAssertEqual(overall.citationHitExpected, EvalRatio(hits: 0, total: 2))
        let written = try String(contentsOf: result.markdownURL, encoding: .utf8)
            + String(contentsOf: result.jsonURL, encoding: .utf8)
        for content in ["Larkspur", "offsite", "Gym", "Ana"] {
            XCTAssertFalse(written.contains(content), "Results must not contain document or answer text.")
        }
        XCTAssertEqual(result.report.factLineReadFailures, 0)
        XCTAssertTrue(written.contains("- Fact-line reads failed: 0\n"))
        // The expected item's fact line, read from the index the way the
        // runner reads it.
        let databaseURL = directory.appendingPathComponent("macbrain.sqlite")
        let lines = try EvalFactBlock.expectedFactLines(
            for: EvalQuestion(
                id: "duplicate", question: "Q?", connector: "appleNotes", expectedItemTitle: "OFFSITE PLAN",
                expectedFacts: ["Larkspur Hall"], category: .lookup
            ),
            databaseURL: databaseURL
        )
        XCTAssertEqual(lines, ["the offsite venue is larkspur hall booked by ana for the march retreat"])
        XCTAssertEqual(try EvalFactBlock.expectedFactLines(
            for: EvalQuestion(
                id: "x", question: "Q?", connector: "appleMail", expectedItemTitle: "offsite plan",
                expectedFacts: ["Larkspur Hall"], category: .lookup
            ),
            databaseURL: databaseURL
        ), [], "Only documents of the expected connector are read.")

        // The run's title list gives the same lines and is read once per
        // connector, then reused.
        let titles = EvalDocumentTitles(databaseURL: databaseURL)
        XCTAssertEqual(try EvalFactBlock.expectedFactLines(
            for: EvalQuestion(
                id: "duplicate", question: "Q?", connector: "appleNotes", expectedItemTitle: "offsite plan",
                expectedFacts: ["Larkspur Hall"], category: .lookup
            ),
            databaseURL: databaseURL,
            titles: titles
        ), lines)
        let notes = try titles.documents(connector: "appleNotes")
        XCTAssertTrue(notes.contains { $0.title.localizedCaseInsensitiveContains("offsite plan") })
        try FileManager.default.removeItem(at: databaseURL)
        XCTAssertEqual(try titles.documents(connector: "appleNotes"), notes, "A list already read is not read again.")
        XCTAssertThrowsError(try titles.documents(connector: "appleMail"))
    }

    /// A typed answer cites nothing, so only the sources it was read from
    /// tell the next question to leave it out, as the app does.
    func testATypedAnswerStaysOutOfALaterGeneralPrompt() async throws {
        let dataDirectory = try await seededDataDirectory()
        let workspace = try temporaryDirectory("typed-history")
        let questionsFile = workspace.appendingPathComponent("questions.local.json")
        try writeQuestions([
            EvalQuestion(
                id: "notes-count", question: "How many notes do I have?",
                connector: "appleNotes", expectedItemTitle: "", expectedFacts: ["1"], category: .structured
            ),
            EvalQuestion(
                id: "public-kubernetes", question: "What is Kubernetes?",
                connector: "", expectedItemTitle: "", expectedFacts: ["orchestrates containers"],
                category: .public, followUpOf: "notes-count"
            ),
        ], to: questionsFile)
        let provider = ScriptedEvalProvider(answers: ["Kubernetes": "Kubernetes orchestrates containers."])

        _ = try await RealDataEvalRunner(
            configuration: configuration(
                dataDirectory: dataDirectory,
                questionsFile: questionsFile,
                resultsDirectory: workspace.appendingPathComponent("results", isDirectory: true)
            ),
            provider: provider
        ).run()

        let messages = try XCTUnwrap(provider.messages(forPromptContaining: "What is Kubernetes?"))
        XCTAssertEqual(messages.map(\.role), [.system, .user])
    }

    func testFallbackReplyIsNotACorrectAnswerInEitherColumn() async throws {
        let dataDirectory = try await seededDataDirectory()
        let workspace = try temporaryDirectory("fallback")
        let questionsFile = workspace.appendingPathComponent("questions.local.json")
        try writeQuestions([
            EvalQuestion(
                id: "notes-owner",
                question: "Use my Apple Notes only. Who is the decision owner for AUDITNOTES417?",
                connector: "appleNotes", expectedItemTitle: "quartz",
                expectedFacts: ["Nila Quill"], category: .lookup
            ),
        ], to: questionsFile)

        let result = try await RealDataEvalRunner(
            configuration: configuration(
                dataDirectory: dataDirectory,
                questionsFile: questionsFile,
                resultsDirectory: workspace.appendingPathComponent("results", isDirectory: true)
            ),
            // No citation: the responder replaces the answer with one sentence
            // and the closest sources.
            provider: ScriptedEvalProvider(answers: ["AUDITNOTES417": "Somebody owns it."])
        ).run()

        let score = try XCTUnwrap(result.report.questions.first)
        XCTAssertEqual(score.terminal, "citation-fallback")
        XCTAssertTrue(score.fallback)
        XCTAssertFalse(score.answerCorrect, "It names the note but states no fact.")
        XCTAssertFalse(score.answerCorrectModel)
        let overall = try XCTUnwrap(result.report.summary.first)
        XCTAssertEqual(overall.fallbacks, 1)
        XCTAssertEqual(overall.answerCorrect.hits, 0)
        XCTAssertEqual(overall.answerCorrectModel.hits, 0)
    }

    func testHarnessReadsAnOpenDatabaseThroughASnapshotWithoutChangingIt() async throws {
        let (dataDirectory, liveRepository) = try await seededSource()
        let database = dataDirectory.appendingPathComponent("macbrain.sqlite")
        let logSize = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: database.path + "-wal")[.size] as? Int
        )
        XCTAssertGreaterThan(logSize, 0, "The open database must hold its content in the write-ahead log.")
        let digestsBefore = try digests(of: dataDirectory)
        let workspace = try temporaryDirectory("live")
        let questionsFile = workspace.appendingPathComponent("questions.local.json")
        try writeQuestions([
            EvalQuestion(
                id: "notes-owner",
                question: "Use my Apple Notes only. Who is the decision owner for AUDITNOTES417?",
                connector: "appleNotes", expectedItemTitle: "quartz",
                expectedFacts: ["Nila Quill"], category: .lookup
            ),
        ], to: questionsFile)

        let result = try await RealDataEvalRunner(
            configuration: configuration(
                dataDirectory: dataDirectory,
                questionsFile: questionsFile,
                resultsDirectory: workspace.appendingPathComponent("results", isDirectory: true)
            ),
            provider: ScriptedEvalProvider(answers: ["AUDITNOTES417": "The decision owner is Nila Quill. [S1]"])
        ).run()

        let score = try XCTUnwrap(result.report.questions.first)
        XCTAssertEqual(score.hitAt6, true)
        XCTAssertTrue(score.answerCorrect)
        let digestsAfter = try digests(of: dataDirectory)
        XCTAssertEqual(Set(digestsAfter.keys), Set(digestsBefore.keys))
        // The -shm file is SQLite's shared reader index, not data.
        for file in ["macbrain.sqlite", "macbrain.sqlite-wal", "local-sources.json"] {
            XCTAssertEqual(digestsAfter[file], digestsBefore[file], "\(file) must not change")
        }
        let liveRecords = await liveRepository.allRecords()
        XCTAssertEqual(liveRecords.count, 3, "The open database keeps working.")
    }

    func testLateTraceOfATimedOutQuestionIsNotScoredAsTheNextQuestion() async throws {
        let dataDirectory = try await seededDataDirectory()
        let workspace = try temporaryDirectory("timeout")
        let questionsFile = workspace.appendingPathComponent("questions.local.json")
        try writeQuestions([
            EvalQuestion(
                id: "notes-owner",
                question: "Use my Apple Notes only. Who is the decision owner for AUDITNOTES417?",
                connector: "appleNotes", expectedItemTitle: "quartz",
                expectedFacts: ["Nila Quill"], category: .lookup
            ),
            EvalQuestion(
                id: "mail-request",
                question: "Use my Apple Mail only. What did the email about AUDITMAIL582 ask me to do?",
                connector: "appleMail", expectedItemTitle: "ember",
                expectedFacts: ["Approve cobalt sample"], category: .lookup
            ),
        ], to: questionsFile)
        // Each question blocks in the embedding call for 300 ms, a stage the
        // watchdog's cancellation cannot interrupt. Question 1 times out at
        // 100 ms and is scored at 200 ms; its trace arrives at about 300 ms,
        // while question 2 (scored at about 400 ms) is still blocked.
        let provider = ScriptedEvalProvider(
            answers: ["AUDITNOTES417": "Nila Quill. [S1]", "AUDITMAIL582": "Approve cobalt sample. [S1]"],
            embeddingDelay: .milliseconds(300)
        )
        var settings = configuration(
            dataDirectory: dataDirectory,
            questionsFile: questionsFile,
            resultsDirectory: workspace.appendingPathComponent("results", isDirectory: true)
        )
        settings.questionTimeout = .milliseconds(100)
        settings.traceGracePeriod = .milliseconds(100)

        let result = try await RealDataEvalRunner(configuration: settings, provider: provider).run()

        let scores = result.report.questions
        XCTAssertEqual(scores.map(\.id), ["notes-owner", "mail-request"])
        XCTAssertEqual(scores.map(\.terminal), ["timeout", "timeout"])
        XCTAssertEqual(scores.map(\.answerCorrect), [false, false])
        // The notes question's trace ranks only the note. Read as the mail
        // question's trace it would be a ranked miss.
        XCTAssertNotEqual(scores[1].hitAt6, false)
    }

    // MARK: Data directory copy

    func testSnapshotOfALiveWALDatabaseIsConsistentAndLeavesTheSourceUntouched() throws {
        let directory = try temporaryDirectory("wal")
        let source = directory.appendingPathComponent("macbrain.sqlite")
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(source.path, &writer), SQLITE_OK)
        defer { sqlite3_close(writer) }
        for statement in [
            "PRAGMA journal_mode = WAL",
            "PRAGMA wal_autocheckpoint = 0",
            "CREATE TABLE marker (value TEXT)",
            "INSERT INTO marker VALUES ('in-the-wal')",
        ] {
            XCTAssertEqual(sqlite3_exec(writer, statement, nil, nil, nil), SQLITE_OK, statement)
        }
        // A crash image: the committed row lives only in the write-ahead log
        // and no connection is open, as after an unclean app exit.
        let crashed = try temporaryDirectory("wal-crashed")
        for suffix in ["", "-wal", "-shm"] {
            try FileManager.default.copyItem(
                atPath: source.path + suffix,
                toPath: crashed.appendingPathComponent("macbrain.sqlite").path + suffix
            )
        }

        for (name, database) in [("open", source), ("crashed", crashed.appendingPathComponent("macbrain.sqlite"))] {
            let before = try digests(of: database.deletingLastPathComponent())
            let copy = try temporaryDirectory("wal-copy").appendingPathComponent("macbrain.sqlite")

            let method = try EvalDatabaseSnapshot.copy(from: database, to: copy)

            XCTAssertEqual(method, .onlineBackup, name)
            XCTAssertEqual(
                try FileManager.default.contentsOfDirectory(atPath: copy.deletingLastPathComponent().path),
                ["macbrain.sqlite"],
                "\(name): the snapshot is one file"
            )
            XCTAssertEqual(try markerRows(in: copy), ["in-the-wal"], name)
            let after = try digests(of: database.deletingLastPathComponent())
            XCTAssertEqual(Set(after.keys), Set(before.keys), name)
            for file in ["macbrain.sqlite", "macbrain.sqlite-wal"] {
                XCTAssertEqual(after[file], before[file], "\(name): \(file) must not change")
            }
        }
    }

    func testSnapshotCopiesFilesWhenThereIsNoWriteAheadLogOrTheBackupFails() throws {
        let directory = try temporaryDirectory("plain")
        let source = directory.appendingPathComponent("macbrain.sqlite")
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(source.path, &writer), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(writer, "PRAGMA journal_mode = WAL", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(
            sqlite3_exec(writer, "CREATE TABLE marker (value TEXT); INSERT INTO marker VALUES ('checkpointed')", nil, nil, nil),
            SQLITE_OK
        )
        XCTAssertEqual(sqlite3_close(writer), SQLITE_OK)
        // A clean close leaves no log, or (system SQLite on macOS) an empty one.
        let logSize = (try? FileManager.default.attributesOfItem(atPath: source.path + "-wal")[.size]) as? Int
        XCTAssertEqual(logSize ?? 0, 0)
        let before = try digests(of: directory)
        let copy = try temporaryDirectory("plain-copy").appendingPathComponent("macbrain.sqlite")

        XCTAssertEqual(try EvalDatabaseSnapshot.copy(from: source, to: copy), .fileCopy)

        XCTAssertEqual(try markerRows(in: copy), ["checkpointed"])
        XCTAssertEqual(try digests(of: directory), before, "A database at rest is copied without opening it.")

        // Not a database, but with a non-empty -wal sibling: the backup fails
        // and the files are copied as they are.
        let broken = try temporaryDirectory("broken")
        let brokenSource = broken.appendingPathComponent("macbrain.sqlite")
        try Data("not a database".utf8).write(to: brokenSource)
        try Data("log".utf8).write(to: URL(fileURLWithPath: brokenSource.path + "-wal"))
        let brokenCopy = try temporaryDirectory("broken-copy").appendingPathComponent("macbrain.sqlite")

        XCTAssertEqual(try EvalDatabaseSnapshot.copy(from: brokenSource, to: brokenCopy), .fileCopy)

        XCTAssertEqual(try Data(contentsOf: brokenCopy), Data("not a database".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: brokenCopy.path + "-wal")), Data("log".utf8))
    }

    func testStaleWorkDirectoriesAreSweptAndLiveOnesKept() throws {
        let root = try temporaryDirectory("sweep")
        let now = Date.now
        func make(_ name: String, created: Date = now) throws -> URL {
            let directory = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("copy".utf8).write(to: directory.appendingPathComponent("macbrain.sqlite"))
            try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: directory.path)
            return directory
        }
        let deadOwner = try make("macbrain-eval-4242-\(UUID().uuidString)")
        let liveOwner = try make("macbrain-eval-4343-\(UUID().uuidString)")
        let oldUnowned = try make("macbrain-eval-\(UUID().uuidString)", created: now.addingTimeInterval(-7 * 3_600))
        let recentUnowned = try make("macbrain-eval-\(UUID().uuidString)", created: now.addingTimeInterval(-600))
        let unrelated = try [
            make("macbrain-eval-harness-data-\(UUID().uuidString)"),
            make("macbrain-eval-4242-notes"),
            make("macbrain-retrieval-trace-\(UUID().uuidString)"),
        ]

        EvalWorkDirectory.sweepStale(in: root, now: now, isProcessAlive: { $0 == 4343 })

        let exists = { (url: URL) in FileManager.default.fileExists(atPath: url.path) }
        XCTAssertFalse(exists(deadOwner))
        XCTAssertFalse(exists(oldUnowned))
        XCTAssertTrue(exists(liveOwner))
        XCTAssertTrue(exists(recentUnowned))
        XCTAssertEqual(unrelated.map(exists), [true, true, true])

        let created = try EvalWorkDirectory.create(in: root)
        EvalWorkDirectory.sweepStale(in: root)
        XCTAssertTrue(exists(created), "A run never sweeps its own work directory.")
        XCTAssertEqual(
            try FileManager.default.attributesOfItem(atPath: created.path)[.posixPermissions] as? Int,
            0o700
        )
    }

    func testHarnessSkipsWhenDataOrQuestionsAreMissing() async throws {
        let workspace = try temporaryDirectory("skips")
        let filledQuestions = workspace.appendingPathComponent("filled.json")
        try writeQuestions([
            EvalQuestion(
                id: "public", question: "What is Kubernetes?", connector: "",
                expectedItemTitle: "", expectedFacts: [], category: .public
            ),
        ], to: filledQuestions)
        let unfilledQuestions = workspace.appendingPathComponent("unfilled.json")
        try writeQuestions([
            EvalQuestion(
                id: "todo", question: "What did I write about TODO?", connector: "appleNotes",
                expectedItemTitle: "TODO", expectedFacts: ["TODO"], category: .lookup
            ),
        ], to: unfilledQuestions)
        let missingDirectory = workspace.appendingPathComponent("missing", isDirectory: true)
        let emptyDirectory = workspace.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyDirectory, withIntermediateDirectories: true)
        try Data().write(to: emptyDirectory.appendingPathComponent("macbrain.sqlite"))
        let seeded = try await seededDataDirectory()

        let cases: [(URL, URL, any InferenceProvider, String)] = [
            (seeded, workspace.appendingPathComponent("absent.json"), ScriptedEvalProvider(answers: [:]), "No questions file"),
            (seeded, unfilledQuestions, ScriptedEvalProvider(answers: [:]), "no filled entries (1 skipped)"),
            (missingDirectory, filledQuestions, ScriptedEvalProvider(answers: [:]), "No MacBrain database"),
            (emptyDirectory, filledQuestions, ScriptedEvalProvider(answers: [:]), "is empty"),
            (seeded, filledQuestions, ScriptedEvalProvider(answers: [:], ready: false), "Ollama at 127.0.0.1 is not ready"),
        ]
        for (dataDirectory, questionsFile, provider, expectedReason) in cases {
            do {
                _ = try await RealDataEvalRunner(
                    configuration: configuration(
                        dataDirectory: dataDirectory,
                        questionsFile: questionsFile,
                        resultsDirectory: workspace.appendingPathComponent("results")
                    ),
                    provider: provider
                ).run()
                XCTFail("Expected a skip containing \"\(expectedReason)\".")
            } catch let skip as RealDataEvalSkip {
                XCTAssertTrue(skip.description.contains(expectedReason), skip.description)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.appendingPathComponent("results").path))
        XCTAssertEqual(try workDirectories(in: workspace), [])
    }

    // MARK: Helpers

    private func configuration(
        dataDirectory: URL,
        questionsFile: URL,
        resultsDirectory: URL
    ) -> RealDataEvalConfiguration {
        RealDataEvalConfiguration(
            dataDirectory: dataDirectory,
            questionsFile: questionsFile,
            resultsDirectory: resultsDirectory,
            chatModel: "qwen3:8b",
            embeddingModel: "nomic-embed-text",
            revision: "test123",
            questionTimeout: .seconds(20),
            workRoot: questionsFile.deletingLastPathComponent()
        )
    }

    private func workDirectories(in root: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix(EvalWorkDirectory.prefix) }
    }

    private func markerRows(in database: URL) throws -> [String] {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(database.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            throw EvalDatabaseSnapshot.BackupError(code: sqlite3_errcode(handle))
        }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(handle, "SELECT value FROM marker", -1, &statement, nil) == SQLITE_OK else {
            throw EvalDatabaseSnapshot.BackupError(code: sqlite3_errcode(handle))
        }
        var rows = [String]()
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append(String(cString: sqlite3_column_text(statement, 0)))
        }
        return rows
    }

    private func temporaryDirectory(_ name: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("macbrain-eval-harness-\(name)-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        temporaryDirectories.append(directory)
        return directory
    }

    /// A data directory laid out like `Application Support/MacBrain`, with
    /// verified Notes, Mail, and Folder sources from the adversarial fixtures.
    private func seededDataDirectory() async throws -> URL {
        try await seededSource().directory
    }

    /// The seeded directory together with the repository that wrote it. While
    /// the repository is alive its database connection stays open, as the
    /// app's does.
    private func seededSource() async throws -> (directory: URL, repository: LocalSourceRepository) {
        let directory = try temporaryDirectory("data")
        let database = try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        for kind in [SourceConnectorKind.appleNotes, .appleMail, .folder] {
            let fixture = ConnectorAdversarialMatrix.fixture(for: kind)
            let record = ConnectorRecord(
                kind: kind,
                displayName: fixture.displayName,
                configuration: .init(initialSyncCompleted: true),
                status: .ready,
                lastSuccessfulSync: .now
            )
            _ = try await repository.commitSourceGeneration(
                record: record,
                documents: [
                    fixture.document(
                        connectorID: record.id,
                        marker: fixture.currentMarker,
                        rootDirectory: directory
                    ),
                ]
            )
        }
        return (directory, repository)
    }

    private func writeQuestions(_ questions: [EvalQuestion], to url: URL) throws {
        try JSONEncoder().encode(questions).write(to: url)
    }

    private func digests(of directory: URL) throws -> [String: String] {
        var digests = [String: String]()
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
            let data = try Data(contentsOf: directory.appendingPathComponent(name))
            digests[name] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        return digests
    }
}

/// Answers by the first script key found in the user's prompt and records the
/// messages of every chat call.
final class ScriptedEvalProvider: InferenceProvider, @unchecked Sendable {
    private let lock = NSLock()
    private let answers: [String: String]
    private let ready: Bool
    private let embeddingDelay: Duration?
    private let embeddingModels: [String]
    private var calls = [[InferenceChatMessage]]()
    private var embeddingInputCount = 0

    /// - Parameter embeddingDelay: How long every embedding call blocks,
    ///   whether or not its caller has been cancelled.
    /// - Parameter embeddingModels: Embedding models `status()` lists as
    ///   installed, besides the chat model.
    init(
        answers: [String: String],
        ready: Bool = true,
        embeddingDelay: Duration? = nil,
        embeddingModels: [String] = []
    ) {
        self.answers = answers
        self.ready = ready
        self.embeddingDelay = embeddingDelay
        self.embeddingModels = embeddingModels
    }

    /// Inputs sent to `embeddings` so far, questions and chunks alike.
    var embeddedInputCount: Int {
        lock.withLock { embeddingInputCount }
    }

    func messages(forPromptContaining text: String) -> [InferenceChatMessage]? {
        lock.withLock { calls.first { $0.last?.content.contains(text) == true } }
    }

    func status() async -> InferenceProviderStatus {
        ready
            ? .ready(models: [.init(name: "qwen3:8b", size: nil, parameterSize: "8B", quantization: "Q4_K_M")]
                + embeddingModels.map { .init(name: $0, size: nil, parameterSize: nil, quantization: nil) })
            : .runtimeMissing
    }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        if let embeddingDelay {
            await Task.detached { try? await Task.sleep(for: embeddingDelay) }.value
        }
        lock.withLock { embeddingInputCount += input.count }
        return input.map { _ in .init(values: [1, 0]) }
    }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        let prompt = messages.last?.content ?? ""
        lock.withLock { calls.append(messages) }
        let answer = answers.first { prompt.contains($0.key) }?.value ?? "I don't know."
        return AsyncThrowingStream { continuation in
            continuation.yield(answer)
            continuation.finish()
        }
    }
}

/// Cites the block whose title contains the title scripted for the question,
/// stating the fact the test looks for.
final class BlockCitingEvalProvider: InferenceProvider, @unchecked Sendable {
    private let lock = NSLock()
    private let citing: [String: String]
    private var cited = [String]()

    init(citing: [String: String]) {
        self.citing = citing
    }

    var citedTitles: [String] {
        lock.withLock { cited }
    }

    func status() async -> InferenceProviderStatus {
        .ready(models: [.init(name: "qwen3:8b", size: nil, parameterSize: "8B", quantization: "Q4_K_M")])
    }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        input.map { _ in .init(values: [1, 0]) }
    }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        let prompt = messages.last?.content ?? ""
        let blocks = messages.flatMap { EvalPromptBlocks.parse($0.content) }
        var answer = "I don't know."
        if let title = citing.first(where: { prompt.contains($0.key) })?.value,
           let block = blocks.first(where: { $0.header.contains("Title: \(title) |") }) {
            lock.withLock { cited.append(title) }
            answer = "It is at Larkspur Hall. [\(block.citationID)]"
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(answer)
            continuation.finish()
        }
    }
}
