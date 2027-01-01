import Foundation

/// Receives one `RetrievalTrace` per answered question. Opt-in and in-memory
/// only: the app never installs a sink, and implementations must not log or
/// persist the trace (it carries document titles and the answer text).
typealias RetrievalTraceSink = @Sendable (RetrievalTrace) -> Void

/// One retrieved chunk, identified without its text.
struct RetrievalTraceItem: Equatable, Sendable {
    let chunkID: UUID
    /// `nil` when the evidence did not come from the database index (a
    /// repository without one).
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
    /// Stable route name, matching the `plan=` log value; `structured-fallback`
    /// when a typed operation found nothing and evidence search answered.
    let route: String
    /// False when no retrieval stage ran for this question (a route that
    /// skips retrieval), so `candidates` says nothing about ranking quality.
    let retrievalRan: Bool
    /// What the semantic (vector) step of the last retrieval stage covered,
    /// counts only: searched, still loading, over the memory cap, failed.
    /// `nil` when no semantic step ran.
    let semanticSearch: VectorSearchSummary?
    /// Ranked candidates of the last retrieval stage that ran, before
    /// per-document and budget truncation; at most `candidateLimit`. Only what
    /// this question's own search ranked: chunks a follow-up carries over from
    /// the previous answer appear in `evidence`, not here.
    let candidates: [RetrievalTraceItem]
    /// Local content used for the answer, in citation order: the evidence
    /// passed to the model (the blocks the prompt budget kept, in the request
    /// that was answered when an over-long prompt was retried), or the documents a `file-ready` or
    /// `connector-query` answer was rendered from.
    let evidence: [RetrievalTraceEvidence]
    /// Terminal category, matching the `terminal=` log value except that a
    /// model answer replaced by the raw-evidence fallback is `citation-fallback`.
    /// `local-not-found` is the model reporting that its evidence does not
    /// hold the answer; `answer` is then the fixed reply, not model text.
    let terminal: String
    /// The full text returned to the caller.
    let answer: String
    /// Evidence whose citation ID appears in `answer`, in evidence order.
    let citations: [RetrievalTraceEvidence]
    /// Why the relevance gate let local evidence in or kept it out, with the
    /// raw scores it judged (no text). `nil` when no retrieval stage ran.
    let gate: RetrievalGateTrace?
    /// Whether the cited sentences of the model's answer were backed by the
    /// blocks they cite, counts only. `nil` when no cited model answer was
    /// checked.
    let citationSupport: CitationSupportTrace?

    /// - Parameters:
    ///   - rankedCandidates: `nil` when no retrieval stage ran.
    ///   - carriedOver: Chunks the previous answer cited, used only to
    ///     identify evidence the search did not rank.
    ///   - evidence: Evidence blocks passed to the model.
    ///   - documents: Whole documents the answer was rendered from directly.
    init(
        plan: LocalQueryPlan,
        route: String,
        rankedCandidates: [RetrievalTraceItem]?,
        carriedOver: [RetrievalTraceItem] = [],
        evidence: [RetrievalEvidence],
        documents: [RetrievalTraceEvidence] = [],
        semanticSearch: VectorSearchSummary? = nil,
        gate: RetrievalGateTrace? = nil,
        citationSupport: CitationSupportTrace? = nil,
        terminal: String,
        answer: String
    ) {
        self.gate = gate
        self.citationSupport = citationSupport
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
                    ?? carriedOver.first { $0.chunkID == evidence.chunkID }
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
    /// Chunks the previous answer cited, loaded for a follow-up.
    var carriedOver: [RetrievalTraceItem] = []
    /// The relevance gate's decision; `nil` until a retrieval stage has run.
    var gate: RetrievalGateTrace?

    func emit(
        terminal: String,
        answer: String,
        evidence: [RetrievalEvidence] = [],
        documents: @autoclosure () -> [RetrievalTraceEvidence] = [],
        citationSupport: CitationSupportTrace? = nil
    ) {
        guard let sink else { return }
        sink(RetrievalTrace(
            plan: plan,
            route: route,
            rankedCandidates: rankedCandidates,
            carriedOver: carriedOver,
            evidence: evidence,
            documents: documents(),
            semanticSearch: semanticSearch,
            gate: gate,
            citationSupport: citationSupport,
            terminal: terminal,
            answer: answer
        ))
    }
}

/// The citation support check of one answer (`CitationSupportCheck`):
/// counts and claim kinds, never the claims themselves.
struct CitationSupportTrace: Equatable, Sendable {
    struct Attempt: Equatable, Sendable {
        let citedSentences: Int
        let supportedSentences: Int
        let unsupportedClaims: Int
        let unknownCitationIDs: Int
        /// `CitationSupportCheck.ClaimKind` raw values of the unsupported
        /// claims, sorted, each once.
        let unsupportedKinds: [String]

