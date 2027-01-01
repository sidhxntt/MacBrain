import Combine
import Foundation

/// The choices made in Settings, kept across launches.
@MainActor
final class AppSettingsStore: ObservableObject {
    @Published var syncFrequency: SyncFrequency {
        didSet { defaults.set(syncFrequency.rawValue, forKey: Key.syncFrequency) }
    }
    @Published var pausesOnBattery: Bool {
        didSet { defaults.set(pausesOnBattery, forKey: Key.pausesOnBattery) }
    }
    @Published var chatRetention: ChatRetention {
        didSet { defaults.set(chatRetention.rawValue, forKey: Key.chatRetention) }
    }
    /// `nil` when the user removed it.
    @Published var shortcut: GlobalShortcut? {
        didSet { defaults.set((try? JSONEncoder().encode(shortcut)) ?? Data(), forKey: Key.shortcut) }
    }

    private let defaults: UserDefaults

    private enum Key {
        static let syncFrequency = "MacBrain.Settings.syncFrequency"
        static let pausesOnBattery = "MacBrain.Settings.pausesOnBattery"
        static let chatRetention = "MacBrain.Settings.chatRetention"
        static let shortcut = "MacBrain.Settings.shortcut"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        syncFrequency = defaults.string(forKey: Key.syncFrequency).flatMap(SyncFrequency.init) ?? .fiveMinutes
        pausesOnBattery = defaults.bool(forKey: Key.pausesOnBattery)
        chatRetention = defaults.string(forKey: Key.chatRetention).flatMap(ChatRetention.init) ?? .forever
        if let saved = defaults.data(forKey: Key.shortcut) {
            shortcut = try? JSONDecoder().decode(GlobalShortcut?.self, from: saved)
        } else {
            shortcut = .standard
        }
    }
}
