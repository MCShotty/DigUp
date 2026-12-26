import Foundation
#if os(Windows)
import WinSDK
#endif

/// Vectors are stored as 768 × float16 (1.5 KB each), kept that way in memory too, and scored as float32.
enum Vectors {
    static let dimension = 768

    /// True when `vector` has `dimension` elements and every element stays finite as `Float16`.
    static func isValid(_ vector: [Float]) -> Bool {
        vector.count == dimension && vector.allSatisfy { $0.isFinite && Float16($0).isFinite }
    }

    static func half(_ vector: [Float]) -> Data {
        guard isValid(vector) else {
            return Data(count: dimension * MemoryLayout<Float16>.stride)
        }
        let halves = vector.map { Float16($0) }
        return halves.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// Dequantizes a single `dimension`-element `Float16` row into `[Float]`.
    static func floatVector(fromHalf source: UnsafePointer<Float16>) -> [Float] {
        var out = [Float](repeating: 0, count: dimension)
        out.withUnsafeMutableBufferPointer { dst in
            floats(fromHalf: source, count: dimension, to: dst.baseAddress!)
        }
        return out
    }

    /// Dequantizes a `dimension × Float16` blob from SQLite into `[Float]`, validating length and finiteness.
    static func floatVector(fromHalfData data: Data) -> [Float]? {
        let expected = dimension * MemoryLayout<Float16>.stride
        guard data.count == expected else { return nil }
        var halves = [Float16](repeating: 0, count: dimension)
        _ = halves.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        var out = [Float](repeating: 0, count: dimension)
        halves.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                floats(fromHalf: src.baseAddress!, count: dimension, to: dst.baseAddress!)
            }
        }
        guard out.allSatisfy(\.isFinite) else { return nil }
        return out
    }

    /// Returns an L2-normalized copy of `vector`, or `nil` if the vector is wrong length, non-finite, or near-zero.
    static func l2Normalized(_ vector: [Float]) -> [Float]? {
        guard vector.count == dimension else { return nil }
        var sumSq: Double = 0
        for v in vector {
            guard v.isFinite else { return nil }
            let d = Double(v)
            sumSq += d * d
        }
        guard sumSq > 1e-12, sumSq.isFinite else { return nil }
        let invNorm = Float(1.0 / sumSq.squareRoot())
        guard invNorm.isFinite else { return nil }
        return vector.map { $0 * invNorm }
    }
}

/// The vectors search scores, as stored (float16), plus room to turn `blockRows` of them into float32 at a time.
/// Half the memory of keeping float32 (70,000 vectors: 108 MB instead of 215) for ~2 ms more a query (2026-10-09).
///
/// It's mmap'd so that releasing it really frees it. Malloc keeps freed large blocks in its cache: a freed 60 MB matrix
/// (20k vectors) stayed in the app's footprint even after `malloc_zone_pressure_relief` (measured 2026-10-07), while
/// `munmap` returns it at once. (VirtualAlloc and VirtualFree on Windows.)
final class VectorStorage {
    #if canImport(Accelerate)
    /// L2-friendly tile size on Apple Silicon (128 × 768 × 4 = 384 KB).
    static let blockRows = 128
    #else
    static let blockRows = 1024
    #endif
    let rows: Int
    let blockRows: Int
    let halves: UnsafeMutablePointer<Float16>   // rows × dimension
    private let raw: UnsafeMutableRawPointer
    private let bytes: Int

    #if canImport(Accelerate)
    let block: UnsafeMutablePointer<Float>      // blockRows × dimension
    #else
    // Portable fused scoring (`Vectors.scores(ofHalf:...)`) converts directly in registers/LUT and never touches
    // `block`, so allocate it lazily on demand (saving 3 MB of committed RAM per open index on Linux/Windows).
    private let blockLock = NSLock()
    private var lazyBlock: UnsafeMutablePointer<Float>?
    var block: UnsafeMutablePointer<Float> {
        blockLock.withLock {
            if let existing = lazyBlock { return existing }
            let count = blockRows * Vectors.dimension
            let ptr = UnsafeMutablePointer<Float>.allocate(capacity: count)
            ptr.initialize(repeating: 0, count: count)
            lazyBlock = ptr
            return ptr
        }
    }
    #endif

    init?(rows: Int) {
        guard rows > 0 else { return nil }
        let effectiveBlockRows = min(rows, Self.blockRows)
        let rowBytes = Vectors.dimension * MemoryLayout<Float16>.stride
        let (halfBytes, halfOverflow) = rows.multipliedReportingOverflow(by: rowBytes)
        guard !halfOverflow, halfBytes > 0 else { return nil }
        #if canImport(Accelerate)
        // 64-byte align the float32 staging tile after `halves`.
        let (alignedHalfBytes, alignOverflow) = halfBytes.addingReportingOverflow(63)
        guard !alignOverflow else { return nil }
        let blockOffset = alignedHalfBytes & ~63
        let blockBytes = effectiveBlockRows * Vectors.dimension * MemoryLayout<Float>.stride
        let (totalBytes, totalOverflow) = blockOffset.addingReportingOverflow(blockBytes)
        guard !totalOverflow, totalBytes > 0 else { return nil }
        #else
        let totalBytes = halfBytes
        #endif
        bytes = totalBytes
        #if os(Windows)
        guard let raw = VirtualAlloc(nil, SIZE_T(bytes), DWORD(MEM_COMMIT | MEM_RESERVE), DWORD(PAGE_READWRITE))
        else { return nil }
        #else
        guard let raw = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0), raw != MAP_FAILED
        else { return nil }
        #endif
        self.raw = raw
        self.rows = rows
        self.blockRows = effectiveBlockRows
        halves = raw.bindMemory(to: Float16.self, capacity: rows * Vectors.dimension)
        #if canImport(Accelerate)
        block = (raw + blockOffset).bindMemory(to: Float.self, capacity: effectiveBlockRows * Vectors.dimension)
        #endif
    }

    deinit {
        #if !canImport(Accelerate)
        if let lazyBlock {
            lazyBlock.deallocate()
        }
        #endif
        #if os(Windows)
        VirtualFree(raw, 0, DWORD(MEM_RELEASE))
        #else
        munmap(raw, bytes)
        #endif
    }
}
