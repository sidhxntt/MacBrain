import Foundation

enum MainWorkspaceSection: Hashable, CaseIterable, Identifiable {
    case chats
    case sources
    case preferences

    var id: Self { self }

    /// The rows above the chats. An open chat's own row stands for `.chats`.
    static let primarySidebarItems: [Self] = [.sources]

    var title: String {
        switch self {
        case .chats: "Chats"
        case .sources: "Sources"
        case .preferences: "Settings"
        }
    }

    var symbolName: String {
        switch self {
        case .chats: "bubble.left.and.bubble.right"
        case .sources: "externaldrive"
        case .preferences: "gearshape"
        }
    }
}
