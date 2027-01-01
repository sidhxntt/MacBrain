import AppKit
import Contacts
import EventKit
import Foundation
import os
import Photos

/// The span of events the Calendar connector indexes, and how it is split
/// into EventKit queries.
///
/// `EKEventStore.predicateForEvents(withStart:end:calendars:)` only returns
/// events within a four year timespan and shortens a longer range to its first
/// four years, so an open-ended range matches nothing recent. The window is
/// therefore fetched as consecutive slices of at most `maximumSliceMonths`.
struct CalendarSyncWindow: Equatable, Sendable {
    /// EventKit's documented limit for one predicate.
    static let eventKitMaximumSliceMonths = 48

    var pastYears: Int
    var futureYears: Int
    var maximumSliceMonths: Int
    /// Occurrences of a repeating event are indexed one by one only when they
    /// start within this many days before today…
    var recurringDetailPastDays: Int
    /// …or this many days after it. Occurrences outside that range are
    /// described by one document per series, so a daily event does not put a
    /// thousand near-identical documents in the index.
    var recurringDetailFutureDays: Int

    init(
        pastYears: Int = 2,
        futureYears: Int = 1,
        maximumSliceMonths: Int = 12,
        recurringDetailPastDays: Int = 30,
        recurringDetailFutureDays: Int = 90
    ) {
        self.pastYears = max(0, pastYears)
        self.futureYears = max(0, futureYears)
        self.maximumSliceMonths = min(max(1, maximumSliceMonths), Self.eventKitMaximumSliceMonths)
        self.recurringDetailPastDays = max(0, recurringDetailPastDays)
        self.recurringDetailFutureDays = max(0, recurringDetailFutureDays)
    }

    /// Consecutive, non-overlapping intervals covering `pastYears` before the
    /// start of today through `futureYears` after it. Day alignment makes
    /// repeated syncs on one day query the same ranges.
    func slices(around now: Date, calendar: Calendar = .current) -> [DateInterval] {
        let today = calendar.startOfDay(for: now)
        guard
            let start = calendar.date(byAdding: .year, value: -pastYears, to: today),
            let end = calendar.date(byAdding: .year, value: futureYears, to: today)
        else { return [] }

        var slices: [DateInterval] = []
        var sliceStart = start
        while sliceStart < end {
            let candidate = calendar.date(byAdding: .month, value: maximumSliceMonths, to: sliceStart) ?? end
            let sliceEnd = candidate > sliceStart ? min(candidate, end) : end
            slices.append(DateInterval(start: sliceStart, end: sliceEnd))
            sliceStart = sliceEnd
        }
        return slices
    }

    /// Start times for which an occurrence of a repeating event gets its own
    /// document: from the start of the day `recurringDetailPastDays` ago up to,
    /// but not including, the end of the day `recurringDetailFutureDays` ahead.
    func recurringDetailRange(around now: Date, calendar: Calendar = .current) -> Range<Date> {
        let today = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: -recurringDetailPastDays, to: today) ?? today
        let end = calendar.date(byAdding: .day, value: recurringDetailFutureDays + 1, to: today) ?? today
        return start..<max(start, end)
    }
}

/// The fields of one calendar event occurrence the connector indexes.
struct CalendarEventSnapshot: Equatable, Sendable {
    var calendarItemIdentifier: String
    var eventIdentifier: String?
    /// True for an occurrence of a repeating event, which shares its
    /// identifiers with every other occurrence.
    var isRecurring = false
    /// How the series repeats, for example "Every week on Monday". Nil for a
    /// single event and for an occurrence that was edited on its own.
    var recurrenceSummary: String?
    var title: String?
    var calendarTitle: String
    var startDate: Date
    var endDate: Date
    /// An all-day event covers whole calendar days in whatever time zone the
    /// user is in; `startDate` and `endDate` are those days' local bounds.
    var isAllDay = false
    var location: String?
    var attendeeNames: [String] = []
    var notes: String?
    var url: URL?
    var creationDate: Date?
    var lastModifiedDate: Date?
}

/// Dates in connector metadata.
///
/// A date key such as `start`, `end` or `due` always holds an ISO 8601 UTC
/// instant in one fixed format (`2026-12-24T14:00:00Z`), so that the index can
/// filter and order it as text. An all-day calendar event has no time of day:
/// it also carries `allDay` = "true" and the local calendar days it covers in
/// `<key>Day` (`startDay`, `endDay`, as `yyyy-MM-dd`). Filtering and sorting
/// use the instant; anything shown to the user uses the day, because the
/// instant of a local midnight falls on another day in UTC.
enum ConnectorMetadataDate {
    static func instantString(_ date: Date) -> String {
        date.ISO8601Format()
    }

    static func instant(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        return try? Date(value, strategy: .iso8601)
    }

