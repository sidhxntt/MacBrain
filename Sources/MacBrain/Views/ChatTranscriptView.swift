import SwiftUI

struct ChatTranscriptView: View {
    private static let end = "transcript-end"
    /// How far below the visible part its end may be and still be followed.
    private static let followDistance: CGFloat = 160

    @ObservedObject var store: ChatStore
    let viewportHeight: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Where the end of the conversation is, from the top of the visible part.
    @State private var endPosition: CGFloat = 0

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                ChatTranscriptColumn(store: store, endID: Self.end, minimumHeight: viewportHeight) {
                    endPosition = $0
                }
            }
            .scrollIndicators(.automatic)
            .modifier(OpensAtEnd { proxy.scrollTo(Self.end, anchor: .bottom) })
            // Another chat is another transcript, opened at its own end.
            .id(store.activeSessionID)
            .onChange(of: store.messages.last?.id) { showLatest(with: proxy) }
            .onChange(of: store.messages.last?.text) {
                // Follow a growing answer until its question reaches the
                // top; leave the reader alone once they scrolled away.
                guard store.isSending, endPosition <= viewportHeight + Self.followDistance else { return }
                scrollToLatestQuestion(with: proxy)
            }
        }
    }

    /// A new question is brought into view with its pending answer; an
    /// answer from its beginning, so a long one is read from the top.
    private func showLatest(with proxy: ScrollViewProxy) {
        guard let last = store.messages.last else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
            if last.role == .user {
                proxy.scrollTo(Self.end, anchor: .bottom)
            } else {
                scrollToLatestQuestion(with: proxy)
            }
        }
    }

    private func scrollToLatestQuestion(with proxy: ScrollViewProxy) {
        guard let question = store.messages.last(where: { $0.role == .user }) else { return }
        proxy.scrollTo(question.id, anchor: .top)
    }
}

/// Opens a scroll view at its end.
private struct OpensAtEnd: ViewModifier {
    let scrollToEnd: () -> Void

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.defaultScrollAnchor(.bottom, for: .initialOffset)
        } else {
            content.task {
                // Once the messages have been laid out.
                await Task.yield()
                scrollToEnd()
            }
        }
    }
}
