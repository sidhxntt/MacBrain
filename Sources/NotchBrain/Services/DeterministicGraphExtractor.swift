import CryptoKit
import Foundation

/// IDs are derived from what they describe (an entity from its source, type
/// and name; a mention from its entity, chunk and range), so extracting the
/// same chunks again, or a source's chunks in several pages, saves the same
/// rows instead of duplicates.
struct DeterministicGraphExtractor: Sendable {
    func extract(from chunks: [StoredChunk]) -> GraphMutation {
        var result = GraphMutation()
        var entities: [String: GraphEntity] = [:]
        func add(_ type: GraphEntityType, _ name: String, chunk: StoredChunk, range: NSRange, confidence: Double) {
            let key = "\(chunk.sourceID.uuidString)|\(type.rawValue)|\(name.lowercased())"
            let entity = entities[key] ?? GraphEntity(id: Self.entityID(sourceID: chunk.sourceID, type: type.rawValue, name: name), sourceID: chunk.sourceID, type: type, name: name, confidence: confidence)
            entities[key] = entity
            result.mentions.append(GraphMention(
                id: Self.stableID("mention|\(entity.id.uuidString)|\(chunk.id.uuidString)|\(range.location)|\(range.length)"),
                entityID: entity.id,
                provenanceChunkID: chunk.id,
                startOffset: range.location,
                endOffset: range.location + range.length,
                confidence: confidence
            ))
        }
        for chunk in chunks {
            let text = chunk.text
            for match in matches("(?im)^#\\s*(?:project|decision|topic)\\s*:\\s*([^\\n#]+)", in: text) {
                let value = (text as NSString).substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
                let heading = (text as NSString).substring(with: match.range(at: 0)).lowercased()
                add(heading.contains("decision") ? .decision : heading.contains("topic") ? .topic : .project, value, chunk: chunk, range: match.range(at: 1), confidence: 0.98)
            }
            for match in matches("(?:https?://)?github\\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)", in: text) { add(.repository, (text as NSString).substring(with: match.range(at: 1)), chunk: chunk, range: match.range(at: 1), confidence: 0.98) }
            for match in matches("(?<!\\w)(?:[A-Za-z0-9_.-]+/)+[A-Za-z0-9_.-]+\\.[A-Za-z0-9]+", in: text) { add(.document, (text as NSString).substring(with: match.range), chunk: chunk, range: match.range, confidence: 0.94) }
            for match in matches("\\b\\d{4}-\\d{2}-\\d{2}\\b", in: text) { add(.date, (text as NSString).substring(with: match.range), chunk: chunk, range: match.range, confidence: 0.98) }
            var nameCounts: [String: [NSRange]] = [:]
            for match in matches("\\b([A-Z][a-z]+\\s+[A-Z][a-z]+)\\b", in: text) { let name = (text as NSString).substring(with: match.range(at: 1)); nameCounts[name, default: []].append(match.range(at: 1)) }
            for (name, ranges) in nameCounts where ranges.count > 1 { for range in ranges { add(.person, name, chunk: chunk, range: range, confidence: 0.82) } }
        }
        result.entities = Array(entities.values)
        for chunk in chunks {
            let local = result.mentions.filter { $0.provenanceChunkID == chunk.id }.compactMap { mention in result.entities.first { $0.id == mention.entityID } }
            for person in local.filter({ $0.type == .person }) { for project in local.filter({ $0.type == .project }) { if chunk.text.localizedCaseInsensitiveContains("works on") { result.relationships.append(GraphRelationship(id: Self.stableID("relationship|\(person.id.uuidString)|\(project.id.uuidString)|\(GraphRelationshipType.worksOn.rawValue)|\(chunk.id.uuidString)"), fromEntityID: person.id, toEntityID: project.id, type: .worksOn, provenanceChunkID: chunk.id, confidence: 0.82)) } } }
        }
        return result
    }
    /// The ID an entity of this source, type and name always gets.
    static func entityID(sourceID: UUID, type: String, name: String) -> UUID {
        stableID("entity|\(sourceID.uuidString)|\(type)|\(name.lowercased())")
    }

    private static func stableID(_ material: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(material.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    private func matches(_ pattern: String, in text: String) -> [NSTextCheckingResult] { (try? NSRegularExpression(pattern: pattern)).map { $0.matches(in: text, range: NSRange(text.startIndex..., in: text)) } ?? [] }
}
