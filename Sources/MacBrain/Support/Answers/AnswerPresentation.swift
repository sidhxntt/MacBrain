import Foundation

/// An assistant message as it is shown. The stored text keeps its citation
/// markers and Sources section, which validation, history, export and the
/// eval read; this is the one place they are turned into what a person sees.
struct AnswerPresentation: Equatable, Sendable {
    let state: AnswerState
    let blocks: [AnswerBlock]
    /// The sources listed under the answer, each record once. Records shown
    /// as rows are not repeated here.
    let sources: [AnswerSource]

    /// - Parameters:
    ///   - chunkIDs: The index chunks the message recorded, in the order of
    ///     its Sources section.
    ///   - isStreaming: More text may follow, so a half-written marker or
    ///     heading at the end is held back.
    init(text: String, chunkIDs: [UUID] = [], isStreaming: Bool = false) {
        let text = isStreaming ? Self.withoutUnfinishedTail(text) : text
        let cards = ChatCitationCard.parse(from: text)
        var body = Self.prose(of: text, cards: cards)
        state = AnswerState(of: body)
        if state == .relatedSources, !body.hasPrefix(AnswerFallback.relatedSourcesSentence) {
            // An older reply listed raw excerpts here.
            body = AnswerFallback.relatedSourcesSentence
        }

        let segments = Self.segments(of: body, cards: cards)
        var sources = Self.sources(from: cards, chunkIDs: chunkIDs)
        let recordIDs = Set(segments.flatMap(\.recordIDs))
        if !recordIDs.isEmpty {
            let textIDs = segments.reduce(into: Set<String>()) { ids, segment in
                if case .text(let text) = segment { ids.formUnion(CitationValidator.citationIDs(in: text)) }
            }
            sources = sources.filter { source in source.citationIDs.contains { textIDs.contains($0) } }
                .enumerated().map { $1.numbered($0 + 1) }
        }
        self.sources = sources

        var references = AnswerCitationResolver(sources: sources, showsNumbers: sources.count > 1)
        for case .text(let text) in segments { references.scan(text) }
        blocks = segments.flatMap { segment -> [AnswerBlock] in
            switch segment {
            case .text(let text): AnswerBlockParser.blocks(from: references.resolve(text))
            case .code(let text): AnswerBlockParser.blocks(from: text)
            case .records(let list): [.records(list)]
            }
        }
    }

    // MARK: Sections

    /// `text` without any list of its sources (`cards`): the app's own, and
    /// one the model wrote.
    static func prose(of text: String, cards: [ChatCitationCard]) -> String {
        WrittenSourceList(cards: cards).removed(from: withoutRenderedSources(text, hasCards: !cards.isEmpty))
    }

