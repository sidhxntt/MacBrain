import Foundation

/// The day a record's title gives in two places: "Dec errands, finish by the
/// 20th" is due on 20 December, though no date phrase says so.
///
/// Only when nothing else could be meant: the title names one month and one
/// ordinal day, and the ordinal stands as a day. "Dec report, 2nd draft"
/// names no day, nor does a title with two months or two ordinals.
enum TitleDay {
    static func day(in title: String) -> CitationSupportCheck.DayKey? {
        let words = title.matches(of: /[\p{L}\p{N}]+|[^\s\p{L}\p{N}]/).map { String($0.output) }
        var months = [(index: Int, month: Int)](), days = [(index: Int, day: Int)]()
        for (index, word) in words.enumerated() {
            if let month = month(word) { months.append((index, month)) }
            if let match = word.lowercased().wholeMatch(of: /(\d{1,2})(st|nd|rd|th)/), let day = Int(match.output.1) {
                days.append((index, day))
            }
        }
        guard months.count == 1, days.count == 1, let (monthIndex, month) = months.first, let (dayIndex, day) = days.first,
              day >= 1, day <= daysInMonth[month - 1], isADay(at: dayIndex, in: words) else { return nil }
        // "Dec 5 dinner, 22nd": the month has a day of its own.
        let besideMonth = [monthIndex - 1, monthIndex + 1].filter { words.indices.contains($0) && $0 != dayIndex }
        guard !besideMonth.contains(where: { Int(words[$0]).map { $0 <= 31 } ?? false }) else { return nil }
        return .init(month: month, day: day)
    }

    /// The ordinal ends the title or a part of it, or follows a word that
    /// leads up to a day ("by the 20th"): not "2nd draft" or "3rd floor".
    private static func isADay(at index: Int, in words: [String]) -> Bool {
        if index + 1 == words.count { return true }
        let next = words[index + 1].lowercased()
        if next.first.map({ !$0.isLetter && !$0.isNumber }) == true || ["deadline", "due"].contains(next) { return true }
        var before = index - 1
        if before >= 0, words[before].lowercased() == "the" { before -= 1 }
        guard before >= 0 else { return month(next) != nil }
        return month(next) != nil || month(words[before]) != nil
            || ["by", "before", "until", "till", "on", "due", "from", "deadline"].contains(words[before].lowercased())
    }

    /// A month written as one: "may" and "march" are words too.
    private static func month(_ word: String) -> Int? {
        let lowered = word.lowercased()
        guard lowered.count >= 3, !["may", "march", "mar"].contains(word) else { return nil }
        return months.firstIndex { $0 == lowered || String($0.prefix(3)) == lowered || ($0 == "september" && lowered == "sept") }
            .map { $0 + 1 }
    }

    private static let months = [
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november",
        "december",
    ]
    private static let daysInMonth = [31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
}
