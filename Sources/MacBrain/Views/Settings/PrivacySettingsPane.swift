import SwiftUI

struct PrivacySettingsPane: View {
    @ObservedObject var settings: AppSettingsStore
    @ObservedObject var chatStore: ChatStore
    @ObservedObject var memoryStore: MemoryStore
    @ObservedObject var storage: StorageStore
    @State private var isMemoryManagerPresented = false
    /// A choice that deletes chats at once, until the user confirms it.
    @State private var pendingRetention: ChatRetention?
    @State private var isConfirmingCleanup = false

    var body: some View {
        SettingsSection("Chats and memories") {
            SettingRow("Delete old chats", detail: "Counted from when you last used a chat. Pinned chats are kept.") {
                BrandPicker(
                    "Delete old chats", selection: Binding(get: { settings.chatRetention }, set: choose),
                    values: ChatRetention.allCases, title: { $0.title }
                )
            }
            .brandDialog(
                "Delete \(pendingCount) old \(pendingCount == 1 ? "chat" : "chats") now?",
                message: "They are older than the time you chose. This cannot be undone.",
                isPresented: Binding(get: { pendingRetention != nil }, set: { if !$0 { pendingRetention = nil } }),
                confirm: "Delete", role: .destructive
            ) {
                if let pendingRetention { apply(pendingRetention) }
            }

            SettingRow("Saved memories", detail: "Only what you chose to save.") {
                HStack(spacing: 8) {
                    Text(memoryStore.memories.count, format: .number)
                        .foregroundStyle(.secondary)
                    Button("Manage…") { isMemoryManagerPresented = true }
                        .buttonStyle(.brandQuiet)
                }
            }
        }
        .sheet(isPresented: $isMemoryManagerPresented) {
            MemoryManagerView(store: memoryStore)
        }

        SettingsSection("Storage on this Mac") {
            SettingRow("Space used", detail: spaceDetail) {
                HStack(spacing: 8) {
                    if storage.isFreeingSpace { ProgressView().progressViewStyle(.brand) }
                    Text(storage.usage.map { $0.totalBytes.formatted(.byteCount(style: .file)) } ?? "–")
                        .foregroundStyle(.secondary)
                    if storage.usage?.canFreeSpace == true {
                        Button("Free Up…") { isConfirmingCleanup = true }
                            .buttonStyle(.brandQuiet)
                            .disabled(storage.isFreeingSpace)
                    }
                }
            }
            .brandDialog(
                "Free up unused space?",
                message: "None of your content is removed. MacBrain cannot answer or sync until it is done, usually within a minute.",
                isPresented: $isConfirmingCleanup,
                confirm: "Free up space"
            ) {
                Task { await storage.freeSpace() }
            }

            SettingRow("Saved answers", detail: "Kept so that the same question is answered at once.") {
                HStack(spacing: 8) {
                    Text(storage.usage?.savedAnswerCount ?? 0, format: .number)
                        .foregroundStyle(.secondary)
                    Button("Clear") { Task { await storage.removeSavedAnswers() } }
                        .buttonStyle(.brandQuiet)
                        .disabled((storage.usage?.savedAnswerCount ?? 0) == 0)
                }
            }
        }
        .task { await storage.reload() }
    }

    private var spaceDetail: String {
        if storage.isFreeingSpace { return "Freeing up space. Please keep MacBrain open." }
        if let message = storage.message { return message }
        guard let usage = storage.usage, usage.canFreeSpace else { return "The search index, chats and memories." }
        return "\(usage.unusedBytes.formatted(.byteCount(style: .file))) of it is empty and can be given back."
    }

    private var pendingCount: Int {
        pendingRetention?.cutoff().map { chatStore.chats(lastUsedBefore: $0).count } ?? 0
    }

    private func choose(_ retention: ChatRetention) {
        if let cutoff = retention.cutoff(), !chatStore.chats(lastUsedBefore: cutoff).isEmpty {
            pendingRetention = retention
        } else {
            settings.chatRetention = retention
        }
    }

    private func apply(_ retention: ChatRetention) {
        settings.chatRetention = retention
        if let cutoff = retention.cutoff() { chatStore.deleteChats(lastUsedBefore: cutoff) }
    }
}
