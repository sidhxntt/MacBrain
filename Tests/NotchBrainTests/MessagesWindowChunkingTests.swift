import Foundation
import Testing
@testable import NotchBrain

/// Messages day transcripts are cut into windows of a few whole messages, so
/// one message keeps its meaning in a vector and its weight in a keyword
/// score, while documents, titles and external IDs stay one per
/// conversation day. Only Messages documents carry the new chunker version,
/// so an upgrade re-chunks and re-embeds Messages alone. Synthetic content only.
@Suite(.serialized)
struct MessagesWindowChunkingTests {
    private static let model = "test-embed"
    private static let window = DocumentChunker.messageWindowUTF16Length

    // MARK: Windows

    @Test
    func longTranscriptIsCutIntoOverlappingWindowsOfWholeMessages() throws {
        let transcript = Transcript.day(messages: Transcript.segmentedDay)
        let document = transcript.document(sourceID: UUID())
        let chunks = DocumentChunker.forSource(kind: "messages").chunks(for: document)
        let text = Array(document.text.utf16)
        let messageRanges = transcript.messageRanges(in: document.text)
        let messageStarts = Set(messageRanges.map(\.lowerBound))
        let messageEnds = Set(messageRanges.map(\.upperBound))

        #expect(chunks.count > 5)
        for (index, chunk) in chunks.enumerated() {
            // Offsets still address the stored document text.
            #expect(chunk.text == String(decoding: text[chunk.startOffset..<chunk.endOffset], as: UTF16.self))
            #expect(messageEnds.contains(chunk.endOffset), "A window never ends inside a message.")
            if index == 0 {
                #expect(chunk.startOffset == 0, "The header lines go with the first window.")
                #expect(chunk.text.hasPrefix("Conversation: Priya Raman"))
                #expect(chunk.endOffset - messageRanges[0].lowerBound <= Self.window)
            } else {
                #expect(messageStarts.contains(chunk.startOffset), "A window never starts inside a message.")
                #expect(chunk.endOffset - chunk.startOffset <= Self.window)
            }
        }
        // Each window repeats the last message of the window before it.
        for (previous, next) in zip(chunks, chunks.dropFirst()) {
            let lastOfPrevious = try #require(messageRanges.last { $0.upperBound == previous.endOffset })
            #expect(next.startOffset == lastOfPrevious.lowerBound)
        }
        // Every message is in a window.
        for message in messageRanges {
            #expect(chunks.contains { $0.startOffset <= message.lowerBound && message.upperBound <= $0.endOffset })
        }
        #expect(chunks.map(\.id) == DocumentChunker.forSource(kind: "messages").chunks(for: document).map(\.id))
    }

    @Test
    func transcriptWhoseMessagesFitOneWindowKeepsItsWholeDocumentChunk() {
        let transcript = Transcript.day(messages: [
            ("09:01", "Priya Raman", "Morning! Are we still on for lunch?"),
            ("09:03", "Me", "Yes, 12:30 at the usual place."),
        ])
        let document = transcript.document(sourceID: UUID())
        let windowed = DocumentChunker.forSource(kind: "messages").chunks(for: document)
        let general = DocumentChunker().chunks(for: document)

        #expect(windowed.count == 1)
        #expect(windowed.map(\.id) == general.map(\.id), "Same chunk, so its vector survives the upgrade.")
        #expect(windowed.first?.startOffset == 0)
        #expect(windowed.first?.endOffset == document.text.utf16.count)
    }

    @Test
    func messageLongerThanAWindowIsSplitAloneAndItsNeighboursStayWhole() throws {
        let long = (1...30).map { "Sentence \($0) of the long pasted itinerary." }.joined(separator: " ")
        let transcript = Transcript.day(messages: [
            ("10:00", "Me", "Here is the plan for the week."),
            ("10:01", "Me", long),
            ("10:05", "Priya Raman", "Thanks, that is very thorough."),
            ("10:06", "Me", "Let me know if anything changes."),
        ])
        let document = transcript.document(sourceID: UUID())
        let chunks = DocumentChunker.forSource(kind: "messages").chunks(for: document)
        let ranges = transcript.messageRanges(in: document.text)
        let longRange = ranges[1]

        let pieces = chunks.filter { $0.startOffset >= longRange.lowerBound && $0.endOffset <= longRange.upperBound }
        #expect(pieces.count >= 3)
        #expect(pieces.allSatisfy { $0.endOffset - $0.startOffset <= Self.window })
        // The first message and the header are one window; the last two are another.
        #expect(chunks.first?.startOffset == 0)
        #expect(chunks.first?.endOffset == ranges[0].upperBound)
        #expect(chunks.last?.startOffset == ranges[2].lowerBound)
        #expect(chunks.last?.endOffset == ranges[3].upperBound)
    }

