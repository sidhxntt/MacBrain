import Foundation

struct LocalQueryPlanner: Sendable {
    private let followUps = FollowUpResolver()
    /// Routes structured questions to typed operations. Its date resolver's
    /// clock and zone fix what "Friday" or "last week" mean.
    private let structuredRouter: StructuredQueryRouter

    init(dateResolver: DatePhraseResolver = DatePhraseResolver()) {
        structuredRouter = StructuredQueryRouter(dateResolver: dateResolver)
    }

    func plan(
        prompt: String,
        records: [ConnectorRecord],
        conversation: [ChatMessage]
    ) -> LocalQueryPlan {
        if let response = PrivacyPromptPolicy.response(for: prompt) {
            return .restricted(response: response)
        }

        let normalized = SourceVocabulary.normalize(prompt)
        if Self.casualPrompts.contains(normalized.text) || SmallTalkReply.reply(to: prompt) != nil
            || Self.asksAboutTheAssistant(normalized) {
            return .casual
        }
        // "And on 3 May?", "And reminders?" after a typed question: the
        // same operation with the new date or noun.
        if let question = TypedFollowUp(dates: structuredRouter.dateResolver)
            .question(for: prompt, conversation: conversation),
           case .connector(let operation, let scope) = plan(prompt: question, records: records, conversation: []) {
            return .connector(operation, scope: scope)
        }
        if let systemPlan = systemPlan(for: normalized) {
            return .system(systemPlan)
        }

        var scope = SourceVocabulary(records: records).scope(in: prompt)
        if scope == nil {
            scope = SourceVocabulary.firstPersonCountScope(in: normalized)
        }
        if isConnectorCapabilityQuestion(normalized), let scope {
            return .connectorCapability(scope: scope)
        }
        let isPublicConcept = isPublicSourceConcept(normalized)
        // "What's due tomorrow?" and "What's the latest email?" open like a
        // definition but ask for records: a date phrase or a recency word
        // follows the opener. Only a real definition ("What is a meeting?")
        // keeps a connector noun from routing.
        let definesConcept = isPublicConcept && !asksForRecords(prompt: prompt, normalized)
        // A date, person, status or folder filter on one connector is a typed
        // operation. Its scope stays the one the question named, so the
        // operation knows whether a noun ("meetings") or the user chose it.
        if let structured = structuredRouter.route(
            prompt: prompt,
            normalized: normalized,
            explicitScope: scope,
            isPublicConcept: definesConcept
        ) {
            return .connector(.structured(structured), scope: scope)
        }
        // "my next meeting", "the latest email": a personal noun is enough
        // scope for the single-purpose operations.
        let nounScope = scope == nil && !definesConcept
            ? StructuredQueryRouter.personalNounScope(in: normalized)
            : nil
        // A count bounded by a date the typed operations could not take
        // ("how many photos of the beach on 3 March") is never answered
        // with the undated index count: evidence search answers it. Neither
        // is one about a topic ("how many notes about sailing").
        let countsWholeSource = WholeSourceCount(vocabulary: SourceVocabulary(records: records), kinds: scope ?? [])
            .isAsked(by: prompt)
        let datedCount = structuredRouter.dateResolver.bestMatch(in: prompt, preferring: .past) != nil
        if let operation = connectorOperation(
            for: normalized, scope: scope, nounScope: nounScope, allowsIndexCount: !datedCount && countsWholeSource
        ) {
            return .connector(operation, scope: scope ?? (operation == .count ? nil : nounScope))
        }
        // A general-knowledge form that named a source ("What is Apple Mail?")
        // had its scope cleared on purpose; it never gets one back.
        let clearedNamedSource = isPublicConcept && scope != nil
        if isPublicConcept {
            scope = nil
        }
        if explicitlyDisablesLocalSources(normalized) {
            return .casual
        }

        // A follow-up that names no source keeps the source of the question it
        // continues: "when did she send it?" after a question about my mail
        // still searches mail only, and so do "What is it?" and "How does it
        // work?", which only point back. A general-knowledge question is not
        // a follow-up at all (`FollowUpResolver`), so it inherits nothing.
        if scope == nil, !clearedNamedSource,
           let followUp = followUp(prompt: prompt, conversation: conversation) {
            let vocabulary = SourceVocabulary(records: records)
            scope = followUp.earlierQuestions.reversed().lazy
                .compactMap { vocabulary.scope(in: $0) }
                .first
        }

        // Follow-ups and ordinary content questions share the same
        // lexical-first evidence path. Acceptance later decides whether local
        // evidence is strong enough to influence the answer.
        return .evidenceSearch(scope: scope)
    }

