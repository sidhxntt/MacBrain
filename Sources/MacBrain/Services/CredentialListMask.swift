import Foundation

/// Hides what a record titled as a store of credentials holds ("Passwords",
/// "API keys (work)", "Recovery codes"). `SecretRedactor` applies it on
/// top of its own rules wherever a record's text is taken into use.
///
/// The rule reads the record alone, never the question. In such a record it
/// masks the value of each short "label: value" line and each line that is
/// only a code. A value stays when its label names an ordinary fact (owner,
/// due, budget …) or when it is a date, a time or an amount, so work notes
/// about credentials still answer. Masking masked text changes nothing.
enum CredentialListMask {
    private static let mask = SecretRedactor.mask

    static func masked(_ text: String, title: String) -> String {
        guard isCredentialList(title) else { return text }
        guard isStore(title) else { return text.replacing(line) { SecretRedactor.maskingCodes(inLine: $0.output, title: title) } }
        // "Router:" with its value on the next line.
        var awaitsValue = false
        return text.replacing(line) { match in
            let line = match.output, words = line.split(whereSeparator: \.isWhitespace)
            let pair = pair(in: line)
            if awaitsValue, pair == nil, let word = words.last, words.count == 1 || (words.count == 2 && line.prefixMatch(of: bullet) != nil) {
                awaitsValue = false
                return isPlain(word) ? String(line) : line[..<word.startIndex] + mask
            }
            awaitsValue = pair.map { $0.value.isEmpty && !isFactLabel($0.label) } ?? false
            return maskedLine(line)
        }
    }

    /// Whether `title` names credentials in the plural or as a list.
    static func isCredentialList(_ title: String) -> Bool {
        isStore(title) || matches("\(codeNames)|\(codeListNames)", title)
    }

    private static func isStore(_ title: String) -> Bool { matches("\(storeNames)|\(listNames)", title) }

    private static func matches(_ pattern: String, _ title: String) -> Bool {
        title.range(of: "(?:\(pattern))(?![a-z])", options: [.regularExpression, .caseInsensitive]) != nil
    }

    static let pluralNames = "(?:\(storeNames)|\(codeNames))"
    /// Pins and secrets are other things too: "Enamel pins", "Chamber of
    /// Secrets".
    private static let storeNames = #"(?:passwords|passcodes|passphrases|credentials|logins|(?<!chamber of )secrets(?! (?:of|to|for|behind))"#
        + #"|(?<![a-z])(?<!\b(?:pinterest|enamel|lapel|bowling|safety|hair|rolling|map|push|drawing|connector|gpio)[ _-])pins(?![ _-](?:and needles|order))"#
        + #"|(?:api|access|private|secret|ssh|encryption|recovery|licen[cs]e)[ _-]?keys|(?:api|access|auth|bearer|refresh)[ _-]?tokens"#
        + #"|(?:recovery|security|backup|login|verification|access|door|gate|pin|2fa|otp)[ _-]?codes)"#
    private static let listNames = #"(?:pass(?:word|code|phrase)|(?<![a-z])pin|log-?in|credential|(?:api|access)[ _-]?key|(?:recovery|security|backup)[ _-]?code)"#
        + #"[ _-]?(?:list|sheet|book|vault|details|info)"#
    /// Titles that also stand over ordinary notes ("Password notes", a "Pin
    /// code list" of postal codes): only codes are hidden there.
    private static let codeNames = #"(?<![a-z])(?:pass[ _-]codes|pin[ _-]?numbers)"#
    private static let codeListNames = #"(?<![a-z])(?:pass[ _-]?(?:word|code)|pin[ _-]?(?:code|number)|(?:access|door|gate)[ _-]?code)[ _-]?(?:lists?|sheet|book|details|info|notes)"#

    // MARK: One line

    private static func maskedLine(_ line: Substring) -> String {
        // "Router: a, bank: b" is two pairs.
        parts(of: line, after: pairBreak).map { part in
            guard let (label, value) = pair(in: part) else {
                return parts(of: part, after: clauseEnd).map(maskedClause).joined()
            }
            return value.isEmpty || keeps(value, label: label) ? String(part) : part[..<value.startIndex] + maskedValue(value)
        }.joined()
    }

    static func parts(of text: Substring, after end: Regex<Substring>) -> [Substring] {
        var parts = [Substring](), start = text.startIndex
        for end in text.matches(of: end).map(\.range.upperBound) {
            parts.append(text[start..<end])
            start = end
        }
        return parts + [text[start...]]
    }