    @Test
    func messagesDocumentThatIsNotATranscriptIsSplitByTheGeneralRules() {
        let document = StoredDocument(
            sourceID: UUID(),
            externalID: "legacy-message-guid",
            title: "Message from Priya",
            text: (1...60).map { "Line \($0) of an older per-message document." }.joined(separator: "\n"),
            sourceLabel: "Messages"
        )
        let windowed = DocumentChunker.forSource(kind: "messages").chunks(for: document)
        #expect(windowed.map(\.id) == DocumentChunker().chunks(for: document).map(\.id))
    }

    @Test
    func onlyMessagesHasItsOwnChunkerVersion() {
        #expect(DocumentChunker.version(forSourceKind: "messages") == DocumentChunker.messagesVersion)
        #expect(DocumentChunker.messagesVersion != DocumentChunker.version)
        for kind in SourceConnectorKind.allCases where kind != .messages {
            #expect(DocumentChunker.version(forSourceKind: kind.rawValue) == DocumentChunker.version)
            #expect(DocumentChunker.forSource(kind: kind.rawValue).layout == .structural)
        }
        #expect(DocumentChunker.forSource(kind: "messages").version == DocumentChunker.messagesVersion)
        #expect(DocumentChunker().version == DocumentChunker.version)
    }

    // MARK: Retrieval

    @Test
    func oneMessagesFactInALongDayIsFoundByKeywordAndByMeaningAfterWindowing() async throws {
        let store = try Store()
        defer { store.remove() }
        let transcript = Transcript.day(messages: Transcript.segmentedDay)
        let messages = store.record(.messages, "Messages")
        let notes = store.record(.appleNotes, "Notes")
        _ = try await store.database.commitSourceGeneration(
            record: messages,
            documents: [transcript.document(sourceID: messages.id)],
            health: store.health(messages)
        )
        // A short note touching travel among other things: it outranks the
        // whole day transcript by meaning, but not the window with the fact.
        _ = try await store.database.commitSourceGeneration(
            record: notes,
            documents: [StoredDocument(
                sourceID: notes.id,
                externalID: "errands",
                title: "Errands",
                text: "Renew the passport, book the dentist, pay the invoice.",
                sourceLabel: "Notes"
            )],
            health: store.health(notes)
        )
        let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: Self.model)
        let configuration = EmbeddingModelConfiguration.resolve(Self.model)
        var inputs = [UUID: String]()
        for source in [messages, notes] {
            for item in try await store.database.chunksMissingEmbedding(
                sourceID: source.id, indexIdentifier: identifier, limit: 1_000
            ) {
                inputs[item.chunkID] = configuration.documentInput(for: item)
            }
        }
        _ = try await store.database.saveEmbeddings(inputs.map {
            StoredEmbedding(chunkID: $0.key, vector: TopicEmbedder.vector(for: $0.value), indexIdentifier: identifier)
        })
        let fact = Transcript.fact

        // Keyword: the best chunk is a short window holding the message.
        let lexical = try await store.database.searchLexicalChunks(matching: "trip Lisbon leaves", limit: 5)
        let topLexical = try #require(lexical.first?.chunk)
        #expect(topLexical.text.contains(fact))
        #expect(topLexical.text.utf16.count <= Self.window)

        // Meaning: the window with the message is the closest chunk, ahead of
        // the note; the whole day, embedded as one chunk, would not be.
        let question = "When does the trip to Lisbon leave?"
        let query = TopicEmbedder.vector(for: configuration.queryInput(question))
        let semantic = try await store.database.nearestChunkMatches(to: query, indexIdentifier: identifier, limit: 5)
        let top = try #require(semantic.matches.first)
        #expect(top.chunk.text.contains(fact))
        #expect(top.chunk.sourceID == messages.id)
        let note = try #require(semantic.matches.first { $0.chunk.sourceID == notes.id })
        #expect(top.cosineSimilarity > note.cosineSimilarity)
        let wholeDay = configuration.documentInput(
            header: EmbeddingInput.header(
                title: transcript.title, date: transcript.lastDate, sourceKind: "messages"
            ),
            text: transcript.document(sourceID: messages.id).text
        )
        #expect(Self.cosine(query, TopicEmbedder.vector(for: wholeDay)) < note.cosineSimilarity)

