import Combine
import XCTest
@testable import MacBrain

@MainActor
final class ChatStoreTests: XCTestCase {
    func testWhitespaceDraftDoesNotSend() async {
        let responder = RecordingResponder()
        let store = ChatStore(responder: responder)
        store.draft = "   \n"

        await store.sendDraft()

        XCTAssertTrue(store.messages.isEmpty)
        XCTAssertFalse(store.isSending)
        XCTAssertNil(responder.lastPrompt)
    }

    func testSendAppendsUserThenAssistantResponse() async {
        let store = ChatStore(responder: ImmediateResponder(reply: "Local answer"))
        store.draft = "What did I work on?"

        await store.sendDraft()

        XCTAssertEqual(store.messages.map(\.role), [.user, .assistant])
        XCTAssertEqual(store.messages[0].text, "What did I work on?")
        XCTAssertEqual(store.messages[1].text, "Local answer")
        XCTAssertFalse(store.isSending)
    }

    func testCompletedGroundedResponseRecordsCitationIDsForNextTurn() async {
        let grounded = "Decision is local-first [S1].\n\n### Sources\n- [S1](file:///tmp/decision.md) Decision record"
        let responder = ConversationRecordingResponder(replies: [grounded, "Follow-up"])
        let store = ChatStore(responder: responder)

        store.draft = "What did the team decide?"
        await store.sendDraft()
        store.draft = "When?"
        await store.sendDraft()

        XCTAssertEqual(store.messages[1].groundingSourceIDs, ["S1"])
        XCTAssertEqual(responder.requests[1].conversation.last?.groundingSourceIDs, ["S1"])
    }

    func testSendingConsumesOneTurnContextWithoutShowingItAsUserMessage() async {
        let safeguards = ContextSafeguards()
        safeguards.enable(.clipboard, value: "private clipboard")
        let responder = RecordingResponder()
        let store = ChatStore(responder: responder, contextSafeguards: safeguards)
        store.draft = "Summarize this"

        await store.sendDraft()

        XCTAssertEqual(store.messages.first?.text, "Summarize this")
        XCTAssertEqual(responder.lastPrompt, "Summarize this", "The question travels without the context.")
        XCTAssertTrue(responder.lastAttachedContext?.contains("private clipboard") == true)
        XCTAssertTrue(safeguards.visibleChips.isEmpty)
    }

    func testCompletedGroundedResponseRecordsCitedChunkIDsForNextTurn() async {
        let cited = [UUID(), UUID()]
        let grounded = "Decision is local-first [S1].\n\n### Sources\n- [S1](file:///tmp/decision.md) Decision record"
        let responder = ConversationRecordingResponder(
            replies: [grounded, "Follow-up", "No sources here"],
            citedChunkIDs: [cited, [], [UUID()]]
        )
        let store = ChatStore(responder: responder)

        for draft in ["What did the team decide?", "When?", "Thanks"] {
            store.draft = draft
            await store.sendDraft()
        }

        XCTAssertEqual(store.messages[1].groundingChunkIDs, cited)
        XCTAssertEqual(responder.requests[1].conversation.last?.groundingChunkIDs, cited)
        XCTAssertEqual(store.messages[3].groundingChunkIDs, [])
        XCTAssertEqual(
            store.messages[5].groundingChunkIDs,
            [],
            "Chunks are kept only for an answer that lists its sources."
        )
    }

    func testClipboardDerivedReplyIsNotIncludedInTheNextRequestHistory() async {
        let safeguards = ContextSafeguards()
        safeguards.enable(.clipboard, value: "AURORA-PRIVATE-SECRET")
        let responder = ConversationRecordingResponder(replies: [
            "The clipboard contains AURORA-PRIVATE-SECRET.",
            "A fresh answer."
        ])
        let store = ChatStore(responder: responder, contextSafeguards: safeguards)

        store.draft = "Summarize the clipboard"
        await store.sendDraft()
        store.draft = "What is the weather?"
        await store.sendDraft()

        XCTAssertEqual(responder.requests[0].prompt, "Summarize the clipboard")
        XCTAssertTrue(responder.requests[0].attachedContext.contains("AURORA-PRIVATE-SECRET"))
        XCTAssertEqual(responder.requests[1].attachedContext, "", "One-turn context is not attached again.")
        XCTAssertFalse(responder.requests[1].conversation.contains { $0.text.contains("AURORA-PRIVATE-SECRET") })
    }

