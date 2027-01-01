import Foundation

/// A span of time a date phrase names, such as "last week" or "on Friday".
///
/// The span is half-open: `start` is included, `end` is not, so "today" ends
/// at the next local midnight and adjacent spans never overlap. Compare it
/// with connector metadata through `startInstant` and `endInstant`, which use
/// the UTC form of `ConnectorMetadataDate`, or with an all-day event's stored
/// days through `firstDay` and `lastDay`.
struct DatePhraseRange: Equatable, Sendable {
    enum Granularity: String, Equatable, Sendable {
        case day
        case week
        case month
        case year
        /// "between X and Y": from the start of X to the end of Y.
        case span
    }

    /// A phrase people read two ways. The range holds the documented
    /// reading; `alternative` is the other one, so an answer can say which
    /// day it used.
    struct Ambiguity: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            /// "next Friday" was read as the Friday of next calendar week;
            /// the alternative is the coming Friday, which is in this week.
            case nextWeekdayMeansNextWeek
            /// "last Friday" was read as the latest Friday before today; the
            /// alternative is the Friday of last calendar week.
            case lastWeekdayMeansLatest
        }

        let kind: Kind
        let alternative: DateInterval
    }

    let start: Date
    let end: Date
    let granularity: Granularity
    /// The first local day covered, `yyyy-MM-dd` in the resolver's time zone.
    let firstDay: String
    /// The last local day covered, `yyyy-MM-dd` in the resolver's time zone.
    let lastDay: String
    /// Set only when the two readings name different days. A span carries
    /// the ambiguity of the end that has one.
    var ambiguity: Ambiguity?

    var interval: DateInterval { DateInterval(start: start, end: end) }
    var startInstant: String { ConnectorMetadataDate.instantString(start) }
    var endInstant: String { ConnectorMetadataDate.instantString(end) }

    func contains(_ date: Date) -> Bool { date >= start && date < end }
}

/// How the word before a date phrase bounds it: "since June" is from the
/// start of June on, "before May" ends where May begins.
enum DatePhraseBound: Equatable, Sendable {
    /// "since": from the start of the range on.
    case since
    /// "after": from the end of the range on.
    case after
    /// "before": up to the start of the range.
    case before
    /// "until", "till": up to the end of the range.
    case until
}

/// A date phrase found in a question.
struct DatePhraseMatch: Equatable, Sendable {
    let range: DatePhraseRange
    /// The words of the question that named the range, as written.
    let phrase: String
    /// Where those words are in the question.
    let phraseRange: Range<String.Index>
    /// How surely the words name a date, from 1 (a bare month name such as
    /// "December") to 5 (a relative day, a this/next/last period, a full
    /// date or a span). `bestMatch` prefers the highest.
    let specificity: Int
    /// The bounding word just before `phrase` ("since", "after", "before",
    /// "until", "till"), which is not part of `phrase`. Nil when the
    /// phrase names the range itself ("in June", "from June", "last week").
    var bound: DatePhraseBound? = nil
    /// Where the bounding word is in the question, when there is one.
    var boundRange: Range<String.Index>? = nil
}

/// Which occurrence a phrase without a year or week means: "on Friday" and
/// "in March" are the next ones when asking about meetings, and the latest
/// ones when asking about mail already received. The current day or month
/// is both, so it is always the one chosen.
enum DatePhrasePreference: Equatable, Sendable {
    case upcoming
    case past
}

