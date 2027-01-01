import Foundation

/// Finds private key material in text: a whole key block, one whose end or
/// beginning was cut off, and the lines from the middle of one, which is all
/// that a chunk of a long key holds. One pass over the text, whatever it
/// holds: no pattern here can backtrack over a long run.
enum PrivateKeyMasker {
    static func redact(_ text: String) -> String {
        let units = Array(text.utf16)
        guard units.count >= 16 else { return text }
        let ranges = keyRanges(in: units)
        guard !ranges.isEmpty else { return text }
        var result = [UInt16]()
        result.reserveCapacity(units.count)
        var position = 0
        for range in ranges {
            result += units[position..<range.lowerBound]
            result += Array(SecretRedactor.mask.utf16)
            position = range.upperBound
        }
        result += units[position...]
        return String(decoding: result, as: UTF16.self)
    }

    /// The longest block a header is matched with its footer over.
    private static let maximumBlockLength = 20_000
    /// Characters of a full line of encoded key: 64 in PEM and PGP, 70 in
    /// OpenSSH, 76 in MIME.
    private static let lineLengths = 60...80
    /// An encoded run this long without a break is a key (or a file) written
    /// on one line, never something to read.
    private static let unbrokenLength = 256
    /// Shorter runs are ordinary words unless something else marks them.
    private static let minimumPieceLength = 16

    /// A run of base64 characters.
    private struct Piece {
        var range: Range<Int>
        /// Only whitespace, quoting or an escaped newline separates it from
        /// the piece before it.
        var continues: Bool
        /// That separation holds a line break.
        var startsLine: Bool
    }

    /// `-----BEGIN …-----` or `-----END …-----`.
    struct Marker {
        let range: Range<Int>
        let isBegin: Bool
        let isPrivate: Bool
    }

    private static func keyRanges(in units: [UInt16]) -> [Range<Int>] {
        var scanner = MarkerScanner(units)
        let markers = scanner.markers()
        let pieces = pieces(in: units, markers: markers)
        var ranges = [Range<Int>]()
        var covered = 0
        func add(_ range: Range<Int>) {
            let range = max(range.lowerBound, covered)..<range.upperBound
            guard !range.isEmpty else { return }
            ranges.append(range)
            covered = range.upperBound
        }

        var next = 0
        for (index, marker) in markers.enumerated() {
            // Lines between the last marker and this one that nothing else
            // explains: the middle of a key.
            let previous = index > 0 ? markers[index - 1] : nil
            let end = pieces[next...].firstIndex { $0.range.lowerBound >= marker.range.lowerBound } ?? pieces.count
            defer { next = end }
            let between = pieces[next..<end]
            if marker.isPrivate, !marker.isBegin {
                if let previous, previous.isPrivate, previous.isBegin,
                   marker.range.upperBound - previous.range.lowerBound <= maximumBlockLength {
                    add(previous.range.lowerBound..<marker.range.upperBound)
                } else if let start = tailStart(of: between, before: marker, in: units) {
                    add(start..<marker.range.upperBound)
                }
                continue
            }
            if let previous, previous.isBegin {
                if previous.isPrivate { addCutKey(after: previous, between, before: marker.range.lowerBound) }
                continue // The body of a public block.
            }
            if marker.isBegin { looseRanges(in: between, units: units).forEach(add) }
        }
        let rest = pieces[next...]
        if let last = markers.last, last.isBegin {
            if last.isPrivate { addCutKey(after: last, rest, before: units.count) }
        } else {
            looseRanges(in: rest, units: units).forEach(add)
        }
        return ranges

        /// A key whose end was cut off. A header merely quoted in prose has
        /// no key after it and stays.
        func addCutKey(after header: Marker, _ body: ArraySlice<Piece>, before limit: Int) {
            let start = skippingHeaderFields(in: units[header.range.upperBound..<limit])
            var end: Int?
            for piece in body where piece.range.lowerBound >= start {
                let isFirst = end == nil
                let follows = isFirst
                    ? isBreak(units[start..<piece.range.lowerBound])
                    : piece.continues
                guard follows, piece.range.count >= minimumPieceLength else { break }
                end = piece.range.upperBound
            }
            if let end { add(header.range.lowerBound..<end) }
        }
    }

    /// Where the key that ends at `footer` begins, when its header was cut
    /// off: its short last line, if any, and every long run before it.
    private static func tailStart(of pieces: ArraySlice<Piece>, before footer: Marker, in units: [UInt16]) -> Int? {
        guard var index = pieces.indices.last,
              isBreak(units[pieces[index].range.upperBound..<footer.range.lowerBound]) else { return nil }
        if pieces[index].range.count < minimumPieceLength {
            // "…and ends with -----END": a word, not a key's last line.
            let hasLineBefore = index > pieces.startIndex && pieces[index].continues
                && pieces[index - 1].range.count >= minimumPieceLength
            guard hasLineBefore || units[pieces[index].range.upperBound - 1] == equalsSign else { return nil }
            guard hasLineBefore else { return pieces[index].range.lowerBound }
            index -= 1
        }
        while index > pieces.startIndex, pieces[index].continues, pieces[index - 1].range.count >= minimumPieceLength {
            index -= 1
        }
        return pieces[index].range.lowerBound
    }

