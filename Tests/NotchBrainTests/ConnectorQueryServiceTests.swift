import Foundation
import Testing
@testable import NotchBrain

struct ConnectorQueryServiceTests {
    @Test
    func countAnswersFromVerifiedAuthorizedIndex() async throws {
        let fixture = try await ConnectorQueryFixture.make()

        let response = await fixture.service.response(
            for: .count,
            scope: [.appleNotes]
        )

        #expect(response.contains("3 notes"))
        #expect(response.contains("Apple Notes"))
    }

    @Test
    func multiSourceCountAggregatesOnlyRequestedVerifiedSources() async throws {
        let fixture = try await ConnectorQueryFixture.make()

        let response = await fixture.service.response(
            for: .count,
            scope: [.appleNotes, .appleMail]
        )

        #expect(response.contains("5 indexed items"))
        #expect(response.contains("Apple Mail"))
        #expect(response.contains("Apple Notes"))
    }

    @Test
    func countUsesTheLastVerifiedGenerationDuringAnInProgressRefresh() async throws {
        let fixture = try await ConnectorQueryFixture.make()

        // Simulate an interrupted refresh: documents have changed, but no new
        // verified generation has been published. A user-facing count must use
        // the committed index snapshot, not expose this partial state.
        try await fixture.database.replaceSourceDocuments(
            sourceID: fixture.notesID,
            documents: (0..<4).map { index in
                StoredDocument(
                    sourceID: fixture.notesID,
                    externalID: "refreshing-note-\(index)",
                    title: "Refreshing note \(index)",
                    text: "Refreshing note \(index)",
                    sourceLabel: "Notes: Personal"
                )
            }
        )

        let response = await fixture.service.response(for: .count, scope: [.appleNotes])

        #expect(response.contains("3 notes"))
        #expect(!response.contains("4 notes"))
    }

    @Test
    func unavailableStatesAreDistinguishedWithoutGuessing() async throws {
        let fixture = try await ConnectorQueryFixture.make()

        let disconnected = await fixture.service.response(for: .count, scope: [.contacts])
        let permission = await fixture.service.response(for: .count, scope: [.messages])
        let indexing = await fixture.service.response(for: .count, scope: [.photos])
        let empty = await fixture.service.response(for: .count, scope: [.books])

        #expect(disconnected.contains("isn’t connected"))
        #expect(permission.contains("permission"))
        #expect(permission.contains("not searchable"))
        #expect(indexing.contains("first searchable index"))
        #expect(empty.contains("0 books"))
        #expect(empty.contains("verified"))
    }

    @Test
    func newestResultIncludesTitleSourceAndStoredDate() async throws {
        let fixture = try await ConnectorQueryFixture.make()

        let response = await fixture.service.response(
            for: .newest(limit: 1),
            scope: [.appleNotes]
        )

        #expect(response.contains("Newest controlled note"))
        #expect(response.contains("Notes: Personal"))
        #expect(response.contains("Modified"))
    }

    @Test
    func calendarAndReminderOperationsRenderMetadataDates() async throws {
        let fixture = try await ConnectorQueryFixture.make()

        let event = await fixture.service.response(for: .nextEvent, scope: [.calendar])
        let reminder = await fixture.service.response(
            for: .firstDueReminder,
            scope: [.reminders]
        )

        #expect(event.contains("Next controlled event"))
        #expect(event.contains("Starts"))
        #expect(reminder.contains("First due controlled reminder"))
        #expect(reminder.contains("Due"))
    }
}

private struct ConnectorQueryFixture {
    let service: ConnectorQueryService
    let database: NotchBrainDatabase
    let notesID: UUID

    static func make() async throws -> Self {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "notchbrain-query-service-tests-" + UUID().uuidString,
            isDirectory: true
        )
        let database = try NotchBrainDatabase(
            url: directory.appendingPathComponent("macbrain.sqlite")
        )
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        let now = Date(timeIntervalSince1970: 1_780_000_000)