    func testSecondSendIsIgnoredWhileFirstResponseIsPending() async {
        let started = expectation(description: "First response started")
        let responder = DelayedResponder(onStart: { started.fulfill() })
        let store = ChatStore(responder: responder)
        store.draft = "First"
        let firstSend = Task { await store.sendDraft() }
        await fulfillment(of: [started], timeout: 300)

        store.draft = "Second"
        await store.sendDraft()
        responder.finish()
        await firstSend.value

        XCTAssertEqual(store.messages.map(\.text), ["First", "Reply to First"])
    }

    func testClearResetsConversationAndDraft() async {
        let store = ChatStore(responder: ImmediateResponder(reply: "Reply"))
        store.draft = "Hello"
        await store.sendDraft()
        store.draft = "Unsent"

        store.clear()

        XCTAssertTrue(store.messages.isEmpty)
        XCTAssertEqual(store.draft, "")
        XCTAssertFalse(store.isSending)
    }

    func testNewChatCreatesAnAdditionalOpenSession() async {
        let store = ChatStore(responder: ImmediateResponder(reply: "Reply"))
        store.draft = "Previous conversation"
        await store.sendDraft()

        store.startNewChat()

        XCTAssertTrue(store.messages.isEmpty)
        XCTAssertEqual(store.openSessions.count, 2)
        XCTAssertTrue(store.archivedSessions.isEmpty)
    }

    func testSelectingChatRestoresItsConversation() async {
        let store = ChatStore(responder: ImmediateResponder(reply: "Reply"))
        store.draft = "First chat"
        await store.sendDraft()
        store.renameCurrentChat(to: "First chat")
        store.startNewChat()
        let firstSession = try! XCTUnwrap(store.openSessions.first)
        store.draft = "Second chat"
        await store.sendDraft()
        store.renameCurrentChat(to: "Second chat")

        store.select(firstSession)

        XCTAssertEqual(store.currentTitle, "First chat")
        XCTAssertEqual(store.messages.map(\.text), ["First chat", "Reply"])
    }

    func testLeavingAChatDropsItsPendingAnswerAndTheNextQuestionIsSent() async throws {
        let leaving: [(String, (ChatStore) -> Void)] = [
            ("new chat", { $0.startNewChat() }),
            ("other chat", { $0.select($0.openSessions[0]) }),
            ("closed tab", { store in store.close(store.openSessions.first { $0.id == store.activeSessionID }!) }),
        ]
        for (name, leave) in leaving {
            let responder = ScriptedResponder()
            let store = ChatStore(responder: responder)
            store.startNewChat()
            let asked = store.activeSessionID
            store.draft = "Question in A"
            store.startSendingDraft()
            try await eventually("the first question to be asked") { responder.hasStarted }

            leave(store)
            XCTAssertFalse(store.isSending, name)
            try await eventually("the pending answer to be dropped") { responder.hasEnded }
            store.draft = "Question in B"
            store.startSendingDraft()
            try await eventually("the second question to be asked") { responder.requestCount == 2 }
            responder.yield("Answer to B")
            responder.finish()
            try await eventually("the second answer") { !store.isSending }

            XCTAssertEqual(store.messages.map(\.text), ["Question in B", "Answer to B"], name)
            let left = try XCTUnwrap((store.openSessions + store.archivedSessions).first { $0.id == asked })
            XCTAssertEqual(left.messages.map(\.text), ["Question in A"], name)
        }
    }

