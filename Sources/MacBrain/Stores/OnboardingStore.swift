import Combine
import Foundation

@MainActor
final class OnboardingStore: ObservableObject {
    /// Kept across launches: macOS reopens MacBrain after Full Disk Access is
    /// allowed, and setup then goes on where it was.
    @Published private(set) var step: OnboardingStep {
        didSet { defaults.set(step.rawValue, forKey: Key.step) }
    }
    @Published private(set) var isPresented: Bool
    @Published private(set) var completionMode: OnboardingCompletionMode?

    private let defaults: UserDefaults

    private enum Key {
        static let completionMode = "com.macbrain.onboarding.completion-mode"
        static let step = "com.macbrain.onboarding.step"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let completionMode = defaults.string(forKey: Key.completionMode)
            .flatMap(OnboardingCompletionMode.init(rawValue:))
        self.completionMode = completionMode
        self.isPresented = completionMode == nil
        step = OnboardingStep(rawValue: defaults.integer(forKey: Key.step)) ?? .introduction
    }

    var canGoBack: Bool { step != .introduction }
    var canAdvance: Bool { step != .ready }

    func advance() {
        guard let next = OnboardingStep(rawValue: step.rawValue + 1) else { return }
        step = next
    }

    func goBack() {
        guard let previous = OnboardingStep(rawValue: step.rawValue - 1) else { return }
        step = previous
    }

    func complete(mode: OnboardingCompletionMode) {
        completionMode = mode
        defaults.set(mode.rawValue, forKey: Key.completionMode)
        isPresented = false
    }

    func reopen() {
        step = .introduction
        isPresented = true
    }
}
