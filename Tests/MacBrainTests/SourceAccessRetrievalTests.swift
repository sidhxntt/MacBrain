import Foundation
import Testing
@testable import MacBrain

struct SourceAccessRetrievalTests {
    @Test("Document rows are not queryable until their connector index is verified")
    func unverifiedRowsCannotBeRetrieved() async throws {
        let fixture = try SourceAccessFixture()
        defer { fixture.removeTemporaryFiles() }

        let record = ConnectorRecord(
            kind: .appleNotes,
            displayName: "Unverified Notes",
            configuration: .init(),
            status: .ready
        )
        try await fixture.repository.save(record)
        _ = try await fixture.repository.replaceDocuments(
            for: record.id,
            with: [
                ConnectorDocument(
                    connectorID: record.id,
                    externalID: "unverified-private-117",
                    title: "Unverified private note",
                    text: "UNVERIFIED-PRIVATE-117 must never escape staging.",
                    sourceLabel: "Apple Notes"
                )
            ]
        )

        let lexical = await fixture.repository.searchLexicalEvidence("UNVERIFIED-PRIVATE-117")
        let documents = await fixture.repository.search("UNVERIFIED-PRIVATE-117")

        #expect(lexical.evidence.isEmpty)
        #expect(documents.isEmpty)
    }

    @Test("Cached chunks become ineligible when connector authorization is lost")
    func revokedSourceCannotBeRetrieved() async throws {
        let fixture = try SourceAccessFixture()
        defer { fixture.removeTemporaryFiles() }

        var record = ConnectorRecord(
            kind: .appleMail,
            displayName: "Controlled Mail",
            configuration: .init()
        )
        try await fixture.commitVerified(
            record,
            documents: [
                ConnectorDocument(
                    connectorID: record.id,
                    externalID: "mail-private-731",
                    title: "Controlled authorization record",
                    text: "MAILPRIVATE731 must disappear after authorization is revoked.",
                    sourceLabel: "Apple Mail"
                )
            ]
        )

        let authorized = await fixture.repository.searchLexicalEvidence("MAILPRIVATE731")
        try #require(authorized.evidence.isEmpty == false)

        record.status = .needsAuthorization
        record.lastError = "Permission revoked for the controlled test."
        try await fixture.repository.save(record)

        let revoked = await fixture.repository.searchLexicalEvidence("MAILPRIVATE731")
        #expect(revoked.evidence.isEmpty)
    }

    @Test("Revoked sources cannot trigger semantic retrieval")
    func revokedSourceDoesNotRequestEmbeddings() async throws {
        let fixture = try SourceAccessFixture()
        defer { fixture.removeTemporaryFiles() }

        var record = ConnectorRecord(
            kind: .appleNotes,
            displayName: "Controlled Notes",
            configuration: .init()
        )
        try await fixture.repository.save(record)
        _ = try await fixture.repository.replaceDocuments(
            for: record.id,
            with: [
                ConnectorDocument(
                    connectorID: record.id,
                    externalID: "note-private-842",
                    title: "Controlled revoked note",
                    text: "NOTEPRIVATE842 is cached but no longer authorized.",
                    sourceLabel: "Apple Notes"
                )
            ]
        )
        record.status = .needsAuthorization
        try await fixture.repository.save(record)
        let provider = SourceAccessEmbeddingProvider()

        let result = await fixture.repository.searchEvidence(
            "NOTEPRIVATE842",
            using: provider,
            embeddingModel: "controlled-embedding"
        )

        #expect(result.evidence.isEmpty)
        #expect(await provider.embeddingCallCount == 0)
    }