    /// Reads a date a connector receives as text into an instant: ISO 8601
    /// with `Z` or a numeric offset (git's `--date=iso-strict`), or SQLite's
    /// `datetime()` text `yyyy-MM-dd HH:mm:ss`, which SQLite computes in UTC.
    /// Fractional seconds are kept here and dropped by the metadata form.
    /// Anything else, including
    /// locale-dependent text, is nil rather than a guess.
    static func parsedInstant(_ value: String?) -> Date? {
        // ISO 8601 allows a lowercase `t` and `z`; the parser does not.
        guard let value = value?.trimmingCharacters(in: .whitespaces).uppercased(), !value.isEmpty else { return nil }
        let characters = Array(value)
        if characters.count == 19, characters[10] == " ",
           let date = instant(String(characters[..<10]) + "T" + String(characters[11...]) + "Z")
        {
            return date
        }
        return instant(value)
    }

    /// `parsedInstant` written back in the metadata form, or nil.
    static func normalizedInstantString(_ value: String?) -> String? {
        parsedInstant(value).map(instantString)
    }

    /// Seconds from 1601-01-01 to 1970-01-01, the Chromium (Windows) epoch offset.
    private static let chromiumEpochOffset: Int64 = 11_644_473_600

    /// A Chromium timestamp, microseconds since 1601-01-01 UTC as Chromium
    /// writes it in its bookmarks file. Zero means "not recorded".
    static func chromiumDate(microsecondsSince1601 text: String?) -> Date? {
        guard let text, let microseconds = Int64(text.trimmingCharacters(in: .whitespaces)), microseconds > 0 else {
            return nil
        }
        let seconds = microseconds / 1_000_000 - chromiumEpochOffset
        // Outside years 1970...9999 is not a real bookmark date.
        guard seconds > 0, seconds < 253_402_300_800 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    /// The instant of a local wall-clock time in `timeZone`, from numeric
    /// fields such as an AppleScript date's `year`, `month`, `day` and `time`.
    /// Each date gets the offset in force on that date, so a summer date read
    /// in winter is not an hour off. Fields that name no real day give nil.
    static func localDate(
        year: Int,
        month: Int,
        day: Int,
        secondOfDay: Int,
        timeZone: TimeZone
    ) -> Date? {
        guard (1...9_999).contains(year), (1...12).contains(month), (1...31).contains(day),
              (0..<86_400).contains(secondOfDay) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = DateComponents(
            year: year, month: month, day: day,
            hour: secondOfDay / 3_600, minute: secondOfDay % 3_600 / 60, second: secondOfDay % 60
        )
        // `date(from:)` rolls 30 February over into March; refuse that.
        guard let date = calendar.date(from: components),
              calendar.component(.month, from: date) == month,
              calendar.component(.day, from: date) == day
        else { return nil }
        return date
    }

    /// The `yyyy-MM-dd` calendar day `date` falls on in `timeZone`. ISO 8601
    /// days are Gregorian whatever calendar the user displays.
    static func dayString(_ date: Date, timeZone: TimeZone) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day())
    }

    /// The day stored under `<key>Day` when `metadata` describes an all-day event.
    static func allDayString(in metadata: [String: String], key: String) -> String? {
        guard metadata["allDay"] == "true", let day = metadata["\(key)Day"], !day.isEmpty else { return nil }
        return day
    }

    /// The date under `key` as shown in an answer. A timed date is shown in
    /// `timeZone`; an all-day one as its stored day, or "today, all day".
    static func displayText(
        in metadata: [String: String],
        key: String,
        now: Date,
        timeZone: TimeZone = .current
    ) -> String? {
        if let day = allDayString(in: metadata, key: key) {
            if day == dayString(now, timeZone: timeZone) { return "today, all day" }
            // Read and written in the same zone, so the day cannot shift.
            let strategy = Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day()
            guard day.count == 10, let date = try? Date(day, strategy: strategy) else { return nil }
            var style = Date.FormatStyle(date: .abbreviated, time: .omitted)
            style.timeZone = timeZone
            return "\(date.formatted(style)), all day"
        }
        guard let date = instant(metadata[key]) else { return nil }
        var style = Date.FormatStyle(date: .abbreviated, time: .shortened)
        style.timeZone = timeZone
        return date.formatted(style)
    }
}

/// Which indexed calendar document answers "what is my next event". The
/// database-backed and in-memory query paths both use this.
enum CalendarNextEvent {
    /// The earliest start a candidate can have. Today's all-day events start
    /// at local midnight, and a day may have been recorded in a zone up to 26
    /// hours away from the current one.
    static func candidateLowerBound(now: Date, timeZone: TimeZone) -> Date {
        calendar(timeZone).startOfDay(for: now).addingTimeInterval(-26 * 3_600)
    }

