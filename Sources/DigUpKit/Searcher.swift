import Foundation

public struct SearchHit: Sendable {
    public let path: String
    public let kind: FileKind
    public let score: Double          // fused rank score, for ordering only
    public let z: Double?             // how far the best segment stands out for this query (`Searcher.meaning`)
    public let cosine: Double?
    public let keywordRank: Int?      // 1-based rank among keyword matches
    public let segment: SegmentKind
    /// The segment the hit points at (its text is `Searcher.text(ofSegment:)`).
    public let segmentID: Int64
    public let loc: Double?           // PDF page, or seconds into audio/video
    public let locEnd: Double?
    public let excerpt: String?
    /// The file's modification date (seconds since 1970), and what indexing learned about it: "width", "height",
    /// "taken", "pages", "duration"… (see `Indexer`).
    public let modified: Double
    public let size: Int64
    public let info: [String: String]
    /// Code: the line to open at, in the stretch (`loc`…`locEnd`): where the name looked up is defined, or the first
    /// line with the query's words. Nil: the stretch's first line.
    public var focus: Double? = nil
}

/// Hybrid search: meaning (EmbeddingGemma's vectors) + words (FTS5).
///
/// Meaning is the model's cosine similarity, put on one scale per query (`meaning`): every vector is scored anyway, so
/// the distribution comes for free, and only segments that stand out (`zGate`) count as meaning matches. That also
/// gives an honest "nothing found". Words rescue what a vector can't hold exactly: codes, IDs and names.
public final class Searcher {
    let store: IndexStore
    private var matrix: VectorStorage?   // rows × 768 float16, row-major
    private var rowFile: [Int64] = []
    private var rowSegment: [Int64] = []
    private var rowModality: [Modality] = []
    /// False for the vectors the later pass adds (`Indexer.finishLongFiles`): scored, but they don't set the scale.
    private var rowSetsScale: [Bool] = []
    private var fileKind: [Int64: FileKind] = [:]
    public private(set) var vectorSource: String?
    /// False after `releaseVectors()` (or `loadVectors: false`): keyword search still works, and the next search with
    /// a query vector loads them again.
    public private(set) var vectorsLoaded = false

    public var vectorCount: Int { rowFile.count }

    /// This is the code index's searcher (`IndexStore.codeFile`): names are looked up as names (`CodeLookup`).
    public var isCode: Bool { store.file.lastPathComponent == IndexStore.codeFile }

    /// With `loadVectors: false` only keyword search is ready; vectors load on the first meaning search. The app
    /// uses that to stay small while idle: 20k vectors are ~30 MB.
    public init(store: IndexStore, loadVectors: Bool = true) throws {
        self.store = store
        if loadVectors { try reload() } else { try reloadFiles() }
    }

    /// Reads the files and all vectors again (after indexing added some) in one read snapshot.
    public func reload() throws {
        // Release existing storage first so peak memory stays 1× during reload and any failure leaves vectors unloaded
        // (never half-populated with `matrix == nil`).
        releaseVectors()
        var newFileKind: [Int64: FileKind] = [:]
        var newVectorSource: String?
        var newMatrix: VectorStorage?
        var newRowFile: [Int64] = []
        var newRowSegment: [Int64] = []
        var newRowModality: [Modality] = []
        var newRowSetsScale: [Bool] = []

        try store.db.readTransaction {
            try store.db.query("SELECT id, kind FROM files") { row in
                newFileKind[row.int(0)] = FileKind(rawValue: row.text(1) ?? "")
            }
            newVectorSource = try store.meta("vector_source")
            var rows = 0
            try store.db.query("""
                SELECT COUNT(*) FROM segments s JOIN files f ON f.id = s.file WHERE s.vec IS NOT NULL
                """) { rows = Int($0.int(0)) }
            guard rows > 0 else { return }
            guard let allocated = VectorStorage(rows: rows) else {
                throw Database.Failure(message: "out of memory allocating storage for \(rows) vectors")
            }
            newRowFile.reserveCapacity(rows)
            newRowSegment.reserveCapacity(rows)
            newRowModality.reserveCapacity(rows)
            newRowSetsScale.reserveCapacity(rows)
            let rowBytes = Vectors.dimension * MemoryLayout<Float16>.stride
            let steps = IndexOptions()
            try store.db.query("""
                SELECT s.id, s.file, s.modality, s.vec, s.kind, s.loc, f.kind, CAST(json_extract(f.info, '$.pages') AS INTEGER)
                FROM segments s JOIN files f ON f.id = s.file WHERE s.vec IS NOT NULL ORDER BY s.id
                """) { row in
                guard newRowFile.count < rows,
                      row.copyBlob(3, to: allocated.halves + newRowFile.count * Vectors.dimension, bytes: rowBytes)
                else { return }
                newRowSegment.append(row.int(0))
                newRowFile.append(row.int(1))
                newRowModality.append(Modality(rawValue: row.text(2) ?? "") ?? .none)
                // Past the first step of a long PDF (its pages) or document (its chunks).
                let (kind, place) = (row.text(4), row.isNull(5) ? 0 : Int(row.double(5)))
                let later = row.text(6) == "pdf"
                    ? kind != SegmentKind.chunk.rawValue && Int(row.int(7)) > steps.bigPDFPages && place > steps.pdfStep
                    : kind == SegmentKind.chunk.rawValue && place > steps.docStep
                newRowSetsScale.append(!later)
            }
            newMatrix = allocated
        }

        fileKind = newFileKind
        vectorSource = newVectorSource
        matrix = newMatrix
        rowFile = newRowFile
        rowSegment = newRowSegment
        rowModality = newRowModality
        rowSetsScale = newRowSetsScale
        vectorsLoaded = true
    }

