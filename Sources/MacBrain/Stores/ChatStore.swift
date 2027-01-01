import Combine
import Foundation

@MainActor
final class ChatStore: ObservableObject {
    private static let streamedRenderInterval: Duration = .milliseconds(33)
    /// How a reply that failed before any text opens (`AnswerState`).
    nonisolated static let failureOpening = "I couldn't complete that local response"

    @Published private(set) var messages: [ChatMessage] = []
    @Published private(set) var openSessions: [ChatSession]
    @Published private(set) var archivedSessions: [ChatSession] = []
    @Published private(set) var pinnedSessionIDs: Set<UUID> = []
    @Published private(set) var activeSessionID: UUID
    @Published private(set) var currentTitle = ChatTitleGenerator.placeholder
    @Published private(set) var welcomeGreeting: String
    @Published var draft = ""
    @Published private(set) var isSending = false
    /// What the pending response is doing while it shows no text; `nil`
    /// when nothing is pending or the responder does not say.
    @Published private(set) var responseActivity: ResponseActivity?

    private let responder: any ChatResponder
    private let greetingProvider: () -> String
    private let sessionRepository: (any ChatSessionPersisting)?
    /// How long a response may go without any progress: text, or activity
    /// the responder reports while it holds its answer back.
    private let responseTimeout: Duration
    /// How long a response may take in all, however steadily it progresses.
    private let maximumResponseDuration: Duration
    /// Measures both limits above and spaces streamed renders and saves.
    private let clock: any SyncClock
    private let contextSafeguards: ContextSafeguards?
    /// Saving writes every chat anew, so nothing is saved before the saved
    /// ones were read: it would delete them.
    private var isWaitingForSavedSessions: Bool
    /// Whether the models are here; no question is sent before.
    private let canAnswer: @MainActor () -> Bool
    /// Contact names, source passages and ratings for the answers shown.
    let answerSupport: AnswerSupportStore
    private var sendingTask: Task<Void, Never>?
    private var sendingTaskID: UUID?
    private var activeResponseID: UUID?
    private var activeAssistantMessageID: UUID?
    private var responseWatchdogTask: Task<Void, Never>?
    private var watchdogResponseID: UUID?
    private var responseDeadlineTask: Task<Void, Never>?
    private var immediatePersistenceTask: Task<Void, Never>?
    private var deferredPersistenceTask: Task<Void, Never>?
    private var ephemeralContextResponseMessageIDs: Set<UUID> = []
    private var activeResponseUsesEphemeralContext = false

    init(
        responder: any ChatResponder = LocalMockChatResponder(),
        greetingProvider: @escaping () -> String = { MacBrainGreeting.random() },
        sessionRepository: (any ChatSessionPersisting)? = nil,
        waitsForSavedSessions: Bool = false,
        canAnswer: @escaping @MainActor () -> Bool = { true },
        contextSafeguards: ContextSafeguards? = nil,
        answerSupport: AnswerSupportStore? = nil,
        responseTimeout: Duration = .seconds(45),
        maximumResponseDuration: Duration = .seconds(180),
        clock: any SyncClock = ContinuousSyncClock()
    ) {
        let initialGreeting = greetingProvider()
        let initialSession = ChatSession(messages: [], greeting: initialGreeting)
        self.responder = responder
        self.greetingProvider = greetingProvider
        self.sessionRepository = sessionRepository
        self.responseTimeout = responseTimeout
        self.maximumResponseDuration = maximumResponseDuration
        self.clock = clock
        self.contextSafeguards = contextSafeguards
        isWaitingForSavedSessions = waitsForSavedSessions
        self.canAnswer = canAnswer
        self.answerSupport = answerSupport ?? AnswerSupportStore()
        self.openSessions = [initialSession]
        self.activeSessionID = initialSession.id
        self.welcomeGreeting = initialGreeting
    }

    func sendDraft() async {
        guard !isSending else { return }

        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }

