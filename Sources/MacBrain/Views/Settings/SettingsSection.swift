import SwiftUI

/// A titled card of settings. Its rows stand one point apart, and what shows
/// between them is the line.
struct SettingsSection<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            BrandLabel(text: title, size: 12)
                .foregroundStyle(.secondary)
                .padding(.leading, 2)
                .accessibilityAddTraits(.isHeader)

            VStack(spacing: 1) { content }
                .background(Brand.paper.opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Brand.paper.opacity(0.14), lineWidth: 1)
                }
        }
    }
}