    /// Frees the vectors' memory; keyword search keeps working.
    public func releaseVectors() {
        matrix = nil
        rowFile = []
        rowSegment = []
        rowModality = []
        rowSetsScale = []
        vectorsLoaded = false
    }

    /// Refreshes file kinds and `vectorSource` metadata without loading vectors into memory.
    public func reloadFiles() throws {
        var newFileKind: [Int64: FileKind] = [:]
        var newVectorSource: String?
        try store.db.readTransaction {
            try store.db.query("SELECT id, kind FROM files") { row in
                newFileKind[row.int(0)] = FileKind(rawValue: row.text(1) ?? "")
            }
            newVectorSource = try store.meta("vector_source")
        }
        fileKind = newFileKind
        vectorSource = newVectorSource
    }

    /// How much finding the query's words counts against meaning (`search`). Code's words count for less: they're
    /// everywhere in code ("app", "running", "location"), and a stretch that shares a few of them beat the one that
    /// does what the query says (2026-10-09, the real-code eval of 27 queries over DigUp, Sparkle and llama.cpp: 18 → 20
    /// found first, the top 5 unchanged; the synthetic code eval 40 → 41 of 41; 1.5 changed nothing, 0.5 lost the top 5).
    public static let wordWeight = 2.0
    public static let codeWordWeight = 1.0