        draft = ""
        await send(prompt)
    }

    private func send(_ prompt: String, isRetry: Bool = false) async {
        let conversation = messages.filter { !ephemeralContextResponseMessageIDs.contains($0.id) }
        let context = contextSafeguards?.promptContext(for: prompt) ?? ""
        let usesEphemeralContext = contextSafeguards?.visibleChips.contains { $0.kind.expiresAfterRequest } ?? false
        // The question and what the user attached to it travel separately:
        // routing and search use the question, the model sees both.
        let grounding = AnswerGroundingRecorder()
        let responseID = UUID()
        // A grounded answer arrives whole once it is written and checked;
        // until then this activity is what keeps the response alive.
        let activity = ResponseActivityReporter(
            minimumInterval: min(.milliseconds(250), responseTimeout / 4),
            clock: clock
        ) { [weak self] activity in
            Task { @MainActor in self?.noteActivity(activity, for: responseID) }
        }
        let request = ChatRequest(
            question: prompt,
            attachedContext: context,
            conversation: conversation,
            grounding: grounding,
            activity: activity,
            isRetry: isRetry
        )
        messages.append(ChatMessage(role: .user, text: prompt))
        currentTitle = ChatTitleGenerator.refreshed(currentTitle, messages: messages)
        synchronizeCurrentSession()
        activeResponseID = responseID
        activeAssistantMessageID = nil
        activeResponseUsesEphemeralContext = usesEphemeralContext
        isSending = true
        contextSafeguards?.consumeOneTurnAttachments()
        armResponseWatchdog(for: responseID)
        armResponseDeadline(for: responseID)
        defer {
            finishResponseIfActive(responseID)
        }

        var streamedText = ""
        var streamedMessageID: UUID?
        var lastRenderedAt: Duration?
        do {
            for try await token in responder.stream(request) {
                guard activeResponseID == responseID else { return }
                try Task.checkCancellation()
                streamedText.append(token)
                let now = clock.now()
                if lastRenderedAt.map({ now - $0 >= Self.streamedRenderInterval }) ?? true {
                    streamedMessageID = renderStreamedAssistant(
                        streamedText,
                        messageID: streamedMessageID
                    )
                    lastRenderedAt = now
                }
                armResponseWatchdog(for: responseID)
            }
            if activeResponseID == responseID,
               !streamedText.isEmpty,
               streamedMessageID.flatMap({ id in messages.first(where: { $0.id == id })?.text }) != streamedText {
                streamedMessageID = renderStreamedAssistant(
                    streamedText,
                    messageID: streamedMessageID
                )
            }
            attachGroundingMetadata(to: streamedMessageID, grounding: grounding)
        } catch is CancellationError {
            // Preserve already-streamed text; cancellation is an expected local action.
        } catch let error as OllamaClientError where error == .cancelled {
            // Preserve already-streamed text; cancellation is an expected local action.
        } catch {
            if activeResponseID == responseID, streamedText.isEmpty {
                let message = ChatMessage(role: .assistant, text: Self.failureMessage(for: error))
                if activeResponseUsesEphemeralContext {
                    ephemeralContextResponseMessageIDs.insert(message.id)
                }
                messages.append(message)
            }
        }
    }

    /// What the user is told when a response fails before showing any text.
    static func failureMessage(for error: Error) -> String {
        if let error = error as? OllamaClientError, error.isContextOverflow {
            return "That question and the sources it needs were too long for the local model, even after shortening them. Try a narrower question, or start a new chat."
        }
        return "\(failureOpening). Check Ollama in Settings, then try again."
    }

    func startSendingDraft() {
        startSending { await $0.sendDraft() }
    }

    private func startSending(_ send: @escaping @MainActor (ChatStore) async -> Void) {
        guard sendingTask == nil, canAnswer() else { return }
        let taskID = UUID()
        sendingTaskID = taskID
        sendingTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await send(self)
            guard self.sendingTaskID == taskID else { return }
            self.sendingTask = nil
            self.sendingTaskID = nil
        }
    }

    func cancelSending() {
        sendingTask?.cancel()
        sendingTask = nil
        sendingTaskID = nil
        activeResponseID = nil
        activeAssistantMessageID = nil
        activeResponseUsesEphemeralContext = false
        responseWatchdogTask?.cancel()
        responseWatchdogTask = nil
        watchdogResponseID = nil
        responseDeadlineTask?.cancel()
        responseDeadlineTask = nil
        responseActivity = nil
        isSending = false
        synchronizeCurrentSession()
    }

    func clear() {
        cancelSending()
        answerSupport.forget(messages.map(\.id))
        messages.removeAll()
        ephemeralContextResponseMessageIDs.removeAll()
        draft = ""
        synchronizeCurrentSession()
    }

    func retryLastResponse() {
        guard !isSending, sendingTask == nil, canAnswer(),
              let userIndex = messages.lastIndex(where: { $0.role == .user }) else { return }
        // Sending adds the question again; the draft stays as typed.
        let question = messages[userIndex].text
        let removedMessageIDs = messages[userIndex...].map(\.id)
        messages.removeSubrange(userIndex...)
        answerSupport.forget(removedMessageIDs)
        ephemeralContextResponseMessageIDs.subtract(removedMessageIDs)
        synchronizeCurrentSession()
        startSending { await $0.send(question, isRetry: true) }
    }

    func startNewChat() {
        synchronizeCurrentSession()
        let newSession = ChatSession(messages: [], greeting: greetingProvider())
        openSessions.append(newSession)
        activate(newSession)
    }

    func select(_ session: ChatSession) {
        guard session.id != activeSessionID else { return }
        synchronizeCurrentSession()
        activate(session)
    }

    func close(_ session: ChatSession) {
        guard let index = openSessions.firstIndex(where: { $0.id == session.id }) else { return }

        synchronizeCurrentSession()
        let closingSession = openSessions[index]
        openSessions.remove(at: index)
        pinnedSessionIDs.remove(closingSession.id)
        archivedSessions.removeAll { $0.id == closingSession.id }
        archivedSessions.insert(closingSession, at: 0)

        guard closingSession.id == activeSessionID else {
            persistSessions()
            return
        }

        if let nextSession = openSessions[safe: min(index, openSessions.count - 1)] {
            activate(nextSession)
        } else {
            let replacementSession = ChatSession(messages: [], greeting: greetingProvider())
            openSessions = [replacementSession]
            activate(replacementSession)
        }
        persistSessions()
    }

    func delete(_ session: ChatSession) {
        let deletingActiveSession = session.id == activeSessionID
        if deletingActiveSession {
            cancelSending()
            synchronizeCurrentSession()
        }
        let deleted = openSessions.first { $0.id == session.id } ?? session
        answerSupport.forget(deleted.messages.map(\.id))

        guard let index = openSessions.firstIndex(where: { $0.id == session.id }) else {
            archivedSessions.removeAll { $0.id == session.id }
            pinnedSessionIDs.remove(session.id)
            persistSessions()
            return
        }

        openSessions.remove(at: index)
        archivedSessions.removeAll { $0.id == session.id }
        pinnedSessionIDs.remove(session.id)

        if deletingActiveSession {
            if let nextSession = openSessions[safe: min(index, openSessions.count - 1)] {
                activate(nextSession)
            } else {
                let replacementSession = ChatSession(messages: [], greeting: greetingProvider())
                openSessions = [replacementSession]
                activate(replacementSession)
            }
        }
        persistSessions()
    }

    func restore(_ session: ChatSession) {
        archivedSessions.removeAll { $0.id == session.id }
        if let openSession = openSessions.first(where: { $0.id == session.id }) {
            select(openSession)
        } else {
            synchronizeCurrentSession()
            openSessions.append(session)
            activate(session)
        }
    }

    /// Chats last used before `cutoff`. The open one and pinned ones are kept.
    func chats(lastUsedBefore cutoff: Date) -> [ChatSession] {
        (openSessions + archivedSessions).filter {
            $0.updatedAt < cutoff && $0.id != activeSessionID && !pinnedSessionIDs.contains($0.id)
        }
    }

    func deleteChats(lastUsedBefore cutoff: Date) {
        let old = chats(lastUsedBefore: cutoff)
        guard !old.isEmpty else { return }
        let ids = Set(old.map(\.id))
        answerSupport.forget(old.flatMap { $0.messages.map(\.id) })
        openSessions.removeAll { ids.contains($0.id) }
        archivedSessions.removeAll { ids.contains($0.id) }
        persistSessions()
    }

    func clearHistory() {
        answerSupport.forget(archivedSessions.flatMap { $0.messages.map(\.id) })
        archivedSessions.removeAll()
        persistSessions()
    }

    var sidebarSessions: [ChatSession] {
        openSessions.enumerated().sorted { lhs, rhs in
            let lhsIsPinned = pinnedSessionIDs.contains(lhs.element.id)
            let rhsIsPinned = pinnedSessionIDs.contains(rhs.element.id)
            if lhsIsPinned != rhsIsPinned {
                return lhsIsPinned
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    func isPinned(_ session: ChatSession) -> Bool {
        pinnedSessionIDs.contains(session.id)
    }

    func togglePinned(_ session: ChatSession) {
        guard openSessions.contains(where: { $0.id == session.id }) else { return }
        if pinnedSessionIDs.contains(session.id) {
            pinnedSessionIDs.remove(session.id)
        } else {
            pinnedSessionIDs.insert(session.id)
        }
        persistSessions()
    }

    func renameCurrentChat(to proposedTitle: String) {
        guard let session = openSessions.first(where: { $0.id == activeSessionID }) else { return }
        rename(session, to: proposedTitle)
    }

    func rename(_ session: ChatSession, to proposedTitle: String) {
        guard let index = openSessions.firstIndex(where: { $0.id == session.id }) else { return }

        let trimmedTitle = proposedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmedTitle.isEmpty
            ? ChatTitleGenerator.title(for: session.messages) ?? ChatTitleGenerator.placeholder
            : String(trimmedTitle.prefix(64))
        let updatedSession = ChatSession(
            id: session.id,
            title: title,
            messages: session.messages,
            greeting: session.greeting,
            modelIdentifier: session.modelIdentifier,
            updatedAt: .now
        )
        openSessions[index] = updatedSession

        if activeSessionID == session.id {
            currentTitle = title
        }
        persistSessions()
    }

    func restorePersistedSessions() async {
        guard let sessionRepository else { return }
        do {
            let restored = try await sessionRepository.load()
            isWaitingForSavedSessions = false
            guard !restored.open.isEmpty || !restored.archived.isEmpty else { return }

            // A chat begun while the saved ones were loading stays the open one.
            synchronizeCurrentSession()
            let begun = openSessions.filter { !$0.messages.isEmpty }
            openSessions = begun + restored.open.map(Self.titled)
            if openSessions.isEmpty { openSessions = [ChatSession(messages: [], greeting: greetingProvider())] }
            archivedSessions = restored.archived.map(Self.titled)
            pinnedSessionIDs = restored.pinnedSessionIDs
            if begun.contains(where: { $0.id == activeSessionID }) {
                persistSessions()
            } else {
                activate(openSessions[0])
            }
        } catch {
            // Local chat persistence should never prevent the app opening. What
            // could not be read is not written over either.
        }
    }

    /// `session` with a title from its messages where an earlier version
    /// left the placeholder or a greeting. It is written back with the next
    /// change to any chat.
    private static func titled(_ session: ChatSession) -> ChatSession {
        ChatSession(
            id: session.id,
            title: ChatTitleGenerator.refreshed(session.title, messages: session.messages),
            messages: session.messages,
            greeting: session.greeting,
            modelIdentifier: session.modelIdentifier,
            updatedAt: session.updatedAt
        )
    }

    private func activate(_ session: ChatSession) {
        // While the chat left is still the open one: its pending answer must
        // not arrive in `session`.
        cancelSending()
        activeSessionID = session.id
        currentTitle = session.title
        welcomeGreeting = session.greeting
        messages = session.messages
        draft = ""
    }

    private func synchronizeCurrentSession(persisting: Bool = true) {
        guard let index = openSessions.firstIndex(where: { $0.id == activeSessionID }) else { return }
        openSessions[index] = ChatSession(
            id: activeSessionID,
            title: currentTitle,
            messages: messages,
            greeting: welcomeGreeting,
            modelIdentifier: openSessions[index].modelIdentifier
        )
        persistSessions(debounced: !persisting)
    }

    private func armResponseWatchdog(for responseID: UUID) {
        responseWatchdogTask?.cancel()
        watchdogResponseID = responseID
        let clock = clock
        let timeoutAt = clock.now() + responseTimeout
        responseWatchdogTask = Task { [weak self] in
            do {
                try await clock.sleep(until: timeoutAt)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.timeoutResponse(responseID)
        }
    }

    /// Progress without text renews the no-progress timeout; the overall
    /// deadline stands.
    private func noteActivity(_ activity: ResponseActivity, for responseID: UUID) {
        guard activeResponseID == responseID else { return }
        responseActivity = activity
        armResponseWatchdog(for: responseID)
    }

    private func armResponseDeadline(for responseID: UUID) {
        responseDeadlineTask?.cancel()
        let clock = clock
        let deadline = clock.now() + maximumResponseDuration
        responseDeadlineTask = Task { [weak self] in
            do {
                try await clock.sleep(until: deadline)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.timeoutResponse(responseID)
        }
    }

    private func timeoutResponse(_ responseID: UUID) {
        guard activeResponseID == responseID else { return }

        let timeoutMessage = "\(Self.failureOpening) because the local model didn't respond in time. Check Ollama in Settings, then try again."
        if let messageID = activeAssistantMessageID,
           let index = messages.firstIndex(where: { $0.id == messageID }) {
            let message = messages[index]
            messages[index] = ChatMessage(
                id: message.id,
                role: .assistant,
                text: message.text + "\n\n" + timeoutMessage,
                createdAt: message.createdAt,
                groundingSourceIDs: message.groundingSourceIDs,
                groundingChunkIDs: message.groundingChunkIDs,
                usedSourceIDs: message.usedSourceIDs
            )
        } else {
            let message = ChatMessage(role: .assistant, text: timeoutMessage)
            if activeResponseUsesEphemeralContext {
                ephemeralContextResponseMessageIDs.insert(message.id)
            }
            messages.append(message)
        }

        activeResponseID = nil
        activeAssistantMessageID = nil
        activeResponseUsesEphemeralContext = false
        isSending = false
        sendingTask?.cancel()
        sendingTask = nil
        sendingTaskID = nil
        if watchdogResponseID == responseID {
            responseWatchdogTask?.cancel()
            responseWatchdogTask = nil
            watchdogResponseID = nil
        }
        responseDeadlineTask?.cancel()
        responseDeadlineTask = nil
        responseActivity = nil
        synchronizeCurrentSession()
    }

    private func finishResponseIfActive(_ responseID: UUID) {
        guard activeResponseID == responseID else { return }
        activeResponseID = nil
        activeAssistantMessageID = nil
        activeResponseUsesEphemeralContext = false
        isSending = false
        if watchdogResponseID == responseID {
            responseWatchdogTask?.cancel()
            responseWatchdogTask = nil
            watchdogResponseID = nil
        }
        responseDeadlineTask?.cancel()
        responseDeadlineTask = nil
        responseActivity = nil
        synchronizeCurrentSession()
    }

    /// Records what a completed answer cited: the citation IDs listed in its
    /// Sources section and, when it lists any, the index chunks behind them;
    /// and the sources it was read from.
    private func attachGroundingMetadata(to messageID: UUID?, grounding: AnswerGroundingRecorder) {
        guard let messageID,
              let index = messages.firstIndex(where: { $0.id == messageID })
        else { return }

        messages[index] = messages[index].groundedAsAnswer(
            citedChunkIDs: grounding.chunkIDs,
            usedSourceIDs: grounding.sourceIDs
        )
    }

    @discardableResult
    private func renderStreamedAssistant(_ text: String, messageID: UUID?) -> UUID {
        if let messageID,
           let index = messages.firstIndex(where: { $0.id == messageID }) {
            let message = messages[index]
            messages[index] = ChatMessage(
                id: message.id,
                role: .assistant,
                text: text,
                createdAt: message.createdAt,
                groundingSourceIDs: message.groundingSourceIDs,
                groundingChunkIDs: message.groundingChunkIDs,
                usedSourceIDs: message.usedSourceIDs
            )
            synchronizeCurrentSession(persisting: false)
            return messageID
        }

        let message = ChatMessage(role: .assistant, text: text)
        activeAssistantMessageID = message.id
        if activeResponseUsesEphemeralContext {
            ephemeralContextResponseMessageIDs.insert(message.id)
        }
        messages.append(message)
        synchronizeCurrentSession(persisting: false)
        return message.id
    }

    private func persistSessions(debounced: Bool = false) {
        guard let sessionRepository, !isWaitingForSavedSessions else { return }
        let open = openSessions
        let archived = archivedSessions
        let pinned = pinnedSessionIDs

        if debounced {
            deferredPersistenceTask?.cancel()
            let clock = clock
            let persistAt = clock.now() + .milliseconds(350)
            deferredPersistenceTask = Task { [weak self] in
                do {
                    try await clock.sleep(until: persistAt)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self?.enqueueImmediatePersistence(
                    open: open,
                    archived: archived,
                    pinned: pinned,
                    repository: sessionRepository
                )
            }
            return
        }

        deferredPersistenceTask?.cancel()
        deferredPersistenceTask = nil
        enqueueImmediatePersistence(open: open, archived: archived, pinned: pinned, repository: sessionRepository)
    }

    private func enqueueImmediatePersistence(
        open: [ChatSession],
        archived: [ChatSession],
        pinned: Set<UUID>,
        repository: any ChatSessionPersisting
    ) {
        let previousTask = immediatePersistenceTask
        immediatePersistenceTask = Task {
            await previousTask?.value
            try? await repository.replace(open: open, archived: archived, pinnedSessionIDs: pinned)
        }
    }
}

private extension Collection {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
