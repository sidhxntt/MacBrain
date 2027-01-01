import Foundation
import IOKit.ps

/// Whether the Mac runs on its battery, kept current.
@MainActor
final class PowerMonitor: ObservableObject {
    @Published private(set) var isOnBattery = PowerMonitor.readsBattery()
    private nonisolated(unsafe) var source: CFRunLoopSource?

    init() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let monitor = Unmanaged<PowerMonitor>.fromOpaque(context).takeUnretainedValue()
            // The source is on the main run loop.
            MainActor.assumeIsolated { monitor.update() }
        }, context)?.takeRetainedValue()
        if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode) }
    }

    deinit {
        if let source { CFRunLoopSourceInvalidate(source) }
    }

    private func update() {
        let isOnBattery = Self.readsBattery()
        if isOnBattery != self.isOnBattery { self.isOnBattery = isOnBattery }
    }

    private nonisolated static func readsBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return type as String == kIOPSBatteryPowerValue
    }
}
