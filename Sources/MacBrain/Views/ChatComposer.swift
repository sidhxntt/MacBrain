import SwiftUI

/// The message field: one row that grows with the text.
struct ChatComposer: View {
    private static let controlSize: CGFloat = 28

    @ObservedObject var store: ChatStore
    let safeguards: ContextSafeguards
    let onManageSources: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        AdaptiveGlassContainer {
            HStack(alignment: .bottom, spacing: 4) {
                Button("Add local source", systemImage: "plus", action: onManageSources)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .frame(width: Self.controlSize, height: Self.controlSize)
                    .help("Add or manage local sources")

                Menu("Add live context", systemImage: "paperclip") {
                    Button("Selected text", action: safeguards.captureSelectedText)
                    Button("Clipboard", action: safeguards.captureClipboard)
                    Button("Active app", action: safeguards.captureActiveApplication)
                    Button("Git repository", action: safeguards.captureRepository)
                }
                .labelStyle(.iconOnly)
                .menuStyle(.button)
                .buttonStyle(.borderless)
                // Keeps the menu's arrow beside the paperclip.
                .fixedSize()
                .frame(height: Self.controlSize)
                .help("Choose local context to include in the next request")

                TextField(
                    "",
                    text: $store.draft,
                    prompt: Text("Ask MacBrain…").foregroundStyle(.tertiary),
                    axis: .vertical
                )
                .textFieldStyle(.plain)
                .focused($isFocused)
                .lineLimit(1...5)
                .padding(.horizontal, 4)
                .padding(.vertical, 6)
                .accessibilityLabel("Message")
                .onSubmit(sendMessage)

                Image(systemName: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(width: 20, height: Self.controlSize)
                    .contentShape(Rectangle())
                    .help("MacBrain stays local to your Mac")
                    .accessibilityLabel("MacBrain stays local to your Mac")

                if store.isSending {
                    Button("Stop generating", systemImage: "stop.fill", action: store.cancelSending)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .frame(width: Self.controlSize, height: Self.controlSize)
                        .adaptiveGlass(role: .assistantMessage, in: RoundedRectangle(cornerRadius: 8))
                        .keyboardShortcut(".", modifiers: .command)
                        .help("Stop local generation (⌘.)")
                } else {
                    Button("Send message", systemImage: "arrow.up", action: sendMessage)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .font(.body.bold())
                        .foregroundStyle(isSendDisabled ? .white.opacity(0.58) : .white)
                        .frame(width: Self.controlSize, height: Self.controlSize)
                        .adaptiveGlass(role: .prominentAction, in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(RoundedRectangle(cornerRadius: 8))
                        .disabled(isSendDisabled)
                        .help("Send message")
                }
            }
            .padding(4)
            .adaptiveGlass(role: .composer, in: RoundedRectangle(cornerRadius: 12))
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 12)
        .onAppear { isFocused = true }
    }

    private var isSendDisabled: Bool {
        store.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.isSending
    }

    private func sendMessage() {
        store.startSendingDraft()
    }
}
