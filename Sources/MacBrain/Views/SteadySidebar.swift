import AppKit
import SwiftUI

/// Keeps the window's content inside the window while the side drawer opens.
///
/// Left alone, `NavigationSplitView` keeps the page at its full width during
/// the animation, as if the window could grow by the drawer's width. The page
/// slides out on the right, the toolbar drops its buttons, and everything jumps
/// into place at the end. Letting the drawer open by its layout constraints
/// makes the page narrow step by step instead.
/// SwiftUI has no setting for this; see https://developer.apple.com/forums/thread/857874
struct SteadySidebar: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ProbeView() }
    func updateNSView(_ view: NSView, context: Context) { Self.steady(from: view) }

    @MainActor static func steady(from view: NSView) {
        var responder: NSResponder? = view
        while let current = responder, !(current is NSSplitViewController) {
            responder = current.nextResponder
        }
        guard let controller = responder as? NSSplitViewController else { return }
        for item in controller.splitViewItems
        where item.behavior == .sidebar && item.collapseBehavior != .useConstraints {
            item.collapseBehavior = .useConstraints
        }
    }

    /// The split view can take its place above this view after the window does,
    /// so every layout looks again.
    private final class ProbeView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            SteadySidebar.steady(from: self)
        }

        override func layout() {
            super.layout()
            SteadySidebar.steady(from: self)
        }
    }
}
