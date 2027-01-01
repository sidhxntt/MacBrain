import SwiftUI

struct SourceManagerView: View {
    @ObservedObject var store: SourceLibraryStore
    let showsNavigationChrome: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var selectedKind: SourceConnectorKind = .folder
    @State private var selectedURL: URL?
    @State private var commitRange = ""
    @State private var excludedPaths = ""
    @State private var recordPendingDeletion: ConnectorRecord?
    @State private var guidedKind: SourceConnectorKind?
    @State private var selectedSourceTab: SourceOverviewTab = .connected

    init(store: SourceLibraryStore, showsNavigationChrome: Bool = true) {
        self.store = store
        self.showsNavigationChrome = showsNavigationChrome
    }

    var body: some View {
        Group {
            if showsNavigationChrome {
                VStack(spacing: 0) {
                    HStack {
                        BrandLabel(text: "Local sources", size: 12)
                        Spacer()
                        Button("Done") { dismiss() }
                            .buttonStyle(.brand)
                            .keyboardShortcut(.cancelAction)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    sourceContent
                }
                .frame(minWidth: 480, minHeight: 440)
                .background(Brand.black)
            } else {
                sourceContent
            }
        }
        .task { await store.watchForAllowedAccess() }
        .sheet(item: $guidedKind) { AccessGuideView(kind: $0, store: store) }
        .brandNotice(
            "Source needs attention",
            message: store.alertMessage ?? "",
            isPresented: Binding(
                get: { store.alertMessage != nil },
                set: { if !$0 { store.alertMessage = nil } }
            )
        )
        .brandDialog(
            "Remove this local source?",
            message: "This removes the source configuration and all of its locally indexed documents from MacBrain.",
            isPresented: Binding(
                get: { recordPendingDeletion != nil },
                set: { if !$0 { recordPendingDeletion = nil } }
            ),
            confirm: "Delete source", role: .destructive
        ) {
            if let recordPendingDeletion { store.delete(recordPendingDeletion) }
        }
    }

    /// Two cards side by side, one in a narrow window.
    private static let cardColumns = [GridItem(.adaptive(minimum: 320), spacing: 12, alignment: .top)]

    private var sourceContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                addSourceSection
                existingSourcesSection
            }
            .frame(maxWidth: 920, alignment: .leading)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private var addSourceSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Local connectors", systemImage: "externaldrive.badge.plus")
                .font(Brand.title(24))

            Text("Choose exactly what MacBrain can access. Nothing connects or syncs until you select a connector and confirm.")
                .font(.caption)
                .foregroundStyle(.secondary)

            BrandPicker(
                "Source type", selection: $selectedKind,
                values: SourceConnectorKind.userSelectableKinds, fillsWidth: true,
                symbolName: { $0.symbolName }, title: { $0.displayName }
            )

            Text(selectedKind.privacyDescription)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            switch selectedKind {
            case .folder, .gitRepository:
                HStack {
                    Text(selectedURL?.path ?? "No local item selected")
                        .font(.caption)
                        .foregroundStyle(selectedURL == nil ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button(selectionButtonTitle) {
                        switch selectedKind {
                        case .folder:
                            selectedURL = LocalSourcePicker.chooseFolder()
                        case .gitRepository:
                            selectedURL = LocalSourcePicker.chooseGitRepository()
                        default:
                            break
                        }
                    }
                    .buttonStyle(.brandQuiet)
                }
                if selectedKind == .gitRepository {
                    TextField("Commit range (optional)", text: $commitRange, prompt: Text("Commit range (optional), HEAD if empty"))
                        .brandField()
                }
                TextField("Exclude paths (optional)", text: $excludedPaths, prompt: Text("Exclude paths (optional), e.g. cache, generated/output"))
                    .brandField()
                Text("Comma-separated relative paths. Hidden and secret files remain included unless you explicitly exclude them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .browserProfile:
                Label("MacBrain will find supported installed profiles after you confirm. It does not inspect unrelated apps.", systemImage: "checkmark.shield")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            default:
                EmptyView()
            }

            HStack {
                Spacer()
                Button(selectedKind == .browserProfile ? "Connect installed browsers" : "Connect and sync", action: addSelectedSource)
                    .buttonStyle(.brand)
                    .disabled(!canAddSource || store.isSyncing(kind: selectedKind))
            }
        }
        .padding(16)
        .adaptiveGlass(role: .composer, in: RoundedRectangle(cornerRadius: 16))
    }

