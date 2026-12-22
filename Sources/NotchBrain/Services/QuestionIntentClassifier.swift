import Foundation
import OSLog

/// Whether a good answer to a question depends on the user's own records.
enum QuestionIntent: String, Equatable, Sendable {
    /// The user's plans, people, messages, schedule, things they wrote or
    /// received: answered only from local evidence.
    case personal
    /// General knowledge, how-to, news, advice: no local evidence.
    case general
}

/// What the classifier is shown for one question. Titles only: no chunk
/// text ever reaches it.
struct QuestionIntentInput: Equatable, Sendable {
    /// At most this many candidate titles.
    static let maximumTitles = 5

    let question: String
    /// The previous user question when this one continues it; `nil`
    /// otherwise.
    let previousQuestion: String?
    /// Titles of the keyword candidates, best first, deduplicated, at most
    /// `maximumTitles`.
    let candidateTitles: [String]

    init(question: String, previousQuestion: String? = nil, candidateTitles: [String] = []) {
        self.question = question
        self.previousQuestion = previousQuestion
        var seen = Set<String>()
        self.candidateTitles = Array(candidateTitles.filter { title in
            !title.isEmpty && seen.insert(title.lowercased()).inserted
        }.prefix(Self.maximumTitles))
    }
}

/// Labels a question personal or general for the relevance gate, in front
/// of its word rules (`StreamingChatResponder`).
protocol QuestionIntentClassifying: Sendable {
    /// `nil` when the classifier could not say: an error, a timeout or an
    /// unreadable reply. The caller then falls back to the rule gate.
    func classify(_ input: QuestionIntentInput, model: String) async -> QuestionIntent?
}

/// Asks the selected local chat model, through `OllamaClient`, for one word.
///
/// The request uses the chat's own context size and keep-alive: Ollama
/// reloads a model whose `num_ctx` changes, which costs seconds on every
/// switch between this request and the answer that follows it (measured
/// with qwen3:8b: 3–6 s per reload, against 0.05 s warm). The prompt is a
/// few hundred tokens, so the window's size costs nothing here.
struct OllamaQuestionIntentClassifier: QuestionIntentClassifying {
    private static let logger = Logger(subsystem: "com.macbrain.app", category: "chat-routing")

    /// Long enough for a warm 8B model (median about 0.3 s, p90 about
    /// 0.5–0.8 s), short enough that a cold or busy model falls back to
    /// the rule gate instead of holding the answer.
    static let defaultTimeout: Duration = .milliseconds(1_500)

    /// One word is enough: "PERSONAL" or "GENERAL".
    static let options = OllamaChatOptions(
        temperature: 0,
        numContext: OllamaChatOptions.notchBrainDefaults.numContext,
        numPredict: 4
    )

    static let systemPrompt = """
    You route questions for a private assistant that can search the user's own notes, mail, messages, \
    calendar, reminders, contacts, files and browser history. Reply PERSONAL if a good answer depends on \
    the user's own records or life: their plans, trips, projects, people they know, things they wrote, \
    sent or received, their schedule, their accounts, or something they mentioned before, even when the \
    question does not say "my". Reply GENERAL if it asks for general knowledge, facts about the world, \
    definitions, how-to steps, prices or news, or advice that does not need their records. Questions may \
    mix Hindi and English. Reply with exactly one word: PERSONAL or GENERAL.
    """

    let client: OllamaClient
    let timeout: Duration

    init(client: OllamaClient = OllamaClient(), timeout: Duration = Self.defaultTimeout) {
        self.client = client
        self.timeout = timeout
    }

    /// The messages sent for `input`: the fixed instructions, then the
    /// previous question, the candidate titles and the question.
    static func messages(for input: QuestionIntentInput) -> [InferenceChatMessage] {
        var user = ""
        if let previous = input.previousQuestion, !previous.isEmpty {
            user += "Previous question in this chat: \(previous)\n"
        }
        if !input.candidateTitles.isEmpty {
            user += "Titles of the user's items that matched some words: "
                + input.candidateTitles.joined(separator: "; ") + "\n"
        }
        user += "Question: \(input.question)"
        return [
            InferenceChatMessage(role: .system, content: systemPrompt),
            InferenceChatMessage(role: .user, content: user),
        ]
    }

    /// The label in a reply, or `nil` when it names neither (or both).
    static func intent(inReply reply: String) -> QuestionIntent? {
        let text = reply.uppercased()
        let personal = text.contains("PERSONAL"), general = text.contains("GENERAL")
        guard personal != general else { return nil }
        return personal ? .personal : .general
    }

    func classify(_ input: QuestionIntentInput, model: String) async -> QuestionIntent? {
        let startedAt = ContinuousClock.now
        let messages = Self.messages(for: input)
        let client = client
        let timeout = timeout
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        // The reply or the timeout, whichever comes first; a late reply is
        // not waited for (a task group would wait for its cancelled child).
        let race = IntentReplyRace()
        let request = Task {
            await race.resolve(try? await client.chatOnce(
                model: model,
                messages: messages,
                options: Self.options,
                timeout: seconds + 1
            ))
        }
        let watchdog = Task {
            try? await Task.sleep(for: timeout)
            await race.resolve(nil)
        }
        let reply = await race.wait()
        request.cancel()
        watchdog.cancel()
        let intent = reply.flatMap(Self.intent(inReply:))
        // The label and the time only: never the question or the titles.
        Self.logger.info(
            "stage=intent outcome=\(intent?.rawValue ?? "unavailable", privacy: .public) duration=\(String(describing: startedAt.duration(to: .now)), privacy: .public)"
        )
        return intent
    }
}

/// The first of a reply and a timeout.
private actor IntentReplyRace {
    private var resolved = false
    private var reply: String?
    private var waiter: CheckedContinuation<String?, Never>?

    func wait() async -> String? {
        if resolved { return reply }
        return await withCheckedContinuation { continuation in
            if resolved {
                continuation.resume(returning: reply)
            } else {
                waiter = continuation
            }
        }
    }

    func resolve(_ value: String?) {
        guard !resolved else { return }
        resolved = true
        reply = value
        waiter?.resume(returning: value)
        waiter = nil
    }
}
