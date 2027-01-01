import Foundation
import Testing
@testable import MacBrain

/// Regression tests for the Task 10 re-review (fix round 2).
private let now = ConnectorMetadataDate.instant("2026-12-22T10:00:00Z")!
private let london = TimeZone(identifier: "Europe/London")!

private func resolver() -> DatePhraseResolver {
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = Locale(identifier: "en_GB")
    calendar.firstWeekday = 2
    return DatePhraseResolver(now: { now }, calendar: calendar, timeZone: london)
}

private func structured(_ prompt: String) -> StructuredOperation? {
    let plan = LocalQueryPlanner(dateResolver: resolver()).plan(prompt: prompt, records: [], conversation: [])
    guard case .connector(.structured(let operation), _) = plan else { return nil }
    return operation
}

private struct RoundTwoFixture {
    let database: MacBrainDatabase?
    let repository: LocalSourceRepository
    let service: ConnectorQueryService

    static func make(
        inMemory: Bool = false,
        kind: SourceConnectorKind,
        lastSync: Date = now,
        candidateLimit: Int = MacBrainDatabase.structuredCandidateLimit,
        documents: (UUID) -> [ConnectorDocument]
    ) async throws -> Self {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("macbrain-structured-r2-" + UUID().uuidString, isDirectory: true)
        let database = inMemory ? nil : try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: database,
            structuredCandidateLimit: candidateLimit
        )
        try await repository.bootstrap()
        let record = ConnectorRecord(
            kind: kind, displayName: kind.displayName,
            configuration: .init(initialSyncCompleted: true), status: .ready, lastSuccessfulSync: lastSync
        )
        _ = try await repository.commitSourceGeneration(record: record, documents: documents(record.id))
        return Self(
            database: database,
            repository: repository,
            service: ConnectorQueryService(repository: repository, now: { now }, timeZone: { london })
        )
    }
}

/// Collects the IDs a database reports reading the text of.
private final class TextReads: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [UUID] = []

    func record(_ batch: [UUID]) {
        lock.lock(); defer { lock.unlock() }
        ids += batch
    }

    var all: [UUID] {
        lock.lock(); defer { lock.unlock() }
        return ids
    }
}

private func day(_ offset: Int) -> Date {
    now.addingTimeInterval(-Double(offset) * 86_400)
}

/// One conversation day per day for `days` days. Every 25th day is with
/// Mom, the others with one of three friends. The user writes (two lines)
/// on every 10th day, which is half of the days with Mom.
private func conversationDays(_ source: UUID, days: Int) -> [ConnectorDocument] {
    let friends = ["Alex", "Priya", "Sam"]
    return (0..<days).map { index in
        let name = index % 25 == 0 ? "Mom" : friends[index % friends.count]
        let handle = "\(name.lowercased())@example.com"
        let byMe = index % 10 == 0
        var lines = [
            "Conversation: \(name)",
            "",
            "[09:00] \(handle): morning",
            "[09:01] \(handle): are you around later?",
        ]
        if byMe { lines += ["[09:02] Me: yes", "[09:03] Me: see you at six"] }
        let date = ConnectorMetadataDate.instantString(day(index))
        return ConnectorDocument(
            connectorID: source,
            externalID: "chat-\(index)",
            title: "Messages with \(name) on day \(index)",
            text: lines.joined(separator: "\n"),
            sourceLabel: "Messages: \(name)",
            createdAt: day(index),
            modifiedAt: day(index),
            metadata: [
                "chatName": name, "participants": handle, "senderOrHandle": handle,
                "senders": byMe ? "\(handle), Me" : handle,
                "date": date, "messageCount": String(byMe ? 4 : 2),
            ]
        )
    }
}

// MARK: - A. "byMe" reads only the matching conversations

@Suite(.serialized)
struct StructuredByMeReadTests {
    /// The 20,000-day index is built once for both questions.
    @Test
    func undatedByMeQuestionsReadOnlyTheMatchingConversations() async throws {
        let fixture = try await RoundTwoFixture.make(kind: .messages) { conversationDays($0, days: 20_000) }
        let database = try #require(fixture.database)

        // "messages to Mom": 800 days with Mom, the user wrote on 400 of
        // them, two messages each.
        let toMom = try #require(structured("messages to Mom"))
        guard case .messages(let query) = toMom else { Issue.record("not messages"); return }
        #expect(query.byMe && query.person == "Mom" && query.range == nil)
        let momReads = try await textReads(of: toMom, in: fixture, database: database) { answer in
            #expect(answer.hasPrefix("I found 400 conversations (800 messages) with Mom."), "\(answer.prefix(120))")
        }
        #expect(momReads.count == 400)
        for document in momReads {
            #expect(document.metadata["chatName"] == "Mom")
            #expect(document.metadata["senders"]?.contains("Me") == true)
        }

        // "how many messages have I sent": the user wrote on every 10th day.
        let sent = try #require(structured("how many messages have I sent"))
        guard case .messages(let sentQuery) = sent else { Issue.record("not messages"); return }
        #expect(sentQuery.byMe && sentQuery.person == nil && sentQuery.range == nil)
        let sentReads = try await textReads(of: sent, in: fixture, database: database) { answer in
            #expect(answer.hasPrefix("You sent 4000 messages in 2000 conversations."), "\(answer.prefix(120))")
        }
        #expect(sentReads.count == 2000)
        #expect(sentReads.allSatisfy { $0.metadata["senders"]?.contains("Me") == true })
    }