        // Every window, not just the first, carries the chat and the day in
        // what is embedded and in its keyword row.
        let factItem = try #require(inputs[top.chunk.id])
        #expect(!top.chunk.text.contains("Conversation:"))
        #expect(factItem.contains("Messages with Priya Raman on March 3, 2026"))
        #expect(factItem.contains("2026-03-03"))
        let byChat = try await store.database.searchLexicalChunks(matching: "Priya Lisbon", limit: 5)
        #expect(byChat.first?.chunk.text.contains(fact) == true)
    }

    // MARK: Upgrade

    @Test
    func upgradeRechunksMessagesAloneAndKeepsEveryOtherChunkAndVector() async throws {
        let store = try Store()
        defer { store.remove() }
        let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: Self.model)
        let notes = store.record(.appleNotes, "Notes")
        let folder = store.record(.folder, "Vault")
        let noteDocuments = (1...30).map { index in
            StoredDocument(
                sourceID: notes.id, externalID: "note-\(index)", title: "Note \(index)",
                text: (1...(index % 5 + 1) * 8).map { "Note \(index) line \($0) about the planning review." }
                    .joined(separator: "\n"),
                sourceLabel: "Notes"
            )
        }
        let fileDocuments = (1...10).map { index in
            StoredDocument(
                sourceID: folder.id, externalID: "file-\(index).md", title: "File \(index)",
                text: "# File \(index)\n\n" + (1...40).map { "Paragraph \($0) of file \(index)." }.joined(separator: "\n\n"),
                sourceLabel: "Vault", metadata: ["relativePath": "docs/file-\(index).md"]
            )
        }
        _ = try await store.database.commitSourceGeneration(record: notes, documents: noteDocuments, health: store.health(notes))
        _ = try await store.database.commitSourceGeneration(record: folder, documents: fileDocuments, health: store.health(folder))
        let (messages, messageDocuments) = try await store.commitMessagesAsThePreviousBuild(
            transcripts: [
                Transcript.day(messages: Transcript.segmentedDay),
                Transcript.day(chat: "Ana Lopez", messages: [("08:00", "Ana Lopez", "Coffee at nine?"), ("08:01", "Me", "Sure.")]),
            ]
        )
        try await store.embedEverything(identifier: identifier)

        let otherChunksBefore = try await store.chunkIDs([notes.id, folder.id])
        let vectorsBefore = try await store.vectorChunkIDs([notes.id, folder.id], identifier: identifier)
        let shortDayChunk = try await store.database.chunkIDs(sourceID: messages.id, documentExternalIDs: [messageDocuments[1].externalID])
        #expect(try await store.database.sourceIDsWithOutdatedChunks() == [messages.id])
        #expect(try await store.database.outdatedChunkDocumentCount(sourceID: messages.id) == 2)
        #expect(try await store.database.outdatedChunkDocumentCount(sourceID: notes.id) == 0)

        // The app's resync: the connector reports the same day documents.
        let committed = try await store.database.commitSourceGeneration(
            record: messages, documents: messageDocuments, health: store.health(messages)
        )

        #expect(try await store.database.sourceIDsWithOutdatedChunks().isEmpty)
        #expect(try await store.chunkIDs([notes.id, folder.id]) == otherChunksBefore)
        #expect(try await store.vectorChunkIDs([notes.id, folder.id], identifier: identifier) == vectorsBefore)
        for source in [notes, folder] {
            #expect(try await store.database.chunksMissingEmbedding(sourceID: source.id, indexIdentifier: identifier, limit: 10).isEmpty)
        }
        let longDayChunks = try await store.database.chunks(ids: try await store.database.chunkIDs(
            sourceID: messages.id, documentExternalIDs: [messageDocuments[0].externalID]
        ))
        #expect(longDayChunks.count > 5)
        #expect(Set(longDayChunks.map(\.id)) == Set(
            DocumentChunker.forSource(kind: "messages").chunks(for: messageDocuments[0]).map(\.id)
        ))
        #expect(committed.chunkCount == longDayChunks.count + 1)
        // The short day splits as before: its chunk and vector stay; only
        // the long day's new windows wait for vectors.
        #expect(try await store.database.chunkIDs(sourceID: messages.id, documentExternalIDs: [messageDocuments[1].externalID]) == shortDayChunk)
        #expect(try await store.vectorChunkIDs([messages.id], identifier: identifier) == Set(shortDayChunk))
        let missing = try await store.database.chunksMissingEmbedding(sourceID: messages.id, indexIdentifier: identifier, limit: 1_000)
        #expect(Set(missing.map(\.chunkID)) == Set(longDayChunks.map(\.id)))
        #expect(try await store.database.verifiedIndexHealth(sourceID: messages.id) == committed)

        // Rechunking is idempotent: another commit changes nothing.
        try await store.embedEverything(identifier: identifier)
        let messagesChunks = try await store.chunkIDs([messages.id])
        let messagesVectors = try await store.vectorChunkIDs([messages.id], identifier: identifier)
        let again = try await store.database.commitSourceGeneration(
            record: messages, documents: messageDocuments, health: store.health(messages)
        )
        #expect(again.chunkCount == committed.chunkCount)
        #expect(try await store.chunkIDs([messages.id]) == messagesChunks)
        #expect(try await store.vectorChunkIDs([messages.id], identifier: identifier) == messagesVectors)
        #expect(try await store.database.sourceIDsWithOutdatedChunks().isEmpty)
    }

    /// The real index's scale for Messages: about 6,600 day documents of
    /// 466 characters on average and up to about 7,900, next to a larger
    /// source of another kind. Re-chunking Messages stays well inside a
    /// commit, and no other chunk changes.
    @Test(.timeLimit(.minutes(3)))
    func upgradeAtRealisticScaleTouchesMessagesOnly() async throws {
        let store = try Store()
        defer { store.remove() }
        let notes = store.record(.appleNotes, "Notes")
        let noteDocuments = (1...3_000).map { index in
            StoredDocument(
                sourceID: notes.id, externalID: "note-\(index)", title: "Note \(index)",
                text: "Note \(index) records one decision from the planning review, owner number \(index % 97).",
                sourceLabel: "Notes"
            )
        }
        _ = try await store.database.commitSourceGeneration(record: notes, documents: noteDocuments, health: store.health(notes))
        let transcripts = (0..<6_600).map(Transcript.synthetic(index:))
        let characters = transcripts.map { $0.text.count }
        let (messages, messageDocuments) = try await store.commitMessagesAsThePreviousBuild(transcripts: transcripts)
        let notesBefore = try await store.chunkIDs([notes.id])
        let messagesBefore = try await store.chunkIDs([messages.id])
        let chunksBefore = try await store.database.indexHealth(sourceID: messages.id)?.chunkCount ?? 0

        let clock = ContinuousClock()
        let started = clock.now
        let committed = try await store.database.commitSourceGeneration(
            record: messages, documents: messageDocuments, health: store.health(messages)
        )
        let elapsed = started.duration(to: clock.now)

        let average = characters.reduce(0, +) / characters.count
        #expect((400...560).contains(average))
        #expect((7_000...8_500).contains(characters.max() ?? 0))
        #expect(committed.chunkCount > chunksBefore)
        #expect(try await store.chunkIDs([notes.id]) == notesBefore)
        #expect(try await store.database.sourceIDsWithOutdatedChunks().isEmpty)
        #expect(elapsed < .seconds(120))
        // Only the new windows need vectors: a day that fits one window keeps its chunk.
        let newChunks = try await store.chunkIDs([messages.id]).subtracting(messagesBefore).count
        #expect(newChunks < committed.chunkCount)
        // Counts only.
        print(
            "messages-window scale: documents \(transcripts.count), average chars \(average), max chars \(characters.max() ?? 0), chunks \(chunksBefore) -> \(committed.chunkCount), new chunks to embed \(newChunks), rechunk ms \(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000)"
        )
    }

    private static func cosine(_ left: [Float], _ right: [Float]) -> Float {
        let dot = zip(left, right).reduce(0) { $0 + $1.0 * $1.1 }
        let norms = (left.reduce(0) { $0 + $1 * $1 } * right.reduce(0) { $0 + $1 * $1 }).squareRoot()
        return norms > 0 ? dot / norms : 0
    }
}

