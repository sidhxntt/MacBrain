import CryptoKit
import Foundation

/// Splits a document into retrieval chunks along its own structure: Markdown
/// headings and top-level code blocks first, then blank-line paragraphs, then
/// sentences or lines. A chunk never exceeds `maximumUTF16Length`. Neighbouring
/// chunks overlap only when one paragraph had to be split.
///
/// Messages day transcripts are the one exception (`Layout.messageWindows`):
/// they are cut into windows of a few consecutive messages, so one message is
/// not drowned out by the rest of its day in a vector or a keyword score.
struct DocumentChunker: Sendable {
    /// Identifies the boundary rules. Bump it whenever unchanged text could be
    /// split differently: documents stored with another version are re-chunked
    /// inside their source's next verified commit.
    static let version = 2

    /// Identifies the message-window rules. Bump it whenever a Messages
    /// transcript could be windowed differently; only Messages documents are
    /// then re-chunked (and their changed chunks re-embedded).
    static let messageWindowRevision = 1

    /// The version Messages documents are stored with. It moves with
    /// `version` too, because an oversized message, and a Messages document
    /// that is not a transcript, are split by the general rules.
    static var messagesVersion: Int { version * 100 + messageWindowRevision }

    /// The version a document of a source of `sourceKind` (`sources.kind`) is
    /// split by. A stored document with any other value is outdated.
    static func version(forSourceKind sourceKind: String) -> Int {
        sourceKind == SourceConnectorKind.messages.rawValue ? messagesVersion : version
    }

    /// The chunker for documents of a source of `sourceKind`.
    static func forSource(kind sourceKind: String) -> DocumentChunker {
        sourceKind == SourceConnectorKind.messages.rawValue
            ? DocumentChunker(layout: .messageWindows(maximumUTF16Length: messageWindowUTF16Length))
            : DocumentChunker()
    }

    /// About how much of a conversation one Messages chunk holds, not counting
    /// the transcript's header lines, which stay with its first window.
    static let messageWindowUTF16Length = 400

    enum Layout: Equatable, Sendable {
        /// Headings, code blocks, paragraphs, sentences.
        case structural
        /// Consecutive whole messages of a Messages transcript, up to
        /// `maximumUTF16Length` per window, each window repeating the last
        /// message of the one before it.
        case messageWindows(maximumUTF16Length: Int)
    }

    let maximumUTF16Length: Int
    let overlapUTF16Length: Int
    let layout: Layout

    init(maximumUTF16Length: Int = 1_200, overlapUTF16Length: Int = 160, layout: Layout = .structural) {
        self.maximumUTF16Length = max(1, maximumUTF16Length)
        self.overlapUTF16Length = min(max(0, overlapUTF16Length), max(0, maximumUTF16Length - 1))
        if case .messageWindows(let window) = layout {
            self.layout = .messageWindows(maximumUTF16Length: max(1, window))
        } else {
            self.layout = layout
        }
    }

    /// The version this chunker's output is stored with.
    var version: Int {
        layout == .structural ? Self.version : Self.messagesVersion
    }