    /// Key lines with neither a header nor a footer: two or more full lines
    /// of one length, with the cut line before and the short one after; one
    /// full line between two such parts; or one very long run.
    private static func looseRanges(in pieces: ArraySlice<Piece>, units: [UInt16]) -> [Range<Int>] {
        var ranges = [Range<Int>]()
        var index = pieces.startIndex
        while index < pieces.endIndex {
            let first = index
            if pieces[first].range.count >= unbrokenLength, isMixed(units[pieces[first].range]),
               !isDataURL(before: pieces[first].range.lowerBound, in: units) {
                ranges.append(pieces[first].range)
                index += 1
                continue
            }
            guard lineLengths.contains(pieces[first].range.count) else { index += 1; continue }
            var last = first
            while last + 1 < pieces.endIndex, pieces[last + 1].startsLine,
                  pieces[last + 1].range.count == pieces[first].range.count { last += 1 }
            index = last + 1
            guard (first...last).allSatisfy({ isMixed(units[pieces[$0].range]) }) else { continue }
            var lower = pieces[first].range.lowerBound
            var upper = pieces[last].range.upperBound
            if first > pieces.startIndex, pieces[first].startsLine,
               (minimumPieceLength..<pieces[first].range.count).contains(pieces[first - 1].range.count) {
                lower = pieces[first - 1].range.lowerBound
            }
            let hasCutLineBefore = lower < pieces[first].range.lowerBound
            if index < pieces.endIndex, pieces[index].startsLine, pieces[index].range.count < pieces[first].range.count,
               pieces[index].range.count >= minimumPieceLength || units[pieces[index].range.upperBound - 1] == equalsSign {
                upper = pieces[index].range.upperBound
                index += 1
            }
            guard last > first || (hasCutLineBefore && upper > pieces[last].range.upperBound) else { continue }
            ranges.append(max(lower, ranges.last?.upperBound ?? 0)..<upper)
        }
        return ranges
    }

    // MARK: - Reading

    /// Finds the markers by hand, in one forward pass: five dashes, `BEGIN`
    /// or `END`, one to six words of capitals and digits with one space
    /// between them, five dashes. What was read as words holds no dash, so a
    /// marker that breaks off is not read again from inside. `reads` counts
    /// the steps, so a test can hold the scan to that without a clock.
    struct MarkerScanner {
        private(set) var reads = 0
        private let units: [UInt16]

        init(_ units: [UInt16]) {
            self.units = units
        }

        mutating func markers() -> [Marker] {
            var markers = [Marker]()
            var index = 0
            while index < units.count {
                // The label follows the last five dashes of a longer run.
                let labelStart = endOfDashes(from: index, atMost: .max)
                guard labelStart - index >= Self.dashCount else {
                    index = labelStart + 1
                    continue
                }
                index = labelStart
                let beginEnd = end(of: Self.begin, at: labelStart)
                guard let wordsStart = beginEnd ?? end(of: Self.end, at: labelStart) else { continue }
                let wordsEnd = endOfWords(from: wordsStart)
                index = wordsEnd
                guard wordsEnd > wordsStart else { continue }
                let markerEnd = endOfDashes(from: wordsEnd, atMost: Self.dashCount)
                guard markerEnd - wordsEnd == Self.dashCount else { continue }
                index = markerEnd
                markers.append(Marker(
                    range: (labelStart - Self.dashCount)..<markerEnd,
                    isBegin: beginEnd != nil,
                    isPrivate: String(decoding: units[wordsStart..<wordsEnd], as: UTF16.self).contains("PRIVATE KEY")
                ))
            }
            return markers
        }

        private mutating func read(_ index: Int) -> UInt16? {
            guard index < units.count else { return nil }
            reads += 1
            return units[index]
        }

        private mutating func endOfDashes(from start: Int, atMost limit: Int) -> Int {
            var index = start
            while index - start < limit, read(index) == hyphen { index += 1 }
            return index
        }

        private mutating func end(of label: [UInt16], at start: Int) -> Int? {
            for (offset, unit) in label.enumerated() where read(start + offset) != unit { return nil }
            return start + label.count
        }

        /// Where up to six words end, with the one space that may follow the
        /// last; `start` when there is none.
        private mutating func endOfWords(from start: Int) -> Int {
            var index = start
            for _ in 0..<Self.maximumWords {
                let wordStart = index
                while let unit = read(index), (65...90).contains(unit) || (48...57).contains(unit) { index += 1 }
                guard index > wordStart, read(index) == space else { return index }
                index += 1
            }
            return index
        }

