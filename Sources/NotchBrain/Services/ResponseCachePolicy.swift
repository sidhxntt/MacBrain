import Foundation

/// Which questions the response cache may answer, and which answers it may
/// keep. Every rule errs towards answering afresh: a cache miss costs one
/// model call, a wrong replay costs a wrong answer.
enum ResponseCachePolicy {
    /// Whether a question may be read from and written to the cache.
    ///
    /// Never for:
    /// - a question with attached context (clipboard, selected text): its
    ///   answer is built from text the key does not hold;
    /// - a follow-up (`isFollowUp`): it is searched together with up to
    ///   `FollowUpResolver.maximumChainLength` earlier questions and carries
    ///   over the chunks the previous answer cited, so it depends on more of
    ///   the conversation than the last 8 messages the key holds. A question
    ///   that stands on its own in a conversation is cached: the model sees at
    ///   most `PromptBudgetPolicy.maximumHistoryMessages` (8) earlier
    ///   messages, all of them in the key;
    /// - a question whose answer depends on the current date
    ///   (`dependsOnCurrentDate(_:)`);
    /// - a file-content request, and the routes that answer from live state
    ///   or directly from the index (`isCacheable(_:)`).
    static func mayUseCache(
        question: String,
        attachedContext: String,
        plan: LocalQueryPlan,
        isFollowUp: Bool
    ) -> Bool {
        guard attachedContext.isEmpty, !isFollowUp else { return false }
        if LocalFileReadTool.isFileContentRequest(question) { return false }
        if dependsOnCurrentDate(question) { return false }
        return isCacheable(plan)
    }

    /// Whether the answer to `question` depends on the current date or time:
    /// replayed on a later day it would be wrong ("what's due tomorrow?").
    ///
    /// A word list for now: a question that names a relative day, week, month
    /// or year, a weekday, or asks for what is upcoming, due, recent or
    /// newest. A false positive ("due to the delay") only costs a cache miss.
    /// This is the one place the cache decides it; switch it to the date
    /// phrase resolver once that exists, keeping the false-positive bias.
    static func dependsOnCurrentDate(_ question: String) -> Bool {
        let words = question.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
        if words.contains(where: dateWords.contains) { return true }
        for (word, next) in zip(words, words.dropFirst())
        where relativeModifiers.contains(word) && relativeUnits.contains(next) {
            return true
        }
        return false
    }

    /// Whether a connector operation's result depends on the current date:
    /// "next event" and "first due reminder" are measured from now, and
    /// "newest" answers which items are the latest ones today.
    ///
    /// The switch is exhaustive on purpose: a new operation (a date range,
    /// say) must be classified here, and any operation that reads the clock
    /// or a date range relative to it returns true.
    static func dependsOnCurrentDate(_ operation: ConnectorQueryOperation) -> Bool {
        switch operation {
        case .nextEvent, .firstDueReminder, .newest:
            return true
        case .count, .oldest:
            return false
        }
    }

    /// Whether an answer may be kept for replay. Only a complete model answer
    /// is: never one that ended in a fallback (the raw evidence shown in
    /// place of an uncited answer), a "not found" reply, an answer the model
    /// was cut off in, or a transient failure message. An answer that ended
    /// in an error never reaches this check: the stream threw.
    ///
    /// Recognised by the fixed texts those terminals produce;
    /// `ResponseCachePolicyTests` drives each terminal through
    /// `StreamingChatResponder`, so a changed text fails a test.
    static func mayStore(_ answer: String) -> Bool {
        let normalized = answer.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }
        return !unreusableMarkers.contains { normalized.contains($0) }
    }

    /// Whether a route's answers may be cached at all.
    private static func isCacheable(_ plan: LocalQueryPlan) -> Bool {
        switch plan {
        case .system, .restricted, .connectorCapability:
            return false
        case .connector(let operation, _):
            // Connector answers are rendered straight from the index without
            // a model call, so none is cached. Should that change, the ones
            // measured from now still must not be.
            return cachesConnectorAnswers && !dependsOnCurrentDate(operation)
        case .evidenceSearch, .casual:
            return true
        }
    }

    private static let cachesConnectorAnswers = false

    private static let dateWords: Set<String> = [
        "today", "todays", "tonight", "tomorrow", "tomorrows", "yesterday", "yesterdays",
        "now", "currently", "soon", "ago", "upcoming", "due", "overdue",
        "recent", "recently", "latest", "newest", "weekend",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "mondays", "tuesdays", "wednesdays", "thursdays", "fridays", "saturdays", "sundays",
    ]

    /// "this week", "next event", "last month", "past year", …
    private static let relativeModifiers: Set<String> = ["this", "next", "last", "past", "coming"]

    private static let relativeUnits: Set<String> = [
        "day", "days", "week", "weeks", "month", "months", "year", "years",
        "morning", "afternoon", "evening", "night",
        "event", "events", "meeting", "meetings", "appointment", "appointments",
        "reminder", "reminders", "deadline", "deadlines", "call", "trip", "flight",
    ]

    /// Lowercased texts of the answers `mayStore(_:)` refuses.
    private static let unreusableMarkers: [String] = [
        // Ollama or the model unavailable, or too slow.
        "i couldn't complete that local response",
        "check ollama in settings",
        "didn't respond in time",
        // Nothing found: a scoped search with no evidence, the model's
        // "not found" reply, no sources at all.
        "i couldn't find matching material",
        "i couldn't find the answer to that in",
        "i don't have matching local source material",
        // The raw evidence shown in place of a model answer.
        "here is the matching local evidence:",
        "i found matching local evidence:",
        "i found relevant local material, but i couldn't verify",
        // An answer the model stopped at its length limit.
        StreamingChatResponder.cutAnswerNote
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
    ]
}
