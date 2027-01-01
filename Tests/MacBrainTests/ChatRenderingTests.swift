import AppKit
import SwiftUI
import XCTest
@testable import MacBrain

/// Draws the chat's key states from made-up conversations, offscreen. Set
/// `MACBRAIN_UI_RENDER_DIR` to keep the pictures; without it the states are
/// only laid out, which catches a view that collapses or runs too wide.
@MainActor
final class ChatRenderingTests: XCTestCase {
    private struct Scene {
        let name: String
        let messages: [ChatMessage]
        var opensRecords = false
        var isPending = false
    }

    private static let names = ContactDirectory(contacts: [
        .init(name: "Riya Shah", phones: ["+919876543210"], emails: ["riya@example.com"]),
    ])

    private static func user(_ text: String) -> ChatMessage { ChatMessage(role: .user, text: text) }
    private static func answer(_ text: String) -> ChatMessage { ChatMessage(role: .assistant, text: text) }

    private static let emailSubjects = [
        "Kitchen quote, revised", "Your weekly garden digest", "[Orbit] Build passed on main", "Lunch on Friday?",
        "Train tickets to Leeds", "Re: Harbour plan and the open questions about the spring schedule and its budget",
        "Library books due soon", "New arrivals this week",
    ]

    private static var emails: String {
        let rows = (0..<20).map { index in
            let subject = emailSubjects[index % emailSubjects.count]
            let sender = ["Harbor Plumbing", "Garden Club", "Orbit CI", "riya@example.com"][index % 4]
            return (line: "- \(subject) · from \(sender) · \(String(format: "%02d:%02d", 18 - index / 2, (index * 17) % 60)) [S\(index + 1)]",
                    source: "- [S\(index + 1)] [appleMail] \(subject)")
        }
        return "You got 34 emails on Tuesday 8 December.\n\n### Show emails\nThe 20 most recent of 34:\n"
            + rows.map(\.line).joined(separator: "\n") + "\n\n### Sources\n" + rows.map(\.source).joined(separator: "\n") + "\n"
    }

    /// Cells that wrap, in a table wider than a narrow window, with a block
    /// right below it.
    private static let wideTable = """
    Two firms sent a quote:

    | Firm | Description | Price | Visit |
    |---|---|---|---|
    | Harbor Plumbing | Replaces the sink, the tap and the waste pipe, and takes the old ones away the same day | 480 dollars | Thursday at nine |
    | Orbit Repairs | Repairs the leak only; a new tap would be a separate visit with its own call-out fee and a two week wait | 210 dollars | Monday |

    ```text
    Total for both: 690 dollars
    ```
    """

    private static let scenes: [Scene] = [
        Scene(name: "conversation", messages: [
            user("what are my winter chores?"),
            answer("""
            Your winter chores are:

            - Clear the gutters before the first frost [S1]
            - Bleed the radiators upstairs [S1]
            - Order **two** bags of grit from the hardware shop on Mill Lane, which opens at nine [S1]

            ### Sources
            - [S1] [appleNotes] Winter chores (due 22 January)

            """),
            user("whats the capital of peru?"),
            answer("- Lima is the capital of Peru."),
            user("when is the plumber coming, and what did he quote?"),
            answer("""
            Harbor Plumbing quoted **480 dollars** for the kitchen sink [S1][S2]. He is coming on Thursday at nine [S3], and Riya will let him in [S4].

            ### Sources
            - [S1] [appleMail] Kitchen quote, revised
            - [S2](file:///tmp/quote.pdf) [folder] quote.pdf (page 2)
            - [S3] [calendar] Plumber visit
            - [S4] [messages] Messages with +919876543210 on 4 March 2041
            - [S5] [appleNotes] Repairs

            """),
        ]),
        Scene(name: "count-closed", messages: [user("how many emails did I get last Tuesday?"), answer(emails)]),
        Scene(name: "count-open", messages: [user("how many emails did I get last Tuesday?"), answer(emails)], opensRecords: true),
        Scene(name: "events", messages: [user("what meetings do I have on Friday?"), answer("""
        You have 3 events on Friday 25 December:

        - Standup · Fri 25 Dec, 09:30–10:00 · Orbit Room · with riya@example.com, Cora Vale [S1]
        - Garden Club · Fri 25 Dec, all day [S2]
        - Call with the bank · Fri 25 Dec, 15:00–15:30 [S3]

        ### Sources
        - [S1] [calendar] Standup
        - [S2] [calendar] Garden Club
        - [S3] [calendar] Call with the bank

        """)]),
        Scene(name: "fallbacks", messages: [
            user("what's the deadline on that?"),
            answer(AnswerFallback.relatedSourcesSentence + """


            ### Closest matches
            - [S1] [appleNotes] Winter chores (due 22 January)
            - [S2] [messages] Messages with +12025550170 on 2 July 2041 (part 2)

            """),
            user("what did the roofer charge?"),
            answer("I couldn't find the answer to that in Mail or Apple Notes.\n\n### Closest matches\n- [S1] [appleMail] Kitchen quote, revised\n"),
            user("and the gardener?"),
            answer(StreamingChatResponder.providerUnavailableMessage),
        ]),
        Scene(name: "markdown", messages: [user("how do I set up the project?"), answer("""
        ## Setting up

        Follow these steps, then open the [handbook](https://example.com/handbook):

        1. Install the tools with `brew install swiftlint`.
        2. Build it:
           - once for tests
           - once for release
        3. Run the checks.

        ```bash
        make test
        make release VERSION=1.2.0
        ```

        | Target | Time | Notes |
        |---|---|---|
        | test | 4 min | every suite |
        | release | 9 min | signs the app |

        > Keep the laptop plugged in.
        """)]),
        Scene(name: "wide-table", messages: [user("compare the quotes for the kitchen"), answer(wideTable)]),
        Scene(name: "pending", messages: [user("when is the plumber coming?")], isPending: true),
    ]

