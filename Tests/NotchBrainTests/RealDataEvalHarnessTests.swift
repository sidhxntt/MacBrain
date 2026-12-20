import CryptoKit
import Foundation
import XCTest
@testable import NotchBrain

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

        let source = try XCTUnwrap(scores["notes-source"])
        XCTAssertEqual(source.citationHit, true)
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
        XCTAssertEqual(result.report.summary.map(\.group), ["overall", "(none)", "appleMail", "appleNotes"])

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
            (missingDirectory, filledQuestions, ScriptedEvalProvider(answers: [:]), "No NotchBrain database"),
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
            questionTimeout: .seconds(20)
        )
    }

    private func temporaryDirectory(_ name: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-eval-harness-\(name)-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        temporaryDirectories.append(directory)
        return directory
    }

    /// A data directory laid out like `Application Support/MacBrain`, with
    /// verified Notes, Mail, and Folder sources from the adversarial fixtures.
    private func seededDataDirectory() async throws -> URL {
        let directory = try temporaryDirectory("data")
        let database = try NotchBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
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
        return directory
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
    private var calls = [[InferenceChatMessage]]()

    init(answers: [String: String], ready: Bool = true) {
        self.answers = answers
        self.ready = ready
    }

    func messages(forPromptContaining text: String) -> [InferenceChatMessage]? {
        lock.withLock { calls.first { $0.last?.content.contains(text) == true } }
    }

    func status() async -> InferenceProviderStatus {
        ready
            ? .ready(models: [.init(name: "qwen3:8b", size: nil, parameterSize: "8B", quantization: "Q4_K_M")])
            : .runtimeMissing
    }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        input.map { _ in .init(values: [1, 0]) }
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
