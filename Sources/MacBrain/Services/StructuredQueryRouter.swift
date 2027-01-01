import Foundation

/// Decides whether a question is a structured one that a typed operation
/// answers ("what meetings do I have on Friday", "emails from Riya last week",
/// "how many reminders are overdue") and with which arguments.
///
/// A question routes only when all of these hold:
/// - one connector is meant: the source the question names, or else the one
///   its nouns point at ("meetings" → Calendar, "texted" → Messages);
/// - it has a filter: a date phrase, a person ("from Riya", "with Riya"), a
///   reminder status or a notes folder;
/// - nothing else is asked: once the date, person and folder words are set
///   aside, every remaining word is a question word, a connector noun or
///   another structural word. "What did Riya say about the budget last
///   week?" keeps "budget" and is left to evidence search.
struct StructuredQueryRouter: Sendable {
    let dateResolver: DatePhraseResolver

    init(dateResolver: DatePhraseResolver = DatePhraseResolver()) {
        self.dateResolver = dateResolver
    }

    func route(
        prompt: String,
        normalized: NormalizedSourcePrompt,
        explicitScope: Set<SourceConnectorKind>?,
        isPublicConcept: Bool
    ) -> StructuredOperation? {
        let kind: SourceConnectorKind
        if let explicitScope {
            guard explicitScope.count == 1, let only = explicitScope.first, Self.supportedKinds.contains(only) else {
                return nil
            }
            kind = only
        } else {
            guard !isPublicConcept,
                  let noun = Self.nounKind(in: normalized) ?? Self.photoNounKind(in: normalized)
            else { return nil }
            kind = noun
        }

        let words = Self.words(in: prompt)
        let preference: DatePhrasePreference = Self.historyKinds.contains(kind)
            || normalized.containsAnyPhrase(Self.pastCues)
            ? .past : .upcoming
        var match = dateResolver.bestMatch(in: prompt, preferring: preference)
        // "meetings since June", "since Monday": a start in the past.
        if match?.bound == .since, preference == .upcoming {
            match = dateResolver.bestMatch(in: prompt, preferring: .past)
        }
        // "emails from June": a sender called June first; the month only if
        // no one of that name wrote.
        var monthIfNoSender: StructuredDateFilter?
        if kind == .appleMail || kind == .messages, let found = match,
           Self.nameMonths.contains(found.phrase.lowercased()),
           let index = words.firstIndex(where: { $0.range.lowerBound == found.phraseRange.lowerBound }),
           index > 0, (kind == .appleMail ? ["from"] : ["from", "with"]).contains(words[index - 1].lowercased) {
            monthIfNoSender = StructuredDateFilter(match: found, timeZone: dateResolver.timeZone)
            match = nil
        }
        var consumed = IndexSet()
        if let match {
            for (index, word) in words.enumerated()
            where word.range.overlaps(match.phraseRange) || match.boundRange.map(word.range.overlaps) == true {
                consumed.insert(index)
            }
        }

        var people: [String: String] = [:]
        for (preposition, role) in Self.personPrepositions[kind] ?? [] {
            guard people[role] == nil,
                  let (name, indices) = Self.name(after: preposition, in: words, excluding: consumed)
            else { continue }
            people[role] = name
            consumed.formUnion(indices)
        }

        // "How many messages has Riya sent me?", "did Riya email me": the
        // sender is the subject, with no "from".
        if let role = Self.subjectSenderRole[kind], people[role] == nil,
           let (name, indices) = Self.subjectSender(kind: kind, in: words, excluding: consumed) {
            people[role] = name
            consumed.formUnion(indices)
        }

        var folder: String?
        if kind == .appleNotes, let (name, indices) = Self.folder(in: words, excluding: consumed) {
            folder = name
            consumed.formUnion(indices)
        }

        let status = kind == .reminders ? Self.reminderStatus(in: normalized) : nil
        let range = match.map { StructuredDateFilter(match: $0, timeZone: dateResolver.timeZone) }
        // "how many messages have I sent": what the user wrote is a filter.
        // "sent and received": both ways, so no filter.
        let sentByMe = kind == .messages && normalized.containsAnyPhrase(Self.sentByMeCues)
            && !normalized.containsAnyPhrase(Self.receivedCues)
        guard range != nil || !people.isEmpty || status != nil || folder != nil || sentByMe else { return nil }

        // "how many messages did we exchange": the verb, not "the exchange".
        if kind == .messages {
            for (index, word) in words.enumerated()
            where index > 0 && word.lowercased == "exchange"
                && ["we", "i", "you", "they"].contains(words[index - 1].lowercased) {
                consumed.insert(index)
            }
        }

        // Anything left must be structure, not a topic.
        let residue = words.enumerated()
            .filter { !consumed.contains($0.offset) }
            .flatMap { SourceVocabulary.normalize($0.element.text).tokens }
        let kindWords = Self.kindStructuralWords[kind] ?? []
        guard residue.allSatisfy({
            Self.structuralWords.contains($0) || kindWords.contains($0) || $0.allSatisfy(\.isNumber)
        }) else {
            return nil
        }

        let presentation: StructuredPresentation = normalized.containsAnyPhrase(Self.countCues) ? .count : .list
        let requested = words.enumerated()
            .filter { !consumed.contains($0.offset) }
            .compactMap { Int($0.element.text) }
            .first
            .map { min(max($0, 1), StructuredQueryLimits.maximumItems) }
        // Order words outside the date phrase: "the last email from Riya",
        // not the "last" of "last week".
        let rest = Set(residue)
        var order: StructuredOrder?
        var limit = StructuredQueryLimits.defaultItems
        if !rest.isDisjoint(with: ["newest", "latest", "last"]) || rest.isSuperset(of: ["most", "recent"]) {
            order = .newestFirst
            limit = requested ?? 1
        } else if !rest.isDisjoint(with: ["oldest", "earliest", "first"]) {
            order = .oldestFirst
            limit = requested ?? 1
        } else if let requested {
            limit = requested
        }
        if presentation == .count { limit = StructuredQueryLimits.defaultItems }

        switch kind {
        case .calendar:
            var range = range
            // "next meeting with Riya": from now on, soonest first.
            if range == nil, !rest.isDisjoint(with: ["next", "upcoming", "coming"]) {
                range = .upcoming(now: dateResolver.currentDate, timeZone: dateResolver.timeZone)
                order = .oldestFirst
                if presentation == .list, normalized.containsAnyPhrase(["meeting", "event", "appointment"]),
                   !normalized.containsAnyPhrase(["meetings", "events", "appointments"]) {
                    limit = requested ?? 1
                }
            }
            return .events(EventQuery(
                range: range, attendee: people["attendee"],
                order: order ?? .oldestFirst, limit: limit, presentation: presentation
            ))
        case .appleMail:
            return .mail(MailQuery(
                direction: MailDirection(askedIn: normalized),
                sender: people["sender"], recipient: people["recipient"], range: range,
                monthIfNoSender: people["sender"] == nil ? nil : monthIfNoSender,
                order: order ?? .newestFirst, limit: limit, presentation: presentation
            ))
        case .messages:
            // "messages to Riya", "how many messages did I send": the user's own.
            let byMe = people["recipient"] != nil || sentByMe
            let person = people["person"] ?? people["recipient"]
            return .messages(MessageQuery(
                person: person, range: range, byMe: byMe,
                monthIfNoSender: person == nil ? nil : monthIfNoSender,
                order: order ?? .newestFirst, limit: limit, presentation: presentation,
                countUnit: Self.messageCountUnit(in: normalized)
            ))
        case .reminders:
            return .reminders(ReminderQuery(
                status: status ?? .incomplete, range: range,
                order: order ?? (status == .completed ? .newestFirst : .oldestFirst),
                limit: limit, presentation: presentation
            ))
        case .appleNotes:
            return .notes(NoteQuery(
                range: range, folder: folder,
                order: order ?? .newestFirst, limit: limit, presentation: presentation
            ))
        case .photos:
            // Only a date filters photos; a question with none ("how many
            // photos do I have") keeps the index count.
            guard range != nil else { return nil }
            return .photos(PhotoQuery(
                range: range, mediaType: Self.mediaType(in: normalized),
                order: order ?? .newestFirst, limit: limit, presentation: presentation
            ))
        default:
            return nil
        }
    }

