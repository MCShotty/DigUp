import Foundation

/// Seconds of indexing per unit, measured 2026-10-07 on an M4 Pro with llama.cpp (Q8_0), reading files while the
/// model embeds (a full index of the 365-file testbed: 160 s, per-kind sums below; measured again by indexing on
/// 2026-10-12, `MeasuredCosts`, the same within 7% but for a chunk of prose, half what it was). Other machines start
/// from these scaled by a speed check, then go by what indexing measures there (`MeasuredCosts.costs`).
public struct Costs: Sendable {
    public var image = 0.12              // 140 tokens, decode included
    public var screenshot = 0.32         // 280 tokens; its OCR (0.24 s) runs alongside and sets the pace
    public var pdfPage = 0.09            // text pages are cheap, rendered scans cost an image
    public var docChunk = 0.045          // 40 at a time (a data dump's go to keyword search only, nearly free)
    public var audioSecond = 0.0089      // a 30 s window every 25 s
    public var videoSecond = 0.019       // a 70-token keyframe per shot (at most one per 3 s) + the soundtrack
    /// A stretch of code (2026-10-09: 258 Swift and Objective-C files, 1,245 stretches in 45 s with the model's start).
    public var codeStretch = 0.037
    public init() {}
}

/// How big the code index gets: its words (keyword search keeps the text, ~2.4 bytes of index a character of code)
/// and a vector row for each stretch (measured 2026-10-09: 6.3 MB for 258 files, 2 MB of code, 1,245 stretches).
public enum CodeIndexSize {
    static let perCharacter = 2.4
    static let perStretch = 1600.0
    /// Characters a stretch holds on average, its lines cut where the code breaks (`CodeExtractor.lines`).
    static let charactersPerStretch: Int64 = 1400
}

public struct Estimate: Sendable {
    public var files: [FileKind: Int] = [:]
    public var pdfPages = 0           // pages the first pass will read
    public var pdfPagesTotal = 0
    public var audioSeconds = 0.0
    public var videoSeconds = 0.0
    public var docChunks = 0          // chunks the first pass will read
    public var seconds = 0.0          // the first pass
    /// Long PDFs and documents, which get their first step in the first pass, and how long the rest of them takes
    /// once everything else is in (`Indexer.finishLongFiles`).
    public var longFiles = 0
    public var laterSeconds = 0.0
    /// The code index (`IndexOptions.code`): its stretches of code, and about how big it gets on disk.
    public var codeStretches = 0
    public var bytes = 0.0
    /// The first pass's seconds by kind (a progress bar's time left: what's still to come of each kind).
    public var kindSeconds: [FileKind: Double] = [:]

    public init() {}

    public static func + (a: Estimate, b: Estimate) -> Estimate {
        var sum = a
        sum.files.merge(b.files, uniquingKeysWith: +)
        sum.pdfPages += b.pdfPages
        sum.pdfPagesTotal += b.pdfPagesTotal
        sum.audioSeconds += b.audioSeconds
        sum.videoSeconds += b.videoSeconds
        sum.docChunks += b.docChunks
        sum.seconds += b.seconds
        sum.longFiles += b.longFiles
        sum.laterSeconds += b.laterSeconds
        sum.codeStretches += b.codeStretches
        sum.bytes += b.bytes
        sum.kindSeconds.merge(b.kindSeconds, uniquingKeysWith: +)
        return sum
    }
}

/// First-index time from metadata alone: counts, PDF page counts and media durations come from Spotlight (falling
/// back to the file header when Spotlight hasn't seen a file yet), so nothing is decoded.
public enum Estimator {
    public static func estimate(_ candidates: [Candidate], options: IndexOptions, costs: Costs = Costs()) -> Estimate {
        let durations = probeDurations(candidates)
        return estimate(candidates, options: options, costs: costs, durations: durations)
    }

