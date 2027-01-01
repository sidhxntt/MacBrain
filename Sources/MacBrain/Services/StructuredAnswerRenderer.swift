import Foundation

/// Writes the answer to a typed operation: a sentence with the count and the
/// resolved range in words, one cited line per item, a note on how an
/// ambiguous phrase was read, and the source cards. The items of a long list
/// behind a count go under a `disclosureHeading`, which the chat shows
/// closed (`AnswerPresentation`).
struct StructuredAnswerRenderer: Sendable {
    /// Opens the heading over items that are detail to the sentence before
    /// them ("### Show emails").
    static let disclosureHeading = "### Show "
    /// The most items listed openly under a count.
    static let openItems = 5

    let now: Date
    let timeZone: TimeZone
    /// Sentences added after the list: how a word was read, what the index
    /// covers.
    var notes: [String] = []

    init(now: Date, timeZone: TimeZone) {
        self.now = now
        self.timeZone = timeZone
    }

    /// A rendered answer and the evidence its citation IDs refer to.
    struct Rendered: Sendable {
        let text: String
        let evidence: [RetrievalEvidence]
        let documents: [ConnectorDocument]
    }

    // MARK: Per operation

    func events(_ result: StructuredQueryResult<CalendarEventItem>, query: EventQuery) -> Rendered {
        let noun = Self.plural(result.totalCount, "event", "events")
        let scope = [sentenceRange(query.range), query.attendee.map { "with \($0)" }]
            .compactMap { $0 }.joined(separator: " ")
        // "You had 3 events on Friday 18 December" once the whole range has passed.
        let verb = isPast(query.range) ? "You had" : "You have"
        return render(
            headline: headline(count: result.totalCount, noun: noun, qualifier: scope, verb: verb),
            emptyLine: "\(verb) no events\(Self.prefixed(scope)).",
            documents: result.items.map(\.document),
            totalCount: result.totalCount,
            range: query.range,
            kind: .calendar,
            order: query.order,
            listing: .init(query.presentation, noun: "events")
        ) { index in
            let item = result.items[index]
            var parts = [eventTime(item)]
            if let location = item.location { parts.append(location) }
            if let attendees = item.attendees { parts.append("with \(attendees)") }
            return parts.joined(separator: " · ")
        }
    }

    func mail(_ result: StructuredQueryResult<MailItem>, query: MailQuery) -> Rendered {
        let noun = Self.plural(result.totalCount, "email", "emails")
        let scope = [
            query.sender.map { "from \($0)" },
            query.recipient.map { "to \($0)" },
            sentenceRange(query.range),
        ].compactMap { $0 }.joined(separator: " ")
        // Mail someone sent the user was received; without a direction the
        // count may hold both, so it claims neither.
        let verb = switch query.direction {
        case .sent: "You sent"
        case .received: "You got"
        case .any: query.sender != nil && query.recipient == nil ? "You got" : "I found"
        }
        let isOneDay = query.range.map { $0.bound == .within && $0.named.firstDay == $0.named.lastDay } ?? false
        return render(
            headline: headline(count: result.totalCount, noun: noun, qualifier: scope, verb: verb),
            emptyLine: "\(verb) no emails\(Self.prefixed(scope))\(lastSyncClause(result.coverage)).",
            documents: result.items.map(\.document),
            totalCount: result.totalCount,
            range: query.range,
            kind: .appleMail,
            order: query.order,
            listing: .init(query.presentation, noun: "emails")
        ) { index in
            let item = result.items[index]
            var parts: [String] = []
            if query.direction == .sent {
                if let recipients = item.recipients { parts.append("to \(recipients)") }
            } else if let sender = item.senderDisplayName {
                parts.append("from \(sender)")
            }
            // The sentence already names the day.
            if let sent = item.sent { parts.append(isOneDay ? time(sent) : dateTime(sent)) }
            return parts.joined(separator: " · ")
        }
    }

