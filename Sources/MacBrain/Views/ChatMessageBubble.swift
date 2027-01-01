import SwiftUI

struct ChatMessageBubble: View {
    let message: ChatMessage
    var isLatest = false
    var isStreaming = false
    let support: AnswerSupportStore
    /// Whether the rows behind a count start open.
    var showsRecords = false
    var onRetry: (() -> Void)?

    var body: some View {
        switch message.role {
        case .user:
            UserMessageView(text: message.text)
        case .assistant:
            AssistantMessageView(
                message: message, isLatest: isLatest, isStreaming: isStreaming, support: support,
                showsRecords: showsRecords, onRetry: onRetry
            )
        }
    }
}
