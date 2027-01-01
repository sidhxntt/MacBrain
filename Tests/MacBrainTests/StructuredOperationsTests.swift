import Foundation
import Testing
@testable import MacBrain

/// Tuesday 22 December 2026, 10:00 in London (UTC in winter).
private let tuesday = ConnectorMetadataDate.instant("2026-12-22T10:00:00Z")!
private let london = TimeZone(identifier: "Europe/London")!

private func instant(_ text: String) -> Date { ConnectorMetadataDate.instant(text)! }

private func resolver(now: Date = tuesday, timeZone: TimeZone = london) -> DatePhraseResolver {
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = Locale(identifier: "en_GB")
    calendar.firstWeekday = 2
    return DatePhraseResolver(now: { now }, calendar: calendar, timeZone: timeZone)
}

private func planner() -> LocalQueryPlanner { LocalQueryPlanner(dateResolver: resolver()) }

private func plan(_ prompt: String, records: [ConnectorRecord] = []) -> LocalQueryPlan {
    planner().plan(prompt: prompt, records: records, conversation: [])
}

private func structured(_ prompt: String) -> StructuredOperation? {
    guard case .connector(.structured(let operation), _) = plan(prompt) else { return nil }
    return operation
}

// MARK: - Routing

struct StructuredRoutingTests {
    @Test
    func meetingsOnAWeekdayAreAnEventsQuery() throws {
        let operation = try #require(structured("What meetings do I have on Friday?"))
        guard case .events(let query) = operation else { Issue.record("\(operation)"); return }
        #expect(query.range?.named.firstDay == "2026-12-25")
        #expect(query.range?.bound == .within)
        #expect(query.attendee == nil)
        #expect(query.presentation == .list)
        #expect(plan("What meetings do I have on Friday?") == .connector(.structured(operation), scope: nil))
    }

    @Test
    func emailsFromAPersonInARange() throws {
        let operation = try #require(structured("emails from Riya last week"))
        guard case .mail(let query) = operation else { Issue.record("\(operation)"); return }
        #expect(query.sender == "Riya")
        #expect(query.recipient == nil)
        #expect([query.range?.named.firstDay, query.range?.named.lastDay] == ["2026-12-14", "2026-12-20"])
        #expect(query.order == .newestFirst)
        // "emails" names Mail, so that is the question's own scope.
        #expect(plan("emails from Riya last week") == .connector(.structured(operation), scope: [.appleMail]))
        guard case .mail(let address)? = structured("Show me the mail from riya.shah@example.com since Monday") else {
            Issue.record("not a mail query"); return
        }
        #expect(address.sender == "riya.shah@example.com")
        #expect(address.range?.bound == .since)
    }

    @Test
    func remindersByStatus() throws {
        guard case .reminders(let overdue)? = structured("How many reminders are overdue?") else {
            Issue.record("not a reminders query"); return
        }
        #expect(overdue.status == .overdue)
        #expect(overdue.presentation == .count)
        #expect(overdue.range == nil)

        guard case .reminders(let done)? = structured("Which reminders did I complete last week?") else {
            Issue.record("not a reminders query"); return
        }
        #expect(done.status == .completed)
        #expect(done.range?.named.firstDay == "2026-12-14")

        guard case .reminders(let due)? = structured("what's on my todo list for tomorrow") else {
            Issue.record("not a reminders query"); return
        }
        #expect(due.status == .incomplete)
        #expect(due.range?.named.firstDay == "2026-12-23")
    }

    @Test
    func messagesNotesAndPeople() throws {
        guard case .messages(let texted)? = structured("Who texted me yesterday?") else {
            Issue.record("not a messages query"); return
        }
        #expect(texted.range?.named.firstDay == "2026-12-21")
        #expect(texted.person == nil)
        guard case .messages(let mom)? = structured("messages from Mom on Sunday") else {
            Issue.record("not a messages query"); return
        }
        #expect(mom.person == "Mom")
        // A bare weekday asked about history is the latest one.
        #expect(mom.range?.named.firstDay == "2026-12-20")

        guard case .notes(let november)? = structured("Which notes did I edit in November?") else {
            Issue.record("not a notes query"); return
        }
        #expect(november.range?.named.firstDay == "2026-11-01")
        guard case .notes(let changed)? = structured("Which notes did I change last month?") else {
            Issue.record("not a notes query"); return
        }
        #expect(changed.range?.named.firstDay == "2026-11-01")
        guard case .reminders(let due)? = structured("What's due tomorrow?") else {
            Issue.record("not a reminders query"); return
        }
        #expect(due.status == .incomplete)
        #expect(due.range?.named.firstDay == "2026-12-23")
        guard case .notes(let work)? = structured("Show my notes in the Work folder") else {
            Issue.record("not a notes query"); return
        }
        #expect(work.folder == "Work")
        #expect(work.range == nil)
    }

