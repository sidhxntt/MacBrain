import Foundation
import Testing
@testable import MacBrain

/// Round 4 (RC7): a count bounded by a date keeps the date, Photos has a
/// dated operation, and Messages counts by day or by sender go to the
/// typed Messages operation and count messages when asked for messages.
private let now = ConnectorMetadataDate.instant("2026-12-22T10:00:00Z")!
private let london = TimeZone(identifier: "Europe/London")!

private func resolver() -> DatePhraseResolver {
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = Locale(identifier: "en_GB")
    calendar.firstWeekday = 2
    return DatePhraseResolver(now: { now }, calendar: calendar, timeZone: london)
}

private let records = [SourceConnectorKind.messages, .photos, .appleMail, .appleNotes].map {
    ConnectorRecord(kind: $0, displayName: $0.displayName, configuration: .init(initialSyncCompleted: true), status: .ready)
}

private func plan(_ prompt: String) -> LocalQueryPlan {
    LocalQueryPlanner(dateResolver: resolver()).plan(prompt: prompt, records: records, conversation: [])
}

private func structured(_ prompt: String) -> StructuredOperation? {
    guard case .connector(.structured(let operation), _) = plan(prompt) else { return nil }
    return operation
}

private struct DatedCountFixture {
    let repository: LocalSourceRepository
    let service: ConnectorQueryService

    static func make(
        inMemory: Bool,
        kind: SourceConnectorKind,
        documents: (UUID) -> [ConnectorDocument]
    ) async throws -> Self {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("macbrain-dated-count-" + UUID().uuidString, isDirectory: true)
        let database = inMemory ? nil : try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        let record = ConnectorRecord(
            kind: kind, displayName: kind.displayName,
            configuration: .init(initialSyncCompleted: true), status: .ready, lastSuccessfulSync: now
        )
        _ = try await repository.commitSourceGeneration(record: record, documents: documents(record.id))
        return Self(
            repository: repository,
            service: ConnectorQueryService(repository: repository, now: { now }, timeZone: { london })
        )
    }
}

private func photo(_ source: UUID, _ id: String, created: String, type: String = "Photo") -> ConnectorDocument {
    ConnectorDocument(
        connectorID: source, externalID: id, title: "\(type) \(id)", text: "Type: \(type)",
        sourceLabel: "Photos metadata",
        metadata: ["mediaType": type, "favorite": "false", "created": created]
    )
}

private func conversationDay(
    _ source: UUID, _ id: String, chat: String, senders: String, date: String, messages: Int
) -> ConnectorDocument {
    ConnectorDocument(
        connectorID: source, externalID: id, title: "Messages with \(chat)", text: "[09:00] \(chat): hi",
        sourceLabel: "Messages: \(chat)",
        metadata: [
            "chatName": chat, "participants": "Me, \(chat)", "senderOrHandle": chat,
            "senders": senders, "date": date, "messageCount": String(messages),
        ]
    )
}

// MARK: - Planning

struct DatedCountPlanningTests {
    @Test(
        "A Messages count on a day is the typed Messages operation, in messages",
        arguments: [
            "How many messages did I get on 3 December 2026?",
            "How many messages were exchanged on 3 December 2026?",
            "How many messages are dated 3 December 2026 in my Messages?",
            "In Messages, how many messages are there on 3 December 2026?",
        ]
    )
    func messagesOnADay(prompt: String) throws {
        guard case .messages(let query)? = structured(prompt) else {
            Issue.record("\(plan(prompt))"); return
        }
        let range = try #require(query.range)
        #expect(range.named.firstDay == "2026-12-03" && range.named.lastDay == "2026-12-03")
        #expect(query.presentation == .count)
        #expect(query.countUnit == .messages)
        #expect(query.person == nil && !query.byMe)
    }

    @Test
    func conversationsAreCountedAsConversations() {
        guard case .messages(let query)? = structured("How many message conversations did I have on 3 December 2026?") else {
            Issue.record("not messages"); return
        }
        #expect(query.countUnit == .conversations)
    }

