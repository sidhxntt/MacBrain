import AppKit
import Carbon.HIToolbox
import SwiftUI
import XCTest
@testable import MacBrain

@MainActor
final class AppSettingsTests: XCTestCase {
    func testChoicesAreKeptAcrossLaunches() {
        let defaults = isolatedDefaults()
        let first = AppSettingsStore(defaults: defaults)
        XCTAssertEqual(first.syncFrequency, .fiveMinutes)
        XCTAssertFalse(first.pausesOnBattery)
        XCTAssertEqual(first.chatRetention, .forever)
        XCTAssertEqual(first.shortcut, .standard)

        first.syncFrequency = .manual
        first.pausesOnBattery = true
        first.chatRetention = .ninetyDays
        first.shortcut = nil

        let second = AppSettingsStore(defaults: defaults)
        XCTAssertEqual(second.syncFrequency, .manual)
        XCTAssertTrue(second.pausesOnBattery)
        XCTAssertEqual(second.chatRetention, .ninetyDays)
        XCTAssertNil(second.shortcut, "A removed shortcut must not come back.")

        second.shortcut = GlobalShortcut(keyCode: 49, modifiers: NSEvent.ModifierFlags.command.rawValue, key: "Space")
        XCTAssertEqual(AppSettingsStore(defaults: defaults).shortcut?.title, "⌘Space")
    }

    func testAShortcutNeedsAModifierThatTypingDoesNotUse() {
        let m = UInt16(kVK_ANSI_M)
        XCTAssertNil(GlobalShortcut(keyCode: m, modifierFlags: [], characters: "m"))
        XCTAssertNil(GlobalShortcut(keyCode: m, modifierFlags: .shift, characters: "M"))
        let shortcut = GlobalShortcut(keyCode: m, modifierFlags: [.command, .shift, .capsLock], characters: "m")
        XCTAssertEqual(shortcut?.title, "⇧⌘M")
        XCTAssertEqual(shortcut?.carbonModifiers, UInt32(cmdKey | shiftKey))
    }

    func testOldChatsAreDeletedButNotTheOpenOrAPinnedOne() async {
        let now = Date.now
        func chat(_ title: String, days: Double) -> ChatSession {
            ChatSession(title: title, messages: [ChatMessage(role: .user, text: title)], updatedAt: now.addingTimeInterval(-days * 86_400))
        }
        let pinned = chat("Pinned", days: 200)
        let repository = SavedChats(sessions: PersistedChatSessions(
            open: [chat("Open", days: 200), pinned, chat("Old", days: 40), chat("Recent", days: 10)],
            archived: [chat("Closed", days: 95)], pinnedSessionIDs: [pinned.id]
        ))
        let store = ChatStore(sessionRepository: repository)
        await store.restorePersistedSessions()

        XCTAssertNil(ChatRetention.forever.cutoff(from: now))
        store.deleteChats(lastUsedBefore: ChatRetention.ninetyDays.cutoff(from: now)!)
        XCTAssertEqual(store.openSessions.map(\.title), ["Open", "Pinned", "Old", "Recent"])
        XCTAssertTrue(store.archivedSessions.isEmpty)

        store.deleteChats(lastUsedBefore: ChatRetention.thirtyDays.cutoff(from: now)!)
        XCTAssertEqual(store.openSessions.map(\.title), ["Open", "Pinned", "Recent"])
    }

    func testAChatBegunBeforeTheSavedOnesAreReadDoesNotReplaceThem() async {
        let repository = WrittenChats(saved: [ChatSession(title: "Saved", messages: [ChatMessage(role: .user, text: "Saved")])])
        let store = ChatStore(sessionRepository: repository, waitsForSavedSessions: true)

        store.startNewChat()
        store.renameCurrentChat(to: "Too early")
        try? await Task.sleep(for: .milliseconds(600))
        let writesBefore = await repository.written
        XCTAssertNil(writesBefore)

        await store.restorePersistedSessions()
        XCTAssertEqual(store.openSessions.map(\.title), ["Saved"])
        store.startNewChat()
        try? await Task.sleep(for: .milliseconds(600))
        let written = await repository.written
        XCTAssertEqual(written?.contains("Saved"), true)
    }

