import AppKit
import SwiftUI

/// Observes the native navigation-title area without replacing the desktop header.
struct DesktopChatHeaderRenameMonitor: NSViewRepresentable {
    let title: String
    let onRename: @MainActor @Sendable () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(title: title, onRename: onRename)
    }

    func makeNSView(context: Context) -> NSView {
        let view = MonitorView(frame: .zero)
        view.coordinator = context.coordinator
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.title = title
        context.coordinator.onRename = onRename
        context.coordinator.installMonitor(for: view)
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.removeMonitor()
    }

    @MainActor
    final class Coordinator {
        /// How far below the window's top the title may be.
        private static let headerHeight: CGFloat = 56
        /// Where the title starts beside the window's buttons, without a chat list.
        private static let windowButtonsWidth: CGFloat = 80

        var title: String
        var onRename: @MainActor @Sendable () -> Void
        private weak var window: NSWindow?
        private var monitor: Any?

        init(title: String, onRename: @escaping @MainActor @Sendable () -> Void) {
            self.title = title
            self.onRename = onRename
        }

        func installMonitor(for view: NSView) {
            guard window !== view.window else { return }
            removeMonitor()
            window = view.window
            guard window != nil else { return }

            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self, weak view] event in
                guard event.clickCount == 2, let self, let view, let window = self.window, event.window === window,
                      self.isOnTitle(event.locationInWindow, in: window, chatMinX: view.convert(view.bounds, to: nil).minX)
                else { return event }
                Task { @MainActor in self.onRename() }
                // Otherwise the same double-click would also zoom the window.
                return nil
            }
        }

        private func isOnTitle(_ location: NSPoint, in window: NSWindow, chatMinX: CGFloat) -> Bool {
            let width = (title as NSString).size(
                withAttributes: [.font: NSFont.systemFont(ofSize: 15, weight: .semibold)]
            ).width
            let start = max(chatMinX, Self.windowButtonsWidth)
            // Beside the list the title starts at once; without it, after the
            // button that shows the list.
            let end = start + (chatMinX > Self.windowButtonsWidth ? 24 : 72) + width
            return location.y >= window.frame.height - Self.headerHeight && (start...end).contains(location.x)
        }

        func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
            monitor = nil
            window = nil
        }
    }

    final class MonitorView: NSView {
        weak var coordinator: Coordinator?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            coordinator?.installMonitor(for: self)
        }
    }
}
