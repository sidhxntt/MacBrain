import Foundation

enum ConnectorQueryOperation: Equatable, Sendable {
    case count
    case newest(limit: Int)
    case oldest(limit: Int)
    case nextEvent
    case firstDueReminder
    /// A typed operation with a date, person, status or folder filter.
    case structured(StructuredOperation)
}

/// A typed operation and its named arguments, as the planner chose it.
/// `ConnectorQueryService` calls the matching `LocalSourceRepository`
/// function (`events(in:attendee:…)`, `mail(from:to:in:…)`, …).
enum StructuredOperation: Equatable, Sendable {
    case events(EventQuery)
    case mail(MailQuery)
    case messages(MessageQuery)
    case reminders(ReminderQuery)
    case notes(NoteQuery)
    case photos(PhotoQuery)

    /// The one connector kind the operation reads.
    var kind: SourceConnectorKind {
        switch self {
        case .events: .calendar
        case .mail: .appleMail
        case .messages: .messages
        case .reminders: .reminders
        case .notes: .appleNotes
        case .photos: .photos
        }
    }

    /// The date filter, when the operation has one.
    var range: StructuredDateFilter? {
        switch self {
        case .events(let query): query.range
        case .mail(let query): query.range
        case .messages(let query): query.range
        case .reminders(let query): query.range
        case .notes(let query): query.range
        case .photos(let query): query.range
        }
    }
}

enum SystemQueryDomain: String, CaseIterable, Hashable, Sendable {
    case identity
    case specifications
    case memory
    case processor
    case storage
    case operatingSystem
    case power
    case applications
    case network
    case uptime
    case displays
}

struct SystemQueryPlan: Equatable, Sendable {
    enum ResponseStyle: Equatable, Sendable {
        case direct
        case synthesizedOverview
    }

    let domains: Set<SystemQueryDomain>
    let responseStyle: ResponseStyle
}

enum LocalQueryPlan: Equatable, Sendable {
    case restricted(response: String)
    case system(SystemQueryPlan)
    case connectorCapability(scope: Set<SourceConnectorKind>)
    case connector(ConnectorQueryOperation, scope: Set<SourceConnectorKind>?)
    case evidenceSearch(scope: Set<SourceConnectorKind>?)
    case casual
}
