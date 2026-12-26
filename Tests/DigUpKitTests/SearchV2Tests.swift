import Foundation
import Testing
@testable import DigUpKit

/// Tests for DigUp v2 search & vector capabilities: structured filters, inline query parsing, sort modes,
/// single-RPC facet counts, filter-only browse, paginated pathFilter, semantic neighbor search (`similar`),
/// FTS5 single-file flood & AND-first ranking, and Float16 64K LUT dot-product accuracy.
@Suite final class SearchV2Tests {
    let folder: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DigUpSearchV2Tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    deinit { try? FileManager.default.removeItem(at: folder) }

    private func makeStore(_ name: String, code: Bool = false) throws -> IndexStore {
        try IndexStore(directory: folder.appendingPathComponent(name),
                       file: code ? IndexStore.codeFile : IndexStore.mainFile)
    }

    private func unitVector(axis: Int, secondaryAxis: Int = 1, cosine: Float = 1.0) -> [Float] {
        var v = [Float](repeating: 0, count: Vectors.dimension)
        v[axis % Vectors.dimension] = cosine
        if abs(cosine) < 1.0 {
            v[secondaryAxis % Vectors.dimension] = max(0, 1 - cosine * cosine).squareRoot()
        }
        return v
    }

    // MARK: ParsedQuery & SearchFilter

    @Test func parsedQueryExtractsAllOperatorsAndPreservesPathsAndTimes() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let parsed = ParsedQuery.parse(
            #"budget ext:pdf,md -ext:tmp in:"Google Drive/2026" -in:archive kind:pdf,doc -kind:screenshot after:7d before:2026-12-01 larger:1mb smaller:50mb sort:newest"#,
            now: now
        )
        #expect(!parsed.isCode)
        #expect(parsed.text == "budget")
        #expect(parsed.filter.extensions == ["pdf", "md"])
        #expect(parsed.filter.excludedExtensions == ["tmp"])
        #expect(parsed.filter.folders == ["Google Drive/2026"])
        #expect(parsed.filter.excludedFolders == ["archive"])
        #expect(parsed.filter.kinds == [.pdf, .doc])
        #expect(parsed.filter.excludedKinds == [.screenshot])
        #expect(parsed.filter.modifiedAfter != nil)
        #expect(abs((parsed.filter.modifiedAfter ?? 0) - (now.timeIntervalSince1970 - 7 * 86_400)) < 1)
        #expect(parsed.filter.modifiedBefore != nil)
        #expect(parsed.filter.minSize == Int64(1_048_576))
        #expect(parsed.filter.maxSize == Int64(52_428_800))
        #expect(parsed.sort == .newest)

        // Size comparison & range syntax.
        let sized = ParsedQuery.parse("video size:>10mb size:<=2gb")
        #expect(sized.text == "video")
        #expect(sized.filter.minSize == Int64(10 * 1024 * 1024 + 1))
        #expect(sized.filter.maxSize == Int64(2 * 1024 * 1024 * 1024))

        let ranged = ParsedQuery.parse("size:500kb..5mb")
        #expect(ranged.text.isEmpty)
        #expect(ranged.filter.minSize == Int64(500 * 1024))
        #expect(ranged.filter.maxSize == Int64(5 * 1024 * 1024))

        // Code mode prefix & inline operators.
        let codeQ = ParsedQuery.parse("code: retry_with_backoff ext:swift sort:name")
        #expect(codeQ.isCode)
        #expect(codeQ.text == "retry_with_backoff")
        #expect(codeQ.filter.extensions == ["swift"])
        #expect(codeQ.sort == .name)

        // Preserves Windows drive letters, timestamps, URLs, contractions, and unknown key:val tokens.
        let preserved = ParsedQuery.parse(#"Sarah's photo at 9:41 on C:\Users\me\shot.png https://example.com TODO:fix"#)
        #expect(!preserved.isCode)
        #expect(preserved.filter.isEmpty)
        #expect(preserved.sort == nil)
        #expect(preserved.text == #"Sarah's photo at 9:41 on C:\Users\me\shot.png https://example.com TODO:fix"#)
    }

