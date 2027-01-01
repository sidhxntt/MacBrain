import SwiftUI

extension View {
    /// Asks before something happens. With the destructive role the button is red
    /// and the Return key does not press it.
    func brandDialog(
        _ title: String,
        message: String,
        isPresented: Binding<Bool>,
        confirm: String,
        role: ButtonRole? = nil,
        action: @escaping @MainActor () -> Void
    ) -> some View {
        sheet(isPresented: isPresented) {
            BrandDialog(title: title, message: message, confirm: confirm, role: role, action: action)
        }
    }

    /// Says something that only has to be read.
    func brandNotice(_ title: String, message: String, isPresented: Binding<Bool>) -> some View {
        sheet(isPresented: isPresented) {
            BrandDialog(title: title, message: message, confirm: nil, role: nil, action: {})
        }
    }
}

private struct BrandDialog: View {
    // Kept as they were when the dialog opened: what they are made from can be
    // gone while it closes.
    @State private var title: String
    @State private var message: String
    let confirm: String?
    let role: ButtonRole?
    let action: @MainActor () -> Void
    @Environment(\.dismiss) private var dismiss

    init(title: String, message: String, confirm: String?, role: ButtonRole?, action: @escaping @MainActor () -> Void) {
        _title = State(initialValue: title)
        _message = State(initialValue: message)
        self.confirm = confirm
        self.role = role
        self.action = action
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(Brand.title(26))
                .fixedSize(horizontal: false, vertical: true)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Spacer(minLength: 0)
                if let confirm {
                    Button("Cancel") { dismiss() }
                        .buttonStyle(.brandQuiet)
                        .keyboardShortcut(.cancelAction)
                    confirmButton(confirm)
                } else {
                    Button("OK") { dismiss() }
                        .buttonStyle(.brand)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(.top, 10)
        }
        .padding(24)
        .frame(width: 400, alignment: .leading)
        .background(Brand.black)
    }

    @ViewBuilder
    private func confirmButton(_ title: String) -> some View {
        let button = Button(title, role: role) {
            action()
            dismiss()
        }
        .buttonStyle(.brand)

        if role == .destructive {
            button
        } else {
            button.keyboardShortcut(.defaultAction)
        }
    }
}