    /// The rule, with `now` and `timeZone` deciding what "today" is:
    ///
    /// 1. A timed event still to start today wins, earliest first.
    /// 2. Otherwise an all-day event today, which is already under way.
    /// 3. Otherwise the earliest later event, timed or all-day, by start.
    ///
    /// Ties are broken by external ID. An all-day event is placed by its
    /// stored day; one that began on an earlier day is never "next".
    static func select(
        from documents: [ConnectorDocument],
        now: Date,
        timeZone: TimeZone = .current
    ) -> ConnectorDocument? {
        let calendar = calendar(timeZone)
        let today = ConnectorMetadataDate.dayString(now, timeZone: timeZone)
        let startOfToday = calendar.startOfDay(for: now)
        let startOfTomorrow = calendar.date(byAdding: .day, value: 1, to: startOfToday) ?? startOfToday.addingTimeInterval(86_400)

        var timed: [Candidate] = []
        var allDayToday: [Candidate] = []
        var later: [Candidate] = []
        for document in documents {
            guard let start = ConnectorMetadataDate.instant(document.metadata["start"]) else { continue }
            let candidate = Candidate(document: document, start: start)
            if let day = ConnectorMetadataDate.allDayString(in: document.metadata, key: "start") {
                if day == today { allDayToday.append(candidate) } else if day > today { later.append(candidate) }
            } else if start > now {
                timed.append(candidate)
                later.append(candidate)
            }
        }
        if let nextTimed = timed.min(), nextTimed.start < startOfTomorrow { return nextTimed.document }
        return (allDayToday.min() ?? later.min())?.document
    }

    private struct Candidate: Comparable {
        let document: ConnectorDocument
        let start: Date

        static func < (lhs: Candidate, rhs: Candidate) -> Bool {
            lhs.start == rhs.start ? lhs.document.externalID < rhs.document.externalID : lhs.start < rhs.start
        }

        static func == (lhs: Candidate, rhs: Candidate) -> Bool {
            lhs.start == rhs.start && lhs.document.externalID == rhs.document.externalID
        }
    }

    private static func calendar(_ timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }
}

/// The calendar database as the connector sees it. Created per sync and used
/// on one task; the production implementation wraps `EKEventStore`.
protocol CalendarEventStoreReading {
    /// Number of event calendars the app is allowed to see.
    func visibleCalendarCount() -> Int
    /// Events overlapping `interval`, in no guaranteed order. `interval` must
    /// not exceed EventKit's four year predicate limit.
    func events(in interval: DateInterval) -> [CalendarEventSnapshot]
}

/// The documents one calendar sync commits.
struct CalendarDocumentSelection: Equatable, Sendable {
    /// In start order.
    var documents: [ConnectorDocument]
    /// Documents left out because the calendar exceeded the document limit.
    var omittedCount: Int
}

struct CalendarConnector: SourceConnector {
    static let noCalendarsMessage =
        "No calendars are visible to MacBrain. Check that the Calendar app shows at least one calendar and that MacBrain has Full Access under Privacy & Security → Calendars, then sync again."
    /// Upper bound on the documents one calendar sync commits.
    static let defaultMaximumDocuments = 5_000

    private static let logger = Logger(subsystem: "com.macbrain.app", category: "connectors")

    let kind: SourceConnectorKind = .calendar
    let window: CalendarSyncWindow
    let maximumDocuments: Int
    private let calendar: Calendar
    private let noCalendarsRecheckDelay: Duration
    private let now: @Sendable () -> Date
    private let requestAccess: @Sendable () async throws -> Bool
    private let makeStore: @Sendable () -> any CalendarEventStoreReading

    init(
        window: CalendarSyncWindow = CalendarSyncWindow(),
        maximumDocuments: Int = CalendarConnector.defaultMaximumDocuments,
        calendar: Calendar = .autoupdatingCurrent,
        noCalendarsRecheckDelay: Duration = .seconds(1),
        now: @escaping @Sendable () -> Date = { .now },
        requestAccess: @escaping @Sendable () async throws -> Bool = CalendarConnector.requestSystemAccess,
        makeStore: @escaping @Sendable () -> any CalendarEventStoreReading = { EventKitCalendarStore() }
    ) {
        self.window = window
        self.maximumDocuments = max(1, maximumDocuments)
        self.calendar = calendar
        self.noCalendarsRecheckDelay = noCalendarsRecheckDelay
        self.now = now
        self.requestAccess = requestAccess
        self.makeStore = makeStore
    }

    static func requestSystemAccess() async throws -> Bool {
        try await ApplePermissionGate.shared.requestCalendarAccess()
    }

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        let granted = try await requestAccess()
        guard granted else {
            throw ConnectorError.permissionDenied(
                "Calendar permission was not granted. Enable it in System Settings, then reauthorize."
            )
        }

        // A store created after the grant sees the user's calendars; one
        // created before it would need a reset.
        var store = makeStore()
        if store.visibleCalendarCount() == 0 {
            // Look once more with a new store before reporting an error, in
            // case the first one was asked before its calendars had loaded.
            try await Task.sleep(for: noCalendarsRecheckDelay)
            store = makeStore()
        }
        guard store.visibleCalendarCount() > 0 else {
            // Distinct from "calendars exist but hold no events in the window",
            // which is a successful, empty sync.
            throw ConnectorError.sourceUnavailable(Self.noCalendarsMessage)
        }