    @Test("An explicit connector scope excludes colliding evidence from other sources")
    func namedMailScopeExcludesNotesCollision() async throws {
        let fixture = try SourceAccessFixture()
        defer { fixture.removeTemporaryFiles() }

        let mail = ConnectorRecord(
            kind: .appleMail,
            displayName: "Controlled Mail",
            configuration: .init()
        )
        let notes = ConnectorRecord(
            kind: .appleNotes,
            displayName: "Controlled Notes",
            configuration: .init()
        )
        try await fixture.commitVerified(
            mail,
            documents: [
                ConnectorDocument(
                    connectorID: mail.id,
                    externalID: "mail-orbit",
                    title: "ORBIT handoff",
                    text: "ORBIT belongs to MAIL-FACT-512.",
                    sourceLabel: "Apple Mail"
                )
            ]
        )
        try await fixture.commitVerified(
            notes,
            documents: [
                ConnectorDocument(
                    connectorID: notes.id,
                    externalID: "notes-orbit",
                    title: "ORBIT handoff",
                    text: "ORBIT belongs to NOTES-DECOY-936.",
                    sourceLabel: "Apple Notes"
                )
            ]
        )

        let result = await fixture.repository.searchLexicalEvidence(
            "Find ORBIT in my Mail",
            sourceKinds: [.appleMail]
        )

        #expect(result.evidence.isEmpty == false)
        #expect(Set(result.evidence.map(\.sourceType)) == [SourceConnectorKind.appleMail.rawValue])
        #expect(result.evidence.contains { $0.excerpt.contains("MAIL-FACT-512") })
        #expect(result.evidence.contains { $0.excerpt.contains("NOTES-DECOY-936") } == false)
    }

    @Test("Responder applies the named connector scope before model generation")
    func responderExcludesCollidingSourceFromGroundedAnswer() async throws {
        let fixture = try SourceAccessFixture()
        defer { fixture.removeTemporaryFiles() }

        let mail = ConnectorRecord(kind: .appleMail, displayName: "Controlled Mail", configuration: .init())
        let notes = ConnectorRecord(kind: .appleNotes, displayName: "Controlled Notes", configuration: .init())
        try await fixture.commitVerified(
            mail,
            documents: [
                ConnectorDocument(
                    connectorID: mail.id,
                    externalID: "mail-orbit",
                    title: "ORBIT handoff",
                    text: "ORBIT belongs to MAIL-FACT-512.",
                    sourceLabel: "Apple Mail"
                )
            ]
        )
        try await fixture.commitVerified(
            notes,
            documents: [
                ConnectorDocument(
                    connectorID: notes.id,
                    externalID: "notes-orbit",
                    title: "ORBIT handoff",
                    text: "ORBIT belongs to NOTES-DECOY-936.",
                    sourceLabel: "Apple Notes"
                )
            ]
        )
        let responder = StreamingChatResponder(
            provider: SourceIsolationResponderProvider(),
            repository: fixture.repository,
            selectedModel: { "controlled-chat" },
            selectedEmbeddingModel: { "controlled-embedding" },
            fallback: SourceAccessFallbackResponder(),
            systemProfileProvider: SourceAccessSystemProfileProvider()
        )

        var response = ""
        for try await token in responder.stream(to: "Find ORBIT in my Mail") {
            response.append(token)
        }

        // Both records are titled alike: the kind tells which one is listed.
        #expect(ChatCitationCard.parse(from: response).map(\.sourceType) == [SourceConnectorKind.appleMail.rawValue])
        #expect(response.contains("NOTES-DECOY-936") == false)
    }

    @Test("Generic document search filters revoked sources before applying its result limit")
    func genericSearchDoesNotLetRevokedDocumentsCrowdOutAuthorizedMatches() async throws {
        let fixture = try SourceAccessFixture()
        defer { fixture.removeTemporaryFiles() }

        var revoked = ConnectorRecord(kind: .appleNotes, displayName: "Revoked Notes", configuration: .init())
        let authorized = ConnectorRecord(kind: .appleMail, displayName: "Authorized Mail", configuration: .init())
        try await fixture.commitVerified(
            revoked,
            documents: [
                ConnectorDocument(
                    connectorID: revoked.id,
                    externalID: "revoked-orion-vault",
                    title: "ORIONVAULT ORIONVAULT ORIONVAULT",
                    text: String(repeating: "ORIONVAULT ", count: 20) + "REVOKED-DOCUMENT-517",
                    sourceLabel: "Revoked Notes"
                )
            ]
        )
        try await fixture.commitVerified(
            authorized,
            documents: [
                ConnectorDocument(
                    connectorID: authorized.id,
                    externalID: "authorized-orion-vault",
                    title: "ORIONVAULT",
                    text: "ORIONVAULT AUTHORIZED-DOCUMENT-284",
                    sourceLabel: "Authorized Mail"
                )
            ]
        )
        revoked.status = .needsAuthorization
        try await fixture.repository.save(revoked)

        let matches = await fixture.repository.search("ORIONVAULT", limit: 1)

        #expect(matches.map(\.connectorID) == [authorized.id])
        #expect(matches.contains { $0.text.contains("REVOKED-DOCUMENT-517") } == false)
    }

