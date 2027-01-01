import Foundation

/// Typed structured operations over the verified index, one function per
/// question shape, with named arguments. This is the surface a future tool
/// layer would call; nothing here decides when to call it.
///
/// Every operation goes through `structuredDocuments(kind:scope:…)`, so it
/// sees only sources that are authorised, verified and inside an explicit
/// `scope`, like every other question path.
extension LocalSourceRepository {
    /// Calendar events overlapping `range` (all of them when nil) with an
    /// attendee named `attendee`, or with that name as whole words of the
    /// title ("1:1 Riya"). With `topic`, only events with it in the title.
    func events(
        in range: StructuredDateFilter?,
        attendee: String? = nil,
        topic: String? = nil,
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
        }
        let filter = StructuredDocumentFilter(
            predicates: predicates,
            refinements: Self.names(attendee, keys: ["attendees"], titleTokens: true)
                + (topic.map { [.titleHolds(words: $0)] } ?? []),
            orderKey: "start",
            order: order
        )
        return await structuredDocuments(kind: .calendar, scope: scope, filter: filter, limit: limit, now: now)
            .mapItems(CalendarEventItem.init)
    }

    /// Emails sent in `range` (any time when nil) from a sender and to a
    /// recipient with the names or addresses given.
    func mail(
        from sender: String?,
        to recipient: String? = nil,
        direction: MailDirection = .any,
        in range: StructuredDateFilter?,
        order: StructuredOrder = .newestFirst,
        limit: Int = StructuredQueryLimits.defaultItems,
        scope: Set<SourceConnectorKind>? = nil,
        now: Date = .now
    ) async -> StructuredQueryExecution<MailItem> {
        let filter = StructuredDocumentFilter(
            predicates: Self.instant("sentDate", in: range),
            refinements: Self.names(sender, keys: ["sender", "senderName"])
                + Self.names(recipient, keys: ["recipients"])
                + (direction == .any ? [] : [.mailDirection(direction)]),
            orderKey: "sentDate",
            order: order
        )
        return await structuredDocuments(kind: .appleMail, scope: scope, filter: filter, limit: limit, now: now)
            .mapItems(MailItem.init)
    }

    /// Conversation days from `range` with a person named `person`. With
    /// `byMe`, only conversations the user wrote in, and the total counts
    /// the user's own messages.
    func messages(
        from person: String?,
        in range: StructuredDateFilter?,
        byMe: Bool = false,
        order: StructuredOrder = .newestFirst,
        limit: Int = StructuredQueryLimits.defaultItems,
        scope: Set<SourceConnectorKind>? = nil,
        now: Date = .now
    ) async -> StructuredQueryExecution<MessageConversationItem> {
        let filter = StructuredDocumentFilter(
            predicates: Self.instant("date", in: range),
            refinements: Self.names(person, keys: ["senderOrHandle", "senders", "participants", "chatName"])
                + (byMe ? [.writtenByMe] : []),
            orderKey: "date",
            order: order,
            sumKey: "messageCount",
            sumsMessagesByMe: byMe
        )
        return await structuredDocuments(kind: .messages, scope: scope, filter: filter, limit: limit, now: now)
            .mapItems(MessageConversationItem.init)
    }

    /// Reminders with `status` whose due date is in `range`; for
    /// `.completed` the range applies to the completion date. A reminder
    /// with a date and no time (due at local midnight) is overdue only from
    /// the next day.
    func reminders(
        status: ReminderStatus,
        dueIn range: StructuredDateFilter?,
        order: StructuredOrder = .oldestFirst,
        limit: Int = StructuredQueryLimits.defaultItems,
        scope: Set<SourceConnectorKind>? = nil,
        now: Date = .now,
        timeZone: TimeZone = .current
    ) async -> StructuredQueryExecution<ReminderItem> {
        var predicates: [StructuredDocumentPredicate] = []
        var refinements: [StructuredRefinement] = []
        var orderKey = "due"
        switch status {
        case .any:
            predicates += Self.instant("due", in: range)
        case .incomplete:
            predicates.append(.equals(key: "completed", value: "false"))
            predicates += Self.instant("due", in: range)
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
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            refinements.append(.notDateOnlyFrom(startOfToday: calendar.startOfDay(for: now), timeZone: timeZone))
        case .completed:
            predicates.append(.equals(key: "completed", value: "true"))
            orderKey = "completedAt"
            predicates += Self.instant("completedAt", in: range)
        }
        let filter = StructuredDocumentFilter(
            predicates: predicates, refinements: refinements, orderKey: orderKey, order: order
        )
        return await structuredDocuments(kind: .reminders, scope: scope, filter: filter, limit: limit, now: now)
            .mapItems(ReminderItem.init)
    }

    /// Notes last modified in `range`, in a folder named `folder`.
    func notes(
        modifiedIn range: StructuredDateFilter?,
        folder: String? = nil,
        order: StructuredOrder = .newestFirst,
        limit: Int = StructuredQueryLimits.defaultItems,
        scope: Set<SourceConnectorKind>? = nil,
        now: Date = .now
    ) async -> StructuredQueryExecution<NoteItem> {
        let filter = StructuredDocumentFilter(
            predicates: Self.instant("modified", in: range),
            refinements: Self.names(folder, keys: ["folder"]),
            orderKey: "modified",
            order: order
        )
        return await structuredDocuments(kind: .appleNotes, scope: scope, filter: filter, limit: limit, now: now)
            .mapItems(NoteItem.init)
    }

    /// Photos library items captured in `range` (any time when nil), of
    /// `mediaType` ("Photo", "Video") when given. The total is broken down
    /// by media type, so a count can say how many are photos and videos.
    func photos(
        takenIn range: StructuredDateFilter?,
        mediaType: String? = nil,
        order: StructuredOrder = .newestFirst,
        limit: Int = StructuredQueryLimits.defaultItems,
        scope: Set<SourceConnectorKind>? = nil,
        now: Date = .now
    ) async -> StructuredQueryExecution<PhotoItem> {
        var predicates = Self.instant("created", in: range)
        if let mediaType { predicates.append(.equals(key: "mediaType", value: mediaType)) }
        let filter = StructuredDocumentFilter(
            predicates: predicates,
            orderKey: "created",
            order: order,
            breakdownKey: "mediaType"
        )
        return await structuredDocuments(kind: .photos, scope: scope, filter: filter, limit: limit, now: now)
            .mapItems(PhotoItem.init)
    }

    /// A UTC instant under `key` inside `range`. Without a range nothing is
    /// required, so items whose date is not yet in the UTC form still list.
    private static func instant(_ key: String, in range: StructuredDateFilter?) -> [StructuredDocumentPredicate] {
        guard let range else { return [] }
        return [.instant(
            key: key,
            atOrAfter: range.lowerBound.map(ConnectorMetadataDate.instantString),
            before: range.upperBound.map(ConnectorMetadataDate.instantString)
        )]
    }

    /// A name refinement, or none when there is no name.
    private static func names(_ text: String?, keys: [String], titleTokens: Bool = false) -> [StructuredRefinement] {
        guard let text, !StructuredNameMatcher.tokens(text).isEmpty else { return [] }
        return [.names(query: text, keys: keys, titleTokens: titleTokens)]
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
                    capturedAt: result.capturedAt,
                    coverage: result.coverage,
                    breakdown: result.breakdown,
                    sourceIDs: result.sourceIDs
                ),
                sourceKinds: kinds
            )
        case .notConnected(let kinds): .notConnected(requestedKinds: kinds)
        case .permissionNeeded(let kinds): .permissionNeeded(sourceKinds: kinds)
        case .paused(let kinds): .paused(sourceKinds: kinds)
        case .indexUnavailable(let kinds): .indexUnavailable(sourceKinds: kinds)
        case .failed(let message): .failed(message)
        }
    }
}