/// Turns English date phrases into typed ranges, from an injected clock,
/// calendar and time zone, so results do not depend on when or where tests run.
///
/// Understood (case-insensitive, optionally after "on", "in" or "during"):
/// - "today" ("tonight"), "tomorrow", "yesterday", "the day after tomorrow",
///   "the day before yesterday", also as possessives ("today's");
/// - "this/next/last week", "month" and "year" ("last week's"). Weeks start
///   on the calendar's `firstWeekday`, which follows the user's region;
/// - weekday names: a bare one ("Friday", "on Friday") is its next occurrence,
///   or its latest one with `.past`, and today when today is that day;
///   "last Friday" is the latest one before today; "this Friday" and
///   "next Friday" are the Friday of this and of next calendar week. "next"
///   and "last" are flagged with `DatePhraseRange.Ambiguity`;
/// - month names, with a year ("March 2025") or without one, when the year is
///   inferred from the preference; "this/next/last March";
/// - dates: "24 December", "December 24th, 2026", "the 24th of December",
///   "2026-12-24", and numeric dates such as "24/12/2026" or "24-12-2026", read day-first or
///   month-first as the calendar's locale writes dates;
/// - a year after "in" or "during": "in 2025";
/// - "between X and Y" and "from X to/until/through Y", from the start of X
///   to the end of Y. A Y that would fall before X ("between Friday and
///   Monday") moves to its next occurrence after X;
/// - compounds as one range: "June last year", "Friday next week",
///   "24 December last year".
///
/// Scanning a question (`allMatches`, `bestMatch`) is stricter than
/// `resolve`, because many date words are also ordinary words. There:
/// - a cue word just before a phrase ("since", "after", "before", "until",
///   "till", "from") counts like "in" for months, years and numeric dates,
///   and all but "from" are reported as the match's `bound`;
/// - a weekday abbreviation ("sun", "sat", "wed") needs "on" or
///   this/next/last, and never follows "the": "photos in the sun" and
///   "lunch on the sun deck" name no Sunday;
/// - "May", "March" and month abbreviations alone need a cue, a day number
///   or a year; with this/next/last they are months ("last May", "next
///   March") except "this may", "may" before a verb or pronoun ("next may
///   be better") and a modifier after "the" ("the last march");
/// - "May" or "March" before a bare number needs a cue, a year or an
///   ordinal: "May 5 people join?" names no date, "May 5th" does;
/// - "April", "June" and "August", which are also given names, need a cue,
///   this/next/last, a day number or a year: "June called" names no month,
///   "emails from June" does (the typed operations try a sender first);
/// - a possessive is never a month or a weekday abbreviation ("Jan's
///   laptop", "May's plan"), while "today's", "Friday's" and "last week's"
///   stay dates;
/// - a year or a numeric date without a year needs a preposition or a cue.
///
/// Month and weekday names are English, and dates are Gregorian whatever
/// calendar the user displays, like the ISO dates in connector metadata.
struct DatePhraseResolver: Sendable {
    private let calendar: Calendar
    private let now: @Sendable () -> Date

    init(
        now: @escaping @Sendable () -> Date = { PipelineClock.now },
        calendar: Calendar = .autoupdatingCurrent,
        timeZone: TimeZone = .autoupdatingCurrent
    ) {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = timeZone
        gregorian.locale = calendar.locale
        gregorian.firstWeekday = calendar.firstWeekday
        gregorian.minimumDaysInFirstWeek = calendar.minimumDaysInFirstWeek
        self.calendar = gregorian
        self.now = now
    }

    /// The zone whose days and midnights the ranges use.
    var timeZone: TimeZone { calendar.timeZone }

    /// The instant the resolver treats as now.
    var currentDate: Date { now() }

    /// The range `phrase` names when the whole phrase is a date phrase, or nil.
    func resolve(_ phrase: String, preferring preference: DatePhrasePreference = .upcoming) -> DatePhraseRange? {
        let tokens = Self.tokens(in: phrase).map(\.text)
        let context = Context(today: calendar.startOfDay(for: now()), preference: preference, requiresCue: false)
        return resolve(tokens[...], context: context)?.range
    }

    /// Every date phrase in `text`, in order and without overlaps: at each
    /// word the longest phrase starting there, then the words after it.
    func allMatches(in text: String, preferring preference: DatePhrasePreference = .upcoming) -> [DatePhraseMatch] {
        let tokens = Self.tokens(in: text)
        let words = tokens.map(\.text)
        let today = calendar.startOfDay(for: now())
        let plain = Context(today: today, preference: preference, requiresCue: true)
        var matches: [DatePhraseMatch] = []
        var start = 0
        while start < words.count {
            // "since June", "before May", "notes from Sept": the word before
            // is a cue for words that are dates only with one.
            let previous = start > 0 ? words[start - 1] : nil
            let cued = previous.map(Self.boundCues.keys.contains) ?? false
            let context = cued
                ? Context(today: today, preference: preference, requiresCue: true, cued: true)
                : plain
            guard let (length, resolved) = longestPhrase(in: words, at: start, context: context),
                  !Self.isOrdinaryWordUse(words, start: start, length: length)
            else {
                start += 1
                continue
            }
            let range = tokens[start].range.lowerBound..<tokens[start + length - 1].range.upperBound
            let bound = previous.flatMap { Self.boundCues[$0] ?? nil }
            matches.append(DatePhraseMatch(
                range: resolved.range,
                phrase: String(text[range]),
                phraseRange: range,
                specificity: resolved.specificity,
                bound: bound,
                boundRange: bound == nil ? nil : tokens[start - 1].range
            ))
            start += length
        }
        return matches
    }

