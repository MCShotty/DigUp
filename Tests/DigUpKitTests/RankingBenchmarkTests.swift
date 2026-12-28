import Foundation
import Testing
@testable import DigUpKit
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Deterministic, model-free offline CI ranking benchmarks covering all 11 quantitative ranking suites:
/// 1. BM25 + filename/folder affinity + same-segment & `NEAR` proximity + IDF
/// 2. Joint segment selection + OCR & `extra`-only snippet preservation
/// 3. Multi-segment top-3 corroboration + long-file EV calibration + `similar()` multi-vector isolation
/// 4. Robust median/MAD z-scoring, smooth `< 20` Empirical-Bayes modality ramp, and video/audio scale cap
/// 5. Negative / unanswerable queries verified via `EvalMetrics`
/// 6. Quoted phrases (preserving internal stopwords, enforced on semantic hits) + file-level exclusions
/// 7. Code definition strength boost (Swift + SQL `CREATE TABLE`) + impl-over-test tie-break
/// 8. CamelCase & alpha-digit FTS `extra` splitting with pristine `body`/`original`
/// 9. Arabic bidirectional orthography/prefix + unspaced CJK/Japanese/Thai grapheme bigram matching
/// 10. Bounded recency tie-break + `UsageStore` click/pin boost + MMR burst folding & opt-out
/// 11. Bounded `strongThreshold` fold-loss + `SearchReranker` hook + `EvalMetrics`/`EvalDiff` + v5->v6 migration
@Suite final class RankingBenchmarkTests {
    let folder: URL = {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("DigUpRankingBench-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    deinit { try? FileManager.default.removeItem(at: folder) }

    // MARK: - Deterministic 768-dim Subspace Vector Helpers

    /// Xorshift64 PRNG for deterministic, reproducible background noise across all platforms.
    private struct DeterministicRNG {
        var state: UInt64

        init(seed: UInt64) {
            self.state = seed == 0 ? 0x9E3779B97F4A7C15 : seed
        }

        mutating func nextUInt64() -> UInt64 {
            var x = state
            x ^= x << 13
            x ^= x >> 7
            x ^= x << 17
            state = x
            return x
        }

        /// Returns a deterministic Float uniformly distributed in `[-1, 1]`.
        mutating func nextSignedUnit() -> Float {
            let bits = nextUInt64() >> 40 // 24-bit mantissa precision
            return (Float(bits) / Float(1 << 23)) - 1.0
        }
    }

    // Orthogonal subspace layout over `Vectors.dimension` (768):
    // - 0..<64:    semantic topic axes
    // - 64..<96:   modality baseline offsets (text vs image vs audio)
    // - 96..<128:  burst / near-duplicate cluster axes
    // - 128..<768: seeded xorshift64 background noise
    private static let topicAxes = 0..<64
    private static let modalityAxes = 64..<96
    private static let burstAxes = 96..<128
    private static let noiseAxes = 128..<Vectors.dimension

    private static let textOffsetAxis = 64
    private static let imageOffsetAxis = 65
    private static let audioOffsetAxis = 66

    /// Constructs a deterministic, L2-normalized 768-dim vector composed of orthogonal topic,
    /// modality-offset, burst-cluster, and seeded background-noise subspaces before Float16 storage.
    private func subspaceVector(
        topics: [Int: Float] = [:],
        modalityOffset: [Int: Float] = [:],
        burst: [Int: Float] = [:],
        noise: Float = 0,
        seed: UInt64 = 1
    ) -> [Float] {
        var v = [Float](repeating: 0, count: Vectors.dimension)
        for (idx, weight) in topics where Self.topicAxes.contains(idx) {
            v[idx] += weight
        }
        for (idx, weight) in modalityOffset where Self.modalityAxes.contains(idx) {
            v[idx] += weight
        }
        for (idx, weight) in burst where Self.burstAxes.contains(idx) {
            v[idx] += weight
        }
        if noise > 0 {
            var rng = DeterministicRNG(seed: seed)
            let scale = noise / Float(Self.noiseAxes.count).squareRoot()
            for idx in Self.noiseAxes {
                v[idx] += rng.nextSignedUnit() * scale
            }
        }
        return Vectors.l2Normalized(v) ?? {
            var fallback = [Float](repeating: 0, count: Vectors.dimension)
            fallback[0] = 1
            return fallback
        }()
    }

    private func unitVector(axis: Int, secondaryAxis: Int = 1, cosine: Float = 1.0) -> [Float] {
        var v = [Float](repeating: 0, count: Vectors.dimension)
        v[axis % Vectors.dimension] = cosine
        if abs(cosine) < 1.0 {
            v[secondaryAxis % Vectors.dimension] = max(0, 1 - cosine * cosine).squareRoot()
        }
        return Vectors.l2Normalized(v) ?? v
    }

    private func rotatedBurstVector(
        base: [Float],
        orthogonalAxis: Int,
        angleRadians: Double
    ) -> [Float] {
        let c = Float(cos(angleRadians))
        let s = Float(sin(angleRadians))
        var v = base.map { $0 * c }
        v[orthogonalAxis] += s
        return Vectors.l2Normalized(v) ?? v
    }

    private func makeStore(_ name: String, code: Bool = false) throws -> IndexStore {
        try IndexStore(
            directory: folder.appendingPathComponent(name),
            file: code ? IndexStore.codeFile : IndexStore.mainFile
        )
    }

    /// Inserts background files with cosine cycle `[0.10, 0.15, 0.20, 0.25, 0.30]` against topic axis 0
    /// (exact median = `0.20`, exact MAD = `0.05`, `madSD = 0.07413`) so target z-scores are analytically known.
    private func addSpreadBackground(
        to store: IndexStore,
        count: Int = 40,
        kind: FileKind = .doc,
        segmentKind: SegmentKind = .chunk,
        modality: Modality = .text,
        prefix: String = "/bg/item",
        ext: String = "txt",
        text: String? = "ordinary background filing item",
        startInode: UInt64 = 10_000,
        mtime: Double = 1_700_000_000
    ) throws {
        let cosines: [Float] = [0.10, 0.15, 0.20, 0.25, 0.30]
        try store.db.transaction {
            for idx in 0..<count {
                let c = cosines[idx % cosines.count]
                let id = try store.insert(Candidate(
                    path: "\(prefix)-\(idx).\(ext)",
                    kind: kind,
                    size: 100,
                    mtime: mtime,
                    inode: startInode + UInt64(idx),
                    device: 1
                ))
                let vec = unitVector(axis: 0, secondaryAxis: 20 + (idx % 40), cosine: c)
                try store.addSegment(
                    file: id,
                    kind: segmentKind,
                    modality: modality,
                    loc: segmentKind == .image ? nil : 1,
                    text: segmentKind == .image ? nil : text,
                    vector: vec
                )
                try store.finish(id, state: "done")
            }
        }
    }

    private func makeOutcome(
        q: String,
        tag: String = "bench",
        isNegative: Bool = false,
        expectedCount: Int = 1,
        ranks: [Int],
        strongCount: Int,
        hitCount: Int,
        topPath: String? = nil,
        foldedTargets: Int = 0
    ) -> EvalQueryOutcome {
        EvalQueryOutcome(
            q: q,
            tag: tag,
            isNegative: isNegative,
            expectedCount: expectedCount,
            ranks: ranks,
            firstRank: ranks.first,
            strongCount: strongCount,
            hitCount: hitCount,
            topPath: topPath,
            topLoc: nil,
            ndcg5: isNegative ? 0.0 : EvalMetrics.ndcg(matchedRanks: ranks, expectedCount: expectedCount, k: 5),
            ndcg10: isNegative ? 0.0 : EvalMetrics.ndcg(matchedRanks: ranks, expectedCount: expectedCount, k: 10),
            multiR5: isNegative ? 0.0 : EvalMetrics.multiRecall(matchedRanks: ranks, expectedCount: expectedCount, k: 5),
            multiR10: isNegative ? 0.0 : EvalMetrics.multiRecall(matchedRanks: ranks, expectedCount: expectedCount, k: 10),
            foldedTargets: foldedTargets,
            latencyMs: 1.0
        )
    }

    // MARK: - Suite 1: BM25 + Filename/Folder Affinity + Same-Segment & NEAR Proximity

    @Test func suite1BM25AffinityProximityAndIDF() throws {
        let store = try makeStore("suite1")
        let filler = Array(repeating: "filler", count: 35).joined(separator: " ")

        try store.db.transaction {
            // A: filename + folder affinity, same segment, NEAR within 8 words.
            let idA = try store.insert(Candidate(
                path: "/work/march_planning/invoice_march.txt", kind: .doc, size: 120, mtime: 1000, inode: 1, device: 1
            ))
            try store.addSegment(file: idA, kind: .chunk, modality: .none, loc: 1,
                                 text: "Client invoice for march budget review")
            try store.finish(idA, state: "done")

            // C: same segment, far apart (> 8 words, no NEAR), no filename/folder affinity.
            let idC = try store.insert(Candidate(
                path: "/work/notes/misc_beta.txt", kind: .doc, size: 300, mtime: 1000, inode: 2, device: 1
            ))
            try store.addSegment(file: idC, kind: .chunk, modality: .none, loc: 1,
                                 text: "invoice \(filler) march")
            try store.finish(idC, state: "done")

            // B: split across separate segments (no same-segment, no NEAR), no filename/folder affinity.
            let idB = try store.insert(Candidate(
                path: "/work/notes/misc_alpha.txt", kind: .doc, size: 300, mtime: 1000, inode: 3, device: 1
            ))
            try store.addSegment(file: idB, kind: .chunk, modality: .none, loc: 1,
                                 text: "invoice \(filler)")
            try store.addSegment(file: idB, kind: .chunk, modality: .none, loc: 2,
                                 text: "march \(filler)")
            try store.finish(idB, state: "done")
        }

        let searcher = try Searcher(store: store, loadVectors: false)
        let hits = try searcher.search("invoice march", queryVector: nil, limit: 10)
        #expect(hits.map(\.path) == [
            "/work/march_planning/invoice_march.txt",
            "/work/notes/misc_beta.txt",
            "/work/notes/misc_alpha.txt",
        ])
        #expect(hits[0].score > hits[1].score)
        #expect(hits[1].score > hits[2].score)

        let report = EvalMetrics.evaluateOutcomes(
            [makeOutcome(
                q: "invoice march",
                tag: "lexical",
                ranks: [hits.firstIndex { $0.path == "/work/march_planning/invoice_march.txt" }.map { $0 + 1 } ?? 0].filter { $0 > 0 },
                strongCount: Searcher.strongCount(hits),
                hitCount: hits.count,
                topPath: hits.first?.path
            )],
            evalFile: "suite1",
            depth: 10,
            zGate: 2.0,
            wordWeight: Searcher.wordWeight,
            vectorSources: [:],
            embedTotalMs: 0
        )
        #expect(report.positive.rAt1 == 1.0)
        #expect(report.positive.ndcgAt5 == 1.0)
        #expect(report.positive.mrr == 1.0)

        // Rare IDF term must outrank repeated common term at identical coverage share (0.5).
        let idfStore = try makeStore("suite1-idf")
        try idfStore.db.transaction {
            for idx in 0..<20 {
                let id = try idfStore.insert(Candidate(
                    path: "/idf/bg-\(idx).txt", kind: .doc, size: 50, mtime: 1000, inode: UInt64(10 + idx), device: 1
                ))
                try idfStore.addSegment(file: id, kind: .chunk, modality: .none, loc: 1, text: "commonreport summary notes")
                try idfStore.finish(id, state: "done")
            }
            let commonID = try idfStore.insert(Candidate(
                path: "/idf/common_many.txt", kind: .doc, size: 50, mtime: 1000, inode: 100, device: 1
            ))
            try idfStore.addSegment(file: commonID, kind: .chunk, modality: .none, loc: 1,
                                    text: "commonreport commonreport commonreport commonreport commonreport")
            try idfStore.finish(commonID, state: "done")

            let rareID = try idfStore.insert(Candidate(
                path: "/idf/rare_once.txt", kind: .doc, size: 50, mtime: 1000, inode: 101, device: 1
            ))
            try idfStore.addSegment(file: rareID, kind: .chunk, modality: .none, loc: 1, text: "zephyrion")
            try idfStore.finish(rareID, state: "done")
        }
        let idfSearcher = try Searcher(store: idfStore, loadVectors: false)
        let idfHits = try idfSearcher.search("commonreport zephyrion", queryVector: nil, limit: 10)
        #expect(idfHits.first?.path == "/idf/rare_once.txt")
        let commonHit = try #require(idfHits.first { $0.path == "/idf/common_many.txt" })
        #expect(idfHits[0].score > commonHit.score)
    }

