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

/// One piece of local content an answer was built from, keyed by its
/// citation ID: an evidence block passed to the model, or a whole document
/// rendered directly by a route that skips the model.
struct RetrievalTraceEvidence: Equatable, Sendable {
    /// Empty when the answer lists the document without a citation marker
    /// (`connector-query`).
    let citationID: String
    let item: RetrievalTraceItem

    /// A whole document rendered into the answer without retrieval. It has no
    /// chunk, so `chunkID` repeats the document ID.
    static func document(
        _ document: ConnectorDocument,
        connectorKind: String,
        citationID: String = ""
    ) -> Self {
        Self(
            citationID: citationID,
            item: RetrievalTraceItem(
                chunkID: document.id,
                documentID: document.id,
                sourceID: document.connectorID,
                connectorKind: connectorKind,
                documentTitle: document.title
            )
        )
    }
}

/// How one question was answered: the route, what retrieval ranked, what the
/// model saw, and which evidence the final answer cites.
struct RetrievalTrace: Equatable, Sendable {
    static let candidateLimit = 16

    let plan: LocalQueryPlan
    /// Stable route name, matching the `plan=` log value.
    let route: String
    /// False when no retrieval stage ran for this question (a route that
    /// skips retrieval, or evidence inherited from the conversation), so
    /// `candidates` says nothing about ranking quality.
    let retrievalRan: Bool
    /// What the semantic (vector) step of the last retrieval stage covered,
    /// counts only: searched, still loading, over the memory cap, failed.
    /// `nil` when no semantic step ran.
    let semanticSearch: VectorSearchSummary?
    /// Ranked candidates of the last retrieval stage that ran, before
    /// per-source and budget truncation; at most `candidateLimit`.
    let candidates: [RetrievalTraceItem]
    /// Local content used for the answer, in citation order: the evidence
    /// passed to the model, or the documents a `file-ready` or
    /// `connector-query` answer was rendered from.
    let evidence: [RetrievalTraceEvidence]
    /// Terminal category, matching the `terminal=` log value except that a
    /// model answer replaced by the raw-evidence fallback is `citation-fallback`.
    let terminal: String
    /// The full text returned to the caller.
    let answer: String
    /// Evidence whose citation ID appears in `answer`, in evidence order.
    let citations: [RetrievalTraceEvidence]

    /// - Parameters:
    ///   - rankedCandidates: `nil` when no retrieval stage ran.
    ///   - evidence: Evidence blocks passed to the model.
    ///   - documents: Whole documents the answer was rendered from directly.
    init(
        plan: LocalQueryPlan,
        route: String,
        rankedCandidates: [RetrievalTraceItem]?,
        evidence: [RetrievalEvidence],
        documents: [RetrievalTraceEvidence] = [],
        semanticSearch: VectorSearchSummary? = nil,
        terminal: String,
        answer: String
    ) {
        self.plan = plan
        self.route = route
        self.retrievalRan = rankedCandidates != nil
        self.semanticSearch = semanticSearch
        let rankedCandidates = rankedCandidates ?? []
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
        } + documents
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
    /// `nil` until a retrieval stage has run.
    var rankedCandidates: [RetrievalTraceItem]?
    /// What the semantic step covered; `nil` until one has run.
    var semanticSearch: VectorSearchSummary?

    func emit(
        terminal: String,
        answer: String,
        evidence: [RetrievalEvidence] = [],
        documents: @autoclosure () -> [RetrievalTraceEvidence] = []
    ) {
        guard let sink else { return }
        sink(RetrievalTrace(
            plan: plan,
            route: route,
            rankedCandidates: rankedCandidates,
            evidence: evidence,
            documents: documents(),
            semanticSearch: semanticSearch,
            terminal: terminal,
            answer: answer
        ))
    }
}