    func testKeyStatesLayOutAtBothWidthsInBothAppearances() async throws {
        let output = ProcessInfo.processInfo.environment["MACBRAIN_UI_RENDER_DIR"].map(URL.init(fileURLWithPath:))
        if let output { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }
        for scene in Self.scenes {
            for (width, widthName) in [(1_000.0, "desktop"), (380.0, "narrow")] {
                for (appearance, appearanceName) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
                    let image = try render(scene, width: width, appearance: XCTUnwrap(NSAppearance(named: appearance)))
                    XCTAssertEqual(image.size.width, width, accuracy: 1, "\(scene.name) runs wider than \(widthName).")
                    XCTAssertGreaterThan(image.size.height, 80, scene.name)
                    guard let output else { continue }
                    let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                    try png.write(to: output.appendingPathComponent("\(scene.name)-\(widthName)-\(appearanceName).png"))
                }
            }
        }
    }

    /// The closed list must be much shorter than the open one: twenty rows
    /// behind a count are detail, not the answer.
    func testACountedListStartsClosed() throws {
        let light = try XCTUnwrap(NSAppearance(named: .aqua))
        let closed = try render(Self.scenes[1], width: 1_000, appearance: light).size.height
        let open = try render(Self.scenes[2], width: 1_000, appearance: light).size.height
        XCTAssertLessThan(closed, 260)
        XCTAssertGreaterThan(open, closed + 600)
    }

    /// A table that scrolls sideways is as tall as the same table with room
    /// for every column: none of its lines is cut off.
    func testATableWiderThanItsSpaceKeepsItsHeight() throws {
        guard case .table(let table) = AnswerPresentation(text: Self.wideTable).blocks[1] else { return XCTFail("no table") }
        func height(width: CGFloat) -> CGFloat {
            NSHostingView(rootView: AnswerTableView(table: table)
                .frame(width: width).fixedSize(horizontal: false, vertical: true)).fittingSize.height
        }
        XCTAssertGreaterThan(height(width: 1_200), 120, "The descriptions wrap.")
        for width in [348, 480, ChatLayout.readingWidth] {
            XCTAssertEqual(height(width: width), height(width: 1_200), accuracy: 1, "\(width)")
        }
    }

    /// A grid measures its rows before it squeezes a column, so a cell that
    /// gave way would draw more lines than the grid made room for, over the
    /// block below.
    func testATableCellKeepsItsSizeWhateverTheGridOffers() {
        let cell = NSHostingController(rootView: CappedWidth(maximum: 240) { Text(String(repeating: "several words ", count: 12)) })
        let roomy = cell.sizeThatFits(in: CGSize(width: 1_000, height: 1_000))
        XCTAssertLessThanOrEqual(roomy.width, 240)
        XCTAssertGreaterThan(roomy.height, 40, "It wraps.")
        XCTAssertEqual(cell.sizeThatFits(in: CGSize(width: 150, height: 1_000)), roomy)
    }

    /// The chat as it is put together, with the message field, in a window
    /// of the usual and of the smallest width.
    func testWholeChatLaysOut() async throws {
        let output = ProcessInfo.processInfo.environment["MACBRAIN_UI_RENDER_DIR"].map(URL.init(fileURLWithPath:))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("macbrain-ui-\(UUID().uuidString)")
        let database = try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        let library = SourceLibraryStore(repository: LocalSourceRepository(
            fileURL: directory.appendingPathComponent("sources.json"), database: database
        ), database: database)
        let inference = InferenceStore(provider: InstalledModels(), preferences: UserDefaults(suiteName: UUID().uuidString)!)
        await inference.refresh()
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let readiness = ReadinessStore(
            inferenceStore: inference, sourceLibrary: library, onboardingStore: OnboardingStore(defaults: defaults),
            defaults: defaults
        )
        for (state, messages) in [("chat", Self.scenes[0].messages + Self.scenes[1].messages), ("welcome", [])] {
            let store = ChatStore(greetingProvider: { "Good evening" }, sessionRepository: SnapshotSessions(messages: messages))
            await store.restorePersistedSessions()
            store.answerSupport.showNames(Self.names)
            for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                let appearance = try XCTUnwrap(NSAppearance(named: appearance))
                let desktop = try snapshot(
                    MacBrainChatWorkspaceView(
                        chatStore: store, sourceLibrary: library, inferenceStore: inference,
                        readiness: readiness, contextSafeguards: ContextSafeguards()
                    ),
                    size: CGSize(width: 760, height: 600), appearance: appearance
                )
                let narrow = try snapshot(
                    MacBrainChatWorkspaceView(
                        chatStore: store, sourceLibrary: library, inferenceStore: inference,
                        readiness: readiness, contextSafeguards: ContextSafeguards()
                    ),
                    size: CGSize(width: 480, height: 600), appearance: appearance
                )
                guard let output else { continue }
                for (place, image) in [("window", desktop), ("narrow", narrow)] {
                    try XCTUnwrap(image.representation(using: .png, properties: [:]))
                        .write(to: output.appendingPathComponent("full-\(state)-\(place)-\(name).png"))
                }
            }
        }
    }

    private func snapshot(_ view: some View, size: CGSize, appearance: NSAppearance) throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: view
            .frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: .init(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        // Long enough for the welcome text to have faded in.
        RunLoop.current.run(until: .now + 0.8)
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        return image
    }

    private func render(_ scene: Scene, width: CGFloat, appearance: NSAppearance) throws -> NSBitmapImageRep {
        let support = AnswerSupportStore()
        support.showNames(Self.names)
        let view = TranscriptSnapshot(
            messages: scene.messages, support: support, opensRecords: scene.opensRecords, isPending: scene.isPending
        )
        .environment(\.isCompactChat, ChatLayout.isCompact(width: width))
        .frame(width: width)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: view)
        host.appearance = appearance
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: width, height: 100), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        host.frame.size = host.fittingSize
        window.setContentSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: .now + 0.05)
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        return image
    }
}

