import SwiftUI

/// Says that a local model changed behind its name, until the user has read it.
/// Shows nothing otherwise.
struct ModelChangeNoticeView: View {
    @ObservedObject var store: InferenceStore

    var body: some View {
        if !store.modelChanges.isEmpty {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(store.modelChanges) { change in
                        Label(change.notice, systemImage: "arrow.triangle.2.circlepath")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .font(.callout)
                Spacer(minLength: 0)
                Button("Dismiss", action: store.dismissModelChanges)
                    .buttonStyle(.brandQuiet)
            }
            .padding(12)
            .background(Brand.raised)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Local model updated")
        }
    }
}
