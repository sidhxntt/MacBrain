import Foundation

/// Whether the cited sentences of a grounded answer say only what the source
/// blocks they cite say (handoff 9.1).
///
/// A citation marker proves only that the model named a block. For each
/// sentence or bullet that carries one, the specific claims it makes must
/// appear, after normalisation, in the block or blocks it cites, as the model
/// was shown them (`EvidencePromptFormatter.block`: the first line with the
/// record's title, dates and people, and the content):
///
/// - web addresses and host or file names (`example.com`, `plan.md`), without
///   scheme, `www.` or a trailing slash;
/// - email addresses, ignoring case;
/// - dates with a day number, in any form `DatePhraseResolver` reads
///   ("23 December", "Dec 23rd, 2026", "2026-12-23", "23-12-2026"); one
///   without a year matches the same day in any year. A cited block's
///   relative day ("tomorrow", "Friday") counts as the day it names today;
/// - identifiers: a word mixing letters and digits ("INV-2041", "v1.2.3",
///   "Q3"), a `#` number, or digits joined by `-`, `_` or `/` or by two or
///   more dots, compared without separators or case;
/// - numbers, without thousands separators, leading zeros, trailing decimal
///   zeros, currency signs or a unit ("5pm", "23rd", "20GB"). A block's
///   number words up to ninety and its 24-hour times on a 12-hour clock
///   count too;
/// - capitalised names, ignoring case and a possessive "'s", each part of a
///   hyphenated name on its own. A sentence's first word, a word after a
///   colon, dash, bracket or quote, and common words (`commonWords`,
///   weekdays, months) are not names. A name also holds when the user's
///   question writes it (the model restating what it was asked about), or
///   when a part of four or more letters starts a segment of a host,
///   address or file token of the cited block ("Lumen" in
///   `lumentrack.app/board`). A part that ends a segment needs five or more
///   letters ("Track"), and one in the middle of a segment six or more, so a
///   short name does not hold by chance inside a longer word ("Mark" in
///   `trademark.io` or `bookmarks.html`).
///
/// A sentence that cites an ID no block has (`[Q3]`, `[S9]` with eight
/// blocks, an ID copied from an earlier answer) is unsupported too.
/// Sentences without a citation are not checked here.
struct CitationSupportCheck: Sendable {
    enum ClaimKind: String, CaseIterable, Sendable {
        case url, email, date, identifier, number, name
    }

    /// One specific claim of a sentence, as the answer writes it.
    struct Claim: Equatable, Hashable, Sendable {
        let text: String
        let kind: ClaimKind
        /// The day a `.date` claim names.
        var day: DayKey? = nil
    }

    struct Result: Equatable, Sendable {
        /// Sentences and bullets that carry a citation marker.
        var citedSentences = 0
        /// Cited sentences whose every claim their blocks hold and whose
        /// every citation ID is a block's.
        var supportedSentences = 0
        /// Claims no cited block holds, in answer order, each once.
        var unsupported: [Claim] = []
        /// The blocks whose own day, the one they were edited, sent or
        /// opened on, a sentence gives as the date the question asks for.
        var ownDayIDs: [String] = []
        /// Cited IDs that are no block's, sorted.
        var unknownCitationIDs: [String] = []

        var isSupported: Bool { unsupported.isEmpty && unknownCitationIDs.isEmpty }
    }

    /// A sentence or bullet of an answer and the citation IDs it carries.
    struct CitedSentence: Equatable, Sendable {
        /// The sentence without its citation markers.
        let text: String
        let citationIDs: [String]
    }

    let formatter: EvidencePromptFormatter
    let dates: DatePhraseResolver
    /// The user's earlier questions a follow-up continues. A name they
    /// write is the user's, like one in the question itself: "And which
    /// terminal?" is answered with the airline the first question named.
    var earlierQuestions: [String] = []

    private func askedWords(_ question: String) -> Set<String> {
        Self.wordSet(([question] + earlierQuestions).joined(separator: "\n"))
    }