    func testRetryAsksTheQuestionOnceMoreAndKeepsTheDraft() async throws {
        let responder = ConversationRecordingResponder(replies: ["First answer", "Second answer", "Third answer"])
        let store = ChatStore(responder: responder)
        store.draft = "One question"
        await store.sendDraft()
        store.draft = "half a next quest"

        for answer in ["Second answer", "Third answer"] {
            store.retryLastResponse()
            try await eventually("the new answer") { !store.isSending && store.messages.last?.text == answer }
            XCTAssertEqual(store.messages.map(\.text), ["One question", answer])
            XCTAssertEqual(store.draft, "half a next quest")
        }
        XCTAssertEqual(responder.requests.map(\.prompt), Array(repeating: "One question", count: 3))
        XCTAssertEqual(responder.requests.map(\.isRetry), [false, true, true])
        XCTAssertTrue(responder.requests.allSatisfy(\.conversation.isEmpty))
        XCTAssertEqual(store.openSessions.first?.messages.map(\.text), ["One question", "Third answer"])
    }

    func testRenamePersistsWhenSwitchingSessions() async {
        let store = ChatStore(responder: ImmediateResponder(reply: "Reply"))
        store.renameCurrentChat(to: "Research")
        store.startNewChat()

        XCTAssertEqual(store.currentTitle, "New chat")
        let research = try! XCTUnwrap(store.openSessions.first)
        store.select(research)

        XCTAssertEqual(store.currentTitle, "Research")
    }

    func testRenamingRecentChatUpdatesThatSessionWithoutChangingActiveChat() {
        let store = ChatStore()
        store.renameCurrentChat(to: "Active")
        store.startNewChat()
        let recentSession = try! XCTUnwrap(store.openSessions.first)

        store.rename(recentSession, to: "Renamed recent")

        XCTAssertEqual(store.openSessions.first?.title, "Renamed recent")
        XCTAssertNotEqual(store.activeSessionID, recentSession.id)
        XCTAssertEqual(store.currentTitle, "New chat")
    }

    func testNewChatCreatesSessionEvenWhenCurrentChatIsEmpty() {
        let store = ChatStore()

        store.startNewChat()

        XCTAssertEqual(store.openSessions.count, 2)
        XCTAssertTrue(store.archivedSessions.isEmpty)
    }

    func testPinningChatMovesItToBeginningOfSidebarList() {
        let store = ChatStore()
        let first = try! XCTUnwrap(store.openSessions.first)
        store.startNewChat()
        let second = try! XCTUnwrap(store.openSessions.last)

        store.togglePinned(second)

        XCTAssertTrue(store.isPinned(second))
        XCTAssertEqual(store.sidebarSessions.map(\.id), [second.id, first.id])
    }

    func testBlankRenameFallsBackToThePlaceholderAndLongTitleIsLimited() {
        let store = ChatStore()
        store.renameCurrentChat(to: "   ")
        XCTAssertEqual(store.currentTitle, "New chat")

        store.renameCurrentChat(to: String(repeating: "a", count: 80))
        XCTAssertEqual(store.currentTitle.count, 64)
    }

    func testClosingActiveChatSelectsAdjacentTabAndAddsItToHistory() {
        let store = ChatStore()
        store.renameCurrentChat(to: "First")
        let firstSession = store.openSessions[0]
        store.startNewChat()
        store.renameCurrentChat(to: "Second")
        let secondSession = try! XCTUnwrap(store.openSessions.last)

        store.close(secondSession)

        XCTAssertEqual(store.currentTitle, "First")
        XCTAssertEqual(store.openSessions.map(\.title), ["First"])
        XCTAssertEqual(store.archivedSessions.map(\.title), ["Second"])
        XCTAssertEqual(store.activeSessionID, firstSession.id)
    }

    func testClosingLastTabCreatesReplacementTab() {
        let store = ChatStore()
        let original = store.openSessions[0]

        store.close(original)

        XCTAssertEqual(store.openSessions.count, 1)
        XCTAssertEqual(store.currentTitle, "New chat")
        XCTAssertEqual(store.archivedSessions.map(\.title), ["New chat"])
    }

