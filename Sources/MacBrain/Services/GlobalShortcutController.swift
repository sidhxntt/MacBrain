import Carbon.HIToolbox
import Foundation

/// Registers the key combination that opens MacBrain with macOS. Needs no
/// Accessibility permission: macOS reports this one combination and no other key.
@MainActor
final class GlobalShortcutController: ObservableObject {
    /// Another app has the combination, so pressing it does nothing here.
    @Published private(set) var isUnavailable = false
    var onPress: () -> Void = {}
    private nonisolated(unsafe) var hotKey: EventHotKeyRef?
    private nonisolated(unsafe) var handler: EventHandlerRef?

    deinit {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
    }

    func register(_ shortcut: GlobalShortcut?) {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        isUnavailable = false
        guard let shortcut else { return }
        installHandler()
        let id = EventHotKeyID(signature: 0x4D42_524E, id: 1)
        let status = RegisterEventHotKey(
            shortcut.keyCode, shortcut.carbonModifiers, id, GetApplicationEventTarget(), 0, &hotKey
        )
        isUnavailable = status != noErr
    }

    private func installHandler() {
        guard handler == nil else { return }
        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
            guard let context else { return OSStatus(eventNotHandledErr) }
            let controller = Unmanaged<GlobalShortcutController>.fromOpaque(context).takeUnretainedValue()
            // Carbon calls back on the main thread.
            MainActor.assumeIsolated { controller.onPress() }
            return noErr
        }, 1, &pressed, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }
}