    func messages(_ result: StructuredQueryResult<MessageConversationItem>, query: MessageQuery) -> Rendered {
        let conversations = Self.plural(result.totalCount, "conversation", "conversations")
        let scope = [query.person.map { "with \($0)" }, sentenceRange(query.range)]
            .compactMap { $0 }.joined(separator: " ")
        let headline: String
        if query.presentation == .count, query.countUnit == .messages,
           let messages = result.totalMessages, result.totalCount > 0 {
            // "How many messages …": the messages, then the conversation
            // days they are in; the user's own when they asked what they sent.
            let noun = Self.plural(messages, "message", "messages")
            let verb = query.byMe ? "You sent" : "I found"
            headline = "\(verb) \(messages) \(noun) in \(result.totalCount) \(conversations)\(Self.prefixed(scope))"
        } else {
            var noun = conversations
            if let messages = result.totalMessages, messages > 0 {
                noun += " (\(messages) \(messages == 1 ? "message" : "messages"))"
            }
            headline = self.headline(count: result.totalCount, noun: noun, qualifier: scope, verb: "I found")
        }
        return render(
            headline: headline,
            emptyLine: "I found no message conversations\(Self.prefixed(scope))\(lastSyncClause(result.coverage)).",
            documents: result.items.map(\.document),
            totalCount: result.totalCount,
            range: query.range,
            kind: .messages,
            order: query.order,
            listing: .init(query.presentation, noun: "conversations")
        ) { index in
            let item = result.items[index]
            var parts: [String] = []
            if let count = item.messageCount { parts.append("\(count) \(count == 1 ? "message" : "messages")") }
            if let first = item.firstMessage {
                let last = item.lastMessage.map { " – \(time($0))" } ?? ""
                parts.append("\(time(first))\(last)")
            }
            return parts.joined(separator: " · ")
        }
    }

    func reminders(_ result: StructuredQueryResult<ReminderItem>, query: ReminderQuery) -> Rendered {
        let adjective: String = switch query.status {
        case .any: ""
        case .incomplete: "open "
        case .completed: "completed "
        case .overdue: "overdue "
        }
        let noun = adjective + Self.plural(result.totalCount, "reminder", "reminders")
        let rangeVerb = query.status == .completed ? "completed" : "due"
        let scope = sentenceRange(query.range, verb: rangeVerb) ?? ""
        return render(
            headline: headline(count: result.totalCount, noun: noun, qualifier: scope, verb: "You have"),
            emptyLine: "You have no \(adjective)reminders\(Self.prefixed(scope)).",
            documents: result.items.map(\.document),
            totalCount: result.totalCount,
            range: query.range,
            kind: .reminders,
            order: query.order,
            listing: .init(query.presentation, noun: "reminders")
        ) { index in
            let item = result.items[index]
            var parts: [String] = []
            if item.isCompleted {
                parts.append(item.completedAt.map { "completed \(dateTime($0))" } ?? "completed")
            } else if let due = item.due {
                // A reminder with a date and no time is stored at local midnight.
                let isDateOnly = calendar.startOfDay(for: due) == due
                let overdue = isDateOnly ? due < calendar.startOfDay(for: now) : due < now
                parts.append("\(overdue ? "was due" : "due") \(isDateOnly ? dayText(due) : dateTime(due))")
            } else {
                parts.append("no due date")
            }
            if let list = item.list { parts.append("list: \(list)") }
            return parts.joined(separator: " · ")
        }
    }

    func notes(_ result: StructuredQueryResult<NoteItem>, query: NoteQuery) -> Rendered {
        let noun = Self.plural(result.totalCount, "note", "notes")
        let scope = [sentenceRange(query.range, verb: "modified"), query.folder.map { "in the \($0) folder" }]
            .compactMap { $0 }.joined(separator: " ")
        return render(
            headline: headline(count: result.totalCount, noun: noun, qualifier: scope, verb: "You have"),
            emptyLine: "You have no notes\(Self.prefixed(scope)).",
            documents: result.items.map(\.document),
            totalCount: result.totalCount,
            range: query.range,
            kind: .appleNotes,
            order: query.order,
            listing: .init(query.presentation, noun: "notes")
        ) { index in
            let item = result.items[index]
            var parts: [String] = []
            if let modified = item.modified { parts.append("modified \(dateTime(modified))") }
            if let folder = item.folder { parts.append("folder: \(folder)") }
            return parts.joined(separator: " · ")
        }
    }

