import AppKit
import SwiftUI

/// What the main window shows, at the one size it has: 760 × 640 with its title
/// bar, which is lower in setup, where it holds no buttons.
struct MainWindowView: View {
    private static let width: CGFloat = 760
    private static let height: CGFloat = 588
    private static let setupHeight: CGFloat = 612

    let coordinator: AppCoordinator
    @ObservedObject var onboardingStore: OnboardingStore

    var body: some View {
        MacBrainWorkspaceView(coordinator: coordinator)
            .frame(width: Self.width, height: onboardingStore.isPresented ? Self.setupHeight : Self.height)
            .background(FixedSizeWindow(hidesTitleBar: onboardingStore.isPresented))
    }
}

/// Keeps its window at the size of its content: no full screen, no zooming and
/// no resizing, also not by macOS when the window is dragged to an edge.
struct FixedSizeWindow: NSViewRepresentable {
    /// Setup's colours reach to the top of the window.
    var hidesTitleBar = false

    func makeNSView(context: Context) -> NSView { WindowView(hidesTitleBar: hidesTitleBar) }

    func updateNSView(_ view: NSView, context: Context) {
        guard let view = view as? WindowView else { return }
        view.hidesTitleBar = hidesTitleBar
        view.fixWindow()
    }

    private final class WindowView: NSView {
        var hidesTitleBar: Bool

        init(hidesTitleBar: Bool) {
            self.hidesTitleBar = hidesTitleBar
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            fixWindow()
        }

        func fixWindow() {
            guard let window else { return }
            window.styleMask.remove(.resizable)
            window.styleMask.insert(.fullSizeContentView)
            window.collectionBehavior.remove([.fullScreenPrimary, .fullScreenAuxiliary, .fullScreenAllowsTiling])
            window.collectionBehavior.insert([.fullScreenNone, .fullScreenDisallowsTiling])
            window.standardWindowButton(.zoomButton)?.isEnabled = false
            window.titlebarAppearsTransparent = hidesTitleBar
            window.titleVisibility = hidesTitleBar ? .hidden : .visible
        }
    }
}
