import Foundation
import Testing
@testable import MacBrain

/// Regression tests for the Task 10 review (fix round 1), many from the
/// reviewer's probes.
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

enum RoundOneBacking: CaseIterable { case database, inMemory }

private struct RoundOneFixture {
    let repository: LocalSourceRepository
    let service: ConnectorQueryService

    static func make(
        _ backing: RoundOneBacking,
        sources: [(SourceConnectorKind, (UUID) -> [ConnectorDocument])],
        syncing: Bool = false
    ) async throws -> Self {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("macbrain-structured-r1-" + UUID().uuidString, isDirectory: true)
        let database: MacBrainDatabase? = backing == .database
            ? try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
            : nil
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"), database: database
        )
        try await repository.bootstrap()
        for (kind, documents) in sources {
            var record = ConnectorRecord(
                kind: kind, displayName: kind.displayName,
                configuration: .init(initialSyncCompleted: true), status: .ready, lastSuccessfulSync: now
            )
            _ = try await repository.commitSourceGeneration(record: record, documents: documents(record.id))
            if syncing {
                record.status = .syncing
                try await repository.save(record)
            }
        }
        return Self(
            repository: repository,
            service: ConnectorQueryService(repository: repository, now: { now }, timeZone: { london })
        )
    }
}

private func document(_ source: UUID, _ id: String, _ title: String, _ metadata: [String: String], text: String = "") -> ConnectorDocument {
    ConnectorDocument(
        connectorID: source, externalID: id, title: title, text: text.isEmpty ? title : text,
        sourceLabel: "fixture", createdAt: now, modifiedAt: now, metadata: metadata
    )
}

private let sentDate = "2026-12-21T09:00:00Z"

private func probeMail(_ source: UUID) -> [ConnectorDocument] {
    [
        document(source, "1", "Alert", ["sender": "alerts@bank.com", "sentDate": sentDate]),
        document(source, "2", "Hi", ["sender": "alice@x.com", "senderName": "Alice Smith", "sentDate": sentDate]),
        document(source, "3", "Pay", ["sender": "service@paypal.com", "senderName": "PayPal", "sentDate": sentDate]),
        document(source, "4", "Yo", ["sender": "sam@x.com", "senderName": "Samuel Lee", "sentDate": sentDate]),
        document(source, "5", "Hola", ["sender": "jose@x.com", "senderName": "José Álvarez", "sentDate": sentDate]),
        document(source, "6", "Namaste", ["sender": "rahul@x.com", "senderName": "राहुल", "sentDate": sentDate]),
        document(source, "7", "NFD", ["sender": "j2@x.com", "senderName": "Jose\u{301} Decomposed", "sentDate": sentDate]),
        document(source, "8", "Legacy", ["sender": "al@x.com", "senderName": "Al", "sentDate": "21/12/2026 09:00"]),
        document(source, "9", "June news", ["sender": "news@x.com", "sentDate": "2026-06-10T09:00:00Z"]),
    ]
}

private func probeCalendar(_ source: UUID) -> [ConnectorDocument] {
    [
        document(source, "trip", "Trip", [
            "start": "2026-12-20T00:00:00Z", "end": "2026-12-29T00:00:00Z", "allDay": "true",
            "startDay": "2026-12-20", "endDay": "2026-12-28",
        ]),
        document(source, "call", "Sales call", [
            "start": "2026-12-25T09:00:00Z", "end": "2026-12-25T10:00:00Z", "attendees": "Bob",
        ]),
        document(source, "one-on-one", "1:1 Riya", ["start": "2026-12-25T11:00:00Z", "end": "2026-12-25T11:30:00Z"]),
        document(source, "past", "Retro", ["start": "2026-12-18T15:00:00Z", "end": "2026-12-18T16:00:00Z"]),
        document(source, "june", "Planning", ["start": "2026-06-15T09:00:00Z", "end": "2026-06-15T10:00:00Z"]),
        document(source, "monday", "Standup", ["start": "2026-12-21T09:00:00Z", "end": "2026-12-21T09:15:00Z"]),
    ]
}

private func mailSubjects(_ execution: StructuredQueryExecution<MailItem>) -> [String]? {
    guard case .result(let result, _) = execution else { return nil }
    return result.items.map(\.subject)
}

// MARK: - 1. Whole-token, Unicode-folded names on both paths