    func testGreetingCatalogContainsFiftyUniqueGreetings() {
        XCTAssertEqual(MacBrainGreeting.all.count, 50)
        XCTAssertEqual(Set(MacBrainGreeting.all).count, 50)
    }

    func testNewChatUsesANewlySelectedGreeting() {
        let greetings = GreetingSequence(["First greeting", "Second greeting"])
        let store = ChatStore(greetingProvider: greetings.next)

        XCTAssertEqual(store.welcomeGreeting, "First greeting")

        store.startNewChat()

        XCTAssertEqual(store.welcomeGreeting, "Second greeting")
        XCTAssertEqual(store.openSessions.last?.greeting, "Second greeting")
    }

    func testFirstMessageAutomaticallyTitlesUntitledChat() async {
        let store = ChatStore(responder: ImmediateResponder(reply: "Reply"))
        store.draft = "Summarize my product research notes"

        await store.sendDraft()

        XCTAssertEqual(store.currentTitle, "Summarize my product research notes")
        XCTAssertEqual(store.openSessions.first?.title, "Summarize my product research notes")
    }

    func testStreamingResponseShowsPartialTextAndCancellationKeepsIt() async throws {
        let responder = ScriptedResponder()
        let store = ChatStore(responder: responder, clock: ManualSyncClock())
        store.draft = "Stream this"

        store.startSendingDraft()
        try await eventually("the response to start") { responder.hasStarted }
        responder.yield("Partial")
        try await eventually("the partial text") { store.messages.map(\.text) == ["Stream this", "Partial"] }
        XCTAssertTrue(store.isSending)

        store.cancelSending()
        try await eventually("the stream to be cancelled") { responder.hasEnded }
        responder.yield(" complete")

        XCTAssertEqual(store.messages.map(\.text), ["Stream this", "Partial"])
        XCTAssertFalse(store.isSending)
    }

    func testTimedOutResponseReleasesTheComposerAndExplainsWhatHappened() async throws {
        let clock = ManualSyncClock()
        let store = ChatStore(
            responder: ScriptedResponder(),
            responseTimeout: .milliseconds(50),
            clock: clock
        )
        store.draft = "Who am I?"

        store.startSendingDraft()
        try await eventually("the response to be pending") { store.isSending }
        clock.advance(by: .milliseconds(50))
        try await eventually("the timeout") { !store.isSending }

        XCTAssertEqual(
            store.messages.map(\ChatMessage.role),
            [ChatMessage.Role.user, ChatMessage.Role.assistant]
        )
        XCTAssertTrue(store.messages.last?.text.contains("didn't respond in time") == true)
    }

    /// The whole answer takes 300 ms with a 200 ms limit, but no gap is
    /// longer than 150 ms.
    func testStreamingProgressRenewsTheResponseTimeout() async throws {
        let clock = ManualSyncClock()
        let responder = ScriptedResponder()
        let store = ChatStore(responder: responder, responseTimeout: .milliseconds(200), clock: clock)
        store.draft = "Keep streaming"

        store.startSendingDraft()
        try await eventually("the response to start") { responder.hasStarted }
        // A shown token has already renewed the limit: both happen in one step.
        responder.yield("First")
        try await eventually("the first token") { store.messages.last?.text == "First" }
        clock.advance(by: .milliseconds(150))
        responder.yield(" second")
        try await eventually("the second token") { store.messages.last?.text == "First second" }
        clock.advance(by: .milliseconds(150))
        responder.yield(" third")
        responder.finish()
        try await eventually("the answer to finish") { !store.isSending }

        XCTAssertEqual(store.messages.last?.text, "First second third")
    }

