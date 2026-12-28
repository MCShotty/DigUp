import AppKit
import QuickLookThumbnailing

/// Result thumbnails from Quick Look (the system caches them across apps). Rows ask only when SwiftUI creates them,
/// so only visible rows cost anything, and the cache is dropped when the panel closes to keep the idle app small.
final class Thumbnails {
    static let shared = Thumbnails()
    private let cache = NSCache<NSString, NSImage>()
    private var inFlight = 0
    private var waiters: [() -> Void] = []

    init() {
        cache.totalCostLimit = 24 << 20
    }

    /// Keyed by size, display scale, and modification time so Retina changes and edited files never serve stale art.
    static func cacheKey(_ url: URL, side: CGFloat, scale: CGFloat, modified: TimeInterval? = nil) -> NSString {
        let mtime = modified ?? (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? 0
        return "\(Int(side))|\(scale)|\(mtime)|\(url.path)" as NSString
    }

    func cached(_ url: URL, side: CGFloat, scale: CGFloat, modified: TimeInterval? = nil) -> NSImage? {
        cache.object(forKey: Self.cacheKey(url, side: side, scale: scale, modified: modified))
    }

    func load(_ url: URL, side: CGFloat, scale: CGFloat, modified: TimeInterval? = nil) async -> NSImage? {
        let key = Self.cacheKey(url, side: side, scale: scale, modified: modified)
        if let image = cache.object(forKey: key) { return image }
        inFlight += 1
        defer {
            inFlight -= 1
            if inFlight == 0 { notifyIdle() }
        }
        guard let cgImage = await Self.generate(url, side: side, scale: scale) else { return nil }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: CGFloat(cgImage.width) / scale,
                                                           height: CGFloat(cgImage.height) / scale))
        cache.setObject(image, forKey: key, cost: cgImage.bytesPerRow * cgImage.height)
        return image
    }

    /// Nonisolated: Quick Look calls back on its own queue, and a closure made on the main actor would assert there.
    private nonisolated static func generate(_ url: URL, side: CGFloat, scale: CGFloat) async -> CGImage? {
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: side, height: side), scale: scale,
                                                   representationTypes: .thumbnail)
        return await withCheckedContinuation { continuation in
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
                continuation.resume(returning: representation?.cgImage)
            }
        }
    }

    func clear() {
        cache.removeAllObjects()
    }

    /// Runs `body` once no thumbnail is loading (or after `timeout`), for debug snapshots.
    func whenIdle(timeout: TimeInterval, _ body: @escaping () -> Void) {
        var done = false
        let once = {
            guard !done else { return }
            done = true
            body()
        }
        if inFlight == 0 {
            // Give rows that just appeared a moment to ask for theirs.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self else { return once() }
                if self.inFlight == 0 { once() } else { self.waiters.append(once) }
            }
        } else {
            waiters.append(once)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { once() }
    }

    private func notifyIdle() {
        let pending = waiters
        waiters = []
        pending.forEach { $0() }
    }
}