    public func search(_ text: String, queryVector: [Float]?, kinds: Set<FileKind>? = nil, limit: Int = 20,
                       zGate: Double = 2.0, wordWeight: Double? = nil, prefixLast: Bool = false,
                       queryVectorSource: String? = nil) throws -> [SearchHit] {
        guard limit > 0 else { return [] }
        if let kinds, kinds.isEmpty { return [] }
        let wordWeight = wordWeight ?? (isCode ? Self.codeWordWeight : Self.wordWeight)

        // Validate query vector before reloading so an empty/wrong-dim/non-finite vector never forces a reload or poisons scores.
        var validQuery = queryVector.flatMap {
            $0.count == Vectors.dimension && $0.allSatisfy(\.isFinite) ? $0 : nil
        }
        if validQuery != nil {
            if !vectorsLoaded {
                if let queryVectorSource {
                    let currentSource = try store.meta("vector_source")
                    vectorSource = currentSource
                    if let currentSource, currentSource != queryVectorSource {
                        validQuery = nil
                    } else {
                        try reload()
                        if let indexed = vectorSource, indexed != queryVectorSource { validQuery = nil }
                    }
                } else {
                    try reload()
                }
            } else if let queryVectorSource, let indexed = vectorSource, indexed != queryVectorSource {
                validQuery = nil
            }
        }

        let initialFileKind = self.fileKind
        var localFileKind = initialFileKind
        let allowed = { (file: Int64) -> Bool in
            kinds == nil || initialFileKind[file].map { kinds!.contains($0) } ?? false
        }

        // Meaning: score every vector on this query's scale (`meaning`), keep each file's best segment.
        var best: [Int64: (z: Double, cosine: Double, row: Int)] = [:]
        if let query = validQuery, !rowFile.isEmpty {
            let scores = score(query)
            let meaning = Self.meaning(scores, rowModality, setsScale: rowSetsScale)
            for row in 0..<scores.count where allowed(rowFile[row]) {
                let z = meaning[row]
                let cosine = Double(scores[row])
                guard z.isFinite, cosine.isFinite else { continue }
                if z > (best[rowFile[row]]?.z ?? -.infinity) { best[rowFile[row]] = (z, cosine, row) }
            }
        }

        // Words: FTS5 with Porter stemming over file names, folder names, OCR, page and document text. A name from code
        // ("quantize_row_q8_0_ref") is matched as one phrase, as it's written.
        let terms = Self.terms(text, isCode: isCode)
        let identifier = isCode ? CodeLookup.identifier(text).flatMap { $0.isEmpty ? nil : $0 } : nil
        struct WordMatch {
            let file: Int64
            let segment: Int64
            let ftsSnippet: String?
            let original: String?
        }
        var words: [WordMatch] = []
        var coverageCount: [Int64: Int] = [:]   // number of the query's patterns found anywhere in the file
        var patterns: [String]
        if let identifier {
            var phrase = CodeLookup.phrase(identifier)
            if prefixLast {
                phrase += "*"
            } else if identifier.count > 1 || (identifier.last?.count ?? 0) >= 3, try !isIndexed(phrase) {
                phrase += "*"
            }
            patterns = [phrase]
        } else {
            patterns = Self.patterns(terms, prefixLast: prefixLast)
            // A word that's in no file as typed matches as the start of longer words, as the last word does while it's
            // being typed: "grok" finds "Grok4" and "Grokipedia" (stemming only covers endings, as in "grokking").
            // Otherwise a file the panel showed while you typed dropped out once you stopped. A word that is in the index
            // as typed stays whole, so "cat" doesn't bring in "category"; so does a word of two letters, the start of too
            // many words to stand for one.
            for index in terms.indices where terms[index].count >= 3 && !patterns[index].hasSuffix("*") {
                if try !isIndexed(patterns[index]) { patterns[index] += "*" }
            }
        }
        if !patterns.isEmpty {
            var seen = Set<Int64>()
            let sortedKinds = kinds.map { $0.map(\.rawValue).sorted() }
            let kindSQL = sortedKinds.map { list in
                " AND f.kind IN (" + list.map { _ in "?" }.joined(separator: ",") + ")"
            } ?? ""
            let ftsValues: [SQLValue] = [.text(patterns.joined(separator: " OR "))]
                + (sortedKinds?.map { SQLValue.text($0) } ?? [])
            try store.db.queryStopping("""
                SELECT s.file, s.id, snippet(fts, 1, '«', '»', '…', 12), fts.original, f.kind FROM fts
                JOIN segments s ON s.id = fts.rowid
                JOIN files f ON f.id = s.file
                WHERE fts MATCH ?\(kindSQL) ORDER BY bm25(fts, 3.0, 1.0) LIMIT 1000
                """, ftsValues) { row in
                let file = row.int(0)
                guard seen.insert(file).inserted else { return true }
                if let kind = FileKind(rawValue: row.text(4) ?? "") { localFileKind[file] = kind }
                words.append(WordMatch(file: file, segment: row.int(1), ftsSnippet: row.text(2), original: row.text(3)))
                return words.count < 100
            }
            if !words.isEmpty {
                if patterns.count == 1 {
                    for entry in words { coverageCount[entry.file] = 1 }
                } else {
                    let files = words.map { String($0.file) }.joined(separator: ",")
                    for pattern in patterns {
                        try store.db.query("""
                            SELECT DISTINCT s.file FROM fts JOIN segments s ON s.id = fts.rowid
                            WHERE fts MATCH ? AND s.file IN (\(files))
                            """, [.text(pattern)]) { coverageCount[$0.int(0), default: 0] += 1 }
                    }
                }
            }
        }

        // A file qualifies by standing out in meaning, or by containing at least half of the query's words.
        // Score: meaning z + a bonus that grows with word coverage, + 1 for the kind the query asks for.
        // One common word can't beat a strong meaning match; all the words of an exact lookup usually do.
        // (This beat reciprocal-rank fusion on both evals, 2026-10-07: R@1 0.88 vs 0.73 synthetic, 0.86 vs 0.82 real.)
        let lookup = Self.isLookup(terms) || identifier != nil
        let (meaningWeight, wordsWeight) = lookup ? (0.5, wordWeight * 2) : (1, wordWeight)
        let hinted: Set<FileKind> = isCode ? [] : Self.kindHints(text)
        // Small corpora can't standardize: with n scale-setting vectors the top z tops out near √(n−1) under the
        // population deviation, so under 8 vectors a relevant match can't reach the default 2.0 at all (issue 151:
        // three files, cosine 0.73, z 1.41 → []). A group that small admits by an absolute cosine floor instead —
        // and unrelated queries stay out (measured tops 0.48–0.55 on such corpora, adjacent-domain 0.59).
        var scaleCounts = [0, 0, 0, 0]
        for row in rowModality.indices where rowSetsScale[row] {
            scaleCounts[Self.modalityIndex(rowModality[row])] += 1
        }
        var candidates = Set(best.filter {
            $0.value.z >= zGate
                || (scaleCounts[Self.modalityIndex(rowModality[$0.value.row])] < Self.smallCorpusVectors
                    && $0.value.cosine >= Self.smallCorpusFloor)
        }.keys)
        for (file, matched) in coverageCount where matched * 2 >= patterns.count { candidates.insert(file) }
        var scored: [Int64: Double] = [:]
        for file in candidates {
            let share = patterns.isEmpty ? 0.0 : Double(coverageCount[file] ?? 0) / Double(patterns.count)
            var score = meaningWeight * max(best[file]?.z ?? 0, 0) + wordsWeight * pow(share, 1.5)
            if let kind = localFileKind[file], hinted.contains(kind) { score += 1 }
            guard score.isFinite else { continue }
            scored[file] = score
        }

        let wordRank = Dictionary(words.enumerated().map { ($0.element.file, ($0.offset + 1, $0.element)) },
                                  uniquingKeysWith: { first, _ in first })
        let ranked = scored.sorted(by: { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) })