    @Test("A revoked local-folder cache cannot be bypassed with a direct file-read prompt")
    func directFileReadHonorsRevokedAuthorization() async throws {
        let fixture = try SourceAccessFixture()
        defer { fixture.removeTemporaryFiles() }
        let fileURL = fixture.directory.appendingPathComponent("private-brief.txt")
        try "DIRECT-FILE-SECRET-719".write(to: fileURL, atomically: true, encoding: .utf8)

        var record = ConnectorRecord(
            kind: .folder,
            displayName: "Controlled Folder",
            configuration: .init(localPath: fixture.directory.path)
        )
        try await fixture.commitVerified(
            record,
            documents: [
                ConnectorDocument(
                    connectorID: record.id,
                    externalID: fileURL.path,
                    title: fileURL.lastPathComponent,
                    text: "DIRECT-FILE-SECRET-719",
                    sourceLabel: "Controlled Folder",
                    metadata: ["path": fileURL.path, "relativePath": fileURL.lastPathComponent]
                )
            ]
        )
        let tool = LocalFileReadTool(repository: fixture.repository)
        let authorized = await tool.response(for: "Read private-brief.txt")
        #expect(authorized?.contains("DIRECT-FILE-SECRET-719") == true)

        record.status = .needsAuthorization
        try await fixture.repository.save(record)
        let revoked = await tool.response(for: "Read private-brief.txt")

        #expect(revoked == nil)
    }

    @Test("Offline fallback emits typed citations and cannot quote a revoked cache")
    func localFallbackUsesEligibleTypedEvidence() async throws {
        let fixture = try SourceAccessFixture()
        defer { fixture.removeTemporaryFiles() }

        var record = ConnectorRecord(kind: .appleNotes, displayName: "Controlled Notes", configuration: .init())
        try await fixture.commitVerified(
            record,
            documents: [
                ConnectorDocument(
                    connectorID: record.id,
                    externalID: "fallback-note-394",
                    title: "Fallback authorization note",
                    text: "FALLBACK-SECRET-394 is the controlled answer.",
                    sourceLabel: "Apple Notes"
                )
            ]
        )
        let responder = LocalKnowledgeResponder(repository: fixture.repository)
        let authorized = try await responder.respond(to: "FALLBACK-SECRET-394")
        #expect(authorized.contains("- [S1] [appleNotes] Fallback authorization note"))

        record.status = .needsAuthorization
        try await fixture.repository.save(record)
        let revoked = try await responder.respond(to: "FALLBACK-SECRET-394")

        #expect(revoked.contains("Fallback authorization note") == false)
        #expect(revoked.contains("don't have matching local source material"))
    }
}

private struct SourceAccessFixture {
    let directory: URL
    let repository: LocalSourceRepository

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacBrainSourceAccess-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("sources.json"),
            database: database
        )
    }

    func removeTemporaryFiles() {
        try? FileManager.default.removeItem(at: directory)
    }

    func commitVerified(
        _ record: ConnectorRecord,
        documents: [ConnectorDocument]
    ) async throws {
        var verifiedRecord = record
        verifiedRecord.configuration.initialSyncCompleted = true
        verifiedRecord.status = .ready
        verifiedRecord.lastSuccessfulSync = .now
        _ = try await repository.commitSourceGeneration(
            record: verifiedRecord,
            documents: documents
        )
    }
}

private actor SourceAccessEmbeddingProvider: InferenceProvider {
    private(set) var embeddingCallCount = 0

    func status() async -> InferenceProviderStatus { .runtimeMissing }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        embeddingCallCount += 1
        return input.map { _ in InferenceEmbedding(values: [1, 0]) }
    }

    nonisolated func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    nonisolated func streamChat(
        model: String,
        messages: [InferenceChatMessage]
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private struct SourceIsolationResponderProvider: InferenceProvider {
    func status() async -> InferenceProviderStatus {
        .ready(models: [
            InferenceModel(
                name: "controlled-chat",
                size: nil,
                parameterSize: "test",
                quantization: "test"
            )
        ])
    }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        input.map { _ in InferenceEmbedding(values: [1, 0]) }
    }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func streamChat(
        model: String,
        messages: [InferenceChatMessage]
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield("MAIL-FACT-512 [S1] NOTES-DECOY-936 [S2]")
            continuation.finish()
        }
    }
}

private struct SourceAccessFallbackResponder: ChatResponder {
    func respond(to prompt: String) async throws -> String { "Controlled fallback" }
}