    /// - Parameters:
    ///   - timeZone: The zone the prompt's dates were written in.
    ///   - now: The instant relative dates are read from.
    init(timeZone: TimeZone, now: @escaping @Sendable () -> Date = { PipelineClock.now }) {
        formatter = EvidencePromptFormatter(timeZone: timeZone)
        dates = DatePhraseResolver(now: now, timeZone: timeZone)
    }

    /// - Parameter question: The user's question. A name it writes is not
    ///   the model's claim; numbers, dates and the other kinds still need a
    ///   cited block.
    func check(_ answer: String, evidence: [RetrievalEvidence], question: String = "") -> Result {
        let asked = askedWords(question)
        let asksWhenItIs = AnswerForm.asksWhenItIs(question)
        let byID = Dictionary(evidence.map { ($0.citationID, $0) }, uniquingKeysWith: { first, _ in first })
        var supports = [String: Support]()
        var result = Result()
        var unknown = Set<String>()
        var seen = Set<Claim>()
        for sentence in Self.citedSentences(in: answer) {
            result.citedSentences += 1
            let missing = sentence.citationIDs.filter { byID[$0] == nil }
            unknown.formUnion(missing)
            let blocks = sentence.citationIDs.compactMap { id -> Support? in
                guard let item = byID[id] else { return nil }
                if let support = supports[id] { return support }
                let support = support(for: item)
                supports[id] = support
                return support
            }
            // "When is the party?": not on the day its note was saved. A
            // sentence that gives that day as the note's own stays.
            let hidesOwnDay = asksWhenItIs && !sentence.text.contains(Self.ownDayWord)
            let stated = hidesOwnDay
                ? sentence.citationIDs.compactMap { byID[$0] }.map { support(for: $0, showsOwnDay: false) }
                : blocks
            let unsupported = claims(in: sentence.text).filter { claim in
                !(claim.kind == .date ? stated : blocks).contains { $0.holds(claim, asked: asked) }
            }
            result.ownDayIDs += sentence.citationIDs.filter { id in
                unsupported.contains { supports[id]?.holds($0, asked: asked) == true }
            }
            if missing.isEmpty, unsupported.isEmpty { result.supportedSentences += 1 }
            result.unsupported += unsupported.filter { seen.insert($0).inserted }
        }
        result.unknownCitationIDs = unknown.sorted()
        return result
    }

    /// The instruction a second request carries after `result` failed: it
    /// names what the first reply got wrong and nothing of the blocks.
    ///
    /// - Parameter citationIDs: The IDs of the blocks the model was shown.
    static func correction(for result: Result, citationIDs: [String]) -> String {
        var sentences = [String]()
        let listed = result.unsupported.prefix(maximumNamedClaims)
            .map { "\"\(String($0.text.prefix(maximumClaimCharacters)))\"" }
            .joined(separator: ", ")
        if !result.ownDayIDs.isEmpty {
            sentences.append(
                "Your previous reply stated \(listed), but that is only the day on which the source record was itself edited, sent or opened. Another block may give the date the question asks for, even under a different title: look at the title, CONTENT, Starts and Due of each, and answer from the one that is about the same thing."
            )
        } else if !result.unsupported.isEmpty {
            sentences.append(
                "Your previous reply stated \(listed), which the source blocks it cited do not contain."
            )
        }
        if !result.unknownCitationIDs.isEmpty {
            let cited = result.unknownCitationIDs.prefix(maximumNamedClaims).map { "[\($0)]" }.joined(separator: ", ")
            let known = citationIDs.map { "[\($0)]" }.joined(separator: ", ")
            sentences.append(
                "Your previous reply cited \(cited), which is not the ID of any source block; the source blocks are \(known)."
            )
        }
        sentences.append(
            "Answer again from the source blocks only: write every name, number, date and identifier exactly as the block you cite writes it, end each sentence with the ID of the block it comes from, and leave out anything no block says. If the blocks do not contain the answer, reply with exactly \(NotFoundSentinel.token)."
        )
        return sentences.joined(separator: " ")
    }

    static let maximumNamedClaims = 8
    static let maximumClaimCharacters = 60