    /// The user's events a question asks about, by name: "Which pier does my
    /// next ferry sail from?", "Do I have any concerts in May?". They lead
    /// the evidence; they never end the search, because a note, a mail or a
    /// chat may name an earlier or another one.
    func eventsAsked(in prompt: String) -> EventQuery? {
        let normalized = SourceVocabulary.normalize(prompt)
        if let query = structuredRouter.eventLookup(prompt: prompt, normalized: normalized) { return query }
        return structuredRouter.nextEventTopic(in: normalized).map {
            EventQuery(
                range: .upcoming(now: structuredRouter.dateResolver.currentDate, timeZone: structuredRouter.dateResolver.timeZone),
                topic: $0, order: .oldestFirst, limit: 1
            )
        }
    }

    /// A follow-up that only gives another date ("And on the 9th?") as the
    /// question it continues, with that date; `nil` for any other prompt.
    func redatedQuestion(_ prompt: String, conversation: [ChatMessage]) -> String? {
        TypedFollowUp(dates: structuredRouter.dateResolver).redatedQuestion(for: prompt, conversation: conversation)
    }

    /// The conversation context a follow-up is retrieved with, or `nil` when
    /// `prompt` stands on its own. Retrieval runs afresh in both cases.
    func followUp(
        prompt: String,
        conversation: [ChatMessage]
    ) -> FollowUpContext? {
        followUps.resolve(question: prompt, conversation: conversation)
    }

    private func connectorOperation(
        for prompt: NormalizedSourcePrompt,
        scope explicitScope: Set<SourceConnectorKind>?,
        nounScope: Set<SourceConnectorKind>?,
        allowsIndexCount: Bool
    ) -> ConnectorQueryOperation? {
        let hasCountIntent = prompt.containsAnyPhrase([
            "how many", "total number", "number of", "count", "item count"
        ])
        if hasCountIntent {
            guard allowsIndexCount else { return nil }
            if explicitScope != nil || prompt.containsAnyPhrase(["connected sources", "indexed items"]) {
                return .count
            }
        }
        let scope = explicitScope ?? nounScope
        if scope?.contains(.calendar) == true,
           prompt.containsAnyPhrase([
               "next event", "next calendar event", "next meeting", "next calendar meeting",
               "upcoming event", "upcoming calendar event", "upcoming meeting", "next appointment",
               "upcoming appointment"
           ]) {
            return .nextEvent
        }
        if scope?.contains(.reminders) == true,
           prompt.containsAnyPhrase(["first due", "next reminder", "due reminder", "earliest reminder"]) {
            return .firstDueReminder
        }
        if scope != nil, prompt.containsAnyPhrase(["newest", "latest", "most recent"]) {
            return .newest(limit: requestedLimit(in: prompt) ?? 1)
        }
        if scope != nil, prompt.containsAnyPhrase(["oldest", "earliest", "first added"]) {
            return .oldest(limit: requestedLimit(in: prompt) ?? 1)
        }
        return nil
    }

    private func requestedLimit(in prompt: NormalizedSourcePrompt) -> Int? {
        prompt.tokens.compactMap(Int.init).first.map { min(max($0, 1), 20) }
    }