        init(_ result: CitationSupportCheck.Result) {
            citedSentences = result.citedSentences
            supportedSentences = result.supportedSentences
            unsupportedClaims = result.unsupported.count
            unknownCitationIDs = result.unknownCitationIDs.count
            unsupportedKinds = Set(result.unsupported.map(\.kind.rawValue)).sorted()
        }

        init(
            citedSentences: Int,
            supportedSentences: Int,
            unsupportedClaims: Int = 0,
            unknownCitationIDs: Int = 0,
            unsupportedKinds: [String] = []
        ) {
            self.citedSentences = citedSentences
            self.supportedSentences = supportedSentences
            self.unsupportedClaims = unsupportedClaims
            self.unknownCitationIDs = unknownCitationIDs
            self.unsupportedKinds = unsupportedKinds
        }

        /// A reply that cites nothing is not supported by anything.
        var isSupported: Bool { citedSentences > 0 && unsupportedClaims == 0 && unknownCitationIDs == 0 }
    }

    /// The model's first answer.
    let first: Attempt
    /// The answer to the corrective request, when the first failed and the
    /// second came back cited; `nil` when no retry ran or it cited nothing.
    var retry: Attempt?
    /// A corrective request was sent.
    var retried: Bool
    /// The first answer was supported but content-free
    /// (`ContentFreeReplyCheck`), and the corrective request asked for the
    /// answer itself.
    var contentFree: Bool
    /// The answer to that corrective request was content-free too, so the
    /// cited blocks were shown instead.
    var retryContentFree: Bool

    init(
        first: Attempt,
        retry: Attempt? = nil,
        retried: Bool = false,
        contentFree: Bool = false,
        retryContentFree: Bool = false
    ) {
        self.first = first
        self.retry = retry
        self.retried = retried
        self.contentFree = contentFree
        self.retryContentFree = retryContentFree
    }

    /// The answer shown was checked and supported.
    var finalSupported: Bool { (retry ?? (retried ? nil : first))?.isSupported ?? false }
}

/// The relevance gate's inputs and outcome for one question, scores and fixed
/// reason strings only, so the eval can re-tune the thresholds
/// (`RetrievalConfiguration`) from real questions.
struct RetrievalGateTrace: Equatable, Sendable {
    var lexicalAccepted = false
    var lexicalReason = ""
    /// The question may be accepted by meaning (personal or source-scoped).
    var allowsSemantic = false
    /// `nil` when the semantic step did not have to decide (keyword evidence
    /// was accepted) or did not run.
    var semanticAccepted: Bool?
    var semanticReason: String?
    /// Raw keyword score of the top keyword candidate, on `lexicalScorer`'s
    /// scale.
    var topLexicalScore: Double?
    var lexicalScorer: LexicalScorer?
    /// Best share of the question's terms one keyword candidate matched.
    var topLexicalCoverage: Double?
    /// Best raw cosine of the semantic step; `nil` when it did not run.
    var topCosine: Double?
    var semanticCoverageIncomplete = false
    /// A "what about …" follow-up whose new words no evidence tied to the
    /// conversation, so it was treated as a new question.
    var topicTieFailed = false
    /// What let keyword evidence in (`EvidenceAcceptance.Basis.code`):
    /// "none", "scope", "identifier", "keyword" or "named-person".
    var basis = "none"
    /// The stricter meaning tier was allowed (a definite reference to the
    /// user's life without personal wording).
    var allowsStrictSemantic = false
    /// The fixed code of the strict tier's clause that decided it
    /// (`EvidenceAcceptancePolicy.StrictTier.clause`): why it was allowed
    /// ("record-tie", "life-reference", …) or turned down ("no-tie",
    /// "not-a-lookup", "public-form", …), "not-needed" when keyword or
    /// meaning acceptance already applied.
    var strictTierClause = "not-needed"
    /// The question was resolved as a follow-up of the conversation.
    var followUp = false
    /// The question was judged on its own new words after a topic change.
    var changedTopic = false
    /// The question read as a general-knowledge form.
    var publicForm = false
    /// The question's wording is about the user ("my", a private attribute,
    /// a date of the user's own time).
    var localWording = false
    /// A lookup about the user's records: with nothing accepted it ends in a
    /// not-found reply.
    var asksForUserRecord = false

    /// The intent check's label (`QuestionIntentClassifying`).
    enum Intent: String, Equatable, Sendable {
        case personal, general
        /// Asked and no usable reply (error, timeout, unreadable), or no
        /// classifier is configured.
        case unavailable
    }

    /// What decided whether local evidence may be used.
    enum IntentDecision: String, Equatable, Sendable {
        /// The intent check's label.
        case classifier
        /// The rule gate, because the intent check gave no label.
        case fallback
        /// The rule gate, on a path that never asks the intent check: named
        /// sources, a follow-up to a cited answer, a typed route's fallback.
        case rules
    }

    /// `nil` when the intent check was not asked (`IntentDecision.rules`).
    var intent: Intent?
    /// How long the intent check took; `nil` when it was not run.
    var intentLatencyMs: Int?
    var intentDecision = IntentDecision.rules
}