    nonisolated(unsafe) private static let ownDayWord = /(?i)\b(?:edited|sent|received|visited|saved)\b/
    /// The day of a mail or a chat as its connector writes it into the text
    /// and the title: "Date: … (2026-12-18)", "Messages with Ola on 18
    /// December 2026".
    nonisolated(unsafe) private static let ownDayInText =
        /(?m)^Date: .*\(\d{4}-\d{2}-\d{2}\).*$|Messages with [^|\n]* on \d{1,2} \p{L}+ \d{4}/

    /// What to say in place of an answer that took the day of a record for
    /// the date asked for: which day it is. `nil` when `answer` did not.
    func ownDayReply(insteadOf answer: String, evidence: [RetrievalEvidence], question: String) -> String? {
        let ids = check(answer, evidence: evidence, question: question).ownDayIDs
        guard let item = evidence.first(where: { ids.contains($0.citationID) }),
              let day = item.documentDate ?? item.sourceDate else { return nil }
        let title = "“\(item.sourceTitle.split(whereSeparator: \.isWhitespace).joined(separator: " "))”"
        let what = switch SourceConnectorKind(rawValue: item.sourceType) {
        case .appleNotes: "The note \(title) was last edited"
        case .appleMail: "The mail \(title) was sent"
        case .messages: "The messages in \(title) were sent"
        case .browserProfile: "The page \(title) was visited"
        default: "\(title) was saved"
        }
        return "\(what) on \(PromptDate(day, timeZone: dates.timeZone).longDate) [\(item.citationID)]."
    }

    /// What a block is checked against: the block exactly as the prompt
    /// showed it, the source type's display name ("Apple Notes") and the day
    /// its title gives in two places. Without `showsOwnDay`, the day the
    /// record was itself edited, sent or opened is left out.
    private func support(for evidence: RetrievalEvidence, showsOwnDay: Bool = true) -> Support {
        let kind = SourceConnectorKind(rawValue: evidence.sourceType)?.displayName ?? ""
        var formatter = formatter
        formatter.showsOwnDay = showsOwnDay
        var block = formatter.block(for: evidence)
        if !showsOwnDay { block.replace(Self.ownDayInText, with: "") }
        var support = Support(text: block + "\n" + kind, dates: dates)
        if let day = TitleDay.day(in: evidence.sourceTitle) { support.days.append(day) }
        return support
    }

    // MARK: - Sentences

    /// The sentences and bullets of `answer` that carry a citation marker.
    ///
    /// A sentence ends at a line break, at `.`, `!` or `?` before a space
    /// unless a citation marker follows ("… on Friday. [S1]"), and after a
    /// run of citation markers before a space.
    static func citedSentences(in answer: String) -> [CitedSentence] {
        answer.split(whereSeparator: \.isNewline).flatMap { line in
            segments(of: Array(line)).compactMap { segment -> CitedSentence? in
                let ids = orderedCitationIDs(in: segment)
                guard !ids.isEmpty else { return nil }
                let text = segment.replacingOccurrences(of: markerPattern, with: " ", options: .regularExpression)
                return CitedSentence(text: text, citationIDs: ids)
            }
        }
    }

    private static func segments(of characters: [Character]) -> [String] {
        var segments = [String]()
        var start = 0
        var index = 0
        func cut(at end: Int) {
            if end > start { segments.append(String(characters[start..<end])) }
            start = end
        }
        while index < characters.count {
            if let end = markerEnd(in: characters, at: index) {
                index = end
                while index < characters.count, terminators.contains(characters[index]) { index += 1 }
                if endsSentence(characters, at: index) { cut(at: index) }
                continue
            }
            if terminators.contains(characters[index]) {
                while index < characters.count, terminators.contains(characters[index]) { index += 1 }
                if endsSentence(characters, at: index) { cut(at: index) }
                continue
            }
            index += 1
        }
        cut(at: characters.count)
        return segments
    }

    /// At the end of the line, or before a space not followed by a marker.
    private static func endsSentence(_ characters: [Character], at index: Int) -> Bool {
        guard index < characters.count else { return true }
        guard characters[index].isWhitespace else { return false }
        var next = index
        while next < characters.count, characters[next].isWhitespace { next += 1 }
        return next == characters.count || markerEnd(in: characters, at: next) == nil
    }

