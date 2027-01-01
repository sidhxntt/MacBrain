import Foundation
@testable import MacBrain

/// The results of one conversation run: identifiers, codes and numbers only.
struct ConversationEvalReport: Codable, Equatable, Sendable {
    /// An answer request that spent this long loading the model did not find
    /// it in memory (a warm request reports well under 200 ms).
    static let modelLoadMilliseconds = 1_000

    struct Group: Codable, Equatable, Sendable {
        let name: String
        let passed: EvalRatio
        let stale: Int
        /// Turns that were looked at for an earlier topic; `stale` is out of
        /// these, and says nothing when there are none.
        let staleChecked: Int
        let dumps: Int
        /// Turns whose answer showed a secret the file withholds.
        let secrets: Int
        let medianLatencyMs: Int?
    }

    struct ConversationSummary: Codable, Equatable, Sendable {
        let id: String
        let passed: EvalRatio
        /// Runs in which every turn passed.
        let wholeRuns: EvalRatio
        /// Failing turns with how many runs each failed in.
        let failing: [String: Int]
    }

    let generatedAt: Date
    let revision: String
    let label: String
    let chatModel: String
    let embeddingModel: String
    let repeats: Int
    /// `false` when the run measured something other than the app at rest;
    /// its figures must not be compared.
    let valid: Bool
    let invalidReasons: [String]
    /// Conversations not run, with the reason.
    let skipped: [String: String]
    let overall: Group
    let kinds: [Group]
    let conversations: [ConversationSummary]
    /// Turns failing each check.
    let checks: [String: Int]
    let relevance: EvalRelevanceScore?
    /// Turns the intent check gave no label for (a busy model); the rule
    /// gate decided those alone.
    let intentUnavailable: Int
    let answeredFromCache: Int
    let turns: [ConversationTurnScore]
    let preparation: EvalPreparationReport

    init(
        generatedAt: Date, revision: String, label: String, chatModel: String, embeddingModel: String,
        repeats: Int, warmUpProblem: String?, skipped: [String: String], turns: [ConversationTurnScore],
        preparation: EvalPreparationReport
    ) {
        self.generatedAt = generatedAt
        self.revision = revision
        self.label = label
        self.chatModel = chatModel
        self.embeddingModel = embeddingModel
        self.repeats = repeats
        self.skipped = skipped
        self.turns = turns
        self.preparation = preparation
        invalidReasons = Self.invalidReasons(warmUpProblem: warmUpProblem, turns: turns)
        valid = invalidReasons.isEmpty
        overall = Self.group("overall", turns)
        kinds = ConversationEvalTurn.Kind.allCases.compactMap { kind in
            let matching = turns.filter { $0.kind == kind }
            return matching.isEmpty ? nil : Self.group(kind.rawValue, matching)
        }
        var order = [String]()
        for turn in turns where !order.contains(turn.conversation) { order.append(turn.conversation) }
        conversations = order.map { id in
            let own = turns.filter { $0.conversation == id }
            let runs = Dictionary(grouping: own, by: \.run).values
            return ConversationSummary(
                id: id,
                passed: EvalRatio(own.map(\.passed)),
                wholeRuns: EvalRatio(runs.map { $0.allSatisfy(\.passed) }),
                failing: Dictionary(grouping: own.filter { !$0.passed }, by: \.turn).mapValues(\.count)
            )
        }
        checks = Dictionary(
            grouping: turns.flatMap { turn in Set(turn.failures.map(\.check.rawValue)) }, by: \.self
        ).mapValues(\.count)
        relevance = EvalRelevanceScore.total(turns.map { turn in
            guard let citations = turn.irrelevantCitations, let evidence = turn.irrelevantEvidence else { return nil }
            return EvalRelevanceScore(
                citations: turn.citations, irrelevantCitations: citations,
                evidence: turn.evidence, irrelevantEvidence: evidence
            )
        })
        intentUnavailable = turns.count { $0.intent == RetrievalGateTrace.Intent.unavailable.rawValue }
        answeredFromCache = turns.count(where: \.fromCache)
    }

    private static func group(_ name: String, _ turns: [ConversationTurnScore]) -> Group {
        let latencies = turns.filter { !$0.fromCache }.map(\.latencyMs).sorted()
        return Group(
            name: name,
            passed: EvalRatio(turns.map(\.passed)),
            stale: turns.count(where: \.isStale),
            staleChecked: turns.count(where: \.staleChecked),
            dumps: turns.count(where: \.isDump),
            secrets: turns.count { $0.failed(.secret) },
            medianLatencyMs: latencies.isEmpty ? nil : latencies[latencies.count / 2]
        )
    }

