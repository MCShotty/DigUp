// Vector math without Accelerate (Linux, Windows).
// Baseline x86-64 builds lack hardware F16C and FMA, so `Float(Float16)` lowers to `__extendhfsf2@plt` and
// `SIMD.addProduct` lowers to `fmaf@plt` (107.5M PLT calls per 70k-vector search). On x86-64 we use a static
// 64K Float16→Float lookup table (256 KB, L2-resident) with 4× `SIMD4<Float>` accumulators and `+= q * v`
// (native SSE2 `mulps`/`addps`, ~22× faster); on arm64 we use hardware `SIMD8<Float>(SIMD8<Float16>)` + `+= q * v`.
#if !canImport(Accelerate)
import Foundation

private struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
}

#if arch(x86_64)
private let halfToFloatLUT: [Float] = {
    var table = [Float](repeating: 0, count: 65_536)
    for bits in 0..<65_536 {
        table[bits] = Float(Float16(bitPattern: UInt16(bits)))
    }
    return table
}()
#endif

extension Vectors {
    /// Converts `count` float16s into float32s.
    static func floats(fromHalf source: UnsafePointer<Float16>, count: Int, to destination: UnsafeMutablePointer<Float>) {
        guard count > 0 else { return }
        #if arch(x86_64)
        halfToFloatLUT.withUnsafeBufferPointer { lutBuf in
            let lut = lutBuf.baseAddress!
            source.withMemoryRebound(to: UInt16.self, capacity: count) { bits in
                var index = 0
                while index + 4 <= count {
                    destination[index]     = lut[Int(bits[index])]
                    destination[index + 1] = lut[Int(bits[index + 1])]
                    destination[index + 2] = lut[Int(bits[index + 2])]
                    destination[index + 3] = lut[Int(bits[index + 3])]
                    index += 4
                }
                while index < count {
                    destination[index] = lut[Int(bits[index])]
                    index += 1
                }
            }
        }
        #else
        var index = 0
        let rawSource = UnsafeRawPointer(source)
        while index + 8 <= count {
            let values = SIMD8<Float>(rawSource.loadUnaligned(fromByteOffset: index * 2, as: SIMD8<Float16>.self))
            let dst = destination + index
            dst[0] = values[0]; dst[1] = values[1]; dst[2] = values[2]; dst[3] = values[3]
            dst[4] = values[4]; dst[5] = values[5]; dst[6] = values[6]; dst[7] = values[7]
            index += 8
        }
        while index < count {
            destination[index] = Float(source[index])
            index += 1
        }
        #endif
    }

