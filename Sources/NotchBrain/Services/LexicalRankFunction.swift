import Foundation
import SQLite3

/// A field-weighted BM25 (BM25F) ranking function for `chunks_fts`.
///
/// SQLite's built-in `bm25()` normalises by the whole row's length with a fixed
/// strength. In an index dominated by short records that makes an ordinary
/// paragraph look verbose, so a sixty-character contact card outranks a full
/// note that says the same thing. This function normalises each column on its
/// own, never rewards a column for being short, treats a column as long only
/// beyond `Field.referenceLength`, and weighs title and metadata matches above
/// body matches.
enum LexicalRankFunction {
    static let name = "notchbrain_bm25f"

    /// SQL for a chunk's score. Higher is better.
    static let scoreExpression = "\(name)(chunks_fts, 0)"
    /// SQL for a chunk's packed per-column match counts; see `columnMatches`.
    static let columnsExpression = "\(name)(chunks_fts, 1)"
    /// The built-in equivalent used when the function cannot be installed,
    /// negated so that higher is better here too.
    static let builtInScoreExpression = "-bm25(chunks_fts, 0.0, \(title.weight), \(body.weight), \(meta.weight))"

    struct Field: Sendable {
        let weight: Double
        /// Share of the term frequency that is scaled by column length.
        let lengthNormalization: Double
        /// Token count up to which the column is never treated as long, even
        /// when the index average is lower.
        let referenceLength: Double
    }

    static let title = Field(weight: 3.0, lengthNormalization: 0.2, referenceLength: 8)
    static let body = Field(weight: 1.0, lengthNormalization: 0.3, referenceLength: 96)
    static let meta = Field(weight: 2.0, lengthNormalization: 0.2, referenceLength: 8)
    /// In `chunks_fts` column order, starting at `firstIndexedColumn`.
    static let fields = [title, body, meta]
    /// Column zero of `chunks_fts` is the unindexed chunk ID.
    private static let firstIndexedColumn: Int32 = 1
    static let termSaturation = 1.2

