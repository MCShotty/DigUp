// Vector math on macOS: Accelerate. Platform/Portable has plain loops for Linux and Windows.
#if canImport(Accelerate)
import Accelerate
import Foundation

private struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
}

extension Vectors {
    /// Converts `count` float16s into float32s.
    static func floats(fromHalf source: UnsafePointer<Float16>, count: Int, to destination: UnsafeMutablePointer<Float>) {
        guard count > 0 else { return }
        var from = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: source), height: 1,
                                 width: vImagePixelCount(count), rowBytes: count * 2)
        var to = vImage_Buffer(data: destination, height: 1, width: vImagePixelCount(count), rowBytes: count * 4)
        vImageConvert_Planar16FtoPlanarF(&from, &to, vImage_Flags(kvImageNoFlags))
    }

    /// `scores[i]` = the dot product of row `i` of `rows` (`count` rows of `dimension` floats) with `query`.
    static func scores(of rows: UnsafePointer<Float>, count: Int, query: UnsafePointer<Float>,
                       into scores: UnsafeMutablePointer<Float>) {
        guard count > 0 else { return }
        // AMX-accelerated matrix-vector product (beats N=1 vDSP_mmul on Apple Silicon).
        var offset = 0
        let maxChunk = Int(Int32.max) / dimension
        while offset < count {
            let chunk = min(maxChunk, count - offset)
            cblas_sgemv(CblasRowMajor, CblasNoTrans, Int32(chunk), Int32(dimension), 1.0,
                        rows + offset * dimension, Int32(dimension), query, 1, 0.0, scores + offset, 1)
            offset += chunk
        }
    }

    /// Tiled float16 matrix-vector dot product using L2-resident float32 tiles (`VectorStorage.blockRows = 128`, 384 KB)
    /// and fanning large tables across cores.
    static func scores(ofHalf rows: UnsafePointer<Float16>, count: Int, query: UnsafePointer<Float>,
                       into scores: UnsafeMutablePointer<Float>,
                       stagingBlock: UnsafeMutablePointer<Float>, stagingRows: Int) {
        guard count > 0 else { return }
        let tileRows = max(1, stagingRows)
        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)
        if count < 4096 || cores <= 1 {
            var row = 0
            while row < count {
                let n = min(tileRows, count - row)
                floats(fromHalf: rows + row * dimension, count: n * dimension, to: stagingBlock)
                Self.scores(of: stagingBlock, count: n, query: query, into: scores + row)
                row += n
            }
            return
        }
        let chunkRows = max(tileRows * 4, (count + cores * 2 - 1) / (cores * 2))
        let chunks = (count + chunkRows - 1) / chunkRows
        let rowBox = UncheckedBox(value: rows)
        let queryBox = UncheckedBox(value: query)
        let outBox = UncheckedBox(value: scores)
        DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
            let startRow = chunk * chunkRows
            let endRow = min(startRow + chunkRows, count)
            guard startRow < endRow else { return }
            let localTile = min(VectorStorage.blockRows, endRow - startRow)
            let buf = UnsafeMutablePointer<Float>.allocate(capacity: localTile * dimension)
            defer { buf.deallocate() }
            var row = startRow
            while row < endRow {
                let n = min(localTile, endRow - row)
                Self.floats(fromHalf: rowBox.value + row * dimension, count: n * dimension, to: buf)
                Self.scores(of: buf, count: n, query: queryBox.value, into: outBox.value + row)
                row += n
            }
        }
    }
}
#endif
