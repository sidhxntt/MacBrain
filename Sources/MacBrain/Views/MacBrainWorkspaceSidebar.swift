import SwiftUI

struct MacBrainWorkspaceSidebar: View {
    @Binding var selection: MainWorkspaceSection
    @ObservedObject var chatStore: ChatStore

    var body: some View {
        VStack(spacing: 0) {
            List(selection: $selection) {
                Section {
                    ForEach(MainWorkspaceSection.primarySidebarItems) { section in
                        Label(section.title, systemImage: section.symbolName)
                            .tag(section)
                    }
                }

                Section("Recent chats") {
                    ForEach(chatStore.sidebarSessions) { session in
                        DesktopChatSessionTitle(
                            session: session,
                            chatStore: chatStore,
                            selection: $selection
                        )
                    }
                }

                if !chatStore.archivedSessions.isEmpty {
                    Section("Closed chats") {
                        ForEach(chatStore.archivedSessions) { session in
                            ClosedChatRow(session: session, chatStore: chatStore, selection: $selection)
                        }
                    }
                }
            }
            .listStyle(.sidebar)

            Divider()

            Button {
                selection = .preferences
            } label: {
                Label("Settings", systemImage: "gearshape")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open Settings")
        }
    }
}
