import Foundation

/// A date filter a typed operation applies: the range a question named and
/// how the question bounds it. "last week" keeps items inside the week,
/// "since June" keeps items from 1 June on, "before May" items before 1 May.
struct StructuredDateFilter: Equatable, Sendable {
    enum Bound: Equatable, Sendable {
        /// Inside the named range.
        case within
        /// From the start of the range on.
        case since
        /// From the end of the range on.
        case after
        /// Before the start of the range.
        case before
        /// Up to the end of the range.
        case until
        /// From `named.start`, the moment the question was asked, on; all-day
        /// events of that day still count.
        case upcoming
    }

    /// The range the words named.
    let named: DatePhraseRange
    let bound: Bound
    /// The zone `named` was resolved in; its local days bound all-day events.
    let timeZone: TimeZone
    /// The words that named the range, as written ("next Friday"), so an
    /// answer can say how it read them.
    var phrase: String?

    init(named: DatePhraseRange, bound: Bound = .within, timeZone: TimeZone, phrase: String? = nil) {
        self.named = named
        self.bound = bound
        self.timeZone = timeZone
        self.phrase = phrase
    }

    init(match: DatePhraseMatch, timeZone: TimeZone) {
        let bound: Bound = switch match.bound {
        case nil: .within
        case .since: .since
        case .after: .after
        case .before: .before
        case .until: .until
        }
        self.init(named: match.range, bound: bound, timeZone: timeZone, phrase: match.phrase)
    }

    /// Items at or after this instant, or no lower limit.
    var lowerBound: Date? {
        switch bound {
        case .within, .since, .upcoming: named.start
        case .after: named.end
        case .before, .until: nil
        }
    }

    /// Items before this instant, or no upper limit.
    var upperBound: Date? {
        switch bound {
        case .within, .until: named.end
        case .before: named.start
        case .since, .after, .upcoming: nil
        }
    }

    /// The first local day kept (`yyyy-MM-dd`), for all-day events.
    var lowerDay: String? {
        lowerBound.map { ConnectorMetadataDate.dayString($0, timeZone: timeZone) }
    }

    /// The first local day no longer kept, for all-day events.
    var upperDayExclusive: String? {
        upperBound.map { ConnectorMetadataDate.dayString($0, timeZone: timeZone) }
    }
}

/// The order a typed operation lists its items in.
enum StructuredOrder: Equatable, Sendable {
    case oldestFirst
    case newestFirst
}

/// Which reminders `reminders(status:dueIn:)` keeps.
enum ReminderStatus: Equatable, Sendable {
    /// Every reminder.
    case any
    /// Not completed.
    case incomplete
    /// Completed; a date range applies to the completion date.
    case completed
    /// Not completed and due before now.
    case overdue
}

/// What an answer from a typed operation leads with.
enum StructuredPresentation: Equatable, Sendable {
    /// A list of the matching items.
    case list
    /// How many items match, followed by the first of them.
    case count
}

/// Named arguments of `LocalSourceRepository.events(in:attendee:…)`.
struct EventQuery: Equatable, Sendable {
    var range: StructuredDateFilter?
    var attendee: String?
    /// Words the event's title must hold ("flights"), compared as search
    /// compares them (`EvidencePresentation.matchKey`).
    var topic: String?
    var order: StructuredOrder = .oldestFirst
    var limit: Int = StructuredQueryLimits.defaultItems
    var presentation: StructuredPresentation = .list
}

/// Which way the mail a question is about went.
enum MailDirection: Equatable, Sendable {
    /// Not said: mail the user received and mail they sent.
    case any
    /// "how many emails did I get": everything outside the Sent mailbox.
    case received
    /// "emails I sent": the Sent mailbox.
    case sent
}

/// Named arguments of `LocalSourceRepository.mail(from:to:in:…)`.
struct MailQuery: Equatable, Sendable {
    var direction: MailDirection = .any
    var sender: String?
    var recipient: String?
    var range: StructuredDateFilter?
    /// "emails from June": `sender` is the name, and when no sender matches
    /// it this month is used as the range instead, which the answer says.
    var monthIfNoSender: StructuredDateFilter?
    var order: StructuredOrder = .newestFirst
    var limit: Int = StructuredQueryLimits.defaultItems
    var presentation: StructuredPresentation = .list
}

