import SwiftUI

struct AboutSettingsPane: View {
    var address = Website.address
    @Environment(\.openURL) private var openURL

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–"
    }

    var body: some View {
        VStack(spacing: 8) {
            BrandSignature()
                .frame(height: 56)
                .foregroundStyle(Brand.saffron)
            BrandLabel(text: "Version \(version)")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)

        SettingsSection(address == nil ? "On the website, soon" : "On the website") {
            ForEach(Website.Page.allCases) { page in
                SettingRow(page.title, detail: page.detail) {
                    Button("Open") {
                        if let address { openURL(page.url(on: address)) }
                    }
                    .buttonStyle(.brandQuiet)
                    .disabled(address == nil)
                    .accessibilityLabel("Open \(page.title) on the website")
                }
            }
        }
    }
}
