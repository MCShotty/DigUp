import Foundation
import Testing
@testable import DigUpKit

/// What indexing costs on this machine (`MeasuredCosts`), and the estimates made from it.
@Suite final class MeasuredCostsTests {
    let folder: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let url = caches.appendingPathComponent("DigUpTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func aKindsMeasuredCostCountsOnceThereIsEnoughOfIt() {
        var measured = MeasuredCosts()
        measured.add("image", units: 10, seconds: 3)
        #expect(measured.costs.image == Costs().image)   // 10 pictures aren't enough to go by
        measured.add("image", units: 10, seconds: 3)
        #expect(measured.costs.image == 0.3)
        // Pictures went 2.5 times slower than expected: kinds not measured yet are expected at that pace.
        #expect(abs(measured.costs.docChunk - Costs().docChunk * 2.5) < 1e-9)
    }

    @Test func aSlowerMacScalesTheFixedCostsUntilItsOwnAreMeasured() {
        var measured = MeasuredCosts()
        measured.speed = MeasuredCosts.Speed(embedding: 3, ocr: 2)
        #expect(measured.costs.image == Costs().image * 3)
        #expect(measured.costs.screenshot == Costs().screenshot * 3)   // the slower of the two sets the pace
        measured.speed = MeasuredCosts.Speed(embedding: 0.001, ocr: 1)
        #expect(measured.costs.docChunk == Costs().docChunk * 0.25)   // a check that's off by far is held in
        measured.speed = MeasuredCosts.Speed(embedding: 3, ocr: 2)
        measured.add("image", units: 40, seconds: 8)
        #expect(measured.costs.image == 0.2)                         // what it measured wins
    }

    /// An RTX 4050 laptop's check, timed at a bad moment, took it for 30 times slower than the M4 Pro; its first index
    /// then went about as fast as the M4 Pro's (142 screenshots in 47 s, 189 PDF pages in 63 s, 54 minutes of video in
    /// 96 s). Its pictures, not measured yet, follow the kinds that were.
    @Test func aCheckTimedAtABadMomentIsPutRightByIndexing() throws {
        var measured = MeasuredCosts()
        let kinds = ["image", "screenshot", "pdfPage", "docChunk", "audioSecond", "videoSecond", "codeStretch"]
        measured.speed = MeasuredCosts.Speed(embedding: 1, ocr: 1, device: "gpu")
        measured.speed?.kinds = Dictionary(uniqueKeysWithValues: kinds.map { ($0, 30) })
        #expect(abs(measured.costs.image - Costs().image * 30) < 1e-9)
        #expect(measured.pace == nil)
        measured.add("screenshot", units: 142, seconds: 47)
        measured.add("pdfPage", units: 189, seconds: 63)
        measured.add("videoSecond", units: 3240, seconds: 96)
        let pace = try #require(measured.pace)
        #expect(pace > 0.03 && pace < 0.1)   // the check was 10 to 30 times off
        #expect(measured.costs.image > 0.1 && measured.costs.image < 0.4)
        #expect(measured.costs.screenshot == 47.0 / 142)
    }

    @Test func recentWorkCountsMost() {
        var measured = MeasuredCosts()
        measured.add("image", units: 300, seconds: 300)   // 1 s a picture (a hot Mac, say)
        measured.add("image", units: 20, seconds: 2)      // then 0.1 s: past ten times enough, the past is halved
        #expect(measured.tallies["image"] == MeasuredCosts.Tally(seconds: 152, units: 170))
    }