private struct SnapshotSessions: ChatSessionPersisting {
    let messages: [ChatMessage]

    func load() async throws -> PersistedChatSessions {
        PersistedChatSessions(
            open: [ChatSession(messages: messages, greeting: "Good evening")], archived: [], pinnedSessionIDs: []
        )
    }

    func replace(open: [ChatSession], archived: [ChatSession], pinnedSessionIDs: Set<UUID>) async throws {}
}

/// The transcript's column without its scroll view, whose height is its
/// content's.
private struct TranscriptSnapshot: View {
    let messages: [ChatMessage]
    let support: AnswerSupportStore
    let opensRecords: Bool
    let isPending: Bool
    @Environment(\.isCompactChat) private var isCompact

    var body: some View {
        VStack(spacing: ChatLayout.messageSpacing) {
            ForEach(messages) { message in
                ChatMessageBubble(
                    message: message, isLatest: message.id == messages.last?.id, support: support,
                    showsRecords: opensRecords, onRetry: message.id == messages.last?.id ? {} : nil
                )
            }
            if isPending { PendingAnswerView(text: ChatConversationView.pendingText(for: .searching)) }
        }
        .frame(maxWidth: ChatLayout.readingWidth)
        .padding(.horizontal, isCompact ? 16 : 24)
        .padding(.vertical, ChatLayout.verticalPadding)
        .font(.callout)
        .frame(maxWidth: .infinity)
    }
}

/// Ollama with the two models, which unlocks the chat.
private struct InstalledModels: InferenceProvider {
    func status() async -> InferenceProviderStatus {
        .ready(models: LocalModelProfile.allCases.map {
            InferenceModel(name: $0.rawValue, size: nil, parameterSize: nil, quantization: nil)
        })
    }

    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] { [] }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> { AsyncThrowingStream { $0.finish() } }
}