    /// A grounded answer is held back until the model has finished it, which
    /// can take longer than the no-progress timeout. Activity without text
    /// keeps it alive.
    func testHeldBackAnswerSurvivesWhileTheResponderReportsActivity() async throws {
        let clock = ManualSyncClock()
        let responder = ScriptedResponder()
        let store = ChatStore(responder: responder, responseTimeout: .milliseconds(150), clock: clock)
        store.draft = "When is the engineer coming?"

        store.startSendingDraft()
        try await eventually("the response to start") { responder.hasStarted }
        // Five reports, 100 ms apart: 500 ms without any text.
        try await reportActivity(from: responder, times: 5, every: .milliseconds(100), clock: clock)
        XCTAssertTrue(store.isSending)
        XCTAssertEqual(store.responseActivity, .writing)

        responder.yield("Answer [S1]")
        responder.finish()
        try await eventually("the answer to finish") { !store.isSending }

        XCTAssertNil(store.responseActivity)
        XCTAssertEqual(store.messages.last?.text, "Answer [S1]")
    }

    func testActivityDoesNotOutlastTheOverallDeadline() async throws {
        let clock = ManualSyncClock()
        let responder = ScriptedResponder()
        let store = ChatStore(
            responder: responder,
            responseTimeout: .milliseconds(150),
            maximumResponseDuration: .milliseconds(400),
            clock: clock
        )
        store.draft = "When is the engineer coming?"

        store.startSendingDraft()
        try await eventually("the response to start") { responder.hasStarted }
        try await reportActivity(from: responder, times: 4, every: .milliseconds(100), clock: clock)
        XCTAssertTrue(store.isSending, "Activity renews the no-progress timeout.")
        // 400 ms in all, 100 ms since the last report: only the overall
        // deadline can end it here.
        clock.advance(by: .milliseconds(100))
        try await eventually("the overall deadline") { !store.isSending }

        XCTAssertNil(store.responseActivity)
        XCTAssertTrue(store.messages.last?.text.contains("didn't respond in time") == true)
    }

    /// Reports `.writing`, waits until the store has renewed its no-progress
    /// timeout for it (it goes back to sleep on the clock), then lets `gap`
    /// pass; `times` times. No gap follows the last report.
    private func reportActivity(
        from responder: ScriptedResponder,
        times: Int,
        every gap: Duration,
        clock: ManualSyncClock
    ) async throws {
        // The no-progress timeout and the overall deadline.
        await clock.waitForSleepCount(2)
        for report in 1...times {
            responder.report(.writing)
            await clock.waitForSleepCount(2 + report)
            if report < times { clock.advance(by: gap) }
        }
    }

    func testPromptTooLongForTheModelIsExplainedAsSuch() async {
        let store = ChatStore(responder: FailingResponder(error: .server(
            status: 400,
            message: "the prompt is longer than the context length currently available to the model"
        )))
        store.draft = "Summarise every message from this year"

        await store.sendDraft()

        let reply = store.messages.last?.text ?? ""
        XCTAssertTrue(reply.contains("too long for the local model"), reply)
        XCTAssertFalse(reply.contains("Check Ollama in Settings"))
        XCTAssertTrue(
            ChatStore.failureMessage(for: OllamaClientError.connection("refused")).contains("Check Ollama in Settings")
        )
    }

    func testPendingIndicatorSaysWhatTheResponderIsDoing() {
        XCTAssertEqual(ChatConversationView.pendingText(for: .writing), "Writing the answer locally…")
        XCTAssertEqual(ChatConversationView.pendingText(for: nil), "Thinking locally…")
    }

    func testDeletingActiveChatRemovesItFromPersistentSessions() async throws {
        let repository = RecordingChatSessionRepository()
        let store = ChatStore(responder: ImmediateResponder(reply: "Reply"), sessionRepository: repository)
        store.draft = "Delete this conversation"
        await store.sendDraft()
        let deletedSession = try XCTUnwrap(store.openSessions.first)

        try await eventually("the answered chat to be saved") {
            await repository.latestSessions().open.contains { $0.id == deletedSession.id && $0.messages.count == 2 }
        }

        store.delete(deletedSession)
        try await eventually("the deletion to be saved") {
            await !repository.latestSessions().open.contains { $0.id == deletedSession.id }
        }

        let persisted = await repository.latestSessions()
        XCTAssertFalse(store.openSessions.contains { $0.id == deletedSession.id })
        XCTAssertFalse(persisted.open.contains { $0.id == deletedSession.id })
        XCTAssertFalse(persisted.archived.contains { $0.id == deletedSession.id })
        XCTAssertFalse(store.archivedSessions.contains { $0.id == deletedSession.id })
    }