    @Test
    func orderAndLimitWords() throws {
        guard case .mail(let latest)? = structured("What was the latest email from Riya?") else {
            Issue.record("not a mail query"); return
        }
        #expect(latest.order == .newestFirst)
        #expect(latest.limit == 1)
        #expect(latest.range == nil)

        guard case .events(let next)? = structured("When is my next meeting with Riya?") else {
            Issue.record("not an events query"); return
        }
        #expect(next.attendee == "Riya")
        #expect(next.range?.bound == .upcoming)
        #expect(next.range?.lowerBound == tuesday)
        #expect(next.limit == 1)

        guard case .mail(let lastFive)? = structured("last 5 emails from Riya") else {
            Issue.record("not a mail query"); return
        }
        #expect(lastFive.limit == 5)

        // "last" inside "last week" is the date, not an order.
        guard case .mail(let week)? = structured("emails from Riya last week") else {
            Issue.record("not a mail query"); return
        }
        #expect(week.limit == StructuredQueryLimits.defaultItems)
    }

    @Test
    func boundsAndCompoundPhrases() throws {
        guard case .mail(let since)? = structured("emails since June") else { Issue.record("no"); return }
        #expect(since.range?.bound == .since)
        #expect(since.range?.lowerBound == instant("2026-06-01T00:00:00Z").addingTimeInterval(-3_600))
        #expect(since.range?.upperBound == nil)
        guard case .events(let next)? = structured("meetings on Friday next week") else { Issue.record("no"); return }
        #expect(next.range?.named.firstDay == "2027-01-01")
        guard case .events(let explicit)? = structured("What meetings did I have on 3 December 2026?") else {
            Issue.record("no"); return
        }
        #expect(explicit.range?.named.firstDay == "2026-12-03")
    }

    @Test(
        "Content questions and questions without a filter are not typed operations",
        arguments: [
            "What did Riya say about the budget last week?",
            "Summarize the emails from Riya about the launch",
            "when is my dentist appointment",
            "What is a meeting?",
            "What meetings do I have?",
            "What happened in the 2024 Olympics opening events?",
            "notes about the march to the sea",
            "What does my calendar say about the offsite agenda on Friday?",
        ]
    )
    func notStructured(prompt: String) {
        if case .connector(.structured, _) = plan(prompt) {
            Issue.record("routed to a typed operation: \(prompt)")
        }
    }

    @Test
    func aNamedSourceThatIsNotOneConnectorIsNotTyped() {
        if case .connector(.structured, _) = plan("notes and mail from last week") {
            Issue.record("two named sources routed to one operation")
        }
        // A named source other than the five is left alone.
        if case .connector(.structured, _) = plan("my browser history from yesterday") {
            Issue.record("browser history routed")
        }
    }

    @Test
    func personalNounsScopeTheSinglePurposeOperations() {
        #expect(plan("What's my next meeting?") == .connector(.nextEvent, scope: [.calendar]))
        #expect(plan("What's my next appointment?") == .connector(.nextEvent, scope: [.calendar]))
        #expect(plan("What's the latest email?") == .connector(.newest(limit: 1), scope: [.appleMail]))
        #expect(plan("show the newest text message") == .connector(.newest(limit: 1), scope: [.messages]))
        // A generic noun without a first-person word is not a source.
        #expect(plan("What is the latest event in Formula 1?") == .evidenceSearch(scope: nil))
    }
}

// MARK: - Operations against the index

struct StructuredOperationTests {
    enum Backing: CaseIterable { case database, inMemory }

