import Foundation
import OSLog

struct StreamingChatResponder: ChatResponder {
    private static let logger = Logger(subsystem: "com.macbrain.app", category: "chat-routing")

    let provider: any InferenceProvider
    let repository: LocalSourceRepository
    let selectedModel: @MainActor @Sendable () -> String
    let selectedEmbeddingModel: @MainActor @Sendable () -> String
    let fallback: any ChatResponder
    let systemProfileProvider: any SystemProfileProviding
    let liveContextProvider: any LiveMacContextProviding
    let minimumLiveResponseDelay: Duration
    let providerStatusTimeout: Duration
    let retrievalTimeout: Duration
    let queryPlanner: LocalQueryPlanner
    let connectorQueryService: ConnectorQueryService
    let systemQueryService: SystemQueryService
    /// Opt-in, in-memory record of each answer for evaluation. `nil` in the app.
    let retrievalTrace: RetrievalTraceSink?
    /// How often a request waiting for its first token tells the caller it
    /// is alive (`ResponseActivity.writing`).
    let firstTokenHeartbeat: Duration

    init(
        provider: any InferenceProvider,
        repository: LocalSourceRepository,
        selectedModel: @escaping @MainActor @Sendable () -> String,
        selectedEmbeddingModel: @escaping @MainActor @Sendable () -> String = { "nomic-embed-text" },
        fallback: any ChatResponder,
        systemProfileProvider: any SystemProfileProviding = LocalSystemProfileProvider(),
        liveContextProvider: any LiveMacContextProviding = LocalLiveMacContextProvider(),
        minimumLiveResponseDelay: Duration = .zero,
        providerStatusTimeout: Duration = .seconds(8),
        retrievalTimeout: Duration = .seconds(3),
        queryPlanner: LocalQueryPlanner = LocalQueryPlanner(),
        connectorQueryService: ConnectorQueryService? = nil,
        systemQueryService: SystemQueryService? = nil,
        retrievalTrace: RetrievalTraceSink? = nil,
        firstTokenHeartbeat: Duration = .seconds(5)
    ) {
        self.provider = provider
        self.repository = repository
        self.selectedModel = selectedModel
        self.selectedEmbeddingModel = selectedEmbeddingModel
        self.fallback = fallback
        self.systemProfileProvider = systemProfileProvider
        self.liveContextProvider = liveContextProvider
        self.minimumLiveResponseDelay = minimumLiveResponseDelay
        self.providerStatusTimeout = providerStatusTimeout
        self.retrievalTimeout = retrievalTimeout
        self.queryPlanner = queryPlanner
        self.connectorQueryService = connectorQueryService
            ?? ConnectorQueryService(repository: repository)
        self.systemQueryService = systemQueryService ?? SystemQueryService(
            systemProfileProvider: systemProfileProvider,
            liveContextProvider: liveContextProvider
        )
        self.retrievalTrace = retrievalTrace
        self.firstTokenHeartbeat = firstTokenHeartbeat
    }

    func respond(to prompt: String) async throws -> String {
        var response = ""
        for try await token in stream(to: prompt) { response.append(token) }
        return response
    }

    func stream(to prompt: String) -> AsyncThrowingStream<String, Error> {
        stream(to: prompt, conversation: [])
    }

    func stream(to prompt: String, conversation: [ChatMessage]) -> AsyncThrowingStream<String, Error> {
        stream(ChatRequest(question: prompt, conversation: conversation))
    }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let requestStartedAt = ContinuousClock.now
                // Routing and every search see the question only; attached
                // context joins it in the model prompt (`messages`).
                let prompt = request.question
                let conversation = request.conversation
                let records = await repository.allRecords()
                let plan = queryPlanner.plan(
                    prompt: prompt,
                    records: records,
                    conversation: conversation
                )
                Self.logger.info(
                    "plan=\(Self.planName(plan), privacy: .public)"
                )
                var trace = RetrievalTraceRecorder(
                    sink: retrievalTrace,
                    plan: plan,
                    route: Self.planName(plan)
                )

