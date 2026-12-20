import Foundation

/// Receives one `RetrievalTrace` per answered question. Opt-in and in-memory
/// only: the app never installs a sink, and implementations must not log or
/// persist the trace (it carries document titles and the answer text).
typealias RetrievalTraceSink = @Sendable (RetrievalTrace) -> Void

/// One retrieved chunk, identified without its text.
struct RetrievalTraceItem: Equatable, Sendable {
    let chunkID: UUID
    /// `nil` when the evidence did not come from the index (for example,
    /// evidence inherited from an earlier answer in the conversation).
    let documentID: UUID?
    let sourceID: UUID?
    /// `SourceConnectorKind.rawValue` of the owning source.
    let connectorKind: String
    let documentTitle: String
}

/// An evidence block as passed to the model, keyed by its citation ID.
struct RetrievalTraceEvidence: Equatable, Sendable {
    let citationID: String
    let item: RetrievalTraceItem
}

/// How one question was answered: the route, what retrieval ranked, what the
/// model saw, and which evidence the final answer cites.
struct RetrievalTrace: Equatable, Sendable {
    static let candidateLimit = 16

    let plan: LocalQueryPlan
    /// Stable route name, matching the `plan=` log value.
    let route: String
    /// Ranked candidates of the last retrieval stage that ran, before
    /// per-source and budget truncation; at most `candidateLimit`.
    let candidates: [RetrievalTraceItem]
    /// Evidence used for the answer, in citation order.
    let evidence: [RetrievalTraceEvidence]
    /// Terminal category, matching the `terminal=` log value except that a
    /// model answer replaced by the raw-evidence fallback is `citation-fallback`.
    let terminal: String
    /// The full text returned to the caller.
    let answer: String
    /// Evidence whose citation ID appears in `answer`, in evidence order.
    let citations: [RetrievalTraceEvidence]

    init(
        plan: LocalQueryPlan,
        route: String,
        rankedCandidates: [RetrievalTraceItem],
        evidence: [RetrievalEvidence],
        terminal: String,
        answer: String
    ) {
        self.plan = plan
        self.route = route
        self.candidates = Array(rankedCandidates.prefix(Self.candidateLimit))
        let tracedEvidence = evidence.map { evidence in
            RetrievalTraceEvidence(
                citationID: evidence.citationID,
                item: rankedCandidates.first { $0.chunkID == evidence.chunkID }
                    ?? RetrievalTraceItem(
                        chunkID: evidence.chunkID,
                        documentID: nil,
                        sourceID: nil,
                        connectorKind: evidence.sourceType,
                        documentTitle: evidence.sourceTitle
                    )
            )
        }
        self.evidence = tracedEvidence
        self.terminal = terminal
        self.answer = answer
        let cited = CitationValidator.citationIDs(in: answer)
        self.citations = tracedEvidence.filter { cited.contains($0.citationID) }
    }
}

/// Collects trace state while `StreamingChatResponder` answers one question.
/// Builds nothing when no sink is installed.
struct RetrievalTraceRecorder: Sendable {
    let sink: RetrievalTraceSink?
    let plan: LocalQueryPlan
    let route: String
    var rankedCandidates: [RetrievalTraceItem] = []

    func emit(terminal: String, answer: String, evidence: [RetrievalEvidence] = []) {
        guard let sink else { return }
        sink(RetrievalTrace(
            plan: plan,
            route: route,
            rankedCandidates: rankedCandidates,
            evidence: evidence,
            terminal: terminal,
            answer: answer
        ))
    }
}