    /// Words before a phrase that make it a date ("since June") and how they
    /// bound it. "from" is a cue that bounds nothing: "notes from August" are
    /// the notes of August.
    private static let boundCues: [String: DatePhraseBound?] = [
        "since": .since, "after": .after, "before": .before,
        "until": .until, "till": .until, "from": nil,
    ]

    /// Words that follow "may" the verb: "next may be better", "this may take a while".
    private static let modalFollowers: Set<String> = [
        "be", "take", "have", "not", "need", "want", "help", "also", "still", "well",
        "get", "come", "go", "see", "make", "seem", "look", "work", "change", "happen",
        "rain", "cause", "affect", "differ", "vary", "require", "include", "contain",
        "i", "we", "you", "it", "they", "he", "she",
    ]

    /// A modified "may"/"march" that is ordinary English: "the last march of
    /// the band" (a noun after "the"), "next may be better" (the verb).
    private static func isOrdinaryWordUse(_ words: [String], start: Int, length: Int) -> Bool {
        let last = words[start + length - 1]
        guard last == "may" || last == "march" else { return false }
        let first = words[start]
        // "in May I moved" is a month whatever follows it.
        if last == "may", !prefixes.contains(first), start + length < words.count,
           modalFollowers.contains(words[start + length]) {
            return true
        }
        let modifier = start + length - 2
        if modifier >= start, modifierSteps[words[modifier]] != nil, modifier > 0, words[modifier - 1] == "the" {
            return true
        }
        return false
    }

    /// The date phrase in `text` that most surely names a date, the earliest
    /// of those equally sure: in "photos from December, taken last week"
    /// it is "last week".
    func bestMatch(in text: String, preferring preference: DatePhrasePreference = .upcoming) -> DatePhraseMatch? {
        allMatches(in: text, preferring: preference).reduce(nil) { best, match in
            guard let best else { return match }
            return match.specificity > best.specificity ? match : best
        }
    }

    private func longestPhrase(in words: [String], at start: Int, context: Context) -> (Int, Resolved)? {
        let longest = min(words.count - start, words[start] == "between" || words[start] == "from" ? 15 : 7)
        for length in stride(from: longest, through: 1, by: -1) {
            let slice = words[start..<(start + length)]
            // A phrase never starts with "of" or ends on a filler word.
            guard slice.first != "of", let last = slice.last, !Self.fillers.contains(last) else { continue }
            if let resolved = resolve(slice, context: context) { return (length, resolved) }
        }
        return nil
    }

    // MARK: - Grammar

    private struct Context {
        let today: Date
        let preference: DatePhrasePreference
        /// Scanning a question: ambiguous words need a cue to count as dates.
        let requiresCue: Bool
        /// The word before the phrase is a cue ("since", "from", …), which
        /// counts as "in" for months, years and numeric dates.
        var cued = false
    }

    private struct Resolved {
        var range: DatePhraseRange
        /// The period after which the same phrase names the next occurrence,
        /// for a phrase whose week or year was inferred.
        var recurrence: Calendar.Component?
        /// See `DatePhraseMatch.specificity`.
        var specificity: Int
    }

    private static let prefixes: Set<String> = ["on", "in", "during"]
    /// The prepositions that make "May" or "March" a month.
    private static let monthPrefixes: Set<String> = ["in", "during"]
    private static let fillers: Set<String> = ["the", "of"]