struct StructuredNameMatchingTests {
    @Test("Names match whole tokens, folded the same on both paths", arguments: RoundOneBacking.allCases)
    func names(backing: RoundOneBacking) async throws {
        let fixture = try await RoundOneFixture.make(backing, sources: [(.appleMail, probeMail)])
        let repository = fixture.repository
        // "Al" is not "Alice" nor "alerts@…"; without a date the legacy
        // message whose date is not yet a UTC instant is still listed.
        #expect(mailSubjects(await repository.mail(from: "Al", in: nil, now: now)) == ["Legacy"])
        #expect(mailSubjects(await repository.mail(from: "al", in: nil, now: now)) == ["Legacy"])
        // A prefix only when nothing matches whole, and only from 3 letters.
        #expect(mailSubjects(await repository.mail(from: "Sam", in: nil, now: now)) == ["Yo"])
        for spelling in ["jose", "José", "JOSÉ", "Jose", "Jose\u{301}"] {
            #expect(
                Set(mailSubjects(await repository.mail(from: spelling, in: nil, now: now)) ?? []) == ["Hola", "NFD"],
                "\(spelling)"
            )
        }
        #expect(mailSubjects(await repository.mail(from: "राहुल", in: nil, now: now)) == ["Namaste"])
        #expect(mailSubjects(await repository.mail(from: "Alice Smith", in: nil, now: now)) == ["Hi"])
        #expect(mailSubjects(await repository.mail(from: "Smith Alice", in: nil, now: now)) == ["Hi"])
        #expect(mailSubjects(await repository.mail(from: "bank", in: nil, now: now)) == ["Alert"])
        #expect(mailSubjects(await repository.mail(from: "Zed", in: nil, now: now)) == [])
    }

    @Test("Attendees come from the attendee field or whole words of the title", arguments: RoundOneBacking.allCases)
    func attendees(backing: RoundOneBacking) async throws {
        let fixture = try await RoundOneFixture.make(backing, sources: [(.calendar, probeCalendar)])
        let friday = StructuredDateFilter(named: try #require(resolver().resolve("friday")), timeZone: london)
        func titles(_ attendee: String) async -> [String]? {
            guard case .result(let result, _) = await fixture.repository.events(
                in: friday, attendee: attendee, now: now
            ) else { return nil }
            return result.items.map(\.title)
        }
        #expect(await titles("Al") == [])
        #expect(await titles("Bob") == ["Sales call"])
        #expect(await titles("riya") == ["1:1 Riya"])
        // A title word is matched whole, never by prefix.
        #expect(await titles("Sal") == [])
    }

    @Test
    func theMatcherNormalisesBothSides() {
        #expect(StructuredNameMatcher.tokens("riya.shah@Example.COM") == ["riya", "shah", "example", "com"])
        #expect(StructuredNameMatcher.tokens("Ｒｉｙａ") == ["riya"])
        #expect(StructuredNameMatcher.tier(query: "Al", fields: ["alerts@bank.com"]) == .none)
        #expect(StructuredNameMatcher.tier(query: "Sam", fields: ["Samuel Lee"]) == .prefix)
        #expect(StructuredNameMatcher.tier(query: "Lee", fields: ["Samuel Lee"]) == .exact)
        #expect(StructuredNameMatcher.tier(query: "Sal", fields: [], exactOnlyFields: ["Sales call"]) == .none)
    }
}

// MARK: - 2, 8, 9, 11. Routing

struct StructuredRoutingRoundOneTests {
    @Test
    func sinceReachesIntoThePast() throws {
        guard case .events(let june)? = structured("how many meetings since June") else {
            Issue.record("not an events query"); return
        }
        #expect(june.range?.bound == .since)
        #expect(june.range?.named.firstDay == "2026-06-01")
        guard case .events(let monday)? = structured("Meetings since Monday") else {
            Issue.record("not an events query"); return
        }
        #expect(monday.range?.named.firstDay == "2026-12-21")
        guard case .reminders(let done)? = structured("reminders completed since Friday") else {
            Issue.record("not a reminders query"); return
        }
        #expect(done.range?.named.firstDay == "2026-12-18")
    }

    @Test(
        "Requests to summarise, explain or describe are not listings",
        arguments: [
            "summarize my emails from last week",
            "summarise my emails from today",
            "explain the meetings on Friday",
            "describe my notes from yesterday",
        ]
    )
    func contentRequests(prompt: String) {
        #expect(structured(prompt) == nil, "\(prompt)")
    }

