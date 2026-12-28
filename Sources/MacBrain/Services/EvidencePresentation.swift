import Foundation

/// How the evidence a question accepted is laid out for the model: which
/// block comes first and how much of a long bulk excerpt it reads.
///
/// Over a full index the model often takes its answer from whichever block
/// it reads first, or from the long mail or file around the block that holds
/// the fact, even though the fact is in the prompt (scale diagnosis 3, RC2).
/// So, once the gate has decided what the evidence is:
///
/// - Blocks of the user's own small records (notes, reminders, events,
///   messages, …) come before bulk blocks (mail, files, repositories,
///   browser pages: `RetrievalConfiguration.bulkSourceKinds`). Each group
///   keeps its order, and citation IDs are renumbered in the new order.
///   For a question bounded by the user's dates, the records of those
///   dates the gate put first stay first, whatever their kind.
/// - A bulk excerpt much longer than `bulkWindowCharacters` is cut to that
///   many characters around the densest run of the question's own words,
///   with a marker at each cut, so a mail's signature, quoted thread and
///   footer do not compete with the record that answers. An excerpt in
///   which none of the question's words occurs is left whole: there is no
///   way to tell where its fact is.
///
/// This changes only what the prompt shows, never which evidence was
/// accepted: the gate, the keyword stage and the trace's candidates read
/// the retrieval as it was. The citation check reads the blocks as the
/// model saw them, so a fact cut from a block can never be cited from it.
enum EvidencePresentation {
    /// Characters of a bulk excerpt the prompt keeps around the question's
    /// words (before snapping to word boundaries).
    static let bulkWindowCharacters = 600
    /// A bulk excerpt is cut only when that saves at least this much.
    static let minimumTrimSavingCharacters = 200
    /// How far a cut may move to land between words.
    static let boundarySearchCharacters = 40
    /// Mark the text cut before and after the kept window.
    static let leadingCutMarker = "[…] "
    static let trailingCutMarker = " […]"

    /// `retrieval` as the prompt shows it.
    ///
    /// - Parameters:
    ///   - query: The words the evidence was searched with (for a follow-up,
    ///     the questions it continues plus itself); bulk excerpts are cut
    ///     around them.
    ///   - trimsBulkExcerpts: `false` keeps every excerpt whole, for a
    ///     question that asks for every field of a record.
    ///   - leadingCount: The first items that stay first, in their order,
    ///     whatever their kind: the records of a dated question's own dates
    ///     that the gate put in front (`EvidenceAcceptancePolicy
    ///     .puttingDatedFirst`), a mail among them.
    static func arranged(
        _ retrieval: EvidenceSearchResult,
        query: String,
        trimsBulkExcerpts: Bool = true,
        leadingCount: Int = 0,
        bulkSourceKinds: Set<String> = RetrievalConfiguration.standard.bulkSourceKinds
    ) -> EvidenceSearchResult {
        guard !retrieval.evidence.isEmpty else { return retrieval }
        let isBulk = { (item: RetrievalEvidence) in bulkSourceKinds.contains(item.sourceType) }
        // A single block has nothing to be confused with: it stays whole.
        let terms = trimsBulkExcerpts && retrieval.evidence.count > 1 ? matchTerms(in: query) : []
        let trimmed = retrieval.evidence.map { item -> RetrievalEvidence in
            guard isBulk(item), !terms.isEmpty,
                  let window = window(in: item.excerpt, terms: terms) else { return item }
            return item.narrowed(to: window)
        }
        let leading = trimmed.prefix(max(0, leadingCount))
        let rest = trimmed.dropFirst(leading.count)
        let ordered = Array(leading) + rest.filter { !isBulk($0) } + rest.filter(isBulk)
        let reordered = ordered.map(\.chunkID) != trimmed.map(\.chunkID)
        let arranged = reordered
            ? ordered.enumerated().map { index, item in item.withCitationID("S\(index + 1)") }
            : ordered
        guard arranged != retrieval.evidence else { return retrieval }
        return retrieval.replacing(evidence: arranged)
    }

    /// The query's significant words (`LexicalQuery.terms`), folded and
    /// lightly stemmed as `matchKey` folds the excerpt's words.
    static func matchTerms(in query: String) -> Set<String> {
        Set(LexicalQuery.terms(in: query).map(matchKey))
    }