    func chunks(for document: StoredDocument) -> [StoredChunk] {
        let utf16 = Array(document.text.utf16)
        let length = utf16.count
        // Whitespace alone holds nothing to retrieve, whatever its length.
        guard utf16.contains(where: { !Self.isWhitespace($0) }) else { return [] }

        // One prefix table lets every chunk resolve its line numbers in
        // constant time, so large files stay linear during connector indexing.
        var newlinePrefixCounts = [Int](repeating: 0, count: length + 1)
        for index in utf16.indices {
            newlinePrefixCounts[index + 1] = newlinePrefixCounts[index]
                + (utf16[index] == Unit.lineFeed ? 1 : 0)
        }

        // A document that fits is kept whole and untrimmed, which also keeps
        // the chunk ID it had under the fixed-window chunker.
        let ranges: [Range<Int>]
        if case .messageWindows(let window) = layout,
           let windows = messageWindowRanges(in: utf16, window: window) {
            ranges = windows
        } else {
            ranges = length <= maximumUTF16Length
                ? [0..<length]
                : splitRanges(in: utf16, isStructuredText: Self.isStructuredText(document))
        }

        let pageNumber = document.metadata["pageNumber"].flatMap(Int.init)
        return ranges.map { range in
            let text = String(decoding: utf16[range], as: UTF16.self)
            let lines = lineRange(
                in: utf16,
                newlinePrefixCounts: newlinePrefixCounts,
                start: range.lowerBound,
                end: range.upperBound
            )
            return StoredChunk(
                id: stableIdentifier(
                    sourceID: document.sourceID,
                    externalID: document.externalID,
                    start: range.lowerBound,
                    end: range.upperBound,
                    text: text
                ),
                documentID: document.id,
                sourceID: document.sourceID,
                text: text,
                startOffset: range.lowerBound,
                endOffset: range.upperBound,
                pageNumber: pageNumber,
                lineStart: lines.start,
                lineEnd: lines.end
            )
        }
    }

    // MARK: - Message windows

    /// Windows over a Messages transcript: its header lines (`Conversation:`,
    /// `Participants:`, `Date:`), then one `[hh:mm] Sender: text` line per
    /// message, where a message may run on over further lines. `nil` when the
    /// text holds no message line, so it is split by the general rules.
    ///
    /// - A transcript whose messages fit one window is kept whole and
    ///   untrimmed, so it keeps the chunk (and vector) it already had.
    /// - Otherwise each window takes as many whole messages as fit in
    ///   `window` units; the header goes with the first window.
    /// - The next window starts with the last message of the one before, so
    ///   an answer and what it answers stay together, unless that message and
    ///   the next one do not fit together.
    /// - A message longer than a window on its own is split by the general
    ///   rules into window-sized pieces.
    private func messageWindowRanges(in utf16: [UInt16], window: Int) -> [Range<Int>]? {
        let length = utf16.count
        var starts: [Int] = []
        var lineStart = 0
        while lineStart < length {
            if Self.isMessageLineStart(utf16, at: lineStart) { starts.append(lineStart) }
            var next = lineStart
            while next < length, utf16[next] != Unit.lineFeed { next += 1 }
            lineStart = next + 1
        }
        guard let firstStart = starts.first else { return nil }
        if length - firstStart <= window, length <= maximumUTF16Length {
            return [0..<length]
        }

        // Each message without the whitespace that ends it.
        let messages: [Range<Int>] = starts.indices.map { index in
            let start = starts[index]
            var end = index + 1 < starts.count ? starts[index + 1] : length
            while end > start, Self.isWhitespace(utf16[end - 1]) { end -= 1 }
            return start..<end
        }
        func span(_ first: Int, _ last: Int) -> Int { messages[last].upperBound - messages[first].lowerBound }

        let splitter = DocumentChunker(
            maximumUTF16Length: window,
            overlapUTF16Length: max(1, window / 8)
        )
        var ranges: [Range<Int>] = []
        var first = 0
        while first < messages.count {
            // The header has no window of its own.
            let lower = first == 0 ? 0 : messages[first].lowerBound
            if messages[first].count > window {
                let message = messages[first]
                var pieces = splitter.splitRanges(
                    in: Array(utf16[message]),
                    isStructuredText: false
                ).map { ($0.lowerBound + message.lowerBound)..<($0.upperBound + message.lowerBound) }
                if !pieces.isEmpty { pieces[0] = lower..<pieces[0].upperBound }
                ranges.append(contentsOf: pieces)
                first += 1
                continue
            }
            var last = first
            while last + 1 < messages.count, span(first, last + 1) <= window { last += 1 }
            ranges.append(lower..<messages[last].upperBound)
            guard last + 1 < messages.count else { break }
            // Repeat the last message when it and the next fit together;
            // otherwise the repeat would be a window holding nothing new.
            first = last > first && span(last, last + 1) <= window ? last : last + 1
        }
        return ranges
    }

