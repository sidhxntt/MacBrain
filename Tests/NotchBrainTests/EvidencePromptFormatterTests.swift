import XCTest
@testable import NotchBrain

final class EvidencePromptFormatterTests: XCTestCase {
    private let formatter = EvidencePromptFormatter(timeZone: TimeZone(identifier: "Asia/Kolkata")!)

    func testHeaderPutsTitleSourceTypeAndDatesNextToTheCitationID() {
        let evidence = Self.evidence(
            title: "Kitchen quote",
            sourceType: SourceConnectorKind.appleMail.rawValue,
            metadata: ["sentDate": "2026-12-18T03:44:00Z", "sender": "Dana Park", "recipients": "me@example.com"]
        )

        XCTAssertEqual(
            formatter.header(for: evidence),
            "BEGIN SOURCE [S1] | Title: Kitchen quote | Source type: appleMail | Sent: 2026-12-18 (Friday) 09:14 | From: Dana Park | To: me@example.com"
        )
    }

    func testBlockKeepsTheExcerptWholeBetweenItsLabels() {
        let evidence = Self.evidence(title: "Plan", excerpt: "Line one.\nLine two.", path: "/tmp/plan.md")

        XCTAssertEqual(
            formatter.block(for: evidence),
            """
            BEGIN SOURCE [S1] | Title: Plan | Source type: folder
            Reference (locates the record; not an answer): /tmp/plan.md
            CONTENT (the facts you must answer from)
            Line one.
            Line two.
            END SOURCE [S1]
            """
        )
    }

    func testEventDatesAreShownInLocalTimeWithTheirWeekday() {
        // 20:00 UTC on Sunday is 01:30 on Monday in Kolkata.
        let evidence = Self.evidence(
            title: "Design review",
            sourceType: SourceConnectorKind.calendar.rawValue,
            sourceDate: Date(timeIntervalSince1970: 0),
            metadata: [
                "start": "2026-12-20T20:00:00Z",
                "end": "2026-12-20T21:00:00.000Z",
                "location": "Room 4",
                "attendees": "Riya, Dev",
                "calendar": "Work",
                "url": "https://example.com/meet",
            ]
        )

        let details = formatter.details(for: evidence)

        XCTAssertEqual(details.map(\.label), ["Starts", "Ends", "Attendees", "Location", "Calendar"])
        XCTAssertEqual(details[0].value, "2026-12-21 (Monday) 01:30")
        XCTAssertEqual(details[1].value, "2026-12-21 (Monday) 02:30")
        XCTAssertFalse(
            details.contains { $0.label == "Item date" },
            "An event's own dates replace the date its record was last changed."
        )
    }

    func testTimestampWithAnOffsetIsReadAsTheSameMoment() {
        let evidence = Self.evidence(title: "Mail", metadata: ["sentDate": "2026-12-18T09:14:00+05:30"])

        XCTAssertEqual(formatter.details(for: evidence).first?.value, "2026-12-18 (Friday) 09:14")
    }

    func testDateInAnotherFormIsShownAsStored() {
        let evidence = Self.evidence(
            title: "Note",
            metadata: ["modified": "Friday, 18 December 2026 at 9:14:05 AM", "due": ""]
        )

        XCTAssertEqual(
            formatter.details(for: evidence),
            [.init(label: "Modified", value: "Friday, 18 December 2026 at 9:14:05 AM")]
        )
    }

    func testRecordWithoutDateMetadataShowsItsDocumentDate() {
        let evidence = Self.evidence(
            title: "Budget.xlsx",
            sourceDate: Date(timeIntervalSince1970: 1_797_800_000),
            metadata: ["path": "/tmp/Budget.xlsx", "author": "Nila"]
        )

        XCTAssertEqual(
            formatter.details(for: evidence),
            [
                .init(label: "Item date", value: "2026-12-21 (Monday) 02:23"),
                .init(label: "Author", value: "Nila"),
            ]
        )
        XCTAssertTrue(formatter.details(for: Self.evidence(title: "Bare")).isEmpty)
    }

    func testEverythingAroundTheExcerptIsBoundedAndStaysOnItsLine() {
        let excerpt = String(repeating: "e", count: 1_200)
        let evidence = Self.evidence(
            title: "Line one\nLine two " + String(repeating: "t", count: 500),
            sourceType: String(repeating: "k", count: 200),
            excerpt: excerpt,
            path: "/Users/someone/" + String(repeating: "d", count: 500) + "/final report.pdf",
            sourceDate: .now,
            metadata: [
                "start": "2026-12-20T20:00:00Z", "end": "2026-12-20T21:00:00Z",
                "due": "2026-12-20T21:00:00Z", "completedAt": "2026-12-20T21:00:00Z",
                "sentDate": String(repeating: "s", count: 500),
                "sender": "A\nB " + String(repeating: "f", count: 500),
                "recipients": String(repeating: "r", count: 500),
                "attendees": String(repeating: "a", count: 500),
                "location": String(repeating: "l", count: 500),
            ]
        )

        let block = formatter.block(for: evidence)
        let lines = block.components(separatedBy: "\n")

        XCTAssertEqual(lines.count, 5)
        XCTAssertLessThanOrEqual(lines[0].count, EvidencePromptFormatter.maximumHeaderCharacters)
        XCTAssertTrue(lines[0].hasPrefix("BEGIN SOURCE [S1] | Title: Line one Line two t"))
        XCTAssertTrue(lines[0].contains(" | Starts: 2026-12-21 (Monday) 01:30 | Ends: "))
        XCTAssertTrue(lines[1].hasSuffix("d/final report.pdf"), "A long reference keeps its end.")
        XCTAssertEqual(lines[3], excerpt)
        // Two more characters join one block to the next.
        XCTAssertLessThanOrEqual(
            block.count - excerpt.count + 2,
            PromptBudgetPolicy.standard.maximumEvidenceBlockOverheadCharacters
        )
    }

    func testBlocksAreSeparatedByABlankLine() {
        let first = Self.evidence(title: "One")
        let second = Self.evidence(citationID: "S2", title: "Two")

        XCTAssertEqual(
            formatter.blocks(for: [first, second]),
            formatter.block(for: first) + "\n\n" + formatter.block(for: second)
        )
        XCTAssertEqual(formatter.blocks(for: []), "")
    }

    private static func evidence(
        citationID: String = "S1",
        title: String,
        sourceType: String = SourceConnectorKind.folder.rawValue,
        excerpt: String = "Body.",
        path: String = "/tmp/record",
        sourceDate: Date? = nil,
        metadata: [String: String] = [:]
    ) -> RetrievalEvidence {
        RetrievalEvidence(
            citationID: citationID,
            chunkID: UUID(),
            sourceTitle: title,
            sourceType: sourceType,
            sourcePath: path,
            sourceDate: sourceDate,
            excerpt: excerpt,
            startOffset: 0,
            endOffset: excerpt.utf16.count,
            pageNumber: nil,
            score: 1,
            metadata: metadata
        )
    }
}
