import Foundation

/// Typed structured operations over the verified index, one function per
/// question shape, with named arguments. This is the surface a future tool
/// layer would call; nothing here decides when to call it.
///
/// Every operation goes through `structuredDocuments(kind:scope:…)`, so it
/// sees only sources that are authorised, verified and inside an explicit
/// `scope`, like every other question path.
extension LocalSourceRepository {
    /// Calendar events overlapping `range` (all of them when nil) whose
    /// attendees or title mention every word of `attendee`.
    func events(
        in range: StructuredDateFilter?,
        attendee: String? = nil,
        order: StructuredOrder = .oldestFirst,
        limit: Int = StructuredQueryLimits.defaultItems,
        scope: Set<SourceConnectorKind>? = nil,
        now: Date = .now
    ) async -> StructuredQueryExecution<CalendarEventItem> {
        var predicates: [StructuredDocumentPredicate] = [.notDuplicateSeries]
        if let range {
            predicates.append(.eventOverlaps(
                lower: range.lowerBound.map(ConnectorMetadataDate.instantString),
                upper: range.upperBound.map(ConnectorMetadataDate.instantString),
                lowerDay: range.lowerDay,
                upperDayExclusive: range.upperDayExclusive
            ))
        } else {
            predicates.append(.instant(key: "start", atOrAfter: nil, before: nil))
        }
        if let words = Self.words(attendee) {
            predicates.append(.mentions(words: words, keys: ["attendees"], title: true))
        }
        let filter = StructuredDocumentFilter(predicates: predicates, orderKey: "start", order: order)
        return await structuredDocuments(kind: .calendar, scope: scope, filter: filter, limit: limit, now: now)
            .mapItems(CalendarEventItem.init)
    }

    /// Emails sent in `range` from a sender and to a recipient whose name or
    /// address mention every word given.
    func mail(
        from sender: String?,
        to recipient: String? = nil,
        in range: StructuredDateFilter?,
        order: StructuredOrder = .newestFirst,
        limit: Int = StructuredQueryLimits.defaultItems,
        scope: Set<SourceConnectorKind>? = nil,
        now: Date = .now
    ) async -> StructuredQueryExecution<MailItem> {
        var predicates = [Self.instant("sentDate", in: range)]
        if let words = Self.words(sender) {
            predicates.append(.mentions(words: words, keys: ["sender", "senderName"], title: false))
        }
        if let words = Self.words(recipient) {
            predicates.append(.mentions(words: words, keys: ["recipients"], title: false))
        }
        let filter = StructuredDocumentFilter(predicates: predicates, orderKey: "sentDate", order: order)
        return await structuredDocuments(kind: .appleMail, scope: scope, filter: filter, limit: limit, now: now)
            .mapItems(MailItem.init)
    }

    /// Conversation days from `range` with a person whose name or handle
    /// mentions every word of `person`.
    func messages(
        from person: String?,
        in range: StructuredDateFilter?,
        order: StructuredOrder = .newestFirst,
        limit: Int = StructuredQueryLimits.defaultItems,
        scope: Set<SourceConnectorKind>? = nil,
        now: Date = .now
    ) async -> StructuredQueryExecution<MessageConversationItem> {
        var predicates = [Self.instant("date", in: range)]
        if let words = Self.words(person) {
            predicates.append(.mentions(
                words: words,
                keys: ["senderOrHandle", "senders", "participants", "chatName"],
                title: false
            ))
        }
        let filter = StructuredDocumentFilter(
            predicates: predicates, orderKey: "date", order: order, sumKey: "messageCount"
        )
        return await structuredDocuments(kind: .messages, scope: scope, filter: filter, limit: limit, now: now)
            .mapItems(MessageConversationItem.init)
    }

