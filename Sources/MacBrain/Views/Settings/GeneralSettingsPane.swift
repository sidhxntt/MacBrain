import ServiceManagement
import SwiftUI

struct GeneralSettingsPane: View {
    @ObservedObject var settings: AppSettingsStore
    @ObservedObject var shortcutController: GlobalShortcutController
    @StateObject private var loginItem = LoginItem()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        SettingsSection("Opening MacBrain") {
            SettingRow("Keyboard shortcut", detail: shortcutDetail) {
                ShortcutRecorder(shortcut: $settings.shortcut)
            }

            SettingRow("Open at login", detail: loginDetail) {
                HStack(spacing: 10) {
                    if loginItem.status == .requiresApproval {
                        Button("Open Login Items", action: SMAppService.openSystemSettingsLoginItems)
                            .buttonStyle(.brandQuiet)
                    }
                    Toggle("Open at login", isOn: Binding(get: { loginItem.isEnabled }, set: loginItem.setEnabled))
                        .toggleStyle(.brandSwitch)
                }
            }
        }
        .onAppear(perform: loginItem.reload)
        .onChange(of: scenePhase) { loginItem.reload() }
    }

    private var shortcutDetail: String {
        shortcutController.isUnavailable
            ? "Another app uses this shortcut. Choose a different one."
            : "Opens MacBrain from any app, and hides it again."
    }

    private var loginDetail: String {
        if let failure = loginItem.failure { return failure }
        return loginItem.status == .requiresApproval
            ? "macOS is waiting for you to allow this in System Settings."
            : "Your sources are kept up to date only while MacBrain is open."
    }
}