    /// Why the run did not measure the app at rest: meaning-based search
    /// failed or was not ready, a model was loaded in the middle, or the
    /// runtime was not there.
    static func invalidReasons(warmUpProblem: String?, turns: [ConversationTurnScore]) -> [String] {
        func list(_ reason: String, _ matching: [ConversationTurnScore]) -> String? {
            guard !matching.isEmpty else { return nil }
            let names = matching.prefix(5).map { "\($0.conversation)/\($0.turn) run \($0.run)" }.joined(separator: ", ")
            return "\(reason) in \(matching.count) turns (\(names)\(matching.count > 5 ? ", …" : ""))"
        }
        return [
            warmUpProblem.map { "warm-up: \($0)" },
            list("semantic search failed", turns.filter { $0.semanticSearch?.failed == true }),
            list("semantic search was not ready", turns.filter { ($0.semanticSearch?.pending ?? 0) > 0 }),
            list("the chat model was loaded mid-run", turns.filter { ($0.loadMs ?? 0) >= modelLoadMilliseconds }),
            list("the model runtime was unavailable", turns.filter {
                ["provider-unavailable", "lexical-fallback", "failed"].contains($0.terminal)
            }),
        ].compactMap { $0 }
    }

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    private static func stale(_ group: Group) -> String {
        group.staleChecked == 0 ? "not checked" : "\(group.stale) of \(group.staleChecked) checked"
    }

    /// The tables the test log shows too.
    var summary: String {
        var lines = [
            valid ? "Run: VALID" : "Run: INVALID (do not compare) - " + invalidReasons.joined(separator: "; "),
            "",
            "| Kind | Turns passed | Stale topic | Raw dump | Secret shown | Median latency (ms) |",
            "|---|---:|---:|---:|---:|---:|",
        ]
        for group in [overall] + kinds {
            lines.append(
                "| \(group.name) | \(group.passed.rendered) | \(Self.stale(group)) | \(group.dumps) | \(group.secrets) | "
                    + "\(group.medianLatencyMs.map(String.init) ?? "–") |"
            )
        }
        lines += [
            "",
            "| Conversation | Turns passed | Whole runs passed | Failing turns (runs) |",
            "|---|---:|---:|---|",
        ]
        for conversation in conversations {
            let failing = turns.map(\.turn).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                .compactMap { id in conversation.failing[id].map { "\(id) (\($0))" } }
                .joined(separator: ", ")
            lines.append(
                "| \(conversation.id) | \(conversation.passed.rendered) | \(conversation.wholeRuns.rendered) | \(failing) |"
            )
        }
        return lines.joined(separator: "\n")
    }

    var markdown: String {
        let checkLine = checks.sorted { ($1.value, $0.key) < ($0.value, $1.key) }
            .map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        let relevanceLine = relevance.map { total in
            "irrelevant citations \(EvalRatio(hits: total.irrelevantCitations, total: total.citations).rendered), "
                + "irrelevant evidence sent \(EvalRatio(hits: total.irrelevantEvidence, total: total.evidence).rendered)"
        } ?? "no labels"
        var lines = [
            "# MacBrain conversations \(EvalReportRenderer.fileStem(generatedAt: generatedAt, revision: revision))",
            "",
            "- Revision: \(revision)",
            "- Label: \(label.isEmpty ? "–" : label)",
            "- Chat model: \(chatModel); embedding model: \(embeddingModel)",
            "- Repeats: \(repeats)",
            "- Prepared cache: \(preparation.cacheKey ?? "–")\(preparation.cacheReused ? " (reused)" : "")",
            "- Turns failing each check: \(checkLine.isEmpty ? "none" : checkLine)",
            "- Relevance: \(relevanceLine)",
            "- Answered from the response cache: \(answeredFromCache)",
            "- Intent check gave no label: \(intentUnavailable)",
        ]
        if !skipped.isEmpty {
            lines.append("- Skipped: " + skipped.sorted { $0.key < $1.key }.map { "\($0.key) (\($0.value))" }.joined(separator: ", "))
        }
        lines += ["", summary, "", "## Turns", ""]
        lines += [
            "| Conversation | Turn | Run | Kind | Result | Why | Route | Terminal | Latency (ms) | Prompt / answer tokens | Load (ms) | Cited (irrelevant) | Shown (irrelevant) |",
            "|---|---|---:|---|---|---|---|---|---:|---:|---:|---:|---:|",
        ]
        func number(_ value: Int?) -> String { value.map(String.init) ?? "–" }
        for turn in turns {
            let why = turn.failures
                .map { $0.detail.isEmpty ? $0.check.rawValue : "\($0.check.rawValue): \($0.detail)" }
                .joined(separator: "; ")
            lines.append(
                "| \(turn.conversation) | \(turn.turn) | \(turn.run) | \(turn.kind.rawValue) | \(turn.passed ? "pass" : "FAIL") | \(why) | "
                    + "\(turn.route) | \(turn.terminal)\(turn.fromCache ? " (cached)" : "") | \(turn.latencyMs) | "
                    + "\(number(turn.promptTokens)) / \(number(turn.answerTokens)) | \(number(turn.loadMs)) | "
                    + "\(turn.citations) (\(number(turn.irrelevantCitations))) | \(turn.evidence) (\(number(turn.irrelevantEvidence))) |"
            )
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