    /// "When is my next concert?", "Do I have any concerts in May?": the
    /// user's calendar events whose title holds the thing asked about, the
    /// soonest for "next". `nil` for any other question.
    ///
    /// Search ranks two concerts by their words, which are the same, and the
    /// model then takes either; only the start times tell which is next.
    /// The question is searched as usual with these events first, so a thing
    /// kept in a mail or a note is still found. "What is my next car?"
    /// asks for no time: the answer is as likely in a note, and an event
    /// with that word in its title is no answer.
    func eventLookup(prompt: String, normalized: NormalizedSourcePrompt) -> EventQuery? {
        let tokens = QuestionForm.strippingLeadIns(normalized.tokens)
        for opener in Self.nextOpeners where tokens.starts(with: opener) {
            guard let topic = Self.eventTopic(tokens.dropFirst(opener.count)) else { return nil }
            return EventQuery(
                range: .upcoming(now: dateResolver.currentDate, timeZone: dateResolver.timeZone),
                topic: topic, order: .oldestFirst, limit: 1
            )
        }
        guard let match = dateResolver.bestMatch(in: prompt, preferring: .upcoming) else { return nil }
        let start = match.boundRange?.lowerBound ?? match.phraseRange.lowerBound
        // The date closes the question: "any concerts in May that …" asks more.
        guard !prompt[match.phraseRange.upperBound...].contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        let before = QuestionForm.strippingLeadIns(SourceVocabulary.normalize(String(prompt[..<start])).tokens)
        for opener in Self.anyOpeners where before.starts(with: opener) {
            guard let topic = Self.eventTopic(before.dropFirst(opener.count)) else { return nil }
            return EventQuery(
                range: StructuredDateFilter(match: match, timeZone: dateResolver.timeZone),
                topic: topic, order: .oldestFirst
            )
        }
        return nil
    }

