import XCTest
@testable import NotchBrain

final class MainWorkspaceSectionTests: XCTestCase {
    func testPrimarySidebarItemsExcludeBottomPinnedPreferences() {
        XCTAssertEqual(MainWorkspaceSection.primarySidebarItems, [.chats, .sources])
    }

    func testSettingsUsesSettingsLabel() {
        XCTAssertEqual(MainWorkspaceSection.preferences.title, "Settings")
    }
}
