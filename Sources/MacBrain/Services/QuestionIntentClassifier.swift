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

/// What the classifier is shown for one question: its words, and the
/// question it continues. Nothing of the user's items reaches it.
struct QuestionIntentInput: Equatable, Sendable {
    let question: String
    /// The previous user question when this one continues it; `nil`
    /// otherwise.
    let previousQuestion: String?

    init(question: String, previousQuestion: String? = nil) {
        self.question = question
        self.previousQuestion = previousQuestion
    }
}

/// Labels a question personal or general for the relevance gate, in front
/// of its word rules (`StreamingChatResponder`).
protocol QuestionIntentClassifying: Sendable {
    /// `nil` when the classifier could not say: an error, a timeout or an
    /// unreadable reply. The caller then falls back to the rule gate.
    func classify(_ input: QuestionIntentInput, model: String) async -> QuestionIntent?

    /// Whether a record is about the thing of the user's that a question
    /// asks for, under any name (`AbsentThingCheck`). `nil` when it could
    /// not say; the answer then stands.
    func isAbout(_ input: RecordMatchInput, model: String) async -> Bool?
}

extension QuestionIntentClassifying {
    func isAbout(_ input: RecordMatchInput, model: String) async -> Bool? { nil }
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

    /// One word is enough: "PERSONAL" or "GENERAL", "yes" or "no".
    static let options = OllamaChatOptions(
        temperature: 0,
        numContext: OllamaChatOptions.macBrainDefaults.numContext,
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
    /// Measures `timeout`.
    let clock: any SyncClock

    init(
        client: OllamaClient = OllamaClient(),
        timeout: Duration = Self.defaultTimeout,
        clock: any SyncClock = ContinuousSyncClock()
    ) {
        self.client = client
        self.timeout = timeout
        self.clock = clock
    }

    /// The messages sent for `input`: the fixed instructions, then the
    /// previous question and the question.
    static func messages(for input: QuestionIntentInput) -> [InferenceChatMessage] {
        var user = ""
        if let previous = input.previousQuestion, !previous.isEmpty {
            user += "Previous question in this chat: \(previous)\n"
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

    /// The one message sent for `input`. The record is data the reply can
    /// only be a yes or a no about.
    ///
    /// Two wordings, because each is right where the other fails (invented
    /// pairs: 45 of 49 right records kept, 46 of 47 others refused, against
    /// 48 and 34 for the lenient one alone). A record that shares one word
    /// with the thing ("Class cancelled today" for a pottery class) is the
    /// likely impostor and must point to the thing itself; one that shares
    /// none ("Salon 4pm" for a haircut) can only be known by its meaning.
    static func messages(for input: RecordMatchInput) -> [InferenceChatMessage] {
        let record = "Kind: \(input.kind)\nTitle: \(input.title)\nText: \(input.text)"
        let content = input.sharesAWord
            ? """
            Record from a person's own data:
            \(record)

            The person is looking for their \(input.thing). Does something in the record point to \(input.thing), by that \
            name or another one, rather than to a different kind of event or thing? Reply with yes or no only.
            """
            : """
            A user asked: "When is my \(input.thing)?"
            A record from their own data:
            \(record)

            Is this record about the user's own \(input.thing)? It may use another name for it. A record that only shares \
            a word with it, or does not show what it is about, is not. Reply with yes or no only.
            """
        return [InferenceChatMessage(role: .user, content: content)]
    }

    /// The yes or no a reply starts with.
    static func isYes(_ reply: String) -> Bool? {
        switch SourceVocabulary.normalize(reply).tokens.first {
        case "yes": true
        case "no": false
        default: nil
        }
    }

    func isAbout(_ input: RecordMatchInput, model: String) async -> Bool? {
        let startedAt = ContinuousClock.now
        let answer = await reply(to: Self.messages(for: input), model: model).flatMap(Self.isYes)
        // The verdict and the time only: never the record or the question.
        Self.logger.info(
            "stage=record-match outcome=\(answer.map { $0 ? "yes" : "no" } ?? "unavailable", privacy: .public) duration=\(String(describing: startedAt.duration(to: .now)), privacy: .public)"
        )
        return answer
    }

    func classify(_ input: QuestionIntentInput, model: String) async -> QuestionIntent? {
        let startedAt = ContinuousClock.now
        let intent = await reply(to: Self.messages(for: input), model: model).flatMap(Self.intent(inReply:))
        // The label and the time only: never the question.
        Self.logger.info(
            "stage=intent outcome=\(intent?.rawValue ?? "unavailable", privacy: .public) duration=\(String(describing: startedAt.duration(to: .now)), privacy: .public)"
        )
        return intent
    }

    /// The model's reply, or `nil` when it failed or came too late.
    private func reply(to messages: [InferenceChatMessage], model: String) async -> String? {
        let client = client
        let timeout = timeout
        let clock = clock
        let deadline = clock.now() + timeout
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
            try? await clock.sleep(until: deadline)
            await race.resolve(nil)
        }
        let reply = await race.wait()
        request.cancel()
        watchdog.cancel()
        return reply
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