    /// What "my next …" names in a question that asks something about it,
    /// with what narrows it down: "team sync" in "Which room is my next team
    /// sync in?", "ferry oslo" in "Which pier does my next ferry to Oslo
    /// leave from?". The event it means has all of these words in its title.
    ///
    /// `nil` unless the question asks for the time or place of something
    /// that happens (`asksWhenOrWhere`): an event "Car service" says nothing
    /// about "my budget for my next car". Also `nil` when the question sets
    /// the event beside another one ("between
    /// my next ferry and the one after it") or says something about it that
    /// is not read here: which event is meant is then left to search.
    func nextEventTopic(in prompt: NormalizedSourcePrompt) -> String? {
        let tokens = prompt.tokens
        guard let index = tokens.indices.first(where: { $0 + 2 < tokens.count && tokens[$0] == "my" && tokens[$0 + 1] == "next" }),
              Set(tokens.dropLast()).isDisjoint(with: Self.comparingWords), !tokens.contains("due"),
              Self.asksWhenOrWhere(tokens[..<index])
        else { return nil }
        let after = tokens[(index + 2)...]
        // "And which pier does …" opens a question; "my next ferry and …"
        // adds another thing.
        guard Set(after).isDisjoint(with: ["and", "or", "then"]) else { return nil }
        func names(_ word: String) -> Bool {
            word.contains(where: \.isLetter) && !LexicalQuery.isStopWord(word)
                && (!Self.structuralWords.contains(word) || Self.eventNouns.contains(word))
        }
        guard let first = after.first, names(first) else { return nil }
        // A verb ends the name: "ferry" in "my next ferry leave from".
        let name = [first] + after.dropFirst().prefix { names($0) && !Self.eventVerbs.contains($0) }
        // "My next meeting" names no thing; the calendar operations read it.
        guard name.count <= 3, !name.allSatisfy(Self.eventNouns.contains) else { return nil }
        var words = name
        var narrows = false
        for word in after.dropFirst(name.count) {
            if Self.narrowingPrepositions.contains(word) {
                narrows = true
            } else if ["the", "my", "a", "an"].contains(word) {
                continue
            } else if !names(word) || Self.eventVerbs.contains(word) {
                narrows = false
            } else if narrows {
                words.append(word)
            } else {
                return nil
            }
        }
        return words.joined(separator: " ")
    }

    /// Whether the words before "my next …" ask when or where it is: "when
    /// is", "what time does", "which gate is", "what is the room of", "how
    /// long until". Something else between the two is what the question is
    /// about: "Where is the budget for my next car?", "When should I buy …".
    private static func asksWhenOrWhere(_ opening: ArraySlice<String>) -> Bool {
        guard let cue = opening.lastIndex(where: { !linkingWords.contains($0) }) else { return false }
        if ["when", "whens", "where", "wheres"].contains(opening[cue]) { return true }
        let before = opening[..<cue].suffix(4)
        if opening[cue] == "long" { return before.last == "how" }
        return timeAndPlaceNouns.contains(opening[cue]) && !Set(before).isDisjoint(with: ["what", "which", "whats", "how"])
    }

