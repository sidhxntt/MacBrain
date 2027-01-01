import Foundation

/// Tells "pass: Blue7Lamp" from "boarding pass: 2 people". Unlike
/// `password:`, the labels `pass:` and `pw:` are ordinary words as well, so
/// what follows one counts as a password only when it looks like one, or when
/// the text before it is about signing in.
enum ShortPasswordLabel {
    static func passNamesPassword(_ value: String, before: Substring) -> Bool {
        if let word = adjacentWord(in: before), otherPasses.contains(word) { return false }
        return matches(signIn, String(before)) || looksMadeUp(value)
    }

    static func pwNamesPassword(_ value: String, before: Substring) -> Bool {
        // "£450 pw: bills included", "Rent pw: £450": per week.
        if let last = before.last(where: { !$0.isWhitespace }), last.isNumber || last.isCurrencySymbol { return false }
        if value.first?.isCurrencySymbol == true { return false }
        if let word = adjacentWord(in: before), weeklyAmounts.contains(word) { return false }
        // A PIN is digits alone.
        return value.allSatisfy(\.isNumber) || !matches(measure, value)
    }

    /// A value no sentence holds: letters with digits or with a symbol
    /// inside, that is no amount, date, version, address or test name.
    private static func looksMadeUp(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".:)]}>*!?"))
        guard value.contains(where: \.isLetter), !matches(measure, value), !matches(name, value) else { return false }
        return SecretRedactor.mixesLettersAndDigits(value) || value.contains { "!@#$%^*".contains($0) }
    }

    /// The word right before the label, on the same line.
    private static func adjacentWord(in before: Substring) -> String? {
        let end = before.reversed().drop { $0 == " " || $0 == "\t" || $0 == "-" || $0 == "_" }
        let word = String(end.prefix { $0.isLetter || $0.isNumber }.reversed()).lowercased()
        return word.isEmpty ? nil : word
    }

    private static func matches(_ expression: NSRegularExpression, _ text: String) -> Bool {
        expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func expression(_ pattern: String) -> NSRegularExpression {
        // Constants, each exercised by the tests.
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern)
    }

    /// A sign-in label with its value on this line or the one before
    /// ("Email: …"), one that joins the label ("wifi pass", "user/pass"),
    /// or a setting's prefix ("SMTP_PASS").
    private static let signIn: NSRegularExpression = {
        let label = #"(?:user(?:[ _-]?(?:name|id))?|log-?in|e-?mail|account|admin|wi-?fi|ssid|network|router|hotspot"#
            + #"|(?<!\b(?:booking|order|ticket|customer|tracking|reference|event|member|visitor)[ \t]{1,3})id)"#
        return expression(
            #"(?i:\b"# + label + #"\b["'*]*[ \t]*(?:[:=][^\n]*(?:\n[^\n]{0,20})?|[ \t/&-]*))$|[A-Z0-9]_$"#
        )
    }()

    /// "45%", "12:30pm", "10-minute", "14-Mar", "v2.1.0".
    private static let measure: NSRegularExpression = {
        let month = "(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*"
        let unit = "(?:%|x|[ap]m|st|nd|rd|th|[kmgt]?b|km|kg|cm|mm|m|h|hrs?|hours?|mins?|minutes?|days?|weeks?|months?|years?|people|kwh?|eur|usd|inr|gbp)"
        return expression(
            #"(?i)^(?:v?\d+(?:[.,:/-]\d+)*-?"# + unit + #"?|\d{1,2}[/-]?"# + month + #"(?:[/-]?\d{2,4})?|"# + month + #"[/-]?\d{1,4})$"#
        )
    }()

    /// A web address, or a test in a log ("PASS: TestSignIn2").
    private static let name = expression(#"^(?:https?://\S*|[Tt]est(?:_|[A-Z])\w*)$"#)

    /// Passes one holds, crosses or makes: none is a password.
    private static let otherPasses: Set<String> = [
        "boarding", "bus", "train", "metro", "rail", "ferry", "flight", "ski", "lift", "season", "day", "week", "weekend",
        "weekly", "month", "monthly", "annual", "year", "yearly", "museum", "park", "parking", "gate", "event", "festival",
        "concert", "travel", "toll", "visitor", "visitors", "hall", "mountain", "press", "gym", "entry", "exit",
        "first", "second", "third", "1st", "2nd", "3rd", "next", "last", "final", "another", "one", "two", "each", "per",
        "test", "tests", "render", "forward", "backward",
    ]
    private static let weeklyAmounts: Set<String> = ["rent", "price", "cost", "pay", "salary", "wage", "rate", "hours", "hrs", "amount"]
}