    @Test func searchFilterMatchesAndMergesCorrectly() {
        let a = SearchFilter(kinds: [.pdf, .doc], extensions: [".PDF"], folders: ["Downloads"],
                             modifiedAfter: 1000, minSize: 500)
        let b = SearchFilter(kinds: [.pdf, .image], excludedExtensions: ["tmp"], excludedFolders: ["archive"],
                             modifiedAfter: 2000, modifiedBefore: 5000, maxSize: 10_000)
        let merged = a.merged(with: b)
        #expect(merged.kinds == [.pdf])
        #expect(merged.extensions == ["pdf"])
        #expect(merged.excludedExtensions == ["tmp"])
        #expect(merged.modifiedAfter == 2000)
        #expect(merged.modifiedBefore == 5000)
        #expect(merged.minSize == 500)
        #expect(merged.maxSize == 10_000)

        #expect(merged.matches(path: "/Users/me/Downloads/2026/report.PDF", kind: .pdf, modified: 3000, size: 2000))
        #expect(!merged.matches(path: "/Users/me/MyDownloads/report.pdf", kind: .pdf, modified: 3000, size: 2000))
        #expect(!merged.matches(path: "/Users/me/Downloads/archive/report.pdf", kind: .pdf, modified: 3000, size: 2000))
        #expect(!merged.matches(path: "/Users/me/Downloads/report.pdf", kind: .pdf, modified: 5000, size: 2000)) // exclusive before
        #expect(!merged.matches(path: "/Users/me/Downloads/report.pdf", kind: .doc, modified: 3000, size: 2000))
        #expect(!merged.matches(path: "/Users/me/Downloads/report.pdf", kind: .pdf, modified: 3000, size: 100))
    }

    // MARK: Sort Modes, Facet Counts & Filter-Only Browse

    @Test func searchDetailedSupportsFiltersSortsFacetCountsAndBrowse() throws {
        let store = try makeStore("detailed")
        try store.db.transaction {
            func add(_ path: String, kind: FileKind, size: Int64, mtime: Double, text: String, state: String = "done") throws {
                let id = try store.insert(Candidate(path: path, kind: kind, size: size, mtime: mtime,
                                                    inode: UInt64(abs(path.hashValue)), device: 1))
                try store.addSegment(file: id, kind: kind == .pdf ? .page : .chunk, modality: .text, loc: 1, text: text)
                try store.finish(id, state: state)
            }
            try add("/work/Downloads/zeta_budget.pdf", kind: .pdf, size: 5000, mtime: 3000, text: "quarterly budget report")
            try add("/work/Downloads/alpha_budget.md", kind: .doc, size: 1000, mtime: 1000, text: "quarterly budget notes")
            try add("/work/Desktop/mid_budget.png", kind: .screenshot, size: 9000, mtime: 2000, text: "quarterly budget chart")
            try add("/work/Downloads/broken_report.pdf", kind: .pdf, size: 8000, mtime: 4000, text: "unrelated", state: "failed")
        }
        let searcher = try Searcher(store: store, loadVectors: false)

        // Single-RPC countsByKind reports all kinds even when filtering to `.pdf`.
        let pdfOnly = try searcher.searchDetailed("budget", queryVector: nil, filter: SearchFilter(kinds: [.pdf]))
        #expect(pdfOnly.hits.map(\.path) == ["/work/Downloads/zeta_budget.pdf"])
        #expect(pdfOnly.totalMatches == 1)
        #expect(pdfOnly.countsByKind[.pdf] == 1)
        #expect(pdfOnly.countsByKind[.doc] == 1)
        #expect(pdfOnly.countsByKind[.screenshot] == 1)

        // All non-relevance sort modes + strongCount == hits.count.
        let newest = try searcher.searchDetailed("budget", queryVector: nil, sort: .newest)
        #expect(newest.hits.map(\.path) == ["/work/Downloads/zeta_budget.pdf", "/work/Desktop/mid_budget.png", "/work/Downloads/alpha_budget.md"])
        #expect(newest.strongCount == 3)

        let oldest = try searcher.searchDetailed("budget", queryVector: nil, sort: .oldest)
        #expect(oldest.hits.map(\.path) == ["/work/Downloads/alpha_budget.md", "/work/Desktop/mid_budget.png", "/work/Downloads/zeta_budget.pdf"])

        let largest = try searcher.searchDetailed("budget", queryVector: nil, sort: .largest)
        #expect(largest.hits.map(\.path) == ["/work/Desktop/mid_budget.png", "/work/Downloads/zeta_budget.pdf", "/work/Downloads/alpha_budget.md"])

        let smallest = try searcher.searchDetailed("budget", queryVector: nil, sort: .smallest)
        #expect(smallest.hits.map(\.path) == ["/work/Downloads/alpha_budget.md", "/work/Downloads/zeta_budget.pdf", "/work/Desktop/mid_budget.png"])

        let byName = try searcher.searchDetailed("budget", queryVector: nil, sort: .name)
        #expect(byName.hits.map(\.path) == ["/work/Downloads/alpha_budget.md", "/work/Desktop/mid_budget.png", "/work/Downloads/zeta_budget.pdf"])

        // Inline operator narrowing (`in:Downloads ext:pdf`).
        let inline = try searcher.searchDetailed("budget in:Downloads ext:pdf", queryVector: nil)
        #expect(inline.hits.map(\.path) == ["/work/Downloads/zeta_budget.pdf"])
        #expect(inline.parsedQuery.text == "budget")

        // Filter-only browse: defaults `.relevance` -> `.newest`, excludes failed files.
        let browse = try searcher.searchDetailed("in:Downloads", queryVector: nil)
        #expect(browse.hits.map(\.path) == ["/work/Downloads/zeta_budget.pdf", "/work/Downloads/alpha_budget.md"])
        #expect(browse.strongCount == 2)
        #expect(browse.countsByKind[.pdf] == 1)
        #expect(browse.countsByKind[.doc] == 1)
    }

