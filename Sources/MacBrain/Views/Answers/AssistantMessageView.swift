import SwiftUI

/// One answer: its text, the sources it rests on and what can be done with it.
struct AssistantMessageView: View {
    let message: ChatMessage
    let isLatest: Bool
    let isStreaming: Bool
    let support: AnswerSupportStore
    let onRetry: (() -> Void)?

    @State private var showsRecords: Bool
    @State private var isHovering = false
    /// The source whose passage is shown.
    @State private var previewedSource: Int?

    init(
        message: ChatMessage, isLatest: Bool, isStreaming: Bool, support: AnswerSupportStore,
        showsRecords: Bool = false, onRetry: (() -> Void)?
    ) {
        self.message = message
        self.isLatest = isLatest
        self.isStreaming = isStreaming
        self.support = support
        self.onRetry = onRetry
        _showsRecords = State(initialValue: showsRecords)
    }

    var body: some View {
        let presentation = AnswerPresentation(
            text: message.text, chunkIDs: message.groundingChunkIDs, isStreaming: isStreaming
        )
        VStack(alignment: .leading, spacing: 8) {
            AnswerContentView(
                presentation: presentation, showsRecords: $showsRecords, support: support
            )
            .environment(\.openURL, OpenURLAction { open($0, in: presentation) })

            if !presentation.sources.isEmpty {
                AnswerSourcesRow(
                    title: presentation.state == .answer ? nil : "Closest matches",
                    sources: presentation.sources,
                    previewedSource: $previewedSource,
                    support: support
                )
            }

            AnswerActionsBar(
                messageID: message.id,
                isProminent: isLatest || isHovering,
                support: support,
                copiedText: { copiedText(presentation) },
                onRetry: onRetry
            )
            // The bar keeps its place while text arrives, so nothing moves
            // when the answer is complete.
            .opacity(isStreaming ? 0 : 1)
            .disabled(isStreaming)
            .accessibilityHidden(isStreaming)
            // Under an earlier answer the bar is usually hidden, so it sits
            // in the space between the messages instead of adding to it.
            .padding(.bottom, isLatest ? 0 : -ChatLayout.messageSpacing)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("MacBrain’s answer")
    }

    private func copiedText(_ presentation: AnswerPresentation) -> String {
        AnswerPlainText.text(of: presentation, names: support.names, includesCollapsedRecords: showsRecords)
    }

    /// A source number shows its source; any other link opens as usual.
    private func open(_ url: URL, in presentation: AnswerPresentation) -> OpenURLAction.Result {
        guard let number = AnswerSourceReference.number(in: url) else { return .systemAction }
        guard let source = presentation.sources.first(where: { $0.id == number }) else { return .discarded }
        if let destination = source.url { return .systemAction(destination) }
        previewedSource = number
        return .handled
    }
}
