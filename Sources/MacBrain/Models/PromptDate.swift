import Foundation

/// A moment as the model prompt shows it: local to one time zone, Gregorian,
/// English and 24-hour, so the wording never varies with the user's locale.
struct PromptDate: Sendable, Equatable {
    /// `2026-12-21`
    let isoDate: String
    /// `Monday`
    let weekday: String
    /// `Monday, 21 December 2026`
    let longDate: String
    /// `14:05`
    let time: String
    /// `UTC+05:30`
    let utcOffset: String

    init(_ date: Date, timeZone: TimeZone) {
        let calendar = Self.calendar(in: timeZone)
        let parts = calendar.dateComponents(
            [.year, .month, .day, .weekday, .hour, .minute],
            from: date
        )
        let year = parts.year ?? 0
        let month = parts.month ?? 1
        let day = parts.day ?? 1
        isoDate = "\(Self.padded(year, to: 4))-\(Self.padded(month, to: 2))-\(Self.padded(day, to: 2))"
        weekday = Self.weekdays[((parts.weekday ?? 1) - 1) % Self.weekdays.count]
        longDate = "\(weekday), \(day) \(Self.months[(month - 1) % Self.months.count]) \(year)"
        time = "\(Self.padded(parts.hour ?? 0, to: 2)):\(Self.padded(parts.minute ?? 0, to: 2))"

        let offsetMinutes = timeZone.secondsFromGMT(for: date) / 60
        utcOffset = "UTC\(offsetMinutes < 0 ? "-" : "+")"
            + "\(Self.padded(abs(offsetMinutes) / 60, to: 2)):\(Self.padded(abs(offsetMinutes) % 60, to: 2))"
    }

    /// `2026-12-21 (Monday) 14:05`
    var dateAndTime: String { "\(isoDate) (\(weekday)) \(time)" }

    /// The same local time `days` calendar days later (earlier when negative).
    static func date(_ date: Date, addingDays days: Int, in timeZone: TimeZone) -> Date {
        calendar(in: timeZone).date(byAdding: .day, value: days, to: date) ?? date
    }

    private static func calendar(in timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    private static func padded(_ value: Int, to width: Int) -> String {
        let digits = String(value)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }

    private static let weekdays = [
        "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
    ]
    private static let months = [
        "January", "February", "March", "April", "May", "June", "July", "August",
        "September", "October", "November", "December",
    ]
}
