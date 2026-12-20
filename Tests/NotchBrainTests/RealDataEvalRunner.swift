import Foundation
@testable import NotchBrain

/// A reason the eval cannot run on this machine; the test reports it as a skip.
struct RealDataEvalSkip: Error, CustomStringConvertible {
    let description: String
}

struct RealDataEvalConfiguration: Sendable {
    /// Holds `macbrain.sqlite` (+ `-wal`, `-shm`) and `local-sources.json`.
    /// Only ever read: the runner works on a temporary copy.
    let dataDirectory: URL
    let questionsFile: URL
    let resultsDirectory: URL
    let chatModel: String
    let embeddingModel: String
    /// Short git revision used in the results file name.
    let revision: String
    var questionTimeout: Duration = .seconds(180)
}

struct RealDataEvalResult: Sendable {
    let report: EvalRunReport
    let markdownURL: URL
    let jsonURL: URL
}

/// Runs the production answer pipeline (without the response cache) over a
/// copy of a NotchBrain data directory and scores it against the questions
/// file. Never prints or writes answer text, titles, or evidence.
struct RealDataEvalRunner {
    static let databaseFileName = "macbrain.sqlite"
    static let sourcesFileName = "local-sources.json"

    let configuration: RealDataEvalConfiguration
    let provider: any InferenceProvider