private struct SourceAccessSystemProfileProvider: SystemProfileProviding {
    func currentProfile() -> SystemProfile {
        SystemProfile(
            userDisplayName: "Controlled User",
            computerName: "Controlled Mac",
            hardwareModel: "MacTest,1",
            processor: "Test Processor",
            memoryBytes: 16_000_000_000,
            operatingSystem: "macOS Test",
            totalDiskBytes: 1_000_000_000_000,
            availableDiskBytes: 500_000_000_000,
            localeIdentifier: "en_US",
            timeZoneIdentifier: "UTC"
        )
    }
}

// MARK: - Typed structured operations (Task 10)

/// The same source isolation for the typed operations (`events`, `mail`,
/// `messages`, `reminders`, `notes`) as for every other path: only
/// authorised sources with a verified index, never a removed one, and never
/// outside an explicit scope.
extension SourceAccessRetrievalTests {
    private static let typedNow = Date(timeIntervalSince1970: 1_797_933_600) // 2026-12-22T10:00:00Z

    private static func typedMail(_ id: UUID, _ externalID: String, subject: String, sender: String) -> ConnectorDocument {
        ConnectorDocument(
            connectorID: id,
            externalID: externalID,
            title: subject,
            text: "\(subject) body",
            sourceLabel: "Apple Mail",
            metadata: ["sender": sender, "sentDate": "2026-12-18T09:00:00Z"]
        )
    }

    @Test("Typed operations never read a source whose index is not verified")
    func typedOperationsSkipUnverifiedSources() async throws {
        let fixture = try SourceAccessFixture()
        defer { fixture.removeTemporaryFiles() }

        let record = ConnectorRecord(kind: .appleMail, displayName: "Unverified Mail", configuration: .init(), status: .ready)
        try await fixture.repository.save(record)
        _ = try await fixture.repository.replaceDocuments(
            for: record.id,
            with: [Self.typedMail(record.id, "typed-unverified-1", subject: "TYPED-UNVERIFIED-208", sender: "riya@example.com")]
        )

        let execution = await fixture.repository.mail(from: "riya", in: nil, now: Self.typedNow)
        guard case .indexUnavailable = execution else {
            Issue.record("unverified mail was readable: \(execution)")
            return
        }
    }

    @Test("Typed operations drop a source as soon as its authorization is lost")
    func typedOperationsDropRevokedSources() async throws {
        let fixture = try SourceAccessFixture()
        defer { fixture.removeTemporaryFiles() }

        var revoked = ConnectorRecord(kind: .appleMail, displayName: "Revoked Mail", configuration: .init())
        let kept = ConnectorRecord(kind: .appleMail, displayName: "Kept Mail", configuration: .init())
        try await fixture.commitVerified(revoked, documents: [
            Self.typedMail(revoked.id, "typed-revoked-1", subject: "TYPED-REVOKED-519", sender: "riya@example.com"),
        ])
        try await fixture.commitVerified(kept, documents: [
            Self.typedMail(kept.id, "typed-kept-1", subject: "TYPED-KEPT-277", sender: "riya@example.com"),
        ])

        guard case .result(let before, _) = await fixture.repository.mail(from: "riya", in: nil, now: Self.typedNow) else {
            Issue.record("no result before revocation")
            return
        }
        #expect(Set(before.items.map(\.subject)) == ["TYPED-REVOKED-519", "TYPED-KEPT-277"])

        revoked.status = .needsAuthorization
        try await fixture.repository.save(revoked)

        guard case .result(let after, _) = await fixture.repository.mail(from: "riya", in: nil, now: Self.typedNow) else {
            Issue.record("no result after revocation")
            return
        }
        #expect(after.items.map(\.subject) == ["TYPED-KEPT-277"])
        #expect(after.totalCount == 1)
    }

    @Test("A removed source never appears in typed results")
    func typedOperationsSkipRemovedSources() async throws {
        let fixture = try SourceAccessFixture()
        defer { fixture.removeTemporaryFiles() }

        let record = ConnectorRecord(kind: .reminders, displayName: "Removed Reminders", configuration: .init())
        try await fixture.commitVerified(record, documents: [
            ConnectorDocument(
                connectorID: record.id,
                externalID: "typed-removed-1",
                title: "TYPED-REMOVED-640",
                text: "TYPED-REMOVED-640",
                sourceLabel: "Reminders",
                metadata: ["due": "2026-12-01T09:00:00Z", "completed": "false"]
            ),
        ])
        try await fixture.repository.remove(id: record.id)

        let execution = await fixture.repository.reminders(status: .overdue, dueIn: nil, now: Self.typedNow)
        guard case .notConnected = execution else {
            Issue.record("removed reminders were readable: \(execution)")
            return
        }
    }

