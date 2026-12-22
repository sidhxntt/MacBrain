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

    let start: Date
    let end: Date
    let granularity: Granularity
    /// The first local day covered, `yyyy-MM-dd` in the resolver's time zone.
    let firstDay: String
    /// The last local day covered, `yyyy-MM-dd` in the resolver's time zone.
    let lastDay: String

    var interval: DateInterval { DateInterval(start: start, end: end) }
    var startInstant: String { ConnectorMetadataDate.instantString(start) }
    var endInstant: String { ConnectorMetadataDate.instantString(end) }

    func contains(_ date: Date) -> Bool { date >= start && date < end }
}

/// A date phrase found in a question.
struct DatePhraseMatch: Equatable, Sendable {
    let range: DatePhraseRange
    /// The words of the question that named the range, as written.
    let phrase: String
    /// Where those words are in the question.
    let phraseRange: Range<String.Index>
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
///   "the day before yesterday";
/// - "this/next/last week", "month" and "year". Weeks start on the calendar's
///   `firstWeekday`, which follows the user's region;
/// - weekday names: a bare one ("Friday", "on Friday") is its next occurrence,
///   or its latest one with `.past`, and today when today is that day;
///   "last Friday" is the latest one before today; "this Friday" and
///   "next Friday" are the Friday of this and of next calendar week;
/// - month names, with a year ("March 2025") or without one, when the year is
///   inferred from the preference; "this/next/last March";
/// - dates: "24 December", "December 24th, 2026", "the 24th of December",
///   "2026-12-24", and numeric dates such as "24/12/2026", read day-first or
///   month-first as the calendar's locale writes dates;
/// - a year after "in" or "during": "in 2025";
/// - "between X and Y" and "from X to/until/through Y", from the start of X
///   to the end of Y. A Y that would fall before X ("between Friday and
///   Monday") moves to its next occurrence after X.
///
/// Some words are also ordinary words ("may", "sat", "mar"). When scanning
/// a question, a month abbreviation, "May", "March" and a weekday
/// abbreviation count as a date only with a cue: "on", "in", "during",
/// "this/next/last", a day number or a year.
///
/// Month and weekday names are English, and dates are Gregorian whatever
/// calendar the user displays, like the ISO dates in connector metadata.
struct DatePhraseResolver: Sendable {
    private let calendar: Calendar
    private let now: @Sendable () -> Date