/// Named arguments of `LocalSourceRepository.messages(from:in:…)`.
struct MessageQuery: Equatable, Sendable {
    var person: String?
    var range: StructuredDateFilter?
    /// Only conversations the user wrote in, counting the user's messages:
    /// "how many messages did I send", "messages to Riya".
    var byMe = false
    /// As `MailQuery.monthIfNoSender`.
    var monthIfNoSender: StructuredDateFilter?
    var order: StructuredOrder = .newestFirst
    var limit: Int = StructuredQueryLimits.defaultItems
    var presentation: StructuredPresentation = .list
    /// What a count counts: "how many messages" asks for messages (the sum
    /// of each conversation day's `messageCount`), "how many conversations"
    /// for conversation days.
    var countUnit: MessageCountUnit = .conversations
}

/// The unit a Messages count is given in.
enum MessageCountUnit: Equatable, Sendable {
    /// Messages: the sum of `messageCount` over the matching days.
    case messages
    /// Conversation days: the matching documents.
    case conversations
}

/// Named arguments of `LocalSourceRepository.photos(takenIn:mediaType:…)`.
struct PhotoQuery: Equatable, Sendable {
    /// The capture date's range (`created`).
    var range: StructuredDateFilter?
    /// Only items of this `mediaType` ("Photo", "Video"), or every item.
    var mediaType: String?
    var order: StructuredOrder = .newestFirst
    var limit: Int = StructuredQueryLimits.defaultItems
    var presentation: StructuredPresentation = .list
}

/// Named arguments of `LocalSourceRepository.reminders(status:dueIn:…)`.
struct ReminderQuery: Equatable, Sendable {
    var status: ReminderStatus
    /// The due date's range, or the completion date's for `.completed`.
    var range: StructuredDateFilter?
    var order: StructuredOrder = .oldestFirst
    var limit: Int = StructuredQueryLimits.defaultItems
    var presentation: StructuredPresentation = .list
}

/// Named arguments of `LocalSourceRepository.notes(modifiedIn:folder:…)`.
struct NoteQuery: Equatable, Sendable {
    var range: StructuredDateFilter?
    var folder: String?
    var order: StructuredOrder = .newestFirst
    var limit: Int = StructuredQueryLimits.defaultItems
    var presentation: StructuredPresentation = .list
}

enum StructuredQueryLimits {
    /// Items an answer lists unless the question asks for fewer.
    static let defaultItems = 20
    /// The most items one answer lists.
    static let maximumItems = 50
}

/// One calendar event a typed operation returned.
struct CalendarEventItem: Equatable, Sendable {
    let document: ConnectorDocument
    var title: String { document.title }
    var start: Date? { ConnectorMetadataDate.instant(document.metadata["start"]) }
    var end: Date? { ConnectorMetadataDate.instant(document.metadata["end"]) }
    var isAllDay: Bool { ConnectorMetadataDate.allDayString(in: document.metadata, key: "start") != nil }
    var startDay: String? { ConnectorMetadataDate.allDayString(in: document.metadata, key: "start") }
    var endDay: String? { ConnectorMetadataDate.allDayString(in: document.metadata, key: "end") }
    var location: String? { document.metadata["location"]?.nonEmpty }
    var attendees: String? { document.metadata["attendees"]?.nonEmpty }
    var calendar: String? { document.metadata["calendar"]?.nonEmpty }
    var isSeries: Bool { document.metadata["series"] == "true" }
}

/// One email a typed operation returned.
struct MailItem: Equatable, Sendable {
    let document: ConnectorDocument
    var subject: String { document.title }
    /// The sender's name and address as stored, e.g. "Riya Shah <riya@example.com>".
    var sender: String? {
        let address = document.metadata["sender"]?.nonEmpty
        guard let name = document.metadata["senderName"]?.nonEmpty, name != address else { return address }
        return address.map { "\(name) <\($0)>" } ?? name
    }
    /// The sender's name, or the address when no name is stored.
    var senderDisplayName: String? {
        document.metadata["senderName"]?.nonEmpty ?? document.metadata["sender"]?.nonEmpty
    }
    var recipients: String? { document.metadata["recipients"]?.nonEmpty }
    var sent: Date? { ConnectorMetadataDate.instant(document.metadata["sentDate"]) }
}

