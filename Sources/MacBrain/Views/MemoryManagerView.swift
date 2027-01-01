import SwiftUI
import UniformTypeIdentifiers

struct MemoryManagerView: View {
    @ObservedObject var store: MemoryStore
    @State private var newMemory = ""
    @State private var editingMemory: StoredMemory?
    @State private var showingDeleteAllConfirmation = false
    @State private var exportDocument: MemoryExportDocument?
    @State private var isExportPresented = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Saved memories").font(Brand.title(28))
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.brand)
                    .keyboardShortcut(.cancelAction)
            }
            Text("Only items you explicitly save appear here. Indexed source material is never converted into a memory.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                TextField("Save a durable memory", text: $newMemory)
                    .brandField()
                Button("Save") { let value = newMemory; newMemory = ""; Task { await store.save(value) } }
                    .buttonStyle(.brandQuiet)
                    .disabled(newMemory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(store.memories) { memory in row(for: memory) }
                }
            }
            .frame(maxHeight: .infinity)
            .overlay {
                if store.memories.isEmpty {
                    Text("Nothing saved yet.").foregroundStyle(.secondary)
                }
            }
            HStack {
                BrandMenu("Export", items: [
                    BrandMenuItem(title: "JSON", action: { export(.json, filename: "macbrain-memories.json") }),
                    BrandMenuItem(title: "Markdown", action: { export(.markdown, filename: "macbrain-memories.md") }),
                ])
                Spacer()
                Button("Delete all", role: .destructive) { showingDeleteAllConfirmation = true }.disabled(store.memories.isEmpty)
            }
            .buttonStyle(.brandQuiet)
            if let error = store.errorMessage { Text(error).font(.caption).foregroundStyle(.red) }
        }
        .padding(20).task { await store.reload() }
        .frame(width: 520, height: 480)
        .background(Brand.black)
        .brandDialog(
            "Delete all saved memories?",
            message: "This cannot be undone.",
            isPresented: $showingDeleteAllConfirmation,
            confirm: "Delete all", role: .destructive
        ) {
            Task { await store.deleteAllConfirmed() }
        }
        .sheet(item: $editingMemory) { memory in
            MemoryEditView(text: memory.text) { text in
                Task { await store.update(memory, text: text) }
            }
        }
        .fileExporter(isPresented: $isExportPresented, document: exportDocument, contentType: .data, defaultFilename: exportDocument?.filename ?? "macbrain-memories") { _ in }
    }

    private func row(for memory: StoredMemory) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(memory.text).textSelection(.enabled)
            Text(memory.updatedAt, style: .date).font(.caption2).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("Edit") { editingMemory = memory }
                Button("Forget", role: .destructive) { Task { await store.forget(memory) } }
            }
            .buttonStyle(.brandQuiet)
            .padding(.top, 2)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Brand.raised, in: RoundedRectangle(cornerRadius: 10))
    }

    private func export(_ format: MemoryExportFormat, filename: String) {
        guard let data = try? store.export(format: format) else { return }
        exportDocument = MemoryExportDocument(data: data, filename: filename)
        isExportPresented = true
    }
}

private struct MemoryEditView: View {
    @State var text: String
    let onSave: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit memory").font(Brand.title(26))
            TextField("Memory", text: $text, axis: .vertical)
                .lineLimit(2...6)
                .brandField()
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(.brandQuiet)
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    onSave(text)
                    dismiss()
                }
                .buttonStyle(.brand)
                .keyboardShortcut(.defaultAction)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 400)
        .background(Brand.black)
    }
}

struct MemoryExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    let data: Data
    let filename: String
    init(data: Data, filename: String) { self.data = data; self.filename = filename }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data(); filename = "macbrain-memories" }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}
