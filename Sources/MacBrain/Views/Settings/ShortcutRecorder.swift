import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Shows a shortcut and takes the next combination pressed after a click.
struct ShortcutRecorder: View {
    @Binding var shortcut: GlobalShortcut?
    @State private var monitor: Any?

    private var isRecording: Bool { monitor != nil }

    private var title: String {
        if isRecording { return "Press keys…" }
        return shortcut?.title ?? "Set Shortcut"
    }

    var body: some View {
        HStack(spacing: 4) {
            Button(title) {
                if isRecording { stop() } else { record() }
            }
            .buttonStyle(.brandQuiet)
            .help("Click, then press a combination with ⌘, ⌃ or ⌥. Esc cancels.")
            if shortcut != nil, !isRecording {
                Button("Remove shortcut", systemImage: "xmark") { shortcut = nil }
                    .buttonStyle(.brandIcon)
                    .help("Remove shortcut")
            }
        }
        .onDisappear(perform: stop)
    }

    private func record() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if Int(event.keyCode) == kVK_Escape {
                stop()
            } else if let pressed = GlobalShortcut(
                keyCode: event.keyCode, modifierFlags: event.modifierFlags,
                characters: event.charactersIgnoringModifiers
            ) {
                shortcut = pressed
                stop()
            } else {
                NSSound.beep()
            }
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