    // MARK: - Suite 2: Joint Segment Selection + OCR & Extra-Only Snippet Preservation

    @Test func suite2JointSegmentSelectionOCRAndExtraOnlySnippets() throws {
        let store = try makeStore("suite2")
        let queryVec = unitVector(axis: 0, cosine: 1.0)
        try addSpreadBackground(to: store, count: 40, kind: .doc, segmentKind: .chunk, modality: .text)

        var imageSegID: Int64 = 0
        try store.db.transaction {
            // PDF where page 1 has higher cosine (0.90) but page 2 (0.87, semZ - kwZ <= 0.75) holds exact keywords.
            let pdfID = try store.insert(Candidate(
                path: "/docs/manual.pdf", kind: .pdf, size: 500, mtime: 1_700_000_000, inode: 1, device: 1
            ))
            try store.addSegment(file: pdfID, kind: .page, modality: .text, loc: 1,
                                 text: "Overview and table of contents for the annual guide",
                                 vector: unitVector(axis: 0, secondaryAxis: 2, cosine: 0.90))
            try store.addSegment(file: pdfID, kind: .page, modality: .text, loc: 2,
                                 text: "Detailed calibration procedure K8X9Z verified",
                                 vector: unitVector(axis: 0, secondaryAxis: 3, cosine: 0.87))
            try store.finish(pdfID, state: "done")

            // Lookup test PDF where page 1 is cosine 0.95 and page 2 is weak semantically (0.40) yet holds ID code.
            let lookupID = try store.insert(Candidate(
                path: "/docs/lookup.pdf", kind: .pdf, size: 500, mtime: 1_700_000_000, inode: 2, device: 1
            ))
            try store.addSegment(file: lookupID, kind: .page, modality: .text, loc: 1,
                                 text: "General summary chapter",
                                 vector: unitVector(axis: 0, secondaryAxis: 4, cosine: 0.95))
            try store.addSegment(file: lookupID, kind: .page, modality: .text, loc: 2,
                                 text: "Serial token ZX4918Q logged",
                                 vector: unitVector(axis: 0, secondaryAxis: 5, cosine: 0.40))
            try store.finish(lookupID, state: "done")

            // Screenshot with both .image vector segment and .ocr text containing CamelCase PaymentDeclined.
            let shotID = try store.insert(Candidate(
                path: "/shots/error.png", kind: .screenshot, size: 300, mtime: 1_700_000_000, inode: 3, device: 1
            ))
            try store.addSegment(file: shotID, kind: .image, modality: .image,
                                 vector: unitVector(axis: 0, secondaryAxis: 6, cosine: 0.92))
            try store.db.query("SELECT id FROM segments WHERE file = ? AND kind = 'image' LIMIT 1", [.int(shotID)]) {
                imageSegID = $0.int(0)
            }
            try store.addSegment(file: shotID, kind: .ocr, modality: .none,
                                 text: "Billing alert: PaymentDeclined code ER7741")
            try store.finish(shotID, state: "done")
        }

        let searcher = try Searcher(store: store)

        // Joint selection: non-lookup multi-term match picks page 2 with highlighted snippet.
        let joint = try searcher.search("calibration K8X9Z", queryVector: queryVec, limit: 10)
        let manualHit = try #require(joint.first { $0.path == "/docs/manual.pdf" })
        #expect(manualHit.loc == 2)
        #expect(manualHit.excerpt?.contains("«") == true)
        #expect(manualHit.excerpt?.contains("K8X9Z") == true)

        // Exact ID lookup always jumps to page 2 despite page 1 having far higher cosine.
        let lookupHits = try searcher.search("ZX4918Q", queryVector: queryVec, limit: 10)
        let lookupHit = try #require(lookupHits.first { $0.path == "/docs/lookup.pdf" })
        #expect(lookupHit.loc == 2)
        #expect(lookupHit.excerpt?.contains("«ZX4918Q»") == true)

        // Screenshot preserves `.image` segmentID while surfacing highlighted OCR snippet.
        let exactShot = try searcher.search("PaymentDeclined", queryVector: queryVec, limit: 10)
        let shotExactHit = try #require(exactShot.first { $0.path == "/shots/error.png" })
        #expect(shotExactHit.segment == .image)
        #expect(shotExactHit.segmentID == imageSegID)
        #expect(shotExactHit.excerpt?.contains("«PaymentDeclined»") == true)

        // CamelCase `extra`-only query `"payment"` auto-prefixes in `{name body}` and highlights `«PaymentDeclined»`
        // without leaking synthetic lowercase `extra` tokens.
        let extraShot = try searcher.search("payment", queryVector: queryVec, limit: 10)
        let shotExtraHit = try #require(extraShot.first { $0.path == "/shots/error.png" })
        #expect(shotExtraHit.segment == .image)
        #expect(shotExtraHit.segmentID == imageSegID)
        #expect(shotExtraHit.excerpt?.contains("«PaymentDeclined»") == true)
        #expect(shotExtraHit.excerpt?.contains("payment declined") == false)
    }

    // MARK: - Suite 3: Multi-Segment Corroboration + Long-File EV Calibration + `similar()` Isolation

