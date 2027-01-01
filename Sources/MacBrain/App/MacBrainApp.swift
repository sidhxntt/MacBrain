import AppKit
import SwiftUI

@main
struct MacBrainApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // macOS keeps the window's place under this name.
        WindowGroup("MacBrain", id: "compact-workspace") {
            MainWindowView(coordinator: appDelegate.coordinator, onboardingStore: appDelegate.coordinator.onboardingStore)
                .tint(Brand.saffron)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Settings {
            MacBrainPreferencesView(coordinator: appDelegate.coordinator)
                .frame(width: 560, height: 480)
                .tint(Brand.saffron)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let coordinator = AppCoordinator()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        // MacBrain is black in both system appearances, sheets and menus too.
        NSApp.appearance = NSAppearance(named: .darkAqua)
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
