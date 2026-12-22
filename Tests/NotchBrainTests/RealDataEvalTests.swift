import Foundation
import XCTest
@testable import NotchBrain

/// Opt-in accuracy eval over the user's own indexed data. Run with `make eval`.
/// See `eval/README.md` for the questions file and the environment variables.
final class RealDataEvalTests: XCTestCase {
    func testRealDataEval() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(
            environment["NOTCHBRAIN_EVAL"] == "1",
            "Set NOTCHBRAIN_EVAL=1 (or run `make eval`) to score the real pipeline against eval/questions.local.json."
        )

        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let defaultDataDirectory = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacBrain", isDirectory: true)
        var configuration = RealDataEvalConfiguration(
            dataDirectory: environment["NOTCHBRAIN_EVAL_DATA_DIR"].map {
                URL(fileURLWithPath: $0, isDirectory: true)
            } ?? defaultDataDirectory,
            questionsFile: environment["NOTCHBRAIN_EVAL_QUESTIONS"].map {
                URL(fileURLWithPath: $0)
            } ?? repositoryRoot.appendingPathComponent("eval/questions.local.json"),
            resultsDirectory: environment["NOTCHBRAIN_EVAL_RESULTS_DIR"].map {
                URL(fileURLWithPath: $0, isDirectory: true)
            } ?? repositoryRoot.appendingPathComponent("eval/results", isDirectory: true),
            chatModel: environment["NOTCHBRAIN_LIVE_CHAT_MODEL"] ?? "qwen3:8b",
            embeddingModel: environment["NOTCHBRAIN_LIVE_EMBEDDING_MODEL"] ?? "nomic-embed-text",
            revision: Self.gitRevision(in: repositoryRoot)
        )
        configuration.preparation = try EvalPreparationOptions.parse(environment: environment)
        configuration.preparedCacheRoot = environment["NOTCHBRAIN_EVAL_PREPARED_CACHE_DIR"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? repositoryRoot.appendingPathComponent("eval/snapshots", isDirectory: true)
        // The app's intent check, unless the run measures the rule gate
        // alone (`NOTCHBRAIN_EVAL_INTENT=off`).
        if environment["NOTCHBRAIN_EVAL_INTENT"] != "off" {
            configuration.intentClassifier = OllamaQuestionIntentClassifier(client: OllamaClient())
        }
        let runner = RealDataEvalRunner(
            configuration: configuration,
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

    /// Short HEAD SHA, suffixed `-dirty` when tracked files have changes.
    private static func gitRevision(in directory: URL) -> String {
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