    @Test func suite3CorroborationEVCalibrationAndSimilarIsolation() throws {
        let store = try makeStore("suite3")
        let queryVec = unitVector(axis: 0, cosine: 1.0)
        let fixedMtime = 1_700_000_000.0
        try addSpreadBackground(to: store, count: 30, mtime: fixedMtime)

        try store.db.transaction {
            // Corroborated 3-chunk doc: all chunks cosine 0.78 -> max top-3 corroboration (+0.60), zero EV penalty.
            let corrobID = try store.insert(Candidate(
                path: "/docs/corroborated.txt", kind: .doc, size: 1000, mtime: fixedMtime, inode: 1, device: 1
            ))
            for chunk in 1...3 {
                try store.addSegment(
                    file: corrobID, kind: .chunk, modality: .text, loc: Double(chunk),
                    text: "neutral chapter \(chunk)",
                    vector: unitVector(axis: 0, secondaryAxis: 2 + chunk, cosine: 0.78)
                )
            }
            try store.finish(corrobID, state: "done")

            // 200-segment log: 1 lucky chunk at 0.81 (higher raw top-1 z), 199 background chunks cycling 0.10..0.25.
            let logID = try store.insert(Candidate(
                path: "/docs/huge_log.txt", kind: .doc, size: 200_000, mtime: fixedMtime, inode: 2, device: 1
            ))
            let lowCycle: [Float] = [0.10, 0.15, 0.20, 0.25]
            for chunk in 1...200 {
                let c: Float = (chunk == 5) ? 0.81 : lowCycle[chunk % lowCycle.count]
                try store.addSegment(
                    file: logID, kind: .chunk, modality: .text, loc: Double(chunk),
                    text: "log line \(chunk)",
                    vector: unitVector(axis: 0, secondaryAxis: 10 + (chunk % 50), cosine: c)
                )
            }
            try store.finish(logID, state: "done")
        }

        let searcher = try Searcher(store: store)
        let hits = try searcher.search("unrelated semantic query", queryVector: queryVec, limit: 10)
        #expect(hits.count >= 2)
        #expect(hits[0].path == "/docs/corroborated.txt")
        #expect(hits[1].path == "/docs/huge_log.txt")
        // Raw top-1 z stays intact on `SearchHit.z` (huge_log's lucky chunk has higher raw z than corroborated).
        let corrobZ = try #require(hits[0].z)
        let logZ = try #require(hits[1].z)
        #expect(logZ > corrobZ)
        #expect(hits[0].score > hits[1].score)

        // `similar()` multi-vector isolation: per-query `passBest` must never merge z2/z3 across orthogonal source vectors.
        let simStore = try makeStore("suite3-similar")
        try simStore.db.transaction {
            let cosines: [Float] = [0.10, 0.15, 0.20, 0.25, 0.30]
            for idx in 0..<30 {
                let c = cosines[idx % cosines.count]
                let id = try simStore.insert(Candidate(
                    path: "/sim/bg-\(idx).txt", kind: .doc, size: 50, mtime: fixedMtime,
                    inode: UInt64(100 + idx), device: 1
                ))
                var vec = [Float](repeating: 0, count: Vectors.dimension)
                vec[0] = c
                vec[1] = c
                vec[2] = c
                vec[20 + (idx % 40)] = max(0, 1 - 3 * c * c).squareRoot()
                try simStore.addSegment(file: id, kind: .chunk, modality: .text, loc: 1,
                                        text: "bg \(idx)", vector: Vectors.l2Normalized(vec))
                try simStore.finish(id, state: "done")
            }

            // Source file with 3 orthogonal vectors on axes 0, 1, 2.
            let srcID = try simStore.insert(Candidate(
                path: "/sim/source.txt", kind: .doc, size: 100, mtime: fixedMtime, inode: 1, device: 1
            ))
            for axis in 0..<3 {
                try simStore.addSegment(file: srcID, kind: .chunk, modality: .text, loc: Double(axis + 1),
                                        text: "src \(axis)", vector: unitVector(axis: axis, cosine: 1.0))
            }
            try simStore.finish(srcID, state: "done")

            // Doc X matches each of axes 0, 1, 2 once at cosine 0.80 -> zero corroboration within any single pass.
            let xID = try simStore.insert(Candidate(
                path: "/sim/doc_x.txt", kind: .doc, size: 100, mtime: fixedMtime, inode: 2, device: 1
            ))
            for axis in 0..<3 {
                try simStore.addSegment(file: xID, kind: .chunk, modality: .text, loc: Double(axis + 1),
                                        text: "x \(axis)",
                                        vector: unitVector(axis: axis, secondaryAxis: 10 + axis, cosine: 0.80))
            }
            try simStore.finish(xID, state: "done")

            // Doc Y matches axis 0 once at cosine 0.82 -> must beat Doc X because Doc X gets no cross-axis corroboration.
            let yID = try simStore.insert(Candidate(
                path: "/sim/doc_y.txt", kind: .doc, size: 100, mtime: fixedMtime, inode: 3, device: 1
            ))
            try simStore.addSegment(file: yID, kind: .chunk, modality: .text, loc: 1, text: "y 0",
                                    vector: unitVector(axis: 0, secondaryAxis: 15, cosine: 0.82))
            try simStore.finish(yID, state: "done")
        }

        let simSearcher = try Searcher(store: simStore)
        let simResult = try simSearcher.similar(toPath: "/sim/source.txt", limit: 10)
        #expect(simResult.response.hits.count >= 2)
        #expect(simResult.response.hits[0].path == "/sim/doc_y.txt")
        #expect(simResult.response.hits[1].path == "/sim/doc_x.txt")
    }

    // MARK: - Suite 4: Robust Median/MAD, Smooth EB Modality Ramp, and Video/Audio Scale Cap

    @Test func suite4MedianMADClusterResilienceEBRampAndScaleCap() throws {
        // 4a. 40% topic cluster contamination: median/MAD stays tight and keeps the genuine outlier well above zGate.
        var contaminated: [Float] = []
        contaminated.reserveCapacity(101)
        for i in 0..<60 {
            contaminated.append(0.20 + 0.10 * Float(i) / 59.0)
        }
        for i in 0..<40 {
            contaminated.append(0.72 + 0.06 * Float(i) / 39.0)
        }
        contaminated.append(0.88) // outlier target at index 100
        let mods = [Modality](repeating: .text, count: contaminated.count)
        let robustZ = Searcher.meaning(contaminated, mods)
        #expect(robustZ[100].isFinite && robustZ[100] > 5.0)
        #expect(robustZ[30] < 0.5)

        // Zero-MAD fallback on degenerate corpus (25 identical scores + 1 outlier -> exact z = sqrt(25) = 5.0).
        let degenerate = [Float](repeating: 0.50, count: 25) + [0.90]
        let degZ = Searcher.meaning(degenerate, [Modality](repeating: .text, count: 26))
        let allDegFinite = degZ.allSatisfy(\.isFinite)
        #expect(allDegFinite)
        #expect(abs(degZ[25] - 5.0) < 1e-3)
        #expect(degZ[0] < 0)

        // 4b. Smooth `< 20` Empirical-Bayes modality ramp (no cliff between 19 -> 20; small image set not crushed).
        let textBase: [Float] = (0..<100).map { 0.40 + 0.20 * Float($0) / 99.0 }
        let textMods = [Modality](repeating: .text, count: textBase.count)
        var imageMeans: [Double] = []
        for n in 1...21 {
            let scores = textBase + [Float](repeating: 0.15, count: n)
            let m = textMods + [Modality](repeating: .image, count: n)
            let mean = try #require(Searcher.modalityMeans(scores, m)[.image])
            imageMeans.append(mean)
        }
        for idx in 1..<20 {
            #expect(imageMeans[idx] <= imageMeans[idx - 1] + 1e-9)
        }
        // Smooth transition 19 -> 20 (exact step ~= 0.0175, far below any cliff).
        #expect(abs(imageMeans[18] - imageMeans[19]) < 0.03)
        // Exact modality mean reached and frozen at n >= 20.
        #expect(abs(imageMeans[19] - 0.15) < 1e-4)
        #expect(abs(imageMeans[20] - imageMeans[19]) < 1e-9)

        // Target image at 0.45 (+0.30 above image baseline 0.15, yet below text mean 0.50) beats text at 0.45 when n=15.
        let mixedScores = textBase + [Float](repeating: 0.15, count: 14) + [0.45, 0.45]
        let mixedMods = textMods + [Modality](repeating: .image, count: 15) + [.text]
        let mixedZ = Searcher.meaning(mixedScores, mixedMods)
        #expect(mixedZ[mixedScores.count - 2] > mixedZ[mixedScores.count - 1])

        // 4c. Video/audio `rowSetsScale` cap: 1,000 high-scoring frames must not shift image median past target photo.
        let capStore = try makeStore("suite4-cap")
        let queryVec = subspaceVector(topics: [0: 1.0])
        let cosines: [Float] = [0.15, 0.175, 0.20, 0.225, 0.25]
        try capStore.db.transaction {
            for idx in 0..<40 {
                let id = try capStore.insert(Candidate(
                    path: "/cap/photo-\(idx).jpg", kind: .image, size: 100, mtime: 1_700_000_000,
                    inode: UInt64(10 + idx), device: 1
                ))
                let c = cosines[idx % cosines.count]
                let vec = subspaceVector(
                    topics: [0: c, 10 + (idx % 20): max(0, 1 - c * c - 0.01).squareRoot()],
                    modalityOffset: [Self.imageOffsetAxis: 0.10]
                )
                try capStore.addSegment(file: id, kind: .image, modality: .image, vector: vec)
                try capStore.finish(id, state: "done")
            }
            for idx in 0..<30 {
                let id = try capStore.insert(Candidate(
                    path: "/cap/audio-\(idx).mp3", kind: .audio, size: 100, mtime: 1_700_000_000,
                    inode: UInt64(100 + idx), device: 1
                ))
                let c = cosines[idx % cosines.count]
                let vec = subspaceVector(
                    topics: [0: c, 30 + (idx % 20): max(0, 1 - c * c - 0.01).squareRoot()],
                    modalityOffset: [Self.audioOffsetAxis: 0.10]
                )
                try capStore.addSegment(file: id, kind: .audio, modality: .audio, loc: 0, vector: vec)
                try capStore.finish(id, state: "done")
            }

            // One video with 1,000 high-cosine `.frame` segments (capped at 20 scale-setting rows).
            let videoID = try capStore.insert(Candidate(
                path: "/cap/long.mp4", kind: .video, size: 50_000, mtime: 1_700_000_000, inode: 500, device: 1
            ))
            let highFrameVec = unitVector(axis: 0, secondaryAxis: 2, cosine: 0.85)
            for frame in 0..<1000 {
                try capStore.addSegment(file: videoID, kind: .frame, modality: .image,
                                        loc: Double(frame), vector: highFrameVec)
            }
            try capStore.finish(videoID, state: "done")

            // One long audio file with 100 high-cosine `.audio` segments (capped at 15 scale-setting rows).
            let longAudioID = try capStore.insert(Candidate(
                path: "/cap/podcast.mp3", kind: .audio, size: 50_000, mtime: 1_700_000_000, inode: 501, device: 1
            ))
            let highAudioVec = unitVector(axis: 0, secondaryAxis: 3, cosine: 0.80)
            for seg in 0..<100 {
                try capStore.addSegment(file: longAudioID, kind: .audio, modality: .audio,
                                        loc: Double(seg * 25), vector: highAudioVec)
            }
            try capStore.finish(longAudioID, state: "done")

            // Target image (0.55) and target audio (0.55) remain well above median despite 1,000 frames / 100 audio segs.
            let targetImgID = try capStore.insert(Candidate(
                path: "/cap/target_photo.jpg", kind: .image, size: 100, mtime: 1_700_000_000, inode: 600, device: 1
            ))
            try capStore.addSegment(file: targetImgID, kind: .image, modality: .image,
                                    vector: unitVector(axis: 0, secondaryAxis: 4, cosine: 0.55))
            try capStore.finish(targetImgID, state: "done")

            let targetAudID = try capStore.insert(Candidate(
                path: "/cap/target_clip.mp3", kind: .audio, size: 100, mtime: 1_700_000_000, inode: 601, device: 1
            ))
            try capStore.addSegment(file: targetAudID, kind: .audio, modality: .audio, loc: 0,
                                    vector: unitVector(axis: 0, secondaryAxis: 5, cosine: 0.55))
            try capStore.finish(targetAudID, state: "done")
        }

        let capSearcher = try Searcher(store: capStore)
        let capHits = try capSearcher.search("unrelated query", queryVector: queryVec, limit: 20)
        let hasTargetPhoto = capHits.contains { $0.path == "/cap/target_photo.jpg" }
        let hasTargetClip = capHits.contains { $0.path == "/cap/target_clip.mp3" }
        #expect(hasTargetPhoto)
        #expect(hasTargetClip)
    }