    @Test func pathFilterRunsInsidePaginatedLoopWithoutTruncatingLimit() throws {
        let store = try makeStore("pathfilter")
        try store.db.transaction {
            for idx in 1...10 {
                let prefix = idx <= 5 ? "/excluded" : "/allowed"
                let id = try store.insert(Candidate(path: "\(prefix)/file-\(idx).txt", kind: .doc, size: Int64(idx),
                                                    mtime: Double(100 - idx), inode: UInt64(idx), device: 1))
                try store.addSegment(file: id, kind: .chunk, modality: .text, loc: 1, text: "roadmap milestone")
            }
        }
        let searcher = try Searcher(store: store, loadVectors: false)
        // Top 5 by newest are in `/excluded`; asking for `limit: 3` with `pathFilter` must still return 3 `/allowed` hits.
        let resp = try searcher.searchDetailed("roadmap", queryVector: nil, sort: .newest, limit: 3) { path in
            path.hasPrefix("/allowed/")
        }
        #expect(resp.hits.count == 3)
        #expect(resp.hits.allSatisfy { $0.path.hasPrefix("/allowed/") })
        #expect(resp.totalMatches == 5)
    }

    // MARK: FTS5 Single-File Flood & Multi-Term AND-First

    @Test func ftsSingleFileFloodAndMultiTermAndFirstDoNotDropExactMatches() throws {
        let store = try makeStore("fts-flood")
        try store.db.transaction {
            // One giant 1,200-page PDF repeating "invoice" on every page.
            let hugeID = try store.insert(Candidate(path: "/docs/huge.pdf", kind: .pdf, size: 100, mtime: 1, inode: 1, device: 1))
            for page in 1...1200 {
                try store.addSegment(file: hugeID, kind: .page, modality: .text, loc: Double(page),
                                     text: "invoice invoice invoice page \(page)")
            }
            // 110 screenshots named "Screenshot 2026-..." (1-term filename matches with 3x BM25 weight).
            for idx in 0..<110 {
                let id = try store.insert(Candidate(path: "/shots/Screenshot 2026-\(idx).png", kind: .screenshot,
                                                    size: 10, mtime: 1, inode: UInt64(10 + idx), device: 1))
                try store.addSegment(file: id, kind: .ocr, modality: .none, text: "toolbar")
            }
            // One document containing ALL THREE query words ("invoice", "march", "2026").
            let exactID = try store.insert(Candidate(path: "/docs/march_receipt.txt", kind: .doc, size: 50, mtime: 2,
                                                     inode: 999, device: 1))
            try store.addSegment(file: exactID, kind: .chunk, modality: .text, loc: 1,
                                 text: "Client invoice for march 2026 paid in full")
        }
        let searcher = try Searcher(store: store, loadVectors: false)

        // Single-term query must not be starved by the 1,200-page PDF.
        let single = try searcher.search("invoice", queryVector: nil, limit: 10)
        #expect(Set(single.map(\.path)) == ["/docs/huge.pdf", "/docs/march_receipt.txt"])

        // Multi-term query must find the all-term match despite 110 higher-BM25 1-word filename matches.
        let multi = try searcher.search("invoice march 2026", queryVector: nil, limit: 10)
        #expect(multi.first?.path == "/docs/march_receipt.txt")
    }

    // MARK: Find Similar & Vector Extraction