    private static func estimate(_ candidates: [Candidate], options: IndexOptions, costs: Costs,
                                 durations: [String: Double]) -> Estimate {
        var estimate = Estimate()
        for file in candidates {
            estimate.files[file.kind, default: 0] += 1
            let before = estimate.seconds
            defer { estimate.kindSeconds[file.kind, default: 0] += estimate.seconds - before }
            switch file.kind {
            case .image: estimate.seconds += costs.image
            case .screenshot: estimate.seconds += costs.screenshot
            case .pdf:
                let total = max(0, pages(of: file.path))
                let all = min(total, options.maxPages)
                let first = total > options.bigPDFPages ? min(options.pdfStep, all) : all
                estimate.pdfPagesTotal += total
                estimate.pdfPages += first
                estimate.seconds += Double(first) * costs.pdfPage
                if all > first {
                    estimate.longFiles += 1
                    estimate.laterSeconds += Double(all - first) * costs.pdfPage
                }
            case .doc:
                let all = max(1, min(options.maxChunks, Int(max(0, file.size) / 1100)))
                let first = min(all, options.docStep)
                estimate.docChunks += first
                estimate.seconds += Double(first) * costs.docChunk
                if all > first {
                    estimate.longFiles += 1
                    estimate.laterSeconds += Double(all - first) * costs.docChunk
                }
            case .audio:
                let raw = durations[file.path] ?? probeSingleDuration(of: file.path)
                let seconds = raw.isFinite ? max(0, raw) : 0
                estimate.audioSeconds += seconds
                estimate.seconds += seconds * costs.audioSecond
            case .video:
                let raw = durations[file.path] ?? probeSingleDuration(of: file.path)
                let seconds = raw.isFinite ? max(0, raw) : 0
                estimate.videoSeconds += seconds
                estimate.seconds += seconds * costs.videoSecond
            case .code:
                // A notebook's file is mostly its outputs, which aren't read: a guess at its cells' share.
                let characters = file.path.lowercased().hasSuffix(".ipynb") ? max(0, file.size) / 8 : max(0, file.size)
                let stretches = Int(max(1, (characters + CodeIndexSize.charactersPerStretch - 1)
                    / CodeIndexSize.charactersPerStretch))
                estimate.codeStretches += stretches
                estimate.seconds += Double(stretches) * costs.codeStretch
                estimate.bytes += Double(characters) * CodeIndexSize.perCharacter
                    + Double(stretches) * CodeIndexSize.perStretch
            }
        }
        return estimate
    }

