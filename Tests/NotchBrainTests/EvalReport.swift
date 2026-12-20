import Foundation

/// `hits` out of the questions the metric applies to.
struct EvalRatio: Codable, Equatable, Sendable {
    let hits: Int
    let total: Int

    init(_ values: [Bool?]) {
        let applicable = values.compactMap { $0 }
        hits = applicable.filter { $0 }.count
        total = applicable.count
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
    let evidenceHit: EvalRatio
    let answerCorrect: EvalRatio
    let leakFailures: Int

    init(group: String, scores: [EvalQuestionScore]) {
        self.group = group
        n = scores.count
        hitAt6 = EvalRatio(scores.map(\.hitAt6))
        hitAt16 = EvalRatio(scores.map(\.hitAt16))
        evidenceHit = EvalRatio(scores.map(\.evidenceHit))
        answerCorrect = EvalRatio(scores.map(\.answerCorrect))
        leakFailures = scores.filter { $0.leaked == true }.count
    }

    /// The overall row followed by one row per connector, sorted by name.
    static func rows(for scores: [EvalQuestionScore]) -> [EvalSummaryRow] {
        let byConnector = Dictionary(grouping: scores) {
            $0.connector.isEmpty ? noConnectorGroup : $0.connector
        }
        return [EvalSummaryRow(group: overallGroup, scores: scores)]
            + byConnector.keys.sorted().map { EvalSummaryRow(group: $0, scores: byConnector[$0] ?? []) }
    }
}

/// Contents of one results pair. Question IDs and metrics only.
struct EvalRunReport: Codable, Equatable, Sendable {
    let generatedAt: Date
    let revision: String
    let chatModel: String
    let embeddingModel: String
    let skipped: [String: EvalQuestionPlan.SkipReason]
    let summary: [EvalSummaryRow]
    let questions: [EvalQuestionScore]

    init(
        generatedAt: Date,
        revision: String,
        chatModel: String,
        embeddingModel: String,
        skipped: [String: EvalQuestionPlan.SkipReason],
        questions: [EvalQuestionScore]
    ) {
        self.generatedAt = generatedAt
        self.revision = revision
        self.chatModel = chatModel
        self.embeddingModel = embeddingModel
        self.skipped = skipped
        self.summary = EvalSummaryRow.rows(for: questions)
        self.questions = questions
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
            "| Group | n | hit@6 | hit@16 | Evidence hit | Answer correct | Leak failures |",
            "|---|---:|---:|---:|---:|---:|---:|",
        ]
        let body = rows.map { row in
            "| \(row.group) | \(row.n) | \(row.hitAt6.rendered) | \(row.hitAt16.rendered) | "
                + "\(row.evidenceHit.rendered) | \(row.answerCorrect.rendered) | \(row.leakFailures) |"
        }
        return (header + body).joined(separator: "\n")
    }

    static func markdown(_ report: EvalRunReport) -> String {
        let skippedByReason = Dictionary(grouping: report.skipped.values, by: \.self)
            .mapValues(\.count)
        let skippedDetail = skippedByReason.keys
            .sorted { $0.rawValue < $1.rawValue }
            .map { "\($0.rawValue) \(skippedByReason[$0] ?? 0)" }
            .joined(separator: ", ")
        return """
        # NotchBrain eval \(fileStem(generatedAt: report.generatedAt, revision: report.revision))

        - Revision: \(report.revision)
        - Chat model: \(report.chatModel)
        - Embedding model: \(report.embeddingModel)
        - Questions run: \(report.questions.count)
        - Questions skipped: \(report.skipped.count)\(skippedDetail.isEmpty ? "" : " (\(skippedDetail))")

        hit@k, evidence hit, and citation checks apply only to questions with an `expectedItemTitle`. Per-question metrics are in the sibling `.json`.

        \(summaryTable(report.summary))

        """
    }

    static func json(_ report: EvalRunReport) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(report)
    }
}