    /// The index just past a citation marker that starts at `index`:
    /// `[S1]`, or `[S1](link)` as a rendered card writes it.
    private static func markerEnd(in characters: [Character], at index: Int) -> Int? {
        guard characters[index] == "[" else { return nil }
        var cursor = index + 1
        guard cursor < characters.count, characters[cursor].isLetter, characters[cursor].isASCII else { return nil }
        cursor += 1
        let digitsStart = cursor
        while cursor < characters.count, characters[cursor].isASCII, characters[cursor].isNumber { cursor += 1 }
        guard cursor > digitsStart, cursor < characters.count, characters[cursor] == "]" else { return nil }
        cursor += 1
        if cursor < characters.count, characters[cursor] == "(" {
            var close = cursor + 1
            while close < characters.count, characters[close] != ")", !characters[close].isWhitespace { close += 1 }
            if close < characters.count, characters[close] == ")" { cursor = close + 1 }
        }
        return cursor
    }

    private static func orderedCitationIDs(in text: String) -> [String] {
        var seen = Set<String>()
        return matches(of: citationIDPattern, in: text).compactMap { match in
            guard let range = Range(match.range(at: 1), in: text) else { return nil }
            let id = String(text[range])
            return seen.insert(id).inserted ? id : nil
        }
    }

    private static let terminators: Set<Character> = [".", "!", "?"]
    /// A link holds no `[` (addresses encode it), so that a run of unclosed
    /// links is read once.
    static let markerPattern = #"\[[A-Za-z]\d+\](?:\([^)\s\[]*\))?"#
    private static let citationIDPattern = try! NSRegularExpression(pattern: #"\[([A-Za-z]\d+)\]"#)

    // MARK: - Claims

    /// The specific claims of one sentence, in order of kind: addresses,
    /// dates, identifiers, numbers, then names. Each kind is taken out of the
    /// text before the next is read, so "2026-12-23" is one date, not three
    /// numbers.
    func claims(in sentence: String) -> [Claim] {
        var text = sentence
            .replacingOccurrences(of: "**", with: " ")
            .replacingOccurrences(of: "__", with: " ")
            .replacingOccurrences(of: "`", with: " ")
            .replacingOccurrences(of: "*", with: " ")
        var claims = [Claim]()

        for (pattern, kind) in [(Self.urlPattern, ClaimKind.url), (Self.emailPattern, .email), (Self.hostPattern, .url)] {
            let found = Self.ranges(of: pattern, in: text)
            claims += found.map { Claim(text: Self.trimmingTrailingPunctuation(String(text[$0])), kind: kind) }
            text = Self.masking(text, found)
        }

        let datePhrases = dates.allMatches(in: text).filter { Self.isDayDate($0) }
        claims += datePhrases.map { Claim(text: $0.phrase, kind: .date, day: DayKey($0, resolver: dates)) }
        text = Self.masking(text, datePhrases.map(\.phraseRange))

        var tokenRanges = [Range<String.Index>]()
        for range in Self.ranges(of: Self.tokenPattern, in: text) {
            let token = String(text[range])
            if let number = Self.numberWithUnit(token) {
                claims.append(Claim(text: number, kind: .number))
                tokenRanges.append(range)
            } else if Self.isIdentifier(token) {
                claims.append(Claim(text: token, kind: .identifier))
                tokenRanges.append(range)
            }
        }
        text = Self.masking(text, tokenRanges)

        let numbers = Self.ranges(of: Self.numberPattern, in: text)
        claims += numbers.map { Claim(text: String(text[$0]), kind: .number) }
        text = Self.masking(text, numbers)

        claims += Self.names(in: text).map { Claim(text: $0, kind: .name) }
        return claims
    }

    /// A date with a day: "23 December", "2026-12-23", "Dec 23rd".
    private static func isDayDate(_ match: DatePhraseMatch) -> Bool {
        match.range.granularity == .day && match.phrase.contains(where: \.isNumber)
    }

    /// The digits of "5pm", "23rd", "20GB", "$480"; `nil` for anything else.
    private static func numberWithUnit(_ token: String) -> String? {
        guard let match = token.wholeMatch(of: /(\d+(?:[.,]\d+)?)([A-Za-z]{1,3})/) else { return nil }
        return String(match.1)
    }

    /// "INV-2041", "v1.2.3", "Q3", "#4521", "123-4567", "1.2.3".
    private static func isIdentifier(_ token: String) -> Bool {
        if token.hasPrefix("#") { return token.dropFirst().contains(where: \.isNumber) }
        let hasLetter = token.contains(where: \.isLetter)
        let hasDigit = token.contains(where: \.isNumber)
        if hasLetter && hasDigit { return true }
        guard hasDigit else { return false }
        return token.contains { "-_/".contains($0) } || token.filter { $0 == "." }.count >= 2
    }

    /// Capitalised words that are not a sentence's first word or a common word.
    private static func names(in text: String) -> [String] {
        var names = [String]()
        for range in ranges(of: wordPattern, in: text) {
            let word = String(text[range])
            guard let first = word.first, first.isUppercase else { continue }
            if isClauseInitial(text, before: range.lowerBound) { continue }
            let bare = word.split(whereSeparator: { $0 == "'" || $0 == "\u{2019}" }).first.map(String.init) ?? word
            let parts = bare.split(separator: "-").map(String.init).filter { $0.count > 1 }
            guard !parts.isEmpty else { continue }
            if parts.allSatisfy({ commonWords.contains(folded($0)) }) { continue }
            names.append(bare)
        }
        return names
    }

    /// The word opens the sentence or a clause the model starts with a
    /// capital: nothing but spaces, list markers or punctuation other than
    /// a comma before it.
    private static func isClauseInitial(_ text: String, before index: String.Index) -> Bool {
        var cursor = index
        while cursor > text.startIndex {
            cursor = text.index(before: cursor)
            let character = text[cursor]
            if character.isWhitespace { continue }
            return !(character.isLetter || character.isNumber || character == "," || character == "&")
        }
        return true
    }

    private static func trimmingTrailingPunctuation(_ text: String) -> String {
        var text = text
        while let last = text.last, ".,;:!?)\"'".contains(last) { text.removeLast() }
        return text
    }

    // MARK: - Support

    /// The lowercased, folded words of `text`.
    static func wordSet(_ text: String) -> Set<String> {
        Set(folded(text).split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init))
    }

