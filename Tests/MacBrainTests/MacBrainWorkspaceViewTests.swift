import SwiftUI
import XCTest
@testable import MacBrain

@MainActor
final class MacBrainWorkspaceViewTests: XCTestCase {
    func testDesktopWorkspaceCanBeConstructed() {
        _ = MacBrainWorkspaceView(coordinator: AppCoordinator())
    }

    /// Content higher than the window is centred in it, which cuts off the name
    /// above the chat list and the message field.
    func testAnEmptyChatFitsTheWindowItOpensIn() {
        let host = NSHostingController(rootView: MacBrainWorkspaceView(coordinator: AppCoordinator()))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 760, height: 640))
        host.view.layoutSubtreeIfNeeded()

        XCTAssertLessThanOrEqual(host.view.fittingSize.height, 640)
    }

    func testDesktopWorkspaceUsesOnlyNativeSplitViewToggle() {
        XCTAssertFalse(MacBrainWorkspaceView.showsCustomSidebarToggle)
    }

    func testTheLockedChatFitsTheWindowToo() async {
        let onboarding = OnboardingStore(defaults: isolatedDefaults())
        onboarding.complete(mode: .limited)
        let inference = InferenceStore(provider: NoModels(), preferences: isolatedDefaults())
        await inference.refresh()
        XCTAssertEqual(inference.brain, .missing)
        let coordinator = AppCoordinator(inferenceStore: inference, onboardingStore: onboarding)
        let host = NSHostingController(rootView: MacBrainWorkspaceView(coordinator: coordinator))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 760, height: 640))
        host.view.layoutSubtreeIfNeeded()

        XCTAssertLessThanOrEqual(host.view.fittingSize.height, 640)

        coordinator.chatStore.draft = "Too early"
        coordinator.chatStore.startSendingDraft()
        XCTAssertFalse(coordinator.chatStore.isSending)
        XCTAssertEqual(coordinator.chatStore.draft, "Too early")
        XCTAssertTrue(coordinator.chatStore.messages.isEmpty)
    }

    /// Otherwise the page is pushed out of the window while the drawer opens.
    func testTheDrawerOpensWithoutPushingThePageOutOfTheWindow() throws {
        // Until setup is done, its screens take the whole window.
        let onboarding = OnboardingStore(defaults: isolatedDefaults())
        onboarding.complete(mode: .limited)
        let host = NSHostingController(rootView: MacBrainWorkspaceView(
            coordinator: AppCoordinator(onboardingStore: onboarding)
        ))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 760, height: 640))
        host.view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        let splitView = try XCTUnwrap(firstSplitView(in: host.view))
        let controller = try XCTUnwrap(splitView.delegate as? NSSplitViewController)
        let drawer = try XCTUnwrap(controller.splitViewItems.first { $0.behavior == .sidebar })

        XCTAssertEqual(drawer.collapseBehavior, .useConstraints)
    }

    private func firstSplitView(in view: NSView) -> NSSplitView? {
        if let splitView = view as? NSSplitView { return splitView }
        for subview in view.subviews {
            if let splitView = firstSplitView(in: subview) { return splitView }
        }
        return nil
    }

    func testCoordinatorSharesPersistentOnboardingStateWithWorkspace() {
        let defaults = isolatedDefaults()
        let firstRunStore = OnboardingStore(defaults: defaults)
        let firstRun = AppCoordinator(onboardingStore: firstRunStore)

        XCTAssertTrue(firstRun.onboardingStore.isPresented)
        _ = MacBrainWorkspaceView(coordinator: firstRun)

        firstRun.onboardingStore.complete(mode: .limited)
        let relaunched = AppCoordinator(
            onboardingStore: OnboardingStore(defaults: defaults)
        )

        XCTAssertFalse(relaunched.onboardingStore.isPresented)
        XCTAssertEqual(relaunched.onboardingStore.completionMode, .limited)
    }

    func testRunSetupAgainDoesNotClearConnectorRecords() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "macbrain-workspace-onboarding-" + UUID().uuidString,
            isDirectory: true
        )
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("sources.json")
        )
        let sourceLibrary = SourceLibraryStore(repository: repository, database: nil)
        let connector = ConnectorRecord(
            kind: .appleNotes,
            displayName: SourceConnectorKind.appleNotes.displayName,
            configuration: .init(initialSyncCompleted: true),
            status: .ready,
            lastSuccessfulSync: .now
        )
        try await repository.save(connector)

        let onboarding = OnboardingStore(defaults: isolatedDefaults())
        onboarding.complete(mode: .configured)
        let coordinator = AppCoordinator(
            sourceLibrary: sourceLibrary,
            onboardingStore: onboarding
        )
        let before = await repository.allRecords()

        coordinator.onboardingStore.reopen()

        let after = await repository.allRecords()
        XCTAssertTrue(coordinator.onboardingStore.isPresented)
        XCTAssertEqual(after.map(\.id), before.map(\.id))
        _ = MacBrainPreferencesView(coordinator: coordinator)
    }

    private func isolatedDefaults() -> UserDefaults {
        let suite = "macbrain-workspace-tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }
}

private struct NoModels: InferenceProvider {
    func status() async -> InferenceProviderStatus { .ready(models: []) }
    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] { [] }
    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> { AsyncThrowingStream { $0.finish() } }
}