    @Test func similarFindsSemanticNeighborsAndFallsBackFromVectorlessSegment() throws {
        let store = try makeStore("similar")
        let baseVec = unitVector(axis: 0, cosine: 1.0)
        let nearVec = unitVector(axis: 0, secondaryAxis: 1, cosine: 0.96)
        let docNearVec = unitVector(axis: 0, secondaryAxis: 2, cosine: 0.92)
        var ocrSegmentID: Int64 = 0

        try store.db.transaction {
            // 20 orthogonal background images so z-scores standardize cleanly.
            for idx in 0..<20 {
                let id = try store.insert(Candidate(path: "/bg/img-\(idx).jpg", kind: .image, size: 100, mtime: 1,
                                                    inode: UInt64(idx + 1), device: 1))
                try store.addSegment(file: id, kind: .image, modality: .image, vector: unitVector(axis: 10 + idx))
            }
            let srcID = try store.insert(Candidate(path: "/shots/source.png", kind: .screenshot, size: 200, mtime: 5,
                                                   inode: 100, device: 1))
            try store.addSegment(file: srcID, kind: .image, modality: .image, vector: baseVec)
            // Add a vectorless OCR segment on the source file to verify fallback to the file's image vector.
            try store.addSegment(file: srcID, kind: .ocr, modality: .none, text: "source screenshot text")
            try store.db.query("SELECT id FROM segments WHERE file = ? AND kind = 'ocr' LIMIT 1", [.int(srcID)]) { row in
                ocrSegmentID = row.int(0)
            }

            let nearID = try store.insert(Candidate(path: "/photos/near.jpg", kind: .image, size: 300, mtime: 10,
                                                    inode: 101, device: 1))
            try store.addSegment(file: nearID, kind: .image, modality: .image, vector: nearVec)

            let docID = try store.insert(Candidate(path: "/docs/related.pdf", kind: .pdf, size: 400, mtime: 15,
                                                   inode: 102, device: 1))
            try store.addSegment(file: docID, kind: .page, modality: .text, loc: 1, text: "related", vector: docNearVec)
        }

        // Start with vectors unloaded to verify `similar` auto-loads them without needing an encoder.
        let searcher = try Searcher(store: store, loadVectors: false)
        #expect(!searcher.vectorsLoaded)

        let byPath = try searcher.similar(toPath: "/shots/source.png")
        #expect(searcher.vectorsLoaded)
        #expect(byPath.source.path == "/shots/source.png")
        #expect(byPath.source.kind == .screenshot)
        #expect(byPath.response.hits.map(\.path) == ["/photos/near.jpg", "/docs/related.pdf"])
        #expect(!byPath.response.hits.contains { $0.path == "/shots/source.png" })
        #expect(byPath.response.countsByKind[.image] == 1)
        #expect(byPath.response.countsByKind[.pdf] == 1)

        // Passing the vectorless OCR segment ID falls back to the source file's image vector.
        let byOCRSeg = try searcher.similar(toPath: "/shots/source.png", segmentID: ocrSegmentID,
                                            filter: SearchFilter(kinds: [.pdf]))
        #expect(byOCRSeg.response.hits.map(\.path) == ["/docs/related.pdf"])
        #expect(byOCRSeg.response.countsByKind[.image] == 1)
        #expect(byOCRSeg.response.countsByKind[.pdf] == 1)

        // `vector(ofSegment:)` and `vectors(ofFile:)` return unit-norm vectors matching stored values.
        let fileVecs = try #require(try searcher.vectors(ofFile: "/shots/source.png"))
        #expect(fileVecs.vectors.count == 1)
        let segVec = try #require(try searcher.vector(ofSegment: fileVecs.segmentID))
        #expect(segVec.count == Vectors.dimension)
        #expect(abs(segVec[0] - 1.0) < 1e-3)
    }

    // MARK: Float16 64K LUT & Dot-Product Accuracy + Reload No-Op