        let now = now()
        var seenOccurrences = Set<OccurrenceKey>()
        var events: [CalendarEventSnapshot] = []
        let slices = window.slices(around: now, calendar: calendar)
        for (index, slice) in slices.enumerated() {
            try Task.checkCancellation()
            SyncHeartbeat.beat(SyncProgress(activity: "Reading calendar", completed: index, total: slices.count))
            // An event that spans a slice boundary is returned by both slices.
            for event in store.events(in: slice)
            where seenOccurrences.insert(OccurrenceKey(event)).inserted {
                events.append(event)
            }
        }

        let selection = Self.selectDocuments(
            for: events,
            connectorID: record.id,
            window: window,
            now: now,
            calendar: calendar,
            maximumDocuments: maximumDocuments
        )
        if selection.omittedCount > 0 {
            // Counts only: a sync returns documents and has no other channel
            // for telling anyone that the calendar was larger than the limit.
            Self.logger.notice(
                "Calendar index limited to \(selection.documents.count, privacy: .public) documents nearest to today; \(selection.omittedCount, privacy: .public) omitted"
            )
        }
        return selection.documents
    }

    /// Turns the deduplicated occurrences of one sync into documents.
    ///
    /// A single event is one document. A repeating event gets one document
    /// per occurrence inside `window.recurringDetailRange`, plus one series
    /// document when any of its occurrences fall outside that range. If the
    /// total exceeds `maximumDocuments`, the documents nearest to `now` are kept.
    static func selectDocuments(
        for events: [CalendarEventSnapshot],
        connectorID: UUID,
        window: CalendarSyncWindow = CalendarSyncWindow(),
        now: Date = .now,
        calendar: Calendar = .autoupdatingCurrent,
        maximumDocuments: Int = CalendarConnector.defaultMaximumDocuments
    ) -> CalendarDocumentSelection {
        let detailRange = window.recurringDetailRange(around: now, calendar: calendar)
        let baseIdentifierCounts = events.reduce(into: [String: Int]()) { counts, event in
            counts[baseIdentifier(for: event), default: 0] += 1
        }

        var entries: [DocumentEntry] = []
        var seriesOccurrences: [String: [CalendarEventSnapshot]] = [:]
        for event in events {
            let base = baseIdentifier(for: event)
            if event.isRecurring {
                seriesOccurrences[base, default: []].append(event)
                guard detailRange.contains(event.startDate) else { continue }
            }
            // Occurrences of a repeating event share one identifier, so each
            // needs its start to stay a separate document.
            let sharesIdentifier = event.isRecurring || baseIdentifierCounts[base, default: 0] > 1
            entries.append(DocumentEntry(
                document: occurrenceDocument(
                    for: event,
                    externalID: sharesIdentifier ? "\(base)|\(event.startDate.ISO8601Format())" : base,
                    connectorID: connectorID,
                    calendar: calendar
                ),
                start: event.startDate,
                end: event.endDate,
                tieBreaker: event.calendarItemIdentifier
            ))
        }
        for (base, unsorted) in seriesOccurrences {
            guard unsorted.contains(where: { !detailRange.contains($0.startDate) }) else { continue }
            let occurrences = unsorted.sorted { $0.startDate < $1.startDate }
            guard let first = occurrences.first, let last = occurrences.last else { continue }
            entries.append(DocumentEntry(
                document: seriesDocument(
                    for: occurrences,
                    externalID: "\(base)|series",
                    connectorID: connectorID,
                    now: now,
                    calendar: calendar
                ),
                start: first.startDate,
                end: max(first.endDate, last.endDate),
                tieBreaker: first.calendarItemIdentifier
            ))
        }

        let limit = max(1, maximumDocuments)
        let omittedCount = max(0, entries.count - limit)
        if omittedCount > 0 {
            entries = Array(
                entries
                    .sorted { lhs, rhs in
                        let lhsDistance = lhs.distance(from: now)
                        let rhsDistance = rhs.distance(from: now)
                        if lhsDistance != rhsDistance { return lhsDistance < rhsDistance }
                        if lhs.start != rhs.start { return lhs.start > rhs.start }
                        return lhs.document.externalID < rhs.document.externalID
                    }
                    .prefix(limit)
            )
        }
        entries.sort { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            if lhs.tieBreaker != rhs.tieBreaker { return lhs.tieBreaker < rhs.tieBreaker }
            return lhs.document.externalID < rhs.document.externalID
        }
        return CalendarDocumentSelection(documents: entries.map(\.document), omittedCount: omittedCount)
    }

    private struct DocumentEntry {
        let document: ConnectorDocument
        let start: Date
        let end: Date
        let tieBreaker: String

        /// Zero while `now` is inside the entry's span, otherwise the time to its nearer edge.
        func distance(from now: Date) -> TimeInterval {
            if now < start { return start.timeIntervalSince(now) }
            if now > end { return now.timeIntervalSince(end) }
            return 0
        }
    }

    private static func occurrenceDocument(
        for event: CalendarEventSnapshot,
        externalID: String,
        connectorID: UUID,
        calendar: Calendar
    ) -> ConnectorDocument {
        let dates = EventDates(start: event.startDate, end: event.endDate, isAllDay: event.isAllDay, calendar: calendar)
        let attendees = event.attendeeNames.joined(separator: ", ")
        let notes = event.notes ?? ""
        let location = event.location ?? ""
        var metadata = [
            "calendar": event.calendarTitle,
            "location": location,
            "attendees": attendees,
            "url": event.url?.absoluteString ?? "",
        ]
        metadata.merge(dates.metadata) { _, date in date }
        return ConnectorDocument(
            connectorID: connectorID,
            externalID: externalID,
            title: event.title ?? "Untitled event",
            text:
                "Calendar: \(event.calendarTitle)\nStart: \(dates.startText)\nEnd: \(dates.endText)\nLocation: \(location)\nAttendees: \(attendees)\n\n\(notes)",
            sourceLabel: "Calendar: \(event.calendarTitle)",
            createdAt: event.creationDate,
            modifiedAt: event.lastModifiedDate,
            metadata: metadata
        )
    }

    /// One document for a whole repeating event. `occurrences` are all of its
    /// occurrences in the sync window, in start order.
    ///
    /// The document's own dates, title, place and notes are those of the next
    /// occurrence at or after `now`, so the series can answer "what is next"
    /// even when that occurrence is too far off to have its own document. A
    /// series with nothing left in the window uses its last occurrence.
    /// `seriesFirst` and `seriesLast` are the starts of the first and last
    /// occurrence in the window, not of the series itself.
    private static func seriesDocument(
        for occurrences: [CalendarEventSnapshot],
        externalID: String,
        connectorID: UUID,
        now: Date,
        calendar: Calendar
    ) -> ConnectorDocument {
        let first = occurrences[0]
        let last = occurrences[occurrences.count - 1]
        let today = calendar.startOfDay(for: now)
        // An all-day occurrence today starts at midnight and still counts.
        let upcoming = occurrences.first { $0.startDate >= ($0.isAllDay ? today : now) }
        let anchor = upcoming ?? last
        let recurrence = anchor.recurrenceSummary
            ?? occurrences.lazy.compactMap(\.recurrenceSummary).first
            ?? "Repeating event"
        let dates = EventDates(start: anchor.startDate, end: anchor.endDate, isAllDay: anchor.isAllDay, calendar: calendar)
        let firstDates = EventDates(start: first.startDate, end: first.endDate, isAllDay: first.isAllDay, calendar: calendar)
        let lastDates = EventDates(start: last.startDate, end: last.endDate, isAllDay: last.isAllDay, calendar: calendar)
        let attendees = anchor.attendeeNames.joined(separator: ", ")
        let notes = anchor.notes ?? ""
        let location = anchor.location ?? ""
        var metadata = [
            "calendar": anchor.calendarTitle,
            "location": location,
            "attendees": attendees,
            "url": anchor.url?.absoluteString ?? "",
            "series": "true",
            "recurrence": recurrence,
            "occurrences": String(occurrences.count),
            "seriesFirst": firstDates.metadata["start"] ?? "",
            "seriesLast": lastDates.metadata["start"] ?? "",
        ]
        metadata.merge(dates.metadata) { _, date in date }
        let occurrenceLine = upcoming == nil
            ? "Most recent occurrence: \(dates.startText)"
            : "Next occurrence: \(dates.startText)"
        return ConnectorDocument(
            connectorID: connectorID,
            externalID: externalID,
            title: anchor.title ?? "Untitled event",
            text:
                "Calendar: \(anchor.calendarTitle)\nRepeats: \(recurrence)\n\(occurrenceLine)\nOccurrences indexed: \(occurrences.count), from \(firstDates.startText) to \(lastDates.startText). Only this period is indexed; the series may have begun earlier and may continue later.\nLocation: \(location)\nAttendees: \(attendees)\n\n\(notes)",
            sourceLabel: "Calendar: \(anchor.calendarTitle)",
            createdAt: occurrences.compactMap(\.creationDate).min(),
            modifiedAt: occurrences.compactMap(\.lastModifiedDate).max(),
            metadata: metadata
        )
    }

    /// An event's start and end as stored in metadata and shown in text.
    ///
    /// `start` and `end` are instants for every event; see
    /// `ConnectorMetadataDate`. For an all-day event they are the local
    /// midnight that begins its first day and the one that ends its last day,
    /// and `startDay` / `endDay` name those days.
    private struct EventDates {
        let metadata: [String: String]
        let startText: String
        let endText: String

        init(start: Date, end: Date, isAllDay: Bool, calendar: Calendar) {
            guard isAllDay else {
                metadata = [
                    "start": ConnectorMetadataDate.instantString(start),
                    "end": ConnectorMetadataDate.instantString(end),
                ]
                startText = start.formatted()
                endText = end.formatted()
                return
            }
            // EventKit ends an all-day event at 23:59:59 of its last day; an
            // end at the following midnight means the same last day.
            let endsAtMidnight = end > start && calendar.startOfDay(for: end) == end
            let lastMoment = endsAtMidnight ? end.addingTimeInterval(-1) : end
            let firstDayStart = calendar.startOfDay(for: start)
            let lastDayStart = calendar.startOfDay(for: max(lastMoment, start))
            let lastDayEnd = calendar.date(byAdding: .day, value: 1, to: lastDayStart)
                ?? lastDayStart.addingTimeInterval(86_400)
            metadata = [
                "start": ConnectorMetadataDate.instantString(firstDayStart),
                "end": ConnectorMetadataDate.instantString(lastDayEnd),
                "allDay": "true",
                "startDay": ConnectorMetadataDate.dayString(firstDayStart, timeZone: calendar.timeZone),
                "endDay": ConnectorMetadataDate.dayString(lastDayStart, timeZone: calendar.timeZone),
            ]
            var textStyle = Date.FormatStyle(date: .numeric, time: .omitted)
            textStyle.timeZone = calendar.timeZone
            startText = "\(firstDayStart.formatted(textStyle)) (all day)"
            endText = "\(lastDayStart.formatted(textStyle)) (all day)"
        }
    }

    private static func baseIdentifier(for event: CalendarEventSnapshot) -> String {
        event.eventIdentifier ?? event.calendarItemIdentifier
    }

    private struct OccurrenceKey: Hashable {
        let calendarItemIdentifier: String
        let start: Date

        init(_ event: CalendarEventSnapshot) {
            calendarItemIdentifier = event.calendarItemIdentifier
            start = event.startDate
        }
    }
}