    init(
        now: @escaping @Sendable () -> Date = { .now },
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

    /// The range `phrase` names when the whole phrase is a date phrase, or nil.
    func resolve(_ phrase: String, preferring preference: DatePhrasePreference = .upcoming) -> DatePhraseRange? {
        let tokens = Self.tokens(in: phrase).map(\.text)
        let context = Context(today: calendar.startOfDay(for: now()), preference: preference, requiresCue: false)
        return resolve(tokens[...], context: context)?.range
    }

    /// The first date phrase in `text`, the longest one where several start
    /// at the same word.
    func firstMatch(in text: String, preferring preference: DatePhrasePreference = .upcoming) -> DatePhraseMatch? {
        let tokens = Self.tokens(in: text)
        let words = tokens.map(\.text)
        let context = Context(today: calendar.startOfDay(for: now()), preference: preference, requiresCue: true)
        for start in words.indices {
            let longest = min(words.count - start, words[start] == "between" || words[start] == "from" ? 15 : 7)
            guard longest > 0 else { continue }
            for length in stride(from: longest, through: 1, by: -1) {
                let slice = words[start..<(start + length)]
                // A phrase never starts with "of" or ends on a filler word.
                guard slice.first != "of", let last = slice.last, !Self.fillers.contains(last) else { continue }
                guard let resolved = resolve(slice, context: context) else { continue }
                let range = tokens[start].range.lowerBound..<tokens[start + length - 1].range.upperBound
                return DatePhraseMatch(range: resolved.range, phrase: String(text[range]), phraseRange: range)
            }
        }
        return nil
    }

    // MARK: - Grammar

    private struct Context {
        let today: Date
        let preference: DatePhrasePreference
        /// Scanning a question: ambiguous words need a cue to count as dates.
        let requiresCue: Bool
    }

    private struct Resolved {
        let range: DatePhraseRange
        /// The period after which the same phrase names the next occurrence,
        /// for a phrase whose week or year was inferred.
        let recurrence: Calendar.Component?
    }

    private static let prefixes: Set<String> = ["on", "in", "during"]
    private static let fillers: Set<String> = ["the", "of"]

    private func resolve(_ words: ArraySlice<String>, context: Context) -> Resolved? {
        guard let first = words.first else { return nil }
        if first == "between" { return span(words.dropFirst(), separators: ["and"], context: context) }
        if first == "from" {
            return span(words.dropFirst(), separators: ["to", "until", "till", "through", "thru"], context: context)
        }

        var remaining = words
        var hasCue = false
        if Self.prefixes.contains(first), remaining.count > 1 {
            remaining = remaining.dropFirst()
            hasCue = true
        }
        let core = Array(remaining.filter { !Self.fillers.contains($0) })
        guard !core.isEmpty else { return nil }
        return relativeDay(core, context: context)
            ?? relativePeriod(core, context: context)
            ?? weekday(core, hasCue: hasCue, context: context)
            ?? month(core, hasCue: hasCue, context: context)
            ?? calendarDate(core, hasCue: hasCue, context: context)
            ?? year(core, hasCue: hasCue, context: context)
    }

    private func span(_ words: ArraySlice<String>, separators: Set<String>, context scanning: Context) -> Resolved? {
        // "between" is itself the cue: "between Mon and Fri" names dates.
        let context = Context(today: scanning.today, preference: scanning.preference, requiresCue: false)
        for index in words.indices where separators.contains(words[index]) {
            let left = words[words.startIndex..<index]
            let right = words[(index + 1)...]
            guard !left.isEmpty, !right.isEmpty,
                  let resolvedFrom = resolve(left, context: context),
                  var to = resolve(right, context: context)
            else { continue }
            var from = resolvedFrom
            if to.range.end <= from.range.start {
                // An inferred occurrence moves: with `.past` the start goes
                // back to an earlier one, otherwise the end goes forward.
                if context.preference == .past, let recurrence = from.recurrence {
                    for _ in 0..<2 where to.range.end <= from.range.start {
                        guard let earlier = shifted(from.range, by: recurrence, value: -1) else { break }
                        from = Resolved(range: earlier, recurrence: recurrence)
                    }
                } else if let recurrence = to.recurrence {
                    for _ in 0..<2 where to.range.end <= from.range.start {
                        guard let later = shifted(to.range, by: recurrence, value: 1) else { break }
                        to = Resolved(range: later, recurrence: recurrence)
                    }
                }
            }
            let start = min(from.range.start, to.range.start)
            let end = max(from.range.end, to.range.end)
            return Resolved(range: makeRange(start: start, end: end, granularity: .span), recurrence: nil)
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
        return day(offsetFromToday: offset, context: context).map { Resolved(range: $0, recurrence: nil) }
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
        return Resolved(range: makeRange(start: period.start, end: period.end, granularity: granularity), recurrence: nil)
    }

    private func weekday(_ words: [String], hasCue: Bool, context: Context) -> Resolved? {
        let modifier = words.count == 2 ? words[0] : nil
        guard words.count <= 2, let name = words.last, let target = Self.weekday(named: name) else { return nil }
        if let modifier, Self.modifierSteps[modifier] == nil { return nil }
        if context.requiresCue, !hasCue, modifier == nil, !Self.fullWeekdayNames.contains(name) { return nil }

        let todayWeekday = calendar.component(.weekday, from: context.today)
        let offset: Int
        switch modifier {
        case nil:
            offset = context.preference == .upcoming
                ? (target - todayWeekday + 7) % 7
                : -((todayWeekday - target + 7) % 7)
        case "last":
            let back = (todayWeekday - target + 7) % 7
            offset = -(back == 0 ? 7 : back)
        default:
            // "this" and "next": that day of this or of next calendar week.
            guard let weekStart = calendar.dateInterval(of: .weekOfYear, for: context.today)?.start else { return nil }
            let weekOffset = modifier == "next" ? 7 : 0
            let dayInWeek = (target - calendar.firstWeekday + 7) % 7
            let daysToWeekStart = calendar.dateComponents([.day], from: context.today, to: weekStart).day ?? 0
            offset = daysToWeekStart + weekOffset + dayInWeek
        }
        return day(offsetFromToday: offset, context: context)
            .map { Resolved(range: $0, recurrence: modifier == nil ? .weekOfYear : nil) }
    }

    private func month(_ words: [String], hasCue: Bool, context: Context) -> Resolved? {
        guard (1...2).contains(words.count) else { return nil }
        let currentYear = calendar.component(.year, from: context.today)
        let currentMonth = calendar.component(.month, from: context.today)

        if words.count == 2, let month = Self.month(named: words[0]), let year = Self.year(words[1]) {
            return monthRange(year: year, month: month).map { Resolved(range: $0, recurrence: nil) }
        }
        let modifier = words.count == 2 ? words[0] : nil
        guard let name = words.last, let month = Self.month(named: name) else { return nil }
        if let modifier, Self.modifierSteps[modifier] == nil { return nil }
        if context.requiresCue, !hasCue, modifier == nil, !Self.unambiguousMonthNames.contains(name) { return nil }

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
        return monthRange(year: year, month: month)
            .map { Resolved(range: $0, recurrence: modifier == nil ? .year : nil) }
    }

    private func calendarDate(_ words: [String], hasCue: Bool, context: Context) -> Resolved? {
        var year: Int?
        let month: Int
        let day: Int
        switch words.count {
        case 1:
            guard let numeric = numericDate(words[0]) else { return nil }
            // "3/4" in a question is as likely a fraction as a date.
            if numeric.year == nil, context.requiresCue, !hasCue { return nil }
            (year, month, day) = numeric
        case 2, 3:
            if words.count == 3 {
                guard let explicitYear = Self.year(words[2]) else { return nil }
                year = explicitYear
            }
            if let parsedDay = Self.dayNumber(words[0]), let parsedMonth = Self.month(named: words[1]) {
                (day, month) = (parsedDay, parsedMonth)
            } else if let parsedMonth = Self.month(named: words[0]), let parsedDay = Self.dayNumber(words[1]) {
                (day, month) = (parsedDay, parsedMonth)
            } else {
                return nil
            }
        default:
            return nil
        }

        if let year {
            return dayRange(year: year, month: month, day: day).map { Resolved(range: $0, recurrence: nil) }
        }
        // The nearest year with that day on the preferred side of today;
        // 29 February can be up to eight years away.
        let currentYear = calendar.component(.year, from: context.today)
        for distance in 0...8 {
            switch context.preference {
            case .upcoming:
                if let range = dayRange(year: currentYear + distance, month: month, day: day), range.end > context.today {
                    return Resolved(range: range, recurrence: .year)
                }
            case .past:
                if let range = dayRange(year: currentYear - distance, month: month, day: day), range.start <= context.today {
                    return Resolved(range: range, recurrence: .year)
                }
            }
        }
        return nil
    }

    /// A bare number is too often not a year, so a question needs "in 2025".
    private func year(_ words: [String], hasCue: Bool, context: Context) -> Resolved? {
        guard words.count == 1, hasCue || !context.requiresCue, let year = Self.year(words[0]),
              let start = calendar.date(from: DateComponents(year: year, month: 1, day: 1)),
              let end = calendar.date(byAdding: .year, value: 1, to: start)
        else { return nil }
        return Resolved(range: makeRange(start: start, end: end, granularity: .year), recurrence: nil)
    }

    /// `2026-12-24`, or a numeric date in the locale's order: `24/12/2026`,
    /// `24.12.26`, `12/24` (month-first locale). Without a year, nil year.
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
        // ISO is the only form written with "-"; "12-24" is not a date, and
        // "1.5" is a number.
        guard separator != "-", separator == "/" || parts.count == 3 else { return nil }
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
        let start = calendar.startOfDay(for: date)
        guard let end = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
        return makeRange(start: start, end: end, granularity: .day)
    }

    private func dayRange(year: Int, month: Int, day: Int) -> DatePhraseRange? {
        guard (1...12).contains(month), (1...31).contains(day),
              let start = calendar.date(from: DateComponents(year: year, month: month, day: day)),
              calendar.component(.month, from: start) == month,
              calendar.component(.day, from: start) == day
        else { return nil }
        let dayStart = calendar.startOfDay(for: start)
        guard let end = calendar.date(byAdding: .day, value: 1, to: dayStart) else { return nil }
        return makeRange(start: dayStart, end: end, granularity: .day)
    }

    private func monthRange(year: Int, month: Int) -> DatePhraseRange? {
        guard let start = calendar.date(from: DateComponents(year: year, month: month, day: 1)),
              let end = calendar.date(byAdding: .month, value: 1, to: start)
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

    private static let unambiguousMonthNames: Set<String> = [
        "january", "february", "april", "june", "july", "august",
        "september", "october", "november", "december",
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
    /// its ends, so "Friday?" is "friday".
    private static func tokens(in text: String) -> [Token] {
        var tokens: [Token] = []
        var index = text.startIndex
        while index < text.endIndex {
            guard text[index].isLetter || text[index].isNumber else {
                index = text.index(after: index)
                continue
            }
            var end = index
            while end < text.endIndex, text[end].isLetter || text[end].isNumber || "/-.".contains(text[end]) {
                end = text.index(after: end)
            }
            var trimmedEnd = end
            while trimmedEnd > index, "/-.".contains(text[text.index(before: trimmedEnd)]) {
                trimmedEnd = text.index(before: trimmedEnd)
            }
            let range = index..<trimmedEnd
            let word = String(text[range]).folding(options: .diacriticInsensitive, locale: nil).lowercased()
            tokens.append(Token(text: word, range: range))
            index = end
        }
        return tokens
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