    /// Answers `operation`, holds it to a time bound, and returns the
    /// documents whose text it read.
    private func textReads(
        of operation: StructuredOperation,
        in fixture: RoundTwoFixture,
        database: MacBrainDatabase,
        check: (String) -> Void
    ) async throws -> [StoredDocument] {
        let reads = TextReads()
        await database.observeStructuredTextReads { reads.record($0) }
        let started = Date()
        let answer = await fixture.service.answer(for: operation, scope: [.messages])
        let elapsed = Date().timeIntervalSince(started)
        await database.observeStructuredTextReads(nil)
        check(answer.text)
        // Generous: other suites run at the same time. Reading every
        // conversation's text was the failure this guards against.
        #expect(elapsed < 10, "took \(elapsed) s")
        return try await database.documents(ids: Array(Set(reads.all)))
    }

    @Test("Both paths count the user's messages the same way", arguments: [false, true])
    func bothPathsCountTheUsersMessages(inMemory: Bool) async throws {
        let fixture = try await RoundTwoFixture.make(inMemory: inMemory, kind: .messages) {
            conversationDays($0, days: 300)
        }
        let answer = await fixture.service.answer(
            for: try #require(structured("how many messages have I sent")), scope: [.messages]
        )
        #expect(answer.text.hasPrefix("You sent 60 messages in 30 conversations."), "\(answer.text.prefix(120))")
    }
}

// MARK: - B. A cut candidate list is said to be possibly incomplete

struct StructuredCandidateLimitTests {
    @Test
    func aCutCandidateListSaysTheCountMayBeIncomplete() async throws {
        let fixture = try await RoundTwoFixture.make(kind: .appleMail, candidateLimit: 3) { source in
            (0..<5).map { index in
                ConnectorDocument(
                    connectorID: source, externalID: "m\(index)", title: "Note \(index)", text: "Note \(index)",
                    sourceLabel: "Mail", createdAt: now, modifiedAt: now,
                    metadata: ["sender": "a\(index)@x.com", "sentDate": "2026-12-21T0\(index):00:00Z"]
                )
            }
        }
        guard case .result(let result, _) = await fixture.repository.mail(
            from: nil, in: nil, scope: [.appleMail], now: now
        ) else { Issue.record("no result"); return }
        #expect(result.totalCount == 3)
        #expect(result.coverage.candidateLimitReached == 3)

        let answer = await fixture.service.answer(
            for: try #require(structured("how many emails did I get yesterday")), scope: [.appleMail]
        )
        #expect(answer.text.contains("More than 3 items matched, so I read only the first 3 and the count may be incomplete."))

        // Under the limit nothing is said.
        let complete = try await RoundTwoFixture.make(kind: .appleMail, candidateLimit: 5) { source in
            [ConnectorDocument(
                connectorID: source, externalID: "m", title: "Hi", text: "Hi", sourceLabel: "Mail",
                metadata: ["sender": "a@x.com", "sentDate": "2026-12-21T09:00:00Z"]
            )]
        }
        let full = await complete.service.answer(
            for: try #require(structured("how many emails did I get yesterday")), scope: [.appleMail]
        )
        #expect(!full.text.contains("may be incomplete"))
    }
}

// MARK: - C. An empty Mail or Messages list says when it was last synced

