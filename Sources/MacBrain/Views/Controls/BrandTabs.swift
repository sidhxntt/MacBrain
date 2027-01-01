import SwiftUI

/// Tabs as in the website's top bar: capitals in a dark capsule, the open one
/// on yellow.
struct BrandTabs<Value: Hashable & Identifiable>: View {
    let label: String
    let values: [Value]
    @Binding var selection: Value
    let title: (Value) -> String

    init(_ label: String, selection: Binding<Value>, values: [Value], title: @escaping (Value) -> String) {
        self.label = label
        self.values = values
        self.title = title
        _selection = selection
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(values) { value in
                Button(title(value)) { selection = value }
                    .buttonStyle(BrandTabStyle(isSelected: value == selection))
                    .accessibilityAddTraits(value == selection ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Brand.raised, in: Capsule())
        .overlay { Capsule().strokeBorder(Brand.paper.opacity(0.14), lineWidth: 1) }
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

private struct BrandTabStyle: ButtonStyle {
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, isSelected: isSelected)
    }

    private struct Face: View {
        let configuration: Configuration
        let isSelected: Bool
        @State private var isHovering = false

        var body: some View {
            configuration.label
                .font(Brand.label(12))
                .tracking(0.7)
                .textCase(.uppercase)
                .lineLimit(1)
                .foregroundStyle(isSelected ? Brand.ink : Brand.paper.opacity(isHovering ? 1 : 0.7))
                .padding(.horizontal, 14)
                .frame(minHeight: 26)
                .background(isSelected ? Brand.saffron : Brand.paper.opacity(isHovering ? 0.1 : 0), in: Capsule())
                .opacity(configuration.isPressed ? 0.8 : 1)
                .contentShape(Capsule())
                .onHover { isHovering = $0 }
        }
    }
}