    // MARK: - Suite 5: Negative / Unanswerable Queries via EvalMetrics

    @Test func suite5NegativeQueriesHaveZeroFalsePositives() throws {
        let store = try makeStore("suite5")
        try store.db.transaction {
            for idx in 0..<30 {
                let id = try store.insert(Candidate(
                    path: "/neg/doc-\(idx).txt", kind: .doc, size: 100, mtime: 1_700_000_000,
                    inode: UInt64(idx + 1), device: 1
                ))
                let vec = subspaceVector(
                    topics: [idx % 10: 0.9, (idx + 1) % 10: 0.3],
                    modalityOffset: [Self.textOffsetAxis: 0.05]
                )
                try store.addSegment(file: id, kind: .chunk, modality: .text, loc: 1,
                                     text: "grocery shopping list hiking trip mountain cabin notes",
                                     vector: vec)
                try store.finish(id, state: "done")
            }
        }

        let searcher = try Searcher(store: store)
        let negatives: [(String, [Float]?)] = [
            ("quantum entanglement laboratory", nil),
            ("orthodontic braces insurance claim", nil),
            ("blockchain solidity smart contract", nil),
            ("mortgage refinancing agreement", nil),
            ("volcano eruption evacuation notice", subspaceVector(topics: [50: 1.0])),
            ("kubernetes helm ingress config", subspaceVector(topics: [51: 1.0])),
            ("bicycle derailleur adjustment", subspaceVector(topics: [52: 1.0])),
            ("annual tax form 1040", subspaceVector(topics: [53: 1.0])),
        ]

        var outcomes: [EvalQueryOutcome] = []
        for (q, vec) in negatives {
            let resp = try searcher.searchDetailed(q, queryVector: vec, limit: 10)
            outcomes.append(makeOutcome(
                q: q,
                tag: "negative",
                isNegative: true,
                expectedCount: 0,
                ranks: [],
                strongCount: resp.strongCount,
                hitCount: resp.hits.count,
                topPath: resp.hits.first?.path
            ))
        }

        let report = EvalMetrics.evaluateOutcomes(
            outcomes,
            evalFile: "suite5",
            depth: 10,
            zGate: 2.0,
            wordWeight: Searcher.wordWeight,
            vectorSources: [:],
            embedTotalMs: 0
        )
        let neg = try #require(report.negative)
        #expect(neg.count == 8)
        #expect(neg.fpr == 0.0)
        #expect(neg.strongFpr == 0.0)
        #expect(neg.zeroResultAcc == 1.0)
        #expect(neg.avgFpHits == 0.0)
    }

    // MARK: - Suite 6: Quoted Phrases & File-Level Exclusions

    @Test func suite6QuotedPhrasesAndFileLevelExclusions() throws {
        let store = try makeStore("suite6")
        let queryVec = unitVector(axis: 0, cosine: 1.0)
        try addSpreadBackground(to: store, count: 40)

        try store.db.transaction {
            let exactID = try store.insert(Candidate(
                path: "/p/exact.txt", kind: .doc, size: 100, mtime: 1_700_000_000, inode: 1, device: 1
            ))
            try store.addSegment(file: exactID, kind: .chunk, modality: .text, loc: 1,
                                 text: "Worker crashed with out of memory error during export",
                                 vector: unitVector(axis: 0, secondaryAxis: 2, cosine: 0.70))
            try store.finish(exactID, state: "done")

            let reorderedID = try store.insert(Candidate(
                path: "/p/reordered.txt", kind: .doc, size: 100, mtime: 1_700_000_000, inode: 2, device: 1
            ))
            try store.addSegment(file: reorderedID, kind: .chunk, modality: .text, loc: 1,
                                 text: "memory ran low while figuring out the cause of crash",
                                 vector: unitVector(axis: 0, secondaryAxis: 3, cosine: 0.92))
            try store.finish(reorderedID, state: "done")

            let separatedID = try store.insert(Candidate(
                path: "/p/separated.txt", kind: .doc, size: 100, mtime: 1_700_000_000, inode: 3, device: 1
            ))
            try store.addSegment(file: separatedID, kind: .chunk, modality: .text, loc: 1,
                                 text: "out alpha beta of gamma delta memory",
                                 vector: unitVector(axis: 0, secondaryAxis: 4, cosine: 0.95))
            try store.finish(separatedID, state: "done")
        }

        let searcher = try Searcher(store: store)
        let phraseResp = try searcher.searchDetailed("\"out of memory\"", queryVector: queryVec, limit: 10)
        #expect(phraseResp.parsedQuery.phrases == ["out of memory"])
        // Internal stopword `"of"` preserved and phrase enforced even over stronger semantic hits.
        #expect(phraseResp.hits.map(\.path) == ["/p/exact.txt"])

        // File-level `-word` and `-"excluded phrase"` subtract even strong semantic hits; exclusion-only browse works.
        let exclStore = try makeStore("suite6-excl")
        try addSpreadBackground(to: exclStore, count: 40)
        try exclStore.db.transaction {
            let keepID = try exclStore.insert(Candidate(
                path: "/e/keep.txt", kind: .doc, size: 100, mtime: 1_700_000_000, inode: 1, device: 1
            ))
            try exclStore.addSegment(file: keepID, kind: .chunk, modality: .text, loc: 1,
                                     text: "tokyo flight itinerary haneda terminal",
                                     vector: unitVector(axis: 0, secondaryAxis: 2, cosine: 0.75))
            try exclStore.finish(keepID, state: "done")

            let exclWordID = try exclStore.insert(Candidate(
                path: "/e/excl_word.txt", kind: .doc, size: 100, mtime: 1_700_000_000, inode: 2, device: 1
            ))
            try exclStore.addSegment(file: exclWordID, kind: .chunk, modality: .text, loc: 1,
                                     text: "tokyo flight itinerary kamakura daytrip",
                                     vector: unitVector(axis: 0, secondaryAxis: 3, cosine: 0.95))
            try exclStore.finish(exclWordID, state: "done")

            let exclPhraseID = try exclStore.insert(Candidate(
                path: "/e/excl_phrase.txt", kind: .doc, size: 100, mtime: 1_700_000_000, inode: 3, device: 1
            ))
            try exclStore.addSegment(file: exclPhraseID, kind: .chunk, modality: .text, loc: 1,
                                     text: "tokyo flight itinerary old version archived",
                                     vector: unitVector(axis: 0, secondaryAxis: 4, cosine: 0.98))
            try exclStore.finish(exclPhraseID, state: "done")
        }

        let exclSearcher = try Searcher(store: exclStore)
        let exclResp = try exclSearcher.searchDetailed(
            "tokyo flight -kamakura -\"old version\"",
            queryVector: queryVec,
            limit: 10
        )
        #expect(exclResp.parsedQuery.excludedTerms == ["kamakura"])
        #expect(exclResp.parsedQuery.excludedPhrases == ["old version"])
        #expect(exclResp.parsedQuery.hasExclusions)
        #expect(exclResp.hits.map(\.path) == ["/e/keep.txt"])

        // Exclusion-only filter browse omits excluded files while keeping matching ones.
        let browseResp = try exclSearcher.searchDetailed("-kamakura -\"old version\"", queryVector: nil, limit: 100)
        let browseHasKeep = browseResp.hits.contains { $0.path == "/e/keep.txt" }
        let browseHasExclWord = browseResp.hits.contains { $0.path == "/e/excl_word.txt" }
        let browseHasExclPhrase = browseResp.hits.contains { $0.path == "/e/excl_phrase.txt" }
        #expect(browseHasKeep)
        #expect(!browseHasExclWord)
        #expect(!browseHasExclPhrase)
        #expect(browseResp.strongCount == browseResp.hits.count)
    }

    // MARK: - Suite 7: Code Definition Boost & Impl-Over-Test Tie-Break

