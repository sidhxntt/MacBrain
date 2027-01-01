import CryptoKit
import Foundation

protocol SourceRevisionProviding: Sendable {
    /// Notices a permission lost since the last sync, so that the revision
    /// asked for next no longer matches answers built on that source.
    func refreshSourceAccess() async
    func currentSourceRevision() async -> String
}

extension SourceRevisionProviding {
    func refreshSourceAccess() async {}
}

extension LocalSourceRepository: SourceRevisionProviding {}

/// A cached answer: its text and the index chunks it cites, so a replay
/// hands the caller the same grounding a fresh answer would (a follow-up to
/// it then carries those chunks over).
struct CachedResponse: Sendable, Equatable {
    let text: String
    let citedChunkIDs: [UUID]

    init(text: String, citedChunkIDs: [UUID] = []) {
        self.text = text
        self.citedChunkIDs = citedChunkIDs
    }
}

protocol ResponseCaching: Sendable {
    func response(for key: ResponseCacheKey) async -> CachedResponse?
    func store(_ response: CachedResponse, for key: ResponseCacheKey) async
}

/// What a cached answer was produced from. Two questions share an answer
/// only when everything here matches.
struct ResponseCacheKey: Sendable, Hashable {
    /// The version of everything between the question and the answer that
    /// the rest of the key does not capture: planning, retrieval, evidence
    /// selection, the prompt texts, `OllamaChatOptions` (context size, answer
    /// length, temperature), the answer checks.
    ///
    /// Bump it in every change to retrieval, prompting or the chat options,
    /// so no answer the old pipeline wrote is ever replayed. Keys written
    /// before the version existed (it starts at 2; 1 was the unversioned key)
    /// hash material without it, so none of them can match a key built now.
    /// 3: folder sources embed a ranked, budgeted subset (Task C4).
    /// 4: structured questions are answered by typed operations (Task 10).
    /// 5: the relevance gate asks the intent check first (Task 8).
    /// 6: cited sentences are checked against their blocks and retried once,
    ///    history loses its citation markers, scoped no-evidence replies name
    ///    their sources (Task 11).
    /// 7: bulk sources leave evidence slots to competitive small sources and
    ///    each document leads with its strongest chunk (scale fix S3).
    /// 8: candidates are federated by connector kind, dated records keep the
    ///    fused top, Messages days are windowed, recurring bulk mails are
    ///    collapsed (scale fixes S1, S4, S5, S6).
    /// 9: accepted evidence is laid out answering-record first with bulk
    ///    excerpts cut around the query, conflicting values are named per
    ///    block, question-restated and host-embedded names pass the support
    ///    check, and the fallback leads with the blocks the reply cited
    ///    (answer fixes A2, A3).
    /// 10: a document's chunks and a recurring mail's copies are chosen by
    ///    the question's word coverage, structured counts keep their date
    ///    (dated Photos, typed Messages sender and day counts, message sums
    ///    in the reply), and passive or pronoun subjects name no sender
    ///    (fixes B1, B2).
    /// 11: a short leading own record is shown whole, a cited reply that
    ///    says nothing beyond the question is asked once for the answer,
    ///    reporting verbs and which/what before a record noun scope the
    ///    question, address names are held only at segment boundaries,
    ///    untyped photos are counted and header-only fact blocks are
    ///    stricter (fixes D1, D3, D4, D5, D6).
    /// 12: the assistant now calls itself MacBrain in its system prompts.
    /// 13: a folder's or repository's display name alone no longer limits
    ///    the search to it.
    /// 14: secrets are masked and records marked as data in every prompt,
    ///    dates, counts and next events are read from the records, an answer
    ///    about another thing becomes not found, every form of citation
    ///    marker is checked, and fallbacks name sources instead of quoting
    ///    them.
    /// 15: a prompt carries only the exchanges its question continues, a
    ///    follow-up reaches past unrelated turns, an uncited reply is asked
    ///    for again and its supported lines kept, the prompt names the form
    ///    of the answer, greetings are answered without the model, and a
    ///    record titled as a list of credentials hides their values.
    /// 16: a general question reads a record that holds what it names,
    ///    booking and order codes find their record and it is read first, a
    ///    general question its records do not answer gets a plain answer,
    ///    and one worded about the user never does.
    /// 17: PINs, codes and keys behind a label are masked in every record.
    /// 18: a personal question keeps every accepted record and a general one
    ///    reads none that only mentions its subject (undoes part of 16), a
    ///    record that holds every word of the question and the user's own
    ///    mail to whom it names get a place in the evidence, and a mail the
    ///    previous answer cited is not cut for its follow-up. The day a
    ///    record was edited, sent or opened is labelled as that and is not
    ///    the date of an event, a promise is no outcome, a mail shows its
    ///    sender's name, and a request for the instructions is refused.
    /// 19: no answer is told to open with yes or no, a personal question is
    ///    never asked again without its records, and a question answered
    ///    without records carries the exchange just before it.
    static let pipelineVersion = 19