        let notesID = try await commit(
            repository: repository,
            kind: .appleNotes,
            documents: [
                ("Old note", now.addingTimeInterval(-300), [:]),
                ("Middle note", now.addingTimeInterval(-200), [:]),
                ("Newest controlled note", now.addingTimeInterval(-100), [:]),
            ],
            sourceLabel: "Notes: Personal"
        )
        _ = try await commit(
            repository: repository,
            kind: .appleMail,
            documents: [
                ("First mail", now.addingTimeInterval(-300), [:]),
                ("Second mail", now.addingTimeInterval(-200), [:]),
            ],
            sourceLabel: "Mail: Inbox"
        )
        _ = try await commit(
            repository: repository,
            kind: .books,
            documents: [],
            sourceLabel: "Apple Books"
        )
        _ = try await commit(
            repository: repository,
            kind: .calendar,
            documents: [
                (
                    "Past event",
                    now,
                    ["start": now.addingTimeInterval(-3_600).ISO8601Format()]
                ),
                (
                    "Next controlled event",
                    now,
                    ["start": now.addingTimeInterval(1_800).ISO8601Format()]
                ),
            ],
            sourceLabel: "Calendar: Work"
        )
        _ = try await commit(
            repository: repository,
            kind: .reminders,
            documents: [
                (
                    "Completed reminder",
                    now,
                    [
                        "completed": "true",
                        "due": now.addingTimeInterval(300).ISO8601Format(),
                    ]
                ),
                (
                    "First due controlled reminder",
                    now,
                    [
                        "completed": "false",
                        "due": now.addingTimeInterval(600).ISO8601Format(),
                    ]
                ),
            ],
            sourceLabel: "Reminders: Work"
        )

        let permissionRecord = ConnectorRecord(
            kind: .messages,
            displayName: "Messages",
            configuration: .init(),
            status: .needsAuthorization,
            lastError: "Full Disk Access required"
        )
        try await repository.save(permissionRecord)
        let indexingRecord = ConnectorRecord(
            kind: .photos,
            displayName: "Photos metadata",
            configuration: .init(),
            status: .syncing
        )
        try await repository.save(indexingRecord)

        return Self(
            service: ConnectorQueryService(repository: repository, now: { now }),
            database: database,
            notesID: notesID
        )
    }

    private static func commit(
        repository: LocalSourceRepository,
        kind: SourceConnectorKind,
        documents: [(title: String, modifiedAt: Date, metadata: [String: String])],
        sourceLabel: String
    ) async throws -> UUID {
        let record = ConnectorRecord(
            kind: kind,
            displayName: kind.displayName,
            configuration: .init(initialSyncCompleted: true),
            status: .ready,
            lastSuccessfulSync: .now
        )
        _ = try await repository.commitSourceGeneration(
            record: record,
            documents: documents.enumerated().map { index, item in
                ConnectorDocument(
                    connectorID: record.id,
                    externalID: "\(kind.rawValue)-\(index)",
                    title: item.title,
                    text: item.title,
                    sourceLabel: sourceLabel,
                    modifiedAt: item.modifiedAt,
                    metadata: item.metadata
                )
            }
        )
        return record.id
    }
}

/// The next-event answer end to end: documents as the Calendar connector
/// writes them, committed to the index, selected and rendered for a user in a
/// given time zone. Every case runs against the SQLite index and against the
/// in-memory repository, which must agree.
@Suite("Next event across time zones")
struct NextEventTimeZoneTests {
    enum Backing: String, CaseIterable, Sendable {
        case database
        case inMemory
    }

    static let zones = ["America/Los_Angeles", "Asia/Kolkata"]

