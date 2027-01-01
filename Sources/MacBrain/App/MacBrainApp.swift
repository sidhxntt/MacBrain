import AppKit
import SwiftUI

@main
struct MacBrainApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // macOS keeps the window's size under this name. The name is new, so a
        // size saved by the older, much larger window is not restored.
        WindowGroup("MacBrain", id: "compact-workspace") {
            MacBrainWorkspaceView(coordinator: appDelegate.coordinator)
                .frame(minWidth: 480, minHeight: 480)
        }
        .defaultSize(width: 760, height: 640)
        .defaultPosition(.center)

        Settings {
            MacBrainPreferencesView(coordinator: appDelegate.coordinator)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let coordinator = AppCoordinator()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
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
