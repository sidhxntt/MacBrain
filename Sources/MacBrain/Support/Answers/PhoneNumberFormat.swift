import Foundation

/// Spaces an international number for reading ("+44 7700 900123").
enum PhoneNumberFormat {
    private static let twoDigitCodes: Set<String> = [
        "20", "27", "30", "31", "32", "33", "34", "36", "39", "40", "41", "43", "44", "45", "46", "47", "48", "49",
        "51", "52", "53", "54", "55", "56", "57", "58", "60", "61", "62", "63", "64", "65", "66",
        "81", "82", "84", "86", "90", "91", "92", "93", "94", "95", "98",
    ]

    /// The country calling code `digits` start with.
    static func callingCode(of digits: String) -> String {
        if let first = digits.first, first == "1" || first == "7" { return String(first) }
        let two = String(digits.prefix(2))
        return twoDigitCodes.contains(two) ? two : String(digits.prefix(3))
    }

    /// `text` spaced, or unchanged when it is not a `+` number.
    static func formatted(_ text: String) -> String {
        let digits = text.dropFirst()
        guard text.hasPrefix("+"), (8...15).contains(digits.count),
              digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return text }
        let code = callingCode(of: String(digits))
        let national = Array(digits.dropFirst(code.count))
        let sizes: [Int] = switch (code, national.count) {
        case ("91", 10): [5, 5]
        case ("44", 10): [4, 6]
        case (_, 10): [3, 3, 4]
        case (_, 8): [4, 4]
        default: groups(of: national.count)
        }
        var position = 0
        let parts = sizes.map { size -> String in
            defer { position += size }
            return String(national[position..<(position + size)])
        }
        return (["+\(code)"] + parts).joined(separator: " ")
    }

    /// Groups of three, the last of two to four.
    private static func groups(of count: Int) -> [Int] {
        var sizes: [Int] = []
        var left = count
        while left > 4 {
            sizes.append(3)
            left -= 3
        }
        if left > 0 { sizes.append(left) }
        return sizes
    }
}