    /// `[` one or two digits `:` two digits `]` and a space, at a line start:
    /// the clock time `MessagesConnector` writes before every message.
    private static func isMessageLineStart(_ utf16: [UInt16], at start: Int) -> Bool {
        let length = utf16.count
        guard start < length, utf16[start] == Unit.openBracket else { return false }
        var index = start + 1
        var hourDigits = 0
        while index < length, hourDigits < 2, isDigit(utf16[index]) { index += 1; hourDigits += 1 }
        guard hourDigits > 0, index < length, utf16[index] == Unit.colon else { return false }
        index += 1
        var minuteDigits = 0
        while index < length, minuteDigits < 2, isDigit(utf16[index]) { index += 1; minuteDigits += 1 }
        return minuteDigits == 2
            && index + 1 < length
            && utf16[index] == Unit.closeBracket
            && utf16[index + 1] == Unit.space
    }

    // MARK: - Splitting

    /// How strongly the text separates at a position. A cut always prefers the
    /// strongest boundary available in its window.
    private enum Strength {
        /// A wrapped line that probably continues a sentence.
        static let line: UInt8 = 1
        /// A sentence start, or a line that starts a new thought.
        static let sentence: UInt8 = 2
        /// The first line after a blank line.
        static let paragraph: UInt8 = 3
        /// A function or type declared inside another type.
        static let member: UInt8 = 4
        /// A Markdown heading, or a top-level block in code.
        static let section: UInt8 = 5
    }

    private struct Boundaries {
        var positions: [Int] = []
        var strengths: [UInt8] = []

        mutating func append(_ position: Int, _ strength: UInt8) {
            positions.append(position)
            strengths.append(strength)
        }

        /// Index of the first boundary at or after `offset`.
        func firstIndex(from offset: Int) -> Int {
            var low = 0
            var high = positions.count
            while low < high {
                let middle = (low + high) / 2
                if positions[middle] < offset { low = middle + 1 } else { high = middle }
            }
            return low
        }
    }

    private func splitRanges(in utf16: [UInt16], isStructuredText: Bool) -> [Range<Int>] {
        let length = utf16.count
        let boundaries = Self.boundaries(in: utf16, isStructuredText: isStructuredText)
        // A cut is only taken once a chunk is reasonably full, so a strong
        // boundary early in the window cannot produce a sliver.
        let minimumFill = max(1, maximumUTF16Length * 2 / 5)
        let minimumTail = maximumUTF16Length / 6
        // Keeping the overlap below the minimum fill guarantees every chunk
        // adds text the previous one did not have.
        let overlap = min(overlapUTF16Length, minimumFill - 1)
        // Indentation shorter than the minimum fill can never crowd the text
        // it belongs to out of its own chunk.
        let maximumIndentation = min(64, minimumFill - 1)

        var ranges: [Range<Int>] = []
        // Where the next chunk may begin: the previous cut, or earlier when the
        // previous chunk's tail is repeated.
        var earliestStart = 0
        while true {
            var start = earliestStart
            while start < length, Self.isWhitespace(utf16[start]) { start += 1 }
            // Nothing but whitespace is left; it is never a chunk of its own.
            guard start < length else { break }
            start = Self.indentationStart(in: utf16, before: start, notBefore: earliestStart, limit: maximumIndentation)

            let remaining = length - start
            if remaining <= maximumUTF16Length {
                appendTrimmingEnd(start..<length, in: utf16, to: &ranges)
                break
            }

            let lower = start + minimumFill
            let upper = start + maximumUTF16Length
            var structuralCut: (position: Int, strength: UInt8)?
            if remaining < maximumUTF16Length + minimumTail {
                // Stop early enough that the final chunk is not a few stray
                // characters.
                structuralCut = Self.strongestBoundary(
                    in: boundaries,
                    from: lower,
                    through: max(lower, length - minimumTail)
                )
            }
            if structuralCut == nil {
                structuralCut = Self.strongestBoundary(in: boundaries, from: lower, through: upper)
            }
            let cut = structuralCut
                ?? Self.wordBoundary(in: utf16, from: lower, through: upper).map { ($0, UInt8(0)) }
                ?? (Self.hardBoundary(in: utf16, at: upper, after: start), UInt8(0))

            appendTrimmingEnd(start..<cut.position, in: utf16, to: &ranges)

            if cut.strength >= Strength.paragraph {
                earliestStart = cut.position
            } else {
                // The cut fell inside a paragraph: repeat its tail so a
                // statement spanning the cut stays readable in one chunk.
                earliestStart = Self.overlapStart(
                    in: utf16,
                    boundaries: boundaries,
                    earliest: cut.position - overlap,
                    chunkStart: start,
                    cut: cut.position,
                    cutIsStructural: structuralCut != nil
                )
            }
        }
        return ranges
    }

