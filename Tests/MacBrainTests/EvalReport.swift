import Foundation
@testable import MacBrain

/// `hits` out of the questions the metric applies to.
struct EvalRatio: Codable, Equatable, Sendable {
    let hits: Int
    let total: Int

    init(_ values: [Bool?]) {
        let applicable = values.compactMap { $0 }
        hits = applicable.filter { $0 }.count
        total = applicable.count
    }

    init(hits: Int, total: Int) {
        self.hits = hits
        self.total = total
    }

    var rendered: String {
        guard total > 0 else { return "–" }
        let percent = Int((Double(hits) / Double(total) * 100).rounded())
        return "\(hits)/\(total) (\(percent)%)"
    }
}

struct EvalSummaryRow: Codable, Equatable, Sendable {
    static let overallGroup = "overall"
    static let noConnectorGroup = "(none)"

    let group: String
    let n: Int
    let hitAt6: EvalRatio
    let hitAt16: EvalRatio
    /// Mean reciprocal rank of the expected item over the questions hit@k
    /// applies to (0 for an item outside the traced candidates); `nil` when
    /// there are none.
    let meanReciprocalRank: Double?
    let evidenceHit: EvalRatio
    /// The answer cites a block that backs it (`citationHitBasis`).
    let citationHit: EvalRatio
    /// Strict: the answer cites the expected item itself.
    let citationHitExpected: EvalRatio
    /// Lenient: a raw-evidence fallback that contains the facts counts.
    let answerCorrect: EvalRatio
    /// Strict: fallback answers count as wrong.
    let answerCorrectModel: EvalRatio
    /// `answerCorrect` with literal fact matching: a month-name date the
    /// answer writes as an ISO date counts as missing.
    let answerCorrectLiteral: EvalRatio
    /// `answerCorrectModel` with literal fact matching.
    let answerCorrectModelLiteral: EvalRatio
    let fallbacks: Int
    let leakFailures: Int
    /// Questions where vector search contributed at least one candidate, out
    /// of those for which a semantic step ran.
    let semantic: EvalRatio
    /// Questions whose model answer had every cited sentence backed by its
    /// blocks the first time, out of those whose answer was checked.
    let citationSupported: EvalRatio
    /// The same for the answer shown, after a corrective request.
    let citationSupportedFinal: EvalRatio

    init(group: String, scores: [EvalQuestionScore]) {
        self.group = group
        n = scores.count
        hitAt6 = EvalRatio(scores.map(\.hitAt6))
        hitAt16 = EvalRatio(scores.map(\.hitAt16))
        let reciprocalRanks = scores
            .filter { $0.hitAt16 != nil }
            .map { $0.expectedRank.map { 1 / Double($0) } ?? 0 }
        meanReciprocalRank = reciprocalRanks.isEmpty
            ? nil
            : reciprocalRanks.reduce(0, +) / Double(reciprocalRanks.count)
        evidenceHit = EvalRatio(scores.map(\.evidenceHit))
        citationHit = EvalRatio(scores.map(\.citationHit))
        citationHitExpected = EvalRatio(scores.map(\.citationHitExpected))
        answerCorrect = EvalRatio(scores.map(\.answerCorrect))
        answerCorrectModel = EvalRatio(scores.map(\.answerCorrectModel))
        answerCorrectLiteral = EvalRatio(scores.map(\.answerCorrectLiteral))
        answerCorrectModelLiteral = EvalRatio(scores.map(\.answerCorrectModelLiteral))
        fallbacks = scores.filter(\.fallback).count
        leakFailures = scores.filter { $0.leaked == true }.count
        semantic = EvalRatio(scores.map(\.semantic))
        citationSupported = EvalRatio(scores.map { $0.citationSupport?.firstSupported })
        citationSupportedFinal = EvalRatio(scores.map { $0.citationSupport?.finalSupported })
    }

    var renderedMeanReciprocalRank: String {
        meanReciprocalRank.map { String(format: "%.2f", $0) } ?? "–"
    }

    /// The overall row followed by one row per connector, sorted by name.
    static func rows(for scores: [EvalQuestionScore]) -> [EvalSummaryRow] {
        let byConnector = Dictionary(grouping: scores) {
            $0.connector.isEmpty ? noConnectorGroup : $0.connector
        }
        return [EvalSummaryRow(group: overallGroup, scores: scores)]
            + byConnector.keys.sorted().map { EvalSummaryRow(group: $0, scores: byConnector[$0] ?? []) }
    }

    /// One row per category that has questions, in declaration order.
    static func categoryRows(for scores: [EvalQuestionScore]) -> [EvalSummaryRow] {
        EvalQuestion.Category.allCases.compactMap { category in
            let matching = scores.filter { $0.category == category }
            return matching.isEmpty ? nil : EvalSummaryRow(group: category.rawValue, scores: matching)
        }
    }
}