/// `CalendarEventStoreReading` backed by EventKit.
final class EventKitCalendarStore: CalendarEventStoreReading {
    private let store = EKEventStore()
    private lazy var calendars = store.calendars(for: .event)

    func visibleCalendarCount() -> Int { calendars.count }

    func events(in interval: DateInterval) -> [CalendarEventSnapshot] {
        let predicate = store.predicateForEvents(
            withStart: interval.start, end: interval.end, calendars: calendars)
        return store.events(matching: predicate).map { event in
            CalendarEventSnapshot(
                calendarItemIdentifier: event.calendarItemIdentifier,
                eventIdentifier: event.eventIdentifier,
                isRecurring: event.hasRecurrenceRules || event.isDetached,
                recurrenceSummary: Self.recurrenceSummary(for: event.recurrenceRules ?? []),
                title: event.title,
                calendarTitle: event.calendar.title,
                startDate: event.startDate,
                endDate: event.endDate,
                isAllDay: event.isAllDay,
                location: event.location,
                attendeeNames: event.attendees?.compactMap(\.name) ?? [],
                notes: event.notes,
                url: event.url,
                creationDate: event.creationDate,
                lastModifiedDate: event.lastModifiedDate
            )
        }
    }

    /// A short description of how an event repeats, from its first rule:
    /// "Every day", "Every 2 weeks on Monday, Wednesday until 2027-06-30".
    static func recurrenceSummary(for rules: [EKRecurrenceRule], timeZone: TimeZone = .current) -> String? {
        guard let rule = rules.first else { return nil }
        let unit: (one: String, many: String) =
            switch rule.frequency {
            case .daily: ("day", "days")
            case .weekly: ("week", "weeks")
            case .monthly: ("month", "months")
            case .yearly: ("year", "years")
            @unknown default: ("period", "periods")
            }
        var summary = rule.interval > 1 ? "Every \(rule.interval) \(unit.many)" : "Every \(unit.one)"
        let weekdayNames = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
        let weekdays = (rule.daysOfTheWeek ?? []).compactMap { day -> String? in
            let index = day.dayOfTheWeek.rawValue - 1
            return weekdayNames.indices.contains(index) ? weekdayNames[index] : nil
        }
        if !weekdays.isEmpty { summary += " on " + weekdays.joined(separator: ", ") }
        if let end = rule.recurrenceEnd {
            if let endDate = end.endDate {
                let day = endDate.formatted(Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day())
                summary += " until \(day)"
            } else if end.occurrenceCount > 0 {
                summary += ", \(end.occurrenceCount) times"
            }
        }
        return summary
    }
}

