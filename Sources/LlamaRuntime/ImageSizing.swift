/// How the reference sizes an image for the vision encoder, so llama.cpp sees the same pixels.
///
/// mtmd (llama.cpp's multimodal library) fixes the token budget per context, and each context loads the encoder
/// weights; it also rescales only images outside its range, while the reference always fills the budget. So images are
/// resized here, and mtmd takes them as they are. Checked against Pillow bit for bit.
enum ImageSizing {
    /// transformers' Gemma 4 image processor: scale to fill `budget` soft tokens (each 3 × 3 patches of 16 px) keeping
    /// the aspect ratio, each side rounded down to a multiple of 48 px.
    static func targetSize(height: Int, width: Int, budget: Int) -> (height: Int, width: Int)? {
        guard height > 0, width > 0, budget > 0 else { return nil }   // zero/negative dims or budget would divide by zero or NaN
        let patch = 16, pooling = 3
        let maxPatches = Double(budget) * Double(pooling * pooling)
        let factor = (maxPatches * Double(patch * patch) / (Double(height) * Double(width))).squareRoot()
        let side = pooling * patch
        guard factor.isFinite else { return nil }
        let scaledHeight = (factor * Double(height) / Double(side)).rounded(.down)
        let scaledWidth = (factor * Double(width) / Double(side)).rounded(.down)
        let maxMultiple = Double(Int.max / side)
        guard scaledHeight.isFinite, scaledWidth.isFinite,
              scaledHeight <= maxMultiple, scaledWidth <= maxMultiple else { return nil }
        var targetHeight = Int(scaledHeight) * side
        var targetWidth = Int(scaledWidth) * side
        if targetHeight == 0 && targetWidth == 0 { return nil }
        let maxSide = budget <= Int.max / side ? budget * side : Int.max
        if targetHeight == 0 {
            targetHeight = side
            let ratio = width / height
            targetWidth = ratio >= maxSide / side ? maxSide : ratio * side
        } else if targetWidth == 0 {
            targetWidth = side
            let ratio = height / width
            targetHeight = ratio >= maxSide / side ? maxSide : ratio * side
        }
        return (targetHeight, targetWidth)
    }

    /// Pillow's bicubic resampling of packed RGB (a = −0.5, the kernel widened when shrinking, 22-bit fixed point):
    /// what the reference gets from PIL's Image.resize. Ported from mtmd's copy of it.
    static func resizeBicubic(_ source: UnsafePointer<UInt8>, width: Int, height: Int, toWidth: Int, toHeight: Int)
        -> [UInt8] {
        guard width > 0, height > 0, toWidth > 0, toHeight > 0 else { return [] }
        switch (toWidth != width, toHeight != height) {
        case (true, true):
            let pass = horizontal(source, width, height, toWidth)
            return pass.withUnsafeBufferPointer { vertical($0.baseAddress!, height, toWidth, toHeight) }
        case (true, false): return horizontal(source, width, height, toWidth)
        case (false, true): return vertical(source, height, width, toHeight)
        case (false, false): return Array(UnsafeBufferPointer(start: source, count: width * height * 3))
        }
    }

    private static let precision: Int32 = 22

    private static func filter(_ value: Double) -> Double {
        let x = abs(value), a = -0.5
        if x < 1 { return ((a + 2) * x - (a + 3)) * x * x + 1 }
        if x < 2 { return (((x - 5) * x + 8) * x - 4) * a }
        return 0
    }

    /// For each output pixel: the first contributing input pixel, how many contribute, and their weights.
    private static func coefficients(_ inSize: Int, _ outSize: Int) -> (bounds: [Int], weights: [Int32], size: Int) {
        let scale = Double(inSize) / Double(outSize)
        let filterScale = max(scale, 1)
        let support = 2 * filterScale
        let size = Int(support.rounded(.up)) * 2 + 1
        var bounds = [Int](repeating: 0, count: outSize * 2)
        var weights = [Int32](repeating: 0, count: outSize * size)
        var row = [Double](repeating: 0, count: size)
        for out in 0..<outSize {
            let center = (Double(out) + 0.5) * scale
            let first = max(Int(center - support + 0.5), 0)
            let count = min(Int(center + support + 0.5), inSize) - first
            var total = 0.0
            for x in 0..<size {
                row[x] = x < count ? filter((Double(x + first) - center + 0.5) / filterScale) : 0
                total += row[x]
            }
            for x in 0..<size {
                let weight = x < count && total != 0 ? row[x] / total : row[x]
                weights[out * size + x] = Int32(weight * Double(1 << precision) + (weight < 0 ? -0.5 : 0.5))
            }
            bounds[out * 2] = first
            bounds[out * 2 + 1] = count
        }
        return (bounds, weights, size)
    }

    @inline(__always)
    private static func clip(_ value: Int32) -> UInt8 { UInt8(clamping: value >> precision) }