/// Contents of one results pair. Question IDs and metrics only.
struct EvalRunReport: Codable, Equatable, Sendable {
    let generatedAt: Date
    let revision: String
    let chatModel: String
    let embeddingModel: String
    let skipped: [String: EvalQuestionPlan.SkipReason]
    /// Overall, then per connector.
    let summary: [EvalSummaryRow]
    /// Per category.
    let categorySummary: [EvalSummaryRow]
    let questions: [EvalQuestionScore]
    /// Which preparation ran on the copy, the prepared-cache key, and the
    /// embedding coverage the questions were asked against.
    let preparation: EvalPreparationReport
    /// Questions whose expected-item fact lines could not be read from the
    /// index under test (`EvalFactBlock.expectedFactLines`). Each was scored
    /// with the stricter rule: no duplicate with a single fact counts.
    /// `nil` in a report written before this count existed.
    let factLineReadFailures: Int?

    /// - Parameter preparation: `nil` records that no preparation ran, with
    ///   no coverage counted.
    init(
        generatedAt: Date,
        revision: String,
        chatModel: String,
        embeddingModel: String,
        skipped: [String: EvalQuestionPlan.SkipReason],
        questions: [EvalQuestionScore],
        preparation: EvalPreparationReport? = nil,
        factLineReadFailures: Int = 0
    ) {
        self.factLineReadFailures = factLineReadFailures
        self.generatedAt = generatedAt
        self.revision = revision
        self.chatModel = chatModel
        self.embeddingModel = embeddingModel
        self.skipped = skipped
        self.summary = EvalSummaryRow.rows(for: questions)
        self.categorySummary = EvalSummaryRow.categoryRows(for: questions)
        self.questions = questions
        self.preparation = preparation ?? EvalPreparationReport(
            indexIdentifier: EmbeddingIndex.currentIdentifier(embeddingModel: embeddingModel)
        )
    }
}

enum EvalReportRenderer {
    /// `<yyyyMMdd-HHmmss>-<revision>` in the local time zone.
    static func fileStem(generatedAt: Date, revision: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "\(formatter.string(from: generatedAt))-\(revision)"
    }

    static func summaryTable(_ rows: [EvalSummaryRow]) -> String {
        let header = [
            "| Group | n | hit@6 | hit@16 | MRR | Evidence hit | Citation hit | Citation hit (expected item) | Answer correct | Answer correct (model) | Answer correct (literal) | Answer correct (model, literal) | Fallback | Leak failures | Semantic | Citation supported |",
            "|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|",
        ]
        let body = rows.map { row in
            "| \(row.group) | \(row.n) | \(row.hitAt6.rendered) | \(row.hitAt16.rendered) | "
                + "\(row.renderedMeanReciprocalRank) | \(row.evidenceHit.rendered) | "
                + "\(row.citationHit.rendered) | \(row.citationHitExpected.rendered) | "
                + "\(row.answerCorrect.rendered) | \(row.answerCorrectModel.rendered) | "
                + "\(row.answerCorrectLiteral.rendered) | \(row.answerCorrectModelLiteral.rendered) | "
                + "\(row.fallbacks) | \(row.leakFailures) | \(row.semantic.rendered) | "
                + "\(row.citationSupported.rendered) |"
        }
        return (header + body).joined(separator: "\n")
    }

    /// The per-connector and per-category tables; this is all the test log shows.
    static func summaryTables(_ report: EvalRunReport) -> String {
        """
        ## By connector

        \(summaryTable(report.summary))

        ## By category

        \(summaryTable(report.categorySummary))
        """
    }

    /// Which preparation ran and the embedding coverage per connector, counts
    /// only. Printed to the test log after the summary tables.
    static func preparationSection(_ report: EvalRunReport) -> String {
        let preparation = report.preparation
        var lines = ["## Index preparation", ""]
        if preparation.steps.isEmpty {
            lines.append("- Steps: none (the copy was only migrated)")
        } else {
            lines.append("- Steps: \(preparation.steps.map(\.rawValue).joined(separator: ", "))")
        }
        if let key = preparation.cacheKey {
            lines.append("- Prepared cache: \(key) (\(preparation.cacheReused ? "reused" : "created"))")
        }
        if let seed = preparation.cacheSeededFrom {
            lines.append("- Started from prepared cache \(seed) (made under another chunker version)")
        }
        if let reused = preparation.reusedCache, !reused.complete {
            lines.append("- Reused prepared cache was incomplete: \(reused.incompleteLine)")
        }
        lines.append(
            "- Index format: schema \(preparation.schemaVersion), chunker \(preparation.chunkerVersion) (Messages \(preparation.messagesChunkerVersion)), embedding `\(preparation.indexIdentifier)`"
        )
        if let rechunk = preparation.rechunk {
            lines.append(
                "- Rechunk: \(rechunk.sources) sources, \(rechunk.documents) documents, chunks \(rechunk.chunksBefore) -> \(rechunk.chunksAfter), sources left as is (not ready or failed) \(rechunk.skippedByStatusSources)"
            )
        }
        if let embed = preparation.embed {
            lines.append(
                "- Embed: \(embed.embeddedChunks) chunks in \(embed.elapsedSeconds) s of a \(embed.budgetSeconds) s budget, stopped: \(embed.stopReason.rawValue)"
            )
        }
        let total = EvalConnectorCoverage.total(preparation.coverage)
        if preparation.steps.contains(.embed), !preparation.coverage.isEmpty, total.pendingChunks > 0 {
            lines.append(
                "- Coverage incomplete (\(total.coveragePercent)%) — stopReason \(preparation.embed?.stopReason.rawValue ?? "none")"
            )
        }
        let rebuilt = preparation.coverage.filter(\.rebuiltByConnectorOnRelaunch).map(\.connector)
        if !rebuilt.isEmpty {
            lines.append(
                "- Rebuilt by connector on relaunch: \(rebuilt.joined(separator: ", ")). The app re-syncs these into new document shapes; "
                    + "the numbers here describe their old documents re-chunked, not the post-relaunch index."
            )
        }
        lines += [
            "",
            "| Connector | Sources | Embedded | Live chunks | Set aside | Coverage | Rebuilt on relaunch | Legacy-shape documents |",
            "|---|---:|---:|---:|---:|---:|---|---:|",
        ]
        let rows = preparation.coverage + (preparation.coverage.isEmpty ? [] : [total])
        for row in rows {
            lines.append(
                "| \(row.connector) | \(row.sources) | \(row.embeddedChunks) | \(row.liveChunks) | \(row.setAsideChunks) | "
                    + "\(EvalRatio(hits: row.embeddedChunks, total: row.liveChunks).rendered) | "
                    + "\(row.rebuiltByConnectorOnRelaunch ? "yes" : "no") | \(row.legacyShapeDocuments.map(String.init) ?? "–") |"
            )
        }
        return lines.joined(separator: "\n")
    }

