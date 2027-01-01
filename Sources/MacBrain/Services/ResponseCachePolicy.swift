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
    /// A word list for now. A question depends on the date when it
    /// - names a relative day, a weekday or a month (not "may"), or asks
    ///   for what is upcoming, due, recent, latest or newest, or since or
    ///   until when;
    /// - says "next" or "last" before any word ("next meeting", even "next
    ///   steps");
    /// - says this, past or coming before a unit of time or an event, with
    ///   or without a count ("this week", "past 2 weeks", "coming few days");
    /// - says "in" before a count and a unit of time ("in 3 days").
    ///
    /// A false positive ("due to the delay") only costs a cache miss. An
    /// answer that is date-relative although the question is not ("when is
    /// the dentist?" → "tomorrow") is kept from a later day by the local day
    /// in `ResponseCacheKey`.
    ///
    /// This is the one place the cache decides it. `DatePhraseResolver`
    /// decides first (any date phrase it finds, absolute ones included, so
    /// the bias stays towards a miss); the word list catches what it does
    /// not cover ("latest", "recent", "upcoming", "due", "next steps").
    static func dependsOnCurrentDate(_ question: String) -> Bool {
        if !DatePhraseResolver().allMatches(in: question).isEmpty { return true }
        let words = question.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
        for (index, word) in words.enumerated() {
            if dateWords.contains(word) { return true }
            let next = words.dropFirst(index + 1)
            if openEndedModifiers.contains(word), !next.isEmpty { return true }
            // An optional count between the modifier and the unit.
            let unit = next.first.map(isCount) == true ? next.dropFirst().first : next.first
            if relativeModifiers.contains(word), let unit, relativeUnits.contains(unit) { return true }
            if word == "in", next.first.map(isCount) == true,
               let unit = next.dropFirst().first, timeUnits.contains(unit) {
                return true
            }
        }
        return false
    }

    private static func isCount(_ word: String) -> Bool {
        word.allSatisfy(\.isNumber) || countWords.contains(word)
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
        case .structured:
            // Date ranges, "overdue" and "upcoming" are measured from today.
            return true
        case .count, .oldest:
            return false
        }
    }

    /// Whether an answer may be kept for replay. Only a complete model answer
    /// is: never one that ended in a fallback (the closest sources listed in
    /// place of an uncited answer), a "not found" reply, an answer the model
    /// was cut off in, or a transient failure message. An answer that ended
    /// in an error never reaches this check: the stream threw.
    ///
    /// Recognised by the fixed texts those terminals produce, referenced
    /// from where they are defined; `ResponseCachePolicyTests` also drives
    /// each terminal through `StreamingChatResponder`.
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
        "now", "currently", "soon", "ago", "lately", "since", "until", "till",
        "upcoming", "due", "overdue", "recent", "recently", "latest", "newest", "weekend",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "mondays", "tuesdays", "wednesdays", "thursdays", "fridays", "saturdays", "sundays",
        // Not "may": it is far more often the verb.
        "january", "february", "march", "april", "june", "july",
        "august", "september", "october", "november", "december",
    ]

    /// "next …" and "last …" before any word.
    private static let openEndedModifiers: Set<String> = ["next", "last"]

    /// "this week", "past 2 weeks", "coming few days", …
    private static let relativeModifiers: Set<String> = ["this", "past", "coming"]

    private static let timeUnits: Set<String> = [
        "minute", "minutes", "hour", "hours", "day", "days", "week", "weeks",
        "month", "months", "year", "years",
    ]

    private static let relativeUnits: Set<String> = timeUnits.union([
        "morning", "afternoon", "evening", "night", "weekend",
        "event", "events", "meeting", "meetings", "appointment", "appointments",
        "reminder", "reminders", "deadline", "deadlines", "call", "trip", "flight",
    ])

    private static let countWords: Set<String> = [
        "a", "an", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "eleven", "twelve", "few", "couple", "several",
    ]

    /// Lowercased texts of the answers `mayStore(_:)` refuses, taken from
    /// the constants that produce them.
    ///
    /// TODO: replace with the typed terminal outcome once Task 8 has merged
    /// (Task 4 review, fix round 1, finding 2).
    private static let unreusableMarkers: [String] = ([
        // Ollama or the model unavailable.
        StreamingChatResponder.providerUnavailableMessage,
        AnswerFallback.modelUnavailableSentence,
        // Nothing found: a scoped search with no evidence, the model's
        // "not found" reply, no sources at all.
        // Also while meaning-based search is still being prepared: neither
        // reply may be replayed once indexing finishes.
        StreamingChatResponder.scopedNoEvidenceMessage,
        StreamingChatResponder.scopedNoEvidenceWhileIndexingMessage,
        // The same reply naming the sources ("… in Apple Notes.").
        StreamingChatResponder.scopedNoEvidenceOpening,
        StreamingChatResponder.personalQuestionWhileIndexingMessage,
        // A lookup about the user that nothing matched: the item may be
        // indexed later.
        StreamingChatResponder.personalQuestionNotFoundMessage,
        NotFoundSentinel.replyOpening,
        LocalKnowledgeResponder.noSourcesMessage,
        // The closest sources given in place of a model answer, and the
        // excerpts earlier versions printed.
        StreamingChatResponder.evidenceFallbackOpening,
        // An answer the model stopped at its length limit.
        StreamingChatResponder.cutAnswerNote,
    ] + AnswerFallback.legacyExcerptOpenings + PrivacyPromptPolicy.refusals // Refusals, answered before the cache is consulted.
    ).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
}
