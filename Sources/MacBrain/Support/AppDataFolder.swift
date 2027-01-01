import Foundation

/// Where MacBrain keeps its database and its other files.
enum AppDataFolder {
    /// Only the app itself opens the user's data. Anything else that runs this
    /// code, such as the tests, gets an empty folder of its own.
    static let url: URL = {
        guard Bundle.main.bundleIdentifier == "com.macbrain.app" else {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("MacBrain-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacBrain", isDirectory: true)
    }()
}
