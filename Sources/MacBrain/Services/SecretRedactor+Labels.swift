import Foundation

/// The part of `SecretRedactor` that reads labels of codes in any record:
/// "ATM PIN: 7731", "The door code is 4821", "PINs:" with a list under it.
///
/// Only values that look like codes are hidden here, and only in the layouts
/// below. Where a layout may as well be ordinary text (a plain word, six
/// digits after "PIN", a list of accounts), the text stays: masking is a
/// safety net, and `docs/privacy.md` says what it does not catch.
extension SecretRedactor {
    static func maskingLabelledCodes(in text: String) -> String {
        masking(labelledCodes(in: text).hidden, in: text[...])
    }

    /// `unitsRead` is how much text was read after labels, for the test that
    /// bounds it.
    static func labelledCodes(in text: String) -> (hidden: [Range<String.Index>], unitsRead: Int) {
        let hints = ["pass", "pwd", "pin", "puk", "code", "key", "comb"]
        guard hints.contains(where: { text.range(of: $0, options: .caseInsensitive) != nil }) else { return ([], 0) }
        var hidden = [Range<String.Index>](), end = text.startIndex, unitsRead = 0
        for match in label.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            // What was read as the value or the list of one label is not read
            // again for the next.
            guard let range = Range(match.range, in: text), range.lowerBound >= end,
                  let kind = Kind.allCases.first(where: { match.range(withName: $0.rawValue).location != NSNotFound }),
                  let link = Link.allCases.first(where: { match.range(withName: $0.rawValue).location != NSNotFound }),
                  let name = Range(match.range(withName: kind.rawValue), in: text) else { continue }
            let label = Label(
                kind: kind, link: link, isPlural: text[name].last?.lowercased() == "s",
                before: text[end..<range.lowerBound].suffix(60).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).last ?? "",
                purpose: Range(match.range(withName: "purpose"), in: text).map { text[$0] }
            )
            // "Pin numbers: 1200", "Pin 4821 on the map": pins of another kind.
            if kind == .pin, label.isPlural || link == .space, !text[name].hasPrefix("PIN") { continue }
            let rest = text[range.upperBound...]
            if link == .heading || rest.first?.isNewline != false {
                end = hideLines(under: label, in: rest, &hidden, &unitsRead)
            } else if label.isPlural {
                guard label.link == .colon || label.link == .verb else { continue }
                let line = rest.prefix { !$0.isNewline }
                hidden += codes(inEntriesOf: line, kind, needsName: kind == .password).ranges
                unitsRead += line.utf16.count
                end = line.endIndex
            } else {
                let value = rest.prefix(120).prefix { !$0.isNewline }
                unitsRead += value.utf16.count
                guard let code = code(after: label, in: value) else { continue }
                hidden.append(code)
                end = code.upperBound
            }
        }
        return (hidden, unitsRead)
    }

    /// `line` of a record titled "PIN numbers" or "Door code list": its codes
    /// are hidden, its words stay.
    static func maskingCodes(inLine line: Substring, title: String) -> String {
        func names(_ word: String) -> Bool { title.range(of: word, options: [.regularExpression, .caseInsensitive]) != nil }
        let kind = names("pin") ? Kind.pin : names("pass[ _-]?word") ? .password : .code
        return masking(codes(inEntriesOf: line, kind, needsName: kind == .password).ranges, in: line)
    }

    private static func masking(_ ranges: [Range<String.Index>], in text: Substring) -> String {
        var result = "", end = text.startIndex
        for range in ranges {
            result += text[end..<range.lowerBound] + mask
            end = range.upperBound
        }
        return result + text[end...]
    }

    /// `owned` is a PIN of a card or a device, `pin` any other: with six
    /// digits that is a postal code in India, and stays.
    private enum Kind: String, CaseIterable { case password, owned, pin, code, key }
    private enum Link: String, CaseIterable { case colon, verb, to, dash, space, heading }

    private struct Label {
        let kind: Kind, link: Link, isPlural: Bool
        /// The text before it on its line, and "for the cabin" after it.
        let before: Substring, purpose: Substring?
        /// "Passwords to change", "Reset wifi password".
        var isTask: Bool { [before, purpose ?? ""].contains { matches(task, $0) } }
    }

    // MARK: Reading

    /// "Door code: 4821 (since March)"
    private static func code(after label: Label, in value: Substring) -> Range<String.Index>? {
        let words = value.split(whereSeparator: \.isWhitespace)
        // "a1b2 c3d4", in groups of one length.
        let count = words.prefix(codeCount(words, label.kind, mayBeYear: label.kind == .owned || label.link == .colon))
            .prefix { trimmed($0).count == trimmed(words[0]).count }.count
        guard count > 0 else { return nil }
        let code = trimmed(words[0]).startIndex..<trimmed(words[count - 1]).endIndex
        let after = value[code.upperBound...]
        switch label.link {
        case .colon, .heading: guard label.kind != .pin || matches(ending, after) else { return nil }
        case .verb: break
        case .to: guard label.purpose == nil, matches(change, label.before) else { return nil }
        case .dash, .space:
            guard label.purpose == nil, label.kind != .key, matches(ending, after),
                  label.link == .dash || (label.kind != .password && value[code].allSatisfy(\.isNumber)) else { return nil }
        }
        return label.kind == .pin && isPostal(value[code]) ? nil : code
    }

    /// The lines under a label: a list under a plural one, up to a line of
    /// another form, or one line that is only a code. A label without a colon
    /// must be a heading of its own. Returns where reading ended.
    private static func hideLines(under label: Label, in rest: Substring, _ hidden: inout [Range<String.Index>], _ unitsRead: inout Int) -> String.Index {
        var end = rest.startIndex, form: Character??
        guard label.link == .colon || label.link == .heading, !label.isTask,
              label.link == .colon || label.before.split(separator: " ").filter({ $0.contains(where: \.isLetter) }).count <= 1 else { return end }
        // One blank line may stand between the label and its first value.
        let gap = rest.prefix { $0.isWhitespace || "*_".contains($0) }
        unitsRead += gap.utf16.count
        guard (1...2).contains(gap.filter(\.isNewline).count) else { return end }
        var start = gap.endIndex, lines = label.isPlural ? 24 : 1
        while lines > 0, start < rest.endIndex {
            let line = rest[start...].prefix { !$0.isNewline }
            unitsRead += line.utf16.count
            let found = codes(inEntriesOf: line, label.kind, needsName: label.isPlural && label.kind == .password)
            guard form == nil || form == .some(found.separator), found.separator != nil || !found.ranges.isEmpty,
                  (label.isPlural && label.link == .colon) || found.isBare else { return end }
            hidden += found.ranges
            form = found.separator
            end = line.endIndex
            guard end < rest.endIndex else { return end }
            start = rest.index(after: end)
            lines -= 1
        }
        return end
    }

    /// The codes of a line that lists them: "HDFC - 7731", "HDFC 7731, SBI
    /// 4821", "1. a1b2c-d3e4f". `separator` is what joins the first name to
    /// its code; `isBare` means that the line holds codes and nothing else.
    /// With `needsName` a code without a name stays: under "Passwords:" it may
    /// be the name of an account.
    private static func codes(
        inEntriesOf line: Substring, _ kind: Kind, needsName: Bool = false
    ) -> (ranges: [Range<String.Index>], separator: Character?, isBare: Bool) {
        var ranges = [Range<String.Index>](), separator: Character?, isBare = true
        for (index, part) in CredentialListMask.parts(of: line, after: entryBreak).enumerated() {
            let pair = CredentialListMask.pair(in: part)
            if index == 0 { separator = pair.flatMap { part[$0.label.endIndex...].first { $0 != " " } } }
            // "Netflix - riya@example.com - …"
            var value = pair?.value ?? CredentialListMask.withoutBullet(part)
            if let account = value.prefixMatch(of: account)?.range.upperBound { value = value[account...] }
            var words = value.prefix { $0 != "(" }.split { $0.isWhitespace || $0 == "|" }
            if let last = words.last, ["and", "or", "&", "/"].contains(last.lowercased()) { words.removeLast() }
            let start = pair != nil ? 0 : words.prefix(4).indices.first { codeCount(words[$0...], kind) > 0 } ?? 0
            guard codeCount(words[start...], kind) == words.count - start, start < words.count, pair != nil || !needsName else {
                isBare = isBare && words.isEmpty
                continue
            }
            let name = pair?.label ?? (start == 0 ? "" : value[..<words[start].startIndex])
            let code = trimmed(words[start]).startIndex..<trimmed(words[words.count - 1]).endIndex
            isBare = isBare && name.isEmpty
            let isNumber = line[code].allSatisfy(\.isNumber)
            // "Phone - 482913" is the PIN of a phone.
            let isOwned = isNumber && line[code].count < 8 && matches(owner, name)
            let isOrdinary = (kind == .pin && isPostal(line[code])) || (kind == .password && isNumber && !name.isEmpty)
                || CredentialListMask.isFactLabel(name) || matches(ownNumber, name)
            if isOwned || !isOrdinary { ranges.append(code) }
        }
        return (ranges, separator, isBare)
    }

    // MARK: What is a code

    /// How many of the first words are a code, or codes.
    private static func codeCount(_ words: some Collection<Substring>, _ kind: Kind, mayBeYear: Bool = false) -> Int {
        if kind == .key {
            // "K7RT9 ABCDE F2G3H"
            let groups = words.prefix(8).prefix { $0.count == words.first?.count && $0.count >= 4 && matches(keyGroup, $0) }
            if groups.count > 2, matches(key, groups.joined()) { return groups.count }
            return words.first.map { matches(key, trimmed($0)) && !matches(noCode, trimmed($0)) } == true ? 1 : 0
        }
        // "482 913", "4821 9931", not "98765 43210".
        let numbers = words.prefix(5).prefix { matches(digits, trimmed($0)) }
        if numbers.count > 1 { return (6...8).contains(numbers.reduce(0) { $0 + trimmed($1).count }) ? numbers.count : 0 }
        return words.prefix { word in
            let word = trimmed(word)
            return matches(codeWord, word) && ((kind != .pin && kind != .owned) || !word.contains(where: \.isLetter)) && !CredentialListMask.isPlain(word)
                && (!matches(noCode, word) || (mayBeYear && word.count == 4 && word.allSatisfy(\.isNumber)))
        }.count
    }

    private static func isPostal(_ code: Substring) -> Bool {
        let digits = code.filter(\.isNumber)
        return digits.count == 6 && digits.first != "0" && !code.contains(where: \.isLetter)
    }

    /// Without the punctuation around it.
    private static func trimmed(_ word: Substring) -> Substring {
        func isAround(_ character: Character) -> Bool { ".,:;()[]{}<>*!?\"'`#“”‘’".contains(character) }
        let start = word.firstIndex { !isAround($0) } ?? word.startIndex
        return word[start...(word.lastIndex { !isAround($0) } ?? start)]
    }

    private static func matches(_ expression: NSRegularExpression, _ text: some StringProtocol) -> Bool {
        let text = String(text)
        return expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    // MARK: Patterns

    private static func expression(_ pattern: String) -> NSRegularExpression {
        // Constants, each exercised by the tests.
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: "(?i)" + pattern)
    }

    /// Those that only read what stands beside a label, for the test that
    /// counts their steps.
    static var windowExpressions: [NSRegularExpression] { [task, change, ending, owner, ownNumber, codeWord, noCode, key, keyGroup, digits] }

    /// What names a code of one's own. Not "product", "booking", "order",
    /// "error", "promo", "postal" and "confirmation": people ask for those.
    static let ownCodeLabel = #"(?:(?:recovery|back[- ]?up|door|gate|safe|vault|garage|locker|(?:pad)?lock|(?:lock|key)[- ]?box|keypad|alarm|entry|entrance|access|unlock"#
        + #"|master|security|activation|two[- ]factor|[2m]fa|lobby|lift|elevator|reset|wi-?fi)[ _-]codes?|(?:safe|locker|(?:pad)?lock)[ _-](?:combination|combo))"#
    /// What has a PIN of its own.
    static let owners = "(?:atm|cards?|debit|credit|upi|sim|phone|iphone|ipad|tablet|laptop|mobile|(?:un)?lock|screen|log-?in|safe|locker)"

    /// The label, what it is for, and what joins it to its value.
    static let label = expression(
        #"(?<![a-z])(?:(?<password>(?:pass[ -]?(?:word|code|phrase)|passwd|pwd)s?)|(?<owned>(?:"# + owners + #"[ _-]pin|[mti]-?pin|puk)s?(?:[ _-](?:code|number|no\.?)s?)?)"#
            // "Pins" are other things as well.
            + #"|(?<pin>pin(?:[ _-]?(?:code|number)s?|(?-i:(?<=PIN)[sS]))?)|(?<code>"# + ownCodeLabel + ")"
            + #"|(?<key>(?:api|ssh|gpg|pgp|licen[cs]e|serial|product|activation|registration|private|secret|access|signing|deploy|auth|encryption|decryption|recovery|back-?up|master|unlock|wi-?fi|wpa\d?)[ _-]?keys?))"#
            + #"(?![a-z0-9])["'*_`\\]{0,4}(?:[ \t]{0,3}\([^()\r\n]{0,40}\))?(?<purpose>[ \t]{1,3}(?:for|at|on|in|from)[ \t][^:=|\r\n.;,]{1,40}?)?["'*_`]{0,3}"#
            + #"(?:(?:[ \t]{0,3}(?:(?<colon>[=:：|](?![=/:]))|(?<dash>[-–—]))|[ \t]{1,3}(?:(?<verb>(?:is|are|was|will be|(?:(?:is|has|have|was)(?: just| now)?(?: been)? )?(?:changed|updated|reset|set) to)(?: now)?\b:?)|(?<to>to\b)|(?<space>(?=#?\d))))[ \t*"'`“‘(]{0,8}"#
            + #"|(?<heading>)(?=[ \t*_]{0,8}[\r\n]))"#
    )
    /// "Passwords to change", "Reset wifi password": a to-do, not a store.
    private static let task = expression(#"\b(?:chang|updat|re-?set|rotat|renew|new|need|forg|lost|set|creat|choos|delet|remov|check|ask|send|shar|to )"#)
    /// "We changed the door code to 4821"
    private static let change = expression(#"\b(?:chang(?:ed?|ing)|updated?|re-?set|set)[ \t](?:[\w'’-]{1,20}[ \t]){0,3}$"#)
    /// What may follow a code that nothing but a space joins to its label:
    /// not "PIN 4821 Lake Road".
    private static let ending = expression(#"^["'*)\]`”’#]{0,4}(?:[ \t]*(?:$|[,;.(|\[/&–—-])|[ \t]+(?:and|or|for|from|until|since|if|but|today|now|please|valid)\b)"#)
    private static let owner = expression(#"\b"# + owners + #"\W*$"#)
    /// A number after one of these is that thing's own, or a time.
    private static let ownNumber = expression(#"\b(?:room|flat|floor|unit|house|seats?|order|invoice|bill|account|login|user|booking|ticket|customer|flight|train|tracking|pnr|ref|reference|id|no|number|call|phone|mobile|contact|total|amount|deposit|rent|rs|inr|usd|eur)\b|\b(?:at|on|by|in|to|from|until|till|since|before|after)\W*$"#)

    /// Four to eight digits, or letters with digits.
    private static let codeWord = expression(#"^(?:(?=.*\d)(?=.*[a-z])(?=.{4,64}$)[\w!@#$%^&+=?~-]+|\d{4,8}|\d{1,4}(?:-\d{1,4}){1,3})$"#)
    /// A year, a ticket, a count, a version, a measure or a name.
    private static let noCode = expression(
        #"^(?:(?:19|20)\d\d|[a-z]{2,10}-\d{1,6}|v\d[\w-]*|\d+x\d*|\d+-?(?:st|nd|rd|th|[ap]m|mins?|minutes?|hours?|hrs?|days?|weeks?|months?|years?|people|digits?|chars?|characters?|bits?|km|kg|[kmgt]b)|.*@.*\..*"#
            + #"|id_[a-z0-9]+|[a-z_]+=.+|ed25519|x25519|rsa-?\d+|aes-?\d+(?:-\w+)?|sha-?\d+|secp\w+|base(?:32|64)|oauth2?|1password|office365)$"#
    )
    /// Not "riya-macbook-2027", the name of a key.
    private static let key = expression(#"^(?=.{10})[\w+/=.-]*\d[a-z]+\d[\w+/=.-]*$|^(?:\d{4,6}-){3,}\d{4,6}$|^(?:[a-z0-9]{4}-){5}[a-z0-9]{4}$"#)
    private static let keyGroup = expression(#"^(?-i:[A-Z0-9]+)$"#)
    private static let digits = expression(#"^\d{3,4}$"#)

    nonisolated(unsafe) private static let entryBreak = /[,;\/]\s+|\s+(?:and|or|&)\s+|\s{1,8}(?=\d{1,2}[.)]\s)/
    nonisolated(unsafe) private static let account = /\s*[^\s@]{1,64}@[^\s@]{1,64}\s+(?:[\/|–-]\s*)?/
}