    @Test(
        "A Photos count on a day is the dated Photos operation",
        arguments: [
            "How many photos did I take on 3 December 2026?",
            "How many photos were taken on 3 December 2026?",
            "How many photos do I have from 3 December 2026?",
            "How many pictures are dated 3 December 2026 in my photos?",
        ]
    )
    func photosOnADay(prompt: String) throws {
        guard case .photos(let query)? = structured(prompt) else {
            Issue.record("\(plan(prompt))"); return
        }
        let range = try #require(query.range)
        #expect(range.named.firstDay == "2026-12-03" && range.named.lastDay == "2026-12-03")
        #expect(query.presentation == .count)
        #expect(query.mediaType == nil)
    }

    @Test
    func videosAloneAreFilteredByType() {
        guard case .photos(let query)? = structured("How many videos did I take last week?") else {
            Issue.record("not photos"); return
        }
        #expect(query.mediaType == "Video")
    }

    @Test(
        "A Messages count by sender is the typed Messages operation",
        arguments: [
            ("How many messages has Riya sent me?", "Riya"),
            ("How many messages did Riya Shah send me?", "Riya Shah"),
            ("How many messages did I get from Riya?", "Riya"),
            ("How many messages from the sender AX-BANK are in my Messages?", "AX-BANK"),
            ("How many messages from number +44 7700 900123?", "+44 7700 900123"),
        ]
    )
    func messagesFromASender(prompt: String, sender: String) {
        guard case .messages(let query)? = structured(prompt) else {
            Issue.record("\(plan(prompt))"); return
        }
        #expect(query.person == sender)
        #expect(!query.byMe)
        #expect(query.range == nil)
        #expect(query.countUnit == .messages)
    }

    @Test
    func aSenderSubjectWorksForMailToo() {
        guard case .mail(let query)? = structured("How many emails has Riya sent me this month?") else {
            Issue.record("not mail"); return
        }
        #expect(query.sender == "Riya")
        #expect(query.range != nil)
    }

    @Test(
        "A passive or pronoun subject names no sender, and the dated count stays typed",
        arguments: [
            "How many messages have been sent on 3 December 2026?",
            "How many messages have they sent me on 3 December 2026?",
            "How many messages had been exchanged on 3 December 2026?",
            "How many messages did we exchange on 3 December 2026?",
        ]
    )
    func passiveMessagesCountHasNoSender(prompt: String) throws {
        guard case .messages(let query)? = structured(prompt) else {
            Issue.record("\(plan(prompt))"); return
        }
        #expect(query.person == nil)
        let range = try #require(query.range)
        #expect(range.named.firstDay == "2026-12-03" && range.named.lastDay == "2026-12-03")
        #expect(query.presentation == .count)
        #expect(query.countUnit == .messages)
    }

    @Test
    func passiveMailCountHasNoSender() {
        let prompt = "How many emails have been sent to me this week?"
        guard case .mail(let query)? = structured(prompt) else {
            Issue.record("\(plan(prompt))"); return
        }
        #expect(query.sender == nil && query.recipient == nil)
        #expect(query.range != nil)
        #expect(query.presentation == .count)
    }

    @Test(
        "An adverb or a capitalised structural word does not hide the sender",
        arguments: [
            ("How many messages has Riya actually sent me?", "Riya"),
            ("How many messages has Will sent me?", "Will"),
        ]
    )
    func subjectSenderSurvivesAdverbs(prompt: String, sender: String) {
        guard case .messages(let query)? = structured(prompt) else {
            Issue.record("\(plan(prompt))"); return
        }
        #expect(query.person == sender)
    }

    @Test(
        "Exchange and thread are topics outside Messages structure",
        arguments: [
            "Emails about the exchange last week",
            "Emails about the thread last week",
            "Messages about the exchange on 3 December 2026",
        ]
    )
    func exchangeAndThreadAsTopicsAreNotStructured(prompt: String) {
        #expect(structured(prompt) == nil, "\(plan(prompt))")
    }

    @Test
    func messageThreadsAreConversations() {
        guard case .messages(let query)? = structured("How many message threads did I have on 3 December 2026?") else {
            Issue.record("not messages"); return
        }
        #expect(query.countUnit == .conversations)
    }

    @Test
    func iAsTheSubjectIsStillTheUsersOwnMessages() {
        guard case .messages(let query)? = structured("How many messages did I send yesterday?") else {
            Issue.record("not messages"); return
        }
        #expect(query.byMe && query.person == nil)
    }