    /// Probes all unique audio/video candidates using a bounded worker pool so `ffprobe` / media header reads run
    /// concurrently across cores during onboarding estimation.
    private static func probeDurations(_ candidates: [Candidate]) -> [String: Double] {
        var uniquePaths: [String] = []
        var seen = Set<String>()
        for file in candidates where file.kind == .audio || file.kind == .video {
            if seen.insert(file.path).inserted {
                uniquePaths.append(file.path)
            }
        }
        guard !uniquePaths.isEmpty else { return [:] }
        if uniquePaths.count == 1 {
            return [uniquePaths[0]: probeSingleDuration(of: uniquePaths[0])]
        }
        final class ProbeState: @unchecked Sendable {
            private let lock = NSLock()
            private let paths: [String]
            private var cursor = 0
            private var results: [Double]

            init(paths: [String]) {
                self.paths = paths
                self.results = [Double](repeating: 0, count: paths.count)
            }

            func next() -> (index: Int, path: String)? {
                lock.withLock {
                    guard cursor < paths.count else { return nil }
                    let i = cursor
                    cursor += 1
                    return (i, paths[i])
                }
            }

            func store(_ seconds: Double, at index: Int) {
                lock.withLock { results[index] = seconds }
            }

            func snapshot() -> [String: Double] {
                lock.withLock {
                    var out: [String: Double] = [:]
                    out.reserveCapacity(paths.count)
                    for (i, path) in paths.enumerated() {
                        out[path] = results[i]
                    }
                    return out
                }
            }
        }
        let state = ProbeState(paths: uniquePaths)
        let workers = min(max(1, ProcessInfo.processInfo.activeProcessorCount), min(8, uniquePaths.count))
        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .userInitiated)
        for _ in 0..<workers {
            group.enter()
            queue.async {
                defer { group.leave() }
                while let work = state.next() {
                    state.store(probeSingleDuration(of: work.path), at: work.index)
                }
            }
        }
        group.wait()
        return state.snapshot()
    }

    private static func probeSingleDuration(of path: String) -> Double {
        #if !canImport(UniformTypeIdentifiers)
        if let fast = fastHeaderDuration(of: path), fast.isFinite, fast > 0 {
            return fast
        }
        #endif
        return duration(of: path)
    }

    /// Fast in-process duration parser for common uncompressed/container headers (WAV, FLAC, MP4/M4A/MOV), avoiding
    /// spawning `ffprobe` on portable platforms. Returns `nil` to fall back to `duration(of:)` on any ambiguity.
    static func fastHeaderDuration(of path: String) -> Double? {
        let url = URL(fileURLWithPath: path)
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "wav", "wave": return wavDuration(of: url)
        case "flac": return flacDuration(of: url)
        case "mp4", "m4a", "m4b", "m4v", "mov": return mp4Duration(of: url)
        default: return nil
        }
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    private static func readUInt64BE(_ data: Data, at offset: Int) -> UInt64 {
        (UInt64(readUInt32BE(data, at: offset)) << 32) | UInt64(readUInt32BE(data, at: offset + 4))
    }

    private static func wavDuration(of url: URL) -> Double? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 65_536), data.count >= 44 else { return nil }
        // "RIFF" ... "WAVE"
        guard data[0] == 0x52, data[1] == 0x49, data[2] == 0x46, data[3] == 0x46,
              data[8] == 0x57, data[9] == 0x41, data[10] == 0x56, data[11] == 0x45 else { return nil }
        var offset = 12
        var byteRate: UInt32 = 0
        var dataSize: UInt32 = 0
        var haveFmt = false
        var haveData = false
        while offset + 8 <= data.count {
            let b0 = data[offset], b1 = data[offset + 1], b2 = data[offset + 2], b3 = data[offset + 3]
            let chunkSize = readUInt32LE(data, at: offset + 4)
            let body = offset + 8
            if b0 == 0x66 && b1 == 0x6D && b2 == 0x74 && b3 == 0x20 {   // "fmt "
                guard body + 12 <= data.count else { return nil }
                byteRate = readUInt32LE(data, at: body + 8)
                haveFmt = byteRate > 0
            } else if b0 == 0x64 && b1 == 0x61 && b2 == 0x74 && b3 == 0x61 {   // "data"
                if chunkSize == 0xFFFF_FFFF { return nil }   // RF64 / streaming; fall back to ffprobe
                dataSize = chunkSize
                haveData = true
                if haveFmt { break }
            }
            let padded = UInt64(chunkSize) + UInt64(chunkSize & 1)
            guard padded <= UInt64(data.count - body) else { break }
            offset = body + Int(padded)
        }
        guard haveFmt, haveData, byteRate > 0, dataSize > 0 else { return nil }
        return Double(dataSize) / Double(byteRate)
    }

    private static func flacDuration(of url: URL) -> Double? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 42), data.count >= 42 else { return nil }
        // "fLaC" + STREAMINFO (block type 0, length 34)
        guard data[0] == 0x66, data[1] == 0x4C, data[2] == 0x61, data[3] == 0x43 else { return nil }
        guard (data[4] & 0x7F) == 0 else { return nil }
        let len = (Int(data[5]) << 16) | (Int(data[6]) << 8) | Int(data[7])
        guard len >= 34 else { return nil }
        // Offset 8 + 10 = 18: 20-bit sample rate, 3-bit channels, 5-bit bps, 36-bit total samples.
        let sampleRate = (UInt64(data[18]) << 12) | (UInt64(data[19]) << 4) | (UInt64(data[20]) >> 4)
        let totalSamples = (UInt64(data[21] & 0x0F) << 32)
            | (UInt64(data[22]) << 24)
            | (UInt64(data[23]) << 16)
            | (UInt64(data[24]) << 8)
            | UInt64(data[25])
        guard sampleRate > 0, totalSamples > 0 else { return nil }
        return Double(totalSamples) / Double(sampleRate)
    }

    private static func mp4Duration(of url: URL) -> Double? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        guard fileSize >= 16 else { return nil }
        var offset: UInt64 = 0
        var atomsScanned = 0
        while offset <= fileSize, fileSize - offset >= 8, atomsScanned < 64 {
            atomsScanned += 1
            guard (try? handle.seek(toOffset: offset)) != nil,
                  let header = try? handle.read(upToCount: 16), header.count >= 8 else { return nil }
            let size32 = readUInt32BE(header, at: 0)
            let b0 = header[4], b1 = header[5], b2 = header[6], b3 = header[7]
            var atomSize = UInt64(size32)
            var headerSize: UInt64 = 8
            if size32 == 1 {
                guard header.count >= 16 else { return nil }
                atomSize = readUInt64BE(header, at: 8)
                headerSize = 16
            } else if size32 == 0 {
                atomSize = fileSize - offset
            }
            guard atomSize >= headerSize, atomSize <= fileSize - offset else { return nil }
            if b0 == 0x6D && b1 == 0x6F && b2 == 0x6F && b3 == 0x76 {   // "moov"
                // Walk child atoms inside moov for "mvhd" (usually first child).
                var childOffset = offset + headerSize
                let moovEnd = offset + atomSize
                var childrenScanned = 0
                while childOffset <= moovEnd, moovEnd - childOffset >= 8, childrenScanned < 64 {
                    childrenScanned += 1
                    guard (try? handle.seek(toOffset: childOffset)) != nil,
                          let ch = try? handle.read(upToCount: 16), ch.count >= 8 else { return nil }
                    let cSize32 = readUInt32BE(ch, at: 0)
                    var cSize = UInt64(cSize32)
                    var cHeader: UInt64 = 8
                    if cSize32 == 1 {
                        guard ch.count >= 16 else { return nil }
                        cSize = readUInt64BE(ch, at: 8)
                        cHeader = 16
                    } else if cSize32 == 0 {
                        cSize = moovEnd - childOffset
                    }
                    guard cSize >= cHeader, cSize <= moovEnd - childOffset else { return nil }
                    if ch[4] == 0x6D && ch[5] == 0x76 && ch[6] == 0x68 && ch[7] == 0x64 {   // "mvhd"
                        guard (try? handle.seek(toOffset: childOffset + cHeader)) != nil,
                              let body = try? handle.read(upToCount: 32), body.count >= 20 else { return nil }
                        let version = body[0]
                        if version == 0 {
                            let timescale = readUInt32BE(body, at: 12)
                            let dur = readUInt32BE(body, at: 16)
                            guard timescale > 0, dur > 0 else { return nil }
                            return Double(dur) / Double(timescale)
                        } else if version == 1, body.count >= 32 {
                            let timescale = readUInt32BE(body, at: 20)
                            let dur = readUInt64BE(body, at: 24)
                            guard timescale > 0, dur > 0 else { return nil }
                            return Double(dur) / Double(timescale)
                        }
                        return nil
                    }
                    childOffset += cSize
                }
                return nil
            }
            offset += atomSize
        }
        return nil
    }

    /// Estimates for each subfolder one level down, and for the files right in `folder` (under its own path), from
    /// the same look at each file: the folder lists show where a big first pass comes from.
    /// Subfolders are named under `folder` as given, though the walk reports real paths (/private/var for /var).
    public static func estimates(bySubfolder candidates: [Candidate], of folder: String, options: IndexOptions,
                                 costs: Costs = Costs()) -> [String: Estimate] {
        let durations = probeDurations(candidates)
        let normFolder = FolderSelection.normalizedPath(folder)
        let prefix = normFolder.hasSuffix("/") ? normFolder : normFolder + "/"
        let realPath = FolderSelection.normalizedPath(FolderSelection.realPath(normFolder))
        let real = realPath.hasSuffix("/") ? realPath : realPath + "/"
        var groups: [String: [Candidate]] = [:]
        for file in candidates {
            let path = FolderSelection.normalizedPath(file.path)
            let rest: Substring?
            #if os(Windows)
            if let range = path.range(of: prefix, options: [.anchored, .caseInsensitive]) {
                rest = path[range.upperBound...]
            } else if let range = path.range(of: real, options: [.anchored, .caseInsensitive]) {
                rest = path[range.upperBound...]
            } else {
                rest = nil
            }
            #else
            if path.hasPrefix(prefix) {
                rest = path.dropFirst(prefix.count)
            } else if path.hasPrefix(real) {
                rest = path.dropFirst(real.count)
            } else {
                rest = nil
            }
            #endif
            let key = rest.flatMap { rest in rest.firstIndex(of: "/").map { prefix + rest[..<$0] } } ?? normFolder
            groups[key, default: []].append(file)
        }
        return groups.mapValues { estimate($0, options: options, costs: costs, durations: durations) }
    }
}