    private func resolve(_ words: ArraySlice<String>, context: Context) -> Resolved? {
        guard let first = words.first else { return nil }
        if first == "between" { return span(words.dropFirst(), separators: ["and"], context: context) }
        if first == "from" {
            return span(words.dropFirst(), separators: ["to", "until", "till", "through", "thru"], context: context)
        }

        var remaining = words
        var prefix: String?
        if Self.prefixes.contains(first), remaining.count > 1 {
            remaining = remaining.dropFirst()
            prefix = first
        }
        let core = Array(remaining.filter { !Self.fillers.contains($0) })
        guard !core.isEmpty else { return nil }
        // "on the sun deck" is not a Sunday: an article before a weekday
        // abbreviation makes it a noun.
        let hasArticle = remaining.contains("the")
        return relativeDay(core, context: context)
            ?? relativePeriod(core, context: context)
            ?? weekday(core, prefix: prefix, hasArticle: hasArticle, context: context)
            ?? month(core, prefix: prefix, context: context)
            ?? calendarDate(core, prefix: prefix, context: context)
            ?? year(core, prefix: prefix, context: context)
    }

    private func span(_ words: ArraySlice<String>, separators: Set<String>, context scanning: Context) -> Resolved? {
        // "between" is itself the cue: "between Mon and Fri" names dates.
        let context = Context(today: scanning.today, preference: scanning.preference, requiresCue: false)
        for index in words.indices where separators.contains(words[index]) {
            let left = words[words.startIndex..<index]
            let right = words[(index + 1)...]
            guard !left.isEmpty, !right.isEmpty,
                  var from = resolve(left, context: context),
                  var to = resolve(right, context: context)
            else { continue }
            if to.range.end <= from.range.start {
                // An inferred occurrence moves: with `.past` the start goes
                // back to an earlier one, otherwise the end goes forward.
                if context.preference == .past, let recurrence = from.recurrence {
                    for _ in 0..<2 where to.range.end <= from.range.start {
                        guard let earlier = shifted(from.range, by: recurrence, value: -1) else { break }
                        from.range = earlier
                    }
                } else if let recurrence = to.recurrence {
                    for _ in 0..<2 where to.range.end <= from.range.start {
                        guard let later = shifted(to.range, by: recurrence, value: 1) else { break }
                        to.range = later
                    }
                }
            }
            let start = min(from.range.start, to.range.start)
            let end = max(from.range.end, to.range.end)
            var range = makeRange(start: start, end: end, granularity: .span)
            range.ambiguity = from.range.ambiguity ?? to.range.ambiguity
            return Resolved(range: range, recurrence: nil, specificity: 5)
        }
        return nil
    }

    private func relativeDay(_ words: [String], context: Context) -> Resolved? {
        let offset: Int
        switch words {
        case ["today"], ["tonight"]: offset = 0
        case ["tomorrow"]: offset = 1
        case ["yesterday"]: offset = -1
        case ["day", "after", "tomorrow"]: offset = 2
        case ["day", "before", "yesterday"]: offset = -2
        default: return nil
        }
        return day(offsetFromToday: offset, context: context).map { Resolved(range: $0, recurrence: nil, specificity: 5) }
    }

    private func relativePeriod(_ words: [String], context: Context) -> Resolved? {
        guard words.count == 2, let step = Self.modifierSteps[words[0]] else { return nil }
        let component: Calendar.Component
        let granularity: DatePhraseRange.Granularity
        switch words[1] {
        case "week": (component, granularity) = (.weekOfYear, .week)
        case "month": (component, granularity) = (.month, .month)
        case "year": (component, granularity) = (.year, .year)
        default: return nil
        }
        guard let reference = calendar.date(byAdding: component, value: step, to: context.today),
              let period = calendar.dateInterval(of: component, for: reference)
        else { return nil }
        return Resolved(
            range: makeRange(start: period.start, end: period.end, granularity: granularity),
            recurrence: nil,
            specificity: 5
        )
    }

