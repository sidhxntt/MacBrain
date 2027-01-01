import SwiftUI

struct SourceSettingsPane: View {
    @ObservedObject var settings: AppSettingsStore
    @ObservedObject var sourceLibrary: SourceLibraryStore
    @State private var isSourceManagerPresented = false
    @State private var isSyncing = false

    var body: some View {
        SettingsSection("Connected sources") {
            SettingRow("Sources", detail: "What MacBrain may read. Everything stays on this Mac.") {
                HStack(spacing: 8) {
                    Text("\(sourceLibrary.records.count) connected")
                        .foregroundStyle(.secondary)
                    Button("Manage…") { isSourceManagerPresented = true }
                        .buttonStyle(.brandQuiet)
                }
            }
        }
        .sheet(isPresented: $isSourceManagerPresented) {
            SourceManagerView(store: sourceLibrary)
        }

        SettingsSection("Syncing") {
            SettingRow("Look for changes", detail: "Less often saves energy. Answers use what was last synced.") {
                BrandPicker(
                    "Look for changes", selection: $settings.syncFrequency,
                    values: SyncFrequency.allCases, title: { $0.title }
                )
            }

            SettingRow(
                "Pause on battery",
                detail: sourceLibrary.isAutomaticWorkPaused
                    ? "Paused now. Syncing and indexing continue when your Mac is plugged in."
                    : "Syncing and indexing wait until your Mac is plugged in."
            ) {
                Toggle("Pause on battery", isOn: $settings.pausesOnBattery)
                    .toggleStyle(.brandSwitch)
            }

            SettingRow("Sync now", detail: "Looks for changes in every connected source.") {
                Button(isSyncing ? "Syncing…" : "Sync Now", action: sync)
                    .buttonStyle(.brandQuiet)
                    .disabled(isSyncing || sourceLibrary.records.isEmpty)
            }
        }
    }

    private func sync() {
        isSyncing = true
        Task {
            await sourceLibrary.refreshConnectedSourcesNow()
            isSyncing = false
        }
    }
}