struct RemindersConnector: SourceConnector {
    let kind: SourceConnectorKind = .reminders

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        let granted = try await ApplePermissionGate.shared.requestRemindersAccess()
        guard granted else {
            throw ConnectorError.permissionDenied(
                "Reminders permission was not granted. Enable it in System Settings, then reauthorize."
            )
        }

        let store = EKEventStore()
        let calendars = store.calendars(for: .reminder)
        let predicate = store.predicateForReminders(in: calendars)
        return try await withCheckedThrowingContinuation { continuation in
            store.fetchReminders(matching: predicate) { reminders in
                let documents = (reminders ?? []).map { reminder in
                    Self.document(
                        connectorID: record.id,
                        identifier: reminder.calendarItemIdentifier,
                        title: reminder.title ?? "Untitled reminder",
                        list: reminder.calendar.title,
                        isCompleted: reminder.isCompleted,
                        dueDate: reminder.dueDateComponents?.date,
                        completionDate: reminder.completionDate,
                        priority: reminder.priority,
                        notes: reminder.notes ?? "",
                        createdAt: reminder.creationDate,
                        modifiedAt: reminder.lastModifiedDate
                    )
                }
                continuation.resume(returning: documents)
            }
        }
    }

    static func document(
        connectorID: UUID,
        identifier: String,
        title: String,
        list: String,
        isCompleted: Bool,
        dueDate: Date?,
        completionDate: Date?,
        priority: Int,
        notes: String,
        createdAt: Date? = nil,
        modifiedAt: Date? = nil
    ) -> ConnectorDocument {
        let priorityLabel: String
        switch priority {
        case 1...4: priorityLabel = "High"
        case 5: priorityLabel = "Medium"
        case 6...9: priorityLabel = "Low"
        default: priorityLabel = "None"
        }
        return ConnectorDocument(
            connectorID: connectorID,
            externalID: identifier,
            title: title,
            text: "List: \(list)\nCompleted: \(isCompleted ? "Yes" : "No")\nDue: \(dueDate?.formatted() ?? "No due date")\nPriority: \(priorityLabel)\n\n\(notes)",
            sourceLabel: "Reminders: \(list)",
            createdAt: createdAt,
            modifiedAt: modifiedAt,
            metadata: [
                "list": list,
                "completed": isCompleted ? "true" : "false",
                "due": dueDate?.ISO8601Format() ?? "",
                "completedAt": completionDate?.ISO8601Format() ?? "",
                "priority": priorityLabel.lowercased(),
            ]
        )
    }
}

