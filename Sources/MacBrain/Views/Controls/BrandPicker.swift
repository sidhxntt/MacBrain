import SwiftUI

/// A choice from a list: a dark field with the current value, which opens the
/// list below it.
struct BrandPicker<Value: Hashable>: View {
    let label: String
    let values: [Value]
    /// Takes the width there is instead of the width of its text.
    let fillsWidth: Bool
    let title: (Value) -> String
    let symbolName: (Value) -> String?
    @Binding var selection: Value
    @State private var isOpen = false

    init(
        _ label: String,
        selection: Binding<Value>,
        values: [Value],
        fillsWidth: Bool = false,
        symbolName: @escaping (Value) -> String? = { _ in nil },
        title: @escaping (Value) -> String
    ) {
        self.label = label
        self.values = values
        self.fillsWidth = fillsWidth
        self.title = title
        self.symbolName = symbolName
        _selection = selection
    }

    var body: some View {
        Button { isOpen = true } label: {
            HStack(spacing: 8) {
                line(for: selection)
                if fillsWidth { Spacer(minLength: 0) }
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Brand.saffron)
            }
        }
        .buttonStyle(BrandPickerFieldStyle())
        .popover(isPresented: $isOpen, arrowEdge: .bottom) { list }
        .accessibilityLabel(label)
        .accessibilityValue(title(selection))
    }

    @ViewBuilder
    private var list: some View {
        // A long list scrolls instead of growing past the screen.
        if values.count > 12 {
            ScrollView { rows }
                .frame(height: 340)
                .background(Brand.raised)
        } else {
            rows.background(Brand.raised)
        }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(values, id: \.self) { value in
                Button {
                    selection = value
                    isOpen = false
                } label: {
                    HStack(spacing: 8) {
                        line(for: value)
                        Spacer(minLength: 12)
                        Image(systemName: "checkmark")
                            .font(.caption.weight(.bold))
                            .opacity(value == selection ? 1 : 0)
                            .accessibilityHidden(true)
                    }
                }
                .buttonStyle(BrandRowButtonStyle())
                .accessibilityAddTraits(value == selection ? .isSelected : [])
            }
        }
        .padding(6)
        .frame(minWidth: 180)
    }

    private func line(for value: Value) -> some View {
        HStack(spacing: 8) {
            if let symbol = symbolName(value) {
                Image(systemName: symbol).frame(width: 18)
            }
            Text(title(value))
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

private struct BrandPickerFieldStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration)
    }

    private struct Face: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovering = false

        var body: some View {
            configuration.label
                .font(.callout)
                .foregroundStyle(Brand.paper)
                .padding(.horizontal, 10)
                .frame(minHeight: 28)
                .background(Brand.black, in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Brand.paper.opacity(isHovering ? 0.4 : 0.18), lineWidth: 1)
                }
                .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
                .contentShape(Rectangle())
                .onHover { isHovering = $0 }
        }
    }
}
