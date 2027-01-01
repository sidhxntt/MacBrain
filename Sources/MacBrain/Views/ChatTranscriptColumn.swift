import SwiftUI

struct ChatTranscriptColumn: View {
    @ObservedObject var store: ChatStore
    let endID: String
    /// A conversation shorter than this stands at its bottom, next to the
    /// message field.
    let minimumHeight: CGFloat
    /// Receives where the end is, from the top of the visible part.
    let onEndMoved: (CGFloat) -> Void
    @Environment(\.isCompactChat) private var isCompact

    var body: some View {
        let latest = store.messages.last
        LazyVStack(spacing: ChatLayout.messageSpacing) {
            ForEach(store.messages) { message in
                ChatMessageBubble(
                    message: message,
                    isLatest: message.id == latest?.id,
                    isStreaming: store.isSending && message.id == latest?.id,
                    support: store.answerSupport,
                    onRetry: message.id == latest?.id ? { store.retryLastResponse() } : nil
                )
                .id(message.id)
            }
            if store.isSending, latest?.role == .user {
                PendingAnswerView(text: ChatConversationView.pendingText(for: store.responseActivity))
            }
            Color.clear
                .frame(height: 1)
                .id(endID)
                .onGeometryChange(for: CGFloat.self) { geometry in
                    geometry.frame(in: .scrollView).maxY
                } action: { position in
                    onEndMoved(position)
                }
                .accessibilityHidden(true)
        }
        .frame(maxWidth: ChatLayout.readingWidth)
        .padding(.horizontal, isCompact ? 16 : 24)
        .padding(.vertical, ChatLayout.verticalPadding)
        .font(.callout)
        .frame(maxWidth: .infinity, minHeight: minimumHeight, alignment: .bottom)
    }
}