    /// Hides a code on its own, or after a short name: "Gate 7731" is a pair
    /// without its colon.
    private static func maskedClause(_ clause: Substring) -> String {
        let content = withoutBullet(clause)
        let words = words(content)
        let name = isCode(content) ? [] : words.prefix { !isCode($0) && $0.contains(where: \.isLetter) }
        guard name.count < words.count, name.count <= 3, let last = words.last else { return String(clause) }
        let code = content[words[name.count].startIndex..<last.endIndex]
        if !isCode(code) || isPlain(content[..<last.endIndex]) || code.wholeMatch(of: year) != nil
            || name.last.map({ isPlain($0) || isFactLabel($0) }) == true { return String(clause) }
        return clause[..<code.startIndex] + mask + clause[code.endIndex...]
    }

    private static func words(_ text: Substring) -> [Substring] {
        text.split { $0.isWhitespace || ",;(".contains($0) }
    }

    static func withoutBullet(_ line: Substring) -> Substring {
        line[(line.prefixMatch(of: bullet)?.range.upperBound ?? line.startIndex)...]
    }

    /// The label and the value around the first separator that has a word
    /// before it.
    static func pair(in line: Substring) -> (label: Substring, value: Substring)? {
        let start = line.prefixMatch(of: bullet)?.range.upperBound ?? line.startIndex
        // Looked for from the first letter on, so a long rule ("=====") is
        // read once and not again for each of its characters.
        guard let letter = line[start...].firstIndex(where: \.isLetter),
              let separator = line[letter...].firstMatch(of: separator)?.range else { return nil }
        return (line[start..<separator.lowerBound], line[separator.upperBound...])
    }

    private static func keeps(_ value: Substring, label: Substring) -> Bool {
        if isFactLabel(label) {
            // A number too short to call is the PIN of the phone.
            return label.firstMatch(of: /phone|mobile/.ignoresCase()) == nil || !isCode(value) || value.filter(\.isNumber).count >= 7
        }
        // "Email: marigold" is the password of the account.
        if value.wholeMatch(of: /[^\s@]+@[^\s@]+\.[a-z]+\s*/.ignoresCase()) != nil, label.firstMatch(of: /mail/.ignoresCase()) != nil { return true }
        return isPlain(value) || (isPlain(firstClause(of: value)) && !holdsCode(value))
    }

    /// A value that is short or holds a code is hidden whole. Of any other,
    /// only its first clause if that is short: the rest is a remark.
    private static func maskedValue(_ value: Substring) -> String {
        let clause = words(firstClause(of: value))
        let hidden = words(value).count <= 5 || isCode(value) || holdsCode(value) ? words(value) : clause.count <= 5 ? clause : []
        return hidden.last.map { mask + value[$0.endIndex...] } ?? String(value)
    }

    private static func firstClause(of value: Substring) -> Substring {
        value[..<(value.firstMatch(of: clauseEnd)?.range.lowerBound ?? value.endIndex)]
    }

    /// Whether a clause of `value` is a code, or a word of one that is not
    /// just a date, a time or an amount. A year alone is no code.
    private static func holdsCode(_ value: Substring) -> Bool {
        parts(of: value, after: clauseEnd).contains { part in
            guard let last = words(part).last else { return false }
            let clause = part[..<last.endIndex]
            return !isPlain(clause) && (isCode(clause) || words(clause).contains { isCode($0) && $0.wholeMatch(of: year) == nil })
        }
    }

