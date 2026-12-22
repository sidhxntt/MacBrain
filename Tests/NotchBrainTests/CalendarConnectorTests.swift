import EventKit
import Foundation
import Testing
@testable import NotchBrain

@Suite("Calendar connector")
struct CalendarConnectorTests {
    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private static func date(_ iso: String) -> Date {
        try! Date(iso, strategy: .iso8601)
    }

    private static let now = date("2026-12-21T10:30:00Z")
    private let record = ConnectorRecord(kind: .calendar, displayName: "Apple Calendar", configuration: .init())

    private static func calendar(_ timeZoneIdentifier: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZoneIdentifier)!
        return calendar
    }

    private func connector(
        store: FakeCalendarStore,
        window: CalendarSyncWindow = CalendarSyncWindow(),
        maximumDocuments: Int = CalendarConnector.defaultMaximumDocuments,
        calendar: Calendar = .autoupdatingCurrent,
        granted: Bool = true
    ) -> CalendarConnector {
        CalendarConnector(
            window: window,
            maximumDocuments: maximumDocuments,
            calendar: calendar,
            noCalendarsRecheckDelay: .zero,
            now: { Self.now },
            requestAccess: { granted },
            makeStore: { store }
        )
    }

    @Test("The default window is the past two years and the next year in slices of at most one year")
    func defaultWindowSlices() {
        let slices = CalendarSyncWindow().slices(around: Self.now, calendar: Self.utc)

        #expect(slices.map(\.start) == [
            Self.date("2024-12-21T00:00:00Z"),
            Self.date("2025-12-21T00:00:00Z"),
            Self.date("2026-12-21T00:00:00Z"),
        ])
        #expect(slices.last?.end == Self.date("2027-12-21T00:00:00Z"))
        for (slice, next) in zip(slices, slices.dropFirst()) {
            #expect(slice.end == next.start, "Slices are contiguous")
        }
        #expect(slices.allSatisfy { $0.duration <= 366 * 86_400 })
    }

    @Test("The window is configurable and a slice never exceeds EventKit's four year limit")
    func configurableWindow() {
        let wide = CalendarSyncWindow(pastYears: 5, futureYears: 2, maximumSliceMonths: 6)
            .slices(around: Self.now, calendar: Self.utc)
        #expect(wide.count == 14)
        #expect(wide.first?.start == Self.date("2021-12-21T00:00:00Z"))
        #expect(wide.last?.end == Self.date("2028-12-21T00:00:00Z"))

        let clamped = CalendarSyncWindow(pastYears: 10, futureYears: 10, maximumSliceMonths: 600)
        #expect(clamped.maximumSliceMonths == 48)
        let fourYears: TimeInterval = (4 * 365 + 1) * 86_400
        #expect(clamped.slices(around: Self.now, calendar: Self.utc).allSatisfy { $0.duration <= fourYears })

        #expect(CalendarSyncWindow(pastYears: -3, futureYears: -1, maximumSliceMonths: 0)
            == CalendarSyncWindow(pastYears: 0, futureYears: 0, maximumSliceMonths: 1))
    }

    @Test("Each slice is fetched separately; no query spans more than a year")
    func fetchesEachSlice() async throws {
        let store = FakeCalendarStore(events: [])
        _ = try await connector(store: store).sync(record: record)

        let requested = store.requestedIntervals
        #expect(requested == CalendarSyncWindow().slices(around: Self.now))
        #expect(requested.count == 3)
        #expect(requested.allSatisfy { $0.duration <= 366 * 86_400 })
    }

    @Test("Each slice read is reported to the sync watchdog as progress")
    func beatsOncePerSlice() async throws {
        let store = FakeCalendarStore(events: [])
        let recorder = CalendarProgressRecorder()
        let heartbeat = SyncHeartbeat { progress in
            if let progress { recorder.record(progress) }
        }

        _ = try await SyncHeartbeat.$current.withValue(heartbeat) {
            try await connector(store: store).sync(record: record)
        }

        #expect(recorder.recorded == (0..<3).map {
            SyncProgress(activity: "Reading calendar", completed: $0, total: 3)
        })
    }

    @Test("Events from every slice are indexed and one spanning a slice boundary is indexed once")
    func dedupesAcrossSliceBoundaries() async throws {
        let boundary = CalendarSyncWindow().slices(around: Self.now)[1].start
        let store = FakeCalendarStore(events: [
            .fixture(id: "past", title: "Past review", start: Self.now.addingTimeInterval(-500 * 86_400)),
            .fixture(id: "recent", title: "Recent sync", start: Self.now.addingTimeInterval(-30 * 86_400)),
            .fixture(id: "upcoming", title: "Upcoming launch", start: Self.now.addingTimeInterval(200 * 86_400)),
            .fixture(
                id: "spanning", title: "Conference",
                start: boundary.addingTimeInterval(-86_400), end: boundary.addingTimeInterval(86_400)
            ),
            .fixture(id: "too-old", title: "Ancient", start: Self.now.addingTimeInterval(-1_500 * 86_400)),
            .fixture(id: "too-far", title: "Far future", start: Self.now.addingTimeInterval(800 * 86_400)),
        ])

        let documents = try await connector(store: store).sync(record: record)

        #expect(documents.map(\.title) == ["Past review", "Conference", "Recent sync", "Upcoming launch"])
        #expect(documents.map(\.externalID) == ["event-past", "event-spanning", "event-recent", "event-upcoming"])
        #expect(store.returnedCount(of: "spanning") == 2, "The fake returned the spanning event from both slices")
        #expect(documents.allSatisfy { $0.connectorID == record.id })
    }

    @Test("Nearby occurrences of a repeating event stay separate documents with unique identifiers")
    func keepsNearbyRecurringOccurrences() async throws {
        // Four weekly occurrences, all within the 30 days before today.
        let first = Self.date("2026-11-23T09:00:00Z")
        let occurrences = (0..<4).map { week in
            CalendarEventSnapshot.fixture(
                id: "standup", title: "Standup",
                start: first.addingTimeInterval(TimeInterval(week) * 7 * 86_400), isRecurring: true
            )
        }
        // A single visible occurrence of a repeating event is still keyed by its start.
        let lone = CalendarEventSnapshot.fixture(
            id: "yearly", title: "Anniversary", start: Self.date("2027-03-01T00:00:00Z"), isRecurring: true
        )
        // Unflagged events that share an identifier are separated too, never merged.
        let sharedA = CalendarEventSnapshot.fixture(id: "shared", title: "Shared A", start: Self.date("2026-06-01T09:00:00Z"))
        let sharedB = CalendarEventSnapshot.fixture(id: "shared", title: "Shared B", start: Self.date("2026-06-02T09:00:00Z"))
        let store = FakeCalendarStore(events: occurrences + [lone, sharedA, sharedB, occurrences[0]])

        let documents = try await connector(store: store, calendar: Self.utc).sync(record: record)

        #expect(documents.count == 7)
        #expect(Set(documents.map(\.externalID)).count == 7)
        #expect(documents.filter { $0.title == "Standup" }.map(\.externalID) == [
            "event-standup|2026-11-23T09:00:00Z",
            "event-standup|2026-11-30T09:00:00Z",
            "event-standup|2026-12-07T09:00:00Z",
            "event-standup|2026-12-14T09:00:00Z",
        ])
        #expect(documents.first { $0.title == "Anniversary" }?.externalID == "event-yearly|2027-03-01T00:00:00Z")
        #expect(documents.first { $0.title == "Shared A" }?.externalID == "event-shared|2026-06-01T09:00:00Z")
        #expect(documents.allSatisfy { $0.metadata["series"] == nil }, "Nothing was collapsed, so there is no series document")
    }

    @Test("A daily event is one document per nearby occurrence plus one series document, not a thousand")
    func collapsesDistantRecurringOccurrences() async throws {
        // 09:00 UTC every day across the whole three year window.
        let windowStart = Self.date("2024-12-21T09:00:00Z")
        let daily = (0..<1_095).map { day in
            CalendarEventSnapshot(
                calendarItemIdentifier: "daily",
                eventIdentifier: "event-daily",
                isRecurring: true,
                recurrenceSummary: "Every day",
                title: "Morning review",
                calendarTitle: "Work",
                startDate: windowStart.addingTimeInterval(TimeInterval(day) * 86_400),
                endDate: windowStart.addingTimeInterval(TimeInterval(day) * 86_400 + 1_800),
                location: "Desk",
                attendeeNames: ["Ada"],
                notes: "Check the fixture queue."
            )
        }
        let single = CalendarEventSnapshot.fixture(id: "single", title: "Old one-off", start: Self.date("2025-03-01T12:00:00Z"))
        let store = FakeCalendarStore(events: daily + [single])

        let documents = try await connector(store: store, calendar: Self.utc).sync(record: record)

        let series = documents.filter { $0.metadata["series"] == "true" }
        let occurrences = documents.filter { $0.title == "Morning review" && $0.metadata["series"] == nil }
        // 30 days back, today, 90 days ahead.
        #expect(occurrences.count == 121)
        #expect(occurrences.first?.externalID == "event-daily|2026-11-21T09:00:00Z")
        #expect(occurrences.last?.externalID == "event-daily|2027-03-21T09:00:00Z")
        #expect(series.count == 1)
        #expect(documents.count == 123)
        #expect(Set(documents.map(\.externalID)).count == documents.count)
        #expect(documents.contains { $0.title == "Old one-off" }, "Single events are indexed wherever they fall in the window")

        let document = try #require(series.first)
        #expect(document.externalID == "event-daily|series")
        #expect(document.title == "Morning review")
        #expect(document.sourceLabel == "Calendar: Work")
        // Its own dates are the next occurrence after the sync (10:30 on the 21st), not the window's first.
        #expect(document.metadata == [
            "calendar": "Work",
            "start": "2026-12-22T09:00:00Z",
            "end": "2026-12-22T09:30:00Z",
            "location": "Desk",
            "attendees": "Ada",
            "url": "",
            "series": "true",
            "recurrence": "Every day",
            "occurrences": "1095",
            "seriesFirst": "2024-12-21T09:00:00Z",
            "seriesLast": "2027-12-20T09:00:00Z",
        ])
        #expect(document.text.hasPrefix("Calendar: Work\nRepeats: Every day\nNext occurrence: "))
        #expect(document.text.contains("\nOccurrences indexed: 1095, from "))
        #expect(document.text.contains("Only this period is indexed; the series may have begun earlier and may continue later.\n"))
        #expect(!document.text.contains("First occurrence"), "The window's first occurrence must not read as the start of the series")
        #expect(document.text.hasSuffix("Location: Desk\nAttendees: Ada\n\nCheck the fixture queue."))
    }

    @Test("A repeating event with no nearby occurrence is still findable through its series document")
    func distantOnlySeriesKeepsOneDocument() {
        let yearly = [Self.date("2025-06-10T18:00:00Z"), Self.date("2026-06-10T18:00:00Z"), Self.date("2027-06-10T18:00:00Z")]
            .map { CalendarEventSnapshot.fixture(id: "review", title: "Annual review", start: $0, isRecurring: true) }

        let selection = CalendarConnector.selectDocuments(
            for: yearly, connectorID: record.id, now: Self.now, calendar: Self.utc
        )

        #expect(selection.omittedCount == 0)
        #expect(selection.documents.map(\.externalID) == ["event-review|series"])
        #expect(selection.documents.first?.metadata["recurrence"] == "Repeating event")
        #expect(selection.documents.first?.metadata["occurrences"] == "3")
        // The next occurrence, so a yearly event months away can still be the next event.
        #expect(selection.documents.first?.metadata["start"] == "2027-06-10T18:00:00Z")
        #expect(selection.documents.first?.metadata["end"] == "2027-06-10T19:00:00Z")
        #expect(selection.documents.first?.metadata["seriesFirst"] == "2025-06-10T18:00:00Z")
        #expect(selection.documents.first?.metadata["seriesLast"] == "2027-06-10T18:00:00Z")
        #expect(selection.documents.first?.text.contains("\nNext occurrence: ") == true)

        // A series with nothing left in the window is dated by its last occurrence.
        let ended = CalendarConnector.selectDocuments(
            for: Array(yearly.prefix(2)), connectorID: record.id, now: Self.now, calendar: Self.utc
        )
        #expect(ended.documents.first?.metadata["start"] == "2026-06-10T18:00:00Z")
        #expect(ended.documents.first?.metadata["seriesFirst"] == "2025-06-10T18:00:00Z")
        #expect(ended.documents.first?.text.contains("\nMost recent occurrence: ") == true)
    }

    @Test("The window in which repeating occurrences are kept is the past 30 and next 90 days and is configurable")
    func recurringDetailRange() {
        let range = CalendarSyncWindow().recurringDetailRange(around: Self.now, calendar: Self.utc)
        #expect(range.lowerBound == Self.date("2026-11-21T00:00:00Z"))
        #expect(range.upperBound == Self.date("2027-03-22T00:00:00Z"), "The 90th day ahead is included in full")

        let narrow = CalendarSyncWindow(recurringDetailPastDays: 1, recurringDetailFutureDays: 0)
            .recurringDetailRange(around: Self.now, calendar: Self.utc)
        #expect(narrow == Self.date("2026-12-20T00:00:00Z")..<Self.date("2026-12-22T00:00:00Z"))
        #expect(CalendarSyncWindow(recurringDetailPastDays: -5, recurringDetailFutureDays: -5)
            == CalendarSyncWindow(recurringDetailPastDays: 0, recurringDetailFutureDays: 0))
    }

    @Test("Above the document limit the events nearest to today are kept and the rest are counted")
    func capsDocumentsNearestFirst() async throws {
        #expect(CalendarConnector.defaultMaximumDocuments == 5_000)
        let offsetsInDays: [Double] = [-400, -200, -3, 0.01, 2, 150, 300]
        let events = offsetsInDays.enumerated().map { index, offset in
            CalendarEventSnapshot.fixture(
                id: "event-\(index)", title: "Offset \(offset)", start: Self.now.addingTimeInterval(offset * 86_400)
            )
        }

        let capped = CalendarConnector.selectDocuments(
            for: events, connectorID: record.id, now: Self.now, calendar: Self.utc, maximumDocuments: 4
        )
        #expect(capped.omittedCount == 3)
        // Nearest four, returned in start order.
        #expect(capped.documents.map(\.title) == ["Offset -3.0", "Offset 0.01", "Offset 2.0", "Offset 150.0"])

        let uncapped = CalendarConnector.selectDocuments(
            for: events, connectorID: record.id, now: Self.now, calendar: Self.utc, maximumDocuments: 7
        )
        #expect(uncapped.omittedCount == 0)
        #expect(uncapped.documents.count == 7)

        // The connector applies its limit to what it commits.
        let synced = try await connector(store: FakeCalendarStore(events: events), maximumDocuments: 2, calendar: Self.utc)
            .sync(record: record)
        #expect(synced.map(\.title) == ["Offset 0.01", "Offset 2.0"])
    }

    @Test(
        "An all-day event keeps sortable instants and stores its local calendar days alongside them",
        arguments: ["Asia/Kolkata", "America/Los_Angeles", "Pacific/Kiritimati", "UTC"]
    )
    func allDayEventsUseLocalCalendarDates(timeZoneIdentifier: String) throws {
        let calendar = Self.calendar(timeZoneIdentifier)
        let christmas = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 25)))
        let boxingDay = try #require(calendar.date(byAdding: .day, value: 1, to: christmas))
        let dayAfter = try #require(calendar.date(byAdding: .day, value: 2, to: christmas))
        func allDay(_ id: String, end: Date) -> CalendarEventSnapshot {
            var event = CalendarEventSnapshot.fixture(id: id, title: id, start: christmas, end: end)
            event.isAllDay = true
            return event
        }
        let events = [
            // EventKit's form: the last second of the last day.
            allDay("one-day", end: boxingDay.addingTimeInterval(-1)),
            allDay("two-days", end: dayAfter.addingTimeInterval(-1)),
            // An end at the following midnight covers the same days.
            allDay("exclusive-end", end: boxingDay),
            allDay("instant", end: christmas),
        ]

        let documents = CalendarConnector.selectDocuments(
            for: events, connectorID: record.id, now: Self.now, calendar: calendar
        ).documents
        func metadata(_ title: String) -> [String: String] {
            documents.first { $0.title == title }?.metadata ?? [:]
        }

        // `start` and `end` are instants like every other event's, so the index can sort them…
        let midnight = ConnectorMetadataDate.instantString(christmas)
        #expect(metadata("one-day")["start"] == midnight)
        #expect(metadata("one-day")["end"] == ConnectorMetadataDate.instantString(boxingDay))
        #expect(metadata("two-days")["end"] == ConnectorMetadataDate.instantString(dayAfter))
        #expect(midnight.count == 20 && midnight.hasSuffix("Z"))
        // …and the days are stored as the user's own calendar days.
        #expect(metadata("one-day")["allDay"] == "true")
        #expect(metadata("one-day")["startDay"] == "2026-12-25")
        #expect(metadata("one-day")["endDay"] == "2026-12-25")
        #expect(metadata("two-days")["startDay"] == "2026-12-25")
        #expect(metadata("two-days")["endDay"] == "2026-12-26")
        #expect(metadata("exclusive-end")["endDay"] == "2026-12-25")
        #expect(metadata("exclusive-end")["end"] == ConnectorMetadataDate.instantString(boxingDay))
        #expect(metadata("instant")["endDay"] == "2026-12-25")
        let text = try #require(documents.first { $0.title == "one-day" }?.text)
        #expect(text.contains("(all day)\nEnd: "))

        // Shown as that day, wherever its midnight falls in UTC.
        var dayStyle = Date.FormatStyle(date: .abbreviated, time: .omitted)
        dayStyle.timeZone = calendar.timeZone
        #expect(
            ConnectorMetadataDate.displayText(
                in: metadata("one-day"), key: "start", now: Self.now, timeZone: calendar.timeZone
            ) == "\(christmas.formatted(dayStyle)), all day"
        )
        #expect(
            ConnectorMetadataDate.displayText(
                in: metadata("one-day"), key: "start", now: christmas.addingTimeInterval(3_600), timeZone: calendar.timeZone
            ) == "today, all day"
        )
    }

    @Test("A timed event keeps ISO 8601 instants and no all-day keys")
    func timedEventsKeepInstants() throws {
        let event = CalendarEventSnapshot.fixture(id: "timed", title: "Timed", start: Self.date("2026-12-24T18:30:00Z"))
        let document = try #require(CalendarConnector.selectDocuments(
            for: [event], connectorID: record.id, now: Self.now, calendar: Self.calendar("Asia/Kolkata")
        ).documents.first)

        #expect(document.metadata["start"] == "2026-12-24T18:30:00Z")
        #expect(document.metadata["end"] == "2026-12-24T19:30:00Z")
        #expect(document.metadata["allDay"] == nil)
        #expect(document.metadata["startDay"] == nil)
        #expect(document.metadata["endDay"] == nil)

        #expect(ConnectorMetadataDate.instant("2026-12-24T18:30:00Z") == event.startDate)
        #expect(ConnectorMetadataDate.instant("2026-12-25T00:00:00+05:30") == event.startDate)
        #expect(ConnectorMetadataDate.instant("") == nil)
        #expect(ConnectorMetadataDate.instant(nil) == nil)
        #expect(ConnectorMetadataDate.instant("2026-12-25") == nil)
        let kolkata = try #require(TimeZone(identifier: "Asia/Kolkata"))
        #expect(ConnectorMetadataDate.dayString(event.startDate, timeZone: kolkata) == "2026-12-25")
        var instantStyle = Date.FormatStyle(date: .abbreviated, time: .shortened)
        instantStyle.timeZone = kolkata
        #expect(
            ConnectorMetadataDate.displayText(in: document.metadata, key: "start", now: Self.now, timeZone: kolkata)
                == event.startDate.formatted(instantStyle)
        )
        #expect(ConnectorMetadataDate.displayText(in: [:], key: "start", now: Self.now) == nil)
        // The day keys are only trusted on an all-day event.
        #expect(ConnectorMetadataDate.allDayString(in: ["startDay": "2026-12-25"], key: "start") == nil)
    }

    @Test("The next event is chosen by one rule: timed today, then all-day today, then whatever starts first")
    func nextEventRule() throws {
        let zone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let calendar = Self.calendar("America/Los_Angeles")
        func local(_ day: Int, _ hour: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour))!
        }
        func documents(_ events: [CalendarEventSnapshot], now: Date) -> [ConnectorDocument] {
            CalendarConnector.selectDocuments(for: events, connectorID: record.id, now: now, calendar: calendar).documents
        }
        func allDay(_ id: String, day: Int) -> CalendarEventSnapshot {
            var event = CalendarEventSnapshot.fixture(id: id, title: id, start: local(day, 0), end: local(day + 1, 0).addingTimeInterval(-1))
            event.isAllDay = true
            return event
        }
        let events = [
            allDay("holiday", day: 21),
            allDay("second-holiday", day: 21),
            CalendarEventSnapshot.fixture(id: "morning", title: "morning", start: local(21, 9)),
            CalendarEventSnapshot.fixture(id: "evening", title: "evening", start: local(21, 19)),
            allDay("offsite", day: 22),
            CalendarEventSnapshot.fixture(id: "review", title: "review", start: local(22, 9)),
        ]
        func next(at now: Date, from events: [CalendarEventSnapshot] = events) -> String? {
            CalendarNextEvent.select(from: documents(events, now: now), now: now, timeZone: zone)?.title
        }

        #expect(next(at: local(21, 2)) == "morning")
        #expect(next(at: local(21, 10)) == "evening")
        // Nothing timed is left today: an all-day event today, the first by identifier.
        #expect(next(at: local(21, 20)) == "holiday")
        // Tomorrow the all-day event has begun and a timed one is still to come.
        #expect(next(at: local(22, 1)) == "review")
        #expect(next(at: local(22, 10)) == "offsite")
        #expect(next(at: local(23, 0)) == nil)
        // With no all-day event today, the earliest start wins, and tomorrow's all-day starts at midnight.
        #expect(next(at: local(21, 20), from: Array(events.dropFirst(2))) == "offsite")
        // Documents without a readable start are ignored.
        let unreadable = ConnectorDocument(
            connectorID: record.id, externalID: "x", title: "x", text: "", sourceLabel: "Calendar", metadata: ["start": "soon"]
        )
        #expect(CalendarNextEvent.select(from: [unreadable], now: local(21, 2), timeZone: zone) == nil)

        // The database is asked for everything since the day before local midnight.
        #expect(CalendarNextEvent.candidateLowerBound(now: local(21, 20), timeZone: zone) == local(21, 0).addingTimeInterval(-26 * 3_600))
    }

    @Test("Recurrence rules are summarised in a short phrase")
    func recurrenceSummaries() throws {
        let utc = try #require(TimeZone(identifier: "UTC"))
        func summary(_ rule: EKRecurrenceRule) -> String? {
            EventKitCalendarStore.recurrenceSummary(for: [rule], timeZone: utc)
        }

        #expect(EventKitCalendarStore.recurrenceSummary(for: []) == nil)
        #expect(summary(EKRecurrenceRule(recurrenceWith: .daily, interval: 1, end: nil)) == "Every day")
        #expect(summary(EKRecurrenceRule(recurrenceWith: .yearly, interval: 1, end: nil)) == "Every year")
        #expect(summary(EKRecurrenceRule(recurrenceWith: .monthly, interval: 3, end: nil)) == "Every 3 months")
        #expect(summary(EKRecurrenceRule(
            recurrenceWith: .weekly, interval: 2,
            daysOfTheWeek: [EKRecurrenceDayOfWeek(.monday), EKRecurrenceDayOfWeek(.wednesday)],
            daysOfTheMonth: nil, monthsOfTheYear: nil, weeksOfTheYear: nil, daysOfTheYear: nil, setPositions: nil,
            end: EKRecurrenceEnd(end: Self.date("2027-06-30T12:00:00Z"))
        )) == "Every 2 weeks on Monday, Wednesday until 2027-06-30")
        #expect(summary(EKRecurrenceRule(
            recurrenceWith: .weekly, interval: 1, end: EKRecurrenceEnd(occurrenceCount: 10)
        )) == "Every week, 10 times")
    }

    @Test("Date metadata stays ISO 8601 and the document keeps its fields")
    func documentFieldsAndISO8601Metadata() async throws {
        let created = Self.date("2026-10-01T08:00:00Z")
        let event = CalendarEventSnapshot(
            calendarItemIdentifier: "item-1",
            eventIdentifier: nil,
            title: nil,
            calendarTitle: "Work",
            startDate: Self.date("2026-12-24T14:00:00Z"),
            endDate: Self.date("2026-12-24T15:30:00Z"),
            location: "Room 4",
            attendeeNames: ["Ada", "Grace"],
            notes: "Bring the fixture report.",
            url: URL(string: "https://fixture.example/meeting"),
            creationDate: created,
            lastModifiedDate: created
        )

        let documents = try await connector(store: FakeCalendarStore(events: [event])).sync(record: record)

        let document = try #require(documents.first)
        #expect(documents.count == 1)
        #expect(document.externalID == "item-1")
        #expect(document.title == "Untitled event")
        #expect(document.sourceLabel == "Calendar: Work")
        #expect(document.metadata == [
            "calendar": "Work",
            "start": "2026-12-24T14:00:00Z",
            "end": "2026-12-24T15:30:00Z",
            "location": "Room 4",
            "attendees": "Ada, Grace",
            "url": "https://fixture.example/meeting",
        ])
        #expect(try Date(document.metadata["start"] ?? "", strategy: .iso8601) == event.startDate)
        #expect(document.createdAt == created)
        #expect(document.modifiedAt == created)
        #expect(document.text.hasPrefix("Calendar: Work\nStart: "))
        #expect(document.text.hasSuffix("Location: Room 4\nAttendees: Ada, Grace\n\nBring the fixture report."))
    }

    @Test("No visible calendars is an error; visible calendars with no events is an empty sync")
    func noCalendarsIsDistinctFromNoEvents() async throws {
        let noCalendars = FakeCalendarStore(calendarCount: 0, events: [])
        await #expect(throws: ConnectorError.sourceUnavailable(CalendarConnector.noCalendarsMessage)) {
            _ = try await connector(store: noCalendars).sync(record: record)
        }
        #expect(noCalendars.requestedIntervals.isEmpty)

        // Calendars that appear on the second look are used rather than reported missing.
        let stores = [FakeCalendarStore(calendarCount: 0, events: []), FakeCalendarStore(events: [.fixture(id: "late", title: "Late", start: Self.now)])]
        let created = Counter()
        let recovering = CalendarConnector(
            noCalendarsRecheckDelay: .zero,
            now: { Self.now },
            requestAccess: { true },
            makeStore: { stores[min(created.next(), stores.count - 1)] }
        )
        #expect(try await recovering.sync(record: record).map(\.title) == ["Late"])

        let noEvents = FakeCalendarStore(calendarCount: 2, events: [])
        let documents = try await connector(store: noEvents).sync(record: record)
        #expect(documents.isEmpty)
        #expect(noEvents.requestedIntervals.count == 3)
    }

    @Test("Without calendar permission the store is never opened")
    func permissionDenied() async {
        let store = FakeCalendarStore(events: [.fixture(id: "a", title: "A", start: Self.now)])
        await #expect(throws: ConnectorError.permissionDenied(
            "Calendar permission was not granted. Enable it in System Settings, then reauthorize."
        )) {
            _ = try await connector(store: store, granted: false).sync(record: record)
        }
        #expect(store.requestedIntervals.isEmpty)
    }
}

