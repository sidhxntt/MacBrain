import XCTest
@testable import NotchBrain

final class DocumentChunkerTests: XCTestCase {
    func testSplitsUnpunctuatedTextAtWordBoundariesWithStableIDs() {
        let sourceID = UUID()
        let document = StoredDocument(
            sourceID: sourceID,
            externalID: "work/brief.md",
            title: "Brief",
            text: "one two three four five six seven eight nine ten",
            sourceLabel: "Work"
        )

        let first = DocumentChunker(maximumUTF16Length: 18, overlapUTF16Length: 4).chunks(for: document)
        let second = DocumentChunker(maximumUTF16Length: 18, overlapUTF16Length: 4).chunks(for: document)

        XCTAssertGreaterThan(first.count, 1)
        XCTAssertEqual(first.map(\.id), second.map(\.id))
        XCTAssertTrue(first.allSatisfy { $0.text.utf16.count <= 18 })
        // No word is cut in half, and none is lost.
        let words = document.text.split(separator: " ").map(String.init)
        let chunkedWords = first.flatMap { $0.text.split(separator: " ").map(String.init) }
        XCTAssertTrue(chunkedWords.allSatisfy(words.contains))
        XCTAssertEqual(Set(chunkedWords), Set(words))
    }

    func testShortDocumentIsOneChunkCoveringTheWholeText() {
        let document = makeDocument(text: "  A short note.\n\nWith two paragraphs.\n")

        let chunks = DocumentChunker().chunks(for: document)

        XCTAssertEqual(chunks.map(\.text), [document.text])
        XCTAssertEqual(chunks.first?.startOffset, 0)
        XCTAssertEqual(chunks.first?.endOffset, document.text.utf16.count)
    }

    func testSplitsMarkdownAtHeadingsAndKeepsEachHeadingWithItsText() {
        let launch = paragraph("Launch planning stays on schedule", sentences: 6)
        let risks = paragraph("The vendor contract is still unsigned", sentences: 6)
        let budget = paragraph("Finance approved the revised budget", sentences: 6)
        let document = makeDocument(
            text: "# Launch\n\n\(launch)\n\n## Risks\n\n\(risks)\n\n## Budget\n\n\(budget)\n",
            format: "md"
        )

        let chunks = DocumentChunker(maximumUTF16Length: 400, overlapUTF16Length: 60).chunks(for: document)

        XCTAssertEqual(chunks.count, 3)
        XCTAssertTrue(chunks[0].text.hasPrefix("# Launch\n\n\(launch.prefix(20))"))
        XCTAssertTrue(chunks[1].text.hasPrefix("## Risks\n\n\(risks.prefix(20))"))
        XCTAssertTrue(chunks[2].text.hasPrefix("## Budget\n\n\(budget.prefix(20))"))
        XCTAssertTrue(chunks.allSatisfy { $0.text.utf16.count <= 400 })
        // Whole sections were kept, so nothing is repeated between chunks.
        for (previous, next) in zip(chunks, chunks.dropFirst()) {
            XCTAssertLessThanOrEqual(previous.endOffset, next.startOffset)
        }
    }

    func testPrefersParagraphBreaksOverSentenceBreaks() {
        let first = paragraph("The first paragraph talks about indexing", sentences: 5)
        let second = paragraph("The second paragraph talks about ranking", sentences: 5)
        let document = makeDocument(text: "\(first)\n\n\(second)")

        let chunks = DocumentChunker(maximumUTF16Length: 300, overlapUTF16Length: 40).chunks(for: document)

        XCTAssertEqual(chunks.map(\.text), [first, second])
    }

    func testSplitsAnOversizedParagraphAtSentencesWithOverlap() {
        let sentences = (1...30).map { "Sentence number \($0) describes one more detail of the plan." }
        let document = makeDocument(text: sentences.joined(separator: " "))

        let chunks = DocumentChunker(maximumUTF16Length: 400, overlapUTF16Length: 80).chunks(for: document)

        XCTAssertGreaterThan(chunks.count, 3)
        XCTAssertTrue(chunks.allSatisfy { $0.text.utf16.count <= 400 })
        XCTAssertTrue(chunks.allSatisfy { $0.text.hasPrefix("Sentence number") && $0.text.hasSuffix("plan.") })
        for (previous, next) in zip(chunks, chunks.dropFirst()) {
            // The paragraph had to be split, so each chunk repeats the end of
            // the one before it.
            XCTAssertLessThan(next.startOffset, previous.endOffset)
            XCTAssertGreaterThan(next.endOffset, previous.endOffset)
        }
        XCTAssertEqual(chunks.first?.startOffset, 0)
        XCTAssertEqual(chunks.last?.endOffset, document.text.utf16.count)
    }

