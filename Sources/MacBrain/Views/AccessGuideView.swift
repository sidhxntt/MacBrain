import AppKit
import SwiftUI

/// Shown when macOS refuses a source: what to switch on, whether it worked,
/// and a relaunch for when macOS does not apply it to the running app.
struct AccessGuideView: View {
    let kind: SourceConnectorKind
    @ObservedObject var store: SourceLibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var hasOpenedSettings = false

    private enum Progress: Equatable { case refused, connecting, connected, failed(String) }

    private var progress: Progress {
        let records = store.records.filter { $0.kind == kind }
        if records.contains(where: { $0.status == .ready }) { return .connected }
        if store.isSyncing(kind: kind) || records.contains(where: { store.isSyncing($0) || $0.status == .syncing }) { return .connecting }
        if let failed = records.first(where: { $0.status == .failed }) {
            return .failed(failed.lastError ?? "It could not be read.")
        }
        return .refused
    }

    private var guide: AccessSteps {
        AccessSteps(kind: kind, appName: Bundle.main.bundleURL.deletingPathExtension().lastPathComponent)
    }

    var body: some View {
        let guide = guide
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 12) {
                Image(systemName: kind.symbolName)
                    .font(.system(size: 24))
                    .accessibilityHidden(true)
                Text(guide.title)
                    .font(Brand.title(32))
                    .accessibilityAddTraits(.isHeader)
            }

            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(guide.steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text("\(index + 1)")
                            .font(Brand.label(15))
                            .frame(width: 24, height: 24)
                            .background(Brand.ink.opacity(0.1), in: Circle())
                        Text(step)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }

            if guide.mayNeedRelaunch, progress == .refused {
                DraggableApp()
            }

            status
                .font(.callout)
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)

            HStack(spacing: 16) {
                if progress == .connected {
                    Button("Done") { dismiss() }
                        .buttonStyle(OnboardingButtonStyle(tone: .white))
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Open System Settings", action: openSettings)
                        .buttonStyle(OnboardingButtonStyle(tone: .white))
                        .keyboardShortcut(.defaultAction)
                    if guide.mayNeedRelaunch, hasOpenedSettings {
                        Button("Relaunch MacBrain", action: AppRelauncher.relaunch)
                            .buttonStyle(.plain)
                            .underline()
                    }
                    Spacer()
                    Button("Later") { dismiss() }
                        .buttonStyle(.plain)
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(28)
        .frame(width: 480)
        .foregroundStyle(Brand.ink)
        .tint(Brand.ink)
        .background(Brand.paper)
        .environment(\.colorScheme, .light)
        .task { await store.watchForAllowedAccess() }
    }

    @ViewBuilder
    private var status: some View {
        switch progress {
        case .refused where hasOpenedSettings:
            HStack(spacing: 10) {
                ProgressView().progressViewStyle(.brand)
                Text(guide.mayNeedRelaunch
                    ? "Waiting for access. Switched it on and nothing happens? Relaunch MacBrain; it goes on where it was."
                    : "Waiting for access. MacBrain connects by itself after that.")
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .refused:
            Text("macOS lets only you allow this. MacBrain reads it on this Mac and sends it nowhere.")
                .fixedSize(horizontal: false, vertical: true)
        case .connecting:
            HStack(spacing: 10) {
                ProgressView().progressViewStyle(.brand)
                Text("Access is allowed. Connecting \(kind.shortName)…")
            }
        case .connected:
            Label("\(kind.shortName) is connected.", systemImage: "checkmark.circle.fill")
        case .failed(let message):
            HStack(spacing: 12) {
                Text(message)
                    .lineLimit(3)
                Button("Try again") { store.records.filter { $0.kind == kind }.forEach(store.sync) }
                    .buttonStyle(.plain)
                    .underline()
            }
        }
    }

    /// System Settings opens in the middle, over the icon to drag. At the right
    /// edge this window stays beside it.
    private func makeRoomForSettings() {
        guard let sheet = NSApp.keyWindow, let window = sheet.sheetParent ?? Optional(sheet),
              let screen = window.screen?.visibleFrame else { return }
        var frame = window.frame
        frame.origin.x = screen.maxX - frame.width
        window.setFrame(frame, display: true, animate: true)
    }

    private func openSettings() {
        hasOpenedSettings = true
        if kind.needsFullDiskAccess { makeRoomForSettings() }
        if let url = kind.privacySettingsURL { NSWorkspace.shared.open(url) }
    }
}

/// The app itself, to be dropped on the list in System Settings, which spares
/// looking for it in a file window.
private struct DraggableApp: View {
    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath))
                .resizable()
                .frame(width: 40, height: 40)
            Text("Drag this icon into the list")
                .font(.callout.weight(.medium))
            Spacer(minLength: 0)
            Image(systemName: "hand.draw")
                .accessibilityHidden(true)
        }
        .padding(10)
        .background(Brand.ink.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .overlay { FileDragSource(url: Bundle.main.bundleURL) }
        .help("Drag MacBrain into the list in System Settings")
        .accessibilityElement(children: .combine)
    }
}

enum AppRelauncher {
    /// Opens MacBrain again once this one has quit.
    @MainActor static func relaunch() {
        let waiter = Process()
        waiter.executableURL = URL(fileURLWithPath: "/bin/sh")
        // The path is an argument, never part of the command.
        waiter.arguments = [
            "-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$2\"", "sh",
            String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath,
        ]
        guard (try? waiter.run()) != nil else { return }
        NSApp.terminate(nil)
    }
}
