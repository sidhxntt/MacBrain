import SwiftUI

struct BrandMenuItem: Identifiable {
    let title: String
    var systemImage: String?
    var role: ButtonRole?
    var isDisabled = false
    let action: @MainActor () -> Void

    var id: String { title }
}

/// A button that opens a short list of actions. Give it a button style: with a
/// symbol it is an icon, without one its title and an arrow.
struct BrandMenu: View {
    let title: String
    let systemImage: String?
    let items: [BrandMenuItem]
    @State private var isOpen = false

    init(_ title: String, systemImage: String? = nil, items: [BrandMenuItem]) {
        self.title = title
        self.systemImage = systemImage
        self.items = items
    }

    var body: some View {
        Button { isOpen = true } label: {
            if let systemImage {
                Image(systemName: systemImage)
            } else {
                HStack(spacing: 6) {
                    Text(title)
                    Image(systemName: "chevron.down").font(.caption2.weight(.bold))
                }
            }
        }
        .accessibilityLabel(title)
        .popover(isPresented: $isOpen, arrowEdge: .bottom) { rows }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(items) { item in
                Button(role: item.role) { choose(item) } label: {
                    HStack(spacing: 8) {
                        if let symbol = item.systemImage {
                            Image(systemName: symbol).frame(width: 18)
                        }
                        Text(item.title)
                    }
                }
                .buttonStyle(BrandRowButtonStyle())
                .disabled(item.isDisabled)
            }
        }
        .padding(6)
        .frame(minWidth: 170)
        .background(Brand.raised)
    }

    /// The list closes first, so that an action can open a dialog of its own.
    private func choose(_ item: BrandMenuItem) {
        isOpen = false
        let action = item.action
        Task { @MainActor in action() }
    }
}