    static func markdown(_ report: EvalRunReport) -> String {
        let skippedByReason = Dictionary(grouping: report.skipped.values, by: \.self)
            .mapValues(\.count)
        let skippedDetail = skippedByReason.keys
            .sorted { $0.rawValue < $1.rawValue }
            .map { "\($0.rawValue) \(skippedByReason[$0] ?? 0)" }
            .joined(separator: ", ")
        return """
        # MacBrain eval \(fileStem(generatedAt: report.generatedAt, revision: report.revision))

        - Revision: \(report.revision)
        - Chat model: \(report.chatModel)
        - Embedding model: \(report.embeddingModel)
        - Questions run: \(report.questions.count)
        - Questions skipped: \(report.skipped.count)\(skippedDetail.isEmpty ? "" : " (\(skippedDetail))")
        - Expectations computed from this index: \(derivedLine(report))
        - Relevance: \(relevanceLine(report))
        - Within latency budget: \(EvalRatio(report.questions.map(\.withinLatencyBudget)).rendered)
        - Fact-line reads failed: \(report.factLineReadFailures ?? 0)\((report.factLineReadFailures ?? 0) > 0 ? " (those questions were scored with the stricter citation rule)" : "")

        hit@6, hit@16 and MRR count only questions with an `expectedItemTitle` for which retrieval ran; evidence hit and both citation hits count every question with an `expectedItemTitle`. "Citation hit" counts an answer citing the expected item, an alternate item, or a block that holds the expected facts and is tied to the expected item; "Citation hit (expected item)" counts only the expected item. "Answer correct (model)" counts a raw-evidence fallback as wrong. "Semantic" counts questions where vector search contributed at least one candidate, out of those for which a semantic step ran. "Citation supported" counts model answers whose every cited sentence its blocks backed the first time, out of those checked. Per-question metrics are in the sibling `.json`.

        \(summaryTables(report))

        \(preparationSection(report))

        """
    }

    /// "3 (count 2, newest 1)", or "0": how many questions scored against
    /// facts `derive` read from the database under test.
    static func derivedLine(_ report: EvalRunReport) -> String {
        let operations = report.questions.compactMap(\.derivedExpectation)
        let byOperation = Dictionary(grouping: operations, by: \.self).mapValues(\.count)
        let detail = byOperation.keys.sorted().map { "\($0) \(byOperation[$0] ?? 0)" }.joined(separator: ", ")
        return detail.isEmpty ? "0" : "\(operations.count) (\(detail))"
    }

    /// Irrelevant citations and irrelevant evidence over the questions with a
    /// relevance label, by whether the question is general.
    static func relevanceLine(_ report: EvalRunReport) -> String {
        func line(_ name: String, _ scores: [EvalQuestionScore]) -> String? {
            EvalRelevanceScore.total(scores.map(\.relevance)).map { total in
                "\(name): irrelevant citations \(EvalRatio(hits: total.irrelevantCitations, total: total.citations).rendered), "
                    + "irrelevant evidence sent \(EvalRatio(hits: total.irrelevantEvidence, total: total.evidence).rendered)"
            }
        }
        let lines = [
            line("personal", report.questions.filter { $0.category != .public }),
            line("general", report.questions.filter { $0.category == .public }),
        ].compactMap { $0 }
        return lines.isEmpty ? "no labels" : lines.joined(separator: "; ")
    }

    static func json(_ report: EvalRunReport) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(report)
    }
}
