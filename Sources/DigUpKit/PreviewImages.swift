import Foundation

/// Pictures for a shell's previews and thumbnails (`digup search-service`'s render op): a PDF's page, a video's frame at
/// a moment, or a picture a web view can't show (HEIC off macOS, RAW), as JPEG.
public enum PreviewImages {
    public enum Kind: String, Sendable {
        case pdf, video, image
    }

    /// Writes the picture into `folder` and returns its path. `loc` is the page (from 1) or the second.
    public static func make(_ kind: Kind, of path: String, at loc: Double?, pixels: Int, in folder: URL) throws
        -> String {
        let pixels = min(max(1, pixels), 4096)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = URL(fileURLWithPath: path)
        if kind == .image {
            let prepared = try ImageExtractor.prepare(url, maxPixel: pixels, minSide: 0, to: folder, png: false)
            let size = (try? FileManager.default.attributesOfItem(atPath: prepared.path)[.size] as? NSNumber)?.int64Value ?? 0
            guard size > 0 else {
                try? FileManager.default.removeItem(atPath: prepared.path)
                throw ExtractError.unreadable("preview image was empty")
            }
            return prepared.path
        }
        let out = folder.appendingPathComponent(UUID().uuidString + ".jpg")
        var succeeded = false
        defer {
            if !succeeded { try? FileManager.default.removeItem(at: out) }
        }
        switch kind {
        case .pdf:
            let page: Int
            if let loc, loc.isFinite {
                let clamped = min(Double(Int32.max), max(1.0, loc))
                page = Int(clamped)
            } else {
                page = 1
            }
            try PDFExtractor.renderPage(page, of: url, pixels: pixels, to: out)
        case .video:
            let seconds: Double = if let loc, loc.isFinite { max(0, loc) } else { 0 }
            try runBlocking { try await VideoExtractor.frame(at: seconds, of: url, pixels: pixels, to: out) }
        case .image:
            break
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: out.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else {
            throw ExtractError.unreadable("preview image was empty")
        }
        succeeded = true
        return out.path
    }
}
