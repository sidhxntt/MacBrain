import Combine

@MainActor
final class MainWorkspaceStore: ObservableObject {
    @Published var selection: MainWorkspaceSection = .chats
    @Published private(set) var isNavigationSidebarVisible = false

    func toggleNavigationSidebar() {
        isNavigationSidebarVisible.toggle()
    }

    func setNavigationSidebarVisible(_ isVisible: Bool) {
        isNavigationSidebarVisible = isVisible
    }

}