        struct FileRow {
            let path: String
            let kind: FileKind
            let modified: Double
            let size: Int64
            let info: [String: String]
        }
        struct SegmentRow {
            let kind: SegmentKind
            let loc: Double?
            let locEnd: Double?
            let excerpt: String?
        }

        func lazySnippet(for match: WordMatch) -> String? {
            // Text that normalizing changed is quoted as it's written (with its hamza, harakat, joiners).
            match.original.flatMap { SearchText.snippet($0, terms: terms) } ?? match.ftsSnippet
        }

        var hits: [SearchHit] = []
        let batchSize = max(limit, 40)
        var offset = 0
        while offset < ranked.count, hits.count < limit {
            let end = min(offset + batchSize, ranked.count)
            let slice = ranked[offset..<end]
            offset = end

            let fileIDList = slice.map { String($0.key) }.joined(separator: ",")
            var filesByID: [Int64: FileRow] = [:]
            try store.db.query("SELECT id, path, kind, mtime, size, info FROM files WHERE id IN (\(fileIDList))") { row in
                var info: [String: String] = [:]
                if let json = row.text(5)?.data(using: .utf8),
                   let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] {
                    info = object.compactMapValues { $0 as? String }
                }
                filesByID[row.int(0)] = FileRow(
                    path: row.text(1) ?? "",
                    kind: FileKind(rawValue: row.text(2) ?? "") ?? .doc,
                    modified: row.double(3),
                    size: row.int(4),
                    info: info
                )
            }

            var segmentIDs = Set<Int64>()
            for (file, _) in slice {
                if let semantic = best[file] { segmentIDs.insert(rowSegment[semantic.row]) }
                if let keyword = wordRank[file] { segmentIDs.insert(keyword.1.segment) }
            }
            var segmentsByID: [Int64: SegmentRow] = [:]
            if !segmentIDs.isEmpty {
                let segIDList = segmentIDs.map(String.init).joined(separator: ",")
                try store.db.query("SELECT id, kind, loc, loc_end, excerpt FROM segments WHERE id IN (\(segIDList))") { row in
                    segmentsByID[row.int(0)] = SegmentRow(
                        kind: SegmentKind(rawValue: row.text(1) ?? "") ?? .name,
                        loc: row.isNull(2) ? nil : row.double(2),
                        locEnd: row.isNull(3) ? nil : row.double(3),
                        excerpt: row.text(4)
                    )
                }
            }

