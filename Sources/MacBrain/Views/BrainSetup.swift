import SwiftUI

extension InferenceStore {
    /// What setup and the locked chat say about the two models.
    var setupLine: String {
        if isBrainReady { return "The brain is ready. It works without the internet." }
        if setupProgress != nil { return "Your Mac stays awake until it is done. Just keep the lid open." }
        return switch brain {
        case .unknown: "Looking for the brain on this Mac."
        case .noOllama: "MacBrain thinks with Ollama, a free app. Install it and open it once; MacBrain notices."
        case .notResponding: "Ollama is on this Mac but does not answer. Open it, and MacBrain notices."
        case .missing, .ready: "One download of \(setupDownloadSize). After that it works without the internet."
        }
    }

    private var setupDownloadSize: String {
        let gigabytes = missingRequiredModels.reduce(0) { $0 + $1.estimatedDiskGB }
        return "\(gigabytes.formatted(.number.precision(.fractionLength(1)))) GB"
    }

    /// Notices by itself that Ollama was installed or opened. Ends with the
    /// view that waits.
    func watchForBrain() async {
        while !Task.isCancelled {
            if !isBrainReady, setupProgress == nil { await refresh() }
            try? await Task.sleep(for: .seconds(3))
        }
    }
}

/// How far the download is, that it is done, or what went wrong.
struct BrainSetupProgress: View {
    @ObservedObject var store: InferenceStore
    var label = "Downloading"

    var body: some View {
        if store.isBrainReady {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 40))
                .accessibilityLabel("Ready")
        } else if let fraction = store.setupProgress {
            VStack(spacing: 8) {
                ProgressView(value: fraction)
                    .progressViewStyle(.brand)
                    .tint(Brand.paper)
                    .frame(width: 320)
                BrandLabel(text: "\(label) \(fraction.formatted(.percent.precision(.fractionLength(0))))", size: 13)
                    .monospacedDigit()
            }
        } else if store.setupDownloadFailed, let error = store.lastError {
            Text(error)
                .font(.callout)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .frame(maxWidth: 420)
        }
    }
}

/// The step that is next. Nothing while the download runs or is done.
struct BrainSetupButton: View {
    @ObservedObject var store: InferenceStore

    var body: some View {
        let style = OnboardingButtonStyle(tone: .red)
        if !store.isBrainReady, store.setupProgress == nil {
            switch store.brain {
            case .noOllama:
                Link("Get Ollama", destination: URL(string: "https://ollama.com/download/mac")!).buttonStyle(style)
            case .missing:
                Button(store.setupDownloadFailed ? "Try again" : "Download the brain", action: store.downloadRequiredModels)
                    .buttonStyle(style)
            case .unknown, .notResponding, .ready:
                Button("Check again") { Task { await store.refresh() } }.buttonStyle(style)
            }
        }
    }
}

/// Stands where an empty chat invites a question, until one can be answered.
struct BrainLockedView: View {
    @ObservedObject var store: InferenceStore
    @ObservedObject var readiness: ReadinessStore

    var body: some View {
        // Takes the room there is, as the empty chat does, and never asks for
        // more than the window has.
        GeometryReader { geometry in
            page
                .frame(width: geometry.size.width, height: geometry.size.height)
        }
    }

    private var page: some View {
        VStack(spacing: 24) {
            VStack(spacing: 8) {
                Text("Getting the ").font(Brand.title(48)) + Text("brain ready.").font(Brand.titleItalic(48))
                Text(line)
                    .font(.title3)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 440)
            }
            if case .learning(let fraction) = readiness.lock {
                LearningProgress(fraction: fraction, minutesLeft: readiness.minutesLeft)
            } else {
                BrainSetupProgress(store: store, label: "Step 1 of 2: Downloading the brain ·")
                BrainSetupButton(store: store)
            }
            Text("You can ask questions when it is done. Sources and settings work already.")
                .font(.callout)
                .multilineTextAlignment(.center)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(Brand.paper)
        .background(Brand.red, in: RoundedRectangle(cornerRadius: 6))
        .padding(16)
        .accessibilityElement(children: .contain)
    }

    private var line: String {
        if case .learning = readiness.lock {
            return "Your Mac stays awake until it is done. Just keep the lid open."
        }
        return store.setupLine
    }
}

private struct LearningProgress: View {
    let fraction: Double?
    let minutesLeft: Int?

    private var text: String {
        guard let fraction else { return "Step 2 of 2: Connecting your sources" }
        let percent = "Step 2 of 2: Reading your sources · \(fraction.formatted(.percent.precision(.fractionLength(0))))"
        guard let minutesLeft else { return percent }
        return percent + (minutesLeft == 1 ? " · about a minute left" : " · about \(minutesLeft) minutes left")
    }

    var body: some View {
        VStack(spacing: 8) {
            Group {
                if let fraction {
                    ProgressView(value: fraction).frame(width: 320)
                } else {
                    ProgressView()
                }
            }
            .progressViewStyle(.brand)
            .tint(Brand.paper)
            BrandLabel(text: text, size: 13)
                .monospacedDigit()
        }
    }
}

/// Stands in the message field's place.
struct BrainLockedComposer: View {
    @ObservedObject var store: InferenceStore
    @ObservedObject var readiness: ReadinessStore

    private var text: String {
        if case .learning(let fraction) = readiness.lock {
            let percent = fraction.map { " (\($0.formatted(.percent.precision(.fractionLength(0)))))" } ?? ""
            return "You can ask when MacBrain has read your sources\(percent)."
        }
        if store.setupProgress != nil { return "You can ask when the brain is downloaded." }
        return switch store.brain {
        case .unknown: "Waking the brain…"
        case .noOllama, .notResponding: "You can ask when Ollama is open."
        case .missing, .ready: "You can ask when the brain is downloaded."
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.fill")
                .font(.caption)
            Text(text)
                .monospacedDigit()
            Spacer(minLength: 0)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .frame(height: 38)
        .background(Brand.raised, in: RoundedRectangle(cornerRadius: 19))
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 12)
        .accessibilityElement(children: .combine)
    }
}