    private func systemPlan(for prompt: NormalizedSourcePrompt) -> SystemQueryPlan? {
        let personalSignal = prompt.containsAnyPhrase([
            "my mac", "this mac", "on my mac", "mac s", "installed", "right now",
            "currently", "current system", "system overview", "system specifications",
            "who am i", "tell me who i am"
        ])
        let quantitativeSignal = prompt.containsAnyPhrase([
            "how much ram", "how much memory", "how much storage", "how much disk",
            "ram usage", "current ram", "memory usage", "swap usage", "disk space",
            "storage space", "cpu load",
            "mac uptime", "battery status", "network interfaces", "macos version",
            "what mac model", "which mac model", "apps are running", "applications are running",
            "been running", "running since", "last boot", "application is active", "app is active",
            "swap is used", "swap is in use", "swap am i using"
        ])
        guard personalSignal || quantitativeSignal else { return nil }

        var domains = Set<SystemQueryDomain>()
        if prompt.containsAnyPhrase(["who am i", "computer name", "mac model", "hardware model"]) {
            domains.insert(.identity)
        }
        if prompt.containsAnyPhrase(["specification", "specifications", "specs", "system overview", "about this mac"]) {
            domains.insert(.specifications)
        }
        if prompt.containsAnyPhrase(["ram", "memory", "swap"]) {
            domains.insert(.memory)
        }
        if prompt.containsAnyPhrase(["cpu", "processor", "chip", "cores"]) {
            domains.insert(.processor)
        }
        if prompt.containsAnyPhrase(["storage", "disk", "volume", "space available", "free space"]) {
            domains.insert(.storage)
        }
        if prompt.containsAnyPhrase(["macos", "operating system", "os version"]) {
            domains.insert(.operatingSystem)
        }
        if prompt.containsAnyPhrase(["battery", "charging", "power"]) {
            domains.insert(.power)
        }
        if prompt.containsAnyPhrase(["running apps", "apps are running", "applications", "active app", "application is active"]) {
            domains.insert(.applications)
        }
        if prompt.containsAnyPhrase(["network", "interfaces", "wifi", "wi fi"]) {
            domains.insert(.network)
        }
        if prompt.containsAnyPhrase([
            "uptime", "boot time", "started up", "been running", "running since", "last boot"
        ]) {
            domains.insert(.uptime)
        }
        if prompt.containsAnyPhrase(["display", "displays", "monitor", "screen resolution"]) {
            domains.insert(.displays)
        }

        if domains.contains(.specifications) {
            if prompt.containsAnyPhrase(["ram", "memory"]) { domains.insert(.memory) }
            if prompt.containsAnyPhrase(["processor", "cpu", "chip"]) { domains.insert(.processor) }
            if prompt.containsAnyPhrase(["storage", "disk"]) { domains.insert(.storage) }
            if prompt.containsAnyPhrase(["macos", "operating system"]) { domains.insert(.operatingSystem) }
        }
        guard !domains.isEmpty else { return nil }
        return SystemQueryPlan(
            domains: domains,
            responseStyle: domains.count > 1 || domains.contains(.specifications)
                ? .synthesizedOverview
                : .direct
        )
    }

    private func isConnectorCapabilityQuestion(_ prompt: NormalizedSourcePrompt) -> Bool {
        guard prompt.text.hasPrefix("can you read")
                || prompt.text.hasPrefix("can you access")
                || prompt.text.hasPrefix("do you have access")
                || prompt.text.hasPrefix("are my")
                || prompt.text.hasPrefix("is my") else {
            return false
        }
        return !prompt.containsAnyPhrase([
            "search", "find", "summarize", "show", "about", "tell me about", "what", "who",
            "when", "where", "why", "how"
        ])
    }

    private func explicitlyDisablesLocalSources(_ prompt: NormalizedSourcePrompt) -> Bool {
        prompt.containsAnyPhrase([
            "ignore local sources", "without local sources", "do not use local sources",
            "don t use local sources", "use no local sources"
        ])
    }

    /// The words after a definition opener ask for records, not a concept:
    /// a date phrase ("What's due tomorrow?", "What are this week's
    /// meetings?") or a recency or definite word right after the opener
    /// ("What's the latest email?", "What is the next meeting?").
    private func asksForRecords(prompt: String, _ normalized: NormalizedSourcePrompt) -> Bool {
        if structuredRouter.dateResolver.bestMatch(in: prompt) != nil { return true }
        let stripped = QuestionForm.strippingLeadIns(normalized.tokens)
        guard let opener = EvidenceAcceptancePolicy.publicKnowledgeOpener(in: stripped.joined(separator: " ")) else {
            return false
        }
        let body = stripped.dropFirst(opener.split(separator: " ").count)
        let words = body.first == "the" ? body.dropFirst() : body
        return words.first.map(Self.recencyWords.contains) ?? false
    }

