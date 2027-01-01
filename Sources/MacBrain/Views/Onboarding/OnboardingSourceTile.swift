import SwiftUI

struct OnboardingSourceTile: View {
    enum State: Equatable { case available, connecting, connected, needsAccess, failed }

    let kind: SourceConnectorKind
    let state: State
    let action: () -> Void
    @SwiftUI.State private var isHovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: kind.symbolName)
                    .font(.system(size: 22))
                    .frame(height: 26)
                Text(kind.shortName)
                    .font(.callout.weight(.semibold))
                statusView
                    .font(.caption)
                    .frame(height: 14)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 96)
            .foregroundStyle(state == .connected ? Brand.paper : Brand.ink)
            .background(fill, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(state == .needsAccess ? "Allow MacBrain in System Settings, then come back." : kind.privacyDescription)
        .accessibilityLabel("\(kind.shortName), \(status)")
    }

    private var fill: Color {
        state == .connected ? Brand.ink : Brand.ink.opacity(isHovering ? 0.14 : 0.07)
    }

    @ViewBuilder
    private var statusView: some View {
        if state == .connecting {
            ProgressView().progressViewStyle(.brand).tint(Brand.ink)
        } else {
            Text(status).opacity(state == .available ? 0.6 : 1)
        }
    }

    private var status: String {
        switch state {
        case .available: "Connect"
        case .connecting: "Connecting"
        case .connected: "Connected"
        case .needsAccess: "Allow access"
        case .failed: "Try again"
        }
    }
}
