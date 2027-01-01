import Foundation

/// Contact names by phone number and email address, for showing a name where
/// a source stored only the number or address. Built from the user's own
/// connected Contacts, in memory; nothing indexed is changed by it.
struct ContactDirectory: Equatable, Sendable {
    struct Contact: Equatable, Sendable {
        let name: String
        var phones: [String] = []
        var emails: [String] = []
    }

    private struct Number: Equatable, Sendable {
        let digits: String
        let isInternational: Bool
        let name: String
    }

    static let empty = ContactDirectory(contacts: [])

    /// Fewest digits compared: shorter numbers (short codes, extensions)
    /// only match in full.
    private static let comparedDigits = 8

    private var namesByEmail: [String: Set<String>] = [:]
    private var numbersByEnding: [String: [Number]] = [:]

    init(contacts: [Contact]) {
        for contact in contacts {
            let name = contact.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard name.contains(where: \.isLetter) else { continue }
            for email in contact.emails where email.contains("@") {
                namesByEmail[Self.emailKey(email), default: []].insert(name)
            }
            for phone in contact.phones {
                guard let number = Self.number(phone, name: name) else { continue }
                numbersByEnding[Self.ending(number.digits), default: []].append(number)
            }
        }
    }

    /// The one contact `handle` belongs to. `nil` when there is none, or
    /// when contacts with different names share it: a wrong name is worse
    /// than a number.
    func name(for handle: String) -> String? {
        let names: Set<String>
        if handle.contains("@") {
            names = namesByEmail[Self.emailKey(handle)] ?? []
        } else if let number = Self.number(handle, name: "") {
            names = Set((numbersByEnding[Self.ending(number.digits)] ?? [])
                .filter { Self.isSameNumber($0, number) }.map(\.name))
        } else {
            names = []
        }
        return names.count == 1 ? names.first : nil
    }

    /// `text` with every number and address of a contact replaced by the
    /// name, and other international numbers spaced for reading.
    func replacingHandles(in text: String) -> String {
        var result = ""
        var position = text.startIndex
        for match in Self.handles.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { continue }
            let handle = String(text[range])
            result += text[position..<range.lowerBound]
            result += name(for: handle) ?? PhoneNumberFormat.formatted(handle)
            position = range.upperBound
        }
        return result + text[position...]
    }

    private static let handles = try! NSRegularExpression(
        pattern: #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9\-]+(?:\.[A-Za-z0-9\-]+)+|(?<![\w+@./\-])\+?\d{8,15}(?![\w@])"#
    )

    private static func emailKey(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func ending(_ digits: String) -> String { String(digits.suffix(comparedDigits)) }

    private static func number(_ text: String, name: String) -> Number? {
        guard !text.contains(where: \.isLetter) else { return nil }
        var digits = text.filter { $0.isASCII && $0.isNumber }
        var isInternational = text.trimmingCharacters(in: .whitespaces).hasPrefix("+")
        if !isInternational, digits.hasPrefix("00") {
            digits.removeFirst(2)
            isInternational = true
        } else if !isInternational, digits.hasPrefix("0") {
            digits.removeFirst()
        }
        guard digits.count >= 3 else { return nil }
        return Number(digits: digits, isInternational: isInternational, name: name)
    }

    /// The same digits, or one the other with its country code in front.
    private static func isSameNumber(_ lhs: Number, _ rhs: Number) -> Bool {
        if lhs.digits == rhs.digits { return true }
        guard !(lhs.isInternational && rhs.isInternational) else { return false }
        let (short, long) = lhs.digits.count < rhs.digits.count ? (lhs, rhs) : (rhs, lhs)
        guard !short.isInternational, short.digits.count >= comparedDigits,
              long.digits.hasSuffix(short.digits) else { return false }
        let prefix = String(long.digits.dropLast(short.digits.count))
        return PhoneNumberFormat.callingCode(of: long.digits) == prefix
    }
}