struct ContactsConnector: SourceConnector {
    let kind: SourceConnectorKind = .contacts

    static let requiredKeyNames: [String] = [
        CNContactIdentifierKey,
        CNContactGivenNameKey,
        CNContactMiddleNameKey,
        CNContactFamilyNameKey,
        CNContactNicknameKey,
        CNContactOrganizationNameKey,
        CNContactJobTitleKey,
        CNContactEmailAddressesKey,
        CNContactPhoneNumbersKey,
        CNContactUrlAddressesKey,
    ]

    static func displayName(
        givenName: String,
        middleName: String,
        familyName: String,
        nickname: String
    ) -> String {
        let fullName = [givenName, middleName, familyName]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return fullName.isEmpty ? nickname : fullName
    }

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        let granted = try await ApplePermissionGate.shared.requestContactsAccess()
        guard granted else {
            throw ConnectorError.permissionDenied(
                "Contacts permission was not granted. Enable it in System Settings, then reauthorize."
            )
        }

        let store = CNContactStore()
        let keys = Self.requiredKeyNames.map { $0 as CNKeyDescriptor }
        let request = CNContactFetchRequest(keysToFetch: keys)
        var documents: [ConnectorDocument] = []
        try store.enumerateContacts(with: request) { contact, _ in
            let name = Self.displayName(
                givenName: contact.givenName,
                middleName: contact.middleName,
                familyName: contact.familyName,
                nickname: contact.nickname
            )
            let emails = contact.emailAddresses.map { $0.value as String }.joined(separator: ", ")
            let phones = contact.phoneNumbers.map { $0.value.stringValue }.joined(separator: ", ")
            let urls = contact.urlAddresses.map { $0.value as String }.joined(separator: ", ")
            documents.append(
                ConnectorDocument(
                    connectorID: record.id,
                    externalID: contact.identifier,
                    title: name.isEmpty ? "Unnamed contact" : name,
                    text:
                        "Organization: \(contact.organizationName)\nRole: \(contact.jobTitle)\nEmail: \(emails)\nPhone: \(phones)\nWeb: \(urls)",
                    sourceLabel: "Contacts",
                    metadata: [
                        "organization": contact.organizationName, "jobTitle": contact.jobTitle,
                        "emails": emails, "phones": phones,
                    ]
                ))
        }
        return documents
    }
}

