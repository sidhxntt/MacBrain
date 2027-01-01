import SwiftUI

extension View {
    /// A text field as a dark field with a hairline, yellow while it is typed in.
    func brandField() -> some View { modifier(BrandField()) }
}

private struct BrandField: ViewModifier {
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .focused($isFocused)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Brand.black, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(isFocused ? Brand.saffron : Brand.paper.opacity(0.18), lineWidth: 1)
            }
    }
}