    private func weekday(_ words: [String], prefix: String?, hasArticle: Bool, context: Context) -> Resolved? {
        // "Friday next week": that weekday in the week the modifier names.
        if words.count == 3, words[2] == "week", let step = Self.modifierSteps[words[1]],
           let target = Self.weekday(named: words[0]) {
            if !Self.fullWeekdayNames.contains(words[0]), hasArticle { return nil }
            return weekday(target, inWeekOffsetBy: step, context: context)
        }
        let modifier = words.count == 2 ? words[0] : nil
        guard words.count <= 2, let name = words.last, let target = Self.weekday(named: name) else { return nil }
        if let modifier, Self.modifierSteps[modifier] == nil { return nil }
        let isFullName = Self.fullWeekdayNames.contains(name)
        if !isFullName, hasArticle { return nil }
        // "in the sun" is not a Sunday: an abbreviation needs "on" or a modifier.
        if context.requiresCue, !isFullName, modifier == nil, prefix != "on" { return nil }

        let todayWeekday = calendar.component(.weekday, from: context.today)
        let comingOffset = (target - todayWeekday + 7) % 7
        let latestOffset = -((todayWeekday - target + 7) % 7)
        let dayInWeek = (target - calendar.firstWeekday + 7) % 7
        guard let weekStart = calendar.dateInterval(of: .weekOfYear, for: context.today)?.start else { return nil }
        let daysToWeekStart = calendar.dateComponents([.day], from: context.today, to: weekStart).day ?? 0
        let thisWeekOffset = daysToWeekStart + dayInWeek

        let offset: Int
        var alternative: (kind: DatePhraseRange.Ambiguity.Kind, offset: Int)?
        switch modifier {
        case nil:
            offset = context.preference == .upcoming ? comingOffset : latestOffset
        case "last":
            offset = latestOffset == 0 ? -7 : latestOffset
            alternative = (.lastWeekdayMeansLatest, thisWeekOffset - 7)
        case "next":
            offset = thisWeekOffset + 7
            alternative = (.nextWeekdayMeansNextWeek, comingOffset == 0 ? 7 : comingOffset)
        default:
            offset = thisWeekOffset
        }
        guard var range = day(offsetFromToday: offset, context: context) else { return nil }
        if let alternative, alternative.offset != offset,
           let other = day(offsetFromToday: alternative.offset, context: context)
        {
            range.ambiguity = DatePhraseRange.Ambiguity(kind: alternative.kind, alternative: other.interval)
        }
        let specificity = modifier != nil || prefix == "on" ? 4 : 3
        return Resolved(range: range, recurrence: modifier == nil ? .weekOfYear : nil, specificity: specificity)
    }

    /// The day `target` falls on in the calendar week `step` weeks from this one.
    private func weekday(_ target: Int, inWeekOffsetBy step: Int, context: Context) -> Resolved? {
        guard let weekStart = calendar.dateInterval(of: .weekOfYear, for: context.today)?.start else { return nil }
        let daysToWeekStart = calendar.dateComponents([.day], from: context.today, to: weekStart).day ?? 0
        let dayInWeek = (target - calendar.firstWeekday + 7) % 7
        return day(offsetFromToday: daysToWeekStart + dayInWeek + 7 * step, context: context)
            .map { Resolved(range: $0, recurrence: nil, specificity: 5) }
    }

    private func month(_ words: [String], prefix: String?, context: Context) -> Resolved? {
        guard (1...3).contains(words.count) else { return nil }
        let currentYear = calendar.component(.year, from: context.today)
        let currentMonth = calendar.component(.month, from: context.today)

        if words.count == 2, let month = Self.month(named: words[0]), let year = Self.year(words[1]) {
            return monthRange(year: year, month: month).map { Resolved(range: $0, recurrence: nil, specificity: 5) }
        }
        // "June last year", "in June of next year".
        if words.count == 3, let month = Self.month(named: words[0]), words[2] == "year",
           let step = Self.modifierSteps[words[1]] {
            return monthRange(year: currentYear + step, month: month)
                .map { Resolved(range: $0, recurrence: nil, specificity: 5) }
        }
        guard words.count <= 2 else { return nil }
        let modifier = words.count == 2 ? words[0] : nil
        guard let name = words.last, let month = Self.month(named: name) else { return nil }
        if let modifier, Self.modifierSteps[modifier] == nil { return nil }
        if context.requiresCue {
            let hasMonthPrefix = (prefix.map(Self.monthPrefixes.contains) ?? false) || context.cued
            if Self.plainMonthNames.contains(name) {
                // "December", "this December", "in December": always a month.
            } else if Self.nameMonthNames.contains(name) {
                guard hasMonthPrefix || modifier != nil else { return nil }
            } else if modifier != nil {
                // "last May", "next March", "this March"; "this may take a
                // while" is the verb.
                guard !(modifier == "this" && name == "may") else { return nil }
            } else {
                // "may", "march" and abbreviations alone: only after a cue.
                guard hasMonthPrefix else { return nil }
            }
        }

        let year: Int
        switch modifier {
        case "this": year = currentYear
        case "next": year = month > currentMonth ? currentYear : currentYear + 1
        case "last": year = month < currentMonth ? currentYear : currentYear - 1
        default:
            switch context.preference {
            case .upcoming: year = month < currentMonth ? currentYear + 1 : currentYear
            case .past: year = month > currentMonth ? currentYear - 1 : currentYear
            }
        }
        let specificity = modifier != nil || prefix != nil ? 3 : 1
        return monthRange(year: year, month: month)
            .map { Resolved(range: $0, recurrence: modifier == nil ? .year : nil, specificity: specificity) }
    }

