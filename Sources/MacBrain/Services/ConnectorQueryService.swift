import Foundation

struct ConnectorQueryService: Sendable {
    let repository: LocalSourceRepository
    private let now: @Sendable () -> Date
    /// The zone whose days and clock times answers are given in.
    private let timeZone: @Sendable () -> TimeZone

    init(
        repository: LocalSourceRepository,
        now: @escaping @Sendable () -> Date = { PipelineClock.now },
        timeZone: @escaping @Sendable () -> TimeZone = { .current }
    ) {
        self.repository = repository
        self.now = now
        self.timeZone = timeZone
    }

    /// A rendered connector answer and the documents it lists, if any.
    struct Answer: Sendable {
        let text: String
        let documents: [ConnectorDocument]
        /// The listed documents as cited evidence, `[S1]`… in `text`. Empty
        /// for operations whose answers carry no citation markers.
        var evidence: [RetrievalEvidence] = []
        /// The sources `text` was read from, whether or not it lists them.
        /// Empty for a reply that says why nothing was read.
        var usedSourceIDs: Set<UUID> = []
        /// Set when a typed operation found nothing to answer with: the
        /// question goes to evidence search in this scope instead, and
        /// `text` is not shown.
        var fallbackScope: FallbackScope?
    }

    /// The scope evidence search runs in after a typed operation found nothing.
    struct FallbackScope: Equatable, Sendable {
        let kinds: Set<SourceConnectorKind>?
    }

    func response(
        for operation: ConnectorQueryOperation,
        scope: Set<SourceConnectorKind>?
    ) async -> String {
        await answer(for: operation, scope: scope).text
    }

    func answer(
        for operation: ConnectorQueryOperation,
        scope: Set<SourceConnectorKind>?
    ) async -> Answer {
        if case .structured(let structured) = operation {
            return await answer(for: structured, scope: scope)
        }
        let timeZone = timeZone()
        let execution = await repository.executeConnectorQuery(
            operation,
            scope: scope,
            now: now(),
            timeZone: timeZone
        )
        var documents = [ConnectorDocument]()
        var usedSourceIDs = Set<UUID>()
        if case .result(let result, _) = execution {
            if result.operation != .count { documents = result.documents }
            // A count, or finding nothing, says something of every source
            // queried; a listed record only of its own.
            usedSourceIDs = documents.isEmpty ? result.sourceIDs : Set(documents.map(\.connectorID))
        }
        return Answer(
            text: SecretRedactor.redact(Self.text(for: execution, timeZone: timeZone)),
            documents: documents,
            usedSourceIDs: usedSourceIDs
        )
    }

    private static func text(for execution: ConnectorQueryExecution, timeZone: TimeZone) -> String {
        switch execution {
        case .result(let result, let sourceKinds):
            return Self.render(result, sourceKinds: sourceKinds, timeZone: timeZone)
        case .notConnected(let requestedKinds):
            if requestedKinds.isEmpty {
                return "No searchable connector is connected yet. Connect a source, then let its first index finish."
            }
            return "\(Self.kindList(requestedKinds)) isn’t connected. Connect it in Sources first."
        case .permissionNeeded(let sourceKinds):
            return "\(Self.kindList(sourceKinds)) needs permission and is not searchable until access is restored."
        case .paused(let sourceKinds):
            return "\(Self.kindList(sourceKinds)) is paused. Resume it in Sources to search it."
        case .indexUnavailable(let sourceKinds):
            return "\(Self.kindList(sourceKinds)) is still building its first searchable index. I can answer after that index is verified."
        case .failed(let message):
            return "I couldn’t read the verified local index: \(message)"
        }
    }

    private static func render(
        _ result: ConnectorQueryResult,
        sourceKinds: Set<SourceConnectorKind>,
        timeZone: TimeZone
    ) -> String {
        switch result.operation {
        case .count:
            return renderCount(result.totalCount ?? 0, sourceKinds: sourceKinds)
        case .newest:
            return renderDocuments(
                result.documents,
                emptyDescription: "The verified index has no matching items.",
                dateLabel: "Modified",
                metadataDateKey: nil
            )
        case .oldest:
            return renderDocuments(
                result.documents,
                emptyDescription: "The verified index has no matching items.",
                dateLabel: "Modified",
                metadataDateKey: nil
            )
        case .nextEvent:
            return renderDocuments(
                result.documents,
                emptyDescription: "The verified Calendar index has no future event.",
                dateLabel: "Starts",
                metadataDateKey: "start",
                now: result.capturedAt,
                timeZone: timeZone
            )
        case .firstDueReminder:
            return renderDocuments(
                result.documents,
                emptyDescription: "The verified Reminders index has no incomplete reminder with a due date.",
                dateLabel: "Due",
                metadataDateKey: "due",
                now: result.capturedAt,
                timeZone: timeZone
            )
        case .structured:
            // Answered by `answer(for: StructuredOperation, …)`.
            return ""
        }
    }

