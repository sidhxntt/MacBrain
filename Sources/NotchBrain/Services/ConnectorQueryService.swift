import Foundation

struct ConnectorQueryService: Sendable {
    let repository: LocalSourceRepository
    private let now: @Sendable () -> Date
    /// The zone whose days and clock times answers are given in.
    private let timeZone: @Sendable () -> TimeZone

    init(
        repository: LocalSourceRepository,
        now: @escaping @Sendable () -> Date = { .now },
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
        if case .result(let result, _) = execution, result.operation != .count {
            documents = result.documents
        }
        return Answer(text: Self.text(for: execution, timeZone: timeZone), documents: documents)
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
    /// nouns pointed at the connector). When nothing matches, or the noun's
    /// connector is not connected, the answer asks for evidence search
    /// instead (`fallbackScope`). A count with only date or status filters is
    /// answered even when it is zero: the index is complete for those.
    func answer(for operation: StructuredOperation, scope: Set<SourceConnectorKind>?) async -> Answer {
        let now = now()
        let renderer = StructuredAnswerRenderer(now: now, timeZone: timeZone())
        let fallback = FallbackScope(kinds: scope.map { $0.intersection([operation.kind]) } ?? [operation.kind])
        switch operation {
        case .events(let query):
            let execution = await repository.events(
                in: query.range, attendee: query.attendee, order: query.order,
                limit: query.limit, scope: scope, now: now
            )
            return finish(execution, presentation: query.presentation, definitiveWhenEmpty: query.attendee == nil,
                          scope: scope, fallback: fallback) { renderer.events($0, query: query) }
        case .mail(let query):
            let execution = await repository.mail(
                from: query.sender, to: query.recipient, in: query.range, order: query.order,
                limit: query.limit, scope: scope, now: now
            )
            return finish(execution, presentation: query.presentation,
                          definitiveWhenEmpty: query.sender == nil && query.recipient == nil,
                          scope: scope, fallback: fallback) { renderer.mail($0, query: query) }
        case .messages(let query):
            let execution = await repository.messages(
                from: query.person, in: query.range, order: query.order,
                limit: query.limit, scope: scope, now: now
            )
            return finish(execution, presentation: query.presentation, definitiveWhenEmpty: query.person == nil,
                          scope: scope, fallback: fallback) { renderer.messages($0, query: query) }
        case .reminders(let query):
            let execution = await repository.reminders(
                status: query.status, dueIn: query.range, order: query.order,
                limit: query.limit, scope: scope, now: now
            )
            return finish(execution, presentation: query.presentation, definitiveWhenEmpty: true,
                          scope: scope, fallback: fallback) { renderer.reminders($0, query: query) }
        case .notes(let query):
            let execution = await repository.notes(
                modifiedIn: query.range, folder: query.folder, order: query.order,
                limit: query.limit, scope: scope, now: now
            )
            return finish(execution, presentation: query.presentation, definitiveWhenEmpty: query.folder == nil,
                          scope: scope, fallback: fallback) { renderer.notes($0, query: query) }
        }
    }

    private func finish<Item>(
        _ execution: StructuredQueryExecution<Item>,
        presentation: StructuredPresentation,
        definitiveWhenEmpty: Bool,
        scope: Set<SourceConnectorKind>?,
        fallback: FallbackScope,
        render: (StructuredQueryResult<Item>) -> StructuredAnswerRenderer.Rendered
    ) -> Answer {
        let status: String
        switch execution {
        case .result(let result, _):
            if result.items.isEmpty, !(presentation == .count && definitiveWhenEmpty) {
                return Answer(text: "", documents: [], fallbackScope: fallback)
            }
            let rendered = render(result)
            return Answer(text: rendered.text, documents: rendered.documents, evidence: rendered.evidence)
        case .notConnected(let kinds):
            // A noun ("meetings") is not a request for that connector: when
            // it is not connected, search what is.
            guard scope != nil else { return Answer(text: "", documents: [], fallbackScope: FallbackScope(kinds: nil)) }
            status = kinds.isEmpty
                ? "No searchable connector is connected yet. Connect a source, then let its first index finish."
                : "\(Self.kindList(kinds)) isn’t connected. Connect it in Sources first."
        case .permissionNeeded(let kinds):
            status = "\(Self.kindList(kinds)) needs permission and is not searchable until access is restored."
        case .indexUnavailable(let kinds):
            status = "\(Self.kindList(kinds)) is still building its first searchable index. I can answer after that index is verified."
        case .failed(let message):
            guard scope != nil else { return Answer(text: "", documents: [], fallbackScope: fallback) }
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
            if count == 0 {
                return "\(kind.displayName) has a verified searchable index with 0 \(noun)."
            }
            return "There are \(count) \(noun) in the verified \(kind.displayName) index."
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
