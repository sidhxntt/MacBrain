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
    @State private var selectedSourceTab: SourceOverviewTab = .connected

    init(store: SourceLibraryStore, showsNavigationChrome: Bool = true) {
        self.store = store
        self.showsNavigationChrome = showsNavigationChrome
    }

    var body: some View {
        Group {
            if showsNavigationChrome {
                NavigationStack {
                    sourceContent
                        .navigationTitle("Local sources")
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done", action: dismiss.callAsFunction)
                            }
                        }
                }
                .frame(minWidth: 520, minHeight: 500)
            } else {
                sourceContent
            }
        }
        .alert("Source needs attention", isPresented: Binding(
            get: { store.alertMessage != nil },
            set: { if !$0 { store.alertMessage = nil } }
        )) {
            Button("OK", role: .cancel) { store.alertMessage = nil }
        } message: {
            Text(store.alertMessage ?? "")
        }
        .confirmationDialog(
            "Remove this local source?",
            isPresented: Binding(
                get: { recordPendingDeletion != nil },
                set: { if !$0 { recordPendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete source and indexed content", role: .destructive) {
                if let recordPendingDeletion { store.delete(recordPendingDeletion) }
                recordPendingDeletion = nil
            }
        } message: {
            Text("This removes the source configuration and all of its locally indexed documents from NotchBrain.")
        }
    }

    private var sourceContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                addSourceSection
                existingSourcesSection
            }
            .frame(maxWidth: 920, alignment: .leading)
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private var addSourceSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Local connectors", systemImage: "externaldrive.badge.plus")
                .font(.headline)

            Text("Choose exactly what NotchBrain can access. Nothing connects or syncs until you select a connector and confirm.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("Source type", selection: $selectedKind) {
                ForEach(SourceConnectorKind.userSelectableKinds) { kind in
                    Label(kind.displayName, systemImage: kind.symbolName).tag(kind)
                }
            }
            .pickerStyle(.menu)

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
                }
                if selectedKind == .gitRepository {
                    TextField("Commit range (optional)", text: $commitRange, prompt: Text("Defaults to HEAD"))
                }
                TextField("Exclude paths (optional)", text: $excludedPaths, prompt: Text("e.g. cache, generated/output"))
                Text("Comma-separated relative paths. Hidden and secret files remain included unless you explicitly exclude them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .browserProfile:
                Label("NotchBrain will find supported installed profiles after you confirm. It does not inspect unrelated apps.", systemImage: "checkmark.shield")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            default:
                EmptyView()
            }

            HStack {
                Spacer()
                Button(selectedKind == .browserProfile ? "Connect installed browsers" : "Connect and sync", action: addSelectedSource)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canAddSource || store.isSyncing(kind: selectedKind))
            }
        }
        .padding(16)
        .adaptiveGlass(role: .composer, in: RoundedRectangle(cornerRadius: 16))
    }

    private var existingSourcesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Source overview", selection: $selectedSourceTab) {
                ForEach(SourceOverviewTab.allCases) { tab in
                    Label(tab.title, systemImage: tab.symbolName).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 380, alignment: .leading)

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
                    description: Text("Choose a connector above to grant NotchBrain access to a specific local source.")
                )
                .frame(maxWidth: .infinity)
                .padding(.vertical, 26)
        } else {
            let sourceRows = stride(from: 0, to: store.records.count, by: 2).map {
                Array(store.records[$0 ..< min($0 + 2, store.records.count)])
            }

            VStack(alignment: .leading, spacing: 14) {
                ForEach(Array(sourceRows.enumerated()), id: \.offset) { _, row in
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(row) { record in
                            SourceRecordRow(
                                record: record,
                                health: store.indexHealthBySourceID[record.id],
                                isBuildingSemanticIndex: store.isBuildingSemanticIndex,
                                isWorking: store.isSyncing(record),
                                sync: { store.sync(record) },
                                pause: { store.pause(record) },
                                resume: { store.resume(record) },
                                setIncludesLinkedWorktrees: { store.setIncludesLinkedWorktrees($0, for: record) },
                                delete: { recordPendingDeletion = record }
                            )
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                        }

                        if row.count == 1 {
                            Color.clear
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
            }
        }
    }

    private var syncActivityContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            SyncScheduleSummary(
                isSyncing: store.records.contains { $0.status == .syncing } || store.records.contains(where: store.isSyncing),
                nextRefresh: store.nextAutomaticRefresh
            )

            if store.syncActivity.isEmpty {
                ContentUnavailableView(
                    "No sync activity yet",
                    systemImage: "arrow.triangle.2.circlepath",
                    description: Text("Connected sources refresh automatically every five minutes while NotchBrain is open."))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            } else {
                let activityGroups = store.syncActivity.groupedBySource()
                let activityRows = stride(from: 0, to: activityGroups.count, by: 2).map {
                    Array(activityGroups[$0 ..< min($0 + 2, activityGroups.count)])
                }

                VStack(alignment: .leading, spacing: 14) {
                    ForEach(Array(activityRows.enumerated()), id: \.offset) { _, row in
                        HStack(alignment: .top, spacing: 14) {
                            ForEach(row) { group in
                                SyncActivityGroupCard(group: group)
                                    .frame(maxWidth: .infinity, alignment: .topLeading)
                            }

                            if row.count == 1 {
                                Color.clear
                                    .frame(maxWidth: .infinity)
                            }
                        }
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

    var symbolName: String {
        switch self {
        case .connected: "externaldrive"
        case .activity: "arrow.triangle.2.circlepath"
        }
    }
}

private struct SyncScheduleSummary: View {
    let isSyncing: Bool
    let nextRefresh: Date?

    var body: some View {
        HStack(spacing: 10) {
            if isSyncing {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 18)
            } else {
                Image(systemName: "clock")
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(isSyncing ? "Syncing local sources" : "Background sync is on")
                    .font(.subheadline.weight(.medium))
                if let nextRefresh {
                    (Text("Next refresh in ") + Text(nextRefresh, style: .timer))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else {
                    Text("Refreshes every five minutes while NotchBrain is open")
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
        case .syncing: .accentColor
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
                    Toggle("Index duplicate Git worktrees", isOn: Binding(
                        get: { record.configuration.includesLinkedWorktrees },
                        set: { setIncludesLinkedWorktrees($0) }
                    ))
                    .toggleStyle(.checkbox)
                    .font(.caption2)
                    .disabled(isWorking)
                }
                if let lastError = record.lastError {
                    Text(lastError)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Menu {
                if record.status == .paused {
                    Button("Resume", systemImage: "play.fill", action: resume)
                } else {
                    Button("Pause", systemImage: "pause.fill", action: pause)
                }
                Button("Sync now", systemImage: "arrow.clockwise", action: sync)
                    .disabled(isWorking || record.status == .paused)
                Divider()
                Button("Delete source", systemImage: "trash", role: .destructive, action: delete)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(12)
        .adaptiveGlass(role: .assistantMessage, in: RoundedRectangle(cornerRadius: 12))
        .frame(maxWidth: .infinity, alignment: .leading)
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
        case .connecting, .syncing, .refreshing: .accentColor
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