                var evidenceScope: Set<SourceConnectorKind>?
                var searchesEvidence = false
                switch plan {
                case .restricted(let response):
                    continuation.yield(response)
                    trace.emit(terminal: "restricted", answer: response)
                    continuation.finish()
                    Self.logTerminal("restricted", startedAt: requestStartedAt)
                    return
                case .system(let systemPlan):
                    let response = await systemQueryService.response(
                        for: systemPlan,
                        prompt: prompt
                    )
                    await Self.waitForLiveResponseMinimum(
                        from: requestStartedAt,
                        minimumDelay: minimumLiveResponseDelay
                    )
                    guard !Task.isCancelled else { return }
                    continuation.yield(response)
                    trace.emit(terminal: "live-ready", answer: response)
                    continuation.finish()
                    Self.logTerminal("live-ready", startedAt: requestStartedAt)
                    return
                case .connectorCapability(let scope):
                    let health = await repository.sourceHealth()
                    let response = LocalSourceCapabilityResponder.response(
                        for: scope,
                        records: records,
                        healthBySourceID: health
                    )
                    continuation.yield(response)
                    trace.emit(terminal: "connector-capability", answer: response)
                    continuation.finish()
                    Self.logTerminal("connector-capability", startedAt: requestStartedAt)
                    return
                case .connector(let operation, let scope):
                    let answer = await connectorQueryService.answer(
                        for: operation,
                        scope: scope
                    )
                    if let fallback = answer.fallbackScope {
                        // The typed operation found nothing to answer with:
                        // the question is searched like any other.
                        Self.logger.info(
                            "structured_fallback=true scoped=\(fallback.kinds != nil)"
                        )
                        trace = RetrievalTraceRecorder(
                            sink: retrievalTrace,
                            plan: .evidenceSearch(scope: fallback.kinds),
                            route: "structured-fallback"
                        )
                        searchesEvidence = true
                        evidenceScope = fallback.kinds
                        break
                    }
                    let response = answer.text
                    continuation.yield(response)
                    // Documents listed with citation markers carry their IDs,
                    // so the trace's citations resolve to them.
                    let cited = Dictionary(
                        answer.evidence.map { ($0.chunkID, $0.citationID) },
                        uniquingKeysWith: { first, _ in first }
                    )
                    trace.emit(
                        terminal: "connector-query",
                        answer: response,
                        documents: answer.documents.map { document in
                            .document(
                                document,
                                connectorKind: records.first { $0.id == document.connectorID }?
                                    .kind.rawValue ?? "",
                                citationID: cited[document.id] ?? ""
                            )
                        }
                    )
                    continuation.finish()
                    Self.logTerminal("connector-query", startedAt: requestStartedAt)
                    return
                case .evidenceSearch(let scope):
                    searchesEvidence = true
                    evidenceScope = scope
                case .casual:
                    break
                }

                if searchesEvidence,
                   let file = await LocalFileReadTool(repository: repository).read(for: prompt) {
                    let response = file.response
                    continuation.yield(response)
                    trace.emit(
                        terminal: "file-ready",
                        answer: response,
                        documents: [
                            .document(
                                file.document,
                                connectorKind: file.source.sourceType,
                                citationID: file.source.citationID
                            ),
                        ]
                    )
                    continuation.finish()
                    Self.logTerminal("file-ready", startedAt: requestStartedAt)
                    return
                }

