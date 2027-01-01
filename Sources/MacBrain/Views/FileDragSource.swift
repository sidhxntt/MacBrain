import AppKit
import SwiftUI

/// Lies over a view and lets a file be dragged from it as from the Finder.
/// System Settings takes no other kind of drag for its lists of apps.
struct FileDragSource: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> NSView { DragView(url: url) }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class DragView: NSView, NSDraggingSource {
        private let url: URL

        init(url: URL) {
            self.url = url
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        // Otherwise the first drag would only bring the window to the front.
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {}

        override func mouseDragged(with event: NSEvent) {
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            let point = convert(event.locationInWindow, from: nil)
            item.setDraggingFrame(
                NSRect(x: point.x - 24, y: point.y - 24, width: 48, height: 48),
                contents: NSWorkspace.shared.icon(forFile: url.path)
            )
            beginDraggingSession(with: [item], event: event, source: self)
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            [.copy, .link, .generic]
        }

        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    }
}
