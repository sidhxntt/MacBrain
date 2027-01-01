import Foundation
import XCTest
@testable import MacBrain

/// Opt-in conversation evals over the user's own indexed data: `make
/// eval-conversations` and `make eval-mixed`. See `eval/README.md`.
final class ConversationEvalTests: XCTestCase {
    func testConversationEval() async throws {
        let environment = MacBrainEnvironment.current
        try XCTSkipUnless(
            environment["MACBRAIN_EVAL_CONVERSATION_RUN"] == "1",
            "Run `make eval-conversations` to hold the conversations in eval/conversations.local.json with the real pipeline."
        )
        let file = environment["MACBRAIN_EVAL_CONVERSATIONS"].map { URL(fileURLWithPath: $0) }
            ?? RealDataEvalTests.repositoryRoot.appendingPathComponent("eval/conversations.local.json")
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw XCTSkip("No conversations file at \(file.path). See eval/README.md to create one.")
        }
        var conversations = try JSONDecoder().decode(ConversationEvalFile.self, from: Data(contentsOf: file))
        // "recording,todo-switch": only those, for a quick check.
        if let only = environment["MACBRAIN_EVAL_ONLY"], !only.isEmpty {
            let ids = Set(only.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
            conversations.conversations.removeAll { !ids.contains($0.id) }
        }
        try await run(conversations, environment: environment)
    }

    func testMixedConversationEval() async throws {
        let environment = MacBrainEnvironment.current
        try XCTSkipUnless(
            environment["MACBRAIN_EVAL_MIXED_RUN"] == "1",
            "Run `make eval-mixed` to interleave the questions of eval/questions.local.json into random conversations."
        )
        let file = try RealDataEvalTests.configuration(environment).questionsFile
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw XCTSkip("No questions file at \(file.path). See eval/README.md to create one.")
        }
        let conversations = ConversationMixer.conversations(
            from: try EvalQuestionPlan.decode(Data(contentsOf: file)),
            seed: environment["MACBRAIN_EVAL_SEED"].flatMap(UInt64.init) ?? 1,
            count: environment["MACBRAIN_EVAL_MIXED_COUNT"].flatMap(Int.init) ?? 12
        )
        let withholds = (environment["MACBRAIN_EVAL_WITHHOLDS"] ?? "").split(separator: ",").map(String.init)
        try await run(ConversationEvalFile(withholds: withholds, conversations: conversations), environment: environment, scope: .dumpsAndStaleTopics)
    }

    private func run(
        _ file: ConversationEvalFile,
        environment: [String: String],
        scope: ConversationScoring.Scope = .all
    ) async throws {
        var configuration = ConversationEvalConfiguration(base: try RealDataEvalTests.configuration(environment))
        configuration.label = environment["MACBRAIN_EVAL_LABEL"] ?? ""
        configuration.repeats = environment["MACBRAIN_EVAL_REPEATS"].flatMap(Int.init) ?? 1
        configuration.savesAnswers = environment["MACBRAIN_EVAL_SAVE_ANSWERS"] == "1"
        configuration.scope = scope
        // The app's provider, with its own timeouts.
        let runner = ConversationEvalRunner(configuration: configuration, provider: OllamaProvider())
        do {
            let result = try await runner.run(file)
            print(result.report.summary)
            print("Results: \(result.markdownURL.path)")
        } catch let skip as RealDataEvalSkip {
            throw XCTSkip(skip.description)
        }
    }
}