    func photos(_ result: StructuredQueryResult<PhotoItem>, query: PhotoQuery) -> Rendered {
        let noun: String
        switch query.mediaType {
        case "Video": noun = Self.plural(result.totalCount, "video", "videos")
        case "Photo": noun = Self.plural(result.totalCount, "photo", "photos")
        default:
            // Every item counts; when they are of several types the split
            // follows ("12 items (10 photos, 2 videos)"). Items indexed
            // without a type are named too, so the split adds up to the
            // total; when no item has a type they are all called photos.
            var types = result.breakdown.filter { $0.value > 0 }
            let untyped = result.totalCount - types.values.reduce(0, +)
            if untyped > 0, !types.isEmpty { types[Self.untypedMedia] = untyped }
            if types.count > 1 || types.keys.contains(where: { $0 != "Photo" }) {
                noun = Self.plural(result.totalCount, "item", "items") + " (" + Self.mediaSplit(types) + ")"
            } else {
                noun = Self.plural(result.totalCount, "photo", "photos")
            }
        }
        let scope = sentenceRange(query.range, verb: "taken") ?? ""
        return render(
            headline: headline(count: result.totalCount, noun: noun, qualifier: scope, verb: "You have"),
            emptyLine: "You have no \(query.mediaType == "Video" ? "videos" : "photos")\(Self.prefixed(scope)).",
            documents: result.items.map(\.document),
            totalCount: result.totalCount,
            range: query.range,
            kind: .photos,
            order: query.order,
            listing: .init(query.presentation, noun: query.mediaType == "Video" ? "videos" : "photos")
        ) { index in
            let item = result.items[index]
            var parts: [String] = []
            if let created = item.created { parts.append("taken \(dateTime(created))") }
            if item.isFavorite { parts.append("favorite") }
            return parts.joined(separator: " · ")
        }
    }

    /// The `mediaSplit` key of items indexed without a media type: never a
    /// stored value, which is never empty.
    private static let untypedMedia = ""

    /// "10 photos, 2 videos": most common type first.
    private static func mediaSplit(_ counts: [String: Int]) -> String {
        counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .map { type, count in
                let (singular, plural) = switch type {
                case "Photo": ("photo", "photos")
                case "Video": ("video", "videos")
                case "Audio": ("audio item", "audio items")
                case untypedMedia: ("item of unknown type", "items of unknown type")
                default: ("other item", "other items")
                }
                return "\(count) \(count == 1 ? singular : plural)"
            }
            .joined(separator: ", ")
    }

    // MARK: Shared

    private func headline(count: Int, noun: String, qualifier: String, verb: String) -> String {
        "\(verb) \(count) \(noun)\(Self.prefixed(qualifier))"
    }

    /// How the items under the sentence are listed.
    private struct Listing {
        /// The question asked how many, not which.
        let isCount: Bool
        let noun: String

        init(_ presentation: StructuredPresentation, noun: String) {
            isCount = presentation == .count
            self.noun = noun
        }
    }

    /// - Parameter details: What follows the title in an item's line.
    private func render(
        headline: String,
        emptyLine: String,
        documents: [ConnectorDocument],
        totalCount: Int,
        range: StructuredDateFilter?,
        kind: SourceConnectorKind,
        order: StructuredOrder,
        listing: Listing,
        details: (Int) -> String
    ) -> Rendered {
        var paragraphs: [String] = []
        let shown = documents.count
        let isDisclosed = listing.isCount && shown > Self.openItems
        if documents.isEmpty {
            paragraphs.append(emptyLine)
        } else if isDisclosed {
            paragraphs.append("\(headline).")
        } else {
            if totalCount > shown {
                let rest = switch (order, shown) {
                case (.oldestFirst, 1): "The first is:"
                case (.oldestFirst, _): "The first \(shown) are:"
                case (.newestFirst, 1): "The most recent is:"
                case (.newestFirst, _): "The \(shown) most recent are:"
                }
                paragraphs.append("\(headline). \(rest)")
            } else {
                paragraphs.append("\(headline):")
            }
        }
        var evidence: [RetrievalEvidence] = []
        var lines: [String] = []
        for (index, document) in documents.enumerated() {
            let citationID = "S\(index + 1)"
            // As in the source card, so the two can be matched up again.
            let title = document.title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let line = [title.isEmpty ? "(no title)" : title, details(index)]
                .filter { !$0.isEmpty }.joined(separator: AnswerRecordParser.separator)
            lines.append("- \(line) [\(citationID)]")
            evidence.append(Self.evidence(for: document, kind: kind, citationID: citationID))
        }
        let remarks = [ambiguityNote(range)].compactMap { $0 } + notes
        if isDisclosed {
            // What qualifies the count stays next to it, before the detail.
            paragraphs += remarks
            var heading = [Self.disclosureHeading + listing.noun]
            if totalCount > shown {
                heading.append(order == .oldestFirst ? "The first \(shown) of \(totalCount):" : "The \(shown) most recent of \(totalCount):")
            }
            paragraphs.append((heading + lines).joined(separator: "\n"))
        } else {
            if !lines.isEmpty { paragraphs.append(lines.joined(separator: "\n")) }
            paragraphs += remarks
        }
        var text = paragraphs.joined(separator: "\n\n")
        let sources = CitationValidator.renderedSources(for: evidence)
        if !sources.isEmpty { text += "\n\n" + sources }
        return Rendered(text: text, evidence: evidence, documents: documents)
    }

