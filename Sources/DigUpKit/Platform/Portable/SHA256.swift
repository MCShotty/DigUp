// SHA-256 where CryptoKit isn't there (Linux, Windows): the way CryptoKit's `SHA256` is used here (`update(data:)`,
// `finalize()`, `hash(data:)`), for checking downloads against their published checksums. FIPS 180-4, checked against
// CryptoKit's digests when it was written and by `IndexStoreTests` ("abc", a long file).
#if !canImport(CryptoKit)
import Foundation

struct SHA256 {
    private struct State {
        var h0: UInt32 = 0x6a09e667
        var h1: UInt32 = 0xbb67ae85
        var h2: UInt32 = 0x3c6ef372
        var h3: UInt32 = 0xa54ff53a
        var h4: UInt32 = 0x510e527f
        var h5: UInt32 = 0x9b05688c
        var h6: UInt32 = 0x1f83d9ab
        var h7: UInt32 = 0x5be0cd19

        mutating func compress(_ block: UnsafeRawPointer, w: UnsafeMutablePointer<UInt32>, k: UnsafePointer<UInt32>) {
            for i in 0..<16 {
                w[i] = UInt32(bigEndian: block.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self))
            }
            for i in 16..<64 {
                let w15 = w[i - 15]
                let s0 = ((w15 >> 7) | (w15 << 25)) ^ ((w15 >> 18) | (w15 << 14)) ^ (w15 >> 3)
                let w2 = w[i - 2]
                let s1 = ((w2 >> 17) | (w2 << 15)) ^ ((w2 >> 19) | (w2 << 13)) ^ (w2 >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7
            for i in 0..<64 {
                let sum1 = ((e >> 6) | (e << 26)) ^ ((e >> 11) | (e << 21)) ^ ((e >> 25) | (e << 7))
                let choice = (e & f) ^ (~e & g)
                let t1 = h &+ sum1 &+ choice &+ k[i] &+ w[i]
                let sum0 = ((a >> 2) | (a << 30)) ^ ((a >> 13) | (a << 19)) ^ ((a >> 22) | (a << 10))
                let majority = (a & b) ^ (a & c) ^ (b & c)
                let t2 = sum0 &+ majority
                h = g; g = f; f = e; e = d &+ t1
                d = c; c = b; b = a; a = t1 &+ t2
            }
            h0 &+= a; h1 &+= b; h2 &+= c; h3 &+= d
            h4 &+= e; h5 &+= f; h6 &+= g; h7 &+= h
        }
    }

    private var state = State()
    private var pending = [UInt8](repeating: 0, count: 64)   // less than a block
    private var pendingCount = 0
    private var length: UInt64 = 0                           // bytes seen

    init() {}

    static func hash(data: Data) -> [UInt8] {
        var sha = SHA256()
        sha.update(data: data)
        return sha.finalize()
    }

    mutating func update(data: Data) {
        let total = data.count
        guard total > 0 else { return }
        length &+= UInt64(total)
        var localState = state
        var localPendingCount = pendingCount
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 64) { w in
                Self.rounds.withUnsafeBufferPointer { k in
                    let wPtr = w.baseAddress!
                    let kPtr = k.baseAddress!
                    if localPendingCount > 0 {
                        let need = 64 - localPendingCount
                        if total < need {
                            pending.withUnsafeMutableBytes { dst in
                                dst.baseAddress!.advanced(by: localPendingCount).copyMemory(from: base, byteCount: total)
                            }
                            localPendingCount += total
                            return
                        }
                        pending.withUnsafeMutableBytes { dst in
                            dst.baseAddress!.advanced(by: localPendingCount).copyMemory(from: base, byteCount: need)
                        }
                        pending.withUnsafeBytes { src in
                            localState.compress(src.baseAddress!, w: wPtr, k: kPtr)
                        }
                        localPendingCount = 0
                        offset = need
                    }
                    while total - offset >= 64 {
                        localState.compress(base.advanced(by: offset), w: wPtr, k: kPtr)
                        offset += 64
                    }
                    let remaining = total - offset
                    if remaining > 0 {
                        pending.withUnsafeMutableBytes { dst in
                            dst.baseAddress!.copyMemory(from: base.advanced(by: offset), byteCount: remaining)
                        }
                        localPendingCount = remaining
                    }
                }
            }
        }
        state = localState
        pendingCount = localPendingCount
    }

    /// The digest, 32 bytes.
    func finalize() -> [UInt8] {
        var finalState = state
        var tail = [UInt8](repeating: 0, count: pendingCount < 56 ? 64 : 128)
        if pendingCount > 0 {
            for i in 0..<pendingCount { tail[i] = pending[i] }
        }
        tail[pendingCount] = 0x80
        let bits = length &* 8
        let lenOffset = tail.count - 8
        for i in 0..<8 {
            tail[lenOffset + i] = UInt8((bits >> UInt64(56 - i * 8)) & 0xFF)
        }
        withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 64) { w in
            Self.rounds.withUnsafeBufferPointer { k in
                let wPtr = w.baseAddress!
                let kPtr = k.baseAddress!
                tail.withUnsafeBytes { raw in
                    let base = raw.baseAddress!
                    finalState.compress(base, w: wPtr, k: kPtr)
                    if tail.count == 128 {
                        finalState.compress(base.advanced(by: 64), w: wPtr, k: kPtr)
                    }
                }
            }
        }
        let words = [finalState.h0, finalState.h1, finalState.h2, finalState.h3,
                     finalState.h4, finalState.h5, finalState.h6, finalState.h7]
        var digest: [UInt8] = []
        digest.reserveCapacity(32)
        for word in words {
            digest.append(UInt8((word >> 24) & 0xFF))
            digest.append(UInt8((word >> 16) & 0xFF))
            digest.append(UInt8((word >> 8) & 0xFF))
            digest.append(UInt8(word & 0xFF))
        }
        return digest
    }

    private static let rounds: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]
}
#endif