    /// Reminders with `status` whose due date is in `range`; for
    /// `.completed` the range applies to the completion date.
    func reminders(
        status: ReminderStatus,
        dueIn range: StructuredDateFilter?,
        order: StructuredOrder = .oldestFirst,
        limit: Int = StructuredQueryLimits.defaultItems,
        scope: Set<SourceConnectorKind>? = nil,
        now: Date = .now
    ) async -> StructuredQueryExecution<ReminderItem> {
        var predicates: [StructuredDocumentPredicate] = []
        var orderKey = "due"
        switch status {
        case .any:
            if let range { predicates.append(Self.instant("due", in: range)) }
        case .incomplete:
            predicates.append(.equals(key: "completed", value: "false"))
            if let range { predicates.append(Self.instant("due", in: range)) }
        case .overdue:
            predicates.append(.equals(key: "completed", value: "false"))
            let nowInstant = ConnectorMetadataDate.instantString(now)
            let upper = range?.upperBound.map(ConnectorMetadataDate.instantString).map { min($0, nowInstant) }
                ?? nowInstant
            predicates.append(.instant(
                key: "due",
                atOrAfter: range?.lowerBound.map(ConnectorMetadataDate.instantString),
                before: upper
            ))
        case .completed:
            predicates.append(.equals(key: "completed", value: "true"))
            orderKey = "completedAt"
            if let range { predicates.append(Self.instant("completedAt", in: range)) }
        }
        let filter = StructuredDocumentFilter(predicates: predicates, orderKey: orderKey, order: order)
        return await structuredDocuments(kind: .reminders, scope: scope, filter: filter, limit: limit, now: now)
            .mapItems(ReminderItem.init)
    }

    /// Notes last modified in `range`, in a folder whose name mentions every
    /// word of `folder`.
    func notes(
        modifiedIn range: StructuredDateFilter?,
        folder: String? = nil,
        order: StructuredOrder = .newestFirst,
        limit: Int = StructuredQueryLimits.defaultItems,
        scope: Set<SourceConnectorKind>? = nil,
        now: Date = .now
    ) async -> StructuredQueryExecution<NoteItem> {
        var predicates: [StructuredDocumentPredicate] = []
        if let range { predicates.append(Self.instant("modified", in: range)) }
        if let words = Self.words(folder) {
            predicates.append(.mentions(words: words, keys: ["folder"], title: false))
        }
        let filter = StructuredDocumentFilter(predicates: predicates, orderKey: "modified", order: order)
        return await structuredDocuments(kind: .appleNotes, scope: scope, filter: filter, limit: limit, now: now)
            .mapItems(NoteItem.init)
    }

    /// A UTC instant under `key`, inside `range` when there is one.
    private static func instant(_ key: String, in range: StructuredDateFilter?) -> StructuredDocumentPredicate {
        .instant(
            key: key,
            atOrAfter: range?.lowerBound.map(ConnectorMetadataDate.instantString),
            before: range?.upperBound.map(ConnectorMetadataDate.instantString)
        )
    }

    /// The words of a person or folder filter, or nil when there are none.
    private static func words(_ text: String?) -> [String]? {
        let words = (text ?? "").split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
        return words.isEmpty ? nil : words
    }
}

extension StructuredQueryExecution where Item == ConnectorDocument {
    func mapItems<Mapped: Equatable & Sendable>(_ transform: (ConnectorDocument) -> Mapped) -> StructuredQueryExecution<Mapped> {
        switch self {
        case .result(let result, let kinds):
            .result(
                StructuredQueryResult(
                    items: result.items.map(transform),
                    totalCount: result.totalCount,
                    totalMessages: result.totalMessages,
                    capturedAt: result.capturedAt
                ),
                sourceKinds: kinds
            )
        case .notConnected(let kinds): .notConnected(requestedKinds: kinds)
        case .permissionNeeded(let kinds): .permissionNeeded(sourceKinds: kinds)
        case .indexUnavailable(let kinds): .indexUnavailable(sourceKinds: kinds)
        case .failed(let message): .failed(message)
        }
    }
}