struct StructuredLastSyncTests {
    @Test
    func anEmptyMailListSaysAsOfTheLastSync() async throws {
        let fixture = try await RoundTwoFixture.make(
            kind: .appleMail, lastSync: now.addingTimeInterval(-2 * 3_600)
        ) { source in
            [ConnectorDocument(
                connectorID: source, externalID: "m", title: "Old", text: "Old", sourceLabel: "Mail",
                metadata: ["sender": "a@x.com", "sentDate": "2026-12-01T09:00:00Z"]
            )]
        }
        let answer = await fixture.service.answer(
            for: try #require(structured("how many emails did I get yesterday")), scope: [.appleMail]
        )
        #expect(answer.text.hasPrefix(
            "You got no emails on Monday 21 December, as of the last sync 2 hours ago."
        ), "\(answer.text)")
    }

    @Test
    func anEmptyMessagesListSaysAsOfTheLastSync() async throws {
        let fixture = try await RoundTwoFixture.make(
            kind: .messages, lastSync: now.addingTimeInterval(-90)
        ) { conversationDays($0, days: 0) + [ConnectorDocument(
            connectorID: $0, externalID: "c", title: "Messages with Sam", text: "[09:00] sam: hi",
            sourceLabel: "Messages: Sam",
            metadata: ["chatName": "Sam", "senders": "sam", "date": "2026-12-01T09:00:00Z", "messageCount": "1"]
        )] }
        let answer = await fixture.service.answer(
            for: try #require(structured("how many messages yesterday")), scope: [.messages]
        )
        #expect(answer.text.hasPrefix(
            "I found no message conversations on Monday 21 December, as of the last sync 1 minute ago."
        ), "\(answer.text)")
    }

    @Test
    func elapsedTimeInWords() {
        let renderer = StructuredAnswerRenderer(now: now, timeZone: london)
        #expect(renderer.elapsedText(since: now) == "a moment ago")
        #expect(renderer.elapsedText(since: now.addingTimeInterval(-60)) == "1 minute ago")
        #expect(renderer.elapsedText(since: now.addingTimeInterval(-3_600 * 5)) == "5 hours ago")
        #expect(renderer.elapsedText(since: now.addingTimeInterval(-86_400 * 3)) == "3 days ago")
        // A clock that moved back never reads as the future.
        #expect(renderer.elapsedText(since: now.addingTimeInterval(600)) == "a moment ago")
    }
}

// MARK: - D. A month retry outside coverage keeps how the word was read

struct StructuredMonthRetryCoverageTests {
    @Test
    func aMonthRetryOutsideMailCoverageKeepsTheReading() async throws {
        // At the Mail cap, so only mail from the oldest kept message on is
        // indexed; that is after June.
        let limit = AppleMailLocalStoreConnector.Options().messageLimit
        let fixture = try await RoundTwoFixture.make(kind: .appleMail) { source in
            (0..<limit).map { index in
                ConnectorDocument(
                    connectorID: source, externalID: "m\(index)", title: "Mail \(index)", text: "Mail \(index)",
                    sourceLabel: "Mail",
                    metadata: [
                        "sender": "someone@x.com",
                        "sentDate": ConnectorMetadataDate.instantString(now.addingTimeInterval(-Double(index) * 300)),
                    ]
                )
            }
        }
        let answer = await fixture.service.answer(
            for: try #require(structured("emails from June")), scope: [.appleMail]
        )
        #expect(answer.text.hasPrefix("No email is from anyone called “June”, so I read it as the month."), "\(answer.text)")
        #expect(answer.text.contains("Only Apple Mail items from "))
        #expect(answer.text.contains("That period is outside it"))
    }
}


// MARK: - Which way the mail went

struct MailDirectionCueTests {
    private func direction(_ prompt: String) -> MailDirection? {
        guard case .mail(let query) = structured(prompt) else { return nil }
        return query.direction
    }

    @Test("Any receiving verb means received mail", arguments: [
        "how many mails received yesterday", "how many emails arrived last Tuesday", "how many emails came in yesterday",
        "how many emails did I get yesterday", "emails I got yesterday", "how many emails have I received this week",
        "how many emails did we get last week", "emails that came yesterday", "which emails have I gotten this week",
        "emails sent to me yesterday", "how many emails were received yesterday", "can I see the emails I received yesterday",
        "how many emails do I get in a week since Monday",
    ])
    func received(prompt: String) {
        #expect(direction(prompt) == .received)
    }

    @Test("Sending is the user's own", arguments: [
        "how many emails did I send yesterday", "emails I sent last week", "emails I sent that arrived yesterday",
        "emails I sent that were received yesterday",
    ])
    func sent(prompt: String) {
        #expect(direction(prompt) == .sent)
    }

    @Test("Both ways, or neither, claims no direction", arguments: [
        "how many emails did I get that I sent to Riya", "how many emails did I send and receive yesterday",
        "how many emails were sent and received yesterday", "emails yesterday", "how many emails yesterday",
        "get my emails from yesterday", "can I get my emails from yesterday", "have you got my emails from yesterday",
    ])
    func either(prompt: String) {
        #expect(direction(prompt) == .any)
    }
}