    func testBurstStreamingPersistsOnlyInitialAndCompletedSession() async throws {
        let repository = RecordingChatSessionRepository()
        let clock = ManualSyncClock()
        let store = ChatStore(responder: BurstStreamingResponder(), sessionRepository: repository, clock: clock)
        store.draft = "Stream efficiently"

        await store.sendDraft()
        try await eventually("the finished session to be saved") { await repository.replacementCount() >= 2 }
        // Past the delay of a deferred save: none of the burst's is left over.
        clock.advance(by: .seconds(1))
        store.togglePinned(store.openSessions[0])
        try await eventually("the next save") { await repository.latestSessions().pinnedSessionIDs.count == 1 }

        let replacementCount = await repository.replacementCount()
        XCTAssertEqual(replacementCount, 3, "Two for the burst and one for the pin.")
    }

    func testBurstStreamingCoalescesPublishedTranscriptUpdates() async {
        // Time stands still during the burst, so every token but the first
        // falls inside one render interval, however slowly they arrive.
        let store = ChatStore(responder: CountingBurstResponder(tokenCount: 1_000), clock: ManualSyncClock())
        var transcriptUpdateCount = 0
        let observation = store.$messages.dropFirst().sink { _ in
            transcriptUpdateCount += 1
        }
        store.draft = "Render without hanging"

        await store.sendDraft()

        withExtendedLifetime(observation) {}
        XCTAssertEqual(store.messages.last?.text, String(repeating: "token ", count: 1_000))
        // The question, the first token and the finished text, plus the
        // grounding attached to it.
        XCTAssertLessThanOrEqual(transcriptUpdateCount, 4)
    }

    func testStreamedTranscriptIsPublishedAgainOnceTheRenderIntervalHasPassed() async throws {
        let clock = ManualSyncClock()
        let responder = ScriptedResponder()
        let store = ChatStore(responder: responder, clock: clock)
        store.draft = "Render as it arrives"

        store.startSendingDraft()
        try await eventually("the response to start") { responder.hasStarted }
        responder.yield("One")
        try await eventually("the first token") { store.messages.last?.text == "One" }
        clock.advance(by: .milliseconds(33))
        responder.yield(" two")

        try await eventually("the second token") { store.messages.last?.text == "One two" }
        XCTAssertTrue(store.isSending)
        store.cancelSending()
    }

    func testInitialMessagePersistsWhileStreamingResponseIsStillOpen() async throws {
        let repository = RecordingChatSessionRepository()
        let store = ChatStore(responder: ScriptedResponder(), sessionRepository: repository, clock: ManualSyncClock())
        store.draft = "Persist before response completes"

        store.startSendingDraft()
        try await eventually("the question to be saved") { await repository.replacementCount() > 0 }

        let replacementCount = await repository.replacementCount()
        XCTAssertEqual(replacementCount, 1)
        XCTAssertTrue(store.isSending)
        store.cancelSending()
    }
}

private struct ImmediateResponder: ChatResponder {
    let reply: String

    func respond(to prompt: String) async throws -> String {
        reply
    }
}

private final class RecordingResponder: ChatResponder, @unchecked Sendable {
    private(set) var lastPrompt: String?
    private(set) var lastAttachedContext: String?

    func respond(to prompt: String) async throws -> String {
        lastPrompt = prompt
        return "Recorded"
    }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<String, Error> {
        lastAttachedContext = request.attachedContext
        return stream(to: request.question, conversation: request.conversation)
    }
}

