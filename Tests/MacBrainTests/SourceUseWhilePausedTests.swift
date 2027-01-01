import Foundation
import os
import Testing
@testable import MacBrain

struct SourceUseWhilePausedTests {
    private static let notes: [HybridRetrievalFixture.Note] = [
        .init(.appleNotes, "Quokka plan", "The QUOKKAPLAN deadline is 14 March."),
        .init(.folder, "Heron plan", "The HERONPLAN deadline is 9 April."),
    ]

    @Test("A paused source is neither searched nor cited, and returns on resume without re-indexing")
    func pausedSourceIsUnused() async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.notes)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let repository = fixture.repository
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [])
        let id = try #require(fixture.records[.appleNotes]?.id)
        let before = await repository.searchLexicalEvidence("QUOKKAPLAN").evidence.map(\.chunkID)
        try #require(!before.isEmpty)

        try await coordinator.pause(id: id)

        #expect(await repository.searchLexicalEvidence("QUOKKAPLAN").evidence.isEmpty)
        #expect(await repository.search("QUOKKAPLAN").isEmpty)
        #expect(await repository.citedEvidence(chunkIDs: before).evidence.isEmpty)
        #expect(await !repository.searchLexicalEvidence("HERONPLAN").evidence.isEmpty)
        let count = await ConnectorQueryService(repository: repository).response(for: .count, scope: [.appleNotes])
        #expect(count == "Apple Notes is paused. Resume it in Sources to search it.")

        try await coordinator.resume(id: id)

        #expect(await repository.searchLexicalEvidence("QUOKKAPLAN").evidence.map(\.chunkID) == before)
    }

    @Test("A source paused while its sync commits stays paused")
    func pauseSurvivesACommit() async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.notes)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let record = try #require(fixture.records[.appleNotes])
        try await LocalSourceCoordinator(repository: fixture.repository, connectors: []).pause(id: record.id)

        _ = try await fixture.repository.commitSourceGeneration(record: record, documents: [])

        #expect(await fixture.repository.record(id: record.id)?.status == .paused)
        #expect(try await fixture.database.connectorRecord(id: record.id)?.status == .paused)
    }

    @Test("A permission revoked between syncs stops use at the next question")
    func revokedPermissionIsNoticedAtQuestionTime() async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.notes)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let checker = SwitchableAccess()
        let repository = LocalSourceRepository(
            fileURL: fixture.directory.appendingPathComponent("local-sources.json"),
            database: fixture.database,
            accessChecker: checker
        )
        try await repository.bootstrap()
        let revision = await repository.currentSourceRevision()
        checker.refuse(.appleNotes)

        await repository.refreshSourceAccess()

        #expect(await repository.searchLexicalEvidence("QUOKKAPLAN").evidence.isEmpty)
        #expect(await !repository.searchLexicalEvidence("HERONPLAN").evidence.isEmpty)
        #expect(await repository.currentSourceRevision() != revision, "No cached answer may be replayed.")
        let id = try #require(fixture.records[.appleNotes]?.id)
        #expect(await repository.record(id: id)?.status == .needsAuthorization)
    }

    @Test("Only a refusal counts as lost access")
    func accessProbe() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("macbrain-access-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let record = ConnectorRecord(kind: .folder, displayName: "F", configuration: .init(localPath: directory.path))
        let checker = SystemSourceAccessChecker()
        #expect(!checker.isAccessRefused(for: record))
        #expect(!SystemSourceAccessChecker.isRefused(path: directory.path + "/missing"))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: directory.path)
        #expect(checker.isAccessRefused(for: record))
    }

    @Test("Answers from a paused or removed source leave the history with their question")
    func historyDropsUnusableAnswers() async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.notes)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let repository = fixture.repository
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [])
        let quokka = await repository.searchLexicalEvidence("QUOKKAPLAN").evidence
        let heron = await repository.searchLexicalEvidence("HERONPLAN").evidence
        let history: [ChatMessage] = [
            .init(role: .user, text: "hi"), .init(role: .assistant, text: "Hello."),
            .init(role: .user, text: "quokka?"), Self.answer("14 March [S1]", quokka),
            // Stored without index items: judged by the sources it lists.
            .init(role: .user, text: "newest note?"), Self.answer("Quokka plan [S1]", quokka, keepsItems: false),
            .init(role: .user, text: "heron?"), Self.answer("9 April [S1]", heron),
        ]
        #expect(await repository.usableHistory(history) == history)

        let notesID = try #require(fixture.records[.appleNotes]?.id)
        try await coordinator.pause(id: notesID)
        let expected = [history[0], history[1], history[6], history[7]]
        #expect(await repository.usableHistory(history) == expected)

        try await coordinator.resume(id: notesID)
        #expect(await repository.usableHistory(history) == history)
        try await coordinator.remove(id: notesID)
        #expect(await repository.usableHistory(history) == expected)
    }

    @Test("A cited record that was edited keeps its question and loses only the old answer")
    func editedRecordKeepsTheQuestion() async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.notes)
        defer { fixture.removeTemporaryFiles() }
        let repository = fixture.repository
        let quokka = await repository.searchLexicalEvidence("QUOKKAPLAN").evidence
        let history: [ChatMessage] = [.init(role: .user, text: "When is the quokka plan?"), Self.answer("14 March [S1]", quokka)]
        let record = try #require(fixture.records[.appleNotes])
        let edited = Self.notes.filter { $0.kind == .appleNotes }.map { note in
            ConnectorDocument(
                connectorID: record.id, externalID: note.title.lowercased().replacingOccurrences(of: " ", with: "-"), title: note.title,
                text: note.text + " Moved to 20 March.", sourceLabel: record.displayName, modifiedAt: .now, metadata: note.metadata
            )
        }
        _ = try await repository.commitSourceGeneration(record: record, documents: edited)

        let kept = await repository.usableHistory(history)
        #expect(kept.map(\.text) == ["When is the quokka plan?", ConversationHistory.unansweredText])
        #expect(kept.last?.drawsOnSources == false)

        // Paused, the question goes too.
        try await LocalSourceCoordinator(repository: repository, connectors: []).pause(id: record.id)
        #expect(await repository.usableHistory(history).isEmpty)
    }

    /// Through the real responder: the answers to these questions list no
    /// source, so nothing in their text says where they came from.
    @Test("A typed answer that lists no source leaves every later prompt with its source", arguments: [
        "What is my newest note?", "What is my oldest note?", "How many notes do I have?", "What is my next event?",
        "What is my first due reminder?",
    ], [true, false])
    func uncitedTypedAnswersLeaveTheHistory(_ question: String, removes: Bool) async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.typedNotes, answers: ["It is there [S1].", "9 April. [S1]", "Paris.", "No."])
        defer { fixture.removeTemporaryFiles() }
        let kind: SourceConnectorKind = question.contains("note") ? .appleNotes : question.contains("event") ? .calendar : .reminders
        var history = [ChatMessage]()
        let answer = try await fixture.ask(question, history: &history)
        try #require(fixture.provider.chatCallCount == 0, "Answered by a typed operation.")
        let source = try #require(fixture.records[kind]?.id)
        #expect(history[1].usedSourceIDs == [source])
        #expect(history[1].groundingSourceIDs.isEmpty)

        // Usable: the model sees it with a follow-up.
        var usable = history
        try await fixture.ask("Does it say more about the QUOKKATITLE?", history: &usable)
        #expect(fixture.provider.lastMessages.contains { $0.content.contains(answer) })

        let coordinator = LocalSourceCoordinator(repository: fixture.repository, connectors: [])
        if removes { try await coordinator.remove(id: source) } else { try await coordinator.pause(id: source) }

        let calls = fixture.provider.chatCallCount
        for later in ["When is the HERONPLAN deadline?", "What is the capital of France?", "Can you say more about it?"] {
            var conversation = history
            try await fixture.ask(later, history: &conversation)
            #expect(!fixture.lastPromptText.contains("QUOKKATITLE"))
            #expect(!fixture.lastPromptText.contains(answer))
            #expect(!fixture.lastPromptText.contains(question), "The question goes with its answer.")
        }
        #expect(fixture.provider.chatCallCount >= calls + 3)
    }

    private static let typedNotes: [HybridRetrievalFixture.Note] = {
        let soon = Date.now.addingTimeInterval(86_400).ISO8601Format()
        return [
            .init(.appleNotes, "QUOKKATITLE surprise party", "Balloons and cake."),
            .init(.calendar, "QUOKKATITLE dinner", "Table for six.", metadata: ["start": soon, "end": soon]),
            .init(.reminders, "QUOKKATITLE gift", "Wrap it.", metadata: ["due": soon, "completed": "false"]),
            .init(.folder, "Heron plan", "The HERONPLAN deadline is 9 April."),
        ]
    }()

    @Test("A typed answer that cites is kept out of a general question and dropped with its source")
    func citedListsAreRecordedToo() async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.typedNotes, answers: ["Paris."])
        defer { fixture.removeTemporaryFiles() }
        var history = [ChatMessage]()
        try await fixture.ask("What reminders are due this week?", history: &history)
        try #require(fixture.provider.chatCallCount == 0)
        let source = try #require(fixture.records[.reminders]?.id)
        #expect(history[1].usedSourceIDs == [source])

        try await fixture.ask("What is the capital of France?", history: &history)
        #expect(!fixture.lastPromptText.contains("QUOKKATITLE"))
        try await LocalSourceCoordinator(repository: fixture.repository, connectors: []).pause(id: source)
        #expect(await fixture.repository.usableHistory(history) == Array(history.suffix(2)))
    }

    @Test("A typed answer stored before its sources were recorded is not sent")
    func unattributedAnswersAreLeftOut() async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.notes)
        defer { fixture.removeTemporaryFiles() }
        let history: [ChatMessage] = [
            .init(role: .user, text: "newest note?"),
            .init(role: .assistant, text: "Quokka plan — Notes: iCloud / Notes — Modified: 3 Dec 2026 at 9:14 AM"),
            .init(role: .user, text: "em dashes?"),
            .init(role: .assistant, text: "An em dash — like this one — sets off a phrase."),
        ]
        #expect(await fixture.repository.usableHistory(history) == Array(history.suffix(2)))
    }

    @Test("The sources of an answer survive a restart, apart from its citations")
    func usedSourcesArePersisted() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("macbrain-used-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("macbrain.sqlite")
        let used: Set<UUID> = [UUID(), UUID()]
        let messages = [
            ChatMessage(role: .user, text: "newest?"),
            ChatMessage(role: .assistant, text: "One", usedSourceIDs: used),
            ChatMessage(role: .assistant, text: "Two [S1]", groundingSourceIDs: ["S1"], usedSourceIDs: used),
        ]
        try await LocalChatSessionRepository(database: MacBrainDatabase(url: url)).replace(
            open: [ChatSession(title: "T", messages: messages, greeting: "Hi")], archived: [], pinnedSessionIDs: []
        )
        let restored = try await LocalChatSessionRepository(database: MacBrainDatabase(url: url)).load().open.first?.messages
        #expect(restored?.map(\.usedSourceIDs) == [[], used, used])
        #expect(restored?.map(\.groundingSourceIDs) == [[], [], ["S1"]])
    }

    @Test("A sync error is logged by domain and code, never by its text")
    func syncErrorsAreLoggedWithoutPaths() {
        let error = NSError(domain: NSCocoaErrorDomain, code: 260, userInfo: [NSFilePathErrorKey: "/Users/x/Private.md"])
        #expect(LocalSourceCoordinator.logCategory(of: error) == "NSCocoaErrorDomain#260")
    }

    private static func answer(_ text: String, _ evidence: [RetrievalEvidence], keepsItems: Bool = true) -> ChatMessage {
        ChatMessage(role: .assistant, text: text + "\n\n" + CitationValidator.renderedSources(for: evidence))
            .groundedAsAnswer(citedChunkIDs: keepsItems ? evidence.map(\.chunkID) : [])
    }
}

private final class SwitchableAccess: SourceAccessChecking {
    private let refused = OSAllocatedUnfairLock(initialState: Set<SourceConnectorKind>())
    func refuse(_ kind: SourceConnectorKind) { refused.withLock { _ = $0.insert(kind) } }
    func isAccessRefused(for record: ConnectorRecord) -> Bool { refused.withLock { $0.contains(record.kind) } }
}