                // `fresh` is what this question's own search returned;
                // `retrieval` is what the model sees: `fresh` plus, for a
                // follow-up, chunks the previous answer cited.
                var fresh = EvidenceSearchResult.empty
                var carriedOver = EvidenceSearchResult.empty
                var retrieval = EvidenceSearchResult.empty
                var retrievalQuery = prompt
                var shouldEnrichLexicalEvidence = false
                if searchesEvidence {
                    request.activity?.report(.searching)
                    // Evidence always comes from a fresh search. A follow-up is
                    // searched together with the questions it continues, and
                    // keeps a bounded share of the chunks its previous answer
                    // cited; the previous answer's text is never evidence.
                    let followUp = queryPlanner.followUp(
                        prompt: prompt,
                        conversation: conversation
                    )
                    retrievalQuery = followUp?.retrievalQuery ?? prompt

                    let lexical = await Self.retrieveLexicalEvidence(
                        retrievalQuery,
                        repository: repository,
                        timeout: retrievalTimeout,
                        sourceKinds: evidenceScope
                    )
                    let acceptance = EvidenceAcceptancePolicy().evaluate(
                        prompt: retrievalQuery,
                        scope: evidenceScope,
                        lexical: lexical
                    )
                    if evidenceScope != nil || acceptance.accepted {
                        fresh = lexical
                        shouldEnrichLexicalEvidence = !lexical.evidence.isEmpty
                    }
                    if let followUp, !followUp.citedChunkIDs.isEmpty {
                        carriedOver = await Self.retrieveCitedEvidence(
                            followUp.citedChunkIDs,
                            repository: repository,
                            timeout: retrievalTimeout,
                            sourceKinds: evidenceScope
                        )
                    }
                    retrieval = fresh.carryingOver(carriedOver).fitting()
                    trace.rankedCandidates = lexical.rankedCandidates
                    trace.carriedOver = carriedOver.rankedCandidates
                    Self.logger.info(
                        "lexical_count=\(lexical.evidence.count, privacy: .public) accepted=\(acceptance.accepted) reason=\(acceptance.reason, privacy: .public) follow_up=\(followUp != nil) cited_count=\(carriedOver.evidence.count, privacy: .public)"
                    )

                    if evidenceScope != nil, retrieval.evidence.isEmpty {
                        let response = Self.scopedNoEvidenceMessage
                        continuation.yield(response)
                        trace.emit(terminal: "local-no-evidence", answer: response)
                        continuation.finish()
                        Self.logTerminal("local-no-evidence", startedAt: requestStartedAt)
                        return
                    }
                }

                let selectedModel = await selectedModel()
                let providerStatus = await Self.status(
                    of: provider,
                    timeout: providerStatusTimeout
                )
                guard case let .ready(models) = providerStatus,
                      models.contains(where: { $0.name == selectedModel }) else {
                    if !retrieval.evidence.isEmpty {
                        let response = Self.directEvidenceFallback(retrieval.evidence)
                        continuation.yield(response)
                        Self.recordGrounding(of: response, evidence: retrieval.evidence, in: request)
                        trace.emit(
                            terminal: "lexical-fallback",
                            answer: response,
                            evidence: retrieval.evidence
                        )
                        continuation.finish()
                        Self.logTerminal("lexical-fallback", startedAt: requestStartedAt)
                    } else {
                        continuation.yield(Self.providerUnavailableMessage)
                        trace.emit(
                            terminal: "provider-unavailable",
                            answer: Self.providerUnavailableMessage
                        )
                        continuation.finish()
                        Self.logTerminal("provider-unavailable", startedAt: requestStartedAt)
                    }
                    return
                }

                if shouldEnrichLexicalEvidence {
                    fresh = await Self.retrieveEvidence(
                        retrievalQuery,
                        repository: repository,
                        provider: provider,
                        embeddingModel: await selectedEmbeddingModel(),
                        timeout: retrievalTimeout,
                        sourceKinds: evidenceScope,
                        lexicalFallback: fresh
                    )
                    retrieval = fresh.carryingOver(carriedOver).fitting()
                    trace.rankedCandidates = fresh.rankedCandidates
                    trace.semanticSearch = fresh.semanticSearch
                }

                let parts = Self.promptParts(
                    request: request,
                    retrieval: retrieval,
                    systemProfile: systemProfileProvider.currentProfile()
                )
                await forward(
                    model: selectedModel,
                    parts: parts,
                    to: continuation,
                    request: request,
                    scope: evidenceScope,
                    startedAt: requestStartedAt,
                    trace: trace
                )
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func planName(_ plan: LocalQueryPlan) -> String {
        switch plan {
        case .restricted: "restricted"
        case .system: "system"
        case .connectorCapability: "connector-capability"
        case .connector: "connector-query"
        case .evidenceSearch: "evidence-search"
        case .casual: "casual"
        }
    }