    /// Installs the function on one connection. Returns `false` when this
    /// SQLite build does not expose the FTS5 extension API.
    static func register(on database: OpaquePointer) -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT fts5(?1)", -1, &statement, nil) == SQLITE_OK else {
            return false
        }
        defer { sqlite3_finalize(statement) }

        var api: UnsafeMutablePointer<fts5_api>?
        // SQLite keeps this pointer rather than copying the string, so it has
        // to outlive the call.
        let pointerType = UnsafeRawPointer(pointerTypeName.utf8Start).assumingMemoryBound(to: CChar.self)
        let fetched = withUnsafeMutablePointer(to: &api) { destination in
            sqlite3_bind_pointer(statement, 1, destination, pointerType, nil) == SQLITE_OK
                && sqlite3_step(statement) == SQLITE_ROW
        }
        guard fetched, let api, let createFunction = api.pointee.xCreateFunction else { return false }
        return createFunction(api, name, nil, rank, nil) == SQLITE_OK
    }

    static func columnMatches(packed: Int) -> LexicalColumnMatches {
        LexicalColumnMatches(
            titleTerms: packed & 0xFF,
            bodyTerms: (packed >> 8) & 0xFF,
            metaTerms: (packed >> 16) & 0xFF,
            matchedTerms: (packed >> 24) & 0xFF
        )
    }

    private static let pointerTypeName: StaticString = "fts5_api_ptr"

    private static let rank: fts5_extension_function = { api, fts, context, argumentCount, arguments in
        guard let api = api?.pointee, let fts, let context,
              let phraseCountOf = api.xPhraseCount,
              let instanceCountOf = api.xInstCount,
              let instanceAt = api.xInst else {
            sqlite3_result_error_code(context, SQLITE_ERROR)
            return
        }
        let wantsColumns = argumentCount > 0 && sqlite3_value_int(arguments?[0]) == 1
        let phraseCount = Int(phraseCountOf(fts))
        let fieldCount = fields.count

        // Occurrences of each query phrase in each indexed column of this
        // row, as a flat `phraseCount` by `fieldCount` table.
        withUnsafeTemporaryAllocation(of: Double.self, capacity: max(phraseCount * fieldCount, 1)) { frequencies in
            frequencies.initialize(repeating: 0)
            var instanceCount: Int32 = 0
            var status = instanceCountOf(fts, &instanceCount)
            var instance: Int32 = 0
            while status == SQLITE_OK, instance < instanceCount {
                var phrase: Int32 = 0
                var column: Int32 = 0
                var offset: Int32 = 0
                status = instanceAt(fts, instance, &phrase, &column, &offset)
                let field = Int(column - firstIndexedColumn)
                if status == SQLITE_OK, phrase >= 0, Int(phrase) < phraseCount, field >= 0, field < fieldCount {
                    frequencies[Int(phrase) * fieldCount + field] += 1
                }
                instance += 1
            }
            guard status == SQLITE_OK else {
                sqlite3_result_error_code(context, status)
                return
            }

            if wantsColumns {
                var packed: Int64 = 0
                var matchedTerms: Int64 = 0
                for phrase in 0..<phraseCount {
                    var matched = false
                    for field in 0..<fieldCount where frequencies[phrase * fieldCount + field] > 0 {
                        matched = true
                        let shift = Int64(field * 8)
                        if (packed >> shift) & 0xFF < 0xFF { packed += 1 << shift }
                    }
                    if matched, matchedTerms < 0xFF { matchedTerms += 1 }
                }
                sqlite3_result_int64(context, packed | (matchedTerms << 24))
                return
            }

            guard let statistics = queryStatistics(api: api, fts: fts, phraseCount: phraseCount) else {
                sqlite3_result_error_code(context, SQLITE_ERROR)
                return
            }
            var score = 0.0
            for phrase in 0..<phraseCount {
                var weightedFrequency = 0.0
                for field in 0..<fieldCount {
                    let frequency = frequencies[phrase * fieldCount + field]
                    guard frequency > 0 else { continue }
                    var tokenCount: Int32 = 0
                    _ = api.xColumnSize?(fts, firstIndexedColumn + Int32(field), &tokenCount)
                    // Brevity is not evidence of relevance, so a short column
                    // gains nothing over one of typical length.
                    let relativeLength = max(1, Double(tokenCount) / statistics[field])
                    let normalization = fields[field].lengthNormalization
                    weightedFrequency += fields[field].weight * frequency
                        / (1 - normalization + normalization * relativeLength)
                }
                guard weightedFrequency > 0 else { continue }
                score += statistics[fieldCount + phrase] * weightedFrequency * (termSaturation + 1)
                    / (weightedFrequency + termSaturation)
            }
            sqlite3_result_double(context, score)
        }
    }

    /// Per-query statistics, computed for the first row and cached by FTS5
    /// for the rest: the token count each field is normalised against, then
    /// the inverse document frequency of each phrase.
    private static func queryStatistics(
        api: Fts5ExtensionApi,
        fts: OpaquePointer,
        phraseCount: Int
    ) -> UnsafeMutablePointer<Double>? {
        if let cached = api.xGetAuxdata?(fts, 0) {
            return cached.assumingMemoryBound(to: Double.self)
        }
        guard let rowCountOf = api.xRowCount,
              let columnTotalSizeOf = api.xColumnTotalSize,
              let queryPhrase = api.xQueryPhrase,
              let setAuxiliaryData = api.xSetAuxdata else { return nil }

        let count = fields.count + phraseCount
        guard let memory = sqlite3_malloc64(UInt64(MemoryLayout<Double>.stride * max(count, 1))) else {
            return nil
        }
        let statistics = memory.bindMemory(to: Double.self, capacity: max(count, 1))

        var rowCount: sqlite3_int64 = 0
        var status = rowCountOf(fts, &rowCount)
        for (index, field) in fields.enumerated() where status == SQLITE_OK {
            var tokenTotal: sqlite3_int64 = 0
            status = columnTotalSizeOf(fts, firstIndexedColumn + Int32(index), &tokenTotal)
            statistics[index] = max(field.referenceLength, Double(tokenTotal) / Double(max(rowCount, 1)))
        }
        var phrase = 0
        while status == SQLITE_OK, phrase < phraseCount {
            var matchingRows: sqlite3_int64 = 0
            status = withUnsafeMutablePointer(to: &matchingRows) { counter in
                queryPhrase(fts, Int32(phrase), counter) { _, _, counter in
                    counter?.assumingMemoryBound(to: sqlite3_int64.self).pointee += 1
                    return SQLITE_OK
                }
            }
            // Always positive, so a term found in most rows still counts a
            // little instead of counting against the chunk.
            statistics[fields.count + phrase] = log(
                1 + (Double(rowCount) - Double(matchingRows) + 0.5) / (Double(matchingRows) + 0.5)
            )
            phrase += 1
        }
        guard status == SQLITE_OK else {
            sqlite3_free(memory)
            return nil
        }
        // On failure FTS5 frees the memory itself through the destructor.
        guard setAuxiliaryData(fts, memory, sqlite3_free) == SQLITE_OK else { return nil }
        return statistics
    }
}