    @Test func suite7CodeDefinitionBoostAndImplOverTestTieBreak() throws {
        // Direct SQL definition guard checks.
        let sqlText = "CREATE TABLE IF NOT EXISTS public.user_sessions (\n    id INTEGER PRIMARY KEY\n);"
        #expect(CodeLookup.definition(of: "user_sessions", in: sqlText, first: 1)?.strength == 2)
        #expect(CodeLookup.definition(of: "public", in: "CREATE TABLE public.user_sessions (id INT);", first: 1) == nil)
        #expect(CodeLookup.isTestPath("/repo/Tests/AuthTests.swift"))
        #expect(!CodeLookup.isTestPath("/repo/Sources/latest.swift"))
        #expect(!CodeLookup.isTestPath("/repo/Sources/contest.py"))

        let store = try makeStore("suite7", code: true)
        try store.db.transaction {
            // Swift func definition vs repeated call sites.
            let defSwift = try store.insert(Candidate(
                path: "/repo/Sources/AuthService.swift", kind: .code, size: 100, mtime: 1000, inode: 1, device: 1
            ))
            try store.addSegment(file: defSwift, kind: .lines, modality: .none, loc: 1, locEnd: 5,
                                 text: "func refreshAccessToken() {\n    return\n}", isCode: true)
            try store.finish(defSwift, state: "done")

            let callerSwift = try store.insert(Candidate(
                path: "/repo/Sources/Caller.swift", kind: .code, size: 100, mtime: 1000, inode: 2, device: 1
            ))
            try store.addSegment(file: callerSwift, kind: .lines, modality: .none, loc: 1, locEnd: 5,
                                 text: "refreshAccessToken()\nrefreshAccessToken()\nrefreshAccessToken()", isCode: true)
            try store.finish(callerSwift, state: "done")

            // SQL CREATE TABLE definition vs repeated SELECT/DELETE references.
            let defSQL = try store.insert(Candidate(
                path: "/repo/db/schema.sql", kind: .code, size: 100, mtime: 1000, inode: 3, device: 1
            ))
            try store.addSegment(file: defSQL, kind: .lines, modality: .none, loc: 1, locEnd: 5,
                                 text: sqlText, isCode: true)
            try store.finish(defSQL, state: "done")

            let refSQL = try store.insert(Candidate(
                path: "/repo/db/queries.sql", kind: .code, size: 100, mtime: 1000, inode: 4, device: 1
            ))
            try store.addSegment(file: refSQL, kind: .lines, modality: .none, loc: 1, locEnd: 5,
                                 text: "SELECT * FROM user_sessions;\nDELETE FROM user_sessions;\nINSERT INTO user_sessions VALUES (1);",
                                 isCode: true)
            try store.finish(refSQL, state: "done")

            // Impl vs test with identical content.
            let implID = try store.insert(Candidate(
                path: "/repo/Sources/Auth.swift", kind: .code, size: 80, mtime: 1000, inode: 5, device: 1
            ))
            try store.addSegment(file: implID, kind: .lines, modality: .none, loc: 1, locEnd: 4,
                                 text: "// auth token helper\nlet tokenTTL = 300", isCode: true)
            try store.finish(implID, state: "done")

            let testID = try store.insert(Candidate(
                path: "/repo/Tests/AuthTests.swift", kind: .code, size: 80, mtime: 1000, inode: 6, device: 1
            ))
            try store.addSegment(file: testID, kind: .lines, modality: .none, loc: 1, locEnd: 4,
                                 text: "// auth token helper\nlet tokenTTL = 300", isCode: true)
            try store.finish(testID, state: "done")
        }

        let searcher = try Searcher(store: store, loadVectors: false)
        let swiftHits = try searcher.search("refreshAccessToken", queryVector: nil, limit: 10)
        #expect(swiftHits.first?.path == "/repo/Sources/AuthService.swift")
        let callerHit = try #require(swiftHits.first { $0.path == "/repo/Sources/Caller.swift" })
        #expect(swiftHits[0].score > callerHit.score)

        let sqlHits = try searcher.search("user_sessions", queryVector: nil, limit: 10)
        #expect(sqlHits.first?.path == "/repo/db/schema.sql")

        let implHits = try searcher.search("tokenTTL", queryVector: nil, limit: 10)
        #expect(implHits.map(\.path) == ["/repo/Sources/Auth.swift", "/repo/Tests/AuthTests.swift"])
        #expect(implHits[0].score - implHits[1].score >= 0.24)

        // When the query explicitly mentions "test", the test penalty is disabled and AuthTests.swift leads.
        let testIntentHits = try searcher.search("tokenTTL test", queryVector: nil, limit: 10)
        #expect(testIntentHits.first?.path == "/repo/Tests/AuthTests.swift")
    }

    // MARK: - Suite 8: CamelCase & Alpha-Digit FTS `extra` Splitting

    @Test func suite8CamelCaseAndAlphaDigitExtraSplitting() throws {
        // Use a code store so `"pdf"` is not dropped as a media stopword during `"pdf viewer"`.
        let store = try makeStore("suite8", code: true)
        try store.db.transaction {
            let pay = try store.insert(Candidate(path: "/s8/pay.txt", kind: .code, size: 50, mtime: 1, inode: 1, device: 1))
            try store.addSegment(file: pay, kind: .lines, modality: .none, loc: 1,
                                 text: "Customer saw PaymentDeclined at checkout.", isCode: true)
            let pdf = try store.insert(Candidate(path: "/s8/pdf.txt", kind: .code, size: 50, mtime: 1, inode: 2, device: 1))
            try store.addSegment(file: pdf, kind: .lines, modality: .none, loc: 1,
                                 text: "Open the document in PDFViewer right away.", isCode: true)
            let q3 = try store.insert(Candidate(path: "/s8/q3.txt", kind: .code, size: 50, mtime: 1, inode: 3, device: 1))
            try store.addSegment(file: q3, kind: .lines, modality: .none, loc: 1,
                                 text: "Review the Q3Report before Friday.", isCode: true)
            let grok = try store.insert(Candidate(path: "/s8/model.txt", kind: .code, size: 50, mtime: 1, inode: 4, device: 1))
            try store.addSegment(file: grok, kind: .lines, modality: .none, loc: 1,
                                 text: "Default model is Grok4 now.", isCode: true)
            let sun = try store.insert(Candidate(path: "/s8/sun.txt", kind: .code, size: 50, mtime: 1, inode: 5, device: 1))
            try store.addSegment(file: sun, kind: .lines, modality: .none, loc: 1,
                                 text: "We hiked on Sunday morning.", isCode: true)
        }

        let searcher = try Searcher(store: store, loadVectors: false)
        let payHits = try searcher.search("payment declined", queryVector: nil, limit: 10)
        #expect(payHits.map(\.path) == ["/s8/pay.txt"])
        #expect(payHits.first?.excerpt?.contains("«") == true)
        #expect(payHits.first?.excerpt?.contains("payment declined") == false)

        #expect(try searcher.search("pdf viewer", queryVector: nil, limit: 10).map(\.path) == ["/s8/pdf.txt"])
        #expect(try searcher.search("q3 report", queryVector: nil, limit: 10).map(\.path) == ["/s8/q3.txt"])
        #expect(try searcher.search("grok 4", queryVector: nil, limit: 10).map(\.path) == ["/s8/model.txt"])

        // `"day"` must never match inside lowercase `"Sunday"`.
        #expect(try searcher.search("day", queryVector: nil, limit: 10).isEmpty)

        // Verify `fts.body` and `fts.original` stay pristine (synthetic tokens live strictly in `extra`).
        var bodyText = ""
        var originalText: String?
        var extraText = ""
        try store.db.query("""
            SELECT fts.body, fts.original, fts.extra
            FROM fts JOIN segments s ON s.id = fts.rowid JOIN files f ON f.id = s.file
            WHERE f.path = '/s8/pay.txt' AND s.kind = 'lines'
            """) { row in
            bodyText = row.text(0) ?? ""
            originalText = row.text(1)
            extraText = row.text(2) ?? ""
        }
        #expect(bodyText == "Customer saw PaymentDeclined at checkout.")
        #expect(originalText == nil)
        #expect(extraText.contains("payment"))
        #expect(extraText.contains("declined"))
    }

    // MARK: - Suite 9: Arabic Bidirectional & Unspaced CJK/Japanese/Thai Grapheme Bigrams