    @Test("A timed event tonight comes before tomorrow's all-day event", arguments: zones, Backing.allCases)
    func timedTonightBeatsTomorrowAllDay(zone: String, backing: Backing) async throws {
        let fixture = try NextEventFixture(zone: zone)
        let dinner = fixture.local(day: 21, hour: 19)
        let response = try await fixture.response(
            now: fixture.local(day: 21, hour: 10),
            backing: backing,
            events: [
                fixture.timed("Dinner", start: dinner),
                fixture.allDay("Offsite", day: 22),
            ]
        )

        #expect(response == "Dinner — Calendar: Fixture — Starts: \(fixture.timeText(dinner))")
    }

    @Test("Tomorrow's all-day event is next once today's timed events are over", arguments: zones, Backing.allCases)
    func tomorrowAllDayIsNextInTheEvening(zone: String, backing: Backing) async throws {
        let fixture = try NextEventFixture(zone: zone)
        let response = try await fixture.response(
            now: fixture.local(day: 21, hour: 20),
            backing: backing,
            events: [
                fixture.timed("Standup", start: fixture.local(day: 21, hour: 9)),
                fixture.allDay("Offsite", day: 22),
                fixture.timed("Review", start: fixture.local(day: 23, hour: 9)),
            ]
        )

        #expect(response == "Offsite — Calendar: Fixture — Starts: \(fixture.dayText(22)), all day")
    }

    @Test("A timed event later today comes before today's all-day event already under way", arguments: zones, Backing.allCases)
    func timedLaterTodayBeatsTodayAllDay(zone: String, backing: Backing) async throws {
        let fixture = try NextEventFixture(zone: zone)
        let dentist = fixture.local(day: 21, hour: 10)
        let response = try await fixture.response(
            now: fixture.local(day: 21, hour: 2),
            backing: backing,
            events: [
                fixture.allDay("Holiday", day: 21),
                fixture.timed("Dentist", start: dentist),
            ]
        )

        #expect(response == "Dentist — Calendar: Fixture — Starts: \(fixture.timeText(dentist))")
    }

    @Test("Today's all-day event is the answer when no timed event is left today", arguments: zones, Backing.allCases)
    func todayAllDayWhenNothingTimedRemains(zone: String, backing: Backing) async throws {
        let fixture = try NextEventFixture(zone: zone)
        let response = try await fixture.response(
            now: fixture.local(day: 21, hour: 11),
            backing: backing,
            events: [
                fixture.allDay("Holiday", day: 21),
                fixture.timed("Dentist", start: fixture.local(day: 21, hour: 10)),
                fixture.timed("Review", start: fixture.local(day: 22, hour: 9)),
                fixture.allDay("Offsite", day: 22),
            ]
        )

        #expect(response == "Holiday — Calendar: Fixture — Starts: today, all day")
    }

    @Test("An all-day event is shown on its own day, late at night and early in the morning", arguments: zones, Backing.allCases)
    func allDayEventRendersItsLocalDay(zone: String, backing: Backing) async throws {
        let fixture = try NextEventFixture(zone: zone)
        for now in [fixture.local(day: 21, hour: 23, minute: 30), fixture.local(day: 22, hour: 0, minute: 30)] {
            let response = try await fixture.response(
                now: now,
                backing: backing,
                events: [fixture.allDay("Christmas", day: 25, lastDay: 26)]
            )

            #expect(response == "Christmas — Calendar: Fixture — Starts: \(fixture.dayText(25)), all day")
            #expect(!response.contains(fixture.dayText(24)))
        }
    }

    @Test("A yearly event months away is the next event through its series document", arguments: zones, Backing.allCases)
    func distantRecurringEventIsFoundThroughItsSeries(zone: String, backing: Backing) async throws {
        let fixture = try NextEventFixture(zone: zone)
        let birthdays = [2025, 2026, 2027].map { year in
            var event = fixture.allDay("Birthday", day: 10, month: 6, year: year)
            event.calendarItemIdentifier = "birthday"
            event.eventIdentifier = "event-birthday"
            event.isRecurring = true
            event.recurrenceSummary = "Every year"
            return event
        }
        let response = try await fixture.response(
            now: fixture.local(day: 21, hour: 10),
            backing: backing,
            events: birthdays + [fixture.timed("Standup", start: fixture.local(day: 21, hour: 9))]
        )

        #expect(response == "Birthday — Calendar: Fixture — Starts: \(fixture.dayText(10, month: 6, year: 2027)), all day")
    }

