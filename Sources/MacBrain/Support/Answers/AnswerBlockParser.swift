import Foundation

/// Splits the Markdown local models write into blocks. It is line based and
/// forgiving: text it does not recognise stays a paragraph.
enum AnswerBlockParser {
    static func blocks(from text: String) -> [AnswerBlock] {
        let blocks = parse(text.components(separatedBy: "\n"))
        // A lone bullet is a sentence, not a list.
        if blocks.count == 1, case .list(let list) = blocks[0],
           list.start == nil, list.items.count == 1, list.items[0].children.isEmpty {
            return [.paragraph(list.items[0].text)]
        }
        return blocks
    }

    private struct ItemLine {
        let indent: Int
        /// The item's number; `nil` for a bullet.
        let number: Int?
        let text: String
    }

    private static func parse(_ lines: [String]) -> [AnswerBlock] {
        var blocks: [AnswerBlock] = []
        var paragraph: [String] = []
        var index = 0

        func flush() {
            guard !paragraph.isEmpty else { return }
            blocks.append(.paragraph(paragraph.joined(separator: "\n")))
            paragraph.removeAll()
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flush()
                index += 1
            } else if let fence = fence(trimmed) {
                flush()
                var code: [String] = []
                index += 1
                while index < lines.count,
                      !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(fence.marker) {
                    code.append(lines[index])
                    index += 1
                }
                index += 1
                blocks.append(.code(language: fence.language, text: code.joined(separator: "\n")))
            } else if let heading = heading(trimmed) {
                flush()
                blocks.append(heading)
                index += 1
            } else if isRule(trimmed) {
                flush()
                blocks.append(.rule)
                index += 1
            } else if isTableStart(lines[...], at: index) {
                flush()
                let header = cells(trimmed)
                var rows: [[String]] = []
                index += 2
                while index < lines.count, lines[index].contains("|") {
                    let row = cells(lines[index])
                    rows.append((0..<header.count).map { $0 < row.count ? row[$0] : "" })
                    index += 1
                }
                blocks.append(.table(AnswerTable(header: header, rows: rows)))
            } else if trimmed.hasPrefix(">") {
                flush()
                var quoted: [String] = []
                while index < lines.count {
                    let next = lines[index].trimmingCharacters(in: .whitespaces)
                    guard next.hasPrefix(">") else { break }
                    quoted.append(next.dropFirst().trimmingCharacters(in: .whitespaces))
                    index += 1
                }
                blocks.append(.quote(quoted.joined(separator: "\n")))
            } else if let first = itemLine(line) {
                flush()
                let end = listEnd(in: lines, from: index, first: first)
                blocks.append(.list(list(from: lines[index..<end], first: first)))
                index = end
            } else {
                paragraph.append(trimmed)
                index += 1
            }
        }
        flush()
        return blocks
    }

    // MARK: Lists

    /// The end of the list starting at `start`: its items, their indented
    /// lines, and blank lines between them. Any other line at the margin
    /// ends it: models put the next group's name there without a blank line.
    private static func listEnd(in lines: [String], from start: Int, first: ItemLine) -> Int {
        var index = start + 1
        while index < lines.count {
            let line = lines[index]
            if let item = itemLine(line) {
                if item.indent <= first.indent, (item.number == nil) != (first.number == nil) { return index }
            } else if line.trimmingCharacters(in: .whitespaces).isEmpty {
                var next = index + 1
                while next < lines.count, lines[next].trimmingCharacters(in: .whitespaces).isEmpty { next += 1 }
                guard next < lines.count else { return index }
                let continues = itemLine(lines[next]).map {
                    $0.indent > first.indent || ($0.number == nil) == (first.number == nil)
                } ?? (indent(of: lines[next]) > first.indent + 1)
                guard continues else { return index }
            } else if indent(of: line) <= first.indent {
                return index
            }
            index += 1
        }
        return index
    }

    private static func list(from lines: ArraySlice<String>, first: ItemLine) -> AnswerList {
        var items: [(text: String, rest: [String])] = []
        for line in lines {
            if let item = itemLine(line), item.indent <= first.indent + 1 {
                items.append((item.text, []))
            } else {
                items[items.count - 1].rest.append(line)
            }
        }
        return AnswerList(start: first.number, items: items.map { text, rest in
            var text = text
            var rest = rest[...]
            // A wrapped line belongs to the item's own text.
            while let next = rest.first, !next.trimmingCharacters(in: .whitespaces).isEmpty,
                  itemLine(next) == nil, !startsBlock(rest, at: rest.startIndex) {
                text += " " + next.trimmingCharacters(in: .whitespaces)
                rest = rest.dropFirst()
            }
            return AnswerList.Item(text: text, children: parse(outdented(Array(rest))))
        })
    }

    private static func outdented(_ lines: [String]) -> [String] {
        let shared = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map(indent(of:)).min() ?? 0
        return lines.map { String($0.dropFirst(min(shared, indent(of: $0)))) }
    }

    private static func indent(of line: String) -> Int {
        line.prefix { $0 == " " || $0 == "\t" }.count
    }

    private static func itemLine(_ line: String) -> ItemLine? {
        let body = line.drop { $0 == " " || $0 == "\t" }
        let indent = line.count - body.count
        if let marker = body.first, "-*+•".contains(marker) {
            let rest = body.dropFirst()
            guard rest.first?.isWhitespace == true else { return nil }
            return ItemLine(indent: indent, number: nil, text: rest.trimmingCharacters(in: .whitespaces))
        }
        let digits = body.prefix { $0.isASCII && $0.isNumber }
        guard (1...3).contains(digits.count), let number = Int(digits) else { return nil }
        let rest = body.dropFirst(digits.count)
        guard let mark = rest.first, ".)".contains(mark), rest.dropFirst().first?.isWhitespace == true else { return nil }
        return ItemLine(indent: indent, number: number, text: rest.dropFirst().trimmingCharacters(in: .whitespaces))
    }

    // MARK: Other blocks

    /// Whether the line at `index` opens a block that is not a paragraph or
    /// a list.
    private static func startsBlock(_ lines: ArraySlice<String>, at index: Int) -> Bool {
        let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
        return heading(trimmed) != nil || fence(trimmed) != nil || isRule(trimmed) || trimmed.hasPrefix(">")
            || isTableStart(lines, at: index)
    }

    private static func isTableStart(_ lines: ArraySlice<String>, at index: Int) -> Bool {
        index + 1 < lines.endIndex && lines[index].contains("|") && isTableSeparator(lines[index + 1])
    }

    private static func fence(_ line: String) -> (marker: String, language: String?)? {
        guard let marker = ["```", "~~~"].first(where: line.hasPrefix) else { return nil }
        let language = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
        guard !language.contains("`") else { return nil }
        return (marker, language.isEmpty ? nil : language)
    }

    private static func heading(_ line: String) -> AnswerBlock? {
        let level = line.prefix { $0 == "#" }.count
        guard (1...6).contains(level), line.dropFirst(level).first == " " else { return nil }
        return .heading(level: level, text: line.dropFirst(level).trimmingCharacters(in: .whitespaces))
    }

    private static func isRule(_ line: String) -> Bool {
        line.range(of: #"^(?:-{3,}|\*{3,}|_{3,})$"#, options: .regularExpression) != nil
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        line.contains("|") && line.range(
            of: #"^\s*\|?\s*:?-+:?\s*(?:\|\s*:?-+:?\s*)*\|?\s*$"#, options: .regularExpression
        ) != nil
    }

    private static func cells(_ line: String) -> [String] {
        var line = line.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("|") { line.removeFirst() }
        if line.hasSuffix("|") { line.removeLast() }
        return line.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }
}