    /// Stand between "when" or "which gate" and the event it asks about.
    private static let linkingWords: Set<String> = [
        "is", "s", "are", "does", "do", "will", "the", "of", "for", "at", "in", "from", "on", "to", "until", "till", "i", "have",
        "need", "be", "go", "leave",
    ]
    private static let timeAndPlaceNouns: Set<String> = [
        "time", "date", "day", "days", "hour", "hours", "minutes", "weeks", "month", "gate", "room", "pier", "platform",
        "terminal", "seat", "venue", "address", "location", "place", "station", "airport", "port", "city", "town", "country",
        "building", "floor", "hall", "track", "berth", "stop",
    ]

    /// Set one event beside another.
    private static let comparingWords: Set<String> = [
        "between", "after", "before", "than", "both", "two", "three", "second", "third",
        "following", "previous", "last", "other", "others", "another", "compare", "versus", "vs", "difference", "apart",
    ]
    private static let narrowingPrepositions: Set<String> = ["to", "with", "from", "for", "at", "in", "on", "by"]
    private static let eventNouns: Set<String> = ["meeting", "event", "appointment"]
    /// What events do; never part of an event's name after its first word.
    private static let eventVerbs: Set<String> = [
        "leave", "leaves", "leaving", "depart", "departs", "departing", "land", "lands", "landing", "arrive", "arrives",
        "arriving", "start", "starts", "starting", "begin", "begins", "end", "ends", "finish", "finishes", "take", "takes",
        "go", "goes", "going", "happen", "happens", "cost", "costs", "last", "lasts", "board", "boards", "run", "runs",
    ]

    /// One or two words that name a thing, not a connector's items (which
    /// have operations of their own) or a time.
    private static func eventTopic(_ words: ArraySlice<String>) -> String? {
        guard (1...2).contains(words.count),
              words.allSatisfy({ word in
                  word.count > 2 && !structuralWords.contains(word) && !LexicalQuery.isStopWord(word)
                      && word.contains(where: \.isLetter)
              }) else { return nil }
        return words.joined(separator: " ")
    }

    private static let nextOpeners: [[String]] = [
        ["when", "is", "my", "next"], ["when", "s", "my", "next"], ["whens", "my", "next"],
        ["when", "do", "i", "have", "my", "next"],
    ]
    private static let anyOpeners: [[String]] = [
        ["do", "i", "have", "any"], ["do", "i", "have", "a"], ["do", "i", "have", "an"],
        ["have", "i", "got", "any"], ["have", "i", "got", "a"], ["have", "i", "got", "an"],
    ]

    /// The connector a question's nouns point at, for routing a question
    /// that names no source. Nil when they point at none or at several.
    static func nounKind(in prompt: NormalizedSourcePrompt) -> SourceConnectorKind? {
        var kinds = Set(nounsByKind.compactMap { kind, nouns in prompt.containsAnyPhrase(nouns) ? kind : nil })
        // "email message" is mail; "texted" or "iMessage" next to "email" is ambiguous.
        if kinds.contains(.appleMail), kinds.contains(.messages),
           !prompt.containsAnyPhrase(["texts", "texted", "text message", "text messages", "imessage", "imessages", "sms"]) {
            kinds.remove(.messages)
        }
        if kinds.isEmpty, prompt.containsAnyPhrase(["due", "overdue"]) {
            // "What's due tomorrow?": only reminders have due dates.
            return .reminders
        }
        return kinds.count == 1 ? kinds.first : nil
    }

    /// Photos, when a photo noun ("photos", "pictures", "videos") is the
    /// only connector noun. Kept apart from `nounKind` so a photo word next
    /// to another connector's noun ("photos in my messages") still means
    /// that connector, and the single-purpose operations are unchanged.
    static func photoNounKind(in prompt: NormalizedSourcePrompt) -> SourceConnectorKind? {
        guard prompt.containsAnyPhrase(photoNouns + videoNouns),
              nounsByKind.values.allSatisfy({ !prompt.containsAnyPhrase($0) }),
              !prompt.containsAnyPhrase(["due", "overdue"])
        else { return nil }
        return .photos
    }

    /// "videos" alone asks for videos; photo words, or both, for every item.
    private static func mediaType(in prompt: NormalizedSourcePrompt) -> String? {
        prompt.containsAnyPhrase(videoNouns) && !prompt.containsAnyPhrase(photoNouns) ? "Video" : nil
    }

