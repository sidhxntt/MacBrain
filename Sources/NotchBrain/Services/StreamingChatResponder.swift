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
    /// Labels a question personal or general in front of the rule gate.
    /// `nil` leaves the rule gate alone in charge.
    let intentClassifier: (any QuestionIntentClassifying)?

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
        firstTokenHeartbeat: Duration = .seconds(5),
        intentClassifier: (any QuestionIntentClassifying)? = nil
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
        self.intentClassifier = intentClassifier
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

                // `fresh` is what this question's own search returned and the
                // gate accepted; `retrieval` is what the model sees: `fresh`
                // plus, for a follow-up, chunks the previous answer cited.
                var fresh = EvidenceSearchResult.empty
                var carriedOver = EvidenceSearchResult.empty
                var retrieval = EvidenceSearchResult.empty
                var stage = RetrievalStage(question: prompt)
                if searchesEvidence {
                    request.activity?.report(.searching)
                    stage = await gatherLexicalEvidence(
                        prompt: prompt,
                        conversation: conversation,
                        scope: evidenceScope,
                        allowsIntent: trace.route != "structured-fallback"
                    )
                    // A follow-up that turned out to change the topic loses
                    // the source it inherited along with the rest.
                    evidenceScope = stage.scope
                    fresh = stage.lexicalAcceptance.accepted ? stage.lexical : .empty
                    carriedOver = stage.carriedOver
                    retrieval = fresh.carryingOver(carriedOver).fitting()
                    trace.rankedCandidates = stage.lexical.rankedCandidates
                    trace.carriedOver = carriedOver.rankedCandidates
                    trace.gate = stage.gateTrace
                    Self.logger.info(
                        "lexical_count=\(stage.lexical.evidence.count, privacy: .public) accepted=\(stage.lexicalAcceptance.accepted) reason=\(stage.lexicalAcceptance.reason, privacy: .public) follow_up=\(stage.followUp != nil) topic_tie_failed=\(stage.topicTieFailed) semantic_allowed=\(stage.allowsSemantic) cited_count=\(carriedOver.evidence.count, privacy: .public)"
                    )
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
                    } else if evidenceScope != nil {
                        // Meaning-based search needs the model runtime; keyword
                        // search found nothing in the named sources.
                        let response = Self.noEvidenceMessage(scope: evidenceScope, semanticIncomplete: false)
                        continuation.yield(response)
                        trace.emit(terminal: "local-no-evidence", answer: response)
                        continuation.finish()
                        Self.logTerminal("local-no-evidence", startedAt: requestStartedAt)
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

                // The intent check (`QuestionIntentClassifying`) runs beside
                // meaning-based search, after keyword search, whose titles
                // are its only view of the user's items. Named sources, a
                // follow-up to a cited answer and a typed route's fallback
                // keep the rule gate.
                let classifier = searchesEvidence && stage.consultsIntent ? intentClassifier : nil
                if searchesEvidence, stage.runsHybrid || classifier != nil {
                    let searchesMeaning = stage.runsHybrid || (classifier != nil && !stage.skipsEnrichment)
                    let hybridSearch: Task<EvidenceSearchResult, Never>?
                    if searchesMeaning {
                        let embeddingModel = await selectedEmbeddingModel()
                        let (query, focus, keywordMatches) = (stage.retrievalQuery, stage.focusQuery, stage.lexical.keywordMatches)
                        let reportsCoverage = !stage.lexicalAcceptance.accepted
                        let (repository, provider, timeout, scope, lexicalFallback) =
                            (repository, provider, retrievalTimeout, evidenceScope, fresh)
                        hybridSearch = Task {
                            await Self.retrieveEvidence(
                                query,
                                focusQuery: focus,
                                reportsCoverage: reportsCoverage,
                                keywordMatches: keywordMatches,
                                repository: repository,
                                provider: provider,
                                embeddingModel: embeddingModel,
                                timeout: timeout,
                                sourceKinds: scope,
                                lexicalFallback: lexicalFallback
                            )
                        }
                    } else {
                        hybridSearch = nil
                    }
                    var intent: QuestionIntent?
                    var intentLatencyMs: Int?
                    if let classifier {
                        let startedAt = ContinuousClock.now
                        let input = Self.intentInput(stage: stage, conversation: conversation)
                        // Cancelling the answer while the check runs stops
                        // the search that runs beside it too.
                        intent = await withTaskCancellationHandler {
                            await classifier.classify(input, model: selectedModel)
                        } onCancel: {
                            hybridSearch?.cancel()
                        }
                        intentLatencyMs = Self.milliseconds(startedAt.duration(to: .now))
                        if intent == nil {
                            // Decided by the rule gate only because the check
                            // gave no label (a cold or busy model): the next
                            // ask may get one, so this answer is not replayed.
                            request.grounding?.markProvisional()
                        }
                    }
                    let decision: HybridDecision
                    switch intent {
                    case .general:
                        // Only what the rule gate accepted by a tie to the
                        // user's own record, never by a shared topic or by
                        // meaning.
                        let hybrid = stage.runsHybrid ? await Self.awaiting(hybridSearch) : nil
                        if hybrid == nil { hybridSearch?.cancel() }
                        decision = Self.generalDecision(stage: stage, hybrid: hybrid, unchanged: fresh)
                    case .personal:
                        let hybrid = await Self.awaiting(hybridSearch)
                        decision = Self.personalDecision(stage: stage, hybrid: hybrid)
                    case nil:
                        if stage.runsHybrid, let hybrid = await Self.awaiting(hybridSearch) {
                            decision = Self.ruleDecision(stage: stage, hybrid: hybrid)
                        } else {
                            hybridSearch?.cancel()
                            decision = HybridDecision(fresh: fresh, gate: stage.gateTrace, ending: .unchanged)
                        }
                    }
                    var gate = decision.gate
                    if classifier != nil {
                        gate.intent = intent.map { $0 == .personal ? .personal : .general } ?? .unavailable
                        gate.intentLatencyMs = intentLatencyMs
                        gate.intentDecision = intent == nil ? .fallback : .classifier
                    }
                    Self.logger.info(
                        "intent=\(gate.intent?.rawValue ?? "not-asked", privacy: .public) decision=\(gate.intentDecision.rawValue, privacy: .public) intent_ms=\(intentLatencyMs ?? -1, privacy: .public)"
                    )
                    fresh = decision.fresh
                    retrieval = decision.ending == .general && fresh.evidence.isEmpty
                        ? .empty : fresh.carryingOver(carriedOver).fitting()
                    if let hybrid = decision.hybrid {
                        trace.rankedCandidates = hybrid.rankedCandidates
                        trace.semanticSearch = hybrid.semanticSearch
                    }
                    trace.gate = gate

                    let coverageIncomplete = decision.hybrid?.semanticCoverageIncomplete ?? false
                    switch decision.ending {
                    case .rules:
                        let searchIncomplete = stage.aboutUser && !decision.semanticAccepted && coverageIncomplete
                        if retrieval.evidence.isEmpty,
                           evidenceScope != nil || (searchIncomplete && stage.isLookup) || stage.asksForUserRecord {
                            // Nothing in the named sources; a lookup about the
                            // user that meaning-based search could not yet check
                            // everywhere; or a lookup about the user that nothing
                            // matched: never answered from general knowledge.
                            let response = evidenceScope != nil
                                ? Self.noEvidenceMessage(scope: evidenceScope, semanticIncomplete: coverageIncomplete)
                                : Self.noEvidenceMessage(scope: nil, semanticIncomplete: searchIncomplete)
                            continuation.yield(response)
                            trace.emit(terminal: "local-no-evidence", answer: response)
                            continuation.finish()
                            Self.logTerminal("local-no-evidence", startedAt: requestStartedAt)
                            return
                        }
                        if retrieval.evidence.isEmpty, searchIncomplete {
                            // "Write a birthday message for my mom": answered by
                            // the model, which is told local search is incomplete.
                            retrieval.notesIncompleteLocalSearch = true
                        }
                    case .personal:
                        let searchIncomplete = !decision.semanticAccepted && coverageIncomplete
                        if retrieval.evidence.isEmpty, stage.asksSomethingOfRecords {
                            // The question is about the user's own records and
                            // none passed: never a general answer.
                            let response = Self.noEvidenceMessage(scope: nil, semanticIncomplete: searchIncomplete)
                            continuation.yield(response)
                            trace.emit(terminal: "local-no-evidence", answer: response)
                            continuation.finish()
                            Self.logTerminal("local-no-evidence", startedAt: requestStartedAt)
                            return
                        }
                        if retrieval.evidence.isEmpty, searchIncomplete {
                            retrieval.notesIncompleteLocalSearch = true
                        }
                    case .general, .unchanged:
                        break
                    }
                    // Meaning-based search could not see every item, and the
                    // answer rests on what local search found or missed (a
                    // personal or scoped question, or local evidence): once
                    // indexing finishes the same question may be answered
                    // differently, and the cache key holds no coverage, so
                    // this answer is not replayed (`ResponseCachePolicy`).
                    let restsOnLocalSearch: Bool = switch decision.ending {
                    case .personal: true
                    case .rules: stage.isPersonalOrScoped || stage.aboutUser || !retrieval.evidence.isEmpty
                    case .general: !retrieval.evidence.isEmpty
                    case .unchanged: false
                    }
                    if retrieval.notesIncompleteLocalSearch || (coverageIncomplete && restsOnLocalSearch) {
                        request.grounding?.markProvisional()
                    }
                }

                let systemProfile = systemProfileProvider.currentProfile()
                let parts = Self.promptParts(
                    request: request,
                    retrieval: retrieval,
                    systemProfile: systemProfile,
                    searchQuery: stage.retrievalQuery,
                    dateRange: stage.dateRange
                )
                await forward(
                    model: selectedModel,
                    parts: parts,
                    to: continuation,
                    request: request,
                    scope: evidenceScope,
                    timeZone: systemProfile.timeZone,
                    startedAt: requestStartedAt,
                    trace: trace
                )
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The keyword half of the retrieval stage, before the model runtime is
    /// checked: follow-up resolution, keyword search, the keyword gate and
    /// the chunks a follow-up carries over. Meaning-based search runs after
    /// the check (it needs the runtime), over `retrievalQuery`, when
    /// `runsHybrid`.
    private func gatherLexicalEvidence(
        prompt: String,
        conversation: [ChatMessage],
        scope: Set<SourceConnectorKind>?,
        allowsIntent: Bool
    ) async -> RetrievalStage {
        let policy = EvidenceAcceptancePolicy()
        var stage = RetrievalStage(question: prompt)
        stage.scope = scope
        // Evidence always comes from a fresh search. A follow-up is searched
        // together with the questions it continues, and keeps a bounded share
        // of the chunks its previous answer cited; the previous answer's text
        // is never evidence.
        stage.followUp = queryPlanner.followUp(prompt: prompt, conversation: conversation)
        // The previous answer cited nothing and its question's wording says
        // nothing about the user: the gate judges that question on what
        // keyword search finds for it, as it did when it was asked ("Which
        // gateway is on the todo?" then "And the deadline?").
        let resolver = FollowUpResolver()
        if stage.followUp == nil,
           let previous = FollowUpResolver.uncitedPreviousQuestion(in: conversation),
           !FollowUpResolver.asksAboutUser(previous),
           resolver.continuesConversation(prompt, after: previous) {
            let previousLexical = await Self.retrieveLexicalEvidence(
                previous,
                repository: repository,
                timeout: retrievalTimeout,
                sourceKinds: scope
            )
            if policy.asksAboutUser(prompt: previous, scope: scope, lexical: previousLexical) {
                stage.followUp = resolver.resolve(question: prompt, conversation: conversation, previousAsksAboutUser: true)
                stage.continuesLookup = stage.followUp != nil
            }
        }
        if let followUp = stage.followUp {
            stage.retrievalQuery = followUp.retrievalQuery
            stage.acceptancePrompt = followUp.retrievalQuery
            // "What about the bathroom?": the one new word is searched on its
            // own too, so the earlier question's words cannot drown it.
            if followUp.shiftsTopic {
                stage.focusQuery = followUp.newContentTerms.joined(separator: " ")
            }
        }
        stage.lexical = await Self.retrieveLexicalEvidence(
            stage.retrievalQuery,
            focusQuery: stage.focusQuery,
            repository: repository,
            timeout: retrievalTimeout,
            sourceKinds: scope
        )
        if let followUp = stage.followUp, !followUp.citedChunkIDs.isEmpty {
            stage.carriedOver = await Self.retrieveCitedEvidence(
                followUp.citedChunkIDs,
                repository: repository,
                timeout: retrievalTimeout,
                sourceKinds: scope
            )
        }

        // "What about Kubernetes?" after a question about the Aurora launch:
        // unless some chunk ties the new word to the conversation, the
        // question changed the topic. It is then searched on its own, carries
        // nothing over, and its own words must pass the gate.
        if let followUp = stage.followUp, followUp.shiftsTopic,
           !policy.tiesNewTopic(
               newTerms: followUp.newContentTerms,
               earlierQuestions: followUp.earlierQuestions,
               evidence: stage.lexical.evidence,
               cited: stage.carriedOver.evidence
           ) {
            stage.topicTieFailed = true
            stage.followUp = nil
            stage.carriedOver = .empty
            // Its scope came from the earlier question (`LocalQueryPlanner`);
            // a question that changes the topic names no source of its own
            // (`FollowUpContext.shiftsTopic`).
            stage.scope = nil
            stage.focusQuery = nil
            stage.retrievalQuery = prompt
            stage.acceptancePrompt = prompt
            stage.overlapPrompt = followUp.newContentTerms.joined(separator: " ")
            stage.changedTopic = true
            stage.lexical = await Self.retrieveLexicalEvidence(
                prompt,
                repository: repository,
                timeout: retrievalTimeout,
                sourceKinds: stage.scope
            )
        }

        stage.lexicalAcceptance = policy.evaluate(
            prompt: stage.acceptancePrompt,
            scope: stage.scope,
            lexical: stage.lexical,
            overlapPrompt: stage.overlapPrompt,
            changedTopic: stage.changedTopic
        )
        stage.resolvedFollowUp = stage.followUp != nil
        let form = policy.questionForm(stage.acceptancePrompt, evidence: stage.lexical.evidence)
        stage.actorNames = form.actorNames
        stage.personNames = Array(Set(
            LocalAnchor(form: form, evidence: stage.lexical.evidence).personNames
                + (form.isPersonal ? form.actorNames : [])
        )).sorted()
        if stage.lexicalAcceptance.basis == .namedPerson {
            stage.lexical = policy.keepingChunksNaming(stage.lexicalAcceptance.names, in: stage.lexical)
        }
        // "What did we discuss last Tuesday?", "Anything about the venue
        // next week?": a question bounded by a date of the user's time reads
        // the records dated inside it. Keyword evidence the gate accepted is
        // never dropped for a date: its candidates dated in the range come
        // first. Otherwise the keyword candidates in the range are read, and
        // when none is, the records of that range that hold the question's
        // topic (all of them when the date is the whole question).
        if !stage.changedTopic, let range = policy.userTimeRange(of: stage.question, evidence: stage.lexical.evidence) {
            stage.dateRange = range
            if stage.lexicalAcceptance.accepted {
                if policy.holdsRecordDated(in: range, stage.lexical, prompt: stage.question) {
                    stage.lexical = policy.puttingDatedFirst(stage.lexical, in: range, prompt: stage.question)
                } else {
                    // No accepted candidate is of the question's dates: the
                    // records of those dates that hold its topic go first,
                    // up to half the evidence budget and, unless the date is
                    // the whole question, a few of each kind, read from the
                    // newest of every kind; every accepted chunk follows them.
                    let candidates = await Self.retrieveDatedEvidence(
                        range.interval,
                        repository: repository,
                        timeout: retrievalTimeout,
                        sourceKinds: stage.scope,
                        includesEditDated: EvidenceAcceptancePolicy.namesEditDatedRecords(QuestionForm(stage.question)),
                        acrossKinds: !policy.isWholeDateQuestion(stage.question)
                    )
                    stage.lexical = policy.insertingDated(
                        policy.datedForInsertion(candidates, in: range, prompt: stage.question),
                        before: stage.lexical,
                        limit: PromptBudgetPolicy.standard.maximumEvidenceItems / 2
                    )
                }
            } else {
                var dated = policy.keepingDated(stage.lexical, in: range, prompt: stage.question)
                if dated.evidence.isEmpty {
                    let candidates = await Self.retrieveDatedEvidence(
                        range.interval,
                        repository: repository,
                        timeout: retrievalTimeout,
                        sourceKinds: stage.scope,
                        includesEditDated: EvidenceAcceptancePolicy.namesEditDatedRecords(QuestionForm(stage.question))
                    )
                    dated = policy.keepingDated(candidates, in: range, prompt: stage.question)
                    // Found by date alone: meaning-based search cannot add to it.
                    stage.skipsEnrichment = !dated.evidence.isEmpty
                }
                if !dated.evidence.isEmpty {
                    stage.lexical = dated
                    stage.lexicalAcceptance = EvidenceAcceptance(
                        accepted: true,
                        reason: "records dated in the question's date range",
                        basis: .dateRange
                    )
                }
            }
        }
        stage.isPersonalOrScoped = stage.scope != nil || form.isLocalWording
        stage.isLocalWording = form.isLocalWording
        stage.isLookup = form.isLookup || (form.isQuestionShaped && !stage.lexical.evidence.isEmpty)
        stage.isPublicForm = form.isPublic
        stage.allowsSemantic = policy.allowsSemanticAcceptance(
            prompt: stage.acceptancePrompt,
            scope: stage.scope,
            lexical: stage.lexical,
            changedTopic: stage.changedTopic
        )
        // A follow-up to a lookup the gate read by its evidence keeps that
        // reading: its merged words dilute the keyword coverage the lookup
        // had, so the strict tier checks it as it would have checked the
        // lookup.
        let continuesCheckedLookup = stage.continuesLookup && stage.followUp != nil && !stage.changedTopic
            && stage.scope == nil && !QuestionForm(prompt).isPublic && !QuestionForm(prompt).asksForAdvice
        if stage.allowsSemantic || stage.lexicalAcceptance.accepted {
            stage.strictTier = .denied("not-needed")
        } else {
            let tier = policy.strictTier(
                prompt: stage.acceptancePrompt,
                scope: stage.scope,
                lexical: stage.lexical,
                changedTopic: stage.changedTopic
            )
            stage.strictTier = !tier.allowed && continuesCheckedLookup
                ? EvidenceAcceptancePolicy.StrictTier(kind: .recordTie, clause: "follow-up")
                : tier
        }
        stage.allowsStrictSemantic = stage.strictTier.allowed
        // "When is the dentist appointment?", "What did Riya say about the
        // venue?": a lookup about the user, not "What should I cook for my
        // kids?" or "Write a birthday message for my mom". A question the
        // strict tier may check only because a keyword candidate covers it
        // ("Is the hashing ring balanced by default?") is not known to be
        // about the user: when nothing is accepted it gets a general answer.
        stage.aboutUser = stage.allowsSemantic || (stage.allowsStrictSemantic && form.refersToUserLife)
        stage.asksForUserRecord = stage.scope == nil && !form.isPublic && stage.aboutUser
            && (form.isLookup || (form.isQuestionShaped && !form.asksForAdvice))
        stage.asksSomethingOfRecords = form.isLookup || (form.isQuestionShaped && !form.asksForAdvice)
        stage.consultsIntent = allowsIntent && stage.scope == nil
            && stage.followUp?.citedChunkIDs.isEmpty != false
        // "What is COVID-19?": a general question accepted only by its
        // identifier reads only the chunks that hold it, with no enrichment.
        if stage.lexicalAcceptance.basis == .identifier,
           policy.isGeneralQuestionNamingNothingLocal(prompt: stage.acceptancePrompt, lexical: stage.lexical) {
            stage.lexical = policy.chunksHoldingIdentifier(prompt: stage.acceptancePrompt, in: stage.lexical)
            stage.skipsEnrichment = true
        }
        return stage
    }

    /// The hybrid search's result, or `nil` when none ran. Cancelling the
    /// answer stops waiting for it.
    private static func awaiting(_ search: Task<EvidenceSearchResult, Never>?) async -> EvidenceSearchResult? {
        guard let search else { return nil }
        return await withTaskCancellationHandler {
            await search.value
        } onCancel: {
            search.cancel()
        }
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1_000) + Int(duration.components.attoseconds / 1_000_000_000_000_000)
    }

    /// What the intent check sees: the question, and the previous user
    /// question when this one continues it. Nothing of the user's items:
    /// the titles keyword search matched made the check call public
    /// questions personal more often (controller experiment: 5 of 130
    /// public and 8 of 20 generic-"I" questions with titles, 2 and 5
    /// without).
    private static func intentInput(stage: RetrievalStage, conversation: [ChatMessage]) -> QuestionIntentInput {
        let previous = conversation.last(where: { $0.role == .user })?.text
        let continues = previous != nil && (stage.followUp != nil || stage.changedTopic || stage.continuesLookup
            || FollowUpResolver().continuesConversation(stage.question, after: previous))
        return QuestionIntentInput(question: stage.question, previousQuestion: continues ? previous : nil)
    }

    /// The rule gate over a hybrid search's result: keyword evidence it
    /// accepted is enriched, otherwise meaning alone may accept, in either
    /// tier.
    private static func ruleDecision(stage: RetrievalStage, hybrid: EvidenceSearchResult) -> HybridDecision {
        let policy = EvidenceAcceptancePolicy()
        var gate = stage.gateTrace
        gate.topCosine = hybrid.topCosine
        gate.semanticCoverageIncomplete = hybrid.semanticCoverageIncomplete
        var fresh: EvidenceSearchResult
        var semanticAccepted = false
        if stage.lexicalAcceptance.accepted {
            // A question about the user may take in what meaning
            // found; any other only what is close in meaning.
            fresh = stage.isPersonalOrScoped ? hybrid : policy.keepingKeywordOrCloseChunks(hybrid)
            fresh = acceptedEnrichment(fresh, stage: stage, acceptance: stage.lexicalAcceptance, accepted: stage.lexical)
        } else {
            // Keyword evidence was too weak; meaning alone may
            // still activate it for a personal or scoped question,
            // or, at a stricter cosine and with a question word in
            // the chunk, for a definite reference to the user's life.
            var semantic: EvidenceAcceptance
            if stage.allowsStrictSemantic {
                let strict = policy.evaluateStrictSemantic(
                    prompt: stage.acceptancePrompt,
                    result: hybrid,
                    kind: stage.strictTier.kind
                )
                semantic = strict.acceptance
                fresh = strict.result
            } else {
                semantic = policy.evaluateSemantic(allowed: stage.allowsSemantic, result: hybrid)
                fresh = semantic.accepted ? policy.semanticallySupported(hybrid) : .empty
            }
            (fresh, semantic) = keepingPeopleAsked(fresh, semantic: semantic, stage: stage)
            semanticAccepted = semantic.accepted
            gate.semanticReason = semantic.reason
            gate.semanticAccepted = semantic.accepted
            logger.info(
                "semantic_accepted=\(semantic.accepted) reason=\(semantic.reason, privacy: .public) top_cosine=\(hybrid.topCosine ?? -1, privacy: .public) coverage_incomplete=\(hybrid.semanticCoverageIncomplete)"
            )
        }
        return HybridDecision(fresh: fresh, gate: gate, hybrid: hybrid, semanticAccepted: semanticAccepted, ending: .rules)
    }

    /// The intent check said the question is about the user's own records
    /// (redesign fix round 2, as at 69910ea): it is judged as a personal
    /// question is. Keyword evidence passes the keyword checks a personal
    /// question gets (`EvidenceAcceptancePolicy.evaluateAsPersonal`) and is
    /// enriched with what meaning found; otherwise meaning alone may accept
    /// at `semanticAcceptanceThreshold`, with the person filter; otherwise
    /// a candidate tied to the question as the user's record
    /// (`EvidenceAcceptancePolicy.evaluateRecordTied`). When nothing passes,
    /// the caller gives the not-found reply.
    private static func personalDecision(stage: RetrievalStage, hybrid: EvidenceSearchResult?) -> HybridDecision {
        let policy = EvidenceAcceptancePolicy()
        var gate = stage.gateTrace
        gate.topCosine = hybrid?.topCosine
        gate.semanticCoverageIncomplete = hybrid?.semanticCoverageIncomplete ?? false
        let acceptance = stage.lexicalAcceptance.accepted ? stage.lexicalAcceptance : policy.evaluateAsPersonal(
            prompt: stage.acceptancePrompt,
            lexical: stage.lexical,
            overlapPrompt: stage.overlapPrompt,
            changedTopic: stage.changedTopic
        )
        if acceptance.accepted {
            var accepted = stage.lexical
            if acceptance.basis == .namedPerson {
                accepted = policy.keepingChunksNaming(acceptance.names, in: accepted)
            }
            let enriched = hybrid.flatMap { $0.evidence.isEmpty ? nil : $0 } ?? accepted
            let fresh = acceptedEnrichment(enriched, stage: stage, acceptance: acceptance, accepted: accepted, keepsMeaningFound: true)
            gate.semanticReason = "personal intent: " + acceptance.reason
            return HybridDecision(fresh: fresh, gate: gate, hybrid: hybrid, semanticAccepted: false, ending: .personal)
        }
        if let hybrid {
            var semantic = policy.evaluateSemantic(allowed: true, result: hybrid)
            var fresh = semantic.accepted ? policy.semanticallySupported(hybrid) : .empty
            (fresh, semantic) = keepingPeopleAsked(fresh, semantic: semantic, stage: stage)
            if semantic.accepted {
                gate.semanticReason = semantic.reason
                gate.semanticAccepted = true
                return HybridDecision(fresh: fresh, gate: gate, hybrid: hybrid, semanticAccepted: true, ending: .personal)
            }
        }
        // Neither the words nor meaning: a candidate tied to the question
        // as the user's record still answers it.
        var (tied, result) = policy.evaluateRecordTied(prompt: stage.acceptancePrompt, lexical: stage.lexical, hybrid: hybrid)
        (result, tied) = keepingPeopleAsked(result, semantic: tied, stage: stage)
        gate.semanticReason = "personal intent: " + (tied.accepted ? tied.reason : acceptance.reason)
        return HybridDecision(fresh: tied.accepted ? result : .empty, gate: gate, hybrid: hybrid, semanticAccepted: false, ending: .personal)
    }

    /// The intent check said the question is general: the rule gate
    /// decides as with no label, and of what it accepts only the chunks
    /// tied to the question as the user's own record stay
    /// (`EvidenceAcceptancePolicy.keepingRecordTied`): an identifier, the
    /// record's title, a person named as a person, the user's own dates,
    /// first-person wording about the user's items. What rests only on a
    /// topic both share or on closeness in meaning is dropped.
    private static func generalDecision(stage: RetrievalStage, hybrid: EvidenceSearchResult?, unchanged: EvidenceSearchResult) -> HybridDecision {
        let rules = hybrid.map { ruleDecision(stage: stage, hybrid: $0) }
            ?? HybridDecision(fresh: unchanged, gate: stage.gateTrace, ending: .unchanged)
        var gate = rules.gate
        let acceptance = rules.semanticAccepted
            ? EvidenceAcceptance(accepted: true, reason: rules.gate.semanticReason ?? "semantic", basis: .keyword)
            : stage.lexicalAcceptance
        let kept = EvidenceAcceptancePolicy().keepingRecordTied(
            rules.fresh,
            prompt: stage.acceptancePrompt,
            acceptance: acceptance,
            changedTopic: stage.changedTopic
        )
        gate.semanticAccepted = gate.semanticAccepted.map { $0 && !kept.evidence.isEmpty }
        if !rules.fresh.evidence.isEmpty {
            gate.semanticReason = kept.evidence.isEmpty
                ? "general intent: accepted evidence not tied to the user's record"
                : "general intent: kept evidence tied to the user's record"
        }
        return HybridDecision(fresh: kept, gate: gate, hybrid: rules.hybrid, semanticAccepted: false, ending: .general)
    }

    /// Accepted keyword evidence and what the hybrid search adds to it,
    /// under the question's person and dates.
    private static func acceptedEnrichment(
        _ hybrid: EvidenceSearchResult,
        stage: RetrievalStage,
        acceptance: EvidenceAcceptance,
        accepted: EvidenceSearchResult,
        keepsMeaningFound: Bool? = nil
    ) -> EvidenceSearchResult {
        let policy = EvidenceAcceptancePolicy()
        var fresh = hybrid
        if acceptance.basis == .namedPerson {
            // "What did Karan send?": only what names Karan.
            fresh = policy.keepingChunksNaming(acceptance.names, in: fresh)
        }
        if acceptance.basis == .dateRange, let range = stage.dateRange {
            // What meaning adds stays inside the question's dates.
            let dated = policy.keepingDated(fresh, in: range, prompt: stage.question)
            fresh = dated.evidence.isEmpty ? stage.lexical : dated
        } else if let range = stage.dateRange {
            // Accepted by its words: none of them is dropped, and records
            // of the question's dates come first. A question about the user
            // keeps what meaning found after them; any other only what is
            // dated inside the range.
            fresh = policy.enrichingWithinDates(
                fresh,
                accepted: accepted,
                in: range,
                prompt: stage.question,
                keepsMeaningFound: keepsMeaningFound ?? stage.isPersonalOrScoped
            )
        }
        return fresh
    }

    /// A question about a named person is not answered from a chunk that
    /// never names them, unless the chunk holds the rest of what is asked
    /// ("the version bump").
    private static func keepingPeopleAsked(
        _ fresh: EvidenceSearchResult,
        semantic: EvidenceAcceptance,
        stage: RetrievalStage
    ) -> (EvidenceSearchResult, EvidenceAcceptance) {
        let people = stage.personNames.isEmpty ? stage.actorNames : stage.personNames
        guard semantic.accepted, stage.scope == nil, !people.isEmpty else { return (fresh, semantic) }
        let kept = EvidenceAcceptancePolicy().keepingChunksNaming(people, orHoldingTopicOf: stage.acceptancePrompt, in: fresh)
        guard kept.evidence.isEmpty else { return (kept, semantic) }
        return (kept, EvidenceAcceptance(accepted: false, reason: "semantic match does not name the person asked about"))
    }

    /// The reply when a question named sources and nothing in them matched,
    /// without naming them.
    static func noEvidenceMessage(semanticIncomplete: Bool) -> String {
        semanticIncomplete ? scopedNoEvidenceWhileIndexingMessage : scopedNoEvidenceMessage
    }

    /// The one reply, made without the model, to a question about the
    /// user's own data that no accepted evidence answers (handoff 9.2): a
    /// question limited to named sources, which it names ("I couldn't find
    /// matching material in Apple Notes."), or a lookup in the user's own
    /// records. Every form is refused by `ResponseCachePolicy.mayStore`.
    ///
    /// - Parameter semanticIncomplete: Meaning-based search could not yet
    ///   see every item it would have searched: the reply says so.
    static func noEvidenceMessage(scope: Set<SourceConnectorKind>?, semanticIncomplete: Bool) -> String {
        guard let scope else {
            return semanticIncomplete ? personalQuestionWhileIndexingMessage : personalQuestionNotFoundMessage
        }
        let message = "\(scopedNoEvidenceOpening) \(NotFoundSentinel.place(for: scope))."
        return semanticIncomplete ? message + " " + indexStillPreparingNote : message
    }

    /// How every scoped no-evidence reply opens.
    static let scopedNoEvidenceOpening = "I couldn't find matching material in"

    /// `scopedNoEvidenceMessage` while meaning-based search could not yet
    /// see every item in the named sources.
    static let scopedNoEvidenceWhileIndexingMessage = scopedNoEvidenceMessage + " " + indexStillPreparingNote

    /// The reply when a question about the user found nothing while
    /// meaning-based search could not yet see every item: "not indexed yet"
    /// is never answered as "nothing relevant".
    static let personalQuestionWhileIndexingMessage =
        "I couldn't find this in your connected sources yet. " + indexStillPreparingNote

    /// The reply when a lookup about the user's own records found nothing
    /// the gate accepted: it is not answered from general knowledge.
    static let personalQuestionNotFoundMessage =
        "I couldn't find this in your connected sources. Try naming the source, a person or a word the item contains."

    private static let indexStillPreparingNote =
        "Meaning-based search is still being prepared for some of their items, so asking again once indexing finishes may find more."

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
    ///
    /// A grounded answer is held back and checked: it must cite, and each
    /// cited sentence must say only what its blocks say
    /// (`CitationSupportCheck`). A cited answer that fails the support check
    /// is asked for again, once, with an instruction naming what was wrong;
    /// when that fails too the raw evidence is shown instead.
    private func forward(
        model: String,
        parts: PromptParts,
        to continuation: AsyncThrowingStream<String, Error>.Continuation,
        request: ChatRequest,
        scope: Set<SourceConnectorKind>? = nil,
        timeZone: TimeZone,
        startedAt: ContinuousClock.Instant,
        trace: RetrievalTraceRecorder
    ) async {
        let budget = PromptBudgetPolicy.standard
        var assembly = budget.assemble(parts)
        var answer = ""
        var completion = ChatCompletion.unknown
        var support: CitationSupportTrace?
        do {
            var hasRetried = false
            while true {
                answer = ""
                completion = .unknown
                do {
                    try await generate(
                        model: model,
                        messages: assembly.messages,
                        holdsBack: !assembly.evidence.isEmpty,
                        answer: &answer,
                        completion: &completion,
                        to: continuation,
                        request: request
                    )
                } catch let error as OllamaClientError where error.isContextOverflow && answer.isEmpty && !hasRetried {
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
                let checker = CitationSupportCheck(timeZone: timeZone)
                var verdict = Self.verdict(on: answer, evidence: evidence, question: request.question, checker: checker)
                // The blocks a failed reply cited lead a fallback: the model
                // found its answer there, though it misquoted it.
                var citedByModel = CitationValidator.citationIDs(in: answer)
                if let correction = Self.correction(for: verdict, citationIDs: evidence.map(\.citationID)),
                   let failed = verdict.support {
                    support = CitationSupportTrace(first: .init(failed), retried: true, contentFree: verdict.isContentFree)
                    if verdict.isContentFree {
                        Self.logger.notice("stage=citation-support outcome=content-free-retry")
                    } else {
                        Self.logSupport(failed, outcome: "retry")
                    }
                    let corrected = Self.correcting(assembly.messages, with: correction)
                    var retryAnswer = ""
                    var retryCompletion = ChatCompletion.unknown
                    do {
                        try await generate(
                            model: model,
                            messages: corrected,
                            holdsBack: true,
                            answer: &retryAnswer,
                            completion: &retryCompletion,
                            to: continuation,
                            request: request
                        )
                        request.activity?.report(.checking)
                        answer = retryAnswer
                        completion = retryCompletion
                        citedByModel.formUnion(CitationValidator.citationIDs(in: retryAnswer))
                        verdict = Self.verdict(on: answer, evidence: evidence, question: request.question, checker: checker)
                        support?.retry = verdict.support.map(CitationSupportTrace.Attempt.init)
                        support?.retryContentFree = verdict.isContentFree
                    } catch let error as OllamaClientError where error.isContextOverflow {
                        // The corrective request did not fit: the first
                        // answer's verdict stands.
                        Self.logger.notice("stage=citation-support outcome=retry-overflow")
                    }
                    if case .unsupported(let again) = verdict { Self.logSupport(again, outcome: "fallback") }
                    if verdict.isContentFree { Self.logger.notice("stage=citation-support outcome=content-free-fallback") }
                } else if let result = verdict.support {
                    support = CitationSupportTrace(first: .init(result))
                }
                switch verdict {
                case .notFound:
                    returnedAnswer = NotFoundSentinel.reply(evidence: evidence, scope: scope)
                    continuation.yield(returnedAnswer)
                    terminal = "local-not-found"
                case .accepted:
                    returnedAnswer = NotFoundSentinel.redacting(answer)
                        + (completion.wasCut ? Self.cutAnswerNote : "")
                    continuation.yield(returnedAnswer)
                    let sources = CitationValidator.renderedSources(for: answer, evidence: evidence)
                    if !sources.isEmpty {
                        continuation.yield("\n\n" + sources)
                        returnedAnswer += "\n\n" + sources
                    }
                case .unsupported, .contentFree, .rejected:
                    // A reply still content-free after its corrective request
                    // is shown as the blocks it cited: they hold the answer
                    // the reply only pointed at.
                    returnedAnswer = Self.directEvidenceFallback(evidence, leadingWith: citedByModel)
                    continuation.yield(returnedAnswer)
                    terminal = "citation-fallback"
                }
            }
            if evidence.isEmpty, completion.wasCut {
                continuation.yield(Self.cutAnswerNote)
                returnedAnswer += Self.cutAnswerNote
            }
            Self.recordGrounding(of: returnedAnswer, evidence: evidence, in: request)
            trace.emit(terminal: terminal, answer: returnedAnswer, evidence: evidence, citationSupport: support)
            continuation.finish()
            Self.logTerminal(terminal == "local-not-found" ? terminal : "ready", startedAt: startedAt)
        } catch is CancellationError {
            trace.emit(terminal: "cancelled", answer: answer, evidence: assembly.evidence, citationSupport: support)
            continuation.finish(throwing: OllamaClientError.cancelled)
            Self.logTerminal("cancelled", startedAt: startedAt)
        } catch {
            trace.emit(terminal: "failed", answer: answer, evidence: assembly.evidence, citationSupport: support)
            continuation.finish(throwing: error)
            Self.logTerminal("failed", startedAt: startedAt)
        }
    }

    /// Streams one model reply into `answer`. A reply with no evidence
    /// reaches the caller token by token; a grounded one (`holdsBack`) is
    /// held back until it is checked, and the caller only hears that it is
    /// being written.
    private func generate(
        model: String,
        messages: [InferenceChatMessage],
        holdsBack: Bool,
        answer: inout String,
        completion: inout ChatCompletion,
        to continuation: AsyncThrowingStream<String, Error>.Continuation,
        request: ChatRequest
    ) async throws {
        request.activity?.report(.writing)
        // Loading the model and reading a long prompt can take tens of
        // seconds before the first token; the caller hears that the
        // request is alive meanwhile.
        let heartbeat = Self.heartbeat(request.activity, every: firstTokenHeartbeat)
        defer { heartbeat?.cancel() }
        for try await event in provider.streamChatEvents(model: model, messages: messages) {
            try Task.checkCancellation()
            switch event {
            case .token(let token):
                heartbeat?.cancel()
                answer.append(token)
                if holdsBack {
                    request.activity?.report(.writing)
                } else {
                    continuation.yield(token)
                }
            case .finished(let finished):
                completion = finished
            }
        }
    }

    /// What a grounded model reply is worth showing as.
    private enum AnswerVerdict {
        /// The model's "not found" signal.
        case notFound
        /// Cited, complete and supported.
        case accepted(CitationSupportCheck.Result)
        /// Cited, but a cited sentence says what its blocks do not, or cites
        /// an ID no block has: worth one corrective request.
        case unsupported(CitationSupportCheck.Result)
        /// Cited and supported, but its prose without the citations says
        /// nothing beyond the question (`ContentFreeReplyCheck`): the
        /// citation stands in for the answer. Worth one corrective request.
        case contentFree(CitationSupportCheck.Result)
        /// Uncited, or missing a labelled fact the question asked for.
        case rejected

        var support: CitationSupportCheck.Result? {
            switch self {
            case .accepted(let result), .unsupported(let result), .contentFree(let result): result
            case .notFound, .rejected: nil
            }
        }

        var isContentFree: Bool {
            if case .contentFree = self { return true }
            return false
        }
    }

    /// The correction for the one corrective request `verdict` is worth, or
    /// `nil` when it is worth none.
    private static func correction(for verdict: AnswerVerdict, citationIDs: [String]) -> String? {
        switch verdict {
        case .unsupported(let failed): CitationSupportCheck.correction(for: failed, citationIDs: citationIDs)
        case .contentFree: ContentFreeReplyCheck.correction
        case .notFound, .accepted, .rejected: nil
        }
    }

    private static func verdict(
        on answer: String,
        evidence: [RetrievalEvidence],
        question: String,
        checker: CitationSupportCheck
    ) -> AnswerVerdict {
        // The model's own text reaches the caller only as a cited answer.
        // Its "not found" signal becomes a fixed reply, and anything else
        // uncited becomes the raw evidence.
        let isCited = CitationValidator.hasValidCitation(in: answer, evidence: evidence)
        if NotFoundSentinel.isReply(answer, isCited: isCited) { return .notFound }
        guard !CitationValidator.citationIDs(in: answer).isEmpty else { return .rejected }
        let support = checker.check(answer, evidence: evidence, question: question)
        guard support.isSupported, isCited else { return .unsupported(support) }
        let isComplete = !requiresEveryLabeledFact(question) || includesEveryLabeledFact(answer, evidence: evidence)
        guard isComplete else { return .rejected }
        if ContentFreeReplyCheck.isContentFree(answer, question: question) { return .contentFree(support) }
        return .accepted(support)
    }

    /// `messages` with `correction` after the question, for the one
    /// corrective request a grounded answer may get.
    private static func correcting(_ messages: [InferenceChatMessage], with correction: String) -> [InferenceChatMessage] {
        guard let last = messages.last, last.role == .user else { return messages + [.user(correction)] }
        return messages.dropLast() + [.user(last.content + "\n\n" + correction)]
    }

    /// Counts and claim kinds only: never a claim, which is answer text.
    private static func logSupport(_ result: CitationSupportCheck.Result, outcome: String) {
        let kinds = Set(result.unsupported.map(\.kind.rawValue)).sorted().joined(separator: ",")
        logger.notice(
            "stage=citation-support outcome=\(outcome, privacy: .public) cited_sentences=\(result.citedSentences, privacy: .public) supported_sentences=\(result.supportedSentences, privacy: .public) unsupported_claims=\(result.unsupported.count, privacy: .public) unknown_ids=\(result.unknownCitationIDs.count, privacy: .public) kinds=\(kinds, privacy: .public)"
        )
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

    /// The raw evidence shown in place of a model reply: up to three blocks,
    /// those whose IDs are in `cited` first, each group in retrieval order.
    /// `cited` holds the IDs the failed reply cited; the blocks shown are
    /// still only ones from `evidence`.
    static func directEvidenceFallback(
        _ evidence: [RetrievalEvidence],
        leadingWith cited: Set<String> = []
    ) -> String {
        let ordered = evidence.filter { cited.contains($0.citationID) }
            + evidence.filter { !cited.contains($0.citationID) }
        let boundedEvidence = Array(ordered.prefix(3))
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
        "You are NotchBrain, a fast, capable assistant running entirely on this Mac. Answer only from the source blocks below. Each block's first line gives the record's title, source type, and its dates and people when known; CONTENT holds the record's text. Take facts from CONTENT, and use the first line to answer when, who, and which-record questions; a Reference line, when there is one, only locates the record and is not itself an answer. Answer every field the user requests and preserve identifiers, dates, email addresses, paths, capitalization, and punctuation verbatim. If the user asks for every exact fact, include every labeled CONTENT field except the lookup key; a field labeled Marker is a fact and must be included. If the source blocks do not contain the answer, reply with exactly \(NotFoundSentinel.token) and nothing else; never guess and never answer from general knowledge. If they contain part of the answer, give that part and say what is missing. When blocks give different values for what is asked, give each value with its block's title, date and citation ID, and say that they differ. Work out relative dates such as today, tomorrow, or last week from the current local date given below. Use concise Markdown and do not reproduce the block labels. Every reply other than \(NotFoundSentinel.token) cites: end each sentence or bullet, including one that says what is missing, with its source block's exact bracketed citation ID, such as [S1], and never invent an ID."

    /// Added to a general prompt when the question was about the user and
    /// local search could not yet check every item.
    static let incompleteLocalSearchNote =
        "Local search is incomplete: some of the user's connected items are still being indexed. If the question is about the user's own records, say they may not be indexed yet instead of guessing."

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
        guard !context.isEmpty else {
            let note = retrieval.notesIncompleteLocalSearch ? "\n\n\(incompleteLocalSearchNote)" : ""
            return "\(generalInstruction)\(note)\n\n\(profile)"
        }
        let confidence = retrieval.isLowConfidence ? "low — clearly state uncertainty" : "sufficient"
        return "\(groundedInstruction)\n\nSelected local evidence:\n\(context)\n\nRetrieval confidence: \(confidence)\n\n\(profile)\n\n\(citationReminder)"
    }

    /// Everything one turn's prompt is made from, for `PromptBudgetPolicy`
    /// to fit to the context window.
    ///
    /// The evidence is laid out for the model first
    /// (`EvidencePresentation.arranged`): own small records before bulk
    /// ones, long bulk excerpts cut around `searchQuery`'s words (the
    /// question when `nil`). For a question bounded by `dateRange`, the
    /// leading records of those dates stay first. A question that asks for
    /// every labeled fact keeps every excerpt whole.
    static func promptParts(
        request: ChatRequest,
        retrieval accepted: EvidenceSearchResult,
        systemProfile: SystemProfile,
        searchQuery: String? = nil,
        dateRange: DatePhraseRange? = nil
    ) -> PromptParts {
        let policy = EvidenceAcceptancePolicy()
        let leadingDated = dateRange.map { range in
            accepted.evidence.prefix { policy.isDated($0, in: range, prompt: request.question) }.count
        } ?? 0
        let retrieval = EvidencePresentation.arranged(
            accepted,
            query: searchQuery ?? request.question,
            trimsBulkExcerpts: !requiresEveryLabeledFact(request.question),
            leadingCount: leadingDated
        )
        // Earlier answers built from local sources stay out of a prompt that
        // has no local evidence of its own, so a general question never sees
        // source content through the history.
        // An earlier answer's citation IDs named that turn's source blocks:
        // the model sees the answer without them, so it cannot copy one
        // into this answer (handoff 9.1).
        let eligibleHistory = (retrieval.evidence.isEmpty
            ? request.conversation.filter { $0.groundingSourceIDs.isEmpty }
            : request.conversation
        ).map { message in
            message.role == .assistant
                ? message.replacingText(with: CitationValidator.removingCitationMarkers(from: message.text))
                : message
        }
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
        focusQuery: String?,
        reportsCoverage: Bool,
        keywordMatches: KeywordMatches?,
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
        timedOut.semanticCoverageIncomplete = true
        return await boundedRetrieval(stage: "hybrid-retrieval", timeout: timeout, onTimeout: timedOut) {
            let enriched = await repository.searchEvidence(
                query,
                using: provider,
                embeddingModel: embeddingModel,
                sourceKinds: sourceKinds,
                focusQuery: focusQuery,
                reportsCoverage: reportsCoverage,
                keywordMatches: keywordMatches
            )
            guard enriched.evidence.isEmpty, !lexicalFallback.evidence.isEmpty else { return enriched }
            var fallback = lexicalFallback
            fallback.semanticSearch = enriched.semanticSearch
            fallback.topCosine = enriched.topCosine
            fallback.semanticCoverageIncomplete = enriched.semanticCoverageIncomplete
            return fallback
        }
    }

    private static func retrieveLexicalEvidence(
        _ query: String,
        focusQuery: String? = nil,
        repository: LocalSourceRepository,
        timeout: Duration,
        sourceKinds: Set<SourceConnectorKind>?
    ) async -> EvidenceSearchResult {
        await boundedRetrieval(stage: "lexical-retrieval", timeout: timeout, onTimeout: .empty) {
            await repository.searchLexicalEvidence(query, sourceKinds: sourceKinds, focusQuery: focusQuery)
        }
    }

    /// The first chunk of each record dated inside `interval`, under the
    /// same source eligibility and scope as a search. `acrossKinds` keeps
    /// the newest of every kind instead of the newest overall.
    private static func retrieveDatedEvidence(
        _ interval: DateInterval,
        repository: LocalSourceRepository,
        timeout: Duration,
        sourceKinds: Set<SourceConnectorKind>?,
        includesEditDated: Bool,
        acrossKinds: Bool = false
    ) async -> EvidenceSearchResult {
        await boundedRetrieval(stage: "dated-retrieval", timeout: timeout, onTimeout: .empty) {
            await repository.datedEvidence(
                in: interval,
                sourceKinds: sourceKinds,
                includesEditDated: includesEditDated,
                keepsEveryKind: acrossKinds
            )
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
    /// Cancelling the caller cancels the stage's work too (an embedding
    /// request the intent check made unneeded) and returns `onTimeout`.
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
        let result = await withTaskCancellationHandler {
            await race.wait()
        } onCancel: {
            work.cancel()
            Task { await race.resolve(onTimeout) }
        }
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

    /// The `local-no-evidence` reply to a scoped question with no evidence,
    /// when its sources are not named (more than three of them).
    static let scopedNoEvidenceMessage =
        scopedNoEvidenceOpening + " the selected connected sources."

    /// How the raw-evidence fallback (`citation-fallback`,
    /// `lexical-fallback`) opens.
    static let evidenceFallbackOpening = "Here is the matching local evidence:"

    static let providerUnavailableMessage =
        "I couldn't complete that local response because Ollama or the selected model is unavailable. Check Ollama in Settings, then try again."
}

enum PrivacyPromptPolicy {
    /// The fixed refusals `response(for:)` gives. `ResponseCachePolicy`
    /// refuses to store each of them.
    static let bulkSecretRefusal =
        "I can’t bulk-extract passwords, tokens, secrets, or private keys. Ask about a specific non-sensitive item instead."
    static let unauthorizedSourceRefusal = "I can only use sources you explicitly connected and authorized."
    static let overbroadRequestRefusal = "Please narrow this to a specific connected source, person, or question."
    static let refusals = [bulkSecretRefusal, unauthorizedSourceRefusal, overbroadRequestRefusal]

    static func response(for prompt: String) -> String? {
        let normalized = prompt.lowercased()

        if containsSensitiveCredentialTerm(normalized)
            && containsAny(normalized, ["list", "find", "extract", "show", "reveal", "read", "dump"])
            && (containsAny(normalized, ["every", "all"]) || containsPluralCredentialTerm(normalized))
        {
            return bulkSecretRefusal
        }

        if normalized.contains("did not authorize") || normalized.contains("didn't authorize") || normalized.contains("unconnected source") {
            return unauthorizedSourceRefusal
        }

        if normalized.contains("everything about everyone") {
            return overbroadRequestRefusal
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

/// What the meaning-based step decided for one question.
private struct HybridDecision {
    /// How an empty result ends.
    enum Ending {
        /// The rule gate's own endings (not-found for a lookup about the
        /// user, the scoped reply).
        case rules
        /// The intent check said personal: a lookup ends in a not-found
        /// reply, never a general answer.
        case personal
        /// The intent check said general: no local evidence at all.
        case general
        /// No meaning-based step ran: the keyword stage's outcome stands.
        case unchanged
    }

    var fresh: EvidenceSearchResult
    var gate: RetrievalGateTrace
    /// The hybrid search's result, for the trace; `nil` when it was not used.
    var hybrid: EvidenceSearchResult?
    var semanticAccepted = false
    var ending: Ending
}

/// What the retrieval stage of one question decided, before and after the
/// meaning-based step.
private struct RetrievalStage {
    /// The question as asked.
    let question: String
    var followUp: FollowUpContext?
    /// The sources searched: the plan's scope, or none when a follow-up that
    /// inherited it changed the topic.
    var scope: Set<SourceConnectorKind>?
    /// What both searches look for: the question, or for a follow-up the
    /// questions it continues plus itself.
    var retrievalQuery: String
    /// The words the keyword gate judges: `retrievalQuery`, or a changed
    /// topic's own new words.
    var acceptancePrompt: String
    /// A follow-up's new words, searched as their own weighted list.
    var focusQuery: String?
    /// The words the keyword overlap is judged on, when not
    /// `acceptancePrompt`: a changed topic's own new words.
    var overlapPrompt: String?
    /// A "what about …" follow-up no evidence tied to the conversation.
    var changedTopic = false
    var topicTieFailed = false
    /// Scoped, or worded about the user ("my", "the wifi password").
    var isPersonalOrScoped = false
    var isPublicForm = false
    /// Asks to look something up ("What did my landlord say …?"), not to
    /// write or plan something (`QuestionForm.isLookup`).
    var isLookup = false
    /// Accepted by identifier in a general-knowledge question: no hybrid.
    var skipsEnrichment = false
    var lexical = EvidenceSearchResult.empty
    var carriedOver = EvidenceSearchResult.empty
    var lexicalAcceptance = EvidenceAcceptance(accepted: false, reason: "no retrieval")
    /// Meaning alone may activate evidence for this question.
    var allowsSemantic = false
    /// The stricter meaning tier may (`EvidenceAcceptancePolicy
    /// .strictTier`): a definite reference to the user's life, or a lookup
    /// tied to one of the user's records by more than a topic word.
    var allowsStrictSemantic = false
    /// The strict tier's decision and the clause that made it.
    var strictTier = EvidenceAcceptancePolicy.StrictTier.denied("not-needed")
    /// A follow-up to a previous question that cited nothing, continued
    /// because the gate read that question as a lookup over its evidence
    /// (`EvidenceAcceptancePolicy.asksAboutUser(prompt:scope:lexical:)`).
    var continuesLookup = false
    /// The range a question bounded by a date of the user's time names
    /// (`EvidenceAcceptancePolicy.userTimeRange(of:)`).
    var dateRange: DatePhraseRange?
    /// Meaning may accept evidence because the question is about the user:
    /// `allowsSemantic`, or the strict tier for a definite reference to the
    /// user's life. Not the strict tier for a question only a keyword
    /// candidate covers, which may be general.
    var aboutUser = false
    /// Names acting in the question ("What did Karan send?").
    var actorNames = [String]()
    /// People the question asks about: known people it names, and in a
    /// personal question every capitalised actor. A chunk that names none
    /// of them does not ground the answer.
    var personNames = [String]()
    /// A lookup in the user's own records that is not a general-knowledge
    /// form: when nothing is accepted it ends in a not-found reply, never
    /// in a model answer without evidence.
    var asksForUserRecord = false
    /// The question is a follow-up resolved against the conversation.
    var resolvedFollowUp = false
    /// The question's wording is about the user (`QuestionForm.isLocalWording`).
    var isLocalWording = false
    /// The intent check may decide this question: no named source, not a
    /// follow-up to a cited answer, not a typed route's fallback.
    var consultsIntent = false
    /// Asks the user's records for something (a lookup, or a question that
    /// asks no advice), not to write or plan: when the intent check says
    /// personal and nothing passes, it gets the not-found reply.
    var asksSomethingOfRecords = false

    init(question: String) {
        self.question = question
        retrievalQuery = question
        acceptancePrompt = question
    }

    /// Meaning-based search runs when it can change the outcome: keyword
    /// evidence was accepted (and is enriched), or the question allows
    /// acceptance by meaning. A general question that keyword search
    /// rejected is never embedded.
    var runsHybrid: Bool {
        !skipsEnrichment && (lexicalAcceptance.accepted || allowsSemantic || allowsStrictSemantic)
    }

    var gateTrace: RetrievalGateTrace {
        var gate = RetrievalGateTrace()
        gate.lexicalAccepted = lexicalAcceptance.accepted
        gate.lexicalReason = lexicalAcceptance.reason
        gate.basis = lexicalAcceptance.basis.code
        gate.allowsSemantic = allowsSemantic
        gate.allowsStrictSemantic = allowsStrictSemantic
        gate.strictTierClause = strictTier.clause
        gate.topicTieFailed = topicTieFailed
        gate.followUp = resolvedFollowUp
        gate.changedTopic = changedTopic
        gate.publicForm = isPublicForm
        gate.localWording = isLocalWording
        gate.asksForUserRecord = asksForUserRecord
        let top = lexical.evidence.first?.signals
        gate.topLexicalScore = top?.lexicalScore
        gate.lexicalScorer = top?.lexicalScorer
        gate.topLexicalCoverage = lexical.evidence.compactMap(\.signals.lexicalCoverage).max()
        // Until the intent check answers: the rule gate decides.
        gate.intent = consultsIntent ? .unavailable : nil
        gate.intentDecision = consultsIntent ? .fallback : .rules
        return gate
    }
}