struct PhotosMetadataConnector: BatchedSourceConnector {
    let kind: SourceConnectorKind = .photos
    // Photo metadata is written into the local search index with each batch.
    // Keep this deliberately small so the first visible progress update is fast.
    private let batchSize = 25

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        try await syncBatch(record: record).documents
    }

    func syncBatch(record: ConnectorRecord) async throws -> ConnectorSyncBatch {
        let status = await ApplePermissionGate.shared.requestPhotosAccess()
        guard status == .authorized || status == .limited else {
            throw ConnectorError.permissionDenied("Photos permission was not granted. Enable it in System Settings, then reauthorize.")
        }
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let assets = PHAsset.fetchAssets(with: options)
        let offset = record.configuration.syncOffset ?? 0
        guard offset < assets.count else {
            return ConnectorSyncBatch(documents: [], nextOffset: nil, initialSyncCompleted: true, progressDescription: "Indexed \(record.documentCount) Photos metadata")
        }
        let endIndex = min(offset + batchSize, assets.count)
        var documents: [ConnectorDocument] = []
        for index in offset..<endIndex {
            let asset = assets.object(at: index)
            let mediaType: String
            switch asset.mediaType {
            case .image: mediaType = "Photo"
            case .video: mediaType = "Video"
            case .audio: mediaType = "Audio"
            default: mediaType = "Media"
            }
            let location = asset.location.map { "\($0.coordinate.latitude),\($0.coordinate.longitude)" } ?? ""
            let title = "\(mediaType) \(asset.creationDate?.formatted(date: .abbreviated, time: .shortened) ?? "unknown date")"
            let collections = PhotoCollectionMembership.names(containing: asset)
            documents.append(ConnectorDocument(
                connectorID: record.id, externalID: asset.localIdentifier, title: title,
                text: "Type: \(mediaType)\nCreated: \(asset.creationDate?.formatted() ?? "Unknown")\nFavorite: \(asset.isFavorite ? "Yes" : "No")\nCollections: \(collections)\nDimensions: \(asset.pixelWidth) × \(asset.pixelHeight)\nDuration: \(asset.duration) seconds\nLocation: \(location)",
                sourceLabel: "Photos metadata", createdAt: asset.creationDate, modifiedAt: asset.modificationDate,
                metadata: Self.metadata(
                    mediaType: mediaType, isFavorite: asset.isFavorite, collections: collections,
                    width: asset.pixelWidth, height: asset.pixelHeight, location: location,
                    creationDate: asset.creationDate
                )
            ))
        }
        let hasMore = endIndex < assets.count
        return ConnectorSyncBatch(documents: documents, nextOffset: hasMore ? endIndex : nil, initialSyncCompleted: !hasMore, progressDescription: "Indexed \(endIndex) of \(assets.count) Photos metadata")
    }

    /// A photo's metadata. `created` is the capture instant in the UTC form
    /// of `ConnectorMetadataDate`, absent when Photos has no date for it.
    static func metadata(
        mediaType: String,
        isFavorite: Bool,
        collections: String,
        width: Int,
        height: Int,
        location: String,
        creationDate: Date?
    ) -> [String: String] {
        var metadata = [
            "mediaType": mediaType, "favorite": isFavorite ? "true" : "false", "collections": collections,
            "width": "\(width)", "height": "\(height)", "location": location,
        ]
        if let creationDate { metadata["created"] = ConnectorMetadataDate.instantString(creationDate) }
        return metadata
    }
}

enum PhotoCollectionMembership {
    static func names(containing asset: PHAsset) -> String {
        let albums = PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil)
        let smartAlbums = PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .smartAlbum, options: nil)
        var names: [String] = []
        albums.enumerateObjects { collection, _, _ in names.append(collection.localizedTitle ?? "") }
        smartAlbums.enumerateObjects { collection, _, _ in names.append(collection.localizedTitle ?? "") }
        return format(names)
    }

    static func format(_ names: [String]) -> String {
        let unique = Set(names.filter { !$0.isEmpty })
        return unique.isEmpty ? "No collection" : unique.sorted().joined(separator: ", ")
    }
}

@MainActor
private final class ApplePermissionGate {
    static let shared = ApplePermissionGate()

    private let calendarStore = EKEventStore()
    private let remindersStore = EKEventStore()
    private let contactsStore = CNContactStore()

    private init() {}

    func requestCalendarAccess() async throws -> Bool {
        guard EKEventStore.authorizationStatus(for: .event) == .notDetermined else {
            return EKEventStore.authorizationStatus(for: .event) == .fullAccess
        }
        return try await withForegroundPermissionWindow {
            try await calendarStore.requestFullAccessToEvents()
        }
    }

    func requestRemindersAccess() async throws -> Bool {
        guard EKEventStore.authorizationStatus(for: .reminder) == .notDetermined else {
            return EKEventStore.authorizationStatus(for: .reminder) == .fullAccess
        }
        return try await withForegroundPermissionWindow {
            try await remindersStore.requestFullAccessToReminders()
        }
    }

    func requestContactsAccess() async throws -> Bool {
        guard CNContactStore.authorizationStatus(for: .contacts) == .notDetermined else {
            return CNContactStore.authorizationStatus(for: .contacts) == .authorized
        }
        return try await withForegroundPermissionWindow {
            try await contactsStore.requestAccess(for: .contacts)
        }
    }

    func requestPhotosAccess() async -> PHAuthorizationStatus {
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard current == .notDetermined else { return current }
        return await withForegroundPermissionWindow {
            return await withCheckedContinuation { continuation in
                PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
                    continuation.resume(returning: status)
                }
            }
        }
    }

    private func withForegroundPermissionWindow<T: Sendable>(
        _ operation: () async throws -> T
    ) async rethrows -> T {
        let restoreAccessory = NSApp.activationPolicy() == .accessory
        if restoreAccessory {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate(ignoringOtherApps: true)
        defer {
            if restoreAccessory {
                NSApp.setActivationPolicy(.accessory)
            }
        }
        // The watchdog must not stop a sync whose question is still on screen.
        let waiting = PermissionWait.keepingSyncAlive()
        defer { waiting.cancel() }
        return try await operation()
    }
}