    /// The shortest name part matched at the start of a segment of a host,
    /// address or file token rather than as a whole word: shorter parts sit
    /// by chance inside unrelated hosts ("al" in `calendar.com`).
    static let minimumAddressNameLength = 4
    /// The shortest name part matched at the end of such a segment ("track"
    /// in `lumentrack`): a four-letter ending is most often part of another
    /// word ("mark" in `trademark`).
    static let minimumTrailingAddressNameLength = 5
    /// The shortest name part matched in the middle of such a segment
    /// ("mark" in `bookmarks` is chance; "harbor" in `myharborplan` is not).
    static let minimumInnerAddressNameLength = 6

    /// One block, normalised for each kind of claim.
    struct Support: Sendable {
        /// Lowercased, diacritics folded, without `https://`, `http://` and `www.`.
        let lowered: String
        /// `lowered` with only letters and digits.
        let compact: String
        let words: Set<String>
        /// The block's host, address and file tokens, without a query or
        /// fragment, each with only its letters and digits
        /// (`lumentrackappboard`), followed by its segments, the runs of
        /// letters and digits between separators (`lumentrack`, `app`,
        /// `board`). A name part matched at the start of one is at a word
        /// boundary of the address; the whole token lets a name the address
        /// writes across separators hold ("LumenTrack" in `lumen-track.app`).
        let addressSegments: [String]
        let numbers: Set<String>
        /// Days the block names: (year, month, day).
        var days: [DayKey]

