import Foundation

/// What indexing costs on this Mac, from the indexing itself: seconds and units (pictures, PDF pages, document chunks,
/// seconds of audio or video, stretches of code) summed kind by kind as jobs finish, in `costs.json` beside the index.
/// Estimates use a kind's measured cost once it has enough of them. Until then, `Costs`' fixed numbers, measured on an
/// M4 Pro, stand in, scaled by `speed` (how this Mac compares, from a second of work that needs no model).
public struct MeasuredCosts: Codable, Sendable, Equatable {
    public struct Tally: Codable, Sendable, Equatable {
        public var seconds = 0.0
        public var units = 0.0

        private enum CodingKeys: String, CodingKey {
            case seconds, units
        }

        public init(seconds: Double = 0, units: Double = 0) {
            self.seconds = seconds
            self.units = units
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let rawSeconds = try c.decodeIfPresent(Double.self, forKey: .seconds) ?? 0
            let rawUnits = try c.decodeIfPresent(Double.self, forKey: .units) ?? 0
            seconds = (rawSeconds.isFinite && rawSeconds >= 0) ? rawSeconds : 0
            units = (rawUnits.isFinite && rawUnits >= 0) ? rawUnits : 0
        }
    }

    /// Per-device model latencies (seconds) recorded by `digup speed --model`.
    public struct DeviceBenchmark: Codable, Sendable, Equatable {
        public var text: Double
        public var picture: Double
        public var frame: Double
        public var screen: Double
        public var sound: Double
        public var load: Double

        private enum CodingKeys: String, CodingKey {
            case text, picture, frame, screen, sound, load
        }

        public init(text: Double, picture: Double, frame: Double, screen: Double, sound: Double, load: Double) {
            self.text = text
            self.picture = picture
            self.frame = frame
            self.screen = screen
            self.sound = sound
            self.load = load
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func finite(_ key: CodingKeys) throws -> Double {
                let value = try c.decodeIfPresent(Double.self, forKey: key) ?? 0
                return (value.isFinite && value >= 0) ? value : 0
            }
            text = try finite(.text)
            picture = try finite(.picture)
            frame = try finite(.frame)
            screen = try finite(.screen)
            sound = try finite(.sound)
            load = try finite(.load)
        }
    }

    /// Snapshot of the last cross-device `digup speed --model` benchmark, kept in `costs.json` for diagnostics & UI.
    public struct Benchmark: Codable, Sendable, Equatable {
        /// Unix epoch seconds (`Date().timeIntervalSince1970`).
        public var measuredAt: Double
        public var npu: DeviceBenchmark?
        public var intelGpu: DeviceBenchmark?
        public var gpu: DeviceBenchmark?
        public var cpu: DeviceBenchmark?
        public var npuAgreement: Double?
        public var intelGpuAgreement: Double?
        public var gpuAgreement: Double?

        private enum CodingKeys: String, CodingKey {
            case measuredAt, npu, intelGpu, gpu, cpu, npuAgreement, intelGpuAgreement, gpuAgreement
        }

        public init(measuredAt: Double = Date().timeIntervalSince1970,
                    npu: DeviceBenchmark? = nil, intelGpu: DeviceBenchmark? = nil,
                    gpu: DeviceBenchmark? = nil, cpu: DeviceBenchmark? = nil,
                    npuAgreement: Double? = nil, intelGpuAgreement: Double? = nil,
                    gpuAgreement: Double? = nil) {
            self.measuredAt = measuredAt
            self.npu = npu
            self.intelGpu = intelGpu
            self.gpu = gpu
            self.cpu = cpu
            self.npuAgreement = npuAgreement
            self.intelGpuAgreement = intelGpuAgreement
            self.gpuAgreement = gpuAgreement
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let rawAt = try c.decodeIfPresent(Double.self, forKey: .measuredAt) ?? 0
            measuredAt = rawAt.isFinite ? rawAt : 0
            npu = try c.decodeIfPresent(DeviceBenchmark.self, forKey: .npu)
            intelGpu = try c.decodeIfPresent(DeviceBenchmark.self, forKey: .intelGpu)
            gpu = try c.decodeIfPresent(DeviceBenchmark.self, forKey: .gpu)
            cpu = try c.decodeIfPresent(DeviceBenchmark.self, forKey: .cpu)
            npuAgreement = (try c.decodeIfPresent(Double.self, forKey: .npuAgreement)).flatMap { $0.isFinite ? $0 : nil }
            intelGpuAgreement = (try c.decodeIfPresent(Double.self, forKey: .intelGpuAgreement)).flatMap { $0.isFinite ? $0 : nil }
            gpuAgreement = (try c.decodeIfPresent(Double.self, forKey: .gpuAgreement)).flatMap { $0.isFinite ? $0 : nil }
        }
    }

