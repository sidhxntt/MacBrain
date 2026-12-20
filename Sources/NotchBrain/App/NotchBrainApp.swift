import AppKit
import SwiftUI

@main
struct NotchBrainApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("NotchBrain") {
            NotchBrainWorkspaceView(coordinator: appDelegate.coordinator)
                .frame(minWidth: 960, minHeight: 680)
        }
        .defaultSize(width: 1_220, height: 800)

        Settings {
            NotchBrainPreferencesView(coordinator: appDelegate.coordinator)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let coordinator = AppCoordinator()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(OverlayWindowPolicy.applicationActivationPolicy)
        coordinator.start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task { @MainActor [coordinator] in
            await coordinator.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