    /// `text` up to its rendered Sources (or Closest matches) section, plus
    /// anything that is not part of the list after it, such as the notice
    /// that a reply timed out.
    private static func withoutRenderedSources(_ text: String, hasCards: Bool) -> String {
        let headings = [ChatCitationCard.sourcesHeading, ChatCitationCard.closestMatchesHeading]
        guard hasCards,
              let heading = headings.compactMap({ text.range(of: $0, options: .backwards) })
                .max(by: { $0.lowerBound < $1.lowerBound })
        else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        let after = text[heading.upperBound...].components(separatedBy: "\n").filter { line in
            !line.hasPrefix("- [") && !["-", "- "].contains(line)
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let body = text[..<heading.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        return after.isEmpty ? body : "\(body)\n\n\(after)"
    }

    private static func withoutUnfinishedTail(_ text: String) -> String {
        var text = text
        if let heading = text.range(of: #"(?:^|\n)#{1,3}[^\n]*$"#, options: .regularExpression) {
            let line = text[heading].trimmingCharacters(in: .whitespacesAndNewlines)
            if [ChatCitationCard.sourcesHeading, ChatCitationCard.closestMatchesHeading].contains(where: { $0.hasPrefix(line) }) {
                text.removeSubrange(heading)
            }
        }
        // A list marker whose text has not arrived.
        text = text.replacingOccurrences(of: #"\n\s*(?:[-*+•]|\d{1,3}[.)]?)\s*$"#, with: "", options: .regularExpression)
        for pattern in [#"\n### (?:Sources|Closest matches)\n(?:-[^\n]*)?$"#, #"\s*\[[A-Za-z]?\d*$"#] {
            if ChatCitationCard.parse(from: text).isEmpty,
               let tail = text.range(of: pattern, options: .regularExpression) {
                text.removeSubrange(tail)
            }
        }
        // A bold run still being written.
        if text.components(separatedBy: "**").count.isMultiple(of: 2),
           let open = text.range(of: "**", options: .backwards) {
            text.removeSubrange(open)
        }
        return text
    }

    // MARK: Sources

    private static func sources(from cards: [ChatCitationCard], chunkIDs: [UUID]) -> [AnswerSource] {
        // The recorded chunks line up with the cards only when none is missing.
        let chunks = chunkIDs.count == cards.count ? chunkIDs.map(Optional.some) : cards.map { _ in nil }
        var order: [String] = []
        var merged: [String: (card: ChatCitationCard, ids: [String], chunks: [UUID])] = [:]
        for (card, chunk) in zip(cards, chunks) {
            let key = card.url?.absoluteString
                ?? "\(card.sourceType)\n\(AnswerRecordTitle.withoutPart(card.title).lowercased())"
            if merged[key] == nil {
                order.append(key)
                merged[key] = (card, [], [])
            }
            merged[key]?.ids.append(card.citationID)
            if let chunk { merged[key]?.chunks.append(chunk) }
        }
        return order.enumerated().compactMap { index, key in
            guard let entry = merged[key] else { return nil }
            var title = AnswerRecordTitle.withoutPart(entry.card.title)
            if entry.ids.count > 1 {
                title = title.replacingOccurrences(of: #"\s*\(page \d+\)$"#, with: "", options: .regularExpression)
            }
            return AnswerSource(
                id: index + 1, title: title, sourceType: entry.card.sourceType, url: entry.card.url,
                citationIDs: entry.ids, chunkIDs: entry.chunks
            )
        }
    }

    // MARK: Record rows

    private enum Segment {
        /// Markers in it are in the plain form, after what they cite.
        case text(String)
        /// A fenced block, where brackets are code and never citations.
        case code(String)
        case records(AnswerRecordList)

        var recordIDs: [String] {
            if case .records(let list) = self { return list.records.map(\.citationID) }
            return []
        }
    }

    /// Cuts `body` where rows of records and code blocks start and end.
    private static func segments(of body: String, cards: [ChatCitationCard]) -> [Segment] {
        let lines = body.components(separatedBy: "\n")
        let cardsByID = Dictionary(cards.map { ($0.citationID, $0) }, uniquingKeysWith: { first, _ in first })
        var segments: [Segment] = []
        var pending: [String] = []
        var index = 0

        func flush() {
            let text = pending.joined(separator: "\n")
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                segments.append(.text(CitationMarkerForms.markersAfterText(
                    CitationMarkerForms.canonical(text, known: Set(cardsByID.keys))
                )))
            }
            pending.removeAll()
        }

        /// The records in the unbroken list starting at `start`, or `nil`
        /// when any of its items is not a record's row.
        func records(from start: Int) -> (rows: [AnswerRecord], end: Int)? {
            var rows: [AnswerRecord] = []
            var end = start
            while end < lines.count, lines[end].hasPrefix("- ") {
                guard let row = AnswerRecordParser.record(in: lines[end], cards: cardsByID) else { return nil }
                rows.append(row)
                end += 1
            }
            return rows.isEmpty ? nil : (rows, end)
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                flush()
                var end = index + 1
                while end < lines.count, !lines[end].trimmingCharacters(in: .whitespaces).hasPrefix("```") { end += 1 }
                segments.append(.code(lines[index..<min(end + 1, lines.count)].joined(separator: "\n")))
                index = end + 1
                continue
            }
            if trimmed.hasPrefix(StructuredAnswerRenderer.disclosureHeading) {
                var next = index + 1
                var caption: String?
                if next < lines.count, !lines[next].hasPrefix("- "), lines[next].hasSuffix(":") {
                    caption = String(lines[next].dropLast())
                    next += 1
                }
                if let found = records(from: next) {
                    flush()
                    segments.append(.records(AnswerRecordList(
                        disclosureTitle: String(trimmed.dropFirst(4)), caption: caption, records: found.rows
                    )))
                    index = found.end
                    continue
                }
            }
            if line.hasPrefix("- "), pending.last?.hasPrefix("- ") != true, let found = records(from: index) {
                flush()
                segments.append(.records(AnswerRecordList(disclosureTitle: nil, caption: nil, records: found.rows)))
                index = found.end
                continue
            }
            pending.append(line)
            index += 1
        }
        flush()
        return segments
    }
}

private extension AnswerSource {
    func numbered(_ number: Int) -> AnswerSource {
        AnswerSource(
            id: number, title: title, sourceType: sourceType, url: url,
            citationIDs: citationIDs, chunkIDs: chunkIDs
        )
    }
}