/// Behaves like `EKEventStore.events(matching:)`: returns every event that
/// overlaps the requested range, in no particular order.
private final class CalendarProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [SyncProgress] = []

    var recorded: [SyncProgress] { lock.withLock { values } }
    func record(_ progress: SyncProgress) { lock.withLock { values.append(progress) } }
}

private final class FakeCalendarStore: CalendarEventStoreReading, @unchecked Sendable {
    private let lock = NSLock()
    private let calendarCount: Int
    private let events: [CalendarEventSnapshot]
    private var intervals: [DateInterval] = []
    private var returned: [String: Int] = [:]

    init(calendarCount: Int = 1, events: [CalendarEventSnapshot]) {
        self.calendarCount = calendarCount
        self.events = events
    }

    var requestedIntervals: [DateInterval] {
        lock.withLock { intervals }
    }

    func returnedCount(of id: String) -> Int {
        lock.withLock { returned[id, default: 0] }
    }

    func visibleCalendarCount() -> Int { calendarCount }

    func events(in interval: DateInterval) -> [CalendarEventSnapshot] {
        // EventKit shortens a range longer than four years to its first four years.
        let end = min(interval.end, interval.start.addingTimeInterval(4 * 365 * 86_400))
        let matching = events.filter { $0.startDate < end && $0.endDate > interval.start }
        lock.withLock {
            intervals.append(interval)
            for event in matching { returned[event.calendarItemIdentifier, default: 0] += 1 }
        }
        return matching.reversed()
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.withLock {
            defer { value += 1 }
            return value
        }
    }
}

private extension CalendarEventSnapshot {
    static func fixture(
        id: String,
        title: String,
        start: Date,
        end: Date? = nil,
        isRecurring: Bool = false
    ) -> CalendarEventSnapshot {
        CalendarEventSnapshot(
            calendarItemIdentifier: id,
            eventIdentifier: "event-\(id)",
            isRecurring: isRecurring,
            title: title,
            calendarTitle: "Fixture",
            startDate: start,
            endDate: end ?? start.addingTimeInterval(3_600)
        )
    }
}