    let value: String
    let model: String
    let sourceRevision: String

    /// - Parameters:
    ///   - model: The chat model.
    ///   - digests: What is installed behind the chat and embedding model
    ///     names: another version of a model gives another answer.
    ///   - embeddingIndex: `EmbeddingIndex.currentIdentifier` of the
    ///     embedding model: vector search ranks by it.
    ///   - currentDate: Every prompt carries the local date, so an answer
    ///     may say "tomorrow" without the question saying so; the key holds
    ///     the local calendar day (ISO, in `timeZone`) and the time zone.
    init(
        prompt: String,
        conversation: [ChatMessage],
        model: String,
        embeddingIndex: String,
        digests: AnswerModelDigests = .unknown,
        sourceRevision: String,
        currentDate: Date,
        timeZone: TimeZone,
        pipelineVersion: Int = Self.pipelineVersion
    ) {
        self.model = model
        self.sourceRevision = sourceRevision
        let history = conversation.suffix(8).map { message in
            let grounding = message.groundingSourceIDs.sorted().joined(separator: ",")
            let chunks = message.groundingChunkIDs.map(\.uuidString).joined(separator: ",")
            return "\(message.role.rawValue):\(Self.normalize(message.text)):grounding=\(grounding):chunks=\(chunks)"
        }.joined(separator: "\n")
        let material = [
            "pipeline=\(pipelineVersion)",
            model,
            "embedding=\(embeddingIndex)",
            "chat-digest=\(digests.chat ?? "unknown")",
            "embedding-digest=\(digests.embedding ?? "unknown")",
            sourceRevision,
            "day=\(PromptDate(currentDate, timeZone: timeZone).isoDate)",
            "zone=\(timeZone.identifier)",
            history,
            Self.normalize(prompt),
        ].joined(separator: "\n---\n")
        value = Self.digest(material)
    }

