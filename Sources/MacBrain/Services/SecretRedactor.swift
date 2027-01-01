import Foundation

/// Masks secrets in text taken from the user's sources, before it reaches a
/// prompt, a fallback, a preview or a cached answer.
///
/// Only high-confidence secrets: private key blocks, tokens in a provider's
/// own format, `password: value` pairs, one-time login codes, and codes after
/// a label such as "ATM PIN" or "door code" (`maskingLabelledCodes`). A number on
/// its own is never masked, whatever its length: amounts, dates, order IDs
/// and phone numbers are what people ask about. Masking masked text changes
/// nothing.
enum SecretRedactor {
    static let mask = "[hidden secret]"

    static let privateKeyHeaderPattern = #"-----BEGIN (?:[A-Z0-9]+ ){0,3}PRIVATE KEY(?: BLOCK)?-----"#

    /// A secret is also looked for in the text without its invisible
    /// characters: a zero-width space inside `password` hides the label from
    /// the rule, not from the reader. Text in which that finds nothing more
    /// keeps them.
    static func redact(_ text: String) -> String {
        guard text.utf8.count >= 6 else { return text }
        let masked = applyingRules(to: text)
        guard masked.utf8.contains(where: { $0 >= 0x80 }) else { return masked }
        let plain = withPlainSpaces(HiddenCharacters.removed(from: masked))
        guard plain.utf8.count != masked.utf8.count else { return masked }
        let maskedPlain = applyingRules(to: plain)
        return maskedPlain == plain ? masked : maskedPlain
    }

    /// `text` of a record titled `title`. A record titled as a store of
    /// credentials hides more: its bare values too (`CredentialListMask`).
    static func redact(_ text: String, recordTitle title: String) -> String {
        CredentialListMask.masked(redact(text), title: title)
    }