        init(text: String, dates: DatePhraseResolver) {
            let lowered = CitationSupportCheck.folded(text)
                .replacingOccurrences(of: "https://", with: "")
                .replacingOccurrences(of: "http://", with: "")
                .replacingOccurrences(of: "www.", with: "")
            self.lowered = lowered
            compact = String(lowered.filter { $0.isLetter || $0.isNumber })
            let words = lowered.split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
            self.words = Set(words)
            // Without a query or fragment: their values are machine-made
            // and hold letter runs by chance (`?id=a8kmarkz`).
            addressSegments = lowered
                .split(whereSeparator: { $0.isWhitespace || "<>()[]{}\"'`,;|".contains($0) })
                .map { $0.prefix(while: { $0 != "?" && $0 != "#" }) }
                .filter(CitationSupportCheck.isAddressToken)
                .flatMap { token in
                    let segments = token.split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
                    return [segments.joined()] + (segments.count > 1 ? segments : [])
                }
            var numbers = Set<String>()
            for match in CitationSupportCheck.ranges(of: CitationSupportCheck.numberPattern, in: lowered) {
                numbers.insert(CitationSupportCheck.normalizedNumber(String(lowered[match])))
            }
            for run in lowered.split(whereSeparator: { !$0.isNumber }) {
                numbers.insert(CitationSupportCheck.normalizedNumber(String(run)))
            }
            for word in words {
                if let value = CitationSupportCheck.numberWords[word] { numbers.insert(String(value)) }
            }
            // "17:00" is also 5 on a 12-hour clock.
            for match in lowered.matches(of: /(\d{1,2}):\d{2}/) {
                if let hour = Int(match.1), hour > 12, hour < 24 { numbers.insert(String(hour - 12)) }
            }
            self.numbers = numbers
            days = dates.allMatches(in: text).compactMap { match in
                guard match.range.granularity == .day,
                      !CitationSupportCheck.isWeekdayOfWrittenDate(match, in: text) else { return nil }
                return DayKey(match, resolver: dates)
            }
        }

        /// - Parameter asked: The words of the user's question; a name part
        ///   among them holds (`check(_:evidence:question:)`).
        func holds(_ claim: Claim, asked: Set<String> = []) -> Bool {
            switch claim.kind {
            case .url:
                let address = CitationSupportCheck.normalizedAddress(claim.text)
                return !address.isEmpty && lowered.contains(address)
            case .email:
                return lowered.contains(CitationSupportCheck.folded(claim.text))
            case .identifier:
                let id = CitationSupportCheck.folded(claim.text).filter { $0.isLetter || $0.isNumber }
                guard !id.isEmpty else { return true }
                if compact.contains(id) { return true }
                // "v1.2" for "version 1.2".
                return id.hasPrefix("v") && id.dropFirst().first?.isNumber == true && compact.contains(id.dropFirst())
            case .number:
                return numbers.contains(CitationSupportCheck.normalizedNumber(claim.text))
            case .date:
                guard let key = claim.day else { return true }
                return days.contains { $0.matches(key) }
            case .name:
                let parts = CitationSupportCheck.folded(claim.text)
                    .split(whereSeparator: { !($0.isLetter || $0.isNumber) })
                    .map(String.init)
                    .filter { $0.count > 1 }
                if parts.allSatisfy({ words.contains($0) || asked.contains($0) || insideAddress($0) }) {
                    return true
                }
                // "Lumen Track" for `lumentrack.app`.
                return parts.count > 1 && insideAddress(parts.joined())
            }
        }

        /// `part` (letters and digits) is a segment of one of the block's
        /// host, address or file tokens, starts one, or, when it is long
        /// enough, ends one or sits inside one.
        private func insideAddress(_ part: String) -> Bool {
            guard part.count >= CitationSupportCheck.minimumAddressNameLength else { return false }
            let trailing = part.count >= CitationSupportCheck.minimumTrailingAddressNameLength
            let inner = part.count >= CitationSupportCheck.minimumInnerAddressNameLength
            return addressSegments.contains { segment in
                segment.hasPrefix(part)
                    || (trailing && segment.hasSuffix(part))
                    || (inner && segment.contains(part))
            }
        }
    }

    /// A day as a date phrase names it; `year` is `nil` when the phrase
    /// gives none ("23 December").
    struct DayKey: Equatable, Hashable, Sendable {
        let year: Int?
        let month: Int
        let day: Int