    /// Where the chunk after a mid-paragraph cut begins. The repeated tail is
    /// made of whole units of the kind the cut was made at: sentences or lines
    /// after a sentence or line cut, words after a cut inside a sentence.
    private static func overlapStart(
        in utf16: [UInt16],
        boundaries: Boundaries,
        earliest: Int,
        chunkStart: Int,
        cut: Int,
        cutIsStructural: Bool
    ) -> Int {
        guard earliest < cut, earliest > chunkStart else { return cut }

        var firstLine: Int?
        var index = boundaries.firstIndex(from: earliest)
        while index < boundaries.positions.count, boundaries.positions[index] < cut {
            if boundaries.strengths[index] >= Strength.sentence { return boundaries.positions[index] }
            if firstLine == nil { firstLine = boundaries.positions[index] }
            index += 1
        }
        if let firstLine { return firstLine }
        // No whole sentence or line fits in the overlap, and none straddles
        // the cut, so the next chunk starts cleanly.
        if cutIsStructural { return cut }

        var offset = earliest
        while offset < cut - 1 {
            if isWhitespace(utf16[offset]), !isWhitespace(utf16[offset + 1]) {
                return offset + 1
            }
            offset += 1
        }
        // Whole words were kept, so no word straddles the cut. Only a cut
        // through an unbroken run of characters needs a raw overlap.
        if isWhitespace(utf16[cut - 1]) { return cut }
        return UTF16.isTrailSurrogate(utf16[earliest]) ? earliest + 1 : earliest
    }

    /// The start of the line holding `content` when only a short run of
    /// spaces and tabs separates the two: indentation, which carries meaning
    /// in code and is kept. Anything else is padding, and the chunk starts at
    /// its text. The scan is bounded so a huge run of spaces costs nothing.
    private static func indentationStart(
        in utf16: [UInt16],
        before content: Int,
        notBefore earliestStart: Int,
        limit: Int
    ) -> Int {
        var start = content
        while start > earliestStart, content - start < limit,
              utf16[start - 1] == Unit.space || utf16[start - 1] == Unit.tab {
            start -= 1
        }
        let isLineStart = start == 0 || utf16[start - 1] == Unit.lineFeed
        return isLineStart ? start : content
    }

    private func appendTrimmingEnd(_ range: Range<Int>, in utf16: [UInt16], to ranges: inout [Range<Int>]) {
        var upper = range.upperBound
        while upper > range.lowerBound, Self.isWhitespace(utf16[upper - 1]) { upper -= 1 }
        guard range.lowerBound < upper else { return }
        ranges.append(range.lowerBound..<upper)
    }

