// Vector math without Accelerate (Linux, Windows): plain loops over SIMD8 lanes. 70,000 vectors score in a few
// milliseconds either way; `Float16` is a hardware type on x86-64 and arm64 here (it's only missing on Intel Macs).
#if !canImport(Accelerate)
import Foundation

private struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
}

extension Vectors {
    /// Converts `count` float16s into float32s.
    static func floats(fromHalf source: UnsafePointer<Float16>, count: Int, to destination: UnsafeMutablePointer<Float>) {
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
    }

    /// `scores[i]` = the dot product of row `i` of `rows` (`count` rows of `dimension` floats) with `query`.
    static func scores(of rows: UnsafePointer<Float>, count: Int, query: UnsafePointer<Float>,
                       into scores: UnsafeMutablePointer<Float>) {
        guard count > 0 else { return }
        let lanes = dimension / 8   // 768 = 96 × 8 = 24 × 32
        let groups = lanes / 4
        let queryLanes = (0..<lanes).map {
            UnsafeRawPointer(query).loadUnaligned(fromByteOffset: $0 * 32, as: SIMD8<Float>.self)
        }
        queryLanes.withUnsafeBufferPointer { q in
            for row in 0..<count {
                let start = UnsafeRawPointer(rows + row * dimension)
                var s0 = SIMD8<Float>.zero
                var s1 = SIMD8<Float>.zero
                var s2 = SIMD8<Float>.zero
                var s3 = SIMD8<Float>.zero
                for group in 0..<groups {
                    let lane = group * 4
                    let offset = group * 128
                    s0.addProduct(q[lane], start.loadUnaligned(fromByteOffset: offset, as: SIMD8<Float>.self))
                    s1.addProduct(q[lane + 1], start.loadUnaligned(fromByteOffset: offset + 32, as: SIMD8<Float>.self))
                    s2.addProduct(q[lane + 2], start.loadUnaligned(fromByteOffset: offset + 64, as: SIMD8<Float>.self))
                    s3.addProduct(q[lane + 3], start.loadUnaligned(fromByteOffset: offset + 96, as: SIMD8<Float>.self))
                }
                scores[row] = ((s0 + s1) + (s2 + s3)).sum()
            }
        }
    }

    /// Fused float16 matrix-vector dot product: converts 8 float16s to SIMD8<Float> directly inside the 4-accumulator
    /// dot-product loop without spilling a float32 staging buffer to L3, hoisting `query` lanes once across all rows
    /// and fanning large tables across CPU cores.
    static func scores(ofHalf rows: UnsafePointer<Float16>, count: Int, query: UnsafePointer<Float>,
                       into scores: UnsafeMutablePointer<Float>) {
        guard count > 0 else { return }
        let lanes = dimension / 8   // 768 = 96 × 8 = 24 × 32
        let queryLanes = (0..<lanes).map {
            UnsafeRawPointer(query).loadUnaligned(fromByteOffset: $0 * 32, as: SIMD8<Float>.self)
        }
        let chunkRows = 2048
        if count < chunkRows * 2 {
            scoreHalfRange(0, count, rows, scores, queryLanes: queryLanes)
            return
        }
        let chunks = (count + chunkRows - 1) / chunkRows
        let rowBox = UncheckedBox(value: rows)
        let outBox = UncheckedBox(value: scores)
        DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
            let startRow = chunk * chunkRows
            let endRow = min(startRow + chunkRows, count)
            Self.scoreHalfRange(startRow, endRow, rowBox.value, outBox.value, queryLanes: queryLanes)
        }
    }

    private static func scoreHalfRange(_ startRow: Int, _ endRow: Int, _ rowBase: UnsafePointer<Float16>,
                                       _ outBase: UnsafeMutablePointer<Float>, queryLanes: [SIMD8<Float>]) {
        let groups = (dimension / 8) / 4   // 768 = 96 × 8 = 24 × 32
        queryLanes.withUnsafeBufferPointer { q in
            for row in startRow..<endRow {
                let start = UnsafeRawPointer(rowBase + row * dimension)
                var s0 = SIMD8<Float>.zero
                var s1 = SIMD8<Float>.zero
                var s2 = SIMD8<Float>.zero
                var s3 = SIMD8<Float>.zero
                for group in 0..<groups {
                    let lane = group * 4
                    let offset = group * 64
                    let v0 = SIMD8<Float>(start.loadUnaligned(fromByteOffset: offset, as: SIMD8<Float16>.self))
                    let v1 = SIMD8<Float>(start.loadUnaligned(fromByteOffset: offset + 16, as: SIMD8<Float16>.self))
                    let v2 = SIMD8<Float>(start.loadUnaligned(fromByteOffset: offset + 32, as: SIMD8<Float16>.self))
                    let v3 = SIMD8<Float>(start.loadUnaligned(fromByteOffset: offset + 48, as: SIMD8<Float16>.self))
                    s0.addProduct(q[lane], v0)
                    s1.addProduct(q[lane + 1], v1)
                    s2.addProduct(q[lane + 2], v2)
                    s3.addProduct(q[lane + 3], v3)
                }
                outBase[row] = ((s0 + s1) + (s2 + s3)).sum()
            }
        }
    }
}
#endif