    func run() async throws -> RealDataEvalResult {
        let plan = try loadPlan()
        try checkDataDirectory()

        let workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-eval-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workDirectory) }
        try copyDataDirectory(to: workDirectory)

        let database = try NotchBrainDatabase(
            url: workDirectory.appendingPathComponent(Self.databaseFileName)
        )
        let repository = LocalSourceRepository(
            fileURL: workDirectory.appendingPathComponent(Self.sourcesFileName),
            database: database
        )
        try await repository.bootstrap()
        guard !(await repository.allRecords()).isEmpty else {
            throw RealDataEvalSkip(description: "The NotchBrain database copy has no connected sources.")
        }
        try await checkProvider()

        let traces = EvalTraceBox()
        let chatModel = configuration.chatModel
        let embeddingModel = configuration.embeddingModel
        let responder = StreamingChatResponder(
            provider: provider,
            repository: repository,
            selectedModel: { chatModel },
            selectedEmbeddingModel: { embeddingModel },
            fallback: LocalMockChatResponder(),
            retrievalTrace: { traces.record($0) }
        )

        var scores = [EvalQuestionScore]()
        for conversation in plan.conversations {
            var historyAfterTurn = [[ChatMessage]]()
            for turn in conversation.turns {
                let history = turn.parentTurn.map { historyAfterTurn[$0] } ?? []
                let outcome = await ask(
                    turn.question.question,
                    conversation: history,
                    responder: responder,
                    traces: traces
                )
                scores.append(EvalScoring.score(turn.question, outcome: outcome))
                historyAfterTurn.append(history + [
                    ChatMessage(role: .user, text: turn.question.question),
                    Self.assistantMessage(outcome.answer),
                ])
            }
        }

        let report = EvalRunReport(
            generatedAt: .now,
            revision: configuration.revision,
            chatModel: chatModel,
            embeddingModel: embeddingModel,
            skipped: plan.skipped,
            questions: scores
        )
        return try write(report)
    }

    private func loadPlan() throws -> EvalQuestionPlan {
        let path = configuration.questionsFile.path
        guard FileManager.default.fileExists(atPath: path) else {
            throw RealDataEvalSkip(
                description: "No questions file at \(path). See eval/README.md to create one."
            )
        }
        let plan = EvalQuestionPlan(
            questions: try EvalQuestionPlan.decode(Data(contentsOf: configuration.questionsFile))
        )
        guard plan.runnableCount > 0 else {
            throw RealDataEvalSkip(
                description: "The questions file has no filled entries (\(plan.skipped.count) skipped). Replace the TODO fields first."
            )
        }
        return plan
    }

    private func checkDataDirectory() throws {
        let database = configuration.dataDirectory.appendingPathComponent(Self.databaseFileName)
        let size = (try? FileManager.default.attributesOfItem(atPath: database.path)[.size] as? Int) ?? nil
        guard let size else {
            throw RealDataEvalSkip(description: "No NotchBrain database at \(database.path).")
        }
        guard size > 0 else {
            throw RealDataEvalSkip(description: "The NotchBrain database at \(database.path) is empty.")
        }
    }

    private func copyDataDirectory(to destination: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
        let names = [
            Self.databaseFileName,
            Self.databaseFileName + "-wal",
            Self.databaseFileName + "-shm",
            Self.sourcesFileName,
        ]
        for name in names {
            let source = configuration.dataDirectory.appendingPathComponent(name)
            guard fileManager.fileExists(atPath: source.path) else { continue }
            try fileManager.copyItem(at: source, to: destination.appendingPathComponent(name))
        }
    }

    private func checkProvider() async throws {
        guard case let .ready(models) = await provider.status(),
              models.contains(where: { $0.name == configuration.chatModel }) else {
            throw RealDataEvalSkip(
                description: "Ollama at 127.0.0.1 is not ready or \(configuration.chatModel) is not installed."
            )
        }
    }

    private func ask(
        _ prompt: String,
        conversation: [ChatMessage],
        responder: StreamingChatResponder,
        traces: EvalTraceBox
    ) async -> EvalAnswerOutcome {
        traces.reset()
        let startedAt = ContinuousClock.now
        let collector = Task {
            var answer = ""
            do {
                for try await token in responder.stream(to: prompt, conversation: conversation) {
                    answer.append(token)
                }
            } catch {
                // The trace records the failure terminal; keep any partial text.
            }
            return answer
        }
        let timeout = configuration.questionTimeout
        let watchdog = Task {
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return false
            }
            collector.cancel()
            return true
        }
        let answer = await collector.value
        let latency = startedAt.duration(to: .now)
        watchdog.cancel()
        let timedOut = await watchdog.value
        return EvalAnswerOutcome(
            trace: traces.last,
            answer: answer,
            terminalOverride: timedOut ? "timeout" : nil,
            latency: latency
        )
    }

    /// Mirrors `ChatStore`: an assistant turn is grounded by the citation IDs
    /// listed in its rendered Sources section.
    private static func assistantMessage(_ answer: String) -> ChatMessage {
        var seen = Set<String>()
        let grounding = ChatCitationCard.parse(from: answer)
            .map(\.citationID)
            .filter { seen.insert($0).inserted }
        return ChatMessage(role: .assistant, text: answer, groundingSourceIDs: grounding)
    }

    private func write(_ report: EvalRunReport) throws -> RealDataEvalResult {
        try FileManager.default.createDirectory(
            at: configuration.resultsDirectory,
            withIntermediateDirectories: true
        )
        let stem = EvalReportRenderer.fileStem(generatedAt: report.generatedAt, revision: report.revision)
        let markdownURL = configuration.resultsDirectory.appendingPathComponent(stem + ".md")
        let jsonURL = configuration.resultsDirectory.appendingPathComponent(stem + ".json")
        try Data(EvalReportRenderer.markdown(report).utf8).write(to: markdownURL, options: .atomic)
        try EvalReportRenderer.json(report).write(to: jsonURL, options: .atomic)
        return RealDataEvalResult(report: report, markdownURL: markdownURL, jsonURL: jsonURL)
    }
}

/// In-memory trace sink for one question at a time.
final class EvalTraceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var traces = [RetrievalTrace]()

    func record(_ trace: RetrievalTrace) {
        lock.withLock { traces.append(trace) }
    }

    func reset() {
        lock.withLock { traces.removeAll() }
    }

    var last: RetrievalTrace? {
        lock.withLock { traces.last }
    }
}