    func testSplitsCodeAtTopLevelDeclarationsAndKeepsDocumentationAttached() {
        let functions = (1...6).map { index in
            """
            /// Computes value \(index) for the report.
            func compute\(index)(_ input: Int) -> Int {
                let doubled = input * 2

                let shifted = doubled + \(index)
                return shifted * shifted
            }
            """
        }
        let document = makeDocument(
            text: "import Foundation\n\n" + functions.joined(separator: "\n"),
            format: "swift"
        )

        let chunks = DocumentChunker(maximumUTF16Length: 420, overlapUTF16Length: 60).chunks(for: document)

        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertTrue(chunks.allSatisfy { $0.text.utf16.count <= 420 })
        for chunk in chunks.dropFirst() {
            // A chunk starts with a declaration's documentation, never in the
            // middle of a function body.
            XCTAssertTrue(chunk.text.hasPrefix("/// Computes value"), chunk.text)
            XCTAssertTrue(chunk.text.hasSuffix("}"), chunk.text)
        }
        for (previous, next) in zip(chunks, chunks.dropFirst()) {
            XCTAssertLessThanOrEqual(previous.endOffset, next.startOffset)
        }
    }

    func testPrefersMethodBoundariesOverBlankLinesInsideBodies() {
        let methods = (1...8).map { index in
            """
                /// Loads record \(index) from the store.
                func load\(index)() throws -> Record {
                    let key = makeKey(\(index))

                    let record = try store.read(key)

                    return record
                }
            """
        }
        let document = makeDocument(
            text: "final class Loader {\n    private let store: Store\n\n"
                + methods.joined(separator: "\n\n") + "\n}\n",
            format: "swift"
        )

        let chunks = DocumentChunker(maximumUTF16Length: 520, overlapUTF16Length: 60).chunks(for: document)

        XCTAssertGreaterThan(chunks.count, 2)
        for chunk in chunks.dropFirst() {
            // Blank lines inside the bodies were available as cuts; the
            // declaration and its documentation were preferred.
            XCTAssertTrue(chunk.text.hasPrefix("    /// Loads record"), chunk.text)
        }
    }

    func testListNumbersAreNotSentenceEnds() {
        let items = (1...12).map { "\($0). Item \($0) explains one step of the rollout in enough words to fill a line" }
        let document = makeDocument(text: items.joined(separator: "\n"))

        let chunks = DocumentChunker(maximumUTF16Length: 303, overlapUTF16Length: 40).chunks(for: document)

        XCTAssertGreaterThan(chunks.count, 2)
        XCTAssertTrue(chunks.allSatisfy { $0.text.first?.isNumber == true && $0.text.hasSuffix("fill a line") })
    }

    func testHashLinesAreHeadingsInProseButNotInCode() {
        let block = (1...12).map { "value_\($0) = compute(\($0))" }.joined(separator: "\n")
        let text = "# configuration\n\(block)\n# second half\n\(block)\n"
        let chunker = DocumentChunker(maximumUTF16Length: 400, overlapUTF16Length: 0)

        let prose = chunker.chunks(for: makeDocument(text: text))
        let code = chunker.chunks(for: makeDocument(text: text, format: "py"))

        // As Markdown the second `#` line opens a section; as Python it is a
        // comment, so the file is filled to the last line that fits.
        XCTAssertEqual(prose.count, 2)
        XCTAssertEqual(prose.last?.text.hasPrefix("# second half"), true)
        XCTAssertEqual(code.count, 2)
        XCTAssertEqual(code.last?.text.hasPrefix("value_"), true)
    }

    func testCutsUnbrokenTextWithoutSplittingCharacters() {
        let document = makeDocument(text: String(repeating: "😀", count: 400))

        let chunks = DocumentChunker(maximumUTF16Length: 101, overlapUTF16Length: 10).chunks(for: document)

        XCTAssertGreaterThan(chunks.count, 7)
        XCTAssertTrue(chunks.allSatisfy { $0.text.utf16.count <= 101 })
        XCTAssertTrue(chunks.allSatisfy { chunk in chunk.text.allSatisfy { $0 == "😀" } })
        XCTAssertEqual(chunks.last?.endOffset, document.text.utf16.count)
    }

    func testTracksMarkdownLineRangeAndNearestHeading() {
        let document = StoredDocument(
            sourceID: UUID(),
            externalID: "work/brief.md",
            title: "Brief",
            text: "# Launch\nAlpha beta\n## Risks\nGamma delta\n",
            sourceLabel: "Work",
            metadata: ["format": "md"]
        )

        let chunks = DocumentChunker(maximumUTF16Length: 16, overlapUTF16Length: 0).chunks(for: document)

        XCTAssertEqual(chunks.first?.lineStart, 1)
        XCTAssertEqual(chunks.first?.lineEnd, 2)
        XCTAssertEqual(chunks.last?.lineStart, 4)
        XCTAssertEqual(chunks.last?.lineEnd, 4)
    }

    func testCarriesPDFPageNumberToEveryChunk() {
        let document = StoredDocument(
            sourceID: UUID(),
            externalID: "work/report.pdf#page-7",
            title: "Report · page 7",
            text: "This page contains enough content to split into multiple citation chunks.",
            sourceLabel: "Work",
            metadata: ["format": "pdf", "pageNumber": "7"]
        )

        let chunks = DocumentChunker(maximumUTF16Length: 20, overlapUTF16Length: 4).chunks(for: document)

        XCTAssertTrue(chunks.allSatisfy { $0.pageNumber == 7 })
    }