    @Test
    func aNameMonthAfterFromIsASenderFirst() throws {
        guard case .mail(let mail)? = structured("emails from June") else { Issue.record("no"); return }
        #expect(mail.sender == "June")
        #expect(mail.range == nil)
        #expect(mail.monthIfNoSender?.named.firstDay == "2026-06-01")
        guard case .messages(let messages)? = structured("messages from May") else { Issue.record("no"); return }
        #expect(messages.person == "May")
        #expect(messages.monthIfNoSender?.named.firstDay == "2026-05-01")
        // Not a name month: the month.
        guard case .mail(let december)? = structured("emails from December") else { Issue.record("no"); return }
        #expect(december.sender == nil)
        #expect(december.range?.named.firstDay == "2026-12-01")
    }

    @Test
    func messagesTheUserSent() throws {
        guard case .messages(let sent)? = structured("how many messages did I send yesterday") else {
            Issue.record("no"); return
        }
        #expect(sent.byMe)
        #expect(sent.person == nil)
        guard case .messages(let to)? = structured("messages to Sam last week") else { Issue.record("no"); return }
        #expect(to.byMe)
        #expect(to.person == "Sam")
        guard case .messages(let from)? = structured("messages from Sam last week") else { Issue.record("no"); return }
        #expect(!from.byMe)
    }
}

// MARK: - 3, 4, 8, 10, 11, 15. Answers

struct StructuredAnswerRoundOneTests {
    @Test
    func aCountOutsideTheCalendarWindowSaysWhatIsIndexed() async throws {
        let fixture = try await RoundOneFixture.make(.database, sources: [(.calendar, probeCalendar)])
        let answer = await fixture.service.answer(
            for: try #require(structured("how many meetings did I have in 2023")), scope: nil
        )
        #expect(answer.fallbackScope == nil)
        #expect(answer.text.hasPrefix("Apple Calendar is indexed from "))
        #expect(answer.text.contains("That period is outside it"))
        #expect(!answer.text.contains("no events"))
    }

    @Test
    func aRangeBeyondTheRecurringWindowSaysHowRepeatsAreListed() async throws {
        let fixture = try await RoundOneFixture.make(.database, sources: [(.calendar, probeCalendar)])
        let answer = await fixture.service.answer(
            for: try #require(structured("how many meetings since June")), scope: nil
        )
        #expect(answer.text.hasPrefix("You have 6 events since Monday 1 June."))
        #expect(answer.text.contains("### Show events\n- "))
        #expect(answer.text.contains("Repeating events are listed by occurrence only from"))
    }

    @Test
    func aPastRangeIsInThePastTense() async throws {
        let fixture = try await RoundOneFixture.make(.database, sources: [(.calendar, probeCalendar)])
        let answer = await fixture.service.answer(
            for: try #require(structured("What meetings did I have last Friday?")), scope: nil
        )
        #expect(answer.text.hasPrefix("You had 1 event on Friday 18 December:"))
    }

    @Test
    func aSourceStillSyncingIsNotAnsweredWithNothing() async throws {
        let fixture = try await RoundOneFixture.make(
            .database, sources: [(.calendar, probeCalendar)], syncing: true
        )
        // Nothing is on 5 January; the sync under way may still bring it.
        let answer = await fixture.service.answer(
            for: try #require(structured("What meetings do I have on 5 January?")), scope: nil
        )
        #expect(answer.fallbackScope == .init(kinds: nil))
    }

    @Test
    func aMissingSenderNamedLikeAMonthIsReadAsTheMonth() async throws {
        let fixture = try await RoundOneFixture.make(.database, sources: [(.appleMail, probeMail)])
        let answer = await fixture.service.answer(
            for: try #require(structured("emails from June")), scope: [.appleMail]
        )
        #expect(answer.text.hasPrefix("I found 1 email between Monday 1 June and Tuesday 30 June:"))
        #expect(answer.text.contains("No email is from anyone called “June”, so I read it as the month."))

        let withJune = try await RoundOneFixture.make(.database, sources: [(.appleMail, { source in
            probeMail(source) + [document(source, "j", "Hello from June", [
                "sender": "june@x.com", "senderName": "June Park", "sentDate": sentDate,
            ])]
        })])
        let sender = await withJune.service.answer(
            for: try #require(structured("emails from June")), scope: [.appleMail]
        )
        #expect(sender.text.hasPrefix("You got 1 email from June:"))
        #expect(sender.text.contains("Hello from June"))
    }

