import Foundation

/// Records a question picks out by their place in time, which no ranking by
/// words or meaning can find: the soonest of several concerts, the concerts
/// in May. They lead the evidence search finds and never replace it.
extension LocalSourceRepository {
    /// The events `query` asks about, soonest first, then the other records
    /// of that time that hold the same words (`recordsBesideEvents`), under
    /// the same eligibility and scope as a search. Empty without an event.
    func namedEventEvidence(_ query: EventQuery, sourceKinds: Set<SourceConnectorKind>?) async -> EvidenceSearchResult {
        guard sourceKinds?.contains(.calendar) ?? true else { return .empty }
        let found = await events(
            in: query.range, topic: query.topic, order: .oldestFirst, limit: min(query.limit, Self.maximumNamedEvents),
            now: PipelineClock.now
        )
        guard case .result(let result, _) = found, let first = result.items.first else { return .empty }
        let events = await citedEvidence(
            chunkIDs: await firstChunkIDs(of: result.items.map(\.document)), sourceKinds: [.calendar]
        )
        return await recordsBesideEvents(query, first: first, sourceKinds: sourceKinds).led(by: events)
    }

    /// Reminders due, notes edited and mail sent in the time `query` asks
    /// about that hold all of its words. For "my next …" that time ends with
    /// the day of the `first` event: what comes later is not the next one.
    private func recordsBesideEvents(
        _ query: EventQuery,
        first: CalendarEventItem,
        sourceKinds: Set<SourceConnectorKind>? = nil
    ) async -> EvidenceSearchResult {
        let kinds = Set([SourceConnectorKind.reminders, .appleNotes, .appleMail]).intersection(sourceKinds ?? Set(SourceConnectorKind.allCases))
        guard let topic = query.topic, !kinds.isEmpty else { return .empty }
        let start = query.range?.lowerBound ?? .distantPast
        var end = query.range?.upperBound ?? .distantFuture
        if query.limit == 1, let starts = first.document.metadata["start"].flatMap(ConnectorMetadataDate.instant) {
            end = min(end, starts.addingTimeInterval(86_400))
        }
        guard start < end else { return .empty }
        let found = await datedEvidence(
            in: DateInterval(start: start, end: end), limit: Self.maximumNamedEvents, sourceKinds: kinds,
            includesEditDated: true, keepsEveryKind: true, matching: topic
        )
        let holding = found.holding(wordsOf: topic)
        return holding.replacing(evidence: Array(holding.evidence.prefix(Self.maximumNamedEvents)))
    }

    /// Events a question names, and records beside them, that lead the prompt.
    private static let maximumNamedEvents = 3
}

extension EvidenceSearchResult {
    /// The evidence that has every word of `topic` in its title or text.
    func holding(wordsOf topic: String) -> EvidenceSearchResult {
        let words = HybridEvidenceRetriever.wordKeys(of: topic)
        return replacing(evidence: evidence.filter {
            words.isSubset(of: HybridEvidenceRetriever.wordKeys(of: $0.sourceTitle + " " + $0.excerpt))
        })
    }

    /// `leading` first, then this evidence without them.
    func led(by leading: EvidenceSearchResult) -> EvidenceSearchResult {
        guard !leading.evidence.isEmpty else { return self }
        // This result's copy of a chunk carries its scores.
        let own = Dictionary(evidence.map { ($0.chunkID, $0) }, uniquingKeysWith: { first, _ in first })
        let first = leading.evidence.map { own[$0.chunkID] ?? $0 }
        let ids = Set(first.map(\.chunkID))
        let ordered = first + evidence.filter { !ids.contains($0.chunkID) }
        return replacing(evidence: ordered.enumerated().map { index, item in item.withCitationID("S\(index + 1)") })
    }
}
