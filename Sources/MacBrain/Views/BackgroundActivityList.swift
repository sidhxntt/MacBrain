import SwiftUI

/// What goes on in the background, one line each. Empty when nothing does.
struct BackgroundActivityList: View {
    @ObservedObject var inferenceStore: InferenceStore
    @ObservedObject var sourceLibrary: SourceLibraryStore
    /// As a strip above the chat, the sources and the settings.
    var isBar = false
    /// Without it only what needs the user is listed.
    var showsProgress = true
    /// The chat waits for the sources to be learned, also between two passes.
    var isWaitingForIndex = false
    @State private var guidedKind: SourceConnectorKind?

    private var activities: [BackgroundActivity] {
        [
            BackgroundActivity.brain(inferenceStore),
            .access(records: sourceLibrary.records),
            .sources(records: sourceLibrary.records, healthBySourceID: sourceLibrary.indexHealthBySourceID),
            .index(
                isBuilding: sourceLibrary.isBuildingSemanticIndex || isWaitingForIndex,
                healthBySourceID: sourceLibrary.indexHealthBySourceID
            ),
        ].compactMap { activity in
            guard let activity, showsProgress else {
                if case .access = activity?.kind { return activity }
                return nil
            }
            return activity
        }
    }

    private func act(on activity: BackgroundActivity) {
        if case .access(let kind) = activity.kind {
            guidedKind = kind
        } else {
            inferenceStore.downloadRequiredModels()
        }
    }

    var body: some View {
        let activities = activities
        if !activities.isEmpty {
            VStack(spacing: 6) {
                ForEach(activities) { activity in
                    BackgroundActivityRow(activity: activity) { act(on: activity) }
                }
            }
            .padding(.vertical, isBar ? 8 : 0)
            .frame(maxWidth: isBar ? .infinity : nil)
            .background(isBar ? Brand.raised : .clear)
            .help("This goes on in the background. You can keep using MacBrain meanwhile.")
            .sheet(item: $guidedKind) { AccessGuideView(kind: $0, store: sourceLibrary) }
        }
    }
}

private struct BackgroundActivityRow: View {
    let activity: BackgroundActivity
    let retry: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(activity.title)
                .lineLimit(1)
            if let retryTitle = activity.retryTitle {
                Button(retryTitle, action: retry)
                    .buttonStyle(.plain)
                    .underline()
            } else if let fraction = activity.fraction {
                ProgressView(value: fraction)
                    .progressViewStyle(.brand)
                    .frame(width: 120)
                Text(fraction, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit()
            } else if activity.isRunning {
                ProgressView()
                    .progressViewStyle(.brand)
            }
        }
        .font(.caption.weight(.medium))
        .frame(minHeight: 16)
        .accessibilityElement(children: activity.retryTitle == nil ? .combine : .contain)
    }
}
