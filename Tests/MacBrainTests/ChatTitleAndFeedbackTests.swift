import Foundation
import Testing
@testable import MacBrain

struct ChatTitleTests {
    @Test("Titles read as a topic, not as typed", arguments: [
        ("what are my winter chores?", "Winter chores"),
        ("whats the capital of peru?", "Capital of peru"),
        ("\"how do I descale the kettle?", "How do I descale the kettle"),
        ("Hey MacBrain, can you summarize the Quartz notes", "Summarize the Quartz notes"),
        ("tell me about the harbour plan", "Harbour plan"),
        ("what is on my calendar today?", "What is on my calendar today"),
        ("What is rust?", "What is rust"),
        ("Summarize my product research notes", "Summarize my product research notes"),
    ])
    func titles(prompt: String, title: String) {
        #expect(ChatTitleGenerator.title(for: prompt) == title)
    }

    @Test
    func aLongTitleEndsWithAWholeWord() {
        let title = ChatTitleGenerator.title(for: "Compare the kitchen renovation quotations from three different plumbers")
        #expect(title == "Compare the kitchen renovation quotations…")
    }

    @Test
    func greetings() {
        for text in ["hi", "Hello there!", "good morning", "hey macbrain", "thank you so much", "👋"] {
            #expect(ChatTitleGenerator.isGreeting(text), "\(text)")
        }
        for text in ["hi, what is due today?", "good restaurants", "you", "42"] {
            #expect(!ChatTitleGenerator.isGreeting(text), "\(text)")
        }
    }

    @Test
    func onlyPlaceholdersAndGreetingsAreReplaced() {
        let messages = [
            ChatMessage(role: .user, text: "hi"), ChatMessage(role: .assistant, text: "Hello!"),
            ChatMessage(role: .user, text: "what are my winter chores?"),
        ]
        for title in ["hi", "Untitled", "New chat"] {
            #expect(ChatTitleGenerator.refreshed(title, messages: messages) == "Winter chores")
        }
        #expect(ChatTitleGenerator.refreshed("Hello", messages: messages) == "Hello", "Not what was typed: a rename.")
        #expect(ChatTitleGenerator.refreshed("House", messages: messages) == "House")
        #expect(ChatTitleGenerator.refreshed("hi", messages: Array(messages.prefix(2))) == "New chat")
    }

    @MainActor
    @Test
    func aChatIsNamedAfterItsFirstRealQuestion() async {
        let store = ChatStore(responder: FixedResponder())
        for (draft, title) in [
            ("hi", "New chat"), ("what are my winter chores?", "Winter chores"), ("and the summer ones?", "Winter chores"),
        ] {
            store.draft = draft
            await store.sendDraft()
            #expect(store.currentTitle == title)
        }
        store.renameCurrentChat(to: "House")
        store.draft = "what is the budget plan?"
        await store.sendDraft()
        #expect(store.currentTitle == "House")
        store.renameCurrentChat(to: " ")
        #expect(store.currentTitle == "Winter chores")
    }

    @MainActor
    @Test
    func storedChatsGetTitlesWhenTheyAreRestored() async {
        let chats = [("hi", "Winter chores"), ("House", "House")].map { title, _ in
            ChatSession(title: title, messages: [
                ChatMessage(role: .user, text: "hi"), ChatMessage(role: .user, text: "what are my winter chores?"),
            ])
        }
        let store = ChatStore(responder: FixedResponder(), sessionRepository: StoredSessions(open: chats, archived: [
            ChatSession(title: "Untitled", messages: [ChatMessage(role: .user, text: "Plan the trip")]),
        ]))
        await store.restorePersistedSessions()
        #expect(store.openSessions.map(\.title) == ["Winter chores", "House"])
        #expect(store.archivedSessions.map(\.title) == ["Plan the trip"])
        #expect(store.currentTitle == "Winter chores")
    }

    @Test("The hover preview shows an answer as it reads")
    func hoverPreview() {
        let session = ChatSession(messages: [ChatMessage(
            role: .assistant, text: "**Two** chores [S1].\n\n### Sources\n- [S1] [appleNotes] Winter list"
        )])
        #expect(ChatHoverPreviewPolicy.previewText(for: session) == "Two chores.")
    }
}