    private static func normalize(_ input: String) -> String {
        input
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    private static func digest(_ input: String) -> String {
        SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

actor InMemoryResponseCache: ResponseCaching {
    private var responses: [ResponseCacheKey: CachedResponse] = [:]

    func response(for key: ResponseCacheKey) -> CachedResponse? { responses[key] }

    func store(_ response: CachedResponse, for key: ResponseCacheKey) {
        responses[key] = response
    }
}

actor LocalResponseCache: ResponseCaching {
    private let database: MacBrainDatabase

    init(database: MacBrainDatabase) {
        self.database = database
    }

    func response(for key: ResponseCacheKey) async -> CachedResponse? {
        try? await database.cachedResponse(for: key.value)
    }

    func store(_ response: CachedResponse, for key: ResponseCacheKey) async {
        try? await database.saveCachedResponse(
            response,
            key: key.value,
            model: key.model,
            sourceRevision: key.sourceRevision
        )
    }
}

struct ResponseCachingResponder: ChatResponder {
    let upstream: any ChatResponder
    let cache: any ResponseCaching
    let sourceRevisionProvider: any SourceRevisionProviding
    let selectedModel: @MainActor @Sendable () -> String
    let selectedEmbeddingModel: @MainActor @Sendable () -> String
    let modelDigests: @MainActor @Sendable () async -> AnswerModelDigests
    let queryPlanner: LocalQueryPlanner
    /// The clock and time zone the prompt's date is read in
    /// (`LocalSystemProfileProvider` uses the same defaults).
    let now: @Sendable () -> Date
    let timeZone: @Sendable () -> TimeZone

    init(
        upstream: any ChatResponder,
        cache: any ResponseCaching,
        sourceRevisionProvider: any SourceRevisionProviding,
        selectedModel: @escaping @MainActor @Sendable () -> String,
        selectedEmbeddingModel: @escaping @MainActor @Sendable () -> String = { LocalModelProfile.lightweightEmbedding.rawValue },
        modelDigests: @escaping @MainActor @Sendable () async -> AnswerModelDigests = { .unknown },
        queryPlanner: LocalQueryPlanner = LocalQueryPlanner(),
        now: @escaping @Sendable () -> Date = { PipelineClock.now },
        timeZone: @escaping @Sendable () -> TimeZone = { TimeZone.autoupdatingCurrent }
    ) {
        self.upstream = upstream
        self.cache = cache
        self.sourceRevisionProvider = sourceRevisionProvider
        self.selectedModel = selectedModel
        self.selectedEmbeddingModel = selectedEmbeddingModel
        self.modelDigests = modelDigests
        self.queryPlanner = queryPlanner
        self.now = now
        self.timeZone = timeZone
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
                // Policy, routing and cacheability look at the question only.
                let prompt = request.question
                let conversation = request.conversation
                if let privacyResponse = PrivacyPromptPolicy.response(for: prompt) {
                    continuation.yield(privacyResponse)
                    continuation.finish()
                    return
                }

                let plan = queryPlanner.plan(
                    prompt: prompt,
                    records: [],
                    conversation: conversation
                )
                // The same follow-up test retrieval uses: a follow-up is
                // searched with earlier questions and carries chunks over.
                // One that only may be a follow-up reaches back as far.
                let isFollowUp = queryPlanner.followUp(prompt: prompt, conversation: conversation) != nil
                    || FollowUpResolver().tentative(question: prompt, conversation: conversation) != nil
                guard ResponseCachePolicy.mayUseCache(
                    question: prompt,
                    attachedContext: request.attachedContext,
                    plan: plan,
                    isFollowUp: isFollowUp
                ) else {
                    await Self.forward(upstream.stream(request), to: continuation)
                    return
                }

                let model = await selectedModel()
                let embeddingModel = await selectedEmbeddingModel()
                let digests = await modelDigests()
                await sourceRevisionProvider.refreshSourceAccess()
                let revision = await sourceRevisionProvider.currentSourceRevision()
                let key = ResponseCacheKey(
                    prompt: prompt,
                    conversation: conversation,
                    model: model,
                    embeddingIndex: EmbeddingIndex.currentIdentifier(embeddingModel: embeddingModel),
                    digests: digests,
                    sourceRevision: revision,
                    currentDate: now(),
                    timeZone: timeZone()
                )

                // A stored answer the current rules would refuse is not
                // replayed either, nor is any when the user asks again.
                if !request.isRetry, let cached = await cache.response(for: key), ResponseCachePolicy.mayStore(cached.text) {
                    request.grounding?.record(cached.citedChunkIDs)
                    // Written before secrets were masked, perhaps.
                    continuation.yield(SecretRedactor.redact(cached.text))
                    continuation.finish()
                    return
                }

                // The upstream reports the chunks its answer cites; they are
                // kept with the answer even when the caller does not ask.
                let grounding = request.grounding ?? AnswerGroundingRecorder()
                let upstreamRequest = request.grounding == nil
                    ? ChatRequest(
                        question: request.question,
                        attachedContext: request.attachedContext,
                        conversation: request.conversation,
                        grounding: grounding,
                        activity: request.activity
                    )
                    : request
                var response = ""
                do {
                    for try await token in upstream.stream(upstreamRequest) {
                        try Task.checkCancellation()
                        response.append(token)
                        continuation.yield(token)
                    }
                    // An answer the rule gate decided only because the
                    // intent check gave no label, or one given while
                    // meaning-based search could not see every item, is not
                    // replayed: the key cannot tell it from a settled one.
                    if ResponseCachePolicy.mayStore(response), !grounding.isProvisional {
                        await cache.store(
                            CachedResponse(text: response, citedChunkIDs: grounding.chunkIDs),
                            for: key
                        )
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: OllamaClientError.cancelled)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func forward(
        _ stream: AsyncThrowingStream<String, Error>,
        to continuation: AsyncThrowingStream<String, Error>.Continuation
    ) async {
        do {
            for try await token in stream {
                try Task.checkCancellation()
                continuation.yield(token)
            }
            continuation.finish()
        } catch is CancellationError {
            continuation.finish(throwing: OllamaClientError.cancelled)
        } catch {
            continuation.finish(throwing: error)
        }
    }
}
