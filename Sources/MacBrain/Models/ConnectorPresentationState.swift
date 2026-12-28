import Foundation

enum ConnectorPresentationState: Equatable, Sendable {
    case connecting
    case syncing(progress: String?)
    case refreshing(documentCount: Int, lastSuccessfulSync: Date?)
    case ready(documentCount: Int, lastSuccessfulSync: Date?)
    /// The last scan succeeded and found no items. Never used for a source
    /// whose latest sync was refused or failed: those are `needsAuthorization`
    /// and `failed`, whatever an earlier scan found.
    case empty(lastSuccessfulSync: Date?)
    /// The user paused the source. `hasSearchableIndex` is true whenever a
    /// verified generation is retained, including one that holds zero items:
    /// pausing a source that was scanned and found empty is not a failure.
    case paused(documentCount: Int, hasSearchableIndex: Bool)
    /// For the two states below, `hasSearchableIndex` is true only when a
    /// verified generation holding at least one item is retained. A verified
    /// generation with zero items leaves nothing to search, so a refused or
    /// failed sync over it is reported the same as no index rather than as
    /// "0 items remain searchable".
    case needsAuthorization(documentCount: Int, hasSearchableIndex: Bool)
    case failed(documentCount: Int, hasSearchableIndex: Bool)

    init(record: ConnectorRecord, health: ConnectorIndexHealth?) {
        let verifiedHealth = health.flatMap { candidate in
            candidate.sourceID == record.id && candidate.isSearchable ? candidate : nil
        }
        let verifiedDocumentCount = verifiedHealth?.documentCount ?? 0
        let retainsSearchableItems = verifiedDocumentCount > 0

        switch record.status {
        case .ready:
            guard let verifiedHealth else {
                self = .connecting
                return
            }
            if verifiedHealth.documentCount == 0 {
                self = .empty(lastSuccessfulSync: verifiedHealth.lastSuccessfulSync)
            } else {
                self = .ready(
                    documentCount: verifiedHealth.documentCount,
                    lastSuccessfulSync: verifiedHealth.lastSuccessfulSync
                )
            }
        case .syncing:
            if let verifiedHealth {
                self = .refreshing(
                    documentCount: verifiedHealth.documentCount,
                    lastSuccessfulSync: verifiedHealth.lastSuccessfulSync
                )
            } else if record.lastSuccessfulSync == nil, record.syncProgress == nil {
                self = .connecting
            } else {
                self = .syncing(progress: record.syncProgress)
            }
        case .paused:
            self = .paused(
                documentCount: verifiedDocumentCount,
                hasSearchableIndex: verifiedHealth != nil
            )
        case .needsAuthorization:
            self = .needsAuthorization(
                documentCount: verifiedDocumentCount,
                hasSearchableIndex: retainsSearchableItems
            )
        case .failed:
            self = .failed(
                documentCount: verifiedDocumentCount,
                hasSearchableIndex: retainsSearchableItems
            )
        }
    }
}
