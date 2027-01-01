import Foundation

/// One question as the user typed it, kept apart from anything attached to it.
struct ChatRequest: Sendable {
    /// Introduces `attachedContext` in the model prompt.
    static let attachedContextLabel =
        "[User-provided context — attached by the user to this message; use it only when relevant]"

    /// The user's own words. Routing, planning and every search use only this.
    let question: String
    /// Text the user opted in to share with this message (clipboard, selected
    /// text, …). It reaches the model prompt under `attachedContextLabel` and
    /// is never routed on or searched with. Empty when nothing is attached.
    let attachedContext: String
    /// Earlier messages of the conversation, oldest first.
    let conversation: [ChatMessage]
    /// Receives the index chunks the answer cites. `nil` when the caller does
    /// not keep them.
    let grounding: AnswerGroundingRecorder?
    /// Receives progress that carries no text, such as the model writing an
    /// answer that is held back until it is complete. `nil` when the caller
    /// does not watch for it.
    let activity: ResponseActivityReporter?
    /// The user asked for this answer again (Retry): a stored answer is not
    /// replayed.
    let isRetry: Bool
    /// `question` is a follow-up already written out as a whole question, so
    /// the prompt needs no earlier exchange to understand it.
    private(set) var isWrittenOut = false

    init(
        question: String,
        attachedContext: String = "",
        conversation: [ChatMessage] = [],
        grounding: AnswerGroundingRecorder? = nil,
        activity: ResponseActivityReporter? = nil,
        isRetry: Bool = false
    ) {
        self.question = question
        self.attachedContext = attachedContext
        self.conversation = conversation
        self.grounding = grounding
        self.activity = activity
        self.isRetry = isRetry
    }

    func replacingConversation(with conversation: [ChatMessage]) -> ChatRequest {
        ChatRequest(
            question: question,
            attachedContext: attachedContext,
            conversation: conversation,
            grounding: grounding,
            activity: activity,
            isRetry: isRetry
        )
    }

    /// The same request asking `question` instead: a follow-up written out.
    func asking(_ question: String) -> ChatRequest {
        var request = ChatRequest(
            question: question,
            attachedContext: attachedContext,
            conversation: conversation,
            grounding: grounding,
            activity: activity,
            isRetry: isRetry
        )
        request.isWrittenOut = question != self.question
        return request
    }

    /// The user turn sent to the model: the question, followed by the
    /// attached context under its label when there is any.
    var modelPrompt: String {
        attachedContext.isEmpty
            ? question
            : "\(question)\n\n\(Self.attachedContextLabel)\n\(attachedContext)"
    }
}

/// Hands the index chunks an answer cited back to whoever asked the question,
/// so they can be stored with the assistant message and retrieved again for a
/// follow-up. In memory only.
final class AnswerGroundingRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded = [UUID]()
    private var recordedSources = Set<UUID>()
    private var provisional = false

    /// Chunks the answer cited, in citation order. Empty until the answer
    /// completes, and for answers that cite no indexed chunk.
    var chunkIDs: [UUID] {
        lock.withLock { recorded }
    }

    func record(_ chunkIDs: [UUID]) {
        lock.withLock { recorded = chunkIDs }
    }

    /// Connected sources the answer was read from without citing index
    /// chunks (`ChatMessage.usedSourceIDs`).
    var sourceIDs: Set<UUID> {
        lock.withLock { recordedSources }
    }

    func recordSources(_ sourceIDs: Set<UUID>) {
        lock.withLock { recordedSources = sourceIDs }
    }

    /// The answer was decided by a stand-in for a check that could not run
    /// this time (the intent check gave no label, so the rule gate decided),
    /// or while meaning-based search could not yet see every item: it is
    /// not stored for replay (`ResponseCachingResponder`).
    var isProvisional: Bool {
        lock.withLock { provisional }
    }

    func markProvisional() {
        lock.withLock { provisional = true }
    }
}

/// What a responder is doing while no text reaches the caller.
enum ResponseActivity: String, Sendable, Equatable {
    /// Searching the connected sources.
    case searching
    /// The model is writing; a grounded answer is shown once it is complete.
    case writing
    /// Checking the finished answer's citations.
    case checking
}

/// Passes a responder's progress to the caller without any of its content,
/// so the caller can tell a slow answer from a stalled one. Reports of one
/// activity are passed on at most once per `minimumInterval`; a change of
/// activity always is.
final class ResponseActivityReporter: @unchecked Sendable {
    private let lock = NSLock()
    private let minimumInterval: Duration
    private let clock: any SyncClock
    private let handler: @Sendable (ResponseActivity) -> Void
    private var lastActivity: ResponseActivity?
    private var lastReportedAt: Duration?

    init(
        minimumInterval: Duration = .milliseconds(250),
        clock: any SyncClock = ContinuousSyncClock(),
        handler: @escaping @Sendable (ResponseActivity) -> Void
    ) {
        self.minimumInterval = minimumInterval
        self.clock = clock
        self.handler = handler
    }

    func report(_ activity: ResponseActivity) {
        let now = clock.now()
        let passesOn = lock.withLock { () -> Bool in
            if activity == lastActivity,
               let lastReportedAt,
               now - lastReportedAt < minimumInterval {
                return false
            }
            lastActivity = activity
            lastReportedAt = now
            return true
        }
        if passesOn { handler(activity) }
    }
}

protocol ChatResponder: Sendable {
    func respond(to prompt: String) async throws -> String
    func stream(to prompt: String) -> AsyncThrowingStream<String, Error>
    func stream(to prompt: String, conversation: [ChatMessage]) -> AsyncThrowingStream<String, Error>
    func stream(_ request: ChatRequest) -> AsyncThrowingStream<String, Error>
}

extension ChatResponder {
    func stream(to prompt: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    continuation.yield(try await respond(to: prompt))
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

    func stream(to prompt: String, conversation: [ChatMessage]) -> AsyncThrowingStream<String, Error> {
        stream(to: prompt)
    }

    /// A responder that has no use for attached context answers the question
    /// alone; the context is never folded into the prompt it routes on.
    func stream(_ request: ChatRequest) -> AsyncThrowingStream<String, Error> {
        stream(to: request.question, conversation: request.conversation)
    }
}
