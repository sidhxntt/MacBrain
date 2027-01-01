import XCTest
@testable import MacBrain

final class AssistantMessageContentTests: XCTestCase {
    /// SwiftUI compares what a pass produced with the last one: a block's
    /// identity is its place, and nothing in it may be generated per pass.
    func testParsingTheSameTextAgainGivesTheSamePresentation() {
        let text = "One [S1].\n\n- a [S1]\n- b [S1]\n\n### Sources\n- [S1] [appleNotes] Plan"
        XCTAssertEqual(AnswerPresentation(text: text), AnswerPresentation(text: text))
    }
}