/// One conversation day (or part of one) a typed operation returned.
struct MessageConversationItem: Equatable, Sendable {
    let document: ConnectorDocument
    var title: String { document.title }
    var chatName: String? { document.metadata["chatName"]?.nonEmpty }
    var participants: String? { document.metadata["participants"]?.nonEmpty }
    var firstMessage: Date? { ConnectorMetadataDate.instant(document.metadata["date"]) }
    var lastMessage: Date? { ConnectorMetadataDate.instant(document.metadata["endDate"]) }
    var messageCount: Int? { document.metadata["messageCount"].flatMap { Int($0) } }
}

/// One Photos library item (photo, video, …) a typed operation returned.
struct PhotoItem: Equatable, Sendable {
    let document: ConnectorDocument
    var title: String { document.title }
    var mediaType: String? { document.metadata["mediaType"]?.nonEmpty }
    var created: Date? { ConnectorMetadataDate.instant(document.metadata["created"]) }
    var isFavorite: Bool { document.metadata["favorite"] == "true" }
}

/// One reminder a typed operation returned.
struct ReminderItem: Equatable, Sendable {
    let document: ConnectorDocument
    var title: String { document.title }
    var due: Date? { ConnectorMetadataDate.instant(document.metadata["due"]) }
    var isCompleted: Bool { document.metadata["completed"] == "true" }
    var completedAt: Date? { ConnectorMetadataDate.instant(document.metadata["completedAt"]) }
    var list: String? { document.metadata["list"]?.nonEmpty }
}

/// One note a typed operation returned.
struct NoteItem: Equatable, Sendable {
    let document: ConnectorDocument
    var title: String { document.title }
    var modified: Date? { ConnectorMetadataDate.instant(document.metadata["modified"]) }
    var folder: String? { document.metadata["folder"]?.nonEmpty }
}

/// What the index of one connector can be trusted to hold.
struct StructuredCoverage: Equatable, Sendable {
    /// Items outside this span are not indexed (Calendar's sync window, the
    /// oldest mail kept once Mail is at its cap). Nil: no limit is known.
    var indexed: DateInterval?
    /// Repeating events have one document per occurrence only inside this
    /// span, and one series document beyond it.
    var recurringDetail: DateInterval?
    /// A sync is under way, so recent items may still be missing.
    var mayBeIncomplete = false
    /// The oldest of the sources' last successful syncs: an empty answer is
    /// only known to hold up to then.
    var lastSync: Date?
    /// Set to the candidate limit when more items matched the date and
    /// status conditions than were read, so the count may be incomplete.
    var candidateLimitReached: Int?
}

/// What a typed operation found: the first `items` in the requested order
/// and how many matched in all.
struct StructuredQueryResult<Item: Equatable & Sendable>: Equatable, Sendable {
    let items: [Item]
    let totalCount: Int
    /// For messages, the messages in every matching conversation part (the
    /// user's own messages for `MessageQuery.byMe`).
    let totalMessages: Int?
    let capturedAt: Date
    var coverage = StructuredCoverage()
    /// How many matches hold each value of the filter's `breakdownKey`
    /// (Photos: "Photo" → 10, "Video" → 2). Empty without one.
    var breakdown: [String: Int] = [:]
    /// The sources that were queried.
    var sourceIDs: Set<UUID> = []
}

/// The outcome of a typed operation, with the same source states as
/// `ConnectorQueryExecution`.
enum StructuredQueryExecution<Item: Equatable & Sendable>: Equatable, Sendable {
    case result(StructuredQueryResult<Item>, sourceKinds: Set<SourceConnectorKind>)
    case notConnected(requestedKinds: Set<SourceConnectorKind>)
    case permissionNeeded(sourceKinds: Set<SourceConnectorKind>)
    case paused(sourceKinds: Set<SourceConnectorKind>)
    case indexUnavailable(sourceKinds: Set<SourceConnectorKind>)
    case failed(String)
}

private extension String {
    var nonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