    /// "How many messages" counts messages; "how many conversations" or
    /// "chats" counts conversation days.
    private static func messageCountUnit(in prompt: NormalizedSourcePrompt) -> MessageCountUnit {
        if prompt.containsAnyPhrase(["conversation", "conversations", "chat", "chats", "thread", "threads"]) {
            return .conversations
        }
        return prompt.containsAnyPhrase([
            "message", "messages", "texts", "text message", "text messages", "imessage", "imessages", "sms",
        ]) ? .messages : .conversations
    }

    /// The scope a question's nouns give the older single-purpose
    /// operations ("my next meeting", "the latest email"): only for a
    /// first-person question or a noun that is always personal.
    static func personalNounScope(in prompt: NormalizedSourcePrompt) -> Set<SourceConnectorKind>? {
        guard let kind = nounKind(in: prompt) else { return nil }
        let firstPerson = !Set(prompt.tokens).isDisjoint(with: ["i", "my", "me", "we", "our"])
        guard firstPerson || [.appleMail, .messages, .reminders].contains(kind) else { return nil }
        return [kind]
    }

    // MARK: Words

    private struct Word {
        /// As written, without surrounding punctuation.
        let text: String
        let lowercased: String
        let range: Range<String.Index>
        /// Punctuation such as "," or "?" ended the word.
        let endsClause: Bool
    }

    /// Whitespace-separated words, trimmed of punctuation at their ends.
    /// Inner `@ . - ' +` stay, so an address is one word.
    private static func words(in text: String) -> [Word] {
        var words: [Word] = []
        var index = text.startIndex
        while index < text.endIndex {
            guard !text[index].isWhitespace else {
                index = text.index(after: index)
                continue
            }
            var end = index
            while end < text.endIndex, !text[end].isWhitespace { end = text.index(after: end) }
            var start = index
            var trimmedEnd = end
            while start < trimmedEnd, !(text[start].isLetter || text[start].isNumber || text[start] == "+") {
                start = text.index(after: start)
            }
            while trimmedEnd > start, !(text[text.index(before: trimmedEnd)].isLetter
                                        || text[text.index(before: trimmedEnd)].isNumber) {
                trimmedEnd = text.index(before: trimmedEnd)
            }
            if start < trimmedEnd {
                let word = String(text[start..<trimmedEnd])
                let trailing = text[trimmedEnd..<end]
                words.append(Word(
                    text: word,
                    lowercased: word.lowercased(),
                    range: start..<trimmedEnd,
                    endsClause: trailing.contains { ",;:?!.".contains($0) }
                ))
            }
            index = end
        }
        return words
    }

    /// The name after `preposition`: up to three words, stopping at the date
    /// phrase, punctuation or a word that is not part of a name.
    private static func name(
        after preposition: String,
        in words: [Word],
        excluding consumed: IndexSet
    ) -> (String, IndexSet)? {
        for (index, word) in words.enumerated() where word.lowercased == preposition && !consumed.contains(index) {
            guard !word.endsClause else { continue }
            var next = index + 1
            // "from the sender AX-BANK", "from number +1 555 0100": the
            // name follows the role word.
            while next < words.count, !consumed.contains(next),
                  ["the", "a", "an"].contains(words[next].lowercased)
                    || nameRoleWords.contains(words[next].lowercased) {
                next += 1
            }
            var nameIndices: [Int] = []
            while next < words.count, nameIndices.count < 3, !consumed.contains(next) {
                let candidate = words[next]
                guard !nameStopWords.contains(candidate.lowercased),
                      candidate.text.first.map({ $0.isLetter || $0.isNumber || $0 == "+" }) == true
                else { break }
                nameIndices.append(next)
                next += 1
                if candidate.endsClause { break }
            }
            guard !nameIndices.isEmpty else { continue }
            let name = nameIndices.map { words[$0].text }.joined(separator: " ")
            return (name, IndexSet(index...nameIndices.last!))
        }
        return nil
    }