    /// The range of `text` to keep: about `length` characters around the
    /// run of words that holds the most distinct `terms` (then the most
    /// matches; the earliest among equals), with a third of the spare room
    /// before the run and two thirds after it, since a value mostly follows
    /// its label. `nil` when `text` is short enough to keep whole or holds
    /// none of `terms`.
    static func window(
        in text: String,
        terms: Set<String>,
        length: Int = bulkWindowCharacters
    ) -> Range<String.Index>? {
        let characters = Array(text)
        guard length > 0, characters.count >= length + minimumTrimSavingCharacters, !terms.isEmpty else { return nil }

        // Every word of the text that is one of the terms, by character offset.
        var hits = [(start: Int, end: Int, term: String)]()
        var wordStart: Int?
        for offset in 0...characters.count {
            let isWordCharacter = offset < characters.count && (characters[offset].isLetter || characters[offset].isNumber)
            if isWordCharacter {
                if wordStart == nil { wordStart = offset }
            } else if let start = wordStart {
                let key = matchKey(String(characters[start..<offset]))
                if terms.contains(key) { hits.append((start, offset, key)) }
                wordStart = nil
            }
        }
        guard !hits.isEmpty else { return nil }

        var best = (first: 0, last: 0, distinct: 0, count: 0)
        var last = 0
        for first in hits.indices {
            last = max(last, first)
            while last + 1 < hits.count, hits[last + 1].end - hits[first].start <= length { last += 1 }
            let run = hits[first...last]
            let distinct = Set(run.map(\.term)).count
            if distinct > best.distinct || (distinct == best.distinct && run.count > best.count) {
                best = (first, last, distinct, run.count)
            }
        }
        let runStart = hits[best.first].start
        let runEnd = hits[best.last].end
        let spare = max(0, length - (runEnd - runStart))
        var start = min(max(0, runStart - spare / 3), characters.count - length)
        var end = min(characters.count, max(start + length, runEnd))

        // Cut between words.
        func isSpace(_ offset: Int) -> Bool { characters[offset].isWhitespace }
        if start > 0, !isSpace(start - 1) {
            let floor = max(0, start - boundarySearchCharacters)
            var candidate = start
            while candidate > floor, !isSpace(candidate - 1) { candidate -= 1 }
            if candidate == 0 || isSpace(candidate - 1) { start = candidate }
        }
        if end < characters.count, !isSpace(end) {
            let ceiling = min(characters.count, end + boundarySearchCharacters)
            var candidate = end
            while candidate < ceiling, !isSpace(candidate) { candidate += 1 }
            if candidate == characters.count || isSpace(candidate) { end = candidate }
        }
        guard start > 0 || end < characters.count else { return nil }
        let lower = text.index(text.startIndex, offsetBy: start)
        let upper = text.index(lower, offsetBy: end - start)
        return lower..<upper
    }

    /// A word folded for matching: case, accents and width ignored, and a
    /// plural or verb ending dropped ("deadlines", "Deadline" and
    /// "deadline" match, roughly as keyword search's stemmer matches them).
    static func matchKey(_ word: String) -> String {
        var key = word.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).lowercased()
        // The plural first, then the verb ending: "meetings", "meeting"
        // and "meet" all become "meet".
        if key.count >= 5, key.hasSuffix("ies") {
            key = String(key.dropLast(3)) + "y"
        } else if key.count >= 5, key.hasSuffix("sses") {
            key = String(key.dropLast(2))
        } else if key.count >= 4, key.hasSuffix("s"), !["ss", "us", "is"].contains(where: key.hasSuffix) {
            key = String(key.dropLast())
        }
        if key.count >= 6, key.hasSuffix("ing") {
            key = String(key.dropLast(3))
        } else if key.count >= 5, key.hasSuffix("ed"), !key.hasSuffix("eed") {
            key = String(key.dropLast(2))
        }
        return key
    }
}

extension RetrievalEvidence {
    /// The same evidence showing only `range` of its excerpt, marked where
    /// text was cut; the offsets are those of the kept text.
    func narrowed(to range: Range<String.Index>) -> RetrievalEvidence {
        var lower = range.lowerBound
        var upper = range.upperBound
        while lower < upper, excerpt[lower].isWhitespace { lower = excerpt.index(after: lower) }
        while upper > lower, excerpt[excerpt.index(before: upper)].isWhitespace { upper = excerpt.index(before: upper) }
        guard lower < upper, lower != excerpt.startIndex || upper != excerpt.endIndex else { return self }
        let kept = excerpt[lower..<upper]
        let start = startOffset + excerpt[..<lower].utf16.count
        let text = (lower > excerpt.startIndex ? EvidencePresentation.leadingCutMarker : "")
            + String(kept)
            + (upper < excerpt.endIndex ? EvidencePresentation.trailingCutMarker : "")
        return RetrievalEvidence(
            citationID: citationID,
            chunkID: chunkID,
            sourceTitle: sourceTitle,
            sourceType: sourceType,
            sourcePath: sourcePath,
            sourceDate: sourceDate,
            excerpt: text,
            startOffset: start,
            endOffset: start + kept.utf16.count,
            pageNumber: pageNumber,
            score: score,
            sourceURL: sourceURL,
            metadata: metadata,
            signals: signals
        )
    }
}