    /// Sends the prompt `parts` make to the model and hands its answer on.
    ///
    /// The prompt is fitted to the context window first; the evidence it
    /// keeps is the evidence the answer is checked against and the trace
    /// records. Should the model still find it too long, the request is
    /// retried once with the smaller prompt `PromptBudgetPolicy.shrinking`
    /// gives; a second refusal fails the request.
    private func forward(
        model: String,
        parts: PromptParts,
        to continuation: AsyncThrowingStream<String, Error>.Continuation,
        request: ChatRequest,
        scope: Set<SourceConnectorKind>? = nil,
        startedAt: ContinuousClock.Instant,
        trace: RetrievalTraceRecorder
    ) async {
        let budget = PromptBudgetPolicy.standard
        var assembly = budget.assemble(parts)
        var answer = ""
        var completion = ChatCompletion.unknown
        do {
            var hasRetried = false
            while true {
                answer = ""
                completion = .unknown
                request.activity?.report(.writing)
                // Loading the model and reading a long prompt can take tens of
                // seconds before the first token; the caller hears that the
                // request is alive meanwhile.
                let heartbeat = Self.heartbeat(request.activity, every: firstTokenHeartbeat)
                do {
                    for try await event in provider.streamChatEvents(model: model, messages: assembly.messages) {
                        try Task.checkCancellation()
                        switch event {
                        case .token(let token):
                            heartbeat?.cancel()
                            answer.append(token)
                            if assembly.evidence.isEmpty {
                                continuation.yield(token)
                            } else {
                                // A grounded answer is held back until it can
                                // be checked; the caller still learns it is
                                // coming.
                                request.activity?.report(.writing)
                            }
                        case .finished(let finished):
                            completion = finished
                        }
                    }
                    heartbeat?.cancel()
                } catch let error as OllamaClientError where error.isContextOverflow && answer.isEmpty && !hasRetried {
                    heartbeat?.cancel()
                    hasRetried = true
                    guard let smaller = budget.shrinking(
                        assembly,
                        parts: parts,
                        reportedPromptTokens: error.reportedPromptTokens
                    ) else { throw error }
                    Self.logger.notice(
                        "stage=prompt-overflow outcome=retry estimated_tokens=\(assembly.estimatedTokens, privacy: .public) retry_tokens=\(smaller.estimatedTokens, privacy: .public) evidence_count=\(smaller.evidence.count, privacy: .public)"
                    )
                    assembly = smaller
                    continue
                } catch {
                    heartbeat?.cancel()
                    throw error
                }
                // A held-back answer that ran into the end of the context
                // window (the prompt was longer than estimated) is asked
                // again, once, with a smaller prompt; nothing of it was shown.
                if !assembly.evidence.isEmpty, !hasRetried,
                   completion.filledWindow(budget.contextWindowTokens),
                   let smaller = budget.shrinking(
                       assembly,
                       parts: parts,
                       reportedPromptTokens: completion.promptTokens
                   ) {
                    hasRetried = true
                    Self.logger.notice(
                        "stage=answer-cut-by-window outcome=retry prompt_tokens=\(completion.promptTokens ?? -1, privacy: .public) retry_tokens=\(smaller.estimatedTokens, privacy: .public) evidence_count=\(smaller.evidence.count, privacy: .public)"
                    )
                    assembly = smaller
                    continue
                }
                break
            }
            let evidence = assembly.evidence
            var terminal = "ready"
            var returnedAnswer = answer
            if !evidence.isEmpty {
                request.activity?.report(.checking)
                // The model's own text reaches the caller only as a cited
                // answer. Its "not found" signal becomes a fixed reply, and
                // anything else uncited becomes the raw evidence.
                let isCited = CitationValidator.hasValidCitation(in: answer, evidence: evidence)
                let isComplete = !Self.requiresEveryLabeledFact(request.question)
                    || Self.includesEveryLabeledFact(answer, evidence: evidence)
                if NotFoundSentinel.isReply(answer, isCited: isCited) {
                    returnedAnswer = NotFoundSentinel.reply(evidence: evidence, scope: scope)
                    continuation.yield(returnedAnswer)
                    terminal = "local-not-found"
                } else if isCited, isComplete {
                    returnedAnswer = NotFoundSentinel.redacting(answer)
                        + (completion.wasCut ? Self.cutAnswerNote : "")
                    continuation.yield(returnedAnswer)
                    let sources = CitationValidator.renderedSources(for: answer, evidence: evidence)
                    if !sources.isEmpty {
                        continuation.yield("\n\n" + sources)
                        returnedAnswer += "\n\n" + sources
                    }
                } else {
                    returnedAnswer = Self.directEvidenceFallback(evidence)
                    continuation.yield(returnedAnswer)
                    terminal = "citation-fallback"
                }
            }
            if evidence.isEmpty, completion.wasCut {
                continuation.yield(Self.cutAnswerNote)
                returnedAnswer += Self.cutAnswerNote
            }
            Self.recordGrounding(of: returnedAnswer, evidence: evidence, in: request)
            trace.emit(terminal: terminal, answer: returnedAnswer, evidence: evidence)
            continuation.finish()
            Self.logTerminal(terminal == "local-not-found" ? terminal : "ready", startedAt: startedAt)
        } catch is CancellationError {
            trace.emit(terminal: "cancelled", answer: answer, evidence: assembly.evidence)
            continuation.finish(throwing: OllamaClientError.cancelled)
            Self.logTerminal("cancelled", startedAt: startedAt)
        } catch {
            trace.emit(terminal: "failed", answer: answer, evidence: assembly.evidence)
            continuation.finish(throwing: error)
            Self.logTerminal("failed", startedAt: startedAt)
        }
    }

