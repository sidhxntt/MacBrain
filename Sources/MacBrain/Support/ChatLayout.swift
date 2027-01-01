import SwiftUI

/// Measurements the desktop window and the sidebar share.
enum ChatLayout {
    /// The widest a line of an answer gets.
    static let readingWidth: CGFloat = 700
    /// Below this the conversation is laid out for the sidebar.
    static let compactWidth: CGFloat = 560

    static func isCompact(width: CGFloat) -> Bool { width > 0 && width < compactWidth }
}

extension EnvironmentValues {
    /// The conversation is as narrow as the sidebar.
    @Entry var isCompactChat = false
}