    /// The rules expect an ordinary space after a label; mail and notes
    /// often hold a no-break one.
    private static func withPlainSpaces(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
            !scalar.isASCII && scalar.properties.generalCategory == .spaceSeparator ? " " : scalar
        }))
    }

    private static func applyingRules(to text: String) -> String {
        var result = PrivateKeyMasker.redact(text)
        for rule in rules where rule.applies(to: result) {
            result = rule.redact(result)
        }
        return maskingLabelledCodes(in: result)
    }

    /// One pattern. The capture group `secret` is masked, or the whole match
    /// when the pattern has none.
    private struct Rule: @unchecked Sendable {
        /// Lowercased strings one of which the text must hold: a cheap test
        /// that spares most text the expression.
        let hints: [String]
        let expression: NSRegularExpression
        let hasGroup: Bool
        /// Whether a captured value reads as a secret, given the text right
        /// before the match.
        let isSecret: @Sendable (_ value: String, _ before: Substring) -> Bool

        /// How much of the text before a match `isSecret` sees.
        private static let contextCharacters = 120

        init(
            hints: [String],
            _ pattern: String,
            isSecret: @escaping @Sendable (_ value: String, _ before: Substring) -> Bool = { _, _ in true }
        ) {
            self.hints = hints
            // The patterns are constants, each exercised by the tests.
            // swiftlint:disable:next force_try
            expression = try! NSRegularExpression(pattern: pattern)
            hasGroup = pattern.contains("(?<secret>")
            self.isSecret = isSecret
        }

        func applies(to text: String) -> Bool {
            hints.contains { text.range(of: $0, options: .caseInsensitive) != nil }
        }

        func redact(_ text: String) -> String {
            var result = text
            let matches = expression.matches(in: text, range: NSRange(text.startIndex..., in: text))
            for match in matches.reversed() {
                let nsRange = hasGroup ? match.range(withName: "secret") : match.range
                guard let range = Range(nsRange, in: text), let whole = Range(match.range, in: text),
                      isSecret(String(text[range]), text[..<whole.lowerBound].suffix(Self.contextCharacters)),
                      let target = Range(nsRange, in: result) else { continue }
                result.replaceSubrange(target, with: SecretRedactor.mask)
            }
            return result
        }
    }

    /// A pattern that goes on after a run of unbounded length starts only
    /// where that run does (`(?<![…])`), so a long run is read once and not
    /// again from every place inside it. For the same reason no text may match
    /// one part of a pattern in two ways.
    private static let rules: [Rule] = [
        // The words of a wallet, over any number of lines.
        Rule(
            hints: ["phrase"],
            #"(?i)\b(?:recovery|back-?up|seed|secret|wallet|mnemonic)[ _-]phrase[*: \t]{0,4}\s{1,6}(?-i:(?<secret>(?:\d{1,2}[.):]?[ \t]{0,3})?[a-z]{3,8}+(?:[ \t,]{0,4}\s{1,3}(?:\d{1,2}[.):]?[ \t]{0,3})?[a-z]{3,8}+){11,23}+))"#,
            isSecret: { value, _ in value.range(of: #"\b(?:the|and|for|from|not|are|was|your)\b"#, options: .regularExpression) == nil }
        ),
        // "Wifi password: garden window silver": three plain words or more,
        // none of which belongs to a sentence. The next rule hides the first
        // word of anything else.
        Rule(
            hints: ["password", "passcode", "passphrase", "recovery key"],
            #"(?i)(?<![A-Za-z])(?:password|passcode|passphrase|recovery key)["'*]*[ \t]{0,3}[:=][ \t*]{0,4}["']?(?-i:(?<secret>[a-z]{2,20}+(?:[ \t]{1,3}[a-z]{2,20}+){2,11}+))(?=["'*]{0,3}[ \t]{0,3}(?:[\r\n,;.(|]|$))"#,
            isSecret: { value, _ in !value.split(whereSeparator: \.isWhitespace).contains { notPasswords.contains(String($0)) || sentenceWords.contains(String($0)) } }
        ),
        Rule(hints: ["akia", "asia"], #"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#),
        Rule(
            hints: ["ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "glpat-"],
            #"\b(?:gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{40,}|glpat-[A-Za-z0-9_-]{20,})"#
        ),
        // `sk-` also opens ordinary hyphenated names; a key mixes capitals
        // and digits.
        Rule(hints: ["sk-"], #"(?<![A-Za-z0-9_-])sk-(?=[A-Za-z0-9_-]*[0-9])(?=[A-Za-z0-9_-]*[A-Z])[A-Za-z0-9_-]{20,}"#),
        Rule(hints: ["sk_", "rk_", "whsec_"], #"\b(?:(?:sk|rk)_(?:live|test)_[A-Za-z0-9]{16,}|whsec_[A-Za-z0-9]{24,})"#),
        Rule(hints: ["xox", "xapp-"], #"\b(?:xox[abeoprs]-[A-Za-z0-9-]{10,}|xapp-[0-9]-[A-Za-z0-9-]{20,})"#),
        Rule(hints: ["hooks.slack.com"], #"hooks\.slack\.com/services/(?<secret>T[A-Z0-9]+/B[A-Z0-9]+/[A-Za-z0-9]{16,})"#),
        Rule(hints: ["aiza", "ya29.", "gocspx-"], #"\b(?:AIza[A-Za-z0-9_-]{35}|ya29\.[A-Za-z0-9_-]{20,}|GOCSPX-[A-Za-z0-9_-]{20,})"#),
        Rule(hints: ["npm_", "pypi-", "hf_", "sg."], #"\b(?:npm_[A-Za-z0-9]{36}|pypi-[A-Za-z0-9_-]{50,}|hf_[A-Za-z0-9]{30,}|SG\.[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{30,})"#),
        Rule(hints: ["eyj"], #"(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{16,}"#),
        // user:password@host
        Rule(hints: ["://"], #"(?<![A-Za-z0-9+.-])[a-z][a-z0-9+.-]*://[^\s/:@]+:(?<secret>[^\s/@]{3,})@"#),
        Rule(
            hints: ["password", "passwd", "passcode", "passphrase", "pwd"],
            #"(?i)(?<![A-Za-z])(?:password|passwd|passcode|passphrase|pwd)["'*]*[ \t]{0,3}[:=][ \t*]{0,4}["']?(?<secret>[^\s"',;]{4,})"#,
            isSecret: { value, _ in isPasswordValue(value) }
        ),
        // The short labels are ordinary words too (`ShortPasswordLabel`).
        Rule(
            hints: ["pass"],
            #"(?i)(?<![A-Za-z])pass["'*]*[ \t]{0,3}[:=][ \t*]{0,4}["']?(?<secret>[^\s"',;]{4,})"#,
            isSecret: { isPasswordValue($0) && ShortPasswordLabel.passNamesPassword($0, before: $1) }
        ),
        Rule(
            hints: ["pw"],
            #"(?i)(?<![A-Za-z])pw["'*]*[ \t]{0,3}[:=][ \t*]{0,4}["']?(?<secret>[^\s"',;]{4,})"#,
            isSecret: { isPasswordValue($0) && ShortPasswordLabel.pwNamesPassword($0, before: $1) }
        ),
        Rule(
            hints: ["password is", "passcode is", "passphrase is"],
            #"(?i)\b(?:password|passcode|passphrase) is[ \t]*(?::[ \t]*)?["']?(?<secret>[^\s"',;]{6,})"#,
            isSecret: { value, _ in isPasswordValue(value) && mixesLettersAndDigits(value) }
        ),
        Rule(
            hints: ["api", "secret", "token"],
            #"(?i)(?:api[ _-]?key|secret[ _-]?(?:access[ _-]?)?key|client[ _-]?secret|(?:access|auth|bearer|refresh)[ _-]?token)["'*]*[ \t]{0,3}[:=][ \t*]{0,4}["']?(?<secret>[^\s"',;]{12,})"#,
            isSecret: { value, _ in isPasswordValue(value) && mixesLettersAndDigits(value) }
        ),
        // "Your OTP is 482913", "verification code: 482-913", "code is:" and
        // the code on the next line.
        Rule(
            hints: codeHints,
            codeLabel + #"(?:[ \t]+(?:code|number|no\.?|pin)\b)?["'*]*[ \t]*(?:(?:\b(?:is|was|will be|hai)\b|[:=])(?:[ \t:*"'-]{0,4}|[ \t:*]{0,3}\s{1,6}(?!"# + year + "))"
                + #"|(?<=[ \t*-])-?[ \t*]{0,3}(?!"# + year + "))" + codeValue
        ),
        // "OTP for Rs 5000 at Store is 482913": one phrase that says what the
        // code is for. Another label right before the value ("… order ID:")
        // or the end of the clause means the value is not the code. Each step
        // of the phrase is atomic (`(?>…)`): "No.5" also reads as "N", "o",
        // ".", and trying both ways would double the time with every "No.".
        Rule(
            hints: codeHints,
            codeLabel + #"[ \t]+(?:for|to|at|on|towards|from|valid|sent|generated|requested)\b"#
                + #"(?:(?!\b(?:is|was|are|will|has|have|hai|share|call|enter|use)\b)(?>\b(?:Rs|No)\.|[^\n.,;:!?]|[.,](?=[A-Za-z0-9]))){0,80}?"#
                + #"(?:(?<!\b(?:"# + numberLabel + #")[ \t.#]{0,3})\b(?:is|hai|will be)\b"#
                + #"|(?<!\b(?:"# + numberLabel + "|" + itemLabel + #"|code|at|on|by|till|until|before|after|within)[ \t.#)]{0,3}):)"#
                + #"[ \t:*-]{0,4}"# + codeValue
        ),
        // "482913 is your verification code", "use 482913 as OTP",
        // "482913 is your Test Store OTP"
        Rule(
            hints: codeHints,
            #"(?i)(?<!\b(?:"# + numberLabel + "|" + itemLabel + #")[ \t.:#]{0,3})(?<![₹$€£][ \t]{0,2})"# + codeValue
                + #"[ \t]+(?:(?:(?:is|as)[ \t]+(?:your|ur|my|aapka|apka)|aapka|apka)(?:[ \t]+(?!(?:"# + numberLabel
                + #"|and|or|but|if|when|with|without|no|not|we|you|to|for|of|in|by|that|needs|needing)\b)[A-Za-z][A-Za-z.&'-]*){0,3}"#
                + #"|(?:is|as)(?:[ \t]+(?:the|an?))?(?:[ \t]+(?:secret|new))?)[ \t]+"# + codeLabel
                + #"(?![ \t]+(?:limit|count|requests?|attempts?|users?|reference|ref|id)\b)"#
        ),
        // "4821 is the door code"
        Rule(
            hints: ["pin", "code"],
            #"(?i)(?<!\b(?:"# + numberLabel + "|" + itemLabel + #")[ \t.:#]{0,3})(?<![\w.,/₹$€£+-])(?!"# + year + #")(?<secret>\d{4,8})[ \t]{1,3}(?:is|was)[ \t]{1,3}"#
                + #"(?:the|my|our|your)[ \t]{1,3}(?:[\w'’-]{1,20}[ \t]{1,3}){0,2}?(?:"# + owners + "[ _-]pin|" + ownCodeLabel + #")\b(?![ \t]+[a-z]|-)"#
        ),
    ]

    /// The patterns, for the test that counts their steps.
    static var expressions: [NSRegularExpression] { rules.map(\.expression) + [label] }

    private static let codeHints = ["otp", "one-time", "one time", "code"]
    /// What names a one-time code. "Confirmation code" does not: hotels,
    /// airlines and shops give that name to a booking reference.
    private static let codeLabel =
        #"(?i)\b(?:one[- ]time (?:password|passcode|pin|code)[ \t]*\(OTP\)|(?:OTP|one[- ]time (?:password|passcode|pin|code)|(?:verification|login|log-in|sign[- ]in|security|authentication|2FA) code)\b)"#
    /// What names some other number: a value right after one is not a code.
    private static let numberLabel =
        #"Rs|INR|USD|EUR|GBP|AED|amount|amt|total|due|balance|price|fare|fee|charges?|cost|limit|ref|reference|id|no|number|pnr|awb|room|gate|seat|flat|floor|unit|date|time|year"#
    /// What has a number of its own, and may also be what a code is for: "OTP
    /// for your order is 4821" gives the code, "order: 48291733" the order.
    private static let itemLabel =
        #"order|invoice|bill|booking|ticket|customer|call|phone|mobile|contact|helpline|toll[- ]free|flight|train|tracking"#
    private static let year = #"(?:19|20)\d\d\b"#
    /// Four to eight digits, or two groups of three, that are not part of an
    /// amount, a date, a time, a longer number or an identifier. `G-` is how
    /// Google writes its codes.
    private static let codeValue =
        #"(?:(?<![\w.,/₹$€£#+-])|(?<=\bG-))(?<secret>\d{3}[- ]\d{3}|\d{4,8})(?![\w/-]|[.,:]\d)"#

    static func mixesLettersAndDigits(_ value: String) -> Bool {
        value.contains(where: \.isLetter) && value.contains(where: \.isNumber)
    }

    /// False for what stands after `password:` when it is not a password: a
    /// form's own words, a placeholder, a type or an expression in code.
    @Sendable
    private static func isPasswordValue(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".)]}>*"))
        guard value.count >= 4, !value.hasPrefix("[hidden") else { return false }
        if value.hasPrefix("<") || value.hasPrefix("$") || value.hasPrefix("{") || value.hasPrefix("%") { return false }
        if Set(value).isSubset(of: Set("*•.xX-_")) { return false }
        if value.range(of: #"^[A-Za-z_][\w?!]*(?:[.(\[<]|::)"#, options: .regularExpression) != nil,
           value.contains(where: { "([<".contains($0) }) || value.hasPrefix("process.") || value.hasPrefix("os.") {
            return false
        }
        return !notPasswords.contains(value.lowercased())
    }

    private static let notPasswords: Set<String> = [
        "string", "string?", "securestring", "text", "varchar", "bool", "boolean", "true", "false", "null", "none",
        "undefined", "optional", "required", "hidden", "redacted", "changed", "expired", "expires", "incorrect",
        "invalid", "wrong", "correct", "reset", "forgot", "forgotten", "update", "updated", "same", "unknown",
        "missing", "empty", "blank", "please", "enter", "choose", "must", "your", "this", "that", "with", "will",
        "when", "what", "from", "none.", "stored", "saved", "check", "click", "here", "sent", "shared", "minimum",
        "call", "contact", "visit", "password", "yourpassword", "your_password", "your-password", "example", "placeholder", "ask", "minlength",
    ]

    /// What a few words after "Password:" hold when they are about it.
    private static let sentenceWords: Set<String> = [
        "the", "a", "an", "of", "and", "or", "it", "them", "is", "are", "was", "on", "in", "at", "to", "by", "for", "as", "via", "through", "under", "behind", "inside",
        "no", "not", "never", "only", "nothing", "see", "ask", "has", "have", "knows", "needs", "all", "any", "one", "every", "until", "after", "before",
        "written", "printed", "kept", "rotated", "characters", "letters", "digits", "words", "works", "now", "access", "account", "username", "user", "login",
    ]
}

extension RetrievalEvidence {
    /// The evidence as it may be shown or sent to the model. Its offsets
    /// still name the stored text.
    func maskingSecrets() -> RetrievalEvidence {
        RetrievalEvidence(
            citationID: citationID,
            chunkID: chunkID,
            sourceTitle: SecretRedactor.redact(sourceTitle),
            sourceType: sourceType,
            sourcePath: sourcePath,
            sourceDate: sourceDate,
            excerpt: SecretRedactor.redact(excerpt, recordTitle: sourceTitle),
            startOffset: startOffset,
            endOffset: endOffset,
            pageNumber: pageNumber,
            score: score,
            sourceURL: sourceURL,
            metadata: metadata.mapValues(SecretRedactor.redact),
            signals: signals
        )
    }
}
