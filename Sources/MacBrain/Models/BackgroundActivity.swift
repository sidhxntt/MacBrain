import Foundation

/// Something MacBrain does while the user does something else, or that stopped
/// and needs the user.
struct BackgroundActivity: Identifiable, Equatable, Sendable {
    enum Kind: Hashable, Sendable { case brain, access(SourceConnectorKind), sources, index }

    let kind: Kind
    let title: String
    /// How far it is, from 0 to 1, when that is known.
    var fraction: Double?
    /// What the button says, where the user has to do something.
    var retryTitle: String?
    /// It goes on by itself; otherwise it waits for the user.
    var isRunning = true

    var id: Kind { kind }

    /// Fewer missing chunks than this come from an ordinary sync and are done
    /// before anyone could read about them.
    static let notableChunkCount = 200

    /// The first source macOS refuses; its guide helps the others of its kind too.
    static func access(records: [ConnectorRecord]) -> Self? {
        guard let kind = SourceConnectorKind.allCases.first(where: { kind in
            records.contains { $0.kind == kind && $0.status == .needsAuthorization }
        }) else { return nil }
        return Self(
            kind: .access(kind), title: "\(kind.shortName) needs your permission", retryTitle: "Show how", isRunning: false
        )
    }

    static func sources(records: [ConnectorRecord], healthBySourceID: [UUID: ConnectorIndexHealth]) -> Self? {
        // Only first syncs: the ones every few minutes would never leave the screen.
        let reading = Set(records.filter {
            switch ConnectorPresentationState(record: $0, health: healthBySourceID[$0.id]) {
            case .connecting, .syncing: true
            default: false
            }
        }.map(\.kind))
        guard !reading.isEmpty else { return nil }
        var names = SourceConnectorKind.allCases.filter(reading.contains).map(\.shortName)
        if names.count > 3 { names = names.prefix(2) + ["\(names.count - 2) more"] }
        return Self(kind: .sources, title: "Connecting \(names.formatted(.list(type: .and).locale(Locale(identifier: "en_GB"))))")
    }

    static func index(isBuilding: Bool, healthBySourceID: [UUID: ConnectorIndexHealth]) -> Self? {
        guard isBuilding else { return nil }
        let coverage = healthBySourceID.values.compactMap(\.embeddingCoverage)
        let target = coverage.reduce(0) { $0 + $1.targetChunkCount }
        let done = coverage.reduce(0) { $0 + min($1.embeddedChunkCount + $1.skippedChunkCount, $1.targetChunkCount) }
        guard target - done >= notableChunkCount else { return nil }
        return Self(kind: .index, title: "Reading your sources", fraction: Double(done) / Double(target))
    }

    @MainActor
    static func brain(_ store: InferenceStore) -> Self? {
        if let progress = store.setupProgress {
            return Self(kind: .brain, title: "Downloading the brain", fraction: progress)
        }
        switch store.brain {
        case .unknown, .ready: return nil
        case .noOllama, .notResponding: return Self(kind: .brain, title: "Ollama is not open, so MacBrain cannot answer", isRunning: false)
        case .missing: break
        }
        return store.setupDownloadFailed
            ? Self(kind: .brain, title: "The download stopped and is tried again soon", retryTitle: "Try now", isRunning: false)
            : Self(kind: .brain, title: "The brain is not downloaded yet", retryTitle: "Download", isRunning: false)
    }
}