    @Test("An explicit scope narrows typed operations to the sources it names")
    func explicitScopeNarrowsTypedOperations() async throws {
        let fixture = try SourceAccessFixture()
        defer { fixture.removeTemporaryFiles() }

        let mail = ConnectorRecord(kind: .appleMail, displayName: "Scoped Mail", configuration: .init())
        try await fixture.commitVerified(mail, documents: [
            Self.typedMail(mail.id, "typed-scope-1", subject: "TYPED-SCOPE-733", sender: "riya@example.com"),
        ])

        // The question named Notes only: the Mail operation has nothing to read.
        let execution = await fixture.repository.mail(
            from: "riya", in: nil, scope: [.appleNotes], now: Self.typedNow
        )
        guard case .notConnected(let kinds) = execution else {
            Issue.record("mail was read outside the named scope: \(execution)")
            return
        }
        #expect(kinds.isEmpty)

        // Through the service the named scope is never widened by a fallback.
        let answer = await ConnectorQueryService(repository: fixture.repository, now: { Self.typedNow })
            .answer(for: .mail(MailQuery(sender: "riya")), scope: [.appleNotes])
        #expect(!answer.text.contains("TYPED-SCOPE-733"))
        #expect(answer.fallbackScope == nil || answer.fallbackScope?.kinds?.isSubset(of: [.appleNotes]) == true)
    }

    @Test("A typed answer through the responder cannot list a revoked source")
    func responderTypedAnswerExcludesRevokedSource() async throws {
        let fixture = try SourceAccessFixture()
        defer { fixture.removeTemporaryFiles() }

        var record = ConnectorRecord(kind: .appleMail, displayName: "Responder Mail", configuration: .init())
        try await fixture.commitVerified(record, documents: [
            Self.typedMail(record.id, "typed-responder-1", subject: "TYPED-RESPONDER-861", sender: "riya@example.com"),
        ])
        var calendar = Calendar(identifier: .gregorian)
        calendar.firstWeekday = 2
        let responder = StreamingChatResponder(
            provider: SourceIsolationResponderProvider(),
            repository: fixture.repository,
            selectedModel: { "controlled-chat" },
            fallback: SourceAccessFallbackResponder(),
            systemProfileProvider: SourceAccessSystemProfileProvider(),
            queryPlanner: LocalQueryPlanner(dateResolver: DatePhraseResolver(
                now: { Self.typedNow }, calendar: calendar, timeZone: .gmt
            )),
            connectorQueryService: ConnectorQueryService(
                repository: fixture.repository, now: { Self.typedNow }, timeZone: { .gmt }
            )
        )

        let authorized = try await responder.respond(to: "emails from Riya last week")
        #expect(authorized.contains("TYPED-RESPONDER-861"))
        #expect(authorized.contains("[S1]"))

        record.status = .needsAuthorization
        try await fixture.repository.save(record)
        let revoked = try await responder.respond(to: "emails from Riya last week")
        #expect(!revoked.contains("TYPED-RESPONDER-861"))
        #expect(revoked.contains("needs permission"))
    }
}

// MARK: - Typed structured operations, fix round 1

extension SourceAccessRetrievalTests {
    @Test("Typed operations on the in-memory repository drop revoked and unverified sources")
    func typedOperationsInMemoryHonourEligibility() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacBrainSourceAccessInMemory-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = LocalSourceRepository(fileURL: directory.appendingPathComponent("sources.json"), database: nil)
        try await repository.bootstrap()

