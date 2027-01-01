import SwiftUI

/// Measurements of the conversation.
enum ChatLayout {
    /// The widest a line of an answer gets.
    static let readingWidth: CGFloat = 620
    /// Below this the conversation is laid out for a narrow window.
    static let compactWidth: CGFloat = 560

    /// Between a question and its answer, and between two exchanges.
    static let messageSpacing: CGFloat = 12
    /// Above and below the conversation.
    static let verticalPadding: CGFloat = 16

    static func isCompact(width: CGFloat) -> Bool { width > 0 && width < compactWidth }
}

extension EnvironmentValues {
    /// The conversation is in a narrow window.
    @Entry var isCompactChat = false
}