    /// The sender named as the subject of a sending verb after an
    /// auxiliary: "has Riya sent", "did Riya Shah text", "have the Smiths
    /// emailed". "did I send" names no one ("I" ends a name).
    private static func subjectSender(
        kind: SourceConnectorKind,
        in words: [Word],
        excluding consumed: IndexSet
    ) -> (String, IndexSet)? {
        guard let verbs = senderVerbs[kind] else { return nil }
        for (index, word) in words.enumerated()
        where ["did", "has", "have", "had", "does", "do"].contains(word.lowercased) && !consumed.contains(index) {
            guard !word.endsClause else { continue }
            var next = index + 1
            while next < words.count, ["the", "a", "an"].contains(words[next].lowercased), !consumed.contains(next) {
                next += 1
            }
            var nameIndices: [Int] = []
            while next < words.count, nameIndices.count < 3, !consumed.contains(next) {
                let candidate = words[next]
                guard !nameStopWords.contains(candidate.lowercased), !verbs.contains(candidate.lowercased),
                      isSubjectName(candidate),
                      candidate.text.first.map({ $0.isLetter || $0.isNumber || $0 == "+" }) == true
                else { break }
                nameIndices.append(next)
                next += 1
                if candidate.endsClause { break }
            }
            // "has Riya actually sent": an adverb may sit before the verb.
            while next < words.count, !consumed.contains(next), subjectAdverbs.contains(words[next].lowercased) {
                next += 1
            }
            guard let last = nameIndices.last, next < words.count, !consumed.contains(next),
                  verbs.contains(words[next].lowercased), !words[last].endsClause
            else { continue }
            let name = nameIndices.map { words[$0].text }.joined(separator: " ")
            // The adverbs go with the name, so they are not read as a topic.
            return (name, IndexSet(nameIndices.first!..<next))
        }
        return nil
    }

    /// Whether a word after "has"/"did" can be part of the sender's name.
    /// "have been sent", "have they sent", "has actually sent" name no one:
    /// a structural word or adverb is not a name. One written with a
    /// capital ("has Will sent") still is, unless it is a pronoun or a form
    /// of "be", which no sender is called.
    private static func isSubjectName(_ word: Word) -> Bool {
        let lowered = word.lowercased
        if subjectNeverNames.contains(lowered) { return false }
        guard structuralWords.contains(lowered) || subjectAdverbs.contains(lowered) else { return true }
        return word.text.first?.isUppercase == true
    }

    /// Never a sender's name, however written.
    private static let subjectNeverNames: Set<String> = [
        "be", "been", "being", "am", "is", "are", "was", "were", "they", "them", "their", "there",
        "it", "its", "he", "she", "his", "hers", "we", "you", "i", "anyone", "anybody", "someone",
        "somebody", "everyone", "everybody", "nobody", "people", "all", "any", "some", "each", "every",
        "these", "those", "this", "that",
    ]

    /// Adverbs that sit between a subject and its verb, never a name.
    private static let subjectAdverbs: Set<String> = [
        "actually", "really", "ever", "already", "recently", "lately", "just", "also", "even",
        "finally", "only", "probably", "mostly", "never", "always", "usually", "now",
        "still", "yet", "together", "collectively", "personally", "directly", "both",
    ]

    /// "in my Work folder", "the Recipes folder", "folder called Recipes".
    private static func folder(in words: [Word], excluding consumed: IndexSet) -> (String, IndexSet)? {
        for (index, word) in words.enumerated()
        where (word.lowercased == "folder" || word.lowercased == "folders") && !consumed.contains(index) {
            if index + 2 < words.count, ["called", "named", "titled"].contains(words[index + 1].lowercased) {
                let nameIndex = index + 2
                return (words[nameIndex].text, IndexSet(index...nameIndex))
            }
            var start = index
            var names: [Int] = []
            while start > 0, names.count < 2 {
                let previous = words[start - 1]
                guard !consumed.contains(start - 1), !folderStopWords.contains(previous.lowercased),
                      !previous.endsClause else { break }
                names.insert(start - 1, at: 0)
                start -= 1
            }
            guard let first = names.first else { continue }
            var lowest = first
            while lowest > 0, ["my", "the", "in", "from"].contains(words[lowest - 1].lowercased) { lowest -= 1 }
            return (names.map { words[$0].text }.joined(separator: " "), IndexSet(lowest...index))
        }
        return nil
    }

    private static func reminderStatus(in prompt: NormalizedSourcePrompt) -> ReminderStatus? {
        if prompt.containsAnyPhrase(["overdue", "past due", "late", "missed"]) { return .overdue }
        if prompt.containsAnyPhrase([
            "incomplete", "not done", "not completed", "not finished", "unfinished", "open",
            "pending", "outstanding", "remaining", "left to do", "still to do",
        ]) {
            return .incomplete
        }
        if prompt.containsAnyPhrase(["completed", "complete", "done", "finished", "checked off", "ticked off"]) {
            return .completed
        }
        return nil
    }