    /// The resolved range in words, days written out: "on Friday 25
    /// December", "between Monday 14 December and Sunday 20 December",
    /// "since Monday 1 June", …, after `verb` when given.
    func sentenceRange(_ range: StructuredDateFilter?, verb: String? = nil) -> String? {
        guard let range else { return nil }
        let first = day(range.named.firstDay, writtenOut: true)
        let last = day(range.named.lastDay, writtenOut: true)
        let text: String = switch range.bound {
        case .within:
            range.named.firstDay == range.named.lastDay ? "on \(first)" : "between \(first) and \(last)"
        case .since: "since \(first)"
        case .after: "after \(last)"
        case .before: "before \(first)"
        case .until: "up to and including \(last)"
        case .upcoming: "coming up"
        }
        return verb.map { "\($0) \(text)" } ?? text
    }

    /// The answer when `range` lies wholly outside what the index covers,
    /// in place of an empty list that would claim there is nothing.
    func outsideCoverage(_ range: StructuredDateFilter?, coverage: StructuredCoverage, kind: SourceConnectorKind) -> String? {
        guard let indexed = coverage.indexed else { return nil }
        let lower = range?.lowerBound ?? .distantPast
        let upper = range?.upperBound ?? .distantFuture
        guard upper <= indexed.start || lower >= indexed.end else { return nil }
        return "\(coveredSpan(indexed, kind: kind)) That period is outside it, so I can’t tell what it held."
    }

    /// Notes for a range that reaches past what the index covers in full.
    func coverageNotes(_ range: StructuredDateFilter?, coverage: StructuredCoverage, kind: SourceConnectorKind) -> [String] {
        var notes: [String] = []
        let lower = range?.lowerBound ?? .distantPast
        let upper = range?.upperBound ?? .distantFuture
        if let indexed = coverage.indexed, lower < indexed.start || upper > indexed.end {
            notes.append("\(coveredSpan(indexed, kind: kind)) Anything outside it is not included.")
        }
        if kind == .calendar, let detail = coverage.recurringDetail,
           range != nil, lower < detail.start || upper > detail.end {
            let last = detail.end.addingTimeInterval(-1)
            notes.append(
                "Repeating events are listed by occurrence only from \(dayText(detail.start)) to \(dayText(last)); "
                    + "outside that each one appears once, at its next occurrence."
            )
        }
        if coverage.mayBeIncomplete {
            notes.append("A sync is still running, so the newest items may be missing.")
        }
        if let limit = coverage.candidateLimitReached {
            let count = Self.grouped(limit)
            notes.append("More than \(count) items matched, so I read only the first \(count) and the count may be incomplete.")
        }
        return notes
    }

    /// ", as of the last sync 2 hours ago": an empty Mail or Messages list
    /// holds only up to the last sync, and new mail or texts keep arriving.
    func lastSyncClause(_ coverage: StructuredCoverage) -> String {
        guard let lastSync = coverage.lastSync else { return "" }
        return ", as of the last sync \(elapsedText(since: lastSync))"
    }

    /// "a moment ago", "5 minutes ago", "1 hour ago", "3 days ago".
    func elapsedText(since date: Date) -> String {
        let minutes = Int(max(0, now.timeIntervalSince(date)) / 60)
        if minutes < 1 { return "a moment ago" }
        if minutes < 60 { return "\(minutes) \(minutes == 1 ? "minute" : "minutes") ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours) \(hours == 1 ? "hour" : "hours") ago" }
        let days = hours / 24
        return "\(days) \(days == 1 ? "day" : "days") ago"
    }