    private func calendarDate(_ words: [String], prefix: String?, context: Context) -> Resolved? {
        var year: Int?
        let month: Int
        let day: Int
        var words = words
        // "24 December last year".
        if words.count == 4, words[3] == "year", let step = Self.modifierSteps[words[2]] {
            year = calendar.component(.year, from: context.today) + step
            words = Array(words.prefix(2))
        }
        switch words.count {
        case 1:
            guard let numeric = numericDate(words[0]) else { return nil }
            // "3/4" in a question is as likely a fraction as a date.
            if numeric.year == nil, context.requiresCue, prefix == nil, !context.cued { return nil }
            (year, month, day) = numeric
        case 2, 3:
            if words.count == 3 {
                guard year == nil, let explicitYear = Self.year(words[2]) else { return nil }
                year = explicitYear
            }
            if let parsedDay = Self.dayNumber(words[0]), let parsedMonth = Self.month(named: words[1]) {
                (day, month) = (parsedDay, parsedMonth)
            } else if let parsedMonth = Self.month(named: words[0]), let parsedDay = Self.dayNumber(words[1]) {
                // "May 5 people join?": "may" or "march" then a number is a
                // date only with a cue, a year or an ordinal ("May 5th").
                if context.requiresCue, Self.verbMonthNames.contains(words[0]), year == nil,
                   prefix == nil, !context.cued, words[1].allSatisfy(\.isASCIIDigit) {
                    return nil
                }
                (day, month) = (parsedDay, parsedMonth)
            } else {
                return nil
            }
        default:
            return nil
        }

        if let year {
            return dayRange(year: year, month: month, day: day)
                .map { Resolved(range: $0, recurrence: nil, specificity: 5) }
        }
        // The nearest year with that day on the preferred side of today;
        // 29 February can be up to eight years away.
        let currentYear = calendar.component(.year, from: context.today)
        for distance in 0...8 {
            switch context.preference {
            case .upcoming:
                if let range = dayRange(year: currentYear + distance, month: month, day: day), range.end > context.today {
                    return Resolved(range: range, recurrence: .year, specificity: 5)
                }
            case .past:
                if let range = dayRange(year: currentYear - distance, month: month, day: day), range.start <= context.today {
                    return Resolved(range: range, recurrence: .year, specificity: 5)
                }
            }
        }
        return nil
    }

    /// A bare number is too often not a year, so a question needs "in 2025"
    /// or "since 2025".
    private func year(_ words: [String], prefix: String?, context: Context) -> Resolved? {
        let hasPrefix = (prefix.map(Self.monthPrefixes.contains) ?? false) || context.cued
        guard words.count == 1, hasPrefix || !context.requiresCue, let year = Self.year(words[0]),
              let start = startOfDay(year: year, month: 1, day: 1),
              let end = startOfDay(year: year + 1, month: 1, day: 1)
        else { return nil }
        return Resolved(range: makeRange(start: start, end: end, granularity: .year), recurrence: nil, specificity: 3)
    }

    /// The first instant of a local day. Where a zone skips that midnight
    /// the day starts later, at the first instant that exists.
    private func startOfDay(year: Int, month: Int, day: Int) -> Date? {
        calendar.date(from: DateComponents(year: year, month: month, day: day)).map(calendar.startOfDay(for:))
    }

