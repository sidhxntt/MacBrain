import SwiftUI

enum SettingsPane: String, CaseIterable, Identifiable {
    case general, sources, privacy, localAI, advanced, about

    var id: Self { self }

    var title: String {
        switch self {
        case .general: "General"
        case .sources: "Sources"
        case .privacy: "Privacy"
        case .localAI: "Local AI"
        case .advanced: "Advanced"
        case .about: "About"
        }
    }
}

/// Settings, one subject at a time.
struct MacBrainPreferencesView: View {
    let coordinator: AppCoordinator
    @State private var pane: SettingsPane

    init(coordinator: AppCoordinator, pane: SettingsPane = .general) {
        self.coordinator = coordinator
        _pane = State(initialValue: pane)
    }

    var body: some View {
        VStack(spacing: 0) {
            BrandTabs("Settings section", selection: $pane, values: SettingsPane.allCases, title: { $0.title })
                .padding(.top, 16)
                .padding(.bottom, 4)

            ScrollView {
                VStack(alignment: .leading, spacing: 24) { content }
                    .padding(20)
            }
        }
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Brand.black)
        .navigationTitle("Settings")
    }

    @ViewBuilder
    private var content: some View {
        switch pane {
        case .general:
            GeneralSettingsPane(settings: coordinator.settings, shortcutController: coordinator.shortcutController)
        case .sources:
            SourceSettingsPane(settings: coordinator.settings, sourceLibrary: coordinator.sourceLibrary)
        case .privacy:
            PrivacySettingsPane(
                settings: coordinator.settings, chatStore: coordinator.chatStore,
                memoryStore: coordinator.memoryStore, storage: coordinator.storageStore
            )
        case .localAI:
            // A card of its own, which setup shows too.
            OllamaSetupView(store: coordinator.inferenceStore)
        case .advanced:
            AnswerFeedbackSettingsSection(chatStore: coordinator.chatStore)
            SettingsSection("Setup") {
                SettingRow("Setup guide", detail: "Go through the first steps again. Nothing you connected is removed.") {
                    Button("Run Again", action: coordinator.onboardingStore.reopen)
                        .buttonStyle(.brandQuiet)
                }
            }
        case .about:
            AboutSettingsPane()
        }
    }
}