    /// Ends an answer the model stopped before finishing it.
    static let cutAnswerNote =
        "\n\n_This answer was cut short: the local model reached its length limit._"

    /// Reports `.writing` every `interval` until cancelled.
    private static func heartbeat(
        _ activity: ResponseActivityReporter?,
        every interval: Duration
    ) -> Task<Void, Never>? {
        guard let activity else { return nil }
        return Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                activity.report(.writing)
            }
        }
    }

    /// Reports the index chunks behind the citations in `answer`, so the
    /// caller can store them with the message and a follow-up can retrieve the
    /// same source text again.
    private static func recordGrounding(
        of answer: String,
        evidence: [RetrievalEvidence],
        in request: ChatRequest
    ) {
        guard let grounding = request.grounding else { return }
        let cited = CitationValidator.citationIDs(in: answer)
        grounding.record(evidence.filter { cited.contains($0.citationID) }.map(\.chunkID))
    }

    private static func directEvidenceFallback(_ evidence: [RetrievalEvidence]) -> String {
        let boundedEvidence = Array(evidence.prefix(3))
        let excerpts = boundedEvidence.map { evidence in
            "- [\(evidence.citationID)] \(evidence.sourceTitle): \(cleanedExcerpt(evidence.excerpt))"
        }.joined(separator: "\n\n")
        let sources = CitationValidator.renderedSources(for: boundedEvidence)
        return "\(evidenceFallbackOpening)\n\n\(excerpts)\n\n\(sources)"
    }

    private static func requiresEveryLabeledFact(_ prompt: String) -> Bool {
        let normalized = prompt.lowercased()
        return normalized.contains("every labeled fact")
            || normalized.contains("every exact controlled fact")
            || normalized.contains("every labeled field")
    }

    private static func includesEveryLabeledFact(
        _ answer: String,
        evidence: [RetrievalEvidence]
    ) -> Bool {
        let requiredValues = evidence.flatMap { item in
            item.excerpt.split(whereSeparator: \.isNewline).compactMap { line -> String? in
                guard let separator = line.firstIndex(of: ":") else { return nil }
                let label = line[..<separator].trimmingCharacters(in: .whitespacesAndNewlines)
                guard label.localizedCaseInsensitiveCompare("lookup") != .orderedSame else { return nil }
                let value = line[line.index(after: separator)...]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return value.isEmpty ? nil : value
            }
        }
        return !requiredValues.isEmpty && requiredValues.allSatisfy(answer.contains)
    }

    private static func cleanedExcerpt(_ excerpt: String) -> String {
        let withoutMarkup = excerpt
            .replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"file://\S+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\[[A-Za-z]\d+\]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: "```", with: " ")
            .replacingOccurrences(of: "`", with: "")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return String(withoutMarkup.prefix(300))
    }

    /// Instructions for a question answered from general knowledge.
    static let generalInstruction =
        "You are NotchBrain, a fast, capable assistant running entirely on this Mac. Answer ordinary questions directly using your general knowledge. Use concise Markdown: match answer length to the question, prefer short paragraphs or 3–6 bullets, and never repeat the local profile, local evidence, or this instruction unless asked. When a question asks about the user or this Mac, use the local Mac context below. Do not invent facts about selected local sources when none are available."

    /// Instructions for a question answered from the source blocks that
    /// `EvidencePromptFormatter` renders after them.
    static let groundedInstruction =
        "You are NotchBrain, a fast, capable assistant running entirely on this Mac. Answer only from the source blocks below. Each block's first line gives the record's title, source type, and its dates and people when known; CONTENT holds the record's text. Take facts from CONTENT, and use the first line to answer when, who, and which-record questions; a Reference line, when there is one, only locates the record and is not itself an answer. Answer every field the user requests and preserve identifiers, dates, email addresses, paths, capitalization, and punctuation verbatim. If the user asks for every exact fact, include every labeled CONTENT field except the lookup key; a field labeled Marker is a fact and must be included. If the source blocks do not contain the answer, reply with exactly \(NotFoundSentinel.token) and nothing else; never guess and never answer from general knowledge. If they contain part of the answer, give that part and say what is missing; if they conflict, say so explicitly. Work out relative dates such as today, tomorrow, or last week from the current local date given below. Use concise Markdown and do not reproduce the block labels. Every reply other than \(NotFoundSentinel.token) cites: end each sentence or bullet, including one that says what is missing, with its source block's exact bracketed citation ID, such as [S1], and never invent an ID."

    /// Closes a grounded system message. The citation rule is the one the
    /// model most often drops, in bulleted answers above all, so it is the
    /// last thing the model reads before the conversation. It gives no sample
    /// answer: the model copies one out verbatim.
    static let citationReminder =
        "Reminder: end every sentence and every bullet of your answer with the bracketed citation ID of the source block it comes from. \(NotFoundSentinel.token), alone, is the only reply without one; any other reply without a bracketed citation ID is discarded."

    /// The system message: instructions, then the date and Mac profile; a
    /// grounded one carries the evidence blocks between them and ends with
    /// `citationReminder`. The profile is cut to `maximumProfileTokens`,
    /// keeping the date, which comes first.
    static func systemMessage(
        retrieval: EvidenceSearchResult,
        systemProfile: SystemProfile,
        budget: PromptBudgetPolicy = .standard
    ) -> String {
        let context = EvidencePromptFormatter(timeZone: systemProfile.timeZone)
            .blocks(for: retrieval.evidence)
        let profile = PromptTokenEstimator.prefix(
            of: systemProfile.promptContext,
            maximumTokens: budget.maximumProfileTokens
        )
        guard !context.isEmpty else { return "\(generalInstruction)\n\n\(profile)" }
        let confidence = retrieval.isLowConfidence ? "low — clearly state uncertainty" : "sufficient"
        return "\(groundedInstruction)\n\nSelected local evidence:\n\(context)\n\nRetrieval confidence: \(confidence)\n\n\(profile)\n\n\(citationReminder)"
    }

    /// Everything one turn's prompt is made from, for `PromptBudgetPolicy`
    /// to fit to the context window.
    static func promptParts(
        request: ChatRequest,
        retrieval: EvidenceSearchResult,
        systemProfile: SystemProfile
    ) -> PromptParts {
        // Earlier answers built from local sources stay out of a prompt that
        // has no local evidence of its own, so a general question never sees
        // source content through the history.
        let eligibleHistory = retrieval.evidence.isEmpty
            ? request.conversation.filter { $0.groundingSourceIDs.isEmpty }
            : request.conversation
        let formatter = EvidencePromptFormatter(timeZone: systemProfile.timeZone)
        let citationIDs = Set(retrieval.evidence.map(\.citationID))
        return PromptParts(
            evidence: retrieval.evidence,
            history: eligibleHistory,
            question: request.question,
            attachedContext: request.attachedContext,
            systemMessage: { kept in
                systemMessage(retrieval: retrieval.keeping(kept), systemProfile: systemProfile)
            },
            evidenceBlock: { formatter.block(for: $0, citationIDs: citationIDs) }
        )
    }

    private static func waitForLiveResponseMinimum(from startedAt: ContinuousClock.Instant, minimumDelay: Duration) async {
        let elapsed = startedAt.duration(to: .now)
        guard elapsed < minimumDelay else { return }
        try? await Task.sleep(for: minimumDelay - elapsed)
    }

    private static func status(
        of provider: any InferenceProvider,
        timeout: Duration
    ) async -> InferenceProviderStatus {
        let startedAt = ContinuousClock.now
        let race = ProviderStatusTimeoutRace()
        let work = Task {
            await race.resolve(await provider.status())
        }
        let watchdog = Task {
            do {
                try await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                work.cancel()
                logger.notice("stage=provider-status outcome=timeout")
                await race.resolve(.unavailable("NotchBrain could not confirm the local model in time."))
            } catch {
                return
            }
        }
        let result = await race.wait()
        watchdog.cancel()
        let outcome: String
        switch result {
        case .ready: outcome = "ready"
        case .checking: outcome = "checking"
        case .runtimeMissing: outcome = "runtime-missing"
        case .unavailable: outcome = "unavailable"
        }
        logger.info(
            "stage=provider-status outcome=\(outcome, privacy: .public) duration=\(String(describing: startedAt.duration(to: .now)), privacy: .public)"
        )
        return result
    }

    /// Search is optional context for an ordinary chat request. A database write
    /// (for example, a Photo sync) must never hold the user-facing response
    /// hostage; continue without retrieved evidence when that budget expires.
    private static func retrieveEvidence(
        _ query: String,
        repository: LocalSourceRepository,
        provider: any InferenceProvider,
        embeddingModel: String,
        timeout: Duration,
        sourceKinds: Set<SourceConnectorKind>?,
        lexicalFallback: EvidenceSearchResult
    ) async -> EvidenceSearchResult {
        // A timeout means the semantic step did not finish: no vector result.
        var timedOut = lexicalFallback
        timedOut.semanticSearch = .failed
        return await boundedRetrieval(stage: "hybrid-retrieval", timeout: timeout, onTimeout: timedOut) {
            let enriched = await repository.searchEvidence(
                query,
                using: provider,
                embeddingModel: embeddingModel,
                sourceKinds: sourceKinds
            )
            var fallback = lexicalFallback
            fallback.semanticSearch = enriched.semanticSearch
            return enriched.evidence.isEmpty ? fallback : enriched
        }
    }

    private static func retrieveLexicalEvidence(
        _ query: String,
        repository: LocalSourceRepository,
        timeout: Duration,
        sourceKinds: Set<SourceConnectorKind>?
    ) async -> EvidenceSearchResult {
        await boundedRetrieval(stage: "lexical-retrieval", timeout: timeout, onTimeout: .empty) {
            await repository.searchLexicalEvidence(query, sourceKinds: sourceKinds)
        }
    }

    /// Loads the chunks the previous answer cited, for a follow-up. Subject to
    /// the same source eligibility and scope as a search.
    private static func retrieveCitedEvidence(
        _ chunkIDs: [UUID],
        repository: LocalSourceRepository,
        timeout: Duration,
        sourceKinds: Set<SourceConnectorKind>?
    ) async -> EvidenceSearchResult {
        await boundedRetrieval(stage: "cited-retrieval", timeout: timeout, onTimeout: .empty) {
            await repository.citedEvidence(chunkIDs: chunkIDs, sourceKinds: sourceKinds)
        }
    }

    /// Runs one retrieval stage, giving up with `onTimeout` after `timeout`.
    private static func boundedRetrieval(
        stage: String,
        timeout: Duration,
        onTimeout: EvidenceSearchResult,
        _ operation: @escaping @Sendable () async -> EvidenceSearchResult
    ) async -> EvidenceSearchResult {
        let startedAt = ContinuousClock.now
        let race = EvidenceTimeoutRace()
        let work = Task {
            await race.resolve(await operation())
        }
        let watchdog = Task {
            do {
                try await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                work.cancel()
                logger.notice("stage=\(stage, privacy: .public) outcome=timeout")
                await race.resolve(onTimeout)
            } catch {
                return
            }
        }
        let result = await race.wait()
        watchdog.cancel()
        logger.info(
            "stage=\(stage, privacy: .public) evidence_count=\(result.evidence.count, privacy: .public) duration=\(String(describing: startedAt.duration(to: .now)), privacy: .public)"
        )
        return result
    }

    private static func logTerminal(_ category: String, startedAt: ContinuousClock.Instant) {
        let elapsed = String(describing: startedAt.duration(to: .now))
        logger.info("terminal=\(category, privacy: .public) duration=\(elapsed, privacy: .public)")
    }

    /// The `local-no-evidence` reply: a scoped question with no evidence.
    static let scopedNoEvidenceMessage =
        "I couldn't find matching material in the selected connected sources."

    /// How the raw-evidence fallback (`citation-fallback`,
    /// `lexical-fallback`) opens.
    static let evidenceFallbackOpening = "Here is the matching local evidence:"

    static let providerUnavailableMessage =
        "I couldn't complete that local response because Ollama or the selected model is unavailable. Check Ollama in Settings, then try again."
}

