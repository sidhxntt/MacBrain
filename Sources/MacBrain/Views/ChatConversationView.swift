import SwiftUI

struct ChatConversationView: View {
    @ObservedObject var store: ChatStore
    let questions: [String]
    let onConnectSources: (() -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var size = CGSize.zero

    var body: some View {
        ZStack {
            if store.messages.isEmpty {
                welcome
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.97)))
            } else {
                ChatTranscriptView(store: store, viewportHeight: size.height)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
        .environment(\.isCompactChat, ChatLayout.isCompact(width: size.width))
        .animation(.easeInOut(duration: 0.30), value: store.messages.isEmpty)
    }

    private var welcome: some View {
        MacBrainWelcomeView(
            greeting: store.welcomeGreeting,
            questions: questions,
            onAsk: { question in
                store.draft = question
                store.startSendingDraft()
            },
            onConnectSources: onConnectSources
        )
        .id(store.activeSessionID)
    }

    /// What the pending indicator says while no answer text is shown.
    static func pendingText(for activity: ResponseActivity?) -> String {
        switch activity {
        case .searching: "Searching your sources…"
        case .writing: "Writing the answer locally…"
        case .checking: "Checking the sources…"
        case nil: "Thinking locally…"
        }
    }
}