    private static func strongestBoundary(
        in boundaries: Boundaries,
        from lower: Int,
        through upper: Int
    ) -> (position: Int, strength: UInt8)? {
        var best: (position: Int, strength: UInt8)?
        var index = boundaries.firstIndex(from: lower)
        while index < boundaries.positions.count, boundaries.positions[index] <= upper {
            // Among equally strong boundaries the last one fills the chunk most.
            if boundaries.strengths[index] >= (best?.strength ?? 0) {
                best = (boundaries.positions[index], boundaries.strengths[index])
            }
            index += 1
        }
        return best
    }

    private static func wordBoundary(in utf16: [UInt16], from lower: Int, through upper: Int) -> Int? {
        var offset = min(upper, utf16.count - 1)
        while offset >= lower, offset > 0 {
            if !isWhitespace(utf16[offset]), isWhitespace(utf16[offset - 1]) { return offset }
            offset -= 1
        }
        return nil
    }

    private static func hardBoundary(in utf16: [UInt16], at offset: Int, after start: Int) -> Int {
        let clamped = min(offset, utf16.count - 1)
        return UTF16.isTrailSurrogate(utf16[clamped]) && clamped - 1 > start ? clamped - 1 : clamped
    }

    // MARK: - Boundary detection

    private static func boundaries(in utf16: [UInt16], isStructuredText: Bool) -> Boundaries {
        var boundaries = Boundaries()
        let length = utf16.count
        var lineStart = 0
        var followsBlankLine = false
        var previousLineWasHeading = false
        var previousLineEndsThought = true
        // Index of the boundary that opens the comment or attribute lines
        // sitting directly above the current line, so a declaration takes its
        // documentation with it.
        var leadingCommentBoundary: Int?

        while lineStart < length {
            var lineEnd = lineStart
            while lineEnd < length, utf16[lineEnd] != Unit.lineFeed { lineEnd += 1 }
            defer { lineStart = lineEnd + 1 }

            var first = lineStart
            while first < lineEnd, isWhitespace(utf16[first]) { first += 1 }
            guard first < lineEnd else {
                followsBlankLine = true
                leadingCommentBoundary = nil
                continue
            }
            var last = lineEnd - 1
            while last > first, isWhitespace(utf16[last]) { last -= 1 }
            let line = utf16[first...last]
            let isIndented = first > lineStart

            if isStructuredText {
                var strength = Strength.line
                if followsBlankLine {
                    strength = isIndented || isBlockContinuation(line) ? Strength.paragraph : Strength.section
                }
                let isComment = isCommentOrAttribute(line)
                let declares = isDeclaration(line, includingValues: !isIndented)
                if declares {
                    let declared = isIndented ? Strength.member : Strength.section
                    if let leadingCommentBoundary {
                        boundaries.strengths[leadingCommentBoundary] = max(
                            boundaries.strengths[leadingCommentBoundary],
                            declared
                        )
                    } else {
                        strength = max(strength, declared)
                    }
                    leadingCommentBoundary = nil
                } else if !isComment {
                    leadingCommentBoundary = nil
                }
                boundaries.append(lineStart, strength)
                if isComment, !declares, leadingCommentBoundary == nil {
                    leadingCommentBoundary = boundaries.positions.count - 1
                }
            } else {
                let isHeading = isMarkdownHeading(line)
                // A heading keeps the paragraph it introduces, so the line
                // after one is never offered as a cut.
                if !previousLineWasHeading {
                    let startsThought = previousLineEndsThought || isListItem(line)
                    boundaries.append(
                        lineStart,
                        isHeading ? Strength.section
                            : followsBlankLine ? Strength.paragraph
                            : startsThought ? Strength.sentence
                            : Strength.line
                    )
                }
                if !isHeading {
                    appendSentenceStarts(in: utf16, from: first, to: lineEnd, into: &boundaries)
                }
                // A short line, or one that closes with punctuation, is a
                // complete thought; a long unpunctuated line is a soft wrap.
                previousLineEndsThought = isSentenceTerminator(utf16[last])
                    || utf16[last] == Unit.colon
                    || utf16[last] == Unit.semicolon
                    || last - first < 60
                previousLineWasHeading = isHeading
            }
            followsBlankLine = false
        }
        return boundaries
    }