    private static func horizontal(_ src: UnsafePointer<UInt8>, _ inWidth: Int, _ rows: Int, _ outWidth: Int)
        -> [UInt8] {
        let (bounds, weights, size) = coefficients(inWidth, outWidth)
        let half: Int32 = 1 << (precision - 1)
        let outCount = outWidth * rows * 3
        return [UInt8](unsafeUninitializedCapacity: outCount) { outBuf, initializedCount in
            guard let outBase = outBuf.baseAddress else {
                initializedCount = 0
                return
            }
            bounds.withUnsafeBufferPointer { boundsBuf in
                weights.withUnsafeBufferPointer { weightsBuf in
                    let bPtr = boundsBuf.baseAddress!
                    let wPtr = weightsBuf.baseAddress!
                    let inStride = inWidth * 3
                    let outStride = outWidth * 3
                    for y in 0..<rows {
                        let srcRow = src + y * inStride
                        var dst = outBase + y * outStride
                        for x in 0..<outWidth {
                            let first = bPtr[x * 2]
                            let count = bPtr[x * 2 + 1]
                            var p = srcRow + first * 3
                            var w = wPtr + x * size
                            var r = half, g = half, b = half
                            for _ in 0..<count {
                                let wt = w.pointee
                                r &+= Int32(p[0]) &* wt
                                g &+= Int32(p[1]) &* wt
                                b &+= Int32(p[2]) &* wt
                                p += 3
                                w += 1
                            }
                            dst[0] = clip(r)
                            dst[1] = clip(g)
                            dst[2] = clip(b)
                            dst += 3
                        }
                    }
                }
            }
            initializedCount = outCount
        }
    }

    private static func vertical(_ src: UnsafePointer<UInt8>, _ inHeight: Int, _ rowWidth: Int, _ outHeight: Int)
        -> [UInt8] {
        let (bounds, weights, size) = coefficients(inHeight, outHeight)
        let stride = rowWidth * 3
        let half: Int32 = 1 << (precision - 1)
        let vecCount = stride / 8
        let vecLimit = vecCount * 8
        let tailCount = stride - vecLimit
        var vecSums = [SIMD8<Int32>](repeating: .zero, count: max(1, vecCount))
        var tailSums = [Int32](repeating: 0, count: max(1, tailCount))
        let outCount = stride * outHeight
        return [UInt8](unsafeUninitializedCapacity: outCount) { outBuf, initializedCount in
            guard let outBase = outBuf.baseAddress else {
                initializedCount = 0
                return
            }
            bounds.withUnsafeBufferPointer { boundsBuf in
                weights.withUnsafeBufferPointer { weightsBuf in
                    vecSums.withUnsafeMutableBufferPointer { vecBuf in
                        tailSums.withUnsafeMutableBufferPointer { tailBuf in
                            let bPtr = boundsBuf.baseAddress!
                            let wPtr = weightsBuf.baseAddress!
                            let vPtr = vecBuf.baseAddress!
                            let tPtr = tailBuf.baseAddress!
                            let initVec = SIMD8<Int32>(repeating: half)
                            for y in 0..<outHeight {
                                for v in 0..<vecCount { vPtr[v] = initVec }
                                for t in 0..<tailCount { tPtr[t] = half }
                                let first = bPtr[y * 2]
                                let count = bPtr[y * 2 + 1]
                                let wRow = wPtr + y * size
                                for k in 0..<count {
                                    let row = src + (first + k) * stride
                                    let w = wRow[k]
                                    let wVec = SIMD8<Int32>(repeating: w)
                                    var base = 0
                                    for v in 0..<vecCount {
                                        let p = SIMD8<Int32>(
                                            Int32(row[base]), Int32(row[base + 1]),
                                            Int32(row[base + 2]), Int32(row[base + 3]),
                                            Int32(row[base + 4]), Int32(row[base + 5]),
                                            Int32(row[base + 6]), Int32(row[base + 7])
                                        )
                                        vPtr[v] &+= p &* wVec
                                        base += 8
                                    }
                                    for t in 0..<tailCount {
                                        tPtr[t] &+= Int32(row[vecLimit + t]) &* w
                                    }
                                }
                                let dstRow = outBase + y * stride
                                var base = 0
                                for v in 0..<vecCount {
                                    let s = vPtr[v]
                                    dstRow[base] = clip(s[0])
                                    dstRow[base + 1] = clip(s[1])
                                    dstRow[base + 2] = clip(s[2])
                                    dstRow[base + 3] = clip(s[3])
                                    dstRow[base + 4] = clip(s[4])
                                    dstRow[base + 5] = clip(s[5])
                                    dstRow[base + 6] = clip(s[6])
                                    dstRow[base + 7] = clip(s[7])
                                    base += 8
                                }
                                for t in 0..<tailCount {
                                    dstRow[vecLimit + t] = clip(tPtr[t])
                                }
                            }
                        }
                    }
                }
            }
            initializedCount = outCount
        }
    }
}