// MARK: - Fixtures

/// One conversation day in the shape `MessagesConnector` writes it.
private struct Transcript {
    let chat: String
    let dayNumber: Int
    let messages: [(time: String, sender: String, text: String)]

    static let fact = "Booked it: our trip to Lisbon leaves on the 14th, hotel near Alfama."

    /// A day that moves through topics, a few messages each, with the trip
    /// in the middle.
    static let segmentedDay: [(String, String, String)] = {
        let topics: [[String]] = [
            ["The kubernetes cluster is down again.", "Restart the pods and check the docker image.", "Containers are back, cluster healthy."],
            ["Dentist moved my appointment to Friday.", "Did the doctor say anything about the allergy?", "Just more sleep and vitamin D."],
            [
                "Should I bring my passport for the flight?", "Yes, and the visa letter too.", fact,
                "Perfect, I will pack tonight for the trip.", "The hotel confirmation is in your inbox.",
            ],
            ["The invoice from the accountant arrived.", "Pay it before the tax deadline.", "Done, the budget still holds."],
            ["The plumber fixed the kitchen sink.", "Is the boiler heating again?", "Yes, every radiator is warm."],
            ["Snow and rain all week, it is so dark.", "Sunset at four, winter weather.", "At least the daylight returns soon."],
            ["New espresso recipe: more coffee, less milk.", "I baked bread with cheese yesterday.", "Send me the baking times."],
        ]
        var messages: [(String, String, String)] = []
        var minute = 0
        for topic in topics {
            for (index, line) in topic.enumerated() {
                // Long enough that a window holds about three messages.
                let text = line == fact ? line : line + " Sent from my phone, more when we speak later today."
                messages.append((String(format: "%02d:%02d", 9 + minute / 60, minute % 60), index % 2 == 0 ? "Priya Raman" : "Me", text))
                minute += 7
            }
        }
        return messages
    }()

