import Foundation

/// How often connected sources are synced by themselves.
enum SyncFrequency: String, CaseIterable, Identifiable, Sendable {
    case fiveMinutes, thirtyMinutes, hourly, manual

    var id: Self { self }

    var title: String {
        switch self {
        case .fiveMinutes: "Every 5 minutes"
        case .thirtyMinutes: "Every 30 minutes"
        case .hourly: "Every hour"
        case .manual: "Only when I ask"
        }
    }

    var interval: Duration? {
        switch self {
        case .fiveMinutes: .seconds(300)
        case .thirtyMinutes: .seconds(1_800)
        case .hourly: .seconds(3_600)
        case .manual: nil
        }
    }
}

/// How long a chat is kept after it was last used.
enum ChatRetention: String, CaseIterable, Identifiable, Sendable {
    case forever, ninetyDays, thirtyDays

    var id: Self { self }

    var title: String {
        switch self {
        case .forever: "Never"
        case .ninetyDays: "After 90 days"
        case .thirtyDays: "After 30 days"
        }
    }

    /// Chats last used before this are deleted.
    func cutoff(from now: Date = .now) -> Date? {
        switch self {
        case .forever: nil
        case .ninetyDays: now.addingTimeInterval(-90 * 86_400)
        case .thirtyDays: now.addingTimeInterval(-30 * 86_400)
        }
    }
}
