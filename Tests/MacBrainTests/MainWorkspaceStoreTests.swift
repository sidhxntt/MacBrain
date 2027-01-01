import XCTest
@testable import MacBrain

@MainActor
final class MainWorkspaceStoreTests: XCTestCase {
    func testStartsOnChats() {
        XCTAssertEqual(MainWorkspaceStore().selection, .chats)
    }

    func testNavigationSidebarStartsHiddenAndCanToggle() {
        let store = MainWorkspaceStore()

        XCTAssertFalse(store.isNavigationSidebarVisible)

        store.toggleNavigationSidebar()

        XCTAssertTrue(store.isNavigationSidebarVisible)
    }

    func testNavigationSidebarCanFollowNativeSplitViewVisibility() {
        let store = MainWorkspaceStore()

        store.setNavigationSidebarVisible(true)

        XCTAssertTrue(store.isNavigationSidebarVisible)
    }

}