    private static func appendSentenceStarts(
        in utf16: [UInt16],
        from start: Int,
        to end: Int,
        into boundaries: inout Boundaries
    ) {
        var index = start
        while index < end {
            let unit = utf16[index]
            if unit == 0x3002 || unit == 0xFF01 || unit == 0xFF1F {
                // CJK sentence punctuation is not followed by a space.
                if index + 1 < end, !isWhitespace(utf16[index + 1]) {
                    boundaries.append(index + 1, Strength.sentence)
                }
            } else if isSentenceTerminator(unit) {
                // A period after a number ("3. Setup", "v2. ") usually numbers
                // an item rather than ending a sentence.
                let numbersAnItem = unit == Unit.period && index > start && isDigit(utf16[index - 1])
                var next = index + 1
                while next < end, isClosingPunctuation(utf16[next]) { next += 1 }
                var afterSpace = next
                while afterSpace < end, isWhitespace(utf16[afterSpace]) { afterSpace += 1 }
                // "e.g. the" continues a sentence; a lowercase letter after
                // the period is not treated as a new one.
                if !numbersAnItem, afterSpace > next, afterSpace < end, !isLowercaseASCII(utf16[afterSpace]) {
                    boundaries.append(afterSpace, Strength.sentence)
                    index = afterSpace - 1
                }
            }
            index += 1
        }
    }

    private static func isMarkdownHeading(_ line: ArraySlice<UInt16>) -> Bool {
        var hashes = 0
        for unit in line {
            if unit == Unit.hash {
                hashes += 1
                if hashes > 6 { return false }
            } else {
                return hashes > 0 && (unit == Unit.space || unit == Unit.tab)
            }
        }
        return false
    }

    private static func isListItem(_ line: ArraySlice<UInt16>) -> Bool {
        guard let first = line.first, line.count > 1 else { return false }
        let second = line[line.startIndex + 1]
        if first == Unit.hyphen || first == Unit.asterisk || first == Unit.plus || first == 0x2022 {
            return second == Unit.space || second == Unit.tab
        }
        guard isDigit(first) else { return false }
        var index = line.startIndex
        while index < line.endIndex, isDigit(line[index]) { index += 1 }
        return index < line.endIndex && (line[index] == Unit.period || line[index] == Unit.closeParenthesis)
    }

    /// A line that closes or continues the block above it, so it never starts
    /// a new top-level block even at column zero.
    private static func isBlockContinuation(_ line: ArraySlice<UInt16>) -> Bool {
        guard let first = line.first else { return false }
        if first == Unit.closeBrace || first == Unit.closeParenthesis || first == Unit.closeBracket {
            return true
        }
        guard let word = leadingWord(of: line) else { return false }
        return continuationKeywords.contains(word)
    }

    private static func isCommentOrAttribute(_ line: ArraySlice<UInt16>) -> Bool {
        guard let first = line.first else { return false }
        if first == Unit.at || first == Unit.asterisk { return true }
        guard line.count > 1 else { return first == Unit.hash }
        let second = line[line.startIndex + 1]
        // `# note` and `#[derive]` belong to what follows; `#endif` and
        // `#include` do not.
        if first == Unit.hash { return !isIdentifierUnit(second) }
        return (first == Unit.slash && (second == Unit.slash || second == Unit.asterisk))
            || (first == Unit.hyphen && second == Unit.hyphen)
    }