    private static func grouped(_ number: Int) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: number)) ?? String(number)
    }

    private func coveredSpan(_ indexed: DateInterval, kind: SourceConnectorKind) -> String {
        if indexed.end == .distantFuture {
            return "Only \(kind.displayName) items from \(dayText(indexed.start)) on are indexed."
        }
        let last = indexed.end.addingTimeInterval(-1)
        return "\(kind.displayName) is indexed from \(dayText(indexed.start)) to \(dayText(last))."
    }

    /// The whole range is before now.
    private func isPast(_ range: StructuredDateFilter?) -> Bool {
        guard let range, let upper = range.upperBound else { return false }
        return upper <= now
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    /// Which reading of an ambiguous weekday phrase the answer used.
    func ambiguityNote(_ range: StructuredDateFilter?) -> String? {
        guard let range, let ambiguity = range.named.ambiguity else { return nil }
        let phrase = range.phrase.map { "“\($0)”" } ?? "That day"
        let used = day(range.named.firstDay)
        let other = day(ConnectorMetadataDate.dayString(ambiguity.alternative.start, timeZone: range.timeZone))
        switch ambiguity.kind {
        case .nextWeekdayMeansNextWeek:
            return "I read \(phrase) as \(used), in next week. If you meant the coming one, that is \(other)."
        case .lastWeekdayMeansLatest:
            return "I read \(phrase) as \(used), the most recent one. If you meant the one in last week, that is \(other)."
        }
    }

    private func eventTime(_ item: CalendarEventItem) -> String {
        if let startDay = item.startDay {
            let endDay = item.endDay ?? startDay
            return endDay == startDay ? "\(day(startDay)), all day" : "\(day(startDay)) – \(day(endDay)), all day"
        }
        guard let start = item.start else { return "time unknown" }
        guard let end = item.end, end > start else { return dateTime(start) }
        let sameDay = ConnectorMetadataDate.dayString(start, timeZone: timeZone)
            == ConnectorMetadataDate.dayString(end, timeZone: timeZone)
        return sameDay ? "\(dateTime(start))–\(time(end))" : "\(dateTime(start)) – \(dateTime(end))"
    }

    // MARK: Formatting

    /// "Fri 25 Dec", with the year when it is not the current one.
    private func day(_ isoDay: String, writtenOut: Bool = false) -> String {
        let strategy = Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day()
        guard let date = try? Date(isoDay, strategy: strategy) else { return isoDay }
        return dayText(date, writtenOut: writtenOut)
    }

    private func dayText(_ date: Date, writtenOut: Bool = false) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        let sameYear = ConnectorMetadataDate.dayString(date, timeZone: timeZone).prefix(4)
            == ConnectorMetadataDate.dayString(now, timeZone: timeZone).prefix(4)
        formatter.dateFormat = (writtenOut ? "EEEE d MMMM" : "EEE d MMM") + (sameYear ? "" : " yyyy")
        return formatter.string(from: date)
    }

    private func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    private func dateTime(_ date: Date) -> String { "\(dayText(date)), \(time(date))" }

    private static func plural(_ count: Int, _ singular: String, _ plural: String) -> String {
        count == 1 ? singular : plural
    }

    private static func prefixed(_ text: String) -> String { text.isEmpty ? "" : " \(text)" }

    /// A listed document as a source card. Its excerpt is the start of the
    /// document, for the card's preview.
    private static func evidence(
        for document: ConnectorDocument,
        kind: SourceConnectorKind,
        citationID: String
    ) -> RetrievalEvidence {
        let location = CitationSourceLocation.resolve(
            sourceType: kind.rawValue,
            externalID: document.externalID,
            metadata: document.metadata
        )
        let excerpt = String(document.text.prefix(600))
        return RetrievalEvidence(
            citationID: citationID,
            chunkID: document.id,
            sourceTitle: document.title,
            sourceType: kind.rawValue,
            sourcePath: location.reference,
            sourceDate: document.modifiedAt ?? document.createdAt,
            excerpt: excerpt,
            startOffset: 0,
            endOffset: excerpt.utf16.count,
            pageNumber: nil,
            score: 1,
            sourceURL: location.url,
            metadata: document.metadata
        ).maskingSecrets()
    }
}
