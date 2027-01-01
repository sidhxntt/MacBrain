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
///   browser pages: `RetrievalConfiguration.bulkSourceKinds`). Of the own
///   records, those that match the question strongly come before those that
///   do not (`isStrongMatch`): a reminder that shares one word with the
///   question but carries a date must not be read before the note that
///   answers it (final diagnosis, RC-B). Each group keeps its order, and
///   citation IDs are renumbered in the new order.
///   For a question bounded by the user's dates, the records of those
///   dates the gate put first stay first, whatever their kind.
/// - A bulk excerpt much longer than `bulkWindowCharacters` is cut to that
///   many characters around the densest run of the question's own words,
///   with a marker at each cut, so a mail's signature, quoted thread and
///   footer do not compete with the record that answers. An excerpt in
///   which none of the question's words occurs is left whole: there is no
///   way to tell where its fact is. Nor is a mail the previous answer cited
///   cut: a follow-up asks for something else in it ("which model was it?"),
///   and the words it is searched with say where the first answer stands.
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
    /// Cited bulk records of a follow-up shown whole.
    static let maximumUncutCited = 2
    /// Mark the text cut before and after the kept window.
    static let leadingCutMarker = "[…] "
    static let trailingCutMarker = " […]"

    /// `retrieval` as the prompt shows it.
    ///
    /// - Parameters:
    ///   - query: The words the evidence was searched with (for a follow-up,
    ///     the questions it continues plus itself); bulk excerpts are cut
    ///     around them.
    ///   - question: The question as typed; one that asks which lines of
    ///     a list are of a kind is shown only those (`MatchingLines`), and
    ///     one about "my next …" only the soonest event of that name.
    ///   - trimsBulkExcerpts: `false` keeps every excerpt whole, for a
    ///     question that asks for every field of a record.
    ///   - leadingCount: The first items that stay first, in their order,
    ///     whatever their kind: the records of a dated question's own dates
    ///     that the gate put in front (`EvidenceAcceptancePolicy
    ///     .puttingDatedFirst`), a mail among them.
    ///   - citedCount: The first items the previous answer cited, for a
    ///     follow-up; the first two are not cut.
    static func arranged(
        _ retrieval: EvidenceSearchResult,
        query: String,
        question: String? = nil,
        trimsBulkExcerpts: Bool = true,
        leadingCount: Int = 0,
        citedCount: Int = 0,
        now: Date = PipelineClock.now,
        bulkSourceKinds: Set<String> = RetrievalConfiguration.standard.bulkSourceKinds
    ) -> EvidenceSearchResult {
        guard !retrieval.evidence.isEmpty else { return retrieval }
        let isBulk = { (item: RetrievalEvidence) in bulkSourceKinds.contains(item.sourceType) }
        // A single block has nothing to be confused with: it stays whole.
        let terms = trimsBulkExcerpts && retrieval.evidence.count > 1 ? matchTerms(in: query) : []
        let uncut = Set(retrieval.evidence.prefix(max(0, min(citedCount, maximumUncutCited))).map(\.chunkID))
        let trimmed = retrieval.evidence.map { item -> RetrievalEvidence in
            guard isBulk(item), !terms.isEmpty, !uncut.contains(item.chunkID),
                  let window = window(in: item.excerpt, terms: terms) else { return item }
            return item.narrowed(to: window)
        }
        let leadingIDs = Set(trimmed.prefix(max(0, leadingCount)).map(\.chunkID))
        let wanted = Self.withoutOtherEvents(trimmed, question: question ?? "", now: now)
        let leading = wanted.filter { leadingIDs.contains($0.chunkID) }
        let rest = wanted.filter { !leadingIDs.contains($0.chunkID) }
        let own = rest.filter { !isBulk($0) }
        let strong = own.filter { isStrongMatch($0) }
        let weak = own.filter { !isStrongMatch($0) }
        // "What does my packing checklist say …": the user's own record, not
        // a mail or a web page that touches on the same thing. One that may
        // be the record, and matches as well, stays after it.
        let ownRecord = leading.isEmpty ? question.flatMap { Self.ownRecord(askedIn: $0, among: strong) } : nil
        let bulk = rest.filter { item in
            guard isBulk(item) else { return false }
            guard let ownRecord, Self.writtenByOthers.contains(item.sourceType) else { return true }
            return ownRecord.mayBe(item) && !Self.matchesLess(item, than: ownRecord.record)
        }
        let ordered: [RetrievalEvidence] = Array(leading) + strong + weak + bulk
        let shown = question.flatMap(MatchingLines.words(askedIn:)).flatMap { Self.keepingLines(holding: $0, in: ordered, bulkSourceKinds: bulkSourceKinds) } ?? ordered
        let reordered = shown.map(\.chunkID) != trimmed.map(\.chunkID)
        let arranged = reordered
            ? shown.enumerated().map { index, item in item.withCitationID("S\(index + 1)") }
            : shown
        guard arranged != retrieval.evidence else { return retrieval }
        return retrieval.replacing(evidence: arranged)
    }

    /// Kinds of records other people write.
    private static let writtenByOthers: Set<String> = [
        SourceConnectorKind.appleMail.rawValue, SourceConnectorKind.browserProfile.rawValue,
    ]

    /// Kinds of records the user writes; a chat about an itinerary is not
    /// the itinerary.
    private static let writtenByTheUser: Set<String> = [
        SourceConnectorKind.appleNotes.rawValue, SourceConnectorKind.reminders.rawValue, SourceConnectorKind.folder.rawValue,
    ]

    /// The user's own record a question asks about, as the evidence holds it.
    private struct OwnRecord {
        let record: RetrievalEvidence
        /// The words the question names it by, folded.
        let names: Set<String>
        /// Called what only its writer calls it (`selfWrittenNouns`).
        let isSelfWritten: Bool

        /// Whether a mail or page may be the record asked about, however
        /// well search matched it: anyone may send a plan or an itinerary,
        /// but "my packing checklist" is only a mail whose title says so.
        func mayBe(_ item: RetrievalEvidence) -> Bool {
            !isSelfWritten || !names.isDisjoint(with: HybridEvidenceRetriever.wordKeys(of: item.sourceTitle))
        }
    }

    /// The record `question` asks about when it is one the user wrote
    /// (`ownRecordWords`): the first of `strong` of such a kind whose title
    /// has all the words that tell it from other lists or plans ("wedding
    /// guest" in "my wedding guest list"). A "Shopping list" is not that
    /// list, however well it matches; and "my list" may be any.
    private static func ownRecord(askedIn question: String, among strong: [RetrievalEvidence]) -> OwnRecord? {
        guard let words = ownRecordWords(askedIn: question) else { return nil }
        let names = Set(words.filter { !LexicalQuery.isStopWord($0) }.map(matchKey))
        let isSelfWritten = !selfWrittenNouns.isDisjoint(with: words)
        let telling = names.subtracting(ownRecordNouns.map(matchKey))
        guard !telling.isEmpty else { return nil }
        return strong.first { item in
            writtenByTheUser.contains(item.sourceType)
                && telling.isSubset(of: HybridEvidenceRetriever.wordKeys(of: item.sourceTitle))
        }.map { OwnRecord(record: $0, names: names, isSelfWritten: isSelfWritten) }
    }

    /// Search matched `item` less than `other`, by words and by meaning. A
    /// block no search scored is not known to.
    private static func matchesLess(_ item: RetrievalEvidence, than other: RetrievalEvidence) -> Bool {
        guard item.signals.matchedAllTerms || item.signals.lexicalCoverage != nil || item.signals.cosineSimilarity != nil
        else { return false }
        func words(_ signals: RetrievalSignals) -> Double { signals.matchedAllTerms ? 1 : signals.lexicalCoverage ?? 0 }
        let byWords = words(item.signals) < words(other.signals)
        guard let mine = item.signals.cosineSimilarity, let its = other.signals.cosineSimilarity else { return byWords }
        return byWords && mine < its
    }

    /// The words that name a record the user wrote, when the question asks
    /// what it says: "packing checklist" in "what does my packing checklist
    /// say …", "In my packing list, which …", "according to my plan". `nil`
    /// for any other question.
    static func ownRecordWords(askedIn question: String) -> [String]? {
        let tokens = SourceVocabulary.normalize(question).tokens
        guard let my = tokens.firstIndex(of: "my"), my + 1 < tokens.count else { return nil }
        let record: ArraySlice<String>
        if let verb = tokens[(my + 1)...].firstIndex(where: ["say", "says", "mention", "mentions", "recommend", "suggest"].contains),
           my > 0, ["does", "do", "did"].contains(tokens[my - 1]) {
            record = tokens[(my + 1)..<verb]
        } else if my == 1 && ["in", "from"].contains(tokens[0]) || my == 2 && tokens.starts(with: ["according", "to"]) {
            // "In my packing list, which …": up to the noun for the record.
            let opening = tokens[(my + 1)...].prefix(4)
            guard let noun = opening.firstIndex(where: ownRecordNouns.contains) else { return nil }
            record = opening[...noun]
        } else {
            return nil
        }
        // "my mum", "my bank" and "my email from Cora" are not.
        return record.count <= 4 && !ownRecordNouns.isDisjoint(with: record) ? Array(record) : nil
    }

    /// What people call a record they wrote themselves, and no one else's.
    private static let selfWrittenNouns: Set<String> = [
        "note", "notes", "list", "lists", "checklist", "todo", "todos", "routine", "journal", "diary", "template", "goals",
        "log", "draft", "ideas",
    ]
    /// … and what they also call one they were sent.
    private static let ownRecordNouns: Set<String> = selfWrittenNouns.union([
        "plan", "plans", "schedule", "agenda", "recipe", "recipes", "budget", "itinerary", "roadmap",
    ])

    /// Of the events with the name a question asks about, only the soonest
    /// one ahead for "my next ferry", and only those of the period for "any
    /// ferries in May". Shown two ferries, the model picks either. An event
    /// that does not hold every word the question names it by is another
    /// thing, and stays; so do all of them when none is ahead or in the
    /// period.
    private static func withoutOtherEvents(_ items: [RetrievalEvidence], question: String, now: Date) -> [RetrievalEvidence] {
        guard let query = LocalQueryPlanner().eventsAsked(in: question), let topic = query.topic else { return items }
        let words = HybridEvidenceRetriever.wordKeys(of: topic)
        let named = items.filter {
            $0.sourceType == SourceConnectorKind.calendar.rawValue
                && words.isSubset(of: HybridEvidenceRetriever.wordKeys(of: $0.sourceTitle))
        }
        let asked: [RetrievalEvidence]
        if query.limit == 1 {
            let ahead = named.filter { ($0.metadata["end"].flatMap(ConnectorMetadataDate.instant) ?? $0.documentDate ?? .distantPast) > now }
            asked = ahead.min { ($0.documentDate ?? .distantFuture) < ($1.documentDate ?? .distantFuture) }.map { [$0] } ?? []
        } else {
            let period = DateInterval(
                start: query.range?.lowerBound ?? .distantPast, end: query.range?.upperBound ?? .distantFuture
            )
            asked = named.filter { $0.isDated(in: period) }
        }
        guard !asked.isEmpty else { return items }
        let dropped = Set(named.map(\.chunkID)).subtracting(asked.map(\.chunkID))
        return items.filter { !dropped.contains($0.chunkID) }
    }

    /// The leading record cut to its lines that hold `words`, with the other
    /// records of its kind, and the user's notes and reminders, that hold
    /// them: cut the same way, or whole when one does not show which lines
    /// are meant. Also
    /// the user's own small records of any kind that have the words in their
    /// title (a reminder "Repair list"). `nil` when the leading block cannot
    /// be cut, and the evidence is shown as it is.
    private static func keepingLines(
        holding words: Set<String>,
        in ordered: [RetrievalEvidence],
        bulkSourceKinds: Set<String>
    ) -> [RetrievalEvidence]? {
        guard let first = ordered.first, MatchingLines.keeping(words, in: first.excerpt) != nil else { return nil }
        return ordered.compactMap { item in
            if item.sourceType == first.sourceType
                || writtenByTheUser.contains(item.sourceType) && !bulkSourceKinds.contains(item.sourceType) {
                if let lines = MatchingLines.keeping(words, in: item.excerpt) { return item.replacingExcerpt(with: lines) }
                if words.isSubset(of: HybridEvidenceRetriever.wordKeys(of: item.excerpt)) { return item }
            }
            let isNamed = words.isSubset(of: HybridEvidenceRetriever.wordKeys(of: item.sourceTitle))
            return isNamed && !bulkSourceKinds.contains(item.sourceType) ? item : nil
        }
    }

    /// Search found the block to match every word of the question, most of
    /// them, or its meaning closely. One no search scored (a block an
    /// earlier answer cited) is not known to.
    static func isStrongMatch(
        _ item: RetrievalEvidence,
        configuration: RetrievalConfiguration = .standard
    ) -> Bool {
        let signals = item.signals
        return signals.matchedAllTerms
            || (signals.lexicalCoverage ?? 0) >= configuration.confidentLexicalCoverage
            || (signals.cosineSimilarity ?? -1) >= configuration.confidentSemanticSimilarity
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
