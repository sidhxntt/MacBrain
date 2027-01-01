import ServiceManagement

/// Whether macOS opens MacBrain when the user logs in. macOS keeps this, and
/// the user can change it in System Settings too, so it is always read anew.
@MainActor
final class LoginItem: ObservableObject {
    @Published private(set) var status = SMAppService.mainApp.status
    @Published private(set) var failure: String?

    var isEnabled: Bool { status == .enabled || status == .requiresApproval }

    func reload() { status = SMAppService.mainApp.status }

    func setEnabled(_ isEnabled: Bool) {
        failure = nil
        do {
            if isEnabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            failure = "macOS did not change this: \(error.localizedDescription)"
        }
        reload()
    }
}