    @Test("A reminder with only a date is not overdue on its day", arguments: RoundOneBacking.allCases)
    func dateOnlyReminders(backing: RoundOneBacking) async throws {
        let fixture = try await RoundOneFixture.make(backing, sources: [(.reminders, { source in [
            // Midnight in London: due today, date only.
            document(source, "today", "Water plants", ["due": "2026-12-22T00:00:00Z", "completed": "false"]),
            document(source, "yesterday", "Pay rent", ["due": "2026-12-21T00:00:00Z", "completed": "false"]),
            document(source, "morning", "Call bank", ["due": "2026-12-22T08:00:00Z", "completed": "false"]),
        ]})])
        guard case .result(let result, _) = await fixture.repository.reminders(
            status: .overdue, dueIn: nil, now: now, timeZone: london
        ) else { Issue.record("no result"); return }
        #expect(result.items.map(\.title) == ["Pay rent", "Call bank"])

        let answer = await fixture.service.answer(
            for: try #require(structured("what's due today")), scope: nil
        )
        #expect(answer.text.contains("Water plants · due Tue 22 Dec [S"))
        #expect(answer.text.contains("Call bank · was due Tue 22 Dec, 08:00 [S"))
    }

    @Test("Messages the user sent are counted from their own lines", arguments: RoundOneBacking.allCases)
    func messagesSentByMe(backing: RoundOneBacking) async throws {
        let fixture = try await RoundOneFixture.make(backing, sources: [(.messages, { source in [
            document(source, "sam", "Messages with Sam on 21 December 2026", [
                "chatName": "Sam", "participants": "sam@x.com", "senderOrHandle": "sam@x.com",
                "senders": "sam@x.com, Me", "date": "2026-12-21T08:00:00Z", "messageCount": "3",
            ], text: "Conversation: Sam\n\n[08:00] sam@x.com: hi\n[08:01] Me: hello\n[08:02] Me: lunch?"),
            document(source, "ana", "Messages with Ana on 21 December 2026", [
                "chatName": "Ana", "participants": "ana@x.com", "senderOrHandle": "ana@x.com",
                "senders": "ana@x.com", "date": "2026-12-21T10:00:00Z", "messageCount": "4",
            ], text: "[10:00] ana@x.com: ping"),
        ]})])
        let answer = await fixture.service.answer(
            for: try #require(structured("how many messages did I send yesterday")), scope: [.messages]
        )
        #expect(answer.text.hasPrefix("You sent 2 messages in 1 conversation on Monday 21 December:"), "\(answer.text)")
        let to = await fixture.service.answer(
            for: try #require(structured("messages to Ana yesterday")), scope: [.messages]
        )
        // Ana wrote, the user did not: nothing the user sent her.
        #expect(to.fallbackScope == .init(kinds: [.messages]))
    }

    @Test
    func coverageNotesForMailAndSyncs() {
        let renderer = StructuredAnswerRenderer(now: now, timeZone: london)
        let start = ConnectorMetadataDate.instant("2025-03-01T00:00:00Z")!
        let coverage = StructuredCoverage(
            indexed: DateInterval(start: start, end: .distantFuture), mayBeIncomplete: true
        )
        #expect(renderer.coverageNotes(nil, coverage: coverage, kind: .appleMail) == [
            "Only Apple Mail items from Sat 1 Mar 2025 on are indexed. Anything outside it is not included.",
            "A sync is still running, so the newest items may be missing.",
        ])
        let lastYear = StructuredDateFilter(named: resolver().resolve("2024")!, timeZone: london)
        #expect(renderer.outsideCoverage(lastYear, coverage: coverage, kind: .appleMail)?
            .hasPrefix("Only Apple Mail items from Sat 1 Mar 2025 on are indexed.") == true)
    }
}

// MARK: - Cache policy

struct StructuredCachePolicyTests {
    @Test
    func typedOperationsAndDatedQuestionsAreNeverCached() throws {
        let operation = try #require(structured("emails from Riya last week"))
        #expect(ResponseCachePolicy.dependsOnCurrentDate(.structured(operation)))
        // Found by the resolver although the word list has no entry for it.
        #expect(ResponseCachePolicy.dependsOnCurrentDate("notes from 3/4/2026"))
        #expect(ResponseCachePolicy.dependsOnCurrentDate("what happened on 24 Dec"))
        #expect(!ResponseCachePolicy.dependsOnCurrentDate("What is the capital of Japan?"))
    }
}