        private static let dashCount = 5
        private static let maximumWords = 6
        private static let begin = Array("BEGIN ".utf16)
        private static let end = Array("END ".utf16)
    }

    private static func pieces(in units: [UInt16], markers: [Marker]) -> [Piece] {
        var pieces = [Piece]()
        var markers = markers[...]
        var index = 0
        var continues = false
        var startsLine = true
        while index < units.count {
            if let marker = markers.first, index >= marker.range.lowerBound {
                index = max(index, marker.range.upperBound)
                markers.removeFirst()
                (continues, startsLine) = (false, true)
            } else if isEscapedLineBreak(at: index, in: units[...]) {
                startsLine = true
                index += 2
            } else if isBase64(units[index]) {
                let start = index
                while index < units.count, isBase64(units[index]) { index += 1 }
                pieces.append(Piece(range: start..<index, continues: continues, startsLine: continues && startsLine))
                (continues, startsLine) = (true, false)
            } else {
                if units[index] == lineFeed || units[index] == carriageReturn { startsLine = true }
                if !isSeparator(units[index]) { continues = false }
                index += 1
            }
        }
        return pieces
    }

    /// The end of the `Name: value` lines (`Proc-Type: 4,ENCRYPTED`,
    /// `Version: …`) that may stand between a header and its key.
    private static func skippingHeaderFields(in units: ArraySlice<UInt16>) -> Int {
        var position = units.startIndex
        while true {
            var index = position
            while index < units.endIndex, isSeparator(units[index]) {
                index += isEscapedLineBreak(at: index, in: units) ? 2 : 1
            }
            let nameStart = index
            while index < units.endIndex, isLetter(units[index]) || units[index] == hyphen { index += 1 }
            guard index > nameStart, index < units.endIndex, units[index] == colon else { return position }
            while index < units.endIndex, units[index] != lineFeed, !isEscapedLineBreak(at: index, in: units) { index += 1 }
            position = index
        }
    }

    /// Capitals, small letters and digits in no order, as in 64 characters
    /// of encoded key: not a checksum, a file path or a long word. In random
    /// text about 6 in 10 neighbours are of different kinds; in a path of
    /// capitalised names, fewer than 2.
    private static func isMixed(_ units: ArraySlice<UInt16>) -> Bool {
        var seen = Set<Int>()
        var changes = 0
        var previous: Int?
        for unit in units {
            let kind: Int? = switch unit {
            case 65...90: 0
            case 97...122: 1
            case 48...57: 2
            default: nil
            }
            if let kind { seen.insert(kind) }
            if let kind, let previous, kind != previous { changes += 1 }
            previous = kind
        }
        return seen.count == 3 && Double(changes) >= 0.35 * Double(units.count)
    }

    /// `data:image/png;base64,` stands before `position`.
    private static func isDataURL(before position: Int, in units: [UInt16]) -> Bool {
        String(decoding: units[max(0, position - 7)..<position], as: UTF16.self).lowercased() == "base64,"
    }

    private static let lineFeed: UInt16 = 10, carriageReturn: UInt16 = 13, backslash: UInt16 = 92, hyphen: UInt16 = 45
    private static let space: UInt16 = 32
    private static let colon: UInt16 = 58, equalsSign: UInt16 = 61, letterN: UInt16 = 110, letterR: UInt16 = 114

    private static func isLetter(_ unit: UInt16) -> Bool {
        (65...90).contains(unit) || (97...122).contains(unit)
    }

    private static func isBase64(_ unit: UInt16) -> Bool {
        isLetter(unit) || (47...57).contains(unit) || unit == 43 || unit == equalsSign
    }

    /// A line break written as `\n`, in JSON or an environment file.
    private static func isEscapedLineBreak(at index: Int, in units: ArraySlice<UInt16>) -> Bool {
        units[index] == backslash && index + 1 < units.endIndex
            && (units[index + 1] == letterN || units[index + 1] == letterR)
    }

    /// Whether nothing but line breaks, spaces and quoting is in `gap`.
    private static func isBreak(_ gap: ArraySlice<UInt16>) -> Bool {
        var index = gap.startIndex
        while index < gap.endIndex {
            guard isSeparator(gap[index]) else { return false }
            index += isEscapedLineBreak(at: index, in: gap) ? 2 : 1
        }
        return true
    }

    /// What may stand between two lines of one key: whitespace, `\`, and the
    /// quoting of a mail reply or a string list (`>`, `"`, `'`, `,`).
    private static func isSeparator(_ unit: UInt16) -> Bool {
        switch unit {
        case 9, lineFeed, carriageReturn, 32, 0xA0, backslash, 62, 34, 39, 44: true
        default: false
        }
    }
}