    /// Recognises a declaration by its keyword, after any modifiers and
    /// attributes. This is a line check, not a parser: it only decides where a
    /// file may be cut.
    /// `includingValues` also accepts `let`, `var`, `const` and `type`, which
    /// declare something at the top level but are ordinary statements inside
    /// a function body.
    private static func isDeclaration(_ line: ArraySlice<UInt16>, includingValues: Bool) -> Bool {
        var index = line.startIndex
        for _ in 0..<6 {
            while index < line.endIndex, isWhitespace(line[index]) { index += 1 }
            guard index < line.endIndex else { return false }
            if line[index] == Unit.at {
                // Skip an attribute such as `@MainActor` or `@objc(name)`.
                while index < line.endIndex, !isWhitespace(line[index]) { index += 1 }
                continue
            }
            guard let word = leadingWord(of: line[index...]) else { return false }
            index += word.utf16.count
            let isFollowedBySpace = index < line.endIndex && isWhitespace(line[index])
            if declarationKeywords.contains(word) || (includingValues && valueKeywords.contains(word)) {
                return isFollowedBySpace
            }
            if word == "init" || word == "deinit" {
                // Swift initialisers have no introducing keyword of their own.
                return index < line.endIndex
                    && (line[index] == Unit.openParenthesis || line[index] == Unit.question || isFollowedBySpace)
            }
            guard declarationModifiers.contains(word) else { return false }
            // Skip a parenthesised argument such as `pub(crate)`.
            if index < line.endIndex, line[index] == Unit.openParenthesis {
                while index < line.endIndex, line[index] != Unit.closeParenthesis { index += 1 }
                if index < line.endIndex { index += 1 }
            } else if !isFollowedBySpace {
                return false
            }
        }
        return false
    }

    /// The identifier a line starts with, or `nil` when it starts with
    /// anything else or with a word too long to be a keyword.
    private static func leadingWord(of line: ArraySlice<UInt16>) -> String? {
        var end = line.startIndex
        while end < line.endIndex, end - line.startIndex < 16, isIdentifierUnit(line[end]) { end += 1 }
        guard end > line.startIndex else { return nil }
        if end < line.endIndex, isIdentifierUnit(line[end]) { return nil }
        return String(decoding: line[line.startIndex..<end], as: UTF16.self)
    }

    private static func isStructuredText(_ document: StoredDocument) -> Bool {
        let fileName = (document.metadata["relativePath"] ?? document.metadata["path"])
            .map { URL(fileURLWithPath: $0).lastPathComponent.lowercased() }
        if let fileName, structuredFileNames.contains(fileName) { return true }
        let format = document.metadata["format"].flatMap { $0.isEmpty ? nil : $0 }
            ?? fileName.map { URL(fileURLWithPath: $0).pathExtension }
        guard let format, !format.isEmpty else { return false }
        return structuredFormats.contains(format.lowercased())
    }

    /// Formats where `#` is not a heading and lines, not sentences, are the
    /// unit of meaning: source code, markup and configuration.
    private static let structuredFormats: Set<String> = [
        "swift", "m", "mm", "h", "hh", "hpp", "c", "cc", "cpp", "cxx", "cs", "java", "kt", "kts",
        "scala", "go", "rs", "py", "pyi", "rb", "php", "js", "jsx", "mjs", "cjs", "ts", "tsx",
        "vue", "svelte", "sh", "bash", "zsh", "fish", "pl", "pm", "lua", "r", "dart", "sql",
        "gradle", "groovy", "ex", "exs", "erl", "hs", "ml", "clj", "zig", "nim", "jl", "tf",
        "proto", "graphql", "css", "scss", "less", "html", "htm", "xml", "plist", "json",
        "jsonl", "yaml", "yml", "toml", "ini", "cfg", "conf", "env", "mk", "cmake", "dockerfile",
        "csv", "tsv", "log",
    ]

    /// Build files that carry no extension.
    private static let structuredFileNames: Set<String> = [
        "makefile", "dockerfile", "gemfile", "rakefile", "podfile", "fastfile", "brewfile",
        "justfile", "procfile",
    ]

    private static let declarationKeywords: Set<String> = [
        "func", "function", "def", "fn", "fun", "sub", "class", "struct", "enum", "protocol",
        "extension", "actor", "interface", "trait", "impl", "typealias", "namespace",
        "module", "mod", "object", "record", "macro",
    ]