    // MARK: Typed operations

    /// Calls the typed repository function the operation names, with its
    /// arguments, and renders what it returns.
    ///
    /// `scope` is the scope the question named explicitly (nil when only its
    /// nouns pointed at the connector). When nothing matches:
    /// - a question with only date or status filters, inside what the index
    ///   covers, is answered: the empty list or zero count is the answer;
    /// - a period the index does not cover is answered with what it covers;
    /// - a person or folder that matched nothing, or a source still syncing,
    ///   goes to evidence search (`fallbackScope`): in the named scope, or
    ///   unscoped (acceptance applies) when only a noun implied the source.
    func answer(for operation: StructuredOperation, scope: Set<SourceConnectorKind>?) async -> Answer {
        let now = now()
        let timeZone = timeZone()
        var renderer = StructuredAnswerRenderer(now: now, timeZone: timeZone)
        let fallback = FallbackScope(kinds: scope.map { $0.intersection([operation.kind]) })
        let kind = operation.kind
        switch operation {
        case .events(let query):
            let execution = await repository.events(
                in: query.range, attendee: query.attendee, order: query.order,
                limit: query.limit, scope: scope, now: now
            )
            return finish(execution, kind: kind, range: query.range, hasNames: query.attendee != nil,
                          scope: scope, fallback: fallback, renderer: renderer) { $0.events($1, query: query) }
        case .mail(var query):
            var execution = await repository.mail(
                from: query.sender, to: query.recipient, direction: query.direction, in: query.range, order: query.order,
                limit: query.limit, scope: scope, now: now
            )
            if let month = query.monthIfNoSender, let sender = query.sender, Self.isEmpty(execution) {
                // No one called "June" wrote: it was the month.
                query.sender = nil
                query.range = month
                execution = await repository.mail(
                    from: nil, to: query.recipient, direction: query.direction, in: month, order: query.order,
                    limit: query.limit, scope: scope, now: now
                )
                renderer.notes.append("No email is from anyone called “\(sender)”, so I read it as the month.")
            }
            return finish(execution, kind: kind, range: query.range,
                          hasNames: query.sender != nil || query.recipient != nil,
                          scope: scope, fallback: fallback, renderer: renderer) { $0.mail($1, query: query) }
        case .messages(var query):
            var execution = await repository.messages(
                from: query.person, in: query.range, byMe: query.byMe, order: query.order,
                limit: query.limit, scope: scope, now: now
            )
            if let month = query.monthIfNoSender, let person = query.person, Self.isEmpty(execution) {
                query.person = nil
                query.range = month
                execution = await repository.messages(
                    from: nil, in: month, byMe: query.byMe, order: query.order,
                    limit: query.limit, scope: scope, now: now
                )
                renderer.notes.append("No conversation is with anyone called “\(person)”, so I read it as the month.")
            }
            return finish(execution, kind: kind, range: query.range, hasNames: query.person != nil,
                          scope: scope, fallback: fallback, renderer: renderer) { $0.messages($1, query: query) }
        case .reminders(let query):
            let execution = await repository.reminders(
                status: query.status, dueIn: query.range, order: query.order,
                limit: query.limit, scope: scope, now: now, timeZone: timeZone
            )
            return finish(execution, kind: kind, range: query.range, hasNames: false,
                          scope: scope, fallback: fallback, renderer: renderer) { $0.reminders($1, query: query) }
        case .notes(let query):
            let execution = await repository.notes(
                modifiedIn: query.range, folder: query.folder, order: query.order,
                limit: query.limit, scope: scope, now: now
            )
            return finish(execution, kind: kind, range: query.range, hasNames: query.folder != nil,
                          scope: scope, fallback: fallback, renderer: renderer) { $0.notes($1, query: query) }
        case .photos(let query):
            let execution = await repository.photos(
                takenIn: query.range, mediaType: query.mediaType, order: query.order,
                limit: query.limit, scope: scope, now: now
            )
            return finish(execution, kind: kind, range: query.range, hasNames: false,
                          scope: scope, fallback: fallback, renderer: renderer) { $0.photos($1, query: query) }
        }
    }

    private static func isEmpty<Item>(_ execution: StructuredQueryExecution<Item>) -> Bool {
        if case .result(let result, _) = execution { return result.totalCount == 0 }
        return false
    }