    @Test(
        "A dated count the typed operations cannot take is searched, never the undated index count",
        arguments: [
            "How many photos of the beach did I take on 3 December 2026?",
            "How many messages about the budget were in my Messages on 3 December 2026?",
            "How many contacts did I add on 3 December 2026?",
        ]
    )
    func datedCountsNeverUseTheIndexCount(prompt: String) {
        let planned = plan(prompt)
        if case .connector(.count, _) = planned {
            Issue.record("undated count for \(prompt)")
        }
    }

    @Test(
        "An undated count keeps the index count",
        arguments: [
            ("How many photos do I have indexed?", SourceConnectorKind.photos),
            ("How many messages do I have in Messages?", .messages),
            ("How many notes do I have?", .appleNotes),
        ]
    )
    func undatedCountsKeepTheIndexCount(prompt: String, kind: SourceConnectorKind) {
        #expect(plan(prompt) == .connector(.count, scope: [kind]))
    }

    @Test
    func aPhotoWordInAMailQuestionIsATopic() {
        // "photos" is structure only for Photos: the mail question has a topic.
        #expect(structured("How many emails with photos did I get last week?") == nil)
        // A photo word beside another connector's noun stays that connector's.
        #expect(StructuredQueryRouter.photoNounKind(in: SourceVocabulary.normalize("photos in my messages")) == nil)
    }
}

// MARK: - Answers

struct DatedCountAnswerTests {
    @Test("Photos taken on one local day, split by type", arguments: [false, true])
    func photosOnADay(inMemory: Bool) async throws {
        let fixture = try await DatedCountFixture.make(inMemory: inMemory, kind: .photos) { source in
            [
                // 3 Dec in London: 00:00–24:00 GMT.
                photo(source, "a", created: "2026-12-03T00:10:00Z"),
                photo(source, "b", created: "2026-12-03T12:00:00Z"),
                photo(source, "c", created: "2026-12-03T23:50:00Z", type: "Video"),
                photo(source, "d", created: "2026-12-02T23:50:00Z"),
                photo(source, "e", created: "2026-12-04T00:00:00Z"),
                photo(source, "f", created: "2026-11-03T12:00:00Z"),
            ]
        }
        let operation = try #require(structured("How many photos did I take on 3 December 2026?"))
        let answer = await fixture.service.answer(for: operation, scope: nil)
        #expect(answer.fallbackScope == nil)
        #expect(answer.text.hasPrefix("You have 3 items (2 photos, 1 video) taken on Thursday 3 December:"), "\(answer.text)")
        #expect(answer.documents.count == 3)

        let videos = await fixture.service.answer(
            for: .photos(PhotoQuery(range: operation.range, mediaType: "Video", presentation: .count)), scope: nil
        )
        #expect(videos.text.hasPrefix("You have 1 video taken on Thursday 3 December:"), "\(videos.text)")

        let onlyPhotos = await fixture.service.answer(
            for: try #require(structured("How many photos did I take on 2 December 2026?")), scope: nil
        )
        #expect(onlyPhotos.text.hasPrefix("You have 1 photo taken on Wednesday 2 December:"), "\(onlyPhotos.text)")
    }

