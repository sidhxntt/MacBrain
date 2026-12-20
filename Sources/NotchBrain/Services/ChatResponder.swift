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

    init(
        question: String,
        attachedContext: String = "",
        conversation: [ChatMessage] = [],
        grounding: AnswerGroundingRecorder? = nil
    ) {
        self.question = question
        self.attachedContext = attachedContext
        self.conversation = conversation
        self.grounding = grounding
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

    /// Chunks the answer cited, in citation order. Empty until the answer
    /// completes, and for answers that cite no indexed chunk.
    var chunkIDs: [UUID] {
        lock.withLock { recorded }
    }

    func record(_ chunkIDs: [UUID]) {
        lock.withLock { recorded = chunkIDs }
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