private final class ConversationRecordingResponder: ChatResponder, @unchecked Sendable {
    struct Request {
        let prompt: String
        let attachedContext: String
        let conversation: [ChatMessage]
        let isRetry: Bool
    }

    private var replies: [String]
    private var citedChunkIDs: [[UUID]]
    private(set) var requests: [Request] = []

    init(replies: [String], citedChunkIDs: [[UUID]] = []) {
        self.replies = replies
        self.citedChunkIDs = citedChunkIDs
    }

    func respond(to prompt: String) async throws -> String {
        replies.removeFirst()
    }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<String, Error> {
        requests.append(Request(
            prompt: request.question,
            attachedContext: request.attachedContext,
            conversation: request.conversation,
            isRetry: request.isRetry
        ))
        if !citedChunkIDs.isEmpty {
            request.grounding?.record(citedChunkIDs.removeFirst())
        }
        return stream(to: request.question)
    }
}

private final class DelayedResponder: ChatResponder, @unchecked Sendable {
    private var continuation: CheckedContinuation<String, Never>?
    private let onStart: @Sendable () -> Void

    init(onStart: @escaping @Sendable () -> Void = {}) {
        self.onStart = onStart
    }

    func respond(to prompt: String) async throws -> String {
        let _: String = await withCheckedContinuation { continuation in
            self.continuation = continuation
            onStart()
        }
        return "Reply to \(prompt)"
    }

    func finish() {
        continuation?.resume(returning: "")
        continuation = nil
    }
}

private final class GreetingSequence {
    private var greetings: [String]

    init(_ greetings: [String]) {
        self.greetings = greetings
    }

    func next() -> String {
        greetings.removeFirst()
    }
}

/// Streams what the test tells it to, when it tells it to.
private final class ScriptedResponder: ChatResponder, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<String, Error>.Continuation?
    private var activity: ResponseActivityReporter?
    private var ended = false
    private var requests = 0

    var requestCount: Int { lock.withLock { requests } }
    var hasStarted: Bool { lock.withLock { continuation != nil } }
    /// The stream was finished, or the store stopped reading it.
    var hasEnded: Bool { lock.withLock { ended } }

    func respond(to prompt: String) async throws -> String { "" }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            lock.withLock {
                self.continuation = continuation
                activity = request.activity
                requests += 1
            }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.withLock { self.ended = true }
            }
        }
    }

    func yield(_ token: String) { _ = lock.withLock { continuation }?.yield(token) }
    func finish() { lock.withLock { continuation }?.finish() }
    func report(_ activity: ResponseActivity) { lock.withLock { self.activity }?.report(activity) }
}

private struct FailingResponder: ChatResponder {
    let error: OllamaClientError

    func respond(to prompt: String) async throws -> String { throw error }
}

private struct BurstStreamingResponder: ChatResponder {
    func respond(to prompt: String) async throws -> String { "" }

    func stream(to prompt: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            for _ in 0..<32 { continuation.yield("token ") }
            continuation.finish()
        }
    }
}

private struct CountingBurstResponder: ChatResponder {
    let tokenCount: Int

    func respond(to prompt: String) async throws -> String { "" }

    func stream(to prompt: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            for _ in 0..<tokenCount { continuation.yield("token ") }
            continuation.finish()
        }
    }
}

private actor RecordingChatSessionRepository: ChatSessionPersisting {
    private var replaceCount = 0
    private var latest = PersistedChatSessions(open: [], archived: [], pinnedSessionIDs: [])

    func replacementCount() -> Int { replaceCount }

    func latestSessions() -> PersistedChatSessions { latest }

    func load() async throws -> PersistedChatSessions {
        PersistedChatSessions(open: [], archived: [], pinnedSessionIDs: [])
    }

    func replace(open: [ChatSession], archived: [ChatSession], pinnedSessionIDs: Set<UUID>) async throws {
        replaceCount += 1
        latest = PersistedChatSessions(open: open, archived: archived, pinnedSessionIDs: pinnedSessionIDs)
    }
}