    static func day(chat: String = "Priya Raman", messages: [(String, String, String)]) -> Transcript {
        Transcript(chat: chat, dayNumber: 0, messages: messages.map { (time: $0.0, sender: $0.1, text: $0.2) })
    }

    /// Day `index` of a synthetic history: mostly a few messages, some long
    /// days, one in 500 a very long one.
    static func synthetic(index: Int) -> Transcript {
        let count: Int = index % 500 == 0 ? 84 : [1, 1, 1, 2, 2, 3, 3, 4, 5, 6, 8, 10][index % 12]
        let messages = (0..<count).map { position in
            (
                time: String(format: "%02d:%02d", 8 + position / 60 % 14, position % 60),
                sender: position % 2 == 0 ? "Friend \(index % 40)" : "Me",
                text: "Message \(position) of day \(index): about the plans for the weekend and number \(index * 31 % 997)."
            )
        }
        return Transcript(chat: "Friend \(index % 40)", dayNumber: index, messages: messages)
    }

    private var date: Date {
        Date(timeIntervalSince1970: 1_772_528_400 + Double(dayNumber) * 86_400)
    }

    var lastDate: Date { date.addingTimeInterval(3_600) }

    var title: String {
        dayNumber == 0 ? "Messages with \(chat) on March 3, 2026" : "Messages with \(chat) on day \(dayNumber)"
    }

    private var header: [String] {
        [
            "Conversation: \(chat)",
            "Participants: \(chat)",
            "Date: Tuesday, March 3, 2026 (2026-03-03), times in Europe/London",
            "",
        ]
    }

    private var lines: [String] {
        messages.map { "[\($0.time)] \($0.sender): \($0.text)" }
    }

    var text: String { (header + lines).joined(separator: "\n") }

    func document(sourceID: UUID) -> StoredDocument {
        StoredDocument(
            sourceID: sourceID,
            externalID: "messages:\(chat.replacingOccurrences(of: " ", with: "-")):\(dayNumber):0",
            title: title,
            text: text,
            sourceLabel: "Messages: \(chat)",
            createdAt: date,
            modifiedAt: lastDate,
            metadata: [
                "chat": "chat\(dayNumber)",
                "chatName": chat,
                "participants": chat,
                "day": "2026-03-03",
                "messageCount": String(messages.count),
            ]
        )
    }

