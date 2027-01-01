import XCTest
@testable import MacBrain

final class MainWorkspaceSectionTests: XCTestCase {
    func testPrimarySidebarItemsLeaveOutChatsAndBottomPinnedPreferences() {
        XCTAssertEqual(MainWorkspaceSection.primarySidebarItems, [.sources])
    }

    func testSettingsUsesSettingsLabel() {
        XCTAssertEqual(MainWorkspaceSection.preferences.title, "Settings")
    }
}