    /// How this Mac compares to the M4 Pro behind `Costs`: 1 is as fast, 2 takes twice as long. `embedding` for the
    /// model's work (matrix multiplies on the GPU), `ocr` for Vision's text recognition. `kinds`, when there: each of
    /// `Costs`' fields as it compares, measured with the model itself (Linux and Windows, `digup speed --model`), in
    /// place of the other two. `device`, where there's a GPU or Intel NPU/GPU: "npu", "intel-gpu", "gpu" or "cpu",
    /// whichever ran the model faster here (a weak integrated GPU can be slower than the processor it sits in); the
    /// helpers then run on it. `checks`: how many times the model was timed here; `doubtful`: the last time was at a
    /// bad moment (its best try wasn't seen twice), so it's timed again at the next start; `forced`: true when
    /// `device` was picked by user preference rather than a cross-device comparison.
    public struct Speed: Codable, Sendable, Equatable {
        public var embedding: Double
        public var ocr: Double
        public var kinds: [String: Double]?
        public var device: String?
        public var checks: Int?
        public var doubtful: Bool?
        public var npuChecked: Bool?
        public var npuRuntime: String?
        public var intelGpuChecked: Bool?
        public var intelGpuRuntime: String?
        public var benchmark: Benchmark?
        public var forced: Bool?

        private enum CodingKeys: String, CodingKey {
            case embedding, ocr, kinds, device, checks, doubtful
            case npuChecked, npuRuntime, intelGpuChecked, intelGpuRuntime
            case benchmark, forced
        }

        public init(embedding: Double, ocr: Double, kinds: [String: Double]? = nil, device: String? = nil,
                    forced: Bool? = nil) {
            self.embedding = embedding
            self.ocr = ocr
            self.kinds = kinds
            self.device = device
            self.forced = forced
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let rawEmbedding = try c.decodeIfPresent(Double.self, forKey: .embedding) ?? 1
            let rawOCR = try c.decodeIfPresent(Double.self, forKey: .ocr) ?? 1
            embedding = (rawEmbedding.isFinite && rawEmbedding > 0) ? rawEmbedding : 1
            ocr = (rawOCR.isFinite && rawOCR > 0) ? rawOCR : 1
            if let rawKinds = try c.decodeIfPresent([String: Double].self, forKey: .kinds) {
                kinds = rawKinds.filter { $0.value.isFinite && $0.value > 0 }
            } else {
                kinds = nil
            }
            device = try c.decodeIfPresent(String.self, forKey: .device)
            checks = try c.decodeIfPresent(Int.self, forKey: .checks)
            doubtful = try c.decodeIfPresent(Bool.self, forKey: .doubtful)
            npuChecked = try c.decodeIfPresent(Bool.self, forKey: .npuChecked)
            npuRuntime = try c.decodeIfPresent(String.self, forKey: .npuRuntime)
            intelGpuChecked = try c.decodeIfPresent(Bool.self, forKey: .intelGpuChecked)
            intelGpuRuntime = try c.decodeIfPresent(String.self, forKey: .intelGpuRuntime)
            benchmark = try c.decodeIfPresent(Benchmark.self, forKey: .benchmark)
            forced = try c.decodeIfPresent(Bool.self, forKey: .forced)
        }
    }

    /// By the name of the `Costs` field they measure ("image", "pdfPage", …).
    public var tallies: [String: Tally] = [:]
    public var speed: Speed?