    /// Each message line's range in `text`, in UTF-16 offsets.
    func messageRanges(in text: String) -> [Range<Int>] {
        var offset = header.joined(separator: "\n").utf16.count + 1
        return lines.map { line in
            defer { offset += line.utf16.count + 1 }
            return offset..<(offset + line.utf16.count)
        }
    }
}

private struct Store {
    let directory: URL
    let database: NotchBrainDatabase
    let timestamp = Date(timeIntervalSince1970: 1_780_000_000)

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-messages-windows-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        database = try NotchBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    func record(_ kind: SourceConnectorKind, _ name: String, id: UUID = UUID()) -> ConnectorRecord {
        ConnectorRecord(
            id: id,
            kind: kind,
            displayName: name,
            configuration: .init(initialSyncCompleted: true),
            status: .ready,
            lastSuccessfulSync: timestamp
        )
    }

    func health(_ record: ConnectorRecord) -> ConnectorIndexHealth {
        ConnectorIndexHealth(
            sourceID: record.id,
            contentRevision: "r1",
            initialSyncCompleted: true,
            lastSuccessfulSync: timestamp,
            lastVerifiedAt: timestamp
        )
    }

    /// Stores Messages documents the way the build before message windows
    /// did: split by the general rules and marked with the general chunker
    /// version. The source is committed under a kind those rules apply to,
    /// then stored as Messages, which is the state an upgrade finds.
    func commitMessagesAsThePreviousBuild(
        transcripts: [Transcript]
    ) async throws -> (record: ConnectorRecord, documents: [StoredDocument]) {
        let id = UUID()
        let previous = record(.appleNotes, "Messages", id: id)
        let documents = transcripts.map { $0.document(sourceID: id) }
        _ = try await database.commitSourceGeneration(record: previous, documents: documents, health: health(previous))
        try await database.save(source: StoredSource(id: id, kind: "messages", displayName: "Messages", updatedAt: timestamp))
        let messages = record(.messages, "Messages", id: id)
        try await database.save(connectorRecord: messages)
        return (messages, try await database.documents(sourceID: id).sortedLike(documents))
    }

    func embedEverything(identifier: String) async throws {
        let configuration = EmbeddingModelConfiguration.resolve("test-embed")
        for source in try await database.allConnectorRecords() {
            while true {
                let items = try await database.chunksMissingEmbedding(
                    sourceID: source.id, indexIdentifier: identifier, limit: 2_000
                )
                guard !items.isEmpty else { break }
                _ = try await database.saveEmbeddings(items.map {
                    StoredEmbedding(
                        chunkID: $0.chunkID,
                        vector: TopicEmbedder.vector(for: configuration.documentInput(for: $0)),
                        indexIdentifier: identifier
                    )
                })
            }
        }
    }

    func chunkIDs(_ sourceIDs: [UUID]) async throws -> Set<UUID> {
        var ids = Set<UUID>()
        for sourceID in sourceIDs {
            let externalIDs = Set(try await database.documents(sourceID: sourceID).map(\.externalID))
            ids.formUnion(try await database.chunkIDs(sourceID: sourceID, documentExternalIDs: externalIDs))
        }
        return ids
    }

    func vectorChunkIDs(_ sourceIDs: [UUID], identifier: String) async throws -> Set<UUID> {
        let chunks = try await chunkIDs(sourceIDs)
        var missing = Set<UUID>()
        for sourceID in sourceIDs {
            var cursor: UUID?
            while true {
                let page = try await database.chunksMissingEmbedding(
                    sourceID: sourceID, indexIdentifier: identifier, afterChunkID: cursor, limit: 2_000
                )
                guard let last = page.last else { break }
                missing.formUnion(page.map(\.chunkID))
                cursor = last.chunkID
            }
        }
        return chunks.subtracting(missing)
    }
}

private extension Array where Element == StoredDocument {
    /// The stored documents in the order of `reference`, by external ID.
    func sortedLike(_ reference: [StoredDocument]) -> [StoredDocument] {
        let byExternalID = Dictionary(uniqueKeysWithValues: map { ($0.externalID, $0) })
        return reference.compactMap { byExternalID[$0.externalID] }
    }
}