    private func finish<Item>(
        _ execution: StructuredQueryExecution<Item>,
        kind: SourceConnectorKind,
        range: StructuredDateFilter?,
        hasNames: Bool,
        scope: Set<SourceConnectorKind>?,
        fallback: FallbackScope,
        renderer: StructuredAnswerRenderer,
        render: (StructuredAnswerRenderer, StructuredQueryResult<Item>) -> StructuredAnswerRenderer.Rendered
    ) -> Answer {
        let status: String
        switch execution {
        case .result(let result, _):
            var renderer = renderer
            let coverage = result.coverage
            if result.items.isEmpty {
                // A name that matched nothing may be spelled differently in
                // the source, and a source that is still syncing may not
                // hold the item yet: search instead.
                if hasNames || coverage.mayBeIncomplete {
                    return Answer(text: "", documents: [], fallbackScope: fallback)
                }
                if let outside = renderer.outsideCoverage(range, coverage: coverage, kind: kind) {
                    // Keep how a word was read ("… so I read it as the
                    // month."): the period it names is what is outside.
                    return Answer(
                        text: (renderer.notes + [outside]).joined(separator: "\n\n"),
                        documents: [],
                        usedSourceIDs: result.sourceIDs
                    )
                }
            }
            renderer.notes += renderer.coverageNotes(range, coverage: coverage, kind: kind)
            let rendered = render(renderer, result)
            return Answer(
                text: SecretRedactor.redact(rendered.text),
                documents: rendered.documents,
                evidence: rendered.evidence,
                usedSourceIDs: result.sourceIDs
            )
        case .notConnected(let kinds):
            // A noun ("meetings") is not a request for that connector: when
            // it is not connected, search what is.
            guard scope != nil else { return Answer(text: "", documents: [], fallbackScope: FallbackScope(kinds: nil)) }
            status = kinds.isEmpty
                ? "No searchable connector is connected yet. Connect a source, then let its first index finish."
                : "\(Self.kindList(kinds)) isn’t connected. Connect it in Sources first."
        case .permissionNeeded(let kinds):
            status = "\(Self.kindList(kinds)) needs permission and is not searchable until access is restored."
        case .paused(let kinds):
            status = "\(Self.kindList(kinds)) is paused. Resume it in Sources to search it."
        case .indexUnavailable(let kinds):
            status = "\(Self.kindList(kinds)) is still building its first searchable index. I can answer after that index is verified."
        case .failed(let message):
            guard scope != nil else { return Answer(text: "", documents: [], fallbackScope: FallbackScope(kinds: nil)) }
            status = "I couldn’t read the verified local index: \(message)"
        }
        return Answer(text: status, documents: [])
    }

    private static func renderCount(
        _ count: Int,
        sourceKinds: Set<SourceConnectorKind>
    ) -> String {
        if sourceKinds.count == 1, let kind = sourceKinds.first {
            let noun = count == 1 ? singularNoun(for: kind) : pluralNoun(for: kind)
            let amount = count == 0 ? "no" : String(count)
            switch kind {
            case .folder, .gitRepository, .browserProfile:
                // Only the connected ones are counted.
                return "MacBrain has indexed \(amount) \(noun)."
            default:
                return "You have \(amount) \(noun)."
            }
        }
        return "There are \(count) indexed items across \(kindList(sourceKinds))."
    }

    private static func renderDocuments(
        _ documents: [ConnectorDocument],
        emptyDescription: String,
        dateLabel: String,
        metadataDateKey: String?,
        now: Date = .now,
        timeZone: TimeZone = .current
    ) -> String {
        guard !documents.isEmpty else { return emptyDescription }
        return documents.map { document in
            let dateText: String?
            if let metadataDateKey {
                // An all-day event is shown as its stored day, never as the
                // instant of its local midnight.
                dateText = ConnectorMetadataDate.displayText(
                    in: document.metadata, key: metadataDateKey, now: now, timeZone: timeZone
                )
            } else {
                dateText = (document.modifiedAt ?? document.createdAt)?
                    .formatted(date: .abbreviated, time: .shortened)
            }
            return "\(document.title) — \(document.sourceLabel) — \(dateLabel): \(dateText ?? "Unknown")"
        }.joined(separator: "\n")
    }

    private static func kindList(_ kinds: Set<SourceConnectorKind>) -> String {
        let names = kinds.map(\.displayName).sorted()
        switch names.count {
        case 0: return "That source"
        case 1: return names[0]
        case 2: return names.joined(separator: " and ")
        default: return names.dropLast().joined(separator: ", ") + ", and " + names.last!
        }
    }

    private static func singularNoun(for kind: SourceConnectorKind) -> String {
        switch kind {
        case .appleNotes: "note"
        case .appleMail: "email"
        case .calendar: "event"
        case .reminders: "reminder"
        case .contacts: "contact"
        case .browserProfile: "browser item"
        case .messages: "message"
        case .photos: "photo"
        case .books: "book"
        case .folder: "file"
        case .gitRepository: "repository item"
        }
    }

    private static func pluralNoun(for kind: SourceConnectorKind) -> String {
        switch kind {
        case .appleNotes: "notes"
        case .appleMail: "emails"
        case .calendar: "events"
        case .reminders: "reminders"
        case .contacts: "contacts"
        case .browserProfile: "browser items"
        case .messages: "messages"
        case .photos: "photos"
        case .books: "books"
        case .folder: "files"
        case .gitRepository: "repository items"
        }
    }
}
