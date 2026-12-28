// PDFs without PDFKit (Linux, Windows): PDFium, Chromium's PDF library, prebuilt (Vendor/pdfium, scripts/fetch-vendor.sh).
// No OCR here, so a text layer that lost letters stays as it is.
#if !canImport(PDFKit)
import CPDFium
import Foundation

/// PDFium is one process-wide library and not thread-safe: every use goes through `withDocument`, under `lock`.
enum PDFium {
    static let lock = NSLock()
    private static let ready: Void = { FPDF_InitLibrary() }()

    /// Runs `body` with the document open. `locked` when it needs a password, `unreadable` when it won't open. PDFium
    /// reads through `FileReader` (any file name opens; a big file is never read whole).
    static func withDocument<T>(_ url: URL, _ body: (FPDF_DOCUMENT) throws -> T) throws -> T {
        _ = ready
        let reader = try FileReader(url)
        // PDFium counts in C's unsigned long: 4 GB at most on Windows.
        guard reader.size <= UInt64(CUnsignedLong.max) else { throw ExtractError.unreadable("too big") }
        var access = FPDF_FILEACCESS()
        access.m_FileLen = CUnsignedLong(reader.size)
        access.m_Param = reader.opaque
        access.m_GetBlock = { param, position, buffer, size in
            guard let buffer else { return 0 }
            return FileReader.from(param).read(at: UInt64(position), into: buffer, count: Int(size)) == Int(size) ? 1 : 0
        }
        return try withExtendedLifetime(reader) {   // PDFium reads through it until the document is closed
            try lock.withLock {
                guard let document = FPDF_LoadCustomDocument(&access, nil) else {
                    throw FPDF_GetLastError() == UInt(FPDF_ERR_PASSWORD) ? ExtractError.locked
                        : ExtractError.unreadable("can't open PDF")
                }
                defer { FPDF_CloseDocument(document) }
                return try body(document)
            }
        }
    }

    /// Cap extracted text per PDF page to prevent OOM on maliciously crafted pages.
    static let maxPageCharacters: Int32 = 500_000
    /// Cap PDF metadata strings at 64 KB.
    static let maxMetaBytes: CUnsignedLong = 65_536

