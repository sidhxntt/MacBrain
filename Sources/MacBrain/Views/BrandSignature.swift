import AppKit
import SwiftUI

/// The painted MacBrain name, in the current foreground colour. The app's icon
/// is drawn from the same picture.
struct BrandSignature: View {
    /// Read once: the chat list, which shows it, is drawn again with every
    /// piece of an answer.
    @MainActor private static let image: NSImage? = Bundle.main
        .url(forResource: "signature", withExtension: "svg")
        .flatMap { NSImage(contentsOf: $0) }

    var body: some View {
        if let image = Self.image {
            Image(nsImage: image)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .accessibilityLabel("MacBrain")
        } else {
            Text("MacBrain")
                .font(Brand.titleItalic(30))
        }
    }
}