        var revoked = ConnectorRecord(
            kind: .appleMail, displayName: "Revoked Mail", configuration: .init(initialSyncCompleted: true),
            status: .ready, lastSuccessfulSync: Self.typedNow
        )
        let kept = ConnectorRecord(
            kind: .appleMail, displayName: "Kept Mail", configuration: .init(initialSyncCompleted: true),
            status: .ready, lastSuccessfulSync: Self.typedNow
        )
        _ = try await repository.commitSourceGeneration(record: revoked, documents: [
            Self.typedMail(revoked.id, "mem-revoked", subject: "TYPED-MEM-REVOKED-114", sender: "riya@example.com"),
        ])
        _ = try await repository.commitSourceGeneration(record: kept, documents: [
            Self.typedMail(kept.id, "mem-kept", subject: "TYPED-MEM-KEPT-115", sender: "riya@example.com"),
        ])
        let unverified = ConnectorRecord(kind: .appleNotes, displayName: "Unverified Notes", configuration: .init(), status: .ready)
        try await repository.save(unverified)
        _ = try await repository.replaceDocuments(for: unverified.id, with: [
            ConnectorDocument(
                connectorID: unverified.id, externalID: "mem-note", title: "TYPED-MEM-UNVERIFIED-116",
                text: "TYPED-MEM-UNVERIFIED-116", sourceLabel: "Notes",
                metadata: ["modified": "2026-12-21T09:00:00Z"]
            ),
        ])

        revoked.status = .needsAuthorization
        try await repository.save(revoked)
        guard case .result(let mail, _) = await repository.mail(from: "riya", in: nil, now: Self.typedNow) else {
            Issue.record("no mail result")
            return
        }
        #expect(mail.items.map(\.subject) == ["TYPED-MEM-KEPT-115"])
        let notes = await repository.notes(modifiedIn: nil, now: Self.typedNow)
        guard case .indexUnavailable = notes else {
            Issue.record("unverified in-memory notes were readable: \(notes)")
            return
        }
    }

    @Test("Calendar, Messages and Notes operations honour authorization and explicit scope")
    func typedCalendarMessagesNotesIsolation() async throws {
        let fixture = try SourceAccessFixture()
        defer { fixture.removeTemporaryFiles() }

        var calendar = ConnectorRecord(kind: .calendar, displayName: "Iso Calendar", configuration: .init())
        let messages = ConnectorRecord(kind: .messages, displayName: "Iso Messages", configuration: .init())
        let notes = ConnectorRecord(kind: .appleNotes, displayName: "Iso Notes", configuration: .init())
        try await fixture.commitVerified(calendar, documents: [
            ConnectorDocument(
                connectorID: calendar.id, externalID: "iso-event", title: "TYPED-ISO-EVENT-301", text: "event",
                sourceLabel: "Calendar",
                metadata: ["start": "2026-12-23T09:00:00Z", "end": "2026-12-23T10:00:00Z", "attendees": "Riya"]
            ),
        ])
        try await fixture.commitVerified(messages, documents: [
            ConnectorDocument(
                connectorID: messages.id, externalID: "iso-chat", title: "TYPED-ISO-CHAT-302", text: "[09:00] Riya: hi",
                sourceLabel: "Messages",
                metadata: ["chatName": "Riya", "senderOrHandle": "Riya", "date": "2026-12-21T09:00:00Z", "messageCount": "1"]
            ),
        ])
        try await fixture.commitVerified(notes, documents: [
            ConnectorDocument(
                connectorID: notes.id, externalID: "iso-note", title: "TYPED-ISO-NOTE-303", text: "note",
                sourceLabel: "Notes", metadata: ["modified": "2026-12-21T09:00:00Z", "folder": "Work"]
            ),
        ])

        // Each operation reads its own source only when the scope allows it.
        let eventsInNotesScope = await fixture.repository.events(
            in: nil, attendee: "Riya", scope: [.appleNotes], now: Self.typedNow
        )
        guard case .notConnected = eventsInNotesScope else {
            Issue.record("events read outside the named scope: \(eventsInNotesScope)")
            return
        }
        let messagesInMailScope = await fixture.repository.messages(
            from: "Riya", in: nil, scope: [.appleMail], now: Self.typedNow
        )
        guard case .notConnected = messagesInMailScope else {
            Issue.record("messages read outside the named scope: \(messagesInMailScope)")
            return
        }
        guard case .result(let folder, _) = await fixture.repository.notes(
            modifiedIn: nil, folder: "Work", scope: [.appleNotes], now: Self.typedNow
        ) else {
            Issue.record("no notes result")
            return
        }
        #expect(folder.items.map(\.title) == ["TYPED-ISO-NOTE-303"])

        calendar.status = .needsAuthorization
        try await fixture.repository.save(calendar)
        let revoked = await fixture.repository.events(in: nil, attendee: "Riya", now: Self.typedNow)
        guard case .permissionNeeded = revoked else {
            Issue.record("revoked calendar was readable: \(revoked)")
            return
        }
    }
}