    /// The page's text in reading order, lines ending in "\n".
    static func text(of page: FPDF_PAGE) -> String {
        guard let textPage = FPDFText_LoadPage(page) else { return "" }
        defer { FPDFText_ClosePage(textPage) }
        let rawCount = FPDFText_CountChars(textPage)
        guard rawCount > 0 else { return "" }
        let count = min(rawCount, maxPageCharacters)
        var buffer = [UInt16](repeating: 0, count: Int(count) + 1)
        let written = FPDFText_GetText(textPage, 0, count, &buffer)
        guard written > 1 else { return "" }
        let length = min(Int(written) - 1, buffer.count)
        return String(decoding: buffer[0..<length], as: UTF16.self)
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    /// Fits a page's PDF point size into a `pixels` square, rejecting non-finite, non-positive, or oversized boxes.
    static func renderDimensions(width: Double, height: Double, pixels: Int) -> (width: Int, height: Int)? {
        guard pixels > 0, width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let scale = Double(pixels) / max(width, height)
        let scaledWidth = width * scale, scaledHeight = height * scale
        guard scaledWidth.isFinite, scaledHeight.isFinite else { return nil }
        let w = max(1, Int(scaledWidth.rounded())), h = max(1, Int(scaledHeight.rounded()))
        guard w <= Int(Int32.max), h <= Int(Int32.max), Int64(w) * Int64(h) <= ImageExtractor.maxPixels else {
            return nil
        }
        return (w, h)
    }

    /// The page as a picture, fitted into a square of `pixels` (as PDFKit's thumbnail is on macOS), annotations drawn.
    static func render(_ page: FPDF_PAGE, pixels: Int) -> RGBImage? {
        let width = Double(FPDF_GetPageWidthF(page)), height = Double(FPDF_GetPageHeightF(page))
        guard let (w, h) = renderDimensions(width: width, height: height, pixels: pixels) else { return nil }
        guard let bitmap = FPDFBitmap_Create(Int32(w), Int32(h), 0) else { return nil }
        defer { FPDFBitmap_Destroy(bitmap) }
        _ = FPDFBitmap_FillRect(bitmap, 0, 0, Int32(w), Int32(h), 0xFFFF_FFFF)
        FPDF_RenderPageBitmap(bitmap, page, 0, 0, Int32(w), Int32(h), 0, FPDF_ANNOT)
        guard let buffer = FPDFBitmap_GetBuffer(bitmap) else { return nil }
        let stride = Int(FPDFBitmap_GetStride(bitmap))
        guard stride >= w * 4 else { return nil }
        let bytes = buffer.assumingMemoryBound(to: UInt8.self)   // BGRx
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        rgb.withUnsafeMutableBufferPointer { dst in
            guard let out = dst.baseAddress else { return }
            for y in 0..<h {
                let srcRow = bytes + y * stride
                let dstRow = out + y * w * 3
                var s = 0
                var d = 0
                for _ in 0..<w {
                    dstRow[d] = srcRow[s + 2]
                    dstRow[d + 1] = srcRow[s + 1]
                    dstRow[d + 2] = srcRow[s]
                    s += 4
                    d += 3
                }
            }
        }
        return RGBImage(width: w, height: h, pixels: rgb)
    }

    /// A metadata string ("Title", "Author"…), or nil when there's none.
    static func meta(_ document: FPDF_DOCUMENT, _ tag: String) -> String? {
        let size = FPDF_GetMetaText(document, tag, nil, 0)
        guard size > 2, size <= maxMetaBytes else { return nil }
        var buffer = [UInt16](repeating: 0, count: (Int(size) + 1) / 2)
        let written = FPDF_GetMetaText(document, tag, &buffer, CUnsignedLong(buffer.count * 2))
        guard written > 2 else { return nil }
        let units = min(buffer.count, Int(written) / 2)
        let text = String(decoding: buffer[0..<units].prefix { $0 != 0 }, as: UTF16.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

extension PDFExtractor {
    /// Reads the pages in `range(pageCount)` (0-based). Pages with real text become text; scans, slides and pages whose
    /// text layer came out in glyph order are rendered.
    static func pages(of url: URL, range: (Int) -> Range<Int>, minText: Int, renderPixels: Int, to folder: URL)
        throws -> (pages: [Page], total: Int, title: String?) {
        enum CollectedPage {
            case text(number: Int, text: String)
            case rendered(number: Int, text: String, garbled: String?, image: RGBImage)
        }
        let collected = try PDFium.withDocument(url) { document -> (items: [CollectedPage], total: Int, title: String?) in
            let total = Int(FPDF_GetPageCount(document))
            guard total > 0 else { return ([], 0, PDFium.meta(document, "Title")) }
            var items: [CollectedPage] = []
            for index in range(total).clamped(to: 0..<total) {
                var text = ""
                var garbled: String?
                var rendered: RGBImage?
                var skip = false
                do {
                    guard let page = FPDF_LoadPage(document, Int32(index)) else { continue }
                    defer { FPDF_ClosePage(page) }
                    text = PDFium.text(of: page).trimmingCharacters(in: .whitespacesAndNewlines)
                    switch PageTextProblem.check(text) {
                    case .lostLetters, nil:
                        if text.count >= minText {
                            items.append(.text(number: index + 1, text: text))
                            skip = true
                        }
                    case .glyphOrder:
                        (text, garbled) = ("", text)
                    }
                    if !skip {
                        rendered = PDFium.render(page, pixels: renderPixels)
                    }
                }
                if skip { continue }
                guard let image = rendered else { continue }
                items.append(.rendered(number: index + 1, text: text, garbled: garbled, image: image))
            }
            return (items, total, PDFium.meta(document, "Title"))
        }
        var pages: [Page] = []
        pages.reserveCapacity(collected.items.count)
        for item in collected.items {
            switch item {
            case .text(let number, let text):
                pages.append(Page(number: number, text: text, imagePath: nil))
            case .rendered(let number, let text, let garbled, let image):
                let out = folder.appendingPathComponent(UUID().uuidString + ".png")
                try image.write(to: out, png: true)
                pages.append(Page(number: number, text: text, imagePath: out.path, garbled: garbled))
            }
        }
        return (pages, collected.total, collected.title)
    }
}

extension PDFExtractor {
    /// Page `number` (from 1) as a JPEG for a preview, fitted into a square of `pixels`.
    static func renderPage(_ number: Int, of url: URL, pixels: Int, to out: URL) throws {
        guard number >= 1, number - 1 <= Int(Int32.max) else {
            throw ExtractError.unreadable("no page \(number)")
        }
        let image = try PDFium.withDocument(url) { document -> RGBImage in
            let total = Int(FPDF_GetPageCount(document))
            guard number <= total, let page = FPDF_LoadPage(document, Int32(number - 1)) else {
                throw ExtractError.unreadable("no page \(number)")
            }
            defer { FPDF_ClosePage(page) }
            guard let image = PDFium.render(page, pixels: pixels) else {
                throw ExtractError.unreadable("can't render page \(number)")
            }
            return image
        }
        try image.write(to: out, png: false)
    }
}

extension Estimator {
    static func pages(of path: String) -> Int {
        (try? PDFium.withDocument(URL(fileURLWithPath: path)) { max(0, Int(FPDF_GetPageCount($0))) }) ?? 1
    }
}
#endif
