import SwiftUI

struct OllamaSetupView: View {
    @ObservedObject var store: InferenceStore

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Local AI with Ollama", systemImage: "cpu")
                .font(Brand.title(22))

            statusContent

            if !store.availableModels.isEmpty {
                modelSelection
            }

            ModelChangeNoticeView(store: store)

            if let lastError = store.lastError {
                Label(lastError, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack {
                Button("Check local setup", systemImage: "arrow.clockwise") {
                    Task { await store.refresh() }
                }
                .buttonStyle(.brandQuiet)

                Spacer()
            }
        }
        .padding(16)
        .adaptiveGlass(role: .assistantMessage, in: RoundedRectangle(cornerRadius: 12))
        .task { await store.refresh() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Ollama local AI setup")
    }

    @ViewBuilder
    private var statusContent: some View {
        switch store.status {
        case .checking:
            HStack(spacing: 8) {
                ProgressView().progressViewStyle(.brand)
                Text("Checking Ollama on this Mac…")
                    .foregroundStyle(.secondary)
            }
        case .runtimeMissing:
            VStack(alignment: .leading, spacing: 8) {
                Text("Ollama is not running")
                    .font(.subheadline.weight(.semibold))
                Text("MacBrain uses Ollama only on this Mac. Install it, open it once, then return here to download models.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Link("Get Ollama for Mac", destination: URL(string: "https://ollama.com/download/mac")!)
                    .buttonStyle(.brand)
            }
        case let .unavailable(message):
            VStack(alignment: .leading, spacing: 6) {
                Label("Ollama needs attention", systemImage: "exclamationmark.triangle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .ready:
            VStack(alignment: .leading, spacing: 8) {
                Label(store.isReadyForLocalChat ? "Local AI is ready" : "Choose local models", systemImage: store.isReadyForLocalChat ? "checkmark.circle.fill" : "arrow.down.circle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(store.isReadyForLocalChat ? .green : .primary)

                if store.missingRequiredModels.isEmpty {
                    Text("Chat and embeddings run locally through Ollama. No hosted model is used.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Recommended for this Mac: Qwen3 8B for chat and Nomic Embed Text for retrieval.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(store.missingRequiredModels) { profile in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(profile.displayName).font(.subheadline.weight(.medium))
                                Text("~\(profile.estimatedDiskGB, specifier: "%.1f") GB disk · ~\(profile.estimatedMemoryGB, specifier: "%.0f") GB memory")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            downloadState(of: profile)
                        }
                    }
                    if store.setupProgress != nil {
                        HStack {
                            Text("The download goes on when you leave this page.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Cancel", role: .cancel, action: store.cancelDownload)
                                .buttonStyle(.brandQuiet)
                        }
                    }
                }
            }
        }
    }

    /// One button downloads every missing model, one after the other.
    @ViewBuilder
    private func downloadState(of profile: LocalModelProfile) -> some View {
        if store.setupProgress == nil {
            Button(store.setupDownloadFailed ? "Try again" : "Download", action: store.downloadRequiredModels)
                .buttonStyle(.brand)
        } else if store.downloadingModel == profile {
            HStack(spacing: 8) {
                Text("Downloading")
                ProgressView(value: store.downloadingModelProgress)
                    .progressViewStyle(.brand)
                    .frame(width: 80)
                Text(store.downloadingModelProgress, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit()
            }
            .font(.caption.weight(.medium))
            .accessibilityElement(children: .combine)
        } else {
            Text("Next")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
    }

    private var modelSelection: some View {
        VStack(alignment: .leading, spacing: 8) {
            modelPicker("Chat model", selection: $store.selectedChatModel, models: store.availableChatModels)
            modelPicker("Embedding model", selection: $store.selectedEmbeddingModel, models: store.availableEmbeddingModels)
            Text("Only models on this Mac are listed. Ollama’s online models are left out.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let warning = store.selectedModelMemoryWarning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Button("Unload idle chat model") {
                Task { await store.unloadIdleChatModel() }
            }
            .buttonStyle(.brandQuiet)
            .help("Release the local model when your Ollama provider supports unloading")
        }
    }

    private func modelPicker(_ label: String, selection: Binding<String>, models: [InferenceModel]) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .frame(width: 116, alignment: .leading)
                .accessibilityHidden(true)
            BrandPicker(label, selection: selection, values: models.map { $0.name }, fillsWidth: true, title: { $0 })
        }
    }
}
