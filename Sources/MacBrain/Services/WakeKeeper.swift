import Foundation

/// Keeps the Mac from going to sleep by itself while the brain is made ready:
/// the download of the two models and the first reading of the sources, which
/// both stop in sleep. Not for anything later. The screen still turns off, and
/// closing the lid or choosing Sleep still works.
@MainActor
final class WakeKeeper {
    enum Work: Equatable {
        case downloading(Double)
        case reading(Double?)
    }

    private let begin: (String) -> any NSObjectProtocol
    private let end: (any NSObjectProtocol) -> Void
    /// Work that stands still this long is stuck, and no reason to stay awake.
    private let patience: Duration
    private var activity: (any NSObjectProtocol)?
    private var work: Work?
    private var patienceTask: Task<Void, Never>?

    var isKeepingAwake: Bool { activity != nil }

    init(
        patience: Duration = .seconds(900),
        begin: @escaping (String) -> any NSObjectProtocol = {
            ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: $0)
        },
        end: @escaping (any NSObjectProtocol) -> Void = { ProcessInfo.processInfo.endActivity($0) }
    ) {
        self.patience = patience
        self.begin = begin
        self.end = end
    }

    func update(_ work: Work?) {
        guard work != self.work else { return }
        self.work = work
        patienceTask?.cancel()
        guard work != nil else { return release() }
        if activity == nil { activity = begin("Getting MacBrain ready") }
        patienceTask = Task { [weak self, patience] in
            try? await Task.sleep(for: patience)
            guard !Task.isCancelled else { return }
            self?.release()
        }
    }

    private func release() {
        guard let activity else { return }
        end(activity)
        self.activity = nil
    }
}