    @Test("Events overlap the range by instant or by local day", arguments: Backing.allCases)
    func eventsInARange(backing: Backing) async throws {
        let fixture = try await OperationFixture.make(backing: backing)
        let friday = try #require(resolver().resolve("friday"))
        let range = StructuredDateFilter(named: friday, timeZone: london)
        let execution = await fixture.repository.events(in: range, attendee: nil, now: tuesday)
        guard case .result(let result, _) = execution else { Issue.record("\(execution)"); return }
        #expect(result.items.map(\.title) == ["Late night call", "Christmas", "Standup", "Weekly sync"])
        #expect(result.totalCount == 4)

        let withRiya = await fixture.repository.events(in: range, attendee: "riya", now: tuesday)
        guard case .result(let riya, _) = withRiya else { Issue.record("\(withRiya)"); return }
        #expect(riya.items.map(\.title) == ["Standup"])
    }

    @Test("A legacy date that is not a UTC instant never matches", arguments: Backing.allCases)
    func legacyDatesAreIgnored(backing: Backing) async throws {
        let fixture = try await OperationFixture.make(backing: backing)
        let execution = await fixture.repository.notes(modifiedIn: nil, now: tuesday)
        guard case .result(let result, _) = execution else { Issue.record("\(execution)"); return }
        // The legacy "Monday, 21 December 2026 at 09:00" note is left out of
        // dated questions; with no range it still lists, last.
        #expect(result.items.first?.title == "Budget plan")
        let december = StructuredDateFilter(named: try #require(resolver().resolve("december")), timeZone: london)
        let dated = await fixture.repository.notes(modifiedIn: december, now: tuesday)
        guard case .result(let inDecember, _) = dated else { Issue.record("\(dated)"); return }
        #expect(!inDecember.items.map(\.title).contains("Legacy note"))
        #expect(inDecember.items.map(\.title) == ["Budget plan"])

        let mail = await fixture.repository.mail(from: "legacy", in: december, now: tuesday)
        guard case .result(let legacyMail, _) = mail else { Issue.record("\(mail)"); return }
        #expect(legacyMail.totalCount == 0)
    }

    @Test("Mail filters by sender name or address, recipient and sent date", arguments: Backing.allCases)
    func mailFilters(backing: Backing) async throws {
        let fixture = try await OperationFixture.make(backing: backing)
        let lastWeek = StructuredDateFilter(named: try #require(resolver().resolve("last week")), timeZone: london)
        let byName = await fixture.repository.mail(from: "riya", in: lastWeek, now: tuesday)
        guard case .result(let names, _) = byName else { Issue.record("\(byName)"); return }
        #expect(names.items.map(\.subject) == ["Budget numbers", "Launch plan"])
        #expect(names.items.first?.sender == "Riya Shah <riya@example.com>")

        let byAddress = await fixture.repository.mail(from: "RIYA@EXAMPLE.COM", in: nil, now: tuesday)
        guard case .result(let addresses, _) = byAddress else { Issue.record("\(byAddress)"); return }
        #expect(addresses.totalCount == 3)

        let toTeam = await fixture.repository.mail(from: nil, to: "team", in: nil, now: tuesday)
        guard case .result(let team, _) = toTeam else { Issue.record("\(toTeam)"); return }
        #expect(team.items.map(\.subject) == ["Launch plan"])
    }

    @Test("Messages match a person and total the messages", arguments: Backing.allCases)
    func messagesWithAPerson(backing: Backing) async throws {
        let fixture = try await OperationFixture.make(backing: backing)
        let execution = await fixture.repository.messages(from: "mom", in: nil, now: tuesday)
        guard case .result(let result, _) = execution else { Issue.record("\(execution)"); return }
        #expect(result.totalCount == 2)
        #expect(result.totalMessages == 7)
        #expect(result.items.first?.title == "Messages with Mom on 21 December 2026")
    }

    @Test("Reminders by status", arguments: Backing.allCases)
    func reminderStatuses(backing: Backing) async throws {
        let fixture = try await OperationFixture.make(backing: backing)
        let overdue = await fixture.repository.reminders(status: .overdue, dueIn: nil, now: tuesday)
        guard case .result(let late, _) = overdue else { Issue.record("\(overdue)"); return }
        #expect(late.items.map(\.title) == ["Renew passport", "Pay rent"])

        let tomorrow = StructuredDateFilter(named: try #require(resolver().resolve("tomorrow")), timeZone: london)
        let due = await fixture.repository.reminders(status: .incomplete, dueIn: tomorrow, now: tuesday)
        guard case .result(let dueTomorrow, _) = due else { Issue.record("\(due)"); return }
        #expect(dueTomorrow.items.map(\.title) == ["Buy flowers"])

        let lastWeek = StructuredDateFilter(named: try #require(resolver().resolve("last week")), timeZone: london)
        let completed = await fixture.repository.reminders(
            status: .completed, dueIn: lastWeek, order: .newestFirst, now: tuesday
        )
        guard case .result(let done, _) = completed else { Issue.record("\(completed)"); return }
        #expect(done.items.map(\.title) == ["File taxes"])
    }

    @Test("A series document whose occurrence is indexed is not listed twice", arguments: Backing.allCases)
    func seriesDuplicates(backing: Backing) async throws {
        let fixture = try await OperationFixture.make(backing: backing)
        let execution = await fixture.repository.events(in: nil, attendee: "team", now: tuesday)
        guard case .result(let result, _) = execution else { Issue.record("\(execution)"); return }
        #expect(result.items.map(\.title) == ["Weekly sync"])
        #expect(result.items.first?.document.externalID == "weekly|2026-12-25T15:00:00Z")

        let june = StructuredDateFilter(named: try #require(resolver().resolve("june 2027")), timeZone: london)
        let distant = await fixture.repository.events(in: june, attendee: nil, now: tuesday)
        guard case .result(let birthday, _) = distant else { Issue.record("\(distant)"); return }
        #expect(birthday.items.map(\.title) == ["Birthday"])
    }
}

// MARK: - Answers

struct StructuredAnswerTests {
    @Test
    func anEventsAnswerStatesTheRangeAndCitesEachEvent() async throws {
        let fixture = try await OperationFixture.make(backing: .database)
        let answer = await fixture.service.answer(
            for: try #require(structured("What meetings do I have on Friday?")),
            scope: nil
        )
        #expect(answer.fallbackScope == nil)
        #expect(answer.text.hasPrefix("You have 4 events on Friday 25 December:"))
        #expect(answer.text.contains("- Late night call · Thu 24 Dec, 23:30 – Fri 25 Dec, 00:30 [S1]"))
        #expect(answer.text.contains("- Christmas · Fri 25 Dec, all day [S2]"))
        #expect(answer.text.contains("- Standup · Fri 25 Dec, 09:30–10:00 · Orbit Room · with Riya Shah, Cora Vale [S3]"))
        #expect(answer.text.contains("### Sources\n- [S1] [calendar] Late night call\n- [S2] [calendar] Christmas"))
        #expect(answer.evidence.map(\.citationID) == ["S1", "S2", "S3", "S4"])
        #expect(answer.documents.map(\.title) == answer.evidence.map(\.sourceTitle))
    }

    @Test
    func aWeekIsStatedAsBetweenItsDays() async throws {
        let fixture = try await OperationFixture.make(backing: .database)
        let answer = await fixture.service.answer(
            for: try #require(structured("emails from Riya last week")),
            scope: [.appleMail]
        )
        #expect(answer.text.hasPrefix("You got 2 emails from Riya between Monday 14 December and Sunday 20 December:"))
        #expect(answer.text.contains("Budget numbers · from Riya Shah · Fri 18 Dec, 09:00 [S1]"))
    }

    @Test
    func anAmbiguousWeekdaySaysWhichReadingWasUsed() async throws {
        let fixture = try await OperationFixture.make(backing: .database)
        let answer = await fixture.service.answer(
            for: try #require(structured("What meetings do I have next Friday?")),
            scope: nil
        )
        // Nothing is on 1 January, and the Calendar index covers that day:
        // the empty list is the answer, with the reading it used.
        #expect(answer.fallbackScope == nil)
        #expect(answer.text.hasPrefix("You have no events on Friday 1 January 2027."))
        #expect(answer.text.contains("I read “next Friday” as Fri 1 Jan 2027"))

        let renderer = StructuredAnswerRenderer(now: tuesday, timeZone: london)
        let nextFriday = try #require(resolver().bestMatch(in: "next Friday"))
        let note = renderer.ambiguityNote(StructuredDateFilter(match: nextFriday, timeZone: london))
        #expect(note == "I read “next Friday” as Fri 1 Jan 2027, in next week. If you meant the coming one, that is Fri 25 Dec.")
    }

    @Test
    func aCountWithOnlyAStatusIsAnsweredEvenWhenZero() async throws {
        let fixture = try await OperationFixture.make(backing: .database)
        let overdue = await fixture.service.answer(
            for: try #require(structured("How many reminders are overdue?")),
            scope: [.reminders]
        )
        #expect(overdue.text.hasPrefix("You have 2 overdue reminders:"))
        #expect(overdue.text.contains("Pay rent · was due Sun 20 Dec, 09:00 · list: Home [S2]"))

        let none = await fixture.service.answer(
            for: .reminders(ReminderQuery(status: .overdue, range: StructuredDateFilter(
                named: try #require(resolver().resolve("tomorrow")), timeZone: london
            ), presentation: .count)),
            scope: [.reminders]
        )
        #expect(none.fallbackScope == nil)
        #expect(none.text == "You have no overdue reminders due on Wednesday 23 December.")
    }

    @Test
    func aConnectorTheQuestionOnlyImpliedFallsBackWhenItIsNotConnected() async throws {
        let fixture = try await OperationFixture.make(backing: .database, kinds: [.appleNotes])
        let implied = await fixture.service.answer(
            for: try #require(structured("What meetings do I have on Friday?")),
            scope: nil
        )
        #expect(implied.fallbackScope == .init(kinds: nil))

        let named = await fixture.service.answer(
            for: try #require(structured("emails from Riya last week")),
            scope: [.appleMail]
        )
        #expect(named.fallbackScope == nil)
        #expect(named.text == "Apple Mail isn’t connected. Connect it in Sources first.")
    }
}

// MARK: - Responder

struct StructuredResponderTests {
    @Test
    func aTypedAnswerIsTracedWithItsCitedDocuments() async throws {
        let fixture = try await OperationFixture.make(backing: .database)
        let traces = StructuredTraceBox()
        let responder = fixture.responder(trace: traces.sink)
        let answer = try await responder.respond(to: "What meetings do I have on Friday?")
        let trace = try #require(traces.traces.first)
        #expect(trace.terminal == "connector-query")
        #expect(trace.route == "connector-query")
        #expect(trace.evidence.map(\.citationID) == ["S1", "S2", "S3", "S4"])
        #expect(trace.citations.map(\.item.documentTitle) == ["Late night call", "Christmas", "Standup", "Weekly sync"])
        #expect(trace.evidence.allSatisfy { $0.item.connectorKind == "calendar" })
        #expect(answer == trace.answer)
        #expect(EvalScoring.completedTerminals.contains(trace.terminal))
    }

    @Test
    func aNameThatMatchesNothingFallsBackToEvidenceSearch() async throws {
        let fixture = try await OperationFixture.make(backing: .database)
        let traces = StructuredTraceBox()
        let responder = fixture.responder(trace: traces.sink)
        // "emails" names Mail, so the search stays in Mail.
        _ = try await responder.respond(to: "emails from Zed last week")
        let named = try #require(traces.traces.last)
        #expect(named.route == "structured-fallback")
        #expect(named.plan == .evidenceSearch(scope: [.appleMail]))
        #expect(named.retrievalRan)

        // "meetings" only implies Calendar: the search is not narrowed, so
        // acceptance decides as for any question.
        _ = try await responder.respond(to: "meetings with Zed tomorrow")
        let implied = try #require(traces.traces.last)
        #expect(implied.route == "structured-fallback")
        #expect(implied.plan == .evidenceSearch(scope: nil))
        #expect(!implied.answer.contains(StreamingChatResponder.scopedNoEvidenceMessage))
    }

    @Test
    func anEmptyDayInsideTheCalendarWindowIsItselfTheAnswer() async throws {
        let fixture = try await OperationFixture.make(backing: .database)
        let traces = StructuredTraceBox()
        let responder = fixture.responder(trace: traces.sink)
        let answer = try await responder.respond(to: "What meetings do I have tomorrow?")
        #expect(answer == "You have no events on Wednesday 23 December.")
        #expect(traces.traces.last?.terminal == "connector-query")
    }
}

// MARK: - Fixture

final class StructuredTraceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [RetrievalTrace] = []
    var traces: [RetrievalTrace] { lock.withLock { stored } }
    var sink: RetrievalTraceSink { { trace in self.lock.withLock { self.stored.append(trace) } } }
}

struct OperationFixture {
    let repository: LocalSourceRepository
    let service: ConnectorQueryService
    let directory: URL

    static func make(
        backing: StructuredOperationTests.Backing,
        kinds: Set<SourceConnectorKind> = [.calendar, .appleMail, .messages, .reminders, .appleNotes]
    ) async throws -> Self {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "macbrain-structured-operations-" + UUID().uuidString, isDirectory: true
        )
        let database: MacBrainDatabase? = switch backing {
        case .database: try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        case .inMemory: nil
        }
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        for kind in kinds {
            let record = ConnectorRecord(
                kind: kind,
                displayName: kind.displayName,
                configuration: .init(initialSyncCompleted: true),
                status: .ready,
                lastSuccessfulSync: tuesday
            )
            _ = try await repository.commitSourceGeneration(record: record, documents: documents(kind, record.id))
        }
        return Self(
            repository: repository,
            service: ConnectorQueryService(repository: repository, now: { tuesday }, timeZone: { london }),
            directory: directory
        )
    }

    func responder(trace: @escaping RetrievalTraceSink) -> StreamingChatResponder {
        StreamingChatResponder(
            provider: UnavailableProvider(),
            repository: repository,
            selectedModel: { "controlled-chat" },
            fallback: NoFallback(),
            systemProfileProvider: FixedProfile(),
            liveContextProvider: LocalLiveMacContextProvider(),
            providerStatusTimeout: .seconds(1),
            queryPlanner: LocalQueryPlanner(dateResolver: resolver()),
            connectorQueryService: service,
            retrievalTrace: trace
        )
    }

    static func document(
        _ id: UUID, _ externalID: String, _ title: String, text: String = "",
        label: String, metadata: [String: String]
    ) -> ConnectorDocument {
        ConnectorDocument(
            connectorID: id, externalID: externalID, title: title,
            text: text.isEmpty ? "\(title) controlled text" : text,
            sourceLabel: label, createdAt: tuesday, modifiedAt: tuesday, metadata: metadata
        )
    }

    static func documents(_ kind: SourceConnectorKind, _ id: UUID) -> [ConnectorDocument] {
        switch kind {
        case .calendar:
            return [
                document(id, "standup", "Standup", label: "Calendar: Work", metadata: [
                    "start": "2026-12-25T09:30:00Z", "end": "2026-12-25T10:00:00Z",
                    "location": "Orbit Room", "attendees": "Riya Shah, Cora Vale", "calendar": "Work",
                ]),
                // Starts before Friday, runs into it.
                document(id, "late-call", "Late night call", label: "Calendar: Work", metadata: [
                    "start": "2026-12-24T23:30:00Z", "end": "2026-12-25T00:30:00Z", "calendar": "Work",
                ]),
                document(id, "christmas", "Christmas", label: "Calendar: Home", metadata: [
                    "start": "2026-12-25T00:00:00Z", "end": "2026-12-26T00:00:00Z", "allDay": "true",
                    "startDay": "2026-12-25", "endDay": "2026-12-25", "calendar": "Home",
                ]),
                document(id, "weekly|2026-12-25T15:00:00Z", "Weekly sync", label: "Calendar: Work", metadata: [
                    "start": "2026-12-25T15:00:00Z", "end": "2026-12-25T15:30:00Z", "attendees": "Team",
                ]),
                // The same occurrence as its own document above.
                document(id, "weekly|series", "Weekly sync", label: "Calendar: Work", metadata: [
                    "start": "2026-12-25T15:00:00Z", "end": "2026-12-25T15:30:00Z", "attendees": "Team",
                    "series": "true",
                ]),
                // A series whose next occurrence is too far off for its own document.
                document(id, "birthday|series", "Birthday", label: "Calendar: Home", metadata: [
                    "start": "2027-06-09T23:00:00Z", "end": "2027-06-10T23:00:00Z", "allDay": "true",
                    "startDay": "2027-06-10", "endDay": "2027-06-10", "series": "true",
                ]),
                document(id, "saturday", "Saturday brunch", label: "Calendar: Home", metadata: [
                    "start": "2026-12-26T11:00:00Z", "end": "2026-12-26T12:00:00Z",
                ]),
                document(id, "legacy-event", "Legacy event", label: "Calendar: Home", metadata: [
                    "start": "Friday, 25 December 2026 at 12:00", "end": "",
                ]),
            ]
        case .appleMail:
            return [
                document(id, "m1", "Budget numbers", label: "Apple Mail", metadata: [
                    "sender": "riya@example.com", "senderName": "Riya Shah", "sentDate": "2026-12-18T09:00:00Z",
                    "recipients": "me@example.com",
                ]),
                document(id, "m2", "Launch plan", label: "Apple Mail", metadata: [
                    "sender": "riya@example.com", "senderName": "Riya Shah", "sentDate": "2026-12-15T09:00:00Z",
                    "recipients": "team@example.com",
                ]),
                document(id, "m3", "Earlier note", label: "Apple Mail", metadata: [
                    "sender": "riya@example.com", "senderName": "Riya Shah", "sentDate": "2026-12-02T09:00:00Z",
                ]),
                document(id, "m4", "Newsletter", label: "Apple Mail", metadata: [
                    "sender": "news@example.com", "sentDate": "2026-12-16T09:00:00Z",
                ]),
                document(id, "m5", "Legacy mail", label: "Apple Mail", metadata: [
                    "sender": "legacy@example.com", "sentDate": "Wednesday, 16 December 2026 at 09:00:00",
                ]),
            ]
        case .messages:
            return [
                document(id, "chat:mom:2026-12-21:0", "Messages with Mom on 21 December 2026", label: "Messages: Mom",
                         metadata: [
                             "chatName": "Mom", "participants": "+44 7700 900123", "senderOrHandle": "Mom",
                             "date": "2026-12-21T08:00:00Z", "endDate": "2026-12-21T09:00:00Z", "messageCount": "4",
                         ]),
                document(id, "chat:mom:2026-12-19:0", "Messages with Mom on 19 December 2026", label: "Messages: Mom",
                         metadata: [
                             "chatName": "Mom", "participants": "+44 7700 900123", "senderOrHandle": "Mom",
                             "date": "2026-12-19T08:00:00Z", "endDate": "2026-12-19T09:00:00Z", "messageCount": "3",
                         ]),
                document(id, "chat:sam:2026-12-21:0", "Messages with Sam on 21 December 2026", label: "Messages: Sam",
                         metadata: [
                             "chatName": "Sam", "participants": "sam@example.com", "senderOrHandle": "sam@example.com",
                             "date": "2026-12-21T10:00:00Z", "messageCount": "9",
                         ]),
            ]
        case .reminders:
            return [
                document(id, "r1", "Pay rent", label: "Reminders: Home", metadata: [
                    "due": "2026-12-20T09:00:00Z", "completed": "false", "list": "Home",
                ]),
                document(id, "r2", "Renew passport", label: "Reminders: Home", metadata: [
                    "due": "2026-12-01T09:00:00Z", "completed": "false", "list": "Home",
                ]),
                document(id, "r3", "Buy flowers", label: "Reminders: Home", metadata: [
                    "due": "2026-12-23T09:00:00Z", "completed": "false", "list": "Home",
                ]),
                document(id, "r4", "File taxes", label: "Reminders: Work", metadata: [
                    "due": "2026-12-10T09:00:00Z", "completed": "true", "completedAt": "2026-12-16T12:00:00Z",
                ]),
                document(id, "r5", "Old chore", label: "Reminders: Home", metadata: [
                    "due": "", "completed": "false",
                ]),
            ]
        case .appleNotes:
            return [
                document(id, "n1", "Budget plan", text: "Wednesday 23 December: team meeting planned at 14:00.",
                         label: "Notes: Work", metadata: [
                             "modified": "2026-12-21T09:00:00Z", "folder": "Work", "account": "iCloud",
                         ]),
                document(id, "n2", "Recipes", label: "Notes: Home", metadata: [
                    "modified": "2026-11-05T09:00:00Z", "folder": "Home", "account": "iCloud",
                ]),
                document(id, "n3", "Legacy note", label: "Notes: Home", metadata: [
                    "modified": "Monday, 21 December 2026 at 09:00", "folder": "Home",
                ]),
            ]
        default:
            return []
        }
    }
}

private struct UnavailableProvider: InferenceProvider {
    func status() async -> InferenceProviderStatus { .runtimeMissing }
    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] { [] }
    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> { AsyncThrowingStream { $0.finish() } }
    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private struct NoFallback: ChatResponder {
    func respond(to prompt: String) async throws -> String { "fallback" }
}

private struct FixedProfile: SystemProfileProviding {
    func currentProfile() -> SystemProfile {
        SystemProfile(
            userDisplayName: "Controlled User", computerName: "Controlled Mac", hardwareModel: "MacTest,1",
            processor: "Test", memoryBytes: 1, operatingSystem: "macOS Test", totalDiskBytes: 1,
            availableDiskBytes: 1, localeIdentifier: "en_GB", timeZoneIdentifier: "Europe/London"
        )
    }
}