            for (file, score) in slice {
                guard hits.count < limit else { break }
                guard let fileRow = filesByID[file] else { continue }
                if let kinds, !kinds.contains(fileRow.kind) { continue }
                let rank = hits.count
                let semantic = best[file]
                let keyword = wordRank[file]
                // Point at the best meaning segment if it stands out; else at the segment the words matched.
                let useMeaning = semantic.map { $0.z >= zGate || keyword == nil } ?? false
                var chosenID: Int64?
                if useMeaning, let id = semantic.map({ rowSegment[$0.row] }), segmentsByID[id] != nil {
                    chosenID = id
                } else if let id = keyword?.1.segment, segmentsByID[id] != nil {
                    chosenID = id
                } else if let id = semantic.map({ rowSegment[$0.row] }), segmentsByID[id] != nil {
                    chosenID = id
                }
                guard var segmentID = chosenID else { continue }

                var focus: Double?
                if isCode {
                    // Where a name is defined is looked for in the first 10 results only: a name used all over a big repo
                    // (ggml_tensor) is in hundreds of stretches of every file that has it (2026-10-09, llama.cpp and two
                    // more repos: 560 → 100 ms a search; the others take 10–50 ms).
                    let placed = try codePlace(file: file, segment: segmentID, identifier: identifier,
                                               findDefinition: rank < 10, query: text, terms: terms,
                                               wordsHere: keyword?.1.segment == segmentID || identifier != nil)
                    segmentID = placed.0
                    focus = placed.1
                }
                var segmentRow = segmentsByID[segmentID]
                if segmentRow == nil {
                    try store.db.query("SELECT kind, loc, loc_end, excerpt FROM segments WHERE id = ?", [.int(segmentID)]) { row in
                        segmentRow = SegmentRow(
                            kind: SegmentKind(rawValue: row.text(0) ?? "") ?? .name,
                            loc: row.isNull(1) ? nil : row.double(1),
                            locEnd: row.isNull(2) ? nil : row.double(2),
                            excerpt: row.text(3)
                        )
                    }
                }
                guard let segmentRow else { continue }

                // Quote the matched words only when they come from the segment we point at, so a PDF hit on page 5
                // never shows page 2's words. A segment with no place and no text of its own (a screenshot's image
                // vector) can borrow them from its file's OCR text, which describes the same picture.
                var snippet: String?
                if let match = keyword?.1, match.segment == segmentID,
                   let text = lazySnippet(for: match), text.contains("«") {
                    snippet = excerpt(text, limit: 400)
                }
                if snippet == nil, segmentRow.excerpt == nil, segmentRow.loc == nil, let match = keyword?.1,
                   segmentsByID[match.segment]?.kind != .name,
                   let text = lazySnippet(for: match), text.contains("«") {
                    snippet = excerpt(text, limit: 400)
                }
                hits.append(SearchHit(path: fileRow.path, kind: fileRow.kind, score: score, z: semantic?.z,
                                      cosine: semantic?.cosine, keywordRank: keyword?.0, segment: segmentRow.kind,
                                      segmentID: segmentID, loc: segmentRow.loc, locEnd: segmentRow.locEnd,
                                      excerpt: snippet ?? segmentRow.excerpt, modified: fileRow.modified,
                                      size: fileRow.size, info: fileRow.info, focus: focus))
            }
        }
        return hits
    }

    /// Code: the stretch to point at, and the line in it to open at. A name looked up points at the stretch that
    /// defines it, when one does (not the ones that call it). Otherwise the line is the first with the query's words,
    /// when they matched in this stretch; a match by meaning alone opens at the stretch's first line.
    private func codePlace(file: Int64, segment: Int64, identifier: [String]?, findDefinition: Bool, query: String,
                           terms: [String], wordsHere: Bool) throws -> (Int64, Double?) {
        let name = query.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "()", with: "")
        if findDefinition, let identifier {
            var best: (segment: Int64, line: Int, strength: Int)?
            try store.db.query("""
                SELECT s.id, s.loc, coalesce(fts.original, fts.body) FROM fts JOIN segments s ON s.id = fts.rowid
                WHERE fts MATCH ? AND s.file = ? AND s.kind = 'lines' AND s.loc IS NOT NULL
                ORDER BY s.loc LIMIT 300
                """, [.text(CodeLookup.phrase(identifier)), .int(file)]) { row in
                guard best?.strength ?? 0 < 2, let text = row.text(2),
                      let found = CodeLookup.definition(of: name, in: text, first: Int(row.double(1))) else { return }
                if found.strength > (best?.strength ?? 0) { best = (row.int(0), found.line, found.strength) }
            }
            if let best { return (best.segment, Double(best.line)) }
        }
        guard wordsHere || identifier != nil else { return (segment, nil) }
        var segmentKind: String?
        var first: Int?
        try store.db.query("SELECT kind, loc FROM segments WHERE id = ?", [.int(segment)]) { row in
            segmentKind = row.text(0)
            first = row.isNull(1) ? nil : Int(row.double(1))
        }
        // Only `.lines` segments store 1-based line numbers in `loc`; `.cells` notebooks store cell numbers and `.name`
        // segments have no line numbers.
        guard segmentKind == SegmentKind.lines.rawValue, let first,
              let text = try text(ofSegment: segment) else { return (segment, nil) }
        let words = identifier == nil ? terms : [name.lowercased()]
        return (segment, CodeLookup.firstLine(with: words, in: text, first: first).map(Double.init))
    }

    /// Codes and IDs ("K7Q2LM", "TRX50") and long numbers ("4815162342": an order, a phone number) mean nothing to an
    /// embedding but everything to keyword search: a query made of them weighs words double and meaning half. Numbers
    /// count since 2026-10-09, when text of digits lost its vectors (`SearchText.hasWords`): a number in a data dump fell
    /// below unrelated meaning matches.
    static func isLookup(_ terms: [String]) -> Bool {
        !terms.isEmpty && terms.allSatisfy {
            $0.contains(where: \.isNumber) && ($0.contains(where: \.isLetter) || $0.count >= 4)
        }
    }

    /// How many of `hits` (best first) are strong: scoring at least `ratio` × the top hit. The rest pass the gates but
    /// trail far behind, and the app folds them under "weaker matches". On both evals (2026-10-07), 0.5 cut the list
    /// from 26.2 to 5.7 results per query and never folded an expected answer.
    public static func strongCount(_ hits: [SearchHit], ratio: Double = 0.5) -> Int {
        guard let top = hits.first?.score, top > 0 else { return hits.count }
        return hits.prefix { $0.score >= top * ratio }.count
    }

    /// Cosine similarity of `query` with every stored vector (all are L2-normalized): a matrix-vector product.
    private func score(_ query: [Float]) -> [Float] {
        let rows = rowFile.count
        var scores = [Float](repeating: 0, count: rows)
        guard let matrix, rows > 0 else { return scores }
        query.withUnsafeBufferPointer { query in
            scores.withUnsafeMutableBufferPointer { scores in
                #if canImport(Accelerate)
                var row = 0
                while row < rows {
                    let count = min(VectorStorage.blockRows, rows - row)
                    Vectors.floats(fromHalf: matrix.halves + row * Vectors.dimension, count: count * Vectors.dimension,
                                   to: matrix.block)
                    // (count × 768) · (768 × 1)
                    Vectors.scores(of: matrix.block, count: count, query: query.baseAddress!,
                                   into: scores.baseAddress! + row)
                    row += count
                }
                #else
                Vectors.scores(ofHalf: matrix.halves, count: rows, query: query.baseAddress!, into: scores.baseAddress!)
                #endif
            }
        }
        return scores
    }

    @inline(__always)
    private static func modalityIndex(_ modality: Modality) -> Int {
        switch modality {
        case .none: 0
        case .text: 1
        case .image: 2
        case .audio: 3
        }
    }

    /// Computes per-modality mean scores into a 4-element array indexed by `modalityIndex`, excluding non-finite rows
    /// and falling back to all finite rows when fewer than 2 rows are marked `setsScale == true`.
    private static func modalityMeanArray(_ scores: [Float], _ modality: [Modality],
                                          setsScale: [Bool]? = nil) -> (means: [Double], useAllForScale: Bool) {
        var finiteScaleCount = 0
        if let setsScale {
            for row in scores.indices where setsScale[row] && scores[row].isFinite {
                finiteScaleCount += 1
                if finiteScaleCount >= 2 { break }
            }
        }
        let useAllForScale = setsScale == nil || finiteScaleCount < 2

        var sums = [0.0, 0.0, 0.0, 0.0]
        var counts = [0, 0, 0, 0]
        var totalSum = 0.0
        var totalCount = 0
        for row in scores.indices where (useAllForScale || setsScale![row]) && scores[row].isFinite {
            let value = Double(scores[row])
            let idx = modalityIndex(modality[row])
            sums[idx] += value
            counts[idx] += 1
            totalSum += value
            totalCount += 1
        }
        let all = totalCount > 0 ? totalSum / Double(totalCount) : 0.0
        var means = [all, all, all, all]
        for idx in 0..<4 where counts[idx] >= 20 {
            means[idx] = sums[idx] / Double(counts[idx])
        }
        return (means, useAllForScale)
    }

    /// The z gate needs a corpus to stand out from, and a tiny one can't: with n scale-setting vectors the top z
    /// tops out near √(n−1) under the population deviation, so under 8 vectors a relevant match can't reach the
    /// default 2.0 at all (issue 151 on upstream: three files, cosine 0.73, z 1.41 → []; measured here: n ≤ 5 passes
    /// 0 of 3 relevant queries, n = 8 passes 3 of 3). A group that small admits by an absolute cosine floor instead
    /// — the same 0.600 the image layers call a weak match — and unrelated queries stay out (measured tops
    /// 0.48–0.55 on such corpora, adjacent-domain 0.59).
    static let smallCorpusVectors = 8
    static let smallCorpusFloor = 0.600

    /// This query's meaning scores: each vector's cosine similarity minus the average of its modality (text, image and
    /// audio vectors can sit at slightly different levels for the same query), in standard deviations of all of them
    /// together. Within a modality that's the model's own order. Scaling each modality by its own deviation instead
    /// inflated the narrow ones and buried PDF pages under pictures (2026-10-08, on the three evals: 91 → 94 of 105
    /// queries with the right answer first).
    ///
    /// The scale (the averages and the deviation) comes from the vectors in `setsScale` (all by default): `search` leaves
    /// out the later pages of long files, which are scored on it but don't move it. A book's hundreds of pages pulled the
    /// text average down for every query, and documents rose over screenshots everywhere (2026-10-09, the testbed's long
    /// files finished: real eval 24 → 22 of 26 first; 24 with the scale kept).
    static func meaning(_ scores: [Float], _ modality: [Modality], setsScale: [Bool]? = nil) -> [Double] {
        let count = scores.count
        guard count > 0 else { return [] }
        let (means, useAllForScale) = modalityMeanArray(scores, modality, setsScale: setsScale)
        var out = [Double](repeating: -.infinity, count: count)
        var scaleCount = 0
        var sum = 0.0
        for row in 0..<count {
            let raw = scores[row]
            guard raw.isFinite else { continue }
            let centered = Double(raw) - means[modalityIndex(modality[row])]
            guard centered.isFinite else { continue }
            out[row] = centered
            if useAllForScale || setsScale![row] {
                scaleCount += 1
                sum += centered
            }
        }
        let mean = scaleCount > 0 ? sum / Double(scaleCount) : 0.0
        var squares = 0.0
        for row in 0..<count where (useAllForScale || setsScale![row]) && out[row].isFinite {
            let diff = out[row] - mean
            squares += diff * diff
        }
        let rawDeviation = scaleCount > 0 ? (squares / Double(scaleCount)).squareRoot() : 0.02
        let deviation = rawDeviation.isFinite ? Double.maximum(rawDeviation, 0.02) : 0.02
        for row in 0..<count where out[row].isFinite {
            let z = (out[row] - mean) / deviation
            out[row] = z.isFinite ? z : -.infinity
        }
        return out
    }

    /// The average score of each modality for this query. Small groups (< 20 vectors) take the average of all.
    static func modalityMeans(_ scores: [Float], _ modality: [Modality], setsScale: [Bool]? = nil) -> [Modality: Double] {
        let (means, _) = modalityMeanArray(scores, modality, setsScale: setsScale)
        var out: [Modality: Double] = [:]
        for m in Modality.allCases { out[m] = means[modalityIndex(m)] }
        return out
    }

    /// The text of a page, a document's passage or a screenshot's OCR, as it's written: the preview shows the part of a
    /// document that matched.
    public func text(ofSegment id: Int64) throws -> String? {
        var text: String?
        try store.db.query("SELECT coalesce(original, body) FROM fts WHERE rowid = ?", [.int(id)]) { text = $0.text(0) }
        return text
    }

    /// Grammar stopwords shared by main and code search.
    private static let baseStopwords: Set<String> = [
        "a", "an", "the", "of", "in", "on", "at", "to", "for", "with", "and", "or", "my", "me", "that", "this",
        "these", "those", "from", "about", "where", "what", "which", "who", "when", "is", "was", "are", "were", "be",
        "it", "its", "some", "any",
        // Bengali and Arabic (normalized, as `terms` sees them)
        "এবং", "ও", "এই", "সেই", "একটি", "আমার", "থেকে", "জন্য", "সাথে", "মধ্যে", "কোথায়", "কোন", "কী", "কি", "যে",
        "في", "من", "على", "الى", "عن", "مع", "هذا", "هذه", "ذلك", "التي", "الذي", "اين", "ما",
    ]

    /// Media/kind words dropped in the main index (they describe what kind of file to look for, not its text), but kept
    /// in code search where "pdf", "image", "file", "video", "find", and "show" are real identifiers and concepts.
    private static let mediaStopwords: Set<String> = [
        "find", "show", "file", "files", "photo", "photos", "picture", "image", "images",
        "screenshot", "screenshots", "video", "videos", "pdf", "document", "documents", "recording",
        "ছবি", "স্ক্রিনশট", "ভিডিও", "ফাইল", "পিডিএফ",
        "صورة", "صور", "لقطة", "شاشة", "فيديو", "ملف", "مستند",
    ]

    /// (The Windows and Linux app's previews keep the same list in shell/ui/results.js.)
    static let stopwords: Set<String> = baseStopwords.union(mediaStopwords)
    static let codeStopwords: Set<String> = baseStopwords

    /// The content words of a query, normalized as keyword search keeps its text (`SearchText`). Kind words
    /// ("screenshot", "video") and stopwords are dropped: they describe what to look for, not what's in it. Words of
    /// two letters or more count; a Bengali letter with its vowel sign ("মা") is two.
    public static func terms(_ text: String) -> [String] {
        terms(text, isCode: false)
    }

    static func terms(_ text: String, isCode: Bool) -> [String] {
        let stops = isCode ? codeStopwords : stopwords
        var seen = Set<String>()
        return SearchText.normalized(text).lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { word in
                word.unicodeScalars.count >= 2
                    && SearchText.hasBaseScalar(word)
                    && !stops.contains(word)
                    && seen.insert(word).inserted
            }
    }

    /// FTS5 patterns for the query's words: quoted, and as prefixes for the last word while it's being typed and for
    /// words of languages that attach endings (`SearchText.inflects`). `search` makes a word that's in no file a
    /// prefix too.
    static func patterns(_ terms: [String], prefixLast: Bool) -> [String] {
        terms.enumerated().map { index, term in
            let prefix = (prefixLast && index == terms.count - 1) || SearchText.inflects(term)
            return "\"\(term)\"" + (prefix ? "*" : "")
        }
    }

    /// Whether keyword search finds `pattern` in any file.
    private func isIndexed(_ pattern: String) throws -> Bool {
        var found = false
        try store.db.query("SELECT 1 FROM fts WHERE fts MATCH ? LIMIT 1", [.text(pattern)]) { _ in found = true }
        return found
    }

    /// The query's words as an FTS5 OR-query.
    public static func ftsQuery(_ text: String, prefixLast: Bool = false) -> String? {
        let words = terms(text)
        guard !words.isEmpty else { return nil }
        return patterns(words, prefixLast: prefixLast).joined(separator: " OR ")
    }

    static let kindWords: [String: FileKind] = [
        "screenshot": .screenshot, "screenshots": .screenshot, "photo": .image, "photos": .image, "picture": .image,
        "pictures": .image, "image": .image, "images": .image, "pdf": .pdf, "pdfs": .pdf, "paper": .pdf,
        "papers": .pdf, "document": .doc, "documents": .doc, "note": .doc, "notes": .doc, "video": .video,
        "videos": .video, "clip": .video, "movie": .video, "audio": .audio, "song": .audio, "podcast": .audio,
        "voice": .audio, "sound": .audio,
        "স্ক্রিনশট": .screenshot, "ছবি": .image, "পিডিএফ": .pdf, "নোট": .doc, "ভিডিও": .video, "অডিও": .audio,
        "গান": .audio, "রেকর্ডিং": .audio,
        "لقطة": .screenshot, "صورة": .image, "صور": .image, "مستند": .doc, "ملاحظات": .doc, "فيديو": .video,
        "مقطع": .video, "صوت": .audio, "تسجيل": .audio, "اغنية": .audio,
    ]

    /// Kinds the query asks for ("…in a video", "screenshot of…", "ভিডিওতে"): a soft boost, not a filter. Bengali
    /// attaches case endings, so a Bengali kind word also counts at the start of a longer word.
    static func kindHints(_ text: String) -> Set<FileKind> {
        Set(SearchText.normalized(text).lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
            .compactMap { word in
                kindWords[word] ?? kindWords.first { key, _ in
                    SearchText.inflects(key) && key.unicodeScalars.count >= 3 && word.hasPrefix(key)
                }?.value
            })
    }
}
