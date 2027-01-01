import AppKit
import SwiftUI

/// A tile per source; a click connects it and starts its first sync.
struct OnboardingSourcesScreen: View {
    /// What most people have. Git repositories are in Sources.
    static let kinds: [SourceConnectorKind] = [
        .appleNotes, .appleMail, .messages, .calendar, .reminders,
        .contacts, .photos, .books, .browserProfile, .folder,
    ]

    @ObservedObject var store: SourceLibraryStore
    @ObservedObject var inferenceStore: InferenceStore
    let onContinue: () -> Void
    /// Clicked, and not known yet whether macOS lets it be read.
    @State private var clickedKind: SourceConnectorKind?
    @State private var guidedKind: SourceConnectorKind?

    var body: some View {
        OnboardingSlide(
            tone: .white, step: "Step 2 of 3",
            title: Text("Connect your ").font(Brand.title(52)) + Text("sources.").font(Brand.titleItalic(52)),
            line: line
        ) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 5), spacing: 10) {
                ForEach(Self.kinds) { kind in
                    OnboardingSourceTile(kind: kind, state: state(of: kind)) { connect(kind) }
                }
            }
        } actions: {
            Button("Continue", action: onContinue)
                .buttonStyle(OnboardingButtonStyle(tone: .white))
                .keyboardShortcut(.defaultAction)
            BackgroundActivityList(inferenceStore: inferenceStore, sourceLibrary: store)
                .tint(OnboardingTone.white.text)
        }
        .task { await store.reload() }
        .task { await store.watchForAllowedAccess() }
        .sheet(item: $guidedKind) { AccessGuideView(kind: $0, store: store) }
        .onChange(of: store.records) { showGuideIfRefused() }
    }

    private var line: String {
        if needsAccess {
            return "Click “Allow access” to see what to switch on in System Settings."
        }
        if let failed = store.records.first(where: { Self.kinds.contains($0.kind) && state(of: $0.kind) == .failed }),
           let reason = failed.lastError {
            return "\(failed.kind.shortName): \(reason)"
        }
        return isConnecting
            ? "This can take some minutes. Press Continue, it goes on in the background."
            : "Click what MacBrain may read. It all stays on this Mac."
    }

    private var needsAccess: Bool { Self.kinds.contains { state(of: $0) == .needsAccess } }
    private var isConnecting: Bool { Self.kinds.contains { state(of: $0) == .connecting } }

    private func records(of kind: SourceConnectorKind) -> [ConnectorRecord] {
        store.records.filter { $0.kind == kind }
    }

    private func state(of kind: SourceConnectorKind) -> OnboardingSourceTile.State {
        let states = records(of: kind).map {
            ConnectorPresentationState(record: $0, health: store.indexHealthBySourceID[$0.id])
        }
        var result = store.isSyncing(kind: kind) ? OnboardingSourceTile.State.connecting : .available
        // The best of several browsers or folders speaks for the tile.
        for state in states {
            switch state {
            case .ready, .refreshing, .empty, .paused: return .connected
            case .connecting, .syncing: result = .connecting
            case .needsAuthorization: if result == .available { result = .needsAccess }
            case .failed: if result == .available { result = .failed }
            }
        }
        return result
    }

    /// What to switch on is shown as soon as macOS refused what was clicked.
    private func showGuideIfRefused() {
        guard let kind = clickedKind else { return }
        switch state(of: kind) {
        case .needsAccess:
            clickedKind = nil
            guidedKind = kind
        case .connected, .failed:
            clickedKind = nil
        case .available, .connecting:
            break
        }
    }

    private func connect(_ kind: SourceConnectorKind) {
        switch state(of: kind) {
        case .connecting:
            return
        case .connected where kind != .folder:
            return
        case .needsAccess:
            guidedKind = kind
            return
        case .failed:
            records(of: kind).forEach(store.sync)
            return
        case .available, .connected:
            break
        }
        clickedKind = kind
        switch kind {
        case .browserProfile:
            store.connectInstalledBrowserProfiles()
        case .folder:
            guard let url = LocalSourcePicker.chooseFolder() else { return }
            store.addAndSync(kind: kind, displayName: url.lastPathComponent, configuration: SourceConnectorConfiguration(
                localPath: url.path, securityScopedBookmark: try? url.bookmarkData(options: .withSecurityScope)
            ))
        default:
            store.addAndSync(kind: kind, displayName: kind.displayName, configuration: SourceConnectorConfiguration())
        }
    }
}
