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

    private func connector(
        store: FakeCalendarStore,
        window: CalendarSyncWindow = CalendarSyncWindow(),
        granted: Bool = true
    ) -> CalendarConnector {
        CalendarConnector(
            window: window,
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

    @Test("Occurrences of a repeating event stay separate documents with unique identifiers")
    func keepsRecurringOccurrences() async throws {
        let first = Self.date("2026-11-02T09:00:00Z")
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

        let documents = try await connector(store: store).sync(record: record)

        #expect(documents.count == 7)
        #expect(Set(documents.map(\.externalID)).count == 7)
        #expect(documents.filter { $0.title == "Standup" }.map(\.externalID) == [
            "event-standup|2026-11-02T09:00:00Z",
            "event-standup|2026-11-09T09:00:00Z",
            "event-standup|2026-11-16T09:00:00Z",
            "event-standup|2026-11-23T09:00:00Z",
        ])
        #expect(documents.first { $0.title == "Anniversary" }?.externalID == "event-yearly|2027-03-01T00:00:00Z")
        #expect(documents.first { $0.title == "Shared A" }?.externalID == "event-shared|2026-06-01T09:00:00Z")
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
