import AppKit
import ApplicationServices

/// Waiting for the user to answer a permission question from macOS.
enum PermissionWait {
    /// Beats for the sync that asks until it is cancelled: the watchdog would
    /// otherwise stop that sync after two minutes without progress, while the
    /// question is still on the screen.
    static func keepingSyncAlive(every interval: Duration = .seconds(15)) -> Task<Void, Never> {
        // A task made here takes the sync's heartbeat with it.
        Task {
            while !Task.isCancelled {
                SyncHeartbeat.beat(SyncProgress(activity: "Waiting for your permission", completed: 0))
                try? await Task.sleep(for: interval)
            }
        }
    }

    /// Asks whether MacBrain may control `bundleIdentifier`, once; afterwards
    /// macOS answers by itself.
    ///
    /// A script that is sent without asking first waits on the main thread and
    /// gives up after its own timeout, so an app that is frozen and then fails
    /// is all that is seen of a question answered slowly.
    static func automationStatus(bundleIdentifier: String) async -> OSStatus {
        // macOS only asks about an app that is running.
        if NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            configuration.addsToRecentItems = false
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        }
        let waiting = keepingSyncAlive()
        defer { waiting.cancel() }
        return await withCheckedContinuation { continuation in
            // The call returns when the user has answered.
            DispatchQueue.global(qos: .userInitiated).async {
                let target = NSAppleEventDescriptor(bundleIdentifier: bundleIdentifier)
                continuation.resume(returning: AEDeterminePermissionToAutomateTarget(
                    target.aeDesc, typeWildCard, typeWildCard, true
                ))
            }
        }
    }
}