    private static let valueKeywords: Set<String> = ["const", "let", "var", "type"]

    private static let declarationModifiers: Set<String> = [
        "public", "private", "internal", "fileprivate", "open", "final", "static", "export",
        "default", "async", "abstract", "pub", "unsafe", "override", "sealed", "data", "indirect",
        "nonisolated", "extern", "inline", "virtual", "declare", "protected", "partial",
        "mutating", "convenience", "required",
    ]

    private static let continuationKeywords: Set<String> = [
        "else", "elif", "elsif", "except", "catch", "finally", "end", "fi", "done", "esac",
        "then", "rescue", "ensure",
    ]

    private enum Unit {
        static let tab: UInt16 = 9
        static let lineFeed: UInt16 = 10
        static let space: UInt16 = 32
        static let hash: UInt16 = 35
        static let openParenthesis: UInt16 = 40
        static let closeParenthesis: UInt16 = 41
        static let asterisk: UInt16 = 42
        static let plus: UInt16 = 43
        static let hyphen: UInt16 = 45
        static let period: UInt16 = 46
        static let slash: UInt16 = 47
        static let colon: UInt16 = 58
        static let semicolon: UInt16 = 59
        static let question: UInt16 = 63
        static let at: UInt16 = 64
        static let openBracket: UInt16 = 91
        static let closeBracket: UInt16 = 93
        static let closeBrace: UInt16 = 125
    }

    private static func isWhitespace(_ unit: UInt16) -> Bool {
        (unit >= 9 && unit <= 13) || unit == 32 || unit == 0xA0 || unit == 0x2028 || unit == 0x2029
            || unit == 0x3000
    }

    private static func isSentenceTerminator(_ unit: UInt16) -> Bool {
        unit == 46 || unit == 33 || unit == 63
    }

    private static func isClosingPunctuation(_ unit: UInt16) -> Bool {
        unit == 34 || unit == 39 || unit == 41 || unit == 93 || unit == 0x201D || unit == 0x2019
    }

    private static func isLowercaseASCII(_ unit: UInt16) -> Bool { unit >= 97 && unit <= 122 }

    private static func isDigit(_ unit: UInt16) -> Bool { unit >= 48 && unit <= 57 }

    private static func isIdentifierUnit(_ unit: UInt16) -> Bool {
        (unit >= 97 && unit <= 122) || (unit >= 65 && unit <= 90) || unit == 95
    }

    // MARK: - Identity and location

    private func lineRange(
        in utf16: [UInt16],
        newlinePrefixCounts: [Int],
        start: Int,
        end: Int
    ) -> (start: Int, end: Int) {
        let lower = min(max(0, start), utf16.count)
        var upper = min(max(lower, end - 1), max(0, utf16.count - 1))
        while upper > lower && (utf16[upper] == 10 || utf16[upper] == 13) {
            upper -= 1
        }
        let lineStart = 1 + newlinePrefixCounts[lower]
        let lineEnd = 1 + newlinePrefixCounts[upper + 1]
        return (lineStart, lineEnd)
    }

    private func stableIdentifier(
        sourceID: UUID,
        externalID: String,
        start: Int,
        end: Int,
        text: String
    ) -> UUID {
        let input = "\(sourceID.uuidString)|\(externalID)|\(start)|\(end)|\(text)"
        let bytes = Array(SHA256.hash(data: Data(input.utf8)))
        let uuidBytes = bytes.prefix(16)
        let value = uuidBytes.map { String(format: "%02x", $0) }.joined()
        let formatted = "\(value.prefix(8))-\(value.dropFirst(8).prefix(4))-\(value.dropFirst(12).prefix(4))-\(value.dropFirst(16).prefix(4))-\(value.dropFirst(20).prefix(12))"
        return UUID(uuidString: formatted) ?? UUID()
    }
}