    @Test func float16LUTConversionAndDotProductsMatchReference() throws {
        // Verify every single IEEE-754 binary16 bit pattern (all 65,536 values) converts bit-for-bit identically.
        let allHalves = (0..<65_536).map { Float16(bitPattern: UInt16($0)) }
        var converted = [Float](repeating: 0, count: 65_536)
        allHalves.withUnsafeBufferPointer { src in
            converted.withUnsafeMutableBufferPointer { dst in
                Vectors.floats(fromHalf: src.baseAddress!, count: 65_536, to: dst.baseAddress!)
            }
        }
        for bits in 0..<65_536 {
            let expected = Float(Float16(bitPattern: UInt16(bits)))
            let actual = converted[bits]
            if expected.isNaN {
                #expect(actual.isNaN, "NaN mismatch at bit pattern \(bits)")
            } else {
                #expect(actual.bitPattern == expected.bitPattern, "Bit mismatch at \(bits)")
            }
        }

        // Verify dot-product accuracy across both single-threaded (<2048) and multi-threaded (>=2048) row counts.
        let rowCount = 2_200
        let storage = try #require(VectorStorage(rows: rowCount))
        let query = FakeEmbedder.vector(for: "query-seed")
        var sampleExpected: [(Int, Double)] = []
        for row in 0..<rowCount {
            let vec = FakeEmbedder.vector(for: "row-\(row)")
            let halfData = Vectors.half(vec)
            halfData.copyBytes(to: UnsafeMutableRawBufferPointer(start: storage.halves + row * Vectors.dimension,
                                                                 count: Vectors.dimension * 2))
            if row == 0 || row == 17 || row == 1023 || row == 2047 || row == rowCount - 1 {
                var dot = 0.0
                for d in 0..<Vectors.dimension {
                    dot += Double(query[d]) * Double(Float(Float16(vec[d])))
                }
                sampleExpected.append((row, dot))
            }
        }
        var scores = [Float](repeating: 0, count: rowCount)
        query.withUnsafeBufferPointer { q in
            scores.withUnsafeMutableBufferPointer { s in
                #if canImport(Accelerate)
                Vectors.scores(ofHalf: storage.halves, count: rowCount, query: q.baseAddress!,
                               into: s.baseAddress!, stagingBlock: storage.block, stagingRows: storage.blockRows)
                #else
                Vectors.scores(ofHalf: storage.halves, count: rowCount, query: q.baseAddress!, into: s.baseAddress!)
                #endif
            }
        }
        for (row, expected) in sampleExpected {
            #expect(abs(Double(scores[row]) - expected) < 1e-4, "Dot product drift at row \(row)")
        }
    }

    @Test func reloadDetectsSameConnectionMutationsAndNoOpsWhenUnchanged() throws {
        let store = try makeStore("reload-ver")
        let searcher = try Searcher(store: store, loadVectors: true)
        #expect(searcher.vectorCount == 0)

        // Calling reload with no changes succeeds cleanly.
        try searcher.reload()
        #expect(searcher.vectorCount == 0)

        // Same-connection mutation increments total_changes() so reload picks up the new vector immediately.
        let id = try store.insert(Candidate(path: "/v/a.png", kind: .image, size: 10, mtime: 1, inode: 1, device: 1))
        try store.addSegment(file: id, kind: .image, modality: .image, vector: unitVector(axis: 0))
        try searcher.reload()
        #expect(searcher.vectorCount == 1)
    }

    @Test func naturalLanguageYearQueryDoesNotDemoteMeaningWeight() throws {
        // "photo from 2026" strips "photo" + "from" leaving `["2026"]`. Unlike a bare ID query ("2026"),
        // it must keep full meaning weight (1.0) rather than halving meaning to 0.5 and doubling word weight to 4.0.
        let store = try makeStore("year-lookup")
        let query = unitVector(axis: 0, cosine: 1.0)
        try store.db.transaction {
            for idx in 0..<25 {
                let id = try store.insert(Candidate(path: "/bg/p-\(idx).jpg", kind: .image, size: 10, mtime: 1,
                                                    inode: UInt64(idx + 1), device: 1))
                try store.addSegment(file: id, kind: .image, modality: .image, vector: unitVector(axis: 10 + idx))
            }
            // Semantic match: high z (~4.8) + kind hint (+1.0), no keyword "2026".
            let semID = try store.insert(Candidate(path: "/photos/sunset.jpg", kind: .image, size: 10, mtime: 1,
                                                   inode: 100, device: 1))
            try store.addSegment(file: semID, kind: .image, modality: .image, vector: query)
            // Pure keyword match on filename "2026" with orthogonal vector (z < 0).
            let kwID = try store.insert(Candidate(path: "/docs/notes_2026.txt", kind: .doc, size: 10, mtime: 1,
                                                  inode: 101, device: 1))
            try store.addSegment(file: kwID, kind: .chunk, modality: .text, loc: 1, text: "2026 log",
                                 vector: unitVector(axis: 50))
        }
        let searcher = try Searcher(store: store)
        // With full meaning weight (1.0) + image kind hint (+1.0), semantic photo (~5.9) beats 1-word doc (2.0).
        // Under the old bug (0.5 meaning + 4.0 words), sunset (~3.4) lost to notes_2026.txt (4.0)!
        let hits = try searcher.search("photo from 2026", queryVector: query)
        #expect(hits.first?.path == "/photos/sunset.jpg")
    }
}