    func testLargeDocumentChunkingRemainsLinear() {
        let lineCount = 25_000
        let text = Array(repeating: "Connector evidence stays local.\n", count: lineCount)
            .joined()
        let document = StoredDocument(
            sourceID: UUID(),
            externalID: "work/large.log",
            title: "Large log",
            text: text,
            sourceLabel: "Work"
        )
        let clock = ContinuousClock()
        let startedAt = clock.now

        let chunks = DocumentChunker().chunks(for: document)

        let elapsed = startedAt.duration(to: clock.now)
        XCTAssertGreaterThan(chunks.count, 500)
        XCTAssertEqual(chunks.last?.lineEnd, lineCount)
        XCTAssertLessThan(elapsed, .seconds(2))
    }

    func testLongRunOfSpacesIsSkippedInLinearTime() {
        for padding in [" ", "\t", " \t"] {
            let document = makeDocument(
                text: "header" + String(repeating: padding, count: 1_000_000 / padding.count) + "footer",
                format: padding == " " ? nil : "swift"
            )
            let clock = ContinuousClock()
            let startedAt = clock.now

            let chunks = DocumentChunker().chunks(for: document)

            XCTAssertEqual(chunks.map(\.text), ["header", "footer"])
            XCTAssertLessThan(startedAt.duration(to: clock.now), .seconds(2))
        }
    }

    func testIndentationIsKeptOnlyWhenItStartsALine() {
        let filler = (1...8).map { "value\($0) = compute(\($0))" }.joined(separator: "\n")
        let document = makeDocument(
            text: "\(filler)\n\n    func indented() {\n        run()\n    }\n\(filler)\n",
            format: "swift"
        )

        let chunks = DocumentChunker(maximumUTF16Length: 300, overlapUTF16Length: 0).chunks(for: document)

        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks.last?.text.hasPrefix("    func indented() {"), true)
    }

    func testWhitespaceOnlyDocumentsHaveNoChunks() {
        for length in [0, 1, 40, 1_200, 1_201, 5_000] {
            let text = String(repeating: " \n\t", count: length).prefix(length)
            XCTAssertTrue(DocumentChunker().chunks(for: makeDocument(text: String(text))).isEmpty, "\(length)")
        }
    }

    func testEveryChunkIsBoundedAndNoTextIsLost() {
        var generator = SeededGenerator(state: 0x5EED)
        let fragments = [
            "word", "Sentence one. ", "A question? ", "e.g. this ", "3. item ", "\n", "\n\n", "\n\n\n",
            "# Heading\n", "## Sub heading\n", "    indented line\n", "func run() {\n", "}\n", "/// doc\n",
            "- bullet\n", "😀", "long_unbroken_identifier_without_spaces", " ", "\t", "café ", "。", "\r\n",
        ]
        for round in 0..<300 {
            let text = (0..<Int.random(in: 1...160, using: &generator))
                .map { _ in fragments.randomElement(using: &generator) ?? "" }
                .joined()
            let maximum = Int.random(in: 8...240, using: &generator)
            let overlap = Int.random(in: 0...60, using: &generator)
            let document = makeDocument(text: text, format: round.isMultiple(of: 2) ? "swift" : nil)

            let chunks = DocumentChunker(maximumUTF16Length: maximum, overlapUTF16Length: overlap)
                .chunks(for: document)

            let utf16 = Array(text.utf16)
            var covered = [Bool](repeating: false, count: utf16.count)
            var previousStart = -1
            var previousEnd = 0
            for chunk in chunks {
                XCTAssertLessThan(chunk.startOffset, chunk.endOffset, "round \(round)")
                XCTAssertLessThanOrEqual(chunk.endOffset - chunk.startOffset, maximum, "round \(round)")
                XCTAssertGreaterThan(chunk.startOffset, previousStart, "round \(round)")
                XCTAssertGreaterThanOrEqual(chunk.endOffset, previousEnd, "round \(round)")
                XCTAssertEqual(
                    chunk.text,
                    String(decoding: utf16[chunk.startOffset..<chunk.endOffset], as: UTF16.self),
                    "round \(round)"
                )
                XCTAssertFalse(chunk.text.unicodeScalars.contains("\u{FFFD}"), "round \(round)")
                for index in chunk.startOffset..<chunk.endOffset { covered[index] = true }
                previousStart = chunk.startOffset
                previousEnd = chunk.endOffset
            }
            let lost = utf16.indices.filter { index in
                !covered[index] && !(Unicode.Scalar(utf16[index])?.properties.isWhitespace ?? false)
            }
            XCTAssertTrue(lost.isEmpty, "round \(round) lost \(lost.count) characters")
        }
    }

    private func makeDocument(text: String, format: String? = nil) -> StoredDocument {
        StoredDocument(
            sourceID: UUID(),
            externalID: "work/document",
            title: "Document",
            text: text,
            sourceLabel: "Work",
            metadata: format.map { ["format": $0] } ?? [:]
        )
    }

    private func paragraph(_ opening: String, sentences: Int) -> String {
        (1...sentences).map { "\(opening), part \($0)." }.joined(separator: " ")
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state
    }
}