    @Test("The split by type adds up to the total when some items have no type", arguments: [false, true])
    func photosSplitCountsItemsWithoutAType(inMemory: Bool) async throws {
        let fixture = try await DatedCountFixture.make(inMemory: inMemory, kind: .photos) { source in
            [
                photo(source, "a", created: "2026-12-03T00:10:00Z"),
                photo(source, "b", created: "2026-12-03T12:00:00Z"),
                photo(source, "c", created: "2026-12-03T23:50:00Z", type: "Video"),
                photo(source, "d", created: "2026-12-03T13:00:00Z", type: ""),
                photo(source, "e", created: "2026-12-02T10:00:00Z", type: ""),
                photo(source, "f", created: "2026-12-02T11:00:00Z", type: ""),
            ]
        }
        let mixed = await fixture.service.answer(
            for: try #require(structured("How many photos did I take on 3 December 2026?")), scope: nil
        )
        #expect(
            mixed.text.hasPrefix("You have 4 items (2 photos, 1 item of unknown type, 1 video) taken on Thursday 3 December:"),
            "\(mixed.text)"
        )
        let untypedOnly = await fixture.service.answer(
            for: try #require(structured("How many photos did I take on 2 December 2026?")), scope: nil
        )
        #expect(untypedOnly.text.hasPrefix("You have 2 photos taken on Wednesday 2 December:"), "\(untypedOnly.text)")
    }

    @Test("Messages on a day count messages, not conversation days", arguments: [false, true])
    func messagesOnADay(inMemory: Bool) async throws {
        let fixture = try await DatedCountFixture.make(inMemory: inMemory, kind: .messages) { source in
            [
                conversationDay(source, "1", chat: "Riya", senders: "Riya, Me", date: "2026-12-03T08:00:00Z", messages: 5),
                conversationDay(source, "2", chat: "Sam", senders: "Sam", date: "2026-12-03T20:00:00Z", messages: 2),
                conversationDay(source, "3", chat: "Riya", senders: "Riya", date: "2026-12-04T08:00:00Z", messages: 9),
            ]
        }
        let answer = await fixture.service.answer(
            for: try #require(structured("How many messages were exchanged on 3 December 2026?")), scope: nil
        )
        #expect(answer.text.hasPrefix("I found 7 messages in 2 conversations on Thursday 3 December:"), "\(answer.text)")

        let days = await fixture.service.answer(
            for: try #require(structured("How many message conversations did I have on 3 December 2026?")), scope: nil
        )
        #expect(days.text.hasPrefix("I found 2 conversations (7 messages) on Thursday 3 December"), "\(days.text)")
    }

    @Test("Messages from a sender, by name or by a formatted number", arguments: [false, true])
    func messagesFromASender(inMemory: Bool) async throws {
        let fixture = try await DatedCountFixture.make(inMemory: inMemory, kind: .messages) { source in
            [
                conversationDay(source, "1", chat: "AX-BANK", senders: "AX-BANK", date: "2026-11-03T08:00:00Z", messages: 4),
                conversationDay(source, "2", chat: "+447700900123", senders: "+447700900123, Me",
                                date: "2026-12-03T20:00:00Z", messages: 6),
                conversationDay(source, "3", chat: "Sam", senders: "Sam", date: "2026-12-04T08:00:00Z", messages: 9),
            ]
        }
        let bank = await fixture.service.answer(
            for: try #require(structured("How many messages from the sender AX-BANK are in my Messages?")),
            scope: [.messages]
        )
        #expect(bank.fallbackScope == nil)
        #expect(bank.text.hasPrefix("I found 4 messages in 1 conversation with AX-BANK:"), "\(bank.text)")

        let number = await fixture.service.answer(
            for: try #require(structured("How many messages has +44 7700 900123 sent me?")), scope: [.messages]
        )
        #expect(number.fallbackScope == nil)
        #expect(number.text.hasPrefix("I found 6 messages in 1 conversation with +44 7700 900123:"), "\(number.text)")

        // A name that matches nothing is still searched, never answered as zero.
        let nobody = await fixture.service.answer(
            for: try #require(structured("How many messages has Zed sent me?")), scope: [.messages]
        )
        #expect(nobody.fallbackScope != nil)
    }
}

// MARK: - Phone numbers

struct StructuredPhoneMatchTests {
    @Test
    func formattedNumbersMatchTheStoredHandle() {
        #expect(StructuredNameMatcher.tier(query: "+44 7700 900123", fields: ["+447700900123, Me"]) == .exact)
        #expect(StructuredNameMatcher.tier(query: "07700 900123", fields: ["+447700900123"]) == .exact)
        #expect(StructuredNameMatcher.tier(query: "(555) 010-0199", fields: ["+15550100199"]) == .exact)
        // Short codes match only in full.
        #expect(StructuredNameMatcher.tier(query: "123456", fields: ["999123456"]) == .none)
        #expect(StructuredNameMatcher.tier(query: "123456", fields: ["123456"]) == .exact)
        // An address with digits is not a phone number.
        #expect(StructuredNameMatcher.tier(query: "7700900123", fields: ["riya7700900123@example.com"]) == .none)
    }
}