    /// `scores[i]` = the dot product of row `i` of `rows` (`count` rows of `dimension` floats) with `query`.
    static func scores(of rows: UnsafePointer<Float>, count: Int, query: UnsafePointer<Float>,
                       into scores: UnsafeMutablePointer<Float>) {
        guard count > 0 else { return }
        #if arch(x86_64)
        let lanes = dimension / 4   // 768 = 192 × 4 = 48 × 16
        let groups = lanes / 4
        let queryLanes = (0..<lanes).map {
            UnsafeRawPointer(query).loadUnaligned(fromByteOffset: $0 * 16, as: SIMD4<Float>.self)
        }
        queryLanes.withUnsafeBufferPointer { qBuf in
            let q = qBuf.baseAddress!
            for row in 0..<count {
                let start = UnsafeRawPointer(rows + row * dimension)
                var s0 = SIMD4<Float>.zero
                var s1 = SIMD4<Float>.zero
                var s2 = SIMD4<Float>.zero
                var s3 = SIMD4<Float>.zero
                for group in 0..<groups {
                    let lane = group &* 4
                    let offset = group &* 64
                    s0 += q[lane]     * start.loadUnaligned(fromByteOffset: offset, as: SIMD4<Float>.self)
                    s1 += q[lane + 1] * start.loadUnaligned(fromByteOffset: offset + 16, as: SIMD4<Float>.self)
                    s2 += q[lane + 2] * start.loadUnaligned(fromByteOffset: offset + 32, as: SIMD4<Float>.self)
                    s3 += q[lane + 3] * start.loadUnaligned(fromByteOffset: offset + 48, as: SIMD4<Float>.self)
                }
                scores[row] = ((s0 + s1) + (s2 + s3)).sum()
            }
        }
        #else
        let lanes = dimension / 8   // 768 = 96 × 8 = 24 × 32
        let groups = lanes / 4
        let queryLanes = (0..<lanes).map {
            UnsafeRawPointer(query).loadUnaligned(fromByteOffset: $0 * 32, as: SIMD8<Float>.self)
        }
        queryLanes.withUnsafeBufferPointer { qBuf in
            let q = qBuf.baseAddress!
            for row in 0..<count {
                let start = UnsafeRawPointer(rows + row * dimension)
                var s0 = SIMD8<Float>.zero
                var s1 = SIMD8<Float>.zero
                var s2 = SIMD8<Float>.zero
                var s3 = SIMD8<Float>.zero
                for group in 0..<groups {
                    let lane = group &* 4
                    let offset = group &* 128
                    s0 += q[lane]     * start.loadUnaligned(fromByteOffset: offset, as: SIMD8<Float>.self)
                    s1 += q[lane + 1] * start.loadUnaligned(fromByteOffset: offset + 32, as: SIMD8<Float>.self)
                    s2 += q[lane + 2] * start.loadUnaligned(fromByteOffset: offset + 64, as: SIMD8<Float>.self)
                    s3 += q[lane + 3] * start.loadUnaligned(fromByteOffset: offset + 96, as: SIMD8<Float>.self)
                }
                scores[row] = ((s0 + s1) + (s2 + s3)).sum()
            }
        }
        #endif
    }