    // MARK: Vocabulary

    private static let supportedKinds: Set<SourceConnectorKind> = [
        .calendar, .appleMail, .messages, .reminders, .appleNotes, .photos,
    ]

    /// Connectors whose items are in the past: a bare "Friday" is the latest one.
    private static let historyKinds: Set<SourceConnectorKind> = [.appleMail, .messages, .appleNotes, .photos]

    private static let photoNouns = [
        "photo", "photos", "picture", "pictures", "pic", "pics", "selfie", "selfies", "image", "images",
    ]
    private static let videoNouns = ["video", "videos"]

    /// Structural words of one connector only: a photo noun is a topic in
    /// a question about mail ("emails with photos last week").
    private static let kindStructuralWords: [SourceConnectorKind: Set<String>] = [
        .photos: Set(photoNouns + videoNouns + [
            "library", "media", "metadata", "taken", "take", "took", "shot", "captured", "capture", "snapped",
        ]),
        // "message threads": a conversation, not a topic, in Messages only.
        .messages: ["thread", "threads"],
    ]

    /// Who the subject of a sending verb is, per connector.
    private static let subjectSenderRole: [SourceConnectorKind: String] = [
        .messages: "person", .appleMail: "sender",
    ]

    private static let senderVerbs: [SourceConnectorKind: Set<String>] = [
        .messages: ["send", "sent", "text", "texted", "message", "messaged", "write", "wrote", "written"],
        .appleMail: ["send", "sent", "email", "emailed", "mail", "mailed", "write", "wrote", "written"],
    ]

    /// Words that say what the name after a preposition is: "from the
    /// sender X", "from number +1 555 0100".
    private static let nameRoleWords: Set<String> = [
        "sender", "number", "contact", "handle", "phone", "person", "user", "address", "account", "id",
    ]

    private static let pastCues = [
        "did", "had", "was", "were", "sent", "received", "got", "texted", "emailed", "messaged",
        "modified", "edited", "changed", "updated", "wrote", "created", "completed", "finished",
        "ago", "previous", "met",
    ]

    private static let countCues = ["how many", "number of", "count", "total number"]

    /// Month names that are also given names, read as a sender first after
    /// "from" (or, for Messages, "with").
    private static let nameMonths: Set<String> = ["april", "may", "june", "august"]

    private static let sentByMeCues = [
        "i sent", "did i send", "have i sent", "i texted", "did i text", "i messaged",
        "did i message", "sent by me",
    ]

    private static let receivedCues = ["receive", "received", "get", "got", "gotten"]

    /// Who a preposition names, per connector, in the order tried.
    private static let personPrepositions: [SourceConnectorKind: [(String, String)]] = [
        .appleMail: [("from", "sender"), ("to", "recipient")],
        .messages: [("from", "person"), ("with", "person"), ("to", "recipient")],
        .calendar: [("with", "attendee")],
    ]

    private static let nounsByKind: [SourceConnectorKind: [String]] = [
        .calendar: [
            "meeting", "meetings", "meet", "met", "event", "events", "appointment", "appointments",
            "calendar", "schedule", "agenda",
        ],
        .appleMail: ["email", "emails", "emailed", "e mail", "e mails", "mail", "mails", "mailed", "inbox"],
        .messages: [
            "message", "messages", "messaged", "texts", "texted", "text message", "text messages",
            "text from", "imessage", "imessages", "sms",
        ],
        .reminders: ["reminder", "reminders", "todo", "todos", "to do list", "to dos", "to do items"],
        .appleNotes: ["note", "notes"],
    ]

    /// Words that end a name: "from Riya about …", "with Riya tomorrow".
    private static let nameStopWords: Set<String> = [
        "about", "regarding", "re", "on", "in", "at", "during", "since", "before", "after", "until",
        "till", "by", "for", "and", "or", "but", "that", "which", "who", "where", "when", "what",
        "i", "me", "my", "myself", "we", "us", "our", "you", "your", "him", "her", "them", "it",
        "anyone", "someone", "everyone", "anybody", "somebody", "people", "is", "are", "was", "were",
        "do", "did", "does", "have", "has", "had", "this", "last", "next", "today", "tomorrow",
        "yesterday", "tonight", "please", "reply", "respond", "answer", "read", "send", "sent",
        "see", "follow", "check", "be", "get", "go", "the", "a", "an", "of", "with", "from", "to",
        "email", "emails", "mail", "message", "messages", "meeting", "meetings", "event", "events",
        "texts", "text", "lately", "recently", "so", "far", "yet", "still", "now",
    ]

