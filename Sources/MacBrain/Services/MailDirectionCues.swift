import Foundation

extension MailDirection {
    /// Which way the mail a question asks about went, read from its verbs:
    /// "received", "arrived", "came in" and "got" are about mail that
    /// reached the user, whoever the sentence's subject is. A question that
    /// asks for both ways, or says neither, has no direction.
    init(askedIn prompt: NormalizedSourcePrompt) {
        let received = Self.receiving(in: prompt.tokens)
        let isSent = prompt.containsAnyPhrase(Self.sentCues)
        if prompt.containsAnyPhrase(Self.bothCues) || (isSent && received == .byUser) {
            self = .any
        } else if isSent {
            // "emails I sent that arrived yesterday": still the user's own.
            self = .sent
        } else {
            self = received != nil || prompt.containsAnyPhrase(Self.addressedToUserCues) ? .received : .any
        }
    }

    private static let sentCues = [
        "i sent", "did i send", "have i sent", "i emailed", "did i email", "have i emailed",
        "i wrote", "did i write", "have i written", "sent by me",
    ]
    private static let addressedToUserCues = ["sent to me", "sent me", "emailed me", "come in", "comes in", "coming in"]
    private static let bothCues = ["sent", "send"].flatMap { sent in
        ["received", "receive", "got", "get"].flatMap { got in
            ["and", "or"].flatMap { ["\(sent) \($0) \(got)", "\(got) \($0) \(sent)"] }
        }
    }

    private enum Receiving { case byUser, byMail }

    /// How the question speaks of receiving: the user got mail ("did I
    /// get", "I've received"), or mail came ("arrived", "were received").
    private static func receiving(in tokens: [String]) -> Receiving? {
        var found: Receiving?
        for (index, token) in tokens.enumerated() {
            if ["arrived", "arrive", "arriving", "came"].contains(token) { found = found ?? .byMail }
            let gets = ["get", "getting", "got", "gotten"].contains(token)
            guard gets || ["received", "receive", "receiving"].contains(token) else { continue }
            let before = tokens[..<index].suffix(3)
            let subject = before.lastIndex { ["i", "we", "you", "me"].contains($0) }
            switch subject.map({ tokens[$0] }) {
            case "i", "we":
                // "Can I get my emails" asks for them to be shown.
                let isRequest = token == "get" && subject.map { $0 > 0 && requestVerbs.contains(tokens[$0 - 1]) } == true
                if !isRequest { return .byUser }
            case "you", "me":
                // "Have you got", "let me get": a request too.
                if !gets { found = found ?? .byMail }
            default:
                if token != "get", token != "getting" { found = found ?? .byMail }
            }
        }
        return found
    }

    private static let requestVerbs: Set<String> = ["can", "could", "may", "might", "should", "shall"]
}