    /// Fused float16 matrix-vector dot product: converts float16s directly inside the 4-accumulator dot-product loop
    /// without spilling a float32 staging buffer to L3, hoisting `query` lanes once across all rows and fanning large
    /// tables across CPU cores.
    static func scores(ofHalf rows: UnsafePointer<Float16>, count: Int, query: UnsafePointer<Float>,
                       into scores: UnsafeMutablePointer<Float>) {
        guard count > 0 else { return }
        #if arch(x86_64)
        let lanes = dimension / 4   // 768 = 192 × 4 = 48 × 16
        let queryLanes = (0..<lanes).map {
            UnsafeRawPointer(query).loadUnaligned(fromByteOffset: $0 * 16, as: SIMD4<Float>.self)
        }
        #else
        let lanes = dimension / 8   // 768 = 96 × 8 = 24 × 32
        let queryLanes = (0..<lanes).map {
            UnsafeRawPointer(query).loadUnaligned(fromByteOffset: $0 * 32, as: SIMD8<Float>.self)
        }
        #endif

        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)
        if count < 2048 || cores <= 1 {
            scoreHalfRange(0, count, rows, scores, queryLanes: queryLanes)
            return
        }
        let chunkRows = max(512, (count + cores * 2 - 1) / (cores * 2))
        let chunks = (count + chunkRows - 1) / chunkRows
        let rowBox = UncheckedBox(value: rows)
        let outBox = UncheckedBox(value: scores)
        DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
            let startRow = chunk * chunkRows
            let endRow = min(startRow + chunkRows, count)
            Self.scoreHalfRange(startRow, endRow, rowBox.value, outBox.value, queryLanes: queryLanes)
        }
    }

    #if arch(x86_64)
    private static func scoreHalfRange(_ startRow: Int, _ endRow: Int, _ rowBase: UnsafePointer<Float16>,
                                       _ outBase: UnsafeMutablePointer<Float>, queryLanes: [SIMD4<Float>]) {
        let rowCount = endRow - startRow
        guard rowCount > 0 else { return }
        let groups = (dimension / 4) / 4   // 768 = 192 × 4 = 48 × 16
        halfToFloatLUT.withUnsafeBufferPointer { lutBuf in
            let lut = lutBuf.baseAddress!
            queryLanes.withUnsafeBufferPointer { qBuf in
                let q = qBuf.baseAddress!
                (rowBase + startRow * dimension).withMemoryRebound(to: UInt16.self, capacity: rowCount * dimension) { bitsBase in
                    for offsetRow in 0..<rowCount {
                        let rowPtr = bitsBase + offsetRow &* dimension
                        var s0 = SIMD4<Float>.zero
                        var s1 = SIMD4<Float>.zero
                        var s2 = SIMD4<Float>.zero
                        var s3 = SIMD4<Float>.zero
                        for group in 0..<groups {
                            let lane = group &* 4
                            let o = group &* 16
                            let v0 = SIMD4<Float>(
                                lut[Int(rowPtr[o])],
                                lut[Int(rowPtr[o &+ 1])],
                                lut[Int(rowPtr[o &+ 2])],
                                lut[Int(rowPtr[o &+ 3])]
                            )
                            let v1 = SIMD4<Float>(
                                lut[Int(rowPtr[o &+ 4])],
                                lut[Int(rowPtr[o &+ 5])],
                                lut[Int(rowPtr[o &+ 6])],
                                lut[Int(rowPtr[o &+ 7])]
                            )
                            let v2 = SIMD4<Float>(
                                lut[Int(rowPtr[o &+ 8])],
                                lut[Int(rowPtr[o &+ 9])],
                                lut[Int(rowPtr[o &+ 10])],
                                lut[Int(rowPtr[o &+ 11])]
                            )
                            let v3 = SIMD4<Float>(
                                lut[Int(rowPtr[o &+ 12])],
                                lut[Int(rowPtr[o &+ 13])],
                                lut[Int(rowPtr[o &+ 14])],
                                lut[Int(rowPtr[o &+ 15])]
                            )
                            s0 += q[lane]     * v0
                            s1 += q[lane &+ 1] * v1
                            s2 += q[lane &+ 2] * v2
                            s3 += q[lane &+ 3] * v3
                        }
                        outBase[startRow &+ offsetRow] = ((s0 + s1) + (s2 + s3)).sum()
                    }
                }
            }
        }
    }
    #else
    private static func scoreHalfRange(_ startRow: Int, _ endRow: Int, _ rowBase: UnsafePointer<Float16>,
                                       _ outBase: UnsafeMutablePointer<Float>, queryLanes: [SIMD8<Float>]) {
        let groups = (dimension / 8) / 4   // 768 = 96 × 8 = 24 × 32
        queryLanes.withUnsafeBufferPointer { qBuf in
            let q = qBuf.baseAddress!
            for row in startRow..<endRow {
                let start = UnsafeRawPointer(rowBase + row * dimension)
                var s0 = SIMD8<Float>.zero
                var s1 = SIMD8<Float>.zero
                var s2 = SIMD8<Float>.zero
                var s3 = SIMD8<Float>.zero
                for group in 0..<groups {
                    let lane = group &* 4
                    let offset = group &* 64
                    let v0 = SIMD8<Float>(start.loadUnaligned(fromByteOffset: offset, as: SIMD8<Float16>.self))
                    let v1 = SIMD8<Float>(start.loadUnaligned(fromByteOffset: offset + 16, as: SIMD8<Float16>.self))
                    let v2 = SIMD8<Float>(start.loadUnaligned(fromByteOffset: offset + 32, as: SIMD8<Float16>.self))
                    let v3 = SIMD8<Float>(start.loadUnaligned(fromByteOffset: offset + 48, as: SIMD8<Float16>.self))
                    s0 += q[lane]     * v0
                    s1 += q[lane + 1] * v1
                    s2 += q[lane + 2] * v2
                    s3 += q[lane + 3] * v3
                }
                outBase[row] = ((s0 + s1) + (s2 + s3)).sum()
            }
        }
    }
    #endif
}
#endif
