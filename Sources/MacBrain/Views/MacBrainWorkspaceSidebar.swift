import SwiftUI

struct MacBrainWorkspaceSidebar: View {
    @Binding var selection: MainWorkspaceSection
    @ObservedObject var chatStore: ChatStore

    var body: some View {
        VStack(spacing: 0) {
            BrandSignature()
                .frame(height: 34)
                .foregroundStyle(Brand.saffron)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

            List(selection: $selection) {
                Section {
                    ForEach(MainWorkspaceSection.primarySidebarItems) { section in
                        Label(section.title, systemImage: section.symbolName)
                            .tag(section)
                    }
                }

                Section {
                    ForEach(chatStore.sidebarSessions) { session in
                        DesktopChatSessionTitle(
                            session: session,
                            chatStore: chatStore,
                            selection: $selection
                        )
                    }
                } header: {
                    BrandLabel(text: "Recent chats")
                }

                if !chatStore.archivedSessions.isEmpty {
                    Section {
                        ForEach(chatStore.archivedSessions) { session in
                            ClosedChatRow(session: session, chatStore: chatStore, selection: $selection)
                        }
                    } header: {
                        BrandLabel(text: "Closed chats")
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)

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
        .background(Brand.black)
    }
}