    /// Whether `label` names an ordinary fact by its main word: "Project
    /// owner", "Date of rollout", "Approved by", not "Team password".
    static func isFactLabel(_ label: Substring) -> Bool {
        let bare = label.lowercased().replacing(/\([^)]*\)/, with: "")
        let words = bare.split { !$0.isLetter }.map(String.init)
        if words.count > 1, words.last == "by" { return true }
        let name = words.first.map { [$0] + words.dropFirst().prefix { !["of", "for", "in", "on", "to", "from", "with", "at"].contains($0) } }
        return name?.last.map(factLabels.contains) ?? false
    }

    private static let factLabels: Set<String> = [
        "owner", "owners", "lead", "leads", "leader", "manager", "reviewer", "reviewers", "approver", "assignee", "assigned", "author",
        "contact", "host", "username", "status", "progress", "stage", "phase", "priority", "due", "deadline", "date", "day", "time",
        "start", "end", "expiry", "milestone", "budget", "amount", "cost", "price", "total", "fee", "phone", "mobile", "link", "url",
        "website", "address", "location", "venue", "tool", "tools", "team", "version", "goal", "scope", "decision", "topic", "subject",
        "step", "steps", "task", "tasks", "title", "from", "to", "sent", "where", "with", "when", "who", "room", "place", "interviewer",
        "interviewers", "attendee", "attendees", "participants", "guests", "organizer", "agenda", "decisions", "duration", "vendor", "environment",
    ]

    // MARK: Values

    /// Whether every word of `text` is a code: it holds a digit or a symbol
    /// inside, or is in groups of one length ("abcd-efgh"). So is the
    /// recovery phrase of a wallet: twelve or more words of 3 to 8 letters.
    private static func isCode(_ text: Substring) -> Bool {
        let words = text.split(whereSeparator: \.isWhitespace)
        if text.wholeMatch(of: /[a-z]{4}(?: [a-z]{4}){3}|[A-Za-z]{3,8}(?:\s+[A-Za-z]{3,8}){11,23}/) != nil { return true }
        return text.filter { $0.isLetter || $0.isNumber }.count >= 4 && words.allSatisfy { word in
            guard word.prefixMatch(of: /https?:|[^\s@]+@[^\s@]+\.[a-z]+$/.ignoresCase()) == nil else { return false }
            let groups = word.split(separator: "-")
            return word.contains(where: \.isNumber) || word.contains(/\w[!@#$%^&*+=?]\w/)
                || (groups.count > 1 && groups[0].count >= 3 && groups.allSatisfy { $0.count == groups[0].count })
        }
    }

    /// Whether `text` is a date, a time or an amount and nothing else.
    static func isPlain(_ text: Substring) -> Bool {
        text.count <= 60 && text.range(of: "^\(plain)$", options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static let plain: String = {
        let month = #"(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|june?|july?|aug(?:ust)?|sept?(?:ember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\.?"#
        let day = #"(?:0?[1-9]|[12]\d|3[01])(?:st|nd|rd|th)?"#, currency = #"(?:rs\.?|inr|usd|eur|gbp|[₹$€£])"#
        let date = "(?:\(day)[ -])?\(month)(?:[ -]\(day)(?!\\d))?(?:,?[ -]\\d{4})?|\\d{4}[-/.][01]?\\d[-/.]\(day)|\(day)[-/.]\(day)[-/.](?:\\d\\d){1,2}|q[1-4](?: \\d{4})?"
        let time = #"[0-2]?\d[:.][0-5]\d(?: ?[ap]m)?|[01]?\d ?[ap]m|noon|midnight"#
        let amount = "\(currency) ?\\d[\\d,.]*(?: ?(?:k|m|lakhs?|crores?|million))?|\\d[\\d,.]* ?(?:\(currency)|rupees|dollars|euros|%|lakhs?|crores?)|\\d{1,3}(?:,\\d{2,3})+(?:\\.\\d+)?"
        let word = #"(?:mon|tues?|wed(?:nes)?|thu(?:rs)?|fri|sat(?:ur)?|sun)(?:day)?|today|tomorrow|to|at|on|by|from|until|till|of|every|next|and"#
        return "(?:\(date)|\(time)|\(amount)|\(word))(?:[ ,–-]{1,3}(?:\(date)|\(time)|\(amount)|\(word)))*[.]?"
    }()

    nonisolated(unsafe) private static let line = /[^\r\n\u{2028}\u{2029}]+/.matchingSemantics(.unicodeScalar)
    nonisolated(unsafe) private static let bullet = /(?:[\s>|]|[-*•·–—+](?=\s)|\*\*|\d{1,2}[.)]\s|\[[ xX]?\]\s)+/
    /// A colon inside a time or a web address separates nothing.
    nonisolated(unsafe) private static let separator = /(?::(?!\/\/|\d\d(?!\d))|[=|\t→]|->|\s[-–—]\s)[\s*]*/
    nonisolated(unsafe) private static let pairBreak = /[,;]\s+(?=[^,;:=]{1,40}[:=])/
    nonisolated(unsafe) private static let year = /(?:19|20)\d\d/
    nonisolated(unsafe) private static let clauseEnd = /[,;.]\s|\(|\s[-–—]\s/
}