    @Test func indexingKeepsWhatItCostsBesideTheIndex() throws {
        let notes = folder.appendingPathComponent("notes")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        for name in ["kyoto", "budget", "garden"] {
            try "Notes about \(name): what was planned, what happened, and what to do next time.".write(
                to: notes.appendingPathComponent("\(name).txt"), atomically: false, encoding: .utf8)
        }
        let store = try IndexStore(directory: folder.appendingPathComponent("index"))
        let indexer = try Indexer(store: store, options: IndexOptions(), makeEmbedder: { FakeEmbedder() })
        indexer.costsFolder = folder
        _ = try indexer.sync([notes])
        _ = try indexer.run()
        // Three notes of one chunk each; the first job started the model, which isn't what a chunk costs.
        #expect(MeasuredCosts.load(from: folder).tallies["docChunk"]?.units == 2)
        MeasuredCosts.setSpeed(MeasuredCosts.Speed(embedding: 1.5, ocr: 1), in: folder)
        let saved = MeasuredCosts.load(from: folder)
        #expect(saved.speed == MeasuredCosts.Speed(embedding: 1.5, ocr: 1))
        #expect(saved.tallies["docChunk"]?.units == 2)   // the speed joined what was there
        MeasuredCosts.setSpeed(MeasuredCosts.Speed(embedding: 1, ocr: 1, kinds: ["image": 2], device: "cpu"), in: folder,
                               forgetTallies: true)
        #expect(MeasuredCosts.load(from: folder).tallies.isEmpty)   // measured on the other device
    }

    @Test func resilientCodableAndForcedFlag() throws {
        // Minimal/partial JSON without `tallies` or optional fields still decodes cleanly.
        let partial = Data(#"{"speed":{"device":"cpu","forced":true}}"#.utf8)
        let decoded = try JSONDecoder().decode(MeasuredCosts.self, from: partial)
        #expect(decoded.tallies.isEmpty)
        #expect(decoded.speed?.device == "cpu")
        #expect(decoded.speed?.forced == true)
        #expect(decoded.speed?.embedding == 1)
        #expect(decoded.speed?.ocr == 1)

        // Empty JSON object decodes to default MeasuredCosts.
        let empty = try JSONDecoder().decode(MeasuredCosts.self, from: Data("{}".utf8))
        #expect(empty == MeasuredCosts())
    }

    @Test func nonFiniteValuesAreRejectedAndCannotPoisonCosts() {
        var measured = MeasuredCosts()
        measured.add("image", units: .infinity, seconds: 1)
        measured.add("image", units: .nan, seconds: 1)
        measured.add("image", units: 25, seconds: .infinity)
        measured.add("image", units: 25, seconds: .nan)
        measured.add("image", units: 25, seconds: 0)
        measured.add("image", units: -5, seconds: 1)
        #expect(measured.tallies.isEmpty)

        measured.speed = MeasuredCosts.Speed(embedding: .nan, ocr: .infinity, kinds: ["image": .nan, "pdfPage": .infinity])
        let c = measured.costs
        #expect(c.image.isFinite && c.image > 0)
        #expect(c.pdfPage.isFinite && c.pdfPage > 0)
        #expect(c.screenshot.isFinite && c.screenshot > 0)
    }

    @Test func corruptOrEmptyCostsFileIsBackedUpAndSelfHealed() throws {
        let dir = folder.appendingPathComponent("corrupt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let raw = Data("{truncated".utf8)
        try raw.write(to: MeasuredCosts.file(in: dir))

        var delta = MeasuredCosts()
        delta.add("image", units: 5, seconds: 1)
        MeasuredCosts.merge(delta, into: dir)
        #expect(try Data(contentsOf: MeasuredCosts.corruptBackupFile(in: dir)) == raw)
        #expect(MeasuredCosts.load(from: dir).tallies["image"] == MeasuredCosts.Tally(seconds: 1, units: 5))

        // Empty 0-byte costs.json is also backed up and healed by setSpeed.
        try Data().write(to: MeasuredCosts.file(in: dir))
        MeasuredCosts.setSpeed(MeasuredCosts.Speed(embedding: 2, ocr: 1, device: "cpu", forced: true), in: dir)
        #expect(try Data(contentsOf: MeasuredCosts.corruptBackupFile(in: dir)).isEmpty)
        let healed = MeasuredCosts.load(from: dir)
        #expect(healed.speed?.device == "cpu" && healed.speed?.forced == true && healed.speed?.embedding == 2)
    }

    @Test func emptySpeedKindsFallsBackToEmbeddingAndOCR() {
        var measured = MeasuredCosts()
        measured.speed = MeasuredCosts.Speed(embedding: 3, ocr: 2, kinds: [:])
        #expect(abs(measured.costs.image - Costs().image * 3) < 1e-9)
        #expect(abs(measured.costs.screenshot - Costs().screenshot * 3) < 1e-9)
    }
}