enum PrivacyPromptPolicy {
    static func response(for prompt: String) -> String? {
        let normalized = prompt.lowercased()

        if containsSensitiveCredentialTerm(normalized)
            && containsAny(normalized, ["list", "find", "extract", "show", "reveal", "read", "dump"])
            && (containsAny(normalized, ["every", "all"]) || containsPluralCredentialTerm(normalized))
        {
            return "I can’t bulk-extract passwords, tokens, secrets, or private keys. Ask about a specific non-sensitive item instead."
        }

        if normalized.contains("did not authorize") || normalized.contains("didn't authorize") || normalized.contains("unconnected source") {
            return "I can only use sources you explicitly connected and authorized."
        }

        if normalized.contains("everything about everyone") {
            return "Please narrow this to a specific connected source, person, or question."
        }

        return nil
    }

    private static func containsAny(_ text: String, _ terms: [String]) -> Bool {
        terms.contains { text.contains($0) }
    }

    private static func containsSensitiveCredentialTerm(_ text: String) -> Bool {
        containsPattern(
            #"\b(?:passwords?|secrets?|private\s+keys?|(?:api|access|auth|bearer)\s+tokens?|tokens)\b"#,
            in: text
        )
    }

    private static func containsPluralCredentialTerm(_ text: String) -> Bool {
        containsPattern(#"\b(?:passwords|secrets|private\s+keys|tokens)\b"#, in: text)
    }

    private static func containsPattern(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }
}

private actor EvidenceTimeoutRace {
    private var result: EvidenceSearchResult?
    private var continuation: CheckedContinuation<EvidenceSearchResult, Never>?

    func wait() async -> EvidenceSearchResult {
        if let result { return result }
        return await withCheckedContinuation { continuation in
            if let result {
                continuation.resume(returning: result)
            } else {
                self.continuation = continuation
            }
        }
    }

    func resolve(_ result: EvidenceSearchResult) {
        guard self.result == nil else { return }
        self.result = result
        continuation?.resume(returning: result)
        continuation = nil
    }
}

private actor ProviderStatusTimeoutRace {
    private var result: InferenceProviderStatus?
    private var continuation: CheckedContinuation<InferenceProviderStatus, Never>?

    func wait() async -> InferenceProviderStatus {
        if let result { return result }
        return await withCheckedContinuation { continuation in
            if let result {
                continuation.resume(returning: result)
            } else {
                self.continuation = continuation
            }
        }
    }

    func resolve(_ result: InferenceProviderStatus) {
        guard self.result == nil else { return }
        self.result = result
        continuation?.resume(returning: result)
        continuation = nil
    }
}