    private var existingSourcesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            BrandTabs("Source overview", selection: $selectedSourceTab, values: SourceOverviewTab.allCases, title: { $0.title })

            if selectedSourceTab == .connected {
                connectedSourcesContent
            } else {
                syncActivityContent
            }
        }
    }

    @ViewBuilder
    private var connectedSourcesContent: some View {
        if store.records.isEmpty {
                ContentUnavailableView(
                    "No local sources",
                    systemImage: "externaldrive.badge.plus",
                    description: Text("Choose a connector above to grant MacBrain access to a specific local source.")
                )
                .frame(maxWidth: .infinity)
                .padding(.vertical, 26)
        } else {
            LazyVGrid(columns: Self.cardColumns, alignment: .leading, spacing: 12) {
                ForEach(store.records) { record in
                    SourceRecordRow(
                        record: record,
                        health: store.indexHealthBySourceID[record.id],
                        isBuildingSemanticIndex: store.isBuildingSemanticIndex,
                        isWorking: store.isSyncing(record),
                        sync: { store.sync(record) },
                        pause: { store.pause(record) },
                        resume: { store.resume(record) },
                        setIncludesLinkedWorktrees: { store.setIncludesLinkedWorktrees($0, for: record) },
                        delete: { recordPendingDeletion = record },
                        showAccessGuide: { guidedKind = record.kind }
                    )
                }
            }
        }
    }

    private var syncActivityContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            SyncScheduleSummary(
                isPaused: store.isAutomaticWorkPaused,
                isSyncing: store.records.contains { $0.status == .syncing } || store.records.contains(where: store.isSyncing),
                nextRefresh: store.nextAutomaticRefresh
            )

            if store.syncActivity.isEmpty {
                ContentUnavailableView(
                    "No sync activity yet",
                    systemImage: "arrow.triangle.2.circlepath",
                    description: Text("Each sync of a connected source is listed here."))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            } else {
                LazyVGrid(columns: Self.cardColumns, alignment: .leading, spacing: 12) {
                    ForEach(store.syncActivity.groupedBySource()) { group in
                        SyncActivityGroupCard(group: group)
                    }
                }
            }
        }
    }

    private var canAddSource: Bool {
        switch selectedKind {
        case .folder, .gitRepository:
            selectedURL != nil
        case .browserProfile:
            true
        default:
            true
        }
    }

    private func addSelectedSource() {
        let displayName: String
        let configuration: SourceConnectorConfiguration
        switch selectedKind {
        case .folder:
            guard let selectedURL else { return }
            displayName = selectedURL.lastPathComponent
            configuration = SourceConnectorConfiguration(localPath: selectedURL.path, securityScopedBookmark: bookmark(for: selectedURL), excludedRelativePaths: parsedExcludedPaths)
        case .gitRepository:
            guard let selectedURL else { return }
            displayName = selectedURL.lastPathComponent
            configuration = SourceConnectorConfiguration(localPath: selectedURL.path, securityScopedBookmark: bookmark(for: selectedURL), commitRange: commitRange, excludedRelativePaths: parsedExcludedPaths)
        case .browserProfile:
            store.connectInstalledBrowserProfiles()
            return
        default:
            displayName = selectedKind.displayName
            configuration = SourceConnectorConfiguration()
        }
        store.addAndSync(kind: selectedKind, displayName: displayName, configuration: configuration)
    }

    private var parsedExcludedPaths: [String] {
        excludedPaths
            .split(whereSeparator: { $0 == "," || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private var selectionButtonTitle: String {
        switch selectedKind {
        case .folder: "Choose folder"
        case .gitRepository: "Choose repository"
        case .browserProfile: "Connect installed browsers"
        default: "Choose"
        }
    }

    private func bookmark(for url: URL) -> Data? {
        try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    }
}

private enum SourceOverviewTab: String, CaseIterable, Identifiable {
    case connected
    case activity

    var id: String { rawValue }

    var title: String {
        switch self {
        case .connected: "Connected sources"
        case .activity: "Sync activity"
        }
    }
}

private struct SyncScheduleSummary: View {
    let isPaused: Bool
    let isSyncing: Bool
    let nextRefresh: Date?

    var body: some View {
        HStack(spacing: 10) {
            if isSyncing {
                ProgressView()
                    .progressViewStyle(.brand)
                    .frame(width: 18)
            } else {
                Image(systemName: "clock")
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(isSyncing ? "Syncing local sources" : isPaused ? "Paused on battery" : nextRefresh == nil ? "Background sync is off" : "Background sync is on")
                    .font(.subheadline.weight(.medium))
                if let nextRefresh {
                    (Text("Next refresh in ") + Text(nextRefresh, style: .timer))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else {
                    Text(isPaused ? "Continues when your Mac is plugged in." : "Sources sync when you ask. Change this in Settings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(12)
        .adaptiveGlass(role: .assistantMessage, in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct SyncActivityGroupCard: View {
    let group: SourceSyncActivityGroup

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: group.latestActivity.state.symbolName)
                    .foregroundStyle(foregroundStyle(for: group.latestActivity.state))
                    .frame(width: 18)
                Text(group.sourceName)
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text(group.latestActivity.timestamp.formatted(.relative(presentation: .named)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                ForEach(group.activities.prefix(4)) { activity in
                    HStack(spacing: 8) {
                        Circle()
                            .fill(foregroundStyle(for: activity.state))
                            .frame(width: 5, height: 5)
                        Text(activity.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Text(activity.timestamp.formatted(.relative(presentation: .named)))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .padding(12)
        .adaptiveGlass(role: .assistantMessage, in: RoundedRectangle(cornerRadius: 10))
    }

    private func foregroundStyle(for state: SourceSyncActivityState) -> Color {
        switch state {
        case .syncing: .primary
        case .completed: .green
        case .needsAttention: .orange
        }
    }
}

private struct SourceRecordRow: View {
    let record: ConnectorRecord
    let health: ConnectorIndexHealth?
    let isBuildingSemanticIndex: Bool
    let isWorking: Bool
    let sync: () -> Void
    let pause: () -> Void
    let resume: () -> Void
    let setIncludesLinkedWorktrees: (Bool) -> Void
    let delete: () -> Void
    let showAccessGuide: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: record.kind.symbolName)
                .frame(width: 22)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text(record.displayName)
                    .font(.body.weight(.medium))
                Text(statusDescription)
                    .font(.caption)
                    .foregroundStyle(statusColor)
                if let embeddingCoverageDescription {
                    Text(embeddingCoverageDescription)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if let exclusionsDescription = record.scanExclusions?.summary {
                    Text(exclusionsDescription)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if showsWorktreeSetting {
                    HStack(spacing: 8) {
                        Toggle("Index duplicate Git worktrees", isOn: Binding(
                            get: { record.configuration.includesLinkedWorktrees },
                            set: { setIncludesLinkedWorktrees($0) }
                        ))
                        .toggleStyle(.brandSwitch)
                        Text("Index duplicate Git worktrees")
                            .font(.caption2)
                            .accessibilityHidden(true)
                    }
                    .disabled(isWorking)
                    .padding(.top, 2)
                }
                if record.status == .needsAuthorization {
                    Button("Show how to allow access", action: showAccessGuide)
                        .buttonStyle(.brandQuiet)
                }
                if let lastError = record.lastError {
                    Text(lastError)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            BrandMenu("Source options", systemImage: "ellipsis", items: options)
                .buttonStyle(.brandIcon)
        }
        .padding(12)
        .adaptiveGlass(role: .assistantMessage, in: RoundedRectangle(cornerRadius: 12))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var options: [BrandMenuItem] {
        [
            record.status == .paused
                ? BrandMenuItem(title: "Resume", systemImage: "play.fill", action: { resume() })
                : BrandMenuItem(title: "Pause", systemImage: "pause.fill", action: { pause() }),
            BrandMenuItem(
                title: "Sync now", systemImage: "arrow.clockwise",
                isDisabled: isWorking || record.status == .paused, action: { sync() }
            ),
            BrandMenuItem(title: "Delete source", systemImage: "trash", role: .destructive, action: { delete() }),
        ]
    }

    private var statusDescription: String {
        switch presentationState {
        case .connecting:
            return "Building first searchable index…"
        case .syncing(let progress):
            return progress ?? "Building searchable index…"
        case .refreshing(let documentCount, let lastSuccessfulSync):
            return status(
                prefix: "Refreshing · \(itemCount(documentCount)) remain searchable",
                lastSuccessfulSync: lastSuccessfulSync
            )
        case .ready(let documentCount, let lastSuccessfulSync):
            return status(
                prefix: "Ready · \(itemCount(documentCount))",
                lastSuccessfulSync: lastSuccessfulSync
            )
        case .empty(let lastSuccessfulSync):
            return status(
                prefix: "Ready · no indexed items found",
                lastSuccessfulSync: lastSuccessfulSync
            )
        case .paused(let documentCount, let hasSearchableIndex):
            return hasSearchableIndex
                ? "Paused · \(itemCount(documentCount)) remain searchable"
                : "Paused · no verified searchable index"
        case .needsAuthorization(let documentCount, let hasSearchableIndex):
            return hasSearchableIndex
                ? "Permission needed · \(itemCount(documentCount)) unavailable until reauthorized"
                : "Permission needed · not searchable yet"
        case .failed(let documentCount, let hasSearchableIndex):
            return hasSearchableIndex
                ? "Sync failed · \(itemCount(documentCount)) remain searchable"
                : "Sync failed · no verified searchable index"
        }
    }

    /// Shown next to the worktree count, and kept visible once switched on so
    /// it can be switched off again.
    private var showsWorktreeSetting: Bool {
        record.kind == .folder
            && (record.configuration.includesLinkedWorktrees || (record.scanExclusions?[.duplicateWorktree] ?? 0) > 0)
    }

    /// Counts only: how many of the source's indexed passages have a current
    /// vector, so partial semantic coverage is visible instead of silent.
    private var embeddingCoverageDescription: String? {
        guard let coverage = health?.embeddingCoverage, coverage.liveChunkCount > 0 else {
            return nil
        }
        let total = coverage.liveChunkCount.formatted()
        // A large folder gets vectors only for its leading passages; the
        // rest are searchable by keyword. Said plainly, so it is not mistaken
        // for an index that never finishes.
        let limit = coverage.isLimitedByBudget
            ? "Semantic coverage limited to \(coverage.targetChunkCount.formatted()) of \(total) passages"
            : nil
        if coverage.isComplete {
            return limit ?? "Semantic index complete · \(total) \(coverage.liveChunkCount == 1 ? "passage" : "passages")"
        }
        // Embedding runs in the background and is shown as its own state: the
        // source is already searchable by keyword and never appears as syncing.
        let isBuilding = isBuildingSemanticIndex && coverage.pendingChunkCount > 0
        var description = "\(isBuilding ? "Building semantic index" : "Semantic index") · "
            + "\(coverage.embeddedChunkCount.formatted()) of \(coverage.targetChunkCount.formatted()) passages"
        if coverage.skippedChunkCount > 0 {
            description += " · \(coverage.skippedChunkCount.formatted()) could not be embedded"
        }
        if let limit {
            description += " · \(limit.prefix(1).lowercased() + limit.dropFirst())"
        }
        return description
    }

    private var statusColor: Color {
        switch presentationState {
        case .ready, .empty: .secondary
        case .connecting, .syncing, .refreshing: .primary
        case .paused: .orange
        case .needsAuthorization, .failed: .red
        }
    }

    private var presentationState: ConnectorPresentationState {
        ConnectorPresentationState(record: record, health: health)
    }

    private func itemCount(_ count: Int) -> String {
        "\(count) \(count == 1 ? "item" : "items")"
    }

    private func status(prefix: String, lastSuccessfulSync: Date?) -> String {
        guard let lastSuccessfulSync else { return prefix }
        return "\(prefix) · synced \(lastSuccessfulSync.formatted(.relative(presentation: .named)))"
    }
}