@MainActor
struct AnswerFeedbackTests {
    private let file = FileManager.default.temporaryDirectory
        .appendingPathComponent("macbrain-feedback-\(UUID().uuidString)/answer-feedback.json")

    @Test
    func aRatingIsKeptInAFileOnlyTheUserCanRead() async throws {
        let message = UUID()
        let store = AnswerSupportStore(feedbackRepository: AnswerFeedbackRepository(fileURL: file))
        await store.loadFeedback()
        store.toggle(.down, for: message)
        store.setNote("  Missed the date ", for: message)
        await store.waitForSaves()

        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
        let reopened = AnswerSupportStore(feedbackRepository: AnswerFeedbackRepository(fileURL: file))
        await reopened.loadFeedback()
        #expect(reopened.feedback[message]?.rating == .down)
        #expect(reopened.feedback[message]?.note == "Missed the date")

        reopened.toggle(.up, for: message)
        #expect(reopened.feedback[message]?.note == "Missed the date")
        reopened.toggle(.up, for: message)
        #expect(reopened.feedback[message] == nil)
        await reopened.waitForSaves()
        #expect(!FileManager.default.fileExists(atPath: file.path), "Nothing is left once no rating is.")
    }

    @Test("A rating given before the file was read does not replace the file")
    func ratingBeforeLoading() async throws {
        let earlier = AnswerFeedback(messageID: UUID(), rating: .up)
        let repository = AnswerFeedbackRepository(fileURL: file)
        try await repository.save([earlier])
        let store = AnswerSupportStore(feedbackRepository: repository)
        store.toggle(.down, for: UUID())
        await store.waitForSaves()
        #expect(try await repository.load().count == 2)
    }

    @Test
    func anUnreadableFileIsLeftAlone() async throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: file)
        let store = AnswerSupportStore(feedbackRepository: AnswerFeedbackRepository(fileURL: file))
        store.toggle(.up, for: UUID())
        await store.waitForSaves()
        #expect(try String(contentsOf: file, encoding: .utf8) == "not json")
    }

    @Test
    func ratingsGoWithTheirMessages() async throws {
        let store = ChatStore(responder: FixedResponder())
        store.draft = "Plan the trip"
        await store.sendDraft()
        let answer = try #require(store.messages.last?.id)
        store.answerSupport.toggle(.up, for: answer)
        let other = UUID()
        store.answerSupport.toggle(.up, for: other)
        store.delete(try #require(store.openSessions.first))
        #expect(store.answerSupport.feedback.keys.sorted { $0.uuidString < $1.uuidString } == [other])
    }

    @Test
    func theExportIsAnEvalFileThatSkipsUntilItIsFilledIn() throws {
        let answer = ChatMessage(role: .assistant, text: "Thursday [S1].\n\n### Sources\n- [S1] [appleNotes] Visit")
        let session = ChatSession(messages: [
            ChatMessage(role: .user, text: "hi"), ChatMessage(role: .assistant, text: "Hello"),
            ChatMessage(role: .user, text: "when is the visit?"), answer,
        ])
        let candidates = AnswerFeedbackExport.candidates(
            sessions: [session], feedback: [AnswerFeedback(messageID: answer.id, rating: .up, note: "Right")]
        )
        let candidate = try #require(candidates.first)
        #expect(candidates.count == 1)
        #expect(candidate.question == "when is the visit?")
        #expect(candidate.earlierQuestions == ["hi"])
        let questions = try JSONDecoder().decode([EvalQuestion].self, from: AnswerFeedbackExport.data(for: candidates))
        #expect(questions.first?.connector == "appleNotes")
        #expect(questions.first?.expectedItemTitle == "Visit")
        #expect(questions.first?.expectedFacts == ["TODO"])
        #expect(questions.first?.notes == "Right")
    }
}

struct MailDirectionTests {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Tuesday 22 December 2026, noon.
    private let now = ConnectorMetadataDate.instant("2026-12-22T12:00:00Z")!

