import XCTest
@testable import NotchBrain

final class ChatMarkdownRendererTests: XCTestCase {
    func testRendersMarkdownWithoutSyntaxMarkers() {
        let rendered = ChatMarkdownRenderer.render("**MacBook Pro** with `M5 Pro`")

        XCTAssertEqual(String(rendered.characters), "MacBook Pro with M5 Pro")
    }
}
