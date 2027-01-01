import Foundation
import XCTest
@testable import MacBrain

/// Opt-in accuracy eval over the user's own indexed data. Run with `make eval`.
/// See `eval/README.md` for the questions file and the environment variables.
final class RealDataEvalTests: XCTestCase {
    func testRealDataEval() async throws {
        let environment = MacBrainEnvironment.current
        try XCTSkipUnless(
            environment["MACBRAIN_EVAL"] == "1",
            "Set MACBRAIN_EVAL=1 (or run `make eval`) to score the real pipeline against eval/questions.local.json."
        )

        let runner = RealDataEvalRunner(
            configuration: try Self.configuration(environment),
            provider: OllamaProvider(client: OllamaClient(firstTokenTimeout: .seconds(60)))
        )

        let result: RealDataEvalResult
        do {
            result = try await runner.run()
        } catch let skip as RealDataEvalSkip {
            throw XCTSkip(skip.description)
        }
        print(EvalReportRenderer.summaryTables(result.report))
        print(EvalReportRenderer.preparationSection(result.report))
        print("Results: \(result.markdownURL.path)")
    }

    static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    /// The run's configuration from the environment (`eval/README.md`),
    /// shared by the single-question and the conversation evals.
    static func configuration(_ environment: [String: String]) throws -> RealDataEvalConfiguration {
        let defaultDataDirectory = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacBrain", isDirectory: true)
        var configuration = RealDataEvalConfiguration(
            dataDirectory: environment["MACBRAIN_EVAL_DATA_DIR"].map {
                URL(fileURLWithPath: $0, isDirectory: true)
            } ?? defaultDataDirectory,
            questionsFile: environment["MACBRAIN_EVAL_QUESTIONS"].map {
                URL(fileURLWithPath: $0)
            } ?? repositoryRoot.appendingPathComponent("eval/questions.local.json"),
            resultsDirectory: environment["MACBRAIN_EVAL_RESULTS_DIR"].map {
                URL(fileURLWithPath: $0, isDirectory: true)
            } ?? repositoryRoot.appendingPathComponent("eval/results", isDirectory: true),
            chatModel: environment["MACBRAIN_LIVE_CHAT_MODEL"] ?? "qwen3:8b",
            embeddingModel: environment["MACBRAIN_LIVE_EMBEDDING_MODEL"] ?? "nomic-embed-text",
            revision: gitRevision(in: repositoryRoot)
        )
        configuration.preparation = try EvalPreparationOptions.parse(environment: environment)
        configuration.preparedCacheRoot = environment["MACBRAIN_EVAL_PREPARED_CACHE_DIR"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? repositoryRoot.appendingPathComponent("eval/snapshots", isDirectory: true)
        configuration.now = try EvalClock.parse(environment["MACBRAIN_EVAL_NOW"])
        configuration.relevanceFile = environment["MACBRAIN_EVAL_RELEVANCE"].map {
            URL(fileURLWithPath: $0)
        } ?? repositoryRoot.appendingPathComponent("eval/relevance.local.json")
        // The app's intent check, unless the run measures the rule gate
        // alone (`MACBRAIN_EVAL_INTENT=off`).
        if environment["MACBRAIN_EVAL_INTENT"] != "off" {
            configuration.intentClassifier = OllamaQuestionIntentClassifier(client: OllamaClient())
        }
        return configuration
    }

    /// Short HEAD SHA, suffixed `-dirty` when tracked files have changes.
    static func gitRevision(in directory: URL) -> String {
        guard let sha = git(["rev-parse", "--short", "HEAD"], in: directory), !sha.isEmpty else {
            return "nogit"
        }
        let status = git(["status", "--porcelain", "--untracked-files=no"], in: directory) ?? ""
        return status.isEmpty ? sha : sha + "-dirty"
    }

    private static func git(_ arguments: [String], in directory: URL) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path] + arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