    @Test func suite9ArabicAndUnspacedCJKJapaneseThaiBigrams() throws {
        let store = try makeStore("suite9")
        try store.db.transaction {
            let arAl = try store.insert(Candidate(path: "/ar/with_al.txt", kind: .doc, size: 50, mtime: 1, inode: 1, device: 1))
            try store.addSegment(file: arAl, kind: .chunk, modality: .none, loc: 1, text: "زرنا المكتبة العامة صباحا")
            let arHeh = try store.insert(Candidate(path: "/ar/with_heh.txt", kind: .doc, size: 50, mtime: 1, inode: 2, device: 1))
            try store.addSegment(file: arHeh, kind: .chunk, modality: .none, loc: 1, text: "قرأت كتابا في مكتبه الحي")
            let arYah = try store.insert(Candidate(path: "/ar/beach.txt", kind: .doc, size: 50, mtime: 1, inode: 3, device: 1))
            try store.addSegment(file: arYah, kind: .chunk, modality: .none, loc: 1, text: "نزهة على الشاطى وقت الغروب")
            let arOther = try store.insert(Candidate(path: "/ar/other.txt", kind: .doc, size: 50, mtime: 1, inode: 4, device: 1))
            try store.addSegment(file: arOther, kind: .chunk, modality: .none, loc: 1, text: "الطقس جميل اليوم في المدينة")

            let jaRamen = try store.insert(Candidate(path: "/ja/ramen.txt", kind: .doc, size: 50, mtime: 1, inode: 5, device: 1))
            try store.addSegment(file: jaRamen, kind: .chunk, modality: .none, loc: 1, text: "今日は渋谷で美味しいラーメンを食べました")
            let jaTokyo = try store.insert(Candidate(path: "/ja/tokyo.txt", kind: .doc, size: 50, mtime: 1, inode: 6, device: 1))
            try store.addSegment(file: jaTokyo, kind: .chunk, modality: .none, loc: 1, text: "週末に東京タワーの展望台へ行きました")
            let thBkk = try store.insert(Candidate(path: "/th/bkk.txt", kind: .doc, size: 50, mtime: 1, inode: 7, device: 1))
            try store.addSegment(file: thBkk, kind: .chunk, modality: .none, loc: 1, text: "วันนี้ไปเที่ยวกรุงเทพมหานครกับเพื่อน")
        }

        let searcher = try Searcher(store: store, loadVectors: false)

        // Bidirectional Arabic: ة↔ه, ى↔ي, and `ال` prefix stripping/matching.
        let fromBare = Set(try searcher.search("مكتبة", queryVector: nil, limit: 10).map(\.path))
        #expect(fromBare == ["/ar/with_al.txt", "/ar/with_heh.txt"])
        let fromDef = Set(try searcher.search("المكتبة", queryVector: nil, limit: 10).map(\.path))
        #expect(fromDef == ["/ar/with_al.txt", "/ar/with_heh.txt"])
        let fromYa = try searcher.search("الشاطي", queryVector: nil, limit: 10).map(\.path)
        #expect(fromYa == ["/ar/beach.txt"])

        // Unspaced Japanese & Thai grapheme bigrams (combining marks kept on base Character).
        let ramen = try searcher.search("ラーメン", queryVector: nil, limit: 10)
        #expect(ramen.map(\.path) == ["/ja/ramen.txt"])
        #expect(ramen.first?.excerpt?.contains("«ラーメン»") == true)

        let tokyo = try searcher.search("東京タワー", queryVector: nil, limit: 10)
        #expect(tokyo.map(\.path) == ["/ja/tokyo.txt"])
        #expect(tokyo.first?.excerpt?.contains("«東京タワー»") == true)

        let thaiWord = try searcher.search("เที่ยว", queryVector: nil, limit: 10)
        #expect(thaiWord.map(\.path) == ["/th/bkk.txt"])
        #expect(thaiWord.first?.excerpt?.contains("«เที่ยว»") == true)

        let thaiBigrams = SearchText.unspacedBigrams("เที่ยว")
        #expect(thaiBigrams.count == 3)
        let allTwoCharBigrams = thaiBigrams.allSatisfy { $0.count == 2 }
        #expect(allTwoCharBigrams)

        // Non-contiguous unspaced query must not match across unrelated characters.
        #expect(try searcher.search("東京食べ", queryVector: nil, limit: 10).isEmpty)
    }

    // MARK: - Suite 10: Bounded Recency Tie-Break + UsageStore + MMR Burst Folding