    private static let folderStopWords: Set<String> = [
        "my", "the", "in", "from", "a", "an", "of", "notes", "note", "which", "what", "any", "all",
        "this", "that", "your", "our",
    ]

    /// Words that ask or connect but name no topic. A question whose other
    /// words are all in here, once dates, people and folders are set aside,
    /// is structured.
    static let structuralWords: Set<String> = {
        var words: Set<String> = [
            // question and auxiliary words
            "what", "which", "who", "whom", "whose", "when", "where", "how", "many", "much", "number",
            "count", "total", "is", "are", "was", "were", "be", "been", "being", "am", "do", "does",
            "did", "have", "has", "had", "having", "got", "get", "getting", "gotten", "can", "could",
            "would", "will", "should", "shall", "might", "must", "let", "s", "t", "d", "ll", "ve", "re", "m",
            // pronouns and determiners
            "i", "me", "my", "mine", "myself", "we", "us", "our", "you", "your", "it", "its", "they",
            "them", "their", "the", "a", "an", "any", "all", "some", "every", "each", "there", "here",
            "that", "this", "these", "those", "anything", "something", "everything", "nothing",
            "else", "other", "others", "one", "ones", "only", "just",
            // prepositions and connectives
            "of", "for", "on", "in", "at", "during", "from", "to", "with", "by", "since", "before",
            "after", "until", "till", "about", "and", "or", "so", "far", "up", "out", "off", "as",
            // requests
            "show", "list", "tell", "give", "find", "see", "look", "check", "display", "pull",
            "bring", "please", "know", "need", "want", "like", "remind",
            // time and status words
            "now", "currently", "already", "again", "ever", "still", "yet", "left", "right",
            "scheduled", "upcoming", "coming", "planned", "booked", "happening", "happen", "happened",
            "going", "set", "due", "overdue", "completed", "complete", "done", "finished", "finish",
            "open", "incomplete", "pending", "outstanding", "unfinished", "remaining", "not", "no",
            "checked", "ticked", "marked", "past", "late", "missed",
            "newest", "latest", "most", "recent", "recently", "lately", "oldest", "earliest", "first",
            "last", "next", "new", "old", "previous", "today", "tomorrow", "yesterday", "tonight",
            "week", "weekend", "month", "year", "day", "days", "time", "times", "date", "dates",
            // verbs of the connectors
            "received", "receive", "sent", "send", "wrote", "write", "written", "emailed", "texted",
            "messaged", "mailed", "came", "come", "arrived", "edited", "edit", "modified", "changed",
            "updated", "created", "made", "added", "saved", "meet", "met", "attend", "attending",
            "change", "update", "modify", "create", "make", "add", "save", "touch", "touched",
            // what a listing shows
            "subject", "subjects", "title", "titles", "name", "names", "called", "titled", "location",
            "attendee", "attendees", "sender", "senders", "folder", "folders", "list", "lists",
            // connector nouns
            "meeting", "meetings", "event", "events", "appointment", "appointments", "calendar",
            "schedule", "agenda", "email", "emails", "e", "mail", "mails", "inbox", "message",
            "messages", "text", "texts", "imessage", "imessages", "sms", "conversation",
            "conversations", "chat", "chats", "reminder", "reminders", "todo", "todos", "dos",
            "task", "tasks", "note", "notes", "apple", "connected", "indexed", "items", "item",
            // verbs of counting ("exchange" and "thread" can be topics:
            // Messages reads "threads" via kindStructuralWords and "we
            // exchange" as the verb; elsewhere they stay topics)
            "exchanged", "dated", "altogether", "overall",
        ]
        return words
    }()
}

extension StructuredDateFilter {
    /// From `now` on: what "next" or "upcoming" means for events.
    static func upcoming(now: Date, timeZone: TimeZone) -> StructuredDateFilter {
        let today = ConnectorMetadataDate.dayString(now, timeZone: timeZone)
        return StructuredDateFilter(
            named: DatePhraseRange(
                start: now, end: now, granularity: .span, firstDay: today, lastDay: today
            ),
            bound: .upcoming,
            timeZone: timeZone
        )
    }
}