    func testTestsDoNotOpenTheUsersData() {
        XCTAssertFalse(AppDataFolder.url.path.contains("Application Support"))
    }

    func testFreeingSpaceShrinksTheDatabaseAndKeepsSearchWorking() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("macbrain-space-\(UUID().uuidString)")
        let database = try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        let repository = LocalSourceRepository(fileURL: directory.appendingPathComponent("sources.json"), database: database)
        let connector = ShrinkingConnector()
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [connector])
        let record = try await coordinator.create(kind: .folder, displayName: "Notes", configuration: .init(localPath: "/tmp/notes"))
        _ = try await coordinator.sync(id: record.id)
        await connector.shrink()
        _ = try await coordinator.sync(id: record.id)

        let before = try await database.storageUsage()
        XCTAssertGreaterThan(before.unusedBytes, 0)
        try await database.releaseUnusedSpace()
        let after = try await database.storageUsage()

        XCTAssertEqual(after.unusedBytes, 0)
        XCTAssertLessThan(after.totalBytes, before.totalBytes)
        let matches = await repository.search("plumber")
        XCTAssertEqual(matches.map(\.title), ["Item 0"])
    }

    func testSyncingByItselfFollowsTheSettings() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("macbrain-sync-\(UUID().uuidString)")
        let repository = LocalSourceRepository(fileURL: directory.appendingPathComponent("sources.json"))
        let store = SourceLibraryStore(
            repository: repository, coordinator: LocalSourceCoordinator(repository: repository, connectors: [])
        )
        await store.setAutomaticSync(every: .seconds(300), isPaused: true)
        await store.startAutomaticRefreshAndWait()
        XCTAssertNil(store.nextAutomaticRefresh, "Nothing is planned on battery.")

        await store.setAutomaticSync(every: .seconds(300), isPaused: false)
        try await waitUntil { store.nextAutomaticRefresh != nil }

        await store.setAutomaticSync(every: nil, isPaused: false)
        XCTAssertNil(store.nextAutomaticRefresh)
        await store.stopAutomaticRefreshAndWait()
    }

    func testTheWindowCannotBeResizedOrMadeFullScreen() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 588),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenPrimary]
        window.contentView = NSHostingView(rootView: Color.clear.background(FixedSizeWindow()))
        window.contentView?.layoutSubtreeIfNeeded()

        XCTAssertFalse(window.styleMask.contains(.resizable))
        XCTAssertFalse(window.collectionBehavior.contains(.fullScreenPrimary))
        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenNone))
        XCTAssertEqual(window.standardWindowButton(.zoomButton)?.isEnabled, false)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition())
    }

    private func isolatedDefaults() -> UserDefaults {
        UserDefaults(suiteName: "macbrain-settings-tests-\(UUID().uuidString)")!
    }
}

private struct SavedChats: ChatSessionPersisting {
    let sessions: PersistedChatSessions
    func load() async throws -> PersistedChatSessions { sessions }
    func replace(open: [ChatSession], archived: [ChatSession], pinnedSessionIDs: Set<UUID>) async throws {}
}

private actor WrittenChats: ChatSessionPersisting {
    let saved: [ChatSession]
    private(set) var written: [String]?

    init(saved: [ChatSession]) { self.saved = saved }

    func load() async throws -> PersistedChatSessions {
        PersistedChatSessions(open: saved, archived: [], pinnedSessionIDs: [])
    }

    func replace(open: [ChatSession], archived: [ChatSession], pinnedSessionIDs: Set<UUID>) async throws {
        written = open.map(\.title)
    }
}

/// A source that first has many items and then one.
private actor ShrinkingConnector: SourceConnector {
    nonisolated let kind: SourceConnectorKind = .folder
    private var count = 400

    func shrink() { count = 1 }

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        (0..<count).map { index in
            ConnectorDocument(
                connectorID: record.id, externalID: "\(index)", title: "Item \(index)",
                text: "The plumber comes on Thursday. " + String(repeating: "Filler sentence number \(index). ", count: 60),
                sourceLabel: "Folder"
            )
        }
    }
}