    @Test func suite10RecencyUsageStoreAndMMRFolding() throws {
        // 10a. Bounded recency acts as tie-break only (<= 0.12) and never overrides stronger semantic relevance.
        let now = Date()
        let nowTS = now.timeIntervalSince1970
        let oldTS = nowTS - 5.0 * 365.0 * 86_400.0
        let recStore = try makeStore("suite10-recency")
        let queryVec = unitVector(axis: 0, cosine: 1.0)
        try addSpreadBackground(to: recStore, count: 40, mtime: oldTS)
        try recStore.db.transaction {
            let newID = try recStore.insert(Candidate(
                path: "/r/new.txt", kind: .doc, size: 100, mtime: nowTS - 86_400, inode: 1, device: 1
            ))
            try recStore.addSegment(file: newID, kind: .chunk, modality: .text, loc: 1,
                                    text: "neutral", vector: unitVector(axis: 0, secondaryAxis: 2, cosine: 0.78))
            let oldID = try recStore.insert(Candidate(
                path: "/r/old.txt", kind: .doc, size: 100, mtime: oldTS, inode: 2, device: 1
            ))
            try recStore.addSegment(file: oldID, kind: .chunk, modality: .text, loc: 1,
                                    text: "neutral", vector: unitVector(axis: 0, secondaryAxis: 3, cosine: 0.78))
            let greatOldID = try recStore.insert(Candidate(
                path: "/r/great_old.txt", kind: .doc, size: 100, mtime: oldTS, inode: 3, device: 1
            ))
            try recStore.addSegment(file: greatOldID, kind: .chunk, modality: .text, loc: 1,
                                    text: "neutral", vector: unitVector(axis: 0, secondaryAxis: 4, cosine: 0.85))
        }
        let recSearcher = try Searcher(store: recStore)
        let recHits = try recSearcher.search("unrelated", queryVector: queryVec, limit: 10)
        #expect(recHits.prefix(3).map(\.path) == ["/r/great_old.txt", "/r/new.txt", "/r/old.txt"])
        #expect(recHits[1].score - recHits[2].score <= 0.12 + 1e-6)

        // 10b. UsageStore persistence, atomic reload, cap <= 0.35, corrupt tolerance, and Searcher clamping.
        let usageDir = folder.appendingPathComponent("usage-store")
        let usage = UsageStore(directory: usageDir)
        let targetPath = "/r/old.txt"
        for _ in 0..<50 {
            usage.recordOpen(path: targetPath, now: now)
        }
        usage.setPinned(path: targetPath, pinned: true, now: now)
        let boosts = usage.boosts(now: now)
        let key = UsageStore.canonicalKey(targetPath)
        #expect((boosts[key] ?? 0) <= UsageStore.maxTotalBoost)
        #expect(abs((boosts[key] ?? 0) - UsageStore.maxTotalBoost) < 1e-9)

        // Atomic reload into a fresh instance yields identical boosts.
        let reloadedUsage = UsageStore(directory: usageDir)
        #expect(reloadedUsage.boosts(now: now) == boosts)

        // Canonical key strips trailing slashes (and normalizes separators/case on Windows).
        #expect(UsageStore.canonicalKey("/r/old.txt///") == UsageStore.canonicalKey("/r/old.txt"))
        #if os(Windows)
        #expect(UsageStore.canonicalKey(#"C:\R\Old.txt\"#) == UsageStore.canonicalKey("c:/r/old.txt"))
        #endif

        // Corrupt JSON is tolerated cleanly.
        let corruptDir = folder.appendingPathComponent("usage-corrupt")
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        try Data("{not valid json".utf8).writeReplacing(corruptDir.appendingPathComponent(UsageStore.defaultFilename))
        #expect(UsageStore(directory: corruptDir).boosts(now: now).isEmpty)

        // Searcher applies boost and clamps oversized values to <= 0.35.
        let baseNoBoost = try recSearcher.search("unrelated", queryVector: queryVec, limit: 10)
        let baseOld = try #require(baseNoBoost.first { $0.path == "/r/old.txt" })
        let boosted = try recSearcher.search("unrelated", queryVector: queryVec, limit: 10,
                                             usageBoosts: [key: 10.0])
        let boostedOld = try #require(boosted.first { $0.path == "/r/old.txt" })
        #expect(boostedOld.score - baseOld.score <= 0.35 + 1e-6)
        #expect(boostedOld.score > baseOld.score)

        // 10c. MMR near-duplicate / burst folding (`cos >= 0.94` and `cos >= 0.90` within 300s).
        let mmrStore = try makeStore("suite10-mmr")
        let baseMtime = 1_700_000_000.0
        try addSpreadBackground(to: mmrStore, count: 40, kind: .image, segmentKind: .image,
                                modality: .image, prefix: "/photos/bg", ext: "jpg", text: nil, mtime: baseMtime)
        let burstBase = unitVector(axis: 0, secondaryAxis: 2, cosine: 0.90)
        try mmrStore.db.transaction {
            let b0 = try mmrStore.insert(Candidate(path: "/photos/burst_0.jpg", kind: .image, size: 100, mtime: baseMtime, inode: 1, device: 1))
            try mmrStore.addSegment(file: b0, kind: .image, modality: .image, vector: burstBase)
            let b1 = try mmrStore.insert(Candidate(path: "/photos/burst_1.jpg", kind: .image, size: 100, mtime: baseMtime, inode: 2, device: 1))
            try mmrStore.addSegment(file: b1, kind: .image, modality: .image,
                                    vector: rotatedBurstVector(base: burstBase, orthogonalAxis: 96, angleRadians: 0.12))
            let b2 = try mmrStore.insert(Candidate(path: "/photos/burst_2.jpg", kind: .image, size: 100, mtime: baseMtime, inode: 3, device: 1))
            try mmrStore.addSegment(file: b2, kind: .image, modality: .image,
                                    vector: rotatedBurstVector(base: burstBase, orthogonalAxis: 97, angleRadians: 0.17))
            let b3 = try mmrStore.insert(Candidate(path: "/photos/burst_3.jpg", kind: .image, size: 100, mtime: baseMtime, inode: 4, device: 1))
            try mmrStore.addSegment(file: b3, kind: .image, modality: .image,
                                    vector: rotatedBurstVector(base: burstBase, orthogonalAxis: 98, angleRadians: 0.22))
            // `cos(0.40) ~= 0.921` folds when |Δmtime| <= 300s, stays distinct when |Δmtime| > 300s.
            let nearTime = try mmrStore.insert(Candidate(path: "/photos/burst_near_time.jpg", kind: .image, size: 100, mtime: baseMtime + 60, inode: 5, device: 1))
            try mmrStore.addSegment(file: nearTime, kind: .image, modality: .image,
                                    vector: rotatedBurstVector(base: burstBase, orthogonalAxis: 99, angleRadians: 0.40))
            let distinct = try mmrStore.insert(Candidate(path: "/photos/distinct.jpg", kind: .image, size: 100, mtime: baseMtime, inode: 6, device: 1))
            try mmrStore.addSegment(file: distinct, kind: .image, modality: .image,
                                    vector: unitVector(axis: 0, secondaryAxis: 3, cosine: 0.85))
            let farTime = try mmrStore.insert(Candidate(path: "/photos/distinct_far_time.jpg", kind: .image, size: 100, mtime: baseMtime + 600, inode: 7, device: 1))
            try mmrStore.addSegment(file: farTime, kind: .image, modality: .image,
                                    vector: rotatedBurstVector(base: burstBase, orthogonalAxis: 100, angleRadians: 0.40))
        }

        let mmrSearcher = try Searcher(store: mmrStore)
        let folded = try mmrSearcher.searchDetailed("unrelated photo", queryVector: queryVec, limit: 3, foldDuplicates: true)
        #expect(folded.hits.map(\.path) == [
            "/photos/burst_0.jpg",
            "/photos/distinct.jpg",
            "/photos/distinct_far_time.jpg",
        ])
        #expect(folded.hits[0].duplicateCount == 4)
        #expect(Set(folded.hits[0].duplicatePaths) == [
            "/photos/burst_1.jpg",
            "/photos/burst_2.jpg",
            "/photos/burst_3.jpg",
            "/photos/burst_near_time.jpg",
        ])
        #expect(folded.totalMatches == 7)

        let raw = try mmrSearcher.searchDetailed("unrelated photo", queryVector: queryVec, limit: 3, foldDuplicates: false)
        #expect(raw.hits.map(\.path) == [
            "/photos/burst_0.jpg",
            "/photos/burst_1.jpg",
            "/photos/burst_2.jpg",
        ])
        #expect(raw.hits[0].duplicateCount == 0)
        #expect(raw.hits[0].duplicatePaths.isEmpty)
        #expect(raw.totalMatches == 7)
    }

    // MARK: - Suite 11: strongThreshold, Reranker Hook, EvalMetrics/EvalDiff & Schema v5->v6 Migration

    private struct PromotingReranker: SearchReranker {
        let boostFileID: Int64
        func rerank(query: String, isCode: Bool, candidates: [RerankCandidate]) throws -> [Int64: Double] {
            var out: [Int64: Double] = [:]
            for c in candidates { out[c.fileID] = (c.fileID == boostFileID) ? 10.0 : 0.0 }
            return out
        }
    }

    private struct ThrowingReranker: SearchReranker {
        func rerank(query: String, isCode: Bool, candidates: [RerankCandidate]) throws -> [Int64: Double] {
            throw Database.Failure(message: "simulated reranker failure")
        }
    }

    private struct NaNReranker: SearchReranker {
        func rerank(query: String, isCode: Bool, candidates: [RerankCandidate]) throws -> [Int64: Double] {
            var out: [Int64: Double] = [:]
            for (idx, c) in candidates.enumerated() {
                out[c.fileID] = idx.isMultiple(of: 2) ? .nan : .infinity
            }
            return out
        }
    }

    private struct UniformReranker: SearchReranker {
        func rerank(query: String, isCode: Bool, candidates: [RerankCandidate]) throws -> [Int64: Double] {
            Dictionary(uniqueKeysWithValues: candidates.map { ($0.fileID, 5.0) })
        }
    }

    @Test func suite11StrongThresholdRerankerEvalMetricsAndV5Migration() throws {
        // 11a. Bounded strongThreshold caps `top * ratio` at 4.0 while preserving smaller cutoffs.
        #expect(Searcher.strongThreshold(top: 12.0, ratio: 0.5) == 4.0)
        #expect(Searcher.strongThreshold(top: 6.0, ratio: 0.5) == 3.0)
        #expect(Searcher.strongThreshold(top: 2.0, ratio: 0.5) == 1.0)
        #expect(Searcher.strongThreshold(top: 0.5, ratio: 0.5) == 0.25)

        let store = try makeStore("suite11")
        let queryVec = unitVector(axis: 0, cosine: 1.0)
        let fixedMtime = 1_700_000_000.0
        try addSpreadBackground(to: store, count: 40, mtime: fixedMtime)
        try store.db.transaction {
            let docAID = try store.insert(Candidate(path: "/s11/outlier.txt", kind: .doc, size: 100, mtime: fixedMtime, inode: 1, device: 1))
            try store.addSegment(file: docAID, kind: .chunk, modality: .text, loc: 1,
                                 text: "alpha outlier doc", vector: unitVector(axis: 0, secondaryAxis: 2, cosine: 0.95))
            let docBID = try store.insert(Candidate(path: "/s11/solid.txt", kind: .doc, size: 100, mtime: fixedMtime, inode: 2, device: 1))
            try store.addSegment(file: docBID, kind: .chunk, modality: .text, loc: 1,
                                 text: "beta solid doc", vector: unitVector(axis: 0, secondaryAxis: 3, cosine: 0.55))
        }
        let searcher = try Searcher(store: store)
        let boundedResp = try searcher.searchDetailed("unrelated", queryVector: queryVec, limit: 10)
        #expect(boundedResp.hits.map(\.path) == ["/s11/outlier.txt", "/s11/solid.txt"])
        #expect(boundedResp.strongCount == 2)
        #expect(boundedResp.countsByKind[.doc] == 2)

        // 11b. Pluggable SearchReranker reorders close top-K candidates (Δz ~= 0.405 < 1.0), keeps countsByKind
        // aligned with post-rerank strongCount, and handles throw / NaN / uniform spans gracefully.
        let rerankStore = try makeStore("suite11-rerank")
        try addSpreadBackground(to: rerankStore, count: 40, mtime: fixedMtime)
        var secondID: Int64 = 0
        try rerankStore.db.transaction {
            let firstID = try rerankStore.insert(Candidate(path: "/s11r/first.txt", kind: .doc, size: 100, mtime: fixedMtime, inode: 1, device: 1))
            try rerankStore.addSegment(file: firstID, kind: .chunk, modality: .text, loc: 1,
                                       text: "first ranked doc", vector: unitVector(axis: 0, secondaryAxis: 2, cosine: 0.58))
            secondID = try rerankStore.insert(Candidate(path: "/s11r/second.txt", kind: .doc, size: 100, mtime: fixedMtime, inode: 2, device: 1))
            try rerankStore.addSegment(file: secondID, kind: .chunk, modality: .text, loc: 1,
                                       text: "second ranked doc", vector: unitVector(axis: 0, secondaryAxis: 3, cosine: 0.55))
            // `z ~= 2.70`: strong against base top (`5.13 * 0.5 = 2.56`), weaker once promoted top hits `5.72 * 0.5 = 2.86`.
            let borderID = try rerankStore.insert(Candidate(path: "/s11r/borderline.pdf", kind: .pdf, size: 100, mtime: fixedMtime, inode: 3, device: 1))
            try rerankStore.addSegment(file: borderID, kind: .page, modality: .text, loc: 1,
                                       text: "borderline pdf page", vector: unitVector(axis: 0, secondaryAxis: 4, cosine: 0.40))
        }
        let rerankSearcher = try Searcher(store: rerankStore)
        let baseRerank = try rerankSearcher.searchDetailed("unrelated", queryVector: queryVec, limit: 10)
        #expect(baseRerank.hits.map(\.path) == ["/s11r/first.txt", "/s11r/second.txt", "/s11r/borderline.pdf"])
        #expect(baseRerank.strongCount == 3)
        #expect(baseRerank.countsByKind[.doc] == 2)
        #expect(baseRerank.countsByKind[.pdf] == 1)

        let promoted = try rerankSearcher.searchDetailed("unrelated", queryVector: queryVec, limit: 10,
                                                         reranker: PromotingReranker(boostFileID: secondID))
        #expect(promoted.hits.map(\.path) == ["/s11r/second.txt", "/s11r/first.txt", "/s11r/borderline.pdf"])
        #expect(promoted.strongCount == 2)
        #expect(promoted.countsByKind[.doc] == 2)
        #expect(promoted.countsByKind[.pdf] == nil)

        let afterThrow = try rerankSearcher.searchDetailed("unrelated", queryVector: queryVec, limit: 10,
                                                           reranker: ThrowingReranker())
        #expect(afterThrow.hits.map(\.path) == ["/s11r/first.txt", "/s11r/second.txt", "/s11r/borderline.pdf"])
        #expect(afterThrow.strongCount == 3)
        let afterNaN = try rerankSearcher.searchDetailed("unrelated", queryVector: queryVec, limit: 10,
                                                         reranker: NaNReranker())
        #expect(afterNaN.hits.map(\.path) == ["/s11r/first.txt", "/s11r/second.txt", "/s11r/borderline.pdf"])
        let allNaNScoresFinite = afterNaN.hits.allSatisfy { $0.score.isFinite }
        #expect(allNaNScoresFinite)
        let afterUniform = try rerankSearcher.searchDetailed("unrelated", queryVector: queryVec, limit: 10,
                                                             reranker: UniformReranker())
        #expect(afterUniform.hits.map(\.path) == ["/s11r/first.txt", "/s11r/second.txt", "/s11r/borderline.pdf"])

        // 11c. EvalMetrics math & EvalDiff regression/improvement detection.
        #expect(abs(EvalMetrics.ndcg(matchedRanks: [1], expectedCount: 1, k: 5) - 1.0) < 1e-12)
        #expect(abs(EvalMetrics.ndcg(matchedRanks: [2], expectedCount: 1, k: 5) - (1.0 / log2(3.0))) < 1e-12)
        #expect(abs(EvalMetrics.ndcg(matchedRanks: [1, 1], expectedCount: 1, k: 5) - 1.0) < 1e-12)
        #expect(EvalMetrics.ndcg(matchedRanks: [6], expectedCount: 1, k: 5) == 0.0)
        #expect(abs(EvalMetrics.multiRecall(matchedRanks: [1, 3], expectedCount: 4, k: 5) - 0.5) < 1e-12)
        #expect(abs(EvalMetrics.multiRecall(matchedRanks: [1, 1, 6], expectedCount: 2, k: 5) - 0.5) < 1e-12)

        let latSample = [10.0, 20.0, 30.0, 40.0, 50.0]
        #expect(EvalMetrics.percentile(latSample, p: 0.0) == 10.0)
        #expect(EvalMetrics.percentile(latSample, p: 0.25) == 20.0)
        #expect(EvalMetrics.percentile(latSample, p: 0.50) == 30.0)
        #expect(EvalMetrics.percentile(latSample, p: 0.95) == 48.0)
        #expect(EvalMetrics.percentile(latSample, p: 1.0) == 50.0)

        let baseReport = EvalMetrics.evaluateOutcomes(
            [
                makeOutcome(q: "q1", tag: "core", ranks: [1], strongCount: 1, hitCount: 1),
                makeOutcome(q: "neg1", tag: "negative", isNegative: true, expectedCount: 0, ranks: [], strongCount: 0, hitCount: 0),
            ],
            evalFile: "e.json", depth: 10, zGate: 2.0, wordWeight: 2.0, vectorSources: ["main": "v1"], embedTotalMs: 0
        )
        let regressedReport = EvalMetrics.evaluateOutcomes(
            [
                makeOutcome(q: "q1", tag: "core", ranks: [3], strongCount: 3, hitCount: 3),
                makeOutcome(q: "neg1", tag: "negative", isNegative: true, expectedCount: 0, ranks: [], strongCount: 1, hitCount: 1),
            ],
            evalFile: "e.json", depth: 10, zGate: 2.0, wordWeight: 2.0, vectorSources: ["main": "v1"], embedTotalMs: 0
        )
        let regrDiff = EvalMetrics.compare(baseline: baseReport, current: regressedReport, maxDrop: 0.0)
        #expect(regrDiff.hasRegression)
        #expect(regrDiff.regressedQueries.count == 2)
        #expect(regrDiff.formatSummary().contains("FAIL"))

        let toleratedDiff = EvalMetrics.compare(baseline: baseReport, current: regressedReport, maxDrop: 1.0)
        #expect(!toleratedDiff.hasRegression)

        let improvedDiff = EvalMetrics.compare(baseline: regressedReport, current: baseReport, maxDrop: 0.0)
        #expect(!improvedDiff.hasRegression)
        #expect(improvedDiff.improvedQueries.count == 2)
        #expect(improvedDiff.formatSummary().contains("PASS"))

        // 11d. Schema v5 -> v6 migration: zero vector loss (byte-for-byte intact) + `extra` queries succeed.
        let v5Dir = folder.appendingPathComponent("v5-migration")
        try FileManager.default.createDirectory(at: v5Dir, withIntermediateDirectories: true)
        let v5Path = v5Dir.appendingPathComponent(IndexStore.mainFile).path
        let v5DB = try Database(path: v5Path)
        let origVec1 = Vectors.half(subspaceVector(topics: [0: 0.9, 1: 0.4], noise: 0.1, seed: 42))
        let origVec2 = Vectors.half(subspaceVector(topics: [2: 0.8, 3: 0.6], noise: 0.1, seed: 99))
        let fingerprint = "google/embeddinggemma-2@bfcd298 llama.cpp-vectors1 text-q8_0+mmproj-q8_0 | photo140"

        try v5DB.execute("""
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE files(id INTEGER PRIMARY KEY, path TEXT NOT NULL UNIQUE, kind TEXT NOT NULL,
                size INTEGER NOT NULL, mtime REAL NOT NULL, inode INTEGER NOT NULL, device INTEGER NOT NULL,
                state TEXT NOT NULL DEFAULT 'pending', detail TEXT, info TEXT, indexed_at REAL);
            CREATE TABLE segments(id INTEGER PRIMARY KEY, file INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
                kind TEXT NOT NULL, modality TEXT NOT NULL, loc REAL, loc_end REAL, excerpt TEXT, vec BLOB);
            CREATE VIRTUAL TABLE fts USING fts5(name, body, original UNINDEXED, tokenize = "porter unicode61 remove_diacritics 2 categories 'L* N* Co M*'");
            INSERT INTO meta VALUES('fingerprint', '\(fingerprint)');
            INSERT INTO meta VALUES('vector_source', 'google/embeddinggemma-2@bfcd298 llama.cpp-vectors1 text-q8_0+mmproj-q8_0');
            INSERT INTO files VALUES(1, '/v5/pay.txt', 'doc', 100, 1000, 1, 1, 'done', NULL, NULL, 1000);
            INSERT INTO files VALUES(2, '/v5/ar.txt', 'doc', 100, 1000, 2, 1, 'done', NULL, NULL, 1000);
            INSERT INTO files VALUES(3, '/v5/ja.txt', 'doc', 100, 1000, 3, 1, 'done', NULL, NULL, 1000);
            INSERT INTO files VALUES(4, '/v5/PDFViewer.swift', 'code', 100, 1000, 4, 1, 'done', NULL, NULL, 1000);
            INSERT INTO files VALUES(5, '/v5/shot.png', 'image', 100, 1000, 5, 1, 'done', NULL, NULL, 1000);
            """)
        try v5DB.run("INSERT INTO segments VALUES(1, 1, 'chunk', 'text', 1, NULL, NULL, ?)", [.blob(origVec1)])
        try v5DB.run("INSERT INTO fts(rowid, name, body, original) VALUES(1, '', 'PaymentDeclined by issuer for Grok4', NULL)")
        try v5DB.run("INSERT INTO segments VALUES(2, 2, 'chunk', 'text', 1, NULL, NULL, NULL)")
        try v5DB.run("INSERT INTO fts(rowid, name, body, original) VALUES(2, '', 'قال ان المكتبة تغلق', 'قَالَ إِنَّ الْمَكْتَبَةَ تُغْلَقُ')")
        try v5DB.run("INSERT INTO segments VALUES(3, 3, 'chunk', 'text', 1, NULL, NULL, NULL)")
        try v5DB.run("INSERT INTO fts(rowid, name, body, original) VALUES(3, '', '今日は東京タワーを見ました', NULL)")
        try v5DB.run("INSERT INTO segments VALUES(4, 4, 'lines', 'none', 1, 3, NULL, NULL)")
        try v5DB.run("INSERT INTO fts(rowid, name, body, original) VALUES(4, '', 'func renderPDFImage() {}', NULL)")
        try v5DB.run("INSERT INTO segments VALUES(5, 5, 'image', 'image', NULL, NULL, NULL, ?)", [.blob(origVec2)])
        // Orphan fts row verifies LEFT JOIN preserves rows without matching segment.
        try v5DB.run("INSERT INTO fts(rowid, name, body, original) VALUES(999, '', 'orphan legacy entry', NULL)")
        try v5DB.execute("PRAGMA user_version = 5;")

        // Reopen with IndexStore to trigger v5 -> v6 migration.
        let migrated = try IndexStore(directory: v5Dir)
        var version: Int64 = 0
        try migrated.db.query("PRAGMA user_version") { version = $0.int(0) }
        #expect(version == 6)
        #expect(try migrated.meta("fingerprint") == fingerprint)

        var columns: [String] = []
        try migrated.db.query("PRAGMA table_info(fts)") { row in
            if let col = row.text(1) { columns.append(col) }
        }
        #expect(columns == ["name", "body", "extra", "original"])

        var migratedVec1: Data?
        var migratedVec2: Data?
        try migrated.db.query("SELECT id, vec FROM segments WHERE vec IS NOT NULL ORDER BY id") { row in
            if row.int(0) == 1 { migratedVec1 = row.blob(1) }
            if row.int(0) == 5 { migratedVec2 = row.blob(1) }
        }
        #expect(migratedVec1 == origVec1)
        #expect(migratedVec2 == origVec2)

        let migSearcher = try Searcher(store: migrated)
        let payMig = try migSearcher.search("payment declined", queryVector: nil, limit: 10)
        #expect(payMig.map(\.path) == ["/v5/pay.txt"])
        let arMig = try migSearcher.search("مكتبه", queryVector: nil, limit: 10)
        #expect(arMig.map(\.path) == ["/v5/ar.txt"])
        #expect(arMig.first?.excerpt?.contains("«الْمَكْتَبَةَ»") == true)
        let jaMig = try migSearcher.search("東京タワー", queryVector: nil, limit: 10)
        #expect(jaMig.map(\.path) == ["/v5/ja.txt"])

        var pdfExtraHits = 0
        try migrated.db.query("SELECT COUNT(*) FROM fts WHERE rowid = 4 AND fts MATCH 'extra : \"render\"'") {
            pdfExtraHits = Int($0.int(0))
        }
        #expect(pdfExtraHits == 1)

        var orphanCount = 0
        try migrated.db.query("SELECT COUNT(*) FROM fts WHERE rowid = 999") { orphanCount = Int($0.int(0)) }
        #expect(orphanCount == 1)
    }
}