    private enum CodingKeys: String, CodingKey {
        case tallies, speed
    }

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tallies = try c.decodeIfPresent([String: Tally].self, forKey: .tallies) ?? [:]
        speed = try c.decodeIfPresent(Speed.self, forKey: .speed)
    }

    /// Units a kind needs before its measured cost is trusted: a few dozen files, or minutes of media.
    static let enough: [String: Double] = [
        "image": 20, "screenshot": 20, "pdfPage": 30, "docChunk": 30, "audioSecond": 600, "videoSecond": 600,
        "codeStretch": 100,
    ]

    /// A job that took `seconds` for `units` of `name`. Recent work counts most: past ten times what's enough, what
    /// came before is halved.
    public mutating func add(_ name: String, units: Double, seconds: Double) {
        guard units.isFinite, seconds.isFinite, units > 0, seconds > 0 else { return }
        var tally = tallies[name, default: Tally()]
        if !tally.units.isFinite || !tally.seconds.isFinite || tally.units < 0 || tally.seconds < 0 {
            tally = Tally()
        }
        if tally.units > 10 * (Self.enough[name] ?? 20) {
            tally.seconds /= 2
            tally.units /= 2
        }
        let nextSeconds = tally.seconds + seconds
        let nextUnits = tally.units + units
        guard nextSeconds.isFinite, nextUnits.isFinite else { return }
        tally.seconds = nextSeconds
        tally.units = nextUnits
        tallies[name] = tally
    }

    /// `Costs`' fields by the names tallies go by.
    static var fields: [(name: String, cost: WritableKeyPath<Costs, Double>)] {
        [("image", \.image), ("screenshot", \.screenshot), ("pdfPage", \.pdfPage), ("docChunk", \.docChunk),
         ("audioSecond", \.audioSecond), ("videoSecond", \.videoSecond), ("codeStretch", \.codeStretch)]
    }

    /// The costs to estimate with: measured ones where there are enough; else the fixed ones as fast as `speed` says, at
    /// the `pace` indexing has kept here on the kinds it has measured.
    public var costs: Costs {
        var costs = expected
        let rawPace = self.pace ?? 1
        let pace = rawPace.isFinite ? min(50, max(0.02, rawPace)) : 1
        for field in Self.fields {
            if let tally = tallies[field.name],
               tally.units.isFinite, tally.seconds.isFinite,
               tally.seconds > 0,
               tally.units >= Self.enough[field.name] ?? .infinity {
                let measuredCost = tally.seconds / tally.units
                if measuredCost.isFinite, measuredCost > 0 {
                    costs[keyPath: field.cost] = measuredCost
                } else {
                    costs[keyPath: field.cost] *= pace
                }
            } else {
                costs[keyPath: field.cost] *= pace
            }
        }
        return costs
    }

    /// How indexing here compares with what was expected of it: its measured cost over the expected one, over the kinds
    /// with enough measured (weighted by their seconds). Nil before any kind has enough. A speed check timed at a bad
    /// moment took one PC (an RTX 4050 laptop) for 30 times slower than its indexing went: this puts its other kinds
    /// right too, as indexing measures some of them.
    public var pace: Double? {
        let expected = expected
        var sum = 0.0, weights = 0.0
        for field in Self.fields {
            guard let tally = tallies[field.name],
                  tally.units.isFinite, tally.seconds.isFinite,
                  tally.units >= Self.enough[field.name] ?? .infinity,
                  tally.seconds > 0, expected[keyPath: field.cost] > 0 else { continue }
            let ratio = tally.seconds / tally.units / expected[keyPath: field.cost]
            guard ratio.isFinite, ratio > 0 else { continue }
            sum += tally.seconds * log(ratio)
            weights += tally.seconds
        }
        guard weights > 0 else { return nil }
        let value = exp(sum / weights)
        return value.isFinite ? value : nil
    }

    /// The fixed costs as fast as `speed` says.
    var expected: Costs {
        var costs = Costs()
        if let kinds = speed?.kinds, !kinds.isEmpty {
            // A PC's processor can be fifty times slower than the M4 Pro's GPU.
            for field in Self.fields {
                let raw = kinds[field.name] ?? 1
                let factor = (raw.isFinite && raw > 0) ? min(500, max(0.1, raw)) : 1
                costs[keyPath: field.cost] *= factor
            }
        } else if let speed {
            let rawEmbedding = (speed.embedding.isFinite && speed.embedding > 0) ? speed.embedding : 1
            let rawOCR = (speed.ocr.isFinite && speed.ocr > 0) ? speed.ocr : 1
            let embedding = min(10, max(0.25, rawEmbedding)), ocr = min(10, max(0.25, rawOCR))
            costs.image *= embedding
            costs.screenshot *= max(embedding, ocr)   // OCR runs beside the model and usually sets the pace
            costs.pdfPage *= embedding
            costs.docChunk *= embedding
            costs.audioSecond *= embedding
            costs.videoSecond *= embedding
            costs.codeStretch *= embedding
        }
        return costs
    }

    /// Strips any non-finite numbers before encoding so `JSONEncoder` never drops the whole write.
    private func sanitizedForEncoding() -> MeasuredCosts {
        var copy = self
        copy.tallies = tallies.filter { $0.value.seconds.isFinite && $0.value.units.isFinite
            && $0.value.seconds >= 0 && $0.value.units >= 0 }
        if var s = copy.speed {
            if !s.embedding.isFinite || s.embedding <= 0 { s.embedding = 1 }
            if !s.ocr.isFinite || s.ocr <= 0 { s.ocr = 1 }
            if let k = s.kinds { s.kinds = k.filter { $0.value.isFinite && $0.value > 0 } }
            if var b = s.benchmark {
                if !b.measuredAt.isFinite { b.measuredAt = 0 }
                if let a = b.npuAgreement, !a.isFinite { b.npuAgreement = nil }
                if let a = b.intelGpuAgreement, !a.isFinite { b.intelGpuAgreement = nil }
                if let a = b.gpuAgreement, !a.isFinite { b.gpuAgreement = nil }
                func clean(_ d: DeviceBenchmark?) -> DeviceBenchmark? {
                    guard let d else { return nil }
                    func ok(_ v: Double) -> Double { (v.isFinite && v >= 0) ? v : 0 }
                    return DeviceBenchmark(text: ok(d.text), picture: ok(d.picture), frame: ok(d.frame),
                                           screen: ok(d.screen), sound: ok(d.sound), load: ok(d.load))
                }
                b.npu = clean(b.npu)
                b.intelGpu = clean(b.intelGpu)
                b.gpu = clean(b.gpu)
                b.cpu = clean(b.cpu)
                s.benchmark = b
            }
            copy.speed = s
        }
        return copy
    }

    public static func file(in folder: URL) -> URL {
        folder.appendingPathComponent("costs.json")
    }

    static func corruptBackupFile(in folder: URL) -> URL {
        folder.appendingPathComponent("costs.json.corrupt")
    }

    private static func lockFile(in folder: URL) -> URL {
        folder.appendingPathComponent("costs.lock")
    }

    private static func isNoSuchFile(_ error: Error) -> Bool {
        if let cocoa = error as? CocoaError, cocoa.code == .fileReadNoSuchFile { return true }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain, ns.code == CocoaError.fileReadNoSuchFile.rawValue { return true }
        if ns.domain == NSPOSIXErrorDomain, ns.code == 2 { return true }   // ENOENT
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error { return isNoSuchFile(underlying) }
        return false
    }

    /// Reads `costs.json`, distinguishing "file does not exist" (`nil`) and empty/malformed JSON (backed up to
    /// `costs.json.corrupt` so locked read-modify-write callers self-heal) from I/O read errors (throws) so transient
    /// read failures never wipe existing settings.
    private static func loadStrict(from folder: URL) throws -> MeasuredCosts? {
        let url = file(in: folder)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            if isNoSuchFile(error) { return nil }
            throw error
        }
        if data.isEmpty {
            try? data.writeReplacing(corruptBackupFile(in: folder))
            return nil
        }
        do {
            return try JSONDecoder().decode(MeasuredCosts.self, from: data)
        } catch is DecodingError {
            try? data.writeReplacing(corruptBackupFile(in: folder))
            return nil
        }
    }

    /// What's saved in `folder`, or nothing measured yet.
    public static func load(from folder: URL) -> MeasuredCosts {
        (try? Data(contentsOf: file(in: folder))).flatMap { try? JSONDecoder().decode(MeasuredCosts.self, from: $0) }
            ?? MeasuredCosts()
    }

    public func save(to folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(sanitizedForEncoding()).writeReplacing(Self.file(in: folder))
    }

    private static let lock = NSLock()

    /// Saves this machine's speed (`Speed.measure`) beside what's measured in `folder`, and forgets what indexing
    /// measured if asked (the model moved from the GPU to the processor, or back).
    public static func setSpeed(_ speed: Speed, in folder: URL, forgetTallies: Bool = false) {
        lock.withLock {
            _ = try? FileLock.withLock(at: lockFile(in: folder)) {
                var saved = (try loadStrict(from: folder)) ?? MeasuredCosts()
                saved.speed = speed
                if forgetTallies { saved.tallies = [:] }
                saved.save(to: folder)
            }
        }
    }

    /// Adds `new` to what's saved in `folder` (the main index and the code index each add their own kinds).
    static func merge(_ new: MeasuredCosts, into folder: URL) {
        lock.withLock {
            _ = try? FileLock.withLock(at: lockFile(in: folder)) {
                var saved = (try loadStrict(from: folder)) ?? MeasuredCosts()
                for (name, tally) in new.tallies { saved.add(name, units: tally.units, seconds: tally.seconds) }
                saved.save(to: folder)
            }
        }
    }
}