    private static let recencyWords: Set<String> = [
        "latest", "newest", "last", "next", "recent", "upcoming", "most", "earliest", "oldest", "first",
    ]

    private func isPublicSourceConcept(_ prompt: NormalizedSourcePrompt) -> Bool {
        // "So what is …", "Can you explain …": lead-ins do not hide the form.
        let stripped = QuestionForm.strippingLeadIns(prompt.tokens).joined(separator: " ") + " "
        let publicPrefix = [
            "what is ", "what are ", "who is ", "who are ", "how does", "how do",
            "explain", "define", "teach me", "write code",
            "what s ", "whats ", "what re ", "who s ", "why is ", "why are ", "why does ", "why do ",
        ].contains { stripped.hasPrefix($0) }
        guard publicPrefix else { return false }
        return !prompt.containsAnyPhrase([
            "my", "our", "connected", "local", "indexed", "this repo", "this file",
            "this folder", "search", "find", "according to"
        ])
    }

    /// "That's great, thanks", "Perfect, thank you so much": thanks and
    /// praise with nothing to look up. A question mark keeps it a question.
    static func isAcknowledgement(_ prompt: String, _ normalized: NormalizedSourcePrompt) -> Bool {
        guard !prompt.contains("?"), !normalized.tokens.isEmpty,
              normalized.tokens.count <= 8,
              normalized.tokens.contains(where: acknowledgementWords.contains) else { return false }
        return normalized.tokens.allSatisfy { acknowledgementWords.contains($0) || acknowledgementFillers.contains($0) }
    }

    /// "What can you do?", "Do you send my data to the cloud?": about the
    /// assistant itself, whose answer is in no record.
    private static func asksAboutTheAssistant(_ normalized: NormalizedSourcePrompt) -> Bool {
        let text = normalized.text
        if ["what can you do", "what do you do", "how do you work", "what are you able to do", "how can you help",
            "how can you help me", "what can you help with", "what can you help me with"].contains(text) { return true }
        let aboutData = ["my data", "my information", "my files", "my notes", "my messages", "anything", "data"]
        let handling = ["send", "upload", "share", "store", "keep", "collect", "leave", "sell"]
        return (text.hasPrefix("do you ") || text.hasPrefix("are you ") || text.hasPrefix("does my data ") || text.hasPrefix("is my data "))
            && normalized.containsAnyPhrase(aboutData)
            && (normalized.containsAnyPhrase(handling + ["sending", "uploading", "sharing", "storing", "collecting"]))
            && normalized.containsAnyPhrase(["cloud", "internet", "server", "servers", "online", "anyone", "anywhere", "this mac", "openai", "google", "third parties"])
    }

    private static let acknowledgementWords: Set<String> = [
        "thanks", "thank", "thx", "ty", "great", "perfect", "awesome", "cool", "nice",
        "excellent", "brilliant", "wonderful", "lovely", "fantastic", "amazing", "helpful",
        "appreciate", "appreciated", "cheers", "ok", "okay", "alright", "sounds", "makes",
        "sense", "understood", "noted", "superb", "neat",
    ]

    private static let acknowledgementFillers: Set<String> = [
        "that", "this", "it", "s", "is", "was", "you", "so", "very", "much", "really",
        "a", "lot", "good", "got", "for", "the", "help", "all", "just", "oh", "wow", "and",
        "super", "too", "again", "i", "me", "great", "helps", "helped",
    ]

    private static let casualPrompts: Set<String> = [
        "hello", "hi", "hey", "what s up", "how are you", "how s it going",
        "good morning", "good afternoon", "good evening", "thanks", "thank you",
        "nice to meet you", "okay", "got it", "cool", "whats up", "thx", "ok",
        "hello there", "hey there"
    ]
}