    /// `2026-12-24`, or a numeric date in the locale's order: `24/12/2026`,
    /// `24-12-2026`, `24.12.26`, `12/24` (month-first locale). Without a year, nil year.
    private func numericDate(_ word: String) -> (year: Int?, month: Int, day: Int)? {
        let separators = word.filter { $0 == "/" || $0 == "-" || $0 == "." }
        guard let separator = separators.first, separators.allSatisfy({ $0 == separator }) else { return nil }
        let parts = word.split(separator: separator, omittingEmptySubsequences: false).map(String.init)
        guard (2...3).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCIIDigit) }) else {
            return nil
        }
        let numbers = parts.compactMap { Int($0) }
        guard numbers.count == parts.count else { return nil }
        if parts.count == 3, parts[0].count == 4 {
            return (numbers[0], numbers[1], numbers[2])
        }
        // With "-" only a full year makes a date ("24-12-2026"): "12-24" is
        // none, "10-12-14" is as likely a code, and "1.5" is a number.
        guard separator == "/" || parts.count == 3, separator != "-" || parts[2].count == 4 else { return nil }
        let year: Int?
        if parts.count == 3 {
            switch parts[2].count {
            case 4: year = numbers[2]
            case 2: year = 2_000 + numbers[2]
            default: return nil
            }
        } else {
            year = nil
        }
        let dayFirst = numbers[0] > 12 || (numbers[1] <= 12 && localeWritesDayFirst)
        return dayFirst ? (year, numbers[1], numbers[0]) : (year, numbers[0], numbers[1])
    }

    private var localeWritesDayFirst: Bool {
        let format = DateFormatter.dateFormat(fromTemplate: "dM", options: 0, locale: calendar.locale ?? .current) ?? "d/M"
        guard let dayIndex = format.firstIndex(of: "d"), let monthIndex = format.firstIndex(of: "M") else { return true }
        return dayIndex < monthIndex
    }

    // MARK: - Ranges

    private func day(offsetFromToday offset: Int, context: Context) -> DatePhraseRange? {
        guard let date = calendar.date(byAdding: .day, value: offset, to: context.today) else { return nil }
        return wholeDay(containing: date)
    }

    private func dayRange(year: Int, month: Int, day: Int) -> DatePhraseRange? {
        guard (1...12).contains(month), (1...31).contains(day),
              let start = calendar.date(from: DateComponents(year: year, month: month, day: day)),
              calendar.component(.month, from: start) == month,
              calendar.component(.day, from: start) == day
        else { return nil }
        return wholeDay(containing: start)
    }

    /// From the day's first instant to the next day's. Where a zone skips
    /// midnight the day starts at 01:00, so the end is taken as the start of
    /// the next day, not as start plus one day.
    private func wholeDay(containing date: Date) -> DatePhraseRange? {
        let start = calendar.startOfDay(for: date)
        guard let nextDay = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
        return makeRange(start: start, end: calendar.startOfDay(for: nextDay), granularity: .day)
    }

    /// From the month's first instant to the next month's, both taken as
    /// the start of their day like `wholeDay`, so a zone that skips the
    /// midnight of the 1st does not shift either end.
    private func monthRange(year: Int, month: Int) -> DatePhraseRange? {
        guard (1...12).contains(month),
              let start = startOfDay(year: year, month: month, day: 1),
              let end = startOfDay(year: month == 12 ? year + 1 : year, month: month == 12 ? 1 : month + 1, day: 1)
        else { return nil }
        return makeRange(start: start, end: end, granularity: .month)
    }

    private func shifted(_ range: DatePhraseRange, by component: Calendar.Component, value: Int) -> DatePhraseRange? {
        guard let start = calendar.date(byAdding: component, value: value, to: range.start),
              let end = calendar.date(byAdding: component, value: value, to: range.end)
        else { return nil }
        return makeRange(start: start, end: end, granularity: range.granularity)
    }

    private func makeRange(start: Date, end: Date, granularity: DatePhraseRange.Granularity) -> DatePhraseRange {
        DatePhraseRange(
            start: start,
            end: end,
            granularity: granularity,
            firstDay: ConnectorMetadataDate.dayString(start, timeZone: calendar.timeZone),
            lastDay: ConnectorMetadataDate.dayString(end.addingTimeInterval(-1), timeZone: calendar.timeZone)
        )
    }

    // MARK: - Words

    private static let modifierSteps: [String: Int] = ["this": 0, "next": 1, "last": -1]

    private static let fullWeekdayNames: Set<String> = [
        "sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday",
    ]

    /// Calendar weekday numbers: 1 is Sunday.
    private static let weekdayNumbers: [String: Int] = [
        "sunday": 1, "sun": 1,
        "monday": 2, "mon": 2,
        "tuesday": 3, "tue": 3, "tues": 3,
        "wednesday": 4, "wed": 4, "weds": 4,
        "thursday": 5, "thu": 5, "thur": 5, "thurs": 5,
        "friday": 6, "fri": 6,
        "saturday": 7, "sat": 7,
    ]

    /// Month names that are rarely anything else.
    private static let plainMonthNames: Set<String> = [
        "january", "february", "july", "september", "october", "november", "december",
    ]

    /// Month names that are also given names.
    private static let nameMonthNames: Set<String> = ["april", "june", "august"]

    /// Month names that are also verbs: "May 5 people join?", "march 5 miles".
    private static let verbMonthNames: Set<String> = ["may", "march"]

    /// Words a possessive "'s" leaves a date: "today's", "last week's", "Friday's".
    private static let possessiveDateWords: Set<String> = [
        "today", "tonight", "tomorrow", "yesterday", "week", "month", "year",
        "sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday",
    ]

    private static let monthNumbers: [String: Int] = [
        "january": 1, "jan": 1,
        "february": 2, "feb": 2,
        "march": 3, "mar": 3,
        "april": 4, "apr": 4,
        "may": 5,
        "june": 6, "jun": 6,
        "july": 7, "jul": 7,
        "august": 8, "aug": 8,
        "september": 9, "sep": 9, "sept": 9,
        "october": 10, "oct": 10,
        "november": 11, "nov": 11,
        "december": 12, "dec": 12,
    ]

    private static func weekday(named name: String) -> Int? { weekdayNumbers[name] }
    private static func month(named name: String) -> Int? { monthNumbers[name] }

    /// A four-digit year from 1900 to 2199.
    private static func year(_ word: String) -> Int? {
        guard word.count == 4, word.allSatisfy(\.isASCIIDigit), let year = Int(word), (1_900...2_199).contains(year) else {
            return nil
        }
        return year
    }

    /// `24`, `24th`, `1st`, `2nd`, `3rd`.
    private static func dayNumber(_ word: String) -> Int? {
        let digits = word.prefix { $0.isASCIIDigit }
        let suffix = word.dropFirst(digits.count)
        guard (1...2).contains(digits.count), ["", "st", "nd", "rd", "th"].contains(suffix),
              let day = Int(digits), (1...31).contains(day)
        else { return nil }
        return day
    }

    private struct Token {
        let text: String
        let range: Range<String.Index>
    }

    /// Words of `text`, lowercased and without diacritics. Letters and digits
    /// form words; `/`, `-` and `.` stay inside one ("2026-12-24") but not at
    /// its ends, so "Friday?" is "friday". An apostrophe stays inside a word,
    /// so "Jan's" is not "jan"; only `possessiveDateWords` lose their "'s".
    private static func tokens(in text: String) -> [Token] {
        let inner: Set<Character> = ["/", "-", ".", "'", "\u{2019}"]
        var tokens: [Token] = []
        var index = text.startIndex
        while index < text.endIndex {
            guard text[index].isLetter || text[index].isNumber else {
                index = text.index(after: index)
                continue
            }
            var end = index
            while end < text.endIndex, text[end].isLetter || text[end].isNumber || inner.contains(text[end]) {
                end = text.index(after: end)
            }
            var trimmedEnd = end
            while trimmedEnd > index, inner.contains(text[text.index(before: trimmedEnd)]) {
                trimmedEnd = text.index(before: trimmedEnd)
            }
            let range = index..<trimmedEnd
            var word = String(text[range]).folding(options: .diacriticInsensitive, locale: nil).lowercased()
                .replacingOccurrences(of: "\u{2019}", with: "'")
            if word.hasSuffix("'s"), possessiveDateWords.contains(String(word.dropLast(2))) {
                word = String(word.dropLast(2))
            }
            tokens.append(Token(text: word, range: range))
            index = end
        }
        return tokens
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