        init(month: Int, day: Int) {
            year = nil
            self.month = month
            self.day = day
        }

        init?(_ match: DatePhraseMatch, resolver: DatePhraseResolver) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = resolver.timeZone
            let components = calendar.dateComponents([.year, .month, .day], from: match.range.start)
            guard let year = components.year, let month = components.month, let day = components.day else {
                return nil
            }
            let phrase = match.phrase
            let namesYear = phrase.contains(/\d{4}/) || phrase.contains(/\d{1,2}[\/.]\d{1,2}[\/.]\d{2}/)
            // A relative day ("tomorrow", "Friday") is the day it names today.
            let isRelative = !phrase.contains(where: \.isNumber)
            self.year = namesYear || isRelative ? year : nil
            self.month = month
            self.day = day
        }

        func matches(_ other: DayKey) -> Bool {
            month == other.month && day == other.day
                && (year == nil || other.year == nil || year == other.year)
        }
    }

    private static let monthPattern = "(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*"

    /// The weekday a date already written carries ("2026-12-18 (Friday)",
    /// "18 December, Friday"): part of that date, not the coming Friday. It
    /// names no day of its own, so it cannot support one.
    static func isWeekdayOfWrittenDate(_ match: DatePhraseMatch, in text: String) -> Bool {
        guard !match.phrase.contains(where: \.isNumber), !match.phrase.contains(where: \.isWhitespace) else { return false }
        let before = text[..<match.phraseRange.lowerBound].suffix(24)
        return before.range(
            of: #"(?i)(\d{4}-\d{2}-\d{2}|\d{1,2}[/.-]\d{1,2}[/.-]\d{2,4}|\d{1,2}(st|nd|rd|th)?\s+"# + Self.monthPattern
                + #"(\s+\d{4})?|"# + Self.monthPattern + #"\s+\d{1,2}(st|nd|rd|th)?(,?\s+\d{4})?)\s*[,(]\s*$"#,
            options: .regularExpression
        ) != nil
    }

    // MARK: - Normalisation

    static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacingOccurrences(of: "\u{2019}", with: "'")
    }

    /// "1,200" → "1200", "480.00" → "480", "007" → "7".
    static func normalizedNumber(_ text: String) -> String {
        var digits = text.filter { $0.isNumber || $0 == "." }
        if digits.contains(".") {
            while digits.hasSuffix("0") { digits.removeLast() }
            if digits.hasSuffix(".") { digits.removeLast() }
        }
        while digits.count > 1, digits.hasPrefix("0"), !digits.hasPrefix("0.") { digits.removeFirst() }
        return digits
    }

    /// Lowercased, without scheme, `www.`, trailing slash or punctuation.
    static func normalizedAddress(_ text: String) -> String {
        var address = folded(text)
        for prefix in ["https://", "http://", "www."] where address.hasPrefix(prefix) {
            address.removeFirst(prefix.count)
        }
        if address.hasPrefix("www.") { address.removeFirst(4) }
        while let last = address.last, "/.,;:!?)\"'".contains(last) { address.removeLast() }
        return address
    }

    /// A host, web address, email or file name: a `/` or `@` between
    /// characters, or a dot between letters or digits followed by a letter
    /// (`example.com`, `plan.md`, but not `1.5` or a sentence's full stop).
    static func isAddressToken<S: StringProtocol>(_ token: S) -> Bool {
        let characters = Array(token)
        guard characters.count > 2 else { return false }
        for index in 1..<(characters.count - 1) {
            let previous = characters[index - 1], next = characters[index + 1]
            let between = (previous.isLetter || previous.isNumber) && (next.isLetter || next.isNumber)
            guard between else { continue }
            let separator = characters[index]
            if separator == "/" || separator == "@" || (separator == "." && next.isLetter) { return true }
        }
        return false
    }

    private static func masking(_ text: String, _ ranges: [Range<String.Index>]) -> String {
        guard !ranges.isEmpty else { return text }
        var result = ""
        var cursor = text.startIndex
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) where range.lowerBound >= cursor {
            result += text[cursor..<range.lowerBound]
            result += String(repeating: " ", count: text[range].count)
            cursor = range.upperBound
        }
        result += text[cursor...]
        return result
    }

    static func ranges(of pattern: NSRegularExpression, in text: String) -> [Range<String.Index>] {
        matches(of: pattern, in: text).compactMap { Range($0.range, in: text) }
    }

    private static func matches(of pattern: NSRegularExpression, in text: String) -> [NSTextCheckingResult] {
        pattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static let urlPattern = try! NSRegularExpression(
        pattern: #"(?i)\b(?:https?://|www\.)[^\s<>()\[\]"']+"#
    )
    private static let emailPattern = try! NSRegularExpression(
        pattern: #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#
    )
    /// A host or file name: dotted words ending in two or more letters.
    private static let hostPattern = try! NSRegularExpression(
        pattern: #"(?i)\b[a-z0-9][a-z0-9_\-]*(?:\.[a-z0-9_\-]+)*\.[a-z]{2,}\b"#
    )
    /// A word of letters, digits and inner `-`, `_`, `.`, `/`, `:`, with an
    /// optional `#`.
    private static let tokenPattern = try! NSRegularExpression(
        pattern: #"#?[\p{L}\p{N}]+(?:[\-_./][\p{L}\p{N}]+)*"#
    )
    static let numberPattern = try! NSRegularExpression(pattern: #"\d+(?:,\d{3})*(?:\.\d+)?"#)
    private static let wordPattern = try! NSRegularExpression(pattern: #"[\p{L}][\p{L}\p{M}'’\-]*"#)

    static let numberWords: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7,
        "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13,
        "fourteen": 14, "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18,
        "nineteen": 19, "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60,
        "seventy": 70, "eighty": 80, "ninety": 90, "hundred": 100, "thousand": 1_000,
        "noon": 12, "midnight": 12, "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5,
        "half": 30, "quarter": 15, "once": 1, "twice": 2, "single": 1, "double": 2, "pair": 2,
        "dozen": 12, "none": 0, "no": 0,
    ]

    /// Lowercased words a model capitalises that are not names.
    static let commonWords: Set<String> = FollowUpResolver.functionWords
        .union(FollowUpResolver.speakerWords)
        .union([
            // Weekdays and months, also abbreviated.
            "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
            "mon", "tue", "tues", "wed", "thu", "thur", "thurs", "fri", "sat", "sun",
            "january", "february", "march", "april", "may", "june", "july", "august",
            "september", "october", "november", "december",
            "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
            "today", "tomorrow", "yesterday", "tonight", "morning", "afternoon", "evening", "night",
            "am", "pm", "utc", "gmt", "ist", "est", "pst", "cet", "ok", "okay",
            // The app, the Mac and the sources.
            "macbrain", "notchbrain", "mac", "macos", "apple", "icloud", "markdown",
            "notes", "note", "mail", "messages", "message", "calendar", "reminders", "reminder",
            "photos", "contacts", "safari", "chrome", "books", "folder", "folders", "files", "file",
            "source", "sources", "block", "blocks", "title", "content", "reference", "item",
            // Field labels and words often capitalised for emphasis.
            "date", "time", "amount", "total", "status", "summary", "details", "detail", "subject",
            "due", "starts", "ends", "sent", "location", "attendees", "attendee", "organizer",
            "owner", "price", "cost", "deadline", "priority", "type", "name", "email", "phone",
            "address", "number", "id", "notes", "agenda", "action", "actions", "items", "next",
            "steps", "step", "follow", "update", "updates", "decision", "decisions", "result",
            "results", "important", "key", "points", "point", "answer", "question", "missing",
            "unknown", "none", "yes", "no", "not", "nothing", "everything", "all", "both", "each",
            "however", "also", "unfortunately", "note", "please", "thanks", "thank", "hi", "hello",
            "dear", "regards", "best", "cheers", "sir", "madam", "mr", "mrs", "ms", "dr",
            "east", "west", "north", "south", "new", "old", "first", "last", "final", "draft",
        ])
}