    private func service(inbox: Int, sent: Int) async throws -> ConnectorQueryService {
        let repository = LocalSourceRepository(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("macbrain-direction-\(UUID().uuidString)/sources.json"))
        try await repository.bootstrap()
        let record = ConnectorRecord(
            kind: .appleMail, displayName: "Mail", configuration: .init(initialSyncCompleted: true),
            status: .ready, lastSuccessfulSync: now
        )
        func mail(_ index: Int, _ mailbox: String) -> ConnectorDocument {
            ConnectorDocument(
                connectorID: record.id, externalID: "\(mailbox)\(index)", title: "\(mailbox) mail \(index)", text: "Text",
                sourceLabel: "Apple Mail", metadata: [
                    "sender": mailbox == "sent" ? "me@example.com" : "riya@example.com",
                    "senderName": mailbox == "sent" ? "Me" : "Riya Shah", "recipients": "Sam Vale",
                    "mailboxKind": mailbox, "sentDate": String(format: "2026-12-21T%02d:%02d:00Z", 8 + index / 60, index % 60),
                ]
            )
        }
        _ = try await repository.commitSourceGeneration(
            record: record,
            documents: (0..<inbox).map { mail($0, "inbox") } + (0..<sent).map { mail($0, "sent") }
        )
        return ConnectorQueryService(repository: repository, now: { [now] in now }, timeZone: { [london] in london })
    }

    private func ask(_ question: String, _ service: ConnectorQueryService) async throws -> String {
        let planner = LocalQueryPlanner(dateResolver: DatePhraseResolver(now: { [now] in now }, timeZone: london))
        guard case .connector(.structured(let operation), _) = planner.plan(prompt: question, records: [], conversation: [])
        else { Issue.record("not a typed question: \(question)"); return "" }
        return await service.answer(for: operation, scope: [.appleMail]).text
    }

    @Test("Got and sent count their own mailbox, and say so")
    func countsByDirection() async throws {
        let service = try await service(inbox: 34, sent: 3)
        let got = try await ask("how many emails did I get yesterday?", service)
        #expect(got.hasPrefix(
            "You got 34 emails on Monday 21 December.\n\n### Show emails\nThe 20 most recent of 34:\n- inbox mail 33 · from Riya Shah · 08:33 [S1]\n"
        ), "\(got.prefix(200))")
        #expect(!got.contains("sent mail"))
        #expect(!got.contains("riya@example.com"))
        let sent = try await ask("how many emails did I send yesterday?", service)
        #expect(sent.hasPrefix("You sent 3 emails on Monday 21 December:\n\n- sent mail 2 · to Sam Vale · 08:02 [S1]"), "\(sent)")
        for question in ["how many mails received yesterday", "how many emails arrived yesterday?", "how many emails came in yesterday?"] {
            let received = try await ask(question, service)
            #expect(received.hasPrefix("You got 34 emails on Monday 21 December."), "\(question): \(received.prefix(80))")
        }
        let either = try await ask("emails yesterday", service)
        #expect(either.hasPrefix("I found 37 emails on Monday 21 December. The 20 most recent are:"), "\(either.prefix(120))")
    }

    @Test("A count's rows are closed; what was asked to be listed is open")
    func countsAndLists() async throws {
        let service = try await service(inbox: 8, sent: 0)
        let count = AnswerPresentation(text: try await ask("how many emails did I get yesterday?", service))
        guard case .records(let closed) = count.blocks.last else { Issue.record("no rows"); return }
        #expect(closed.disclosureTitle == "Show emails")
        #expect(closed.records.count == 8 && closed.caption == nil)
        let list = AnswerPresentation(text: try await ask("show my emails from yesterday", service))
        guard case .records(let open) = list.blocks.last else { Issue.record("no rows"); return }
        #expect(open.disclosureTitle == nil && open.records.count == 8)
        #expect(open.records.first?.detail == "Riya Shah")
    }
}

private struct FixedResponder: ChatResponder {
    func respond(to prompt: String) async throws -> String { "Reply" }
}

private struct StoredSessions: ChatSessionPersisting {
    var open: [ChatSession]
    var archived: [ChatSession]

    func load() async throws -> PersistedChatSessions {
        PersistedChatSessions(open: open, archived: archived, pinnedSessionIDs: [])
    }

    func replace(open: [ChatSession], archived: [ChatSession], pinnedSessionIDs: Set<UUID>) async throws {}
}