    @Test("With nothing left on the calendar there is no next event", arguments: zones, Backing.allCases)
    func noUpcomingEvent(zone: String, backing: Backing) async throws {
        let fixture = try NextEventFixture(zone: zone)
        let response = try await fixture.response(
            now: fixture.local(day: 21, hour: 10),
            backing: backing,
            events: [
                fixture.timed("Standup", start: fixture.local(day: 21, hour: 9)),
                fixture.allDay("Yesterday", day: 20),
                // Began two days ago and still running: under way, not next.
                fixture.allDay("Conference", day: 19, lastDay: 23),
            ]
        )

        #expect(response == "The verified Calendar index has no future event.")
    }
}

private struct NextEventFixture {
    let timeZone: TimeZone
    let calendar: Calendar

    init(zone: String) throws {
        timeZone = try #require(TimeZone(identifier: zone))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        self.calendar = calendar
    }

    /// A wall-clock time in the fixture's zone; December 2026 unless stated.
    func local(day: Int, month: Int = 12, year: Int = 2026, hour: Int = 0, minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    func timed(_ title: String, start: Date) -> CalendarEventSnapshot {
        CalendarEventSnapshot(
            calendarItemIdentifier: title,
            eventIdentifier: "event-\(title)",
            title: title,
            calendarTitle: "Fixture",
            startDate: start,
            endDate: start.addingTimeInterval(3_600)
        )
    }

    /// As EventKit reports an all-day event: local midnight to the last second of its last day.
    func allDay(_ title: String, day: Int, month: Int = 12, year: Int = 2026, lastDay: Int? = nil) -> CalendarEventSnapshot {
        let end = local(day: (lastDay ?? day) + 1, month: month, year: year).addingTimeInterval(-1)
        return CalendarEventSnapshot(
            calendarItemIdentifier: title,
            eventIdentifier: "event-\(title)",
            title: title,
            calendarTitle: "Fixture",
            startDate: local(day: day, month: month, year: year),
            endDate: end,
            isAllDay: true
        )
    }

    func timeText(_ date: Date) -> String {
        var style = Date.FormatStyle(date: .abbreviated, time: .shortened)
        style.timeZone = timeZone
        return date.formatted(style)
    }

    func dayText(_ day: Int, month: Int = 12, year: Int = 2026) -> String {
        var style = Date.FormatStyle(date: .abbreviated, time: .omitted)
        style.timeZone = timeZone
        return local(day: day, month: month, year: year).formatted(style)
    }

    /// Syncs `events` the way the Calendar connector would at `now`, commits
    /// them, and asks for the next event at `now`.
    func response(
        now: Date,
        backing: NextEventTimeZoneTests.Backing,
        events: [CalendarEventSnapshot]
    ) async throws -> String {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "notchbrain-next-event-tests-" + UUID().uuidString,
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let database: NotchBrainDatabase? = switch backing {
        case .database: try NotchBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        case .inMemory: nil
        }
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        let record = ConnectorRecord(
            kind: .calendar,
            displayName: "Apple Calendar",
            configuration: .init(initialSyncCompleted: true),
            status: .ready,
            lastSuccessfulSync: now
        )
        let documents = CalendarConnector.selectDocuments(
            for: events, connectorID: record.id, now: now, calendar: calendar
        ).documents
        _ = try await repository.commitSourceGeneration(record: record, documents: documents)

        let timeZone = timeZone
        return await ConnectorQueryService(repository: repository, now: { now }, timeZone: { timeZone })
            .response(for: .nextEvent, scope: [.calendar])
    }
}
