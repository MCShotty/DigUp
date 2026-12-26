// The extractors on macOS: ImageIO, Vision, PDFKit and the Cocoa text system. Platform/Portable has the same names for
// Linux and Windows.
#if canImport(AppKit)
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import Vision

extension ImageExtractor {
    /// Writes a downscaled copy for the model. ImageIO decodes straight to the thumbnail size, so a 48 MP photo never
    /// gets decoded at full resolution. HEIC, RAW, WebP and friends all work.
    /// Pictures ImageIO can't open (SVG) are drawn with AppKit (`drawn`).
    static let drawsVectorPictures = true

    static func prepare(_ url: URL, maxPixel: Int, minSide: Int, to folder: URL, png: Bool) throws -> Prepared {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) != nil
        else { return try drawn(url, maxPixel: maxPixel, minSide: minSide, to: folder, png: png) }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        guard width > 0, height > 0 else { throw ExtractError.unreadable("can't decode image") }
        guard max(width, height) >= minSide else { throw ExtractError.tooSmall(width, height) }
        let limit = min(max(1, maxPixel), 4096)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: limit,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw ExtractError.unreadable("can't decode image") }
        let out = folder.appendingPathComponent(UUID().uuidString + (png ? ".png" : ".jpg"))
        try write(thumbnail, to: out, png: png)
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        return Prepared(path: out.path, width: width, height: height,
                        taken: exif?[kCGImagePropertyExifDateTimeOriginal] as? String)
    }

    /// A picture ImageIO can't read, like an SVG: AppKit draws it, straight at the size the model needs (a vector
    /// picture has no pixels of its own: its size in points stands for them). Transparent parts come out white, as
    /// they look on a page.
    private static func drawn(_ url: URL, maxPixel: Int, minSide: Int, to folder: URL, png: Bool) throws -> Prepared {
        try autoreleasepool {
            guard let image = NSImage(contentsOf: url),
                  image.size.width.isFinite, image.size.height.isFinite,
                  image.size.width > 0, image.size.height > 0
            else { throw ExtractError.unreadable("can't read this picture") }
            let clampedWidth = min(image.size.width, CGFloat(Int32.max))
            let clampedHeight = min(image.size.height, CGFloat(Int32.max))
            let (width, height) = (Int(clampedWidth.rounded()), Int(clampedHeight.rounded()))
            guard max(width, height) >= minSide else { throw ExtractError.tooSmall(width, height) }
            let limit = CGFloat(min(max(1, maxPixel), 4096))
            let scale = limit / max(image.size.width, image.size.height)
            let scaledW = image.size.width * scale
            let scaledH = image.size.height * scale
            guard scaledW.isFinite, scaledH.isFinite else {
                throw ExtractError.unreadable("can't draw this picture")
            }
            let side = (min(4096, max(1, Int(scaledW.rounded()))), min(4096, max(1, Int(scaledH.rounded()))))
            guard let context = CGContext(data: nil, width: side.0, height: side.1, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw ExtractError.unreadable("can't draw this picture") }
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: side.0, height: side.1))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            image.draw(in: NSRect(x: 0, y: 0, width: side.0, height: side.1))
            NSGraphicsContext.restoreGraphicsState()
            guard let bitmap = context.makeImage() else { throw ExtractError.unreadable("can't draw this picture") }
            let out = folder.appendingPathComponent(UUID().uuidString + (png ? ".png" : ".jpg"))
            try write(bitmap, to: out, png: png)
            return Prepared(path: out.path, width: width, height: height, taken: nil)
        }
    }

    static func fullImage(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    static func write(_ image: CGImage, to url: URL, png: Bool) throws {
        let type = (png ? UTType.png : UTType.jpeg).identifier as CFString
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type, 1, nil) else {
            try? FileManager.default.removeItem(at: url)
            throw ExtractError.unreadable("can't write \(url.lastPathComponent)")
        }
        let properties = png ? nil : [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary
        CGImageDestinationAddImage(destination, image, properties)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: url)
            throw ExtractError.unreadable("can't encode image")
        }
    }
}

extension OCR {
    /// Text recognition runs here (Vision).
    static let isAvailable = true

    /// Apple Vision text recognition: ~0.1 s for a 1440×900 screenshot on an M4 Pro.
    /// Runs on the full-resolution image; small UI text is what screenshots are full of.
    /// Accurate beats fast here: fast saved only 8% of screenshot indexing time once OCR overlapped with embedding,
    /// read 9% fewer characters, and lost an exact lookup ("externally-managed-environment") (2026-10-07).
    static func text(in image: CGImage) -> String {
        autoreleasepool {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.automaticallyDetectsLanguage = true
            try? VNImageRequestHandler(cgImage: image).perform([request])
            return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
        }
    }

    /// Accurate recognition reads Arabic on this system (macOS 15 and later).
    static let readsArabic: Bool = {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        return (try? request.supportedRecognitionLanguages())?.contains { $0.hasPrefix("ar") } ?? false
    }()

    /// The text in the image at `url`, for keyword search (read at full resolution).
    static func text(ofImageAt url: URL) -> String {
        autoreleasepool {
            ImageExtractor.fullImage(url).map(text(in:)) ?? ""
        }
    }
}

extension PDFExtractor {
    /// Reads the pages in `range(pageCount)` (0-based). Pages with real text become text; scans and slides are
    /// rendered. Text layers PDFKit reads garbled are replaced: by OCR where letters were lost (Arabic ligatures), by
    /// the rendered page where the words came out in glyph order (Bengali, which OCR can't read). On the multilingual
    /// eval (2026-10-08), a glyph-order page as picture + garbled-text vector beat the picture alone: R@1 0.75 vs 0.73,
    /// MRR 0.84 vs 0.81 (an English query for a Bengali page found it only through the text vector).
    static func pages(of url: URL, range: (Int) -> Range<Int>, minText: Int, renderPixels: Int, to folder: URL)
        throws -> (pages: [Page], total: Int, title: String?) {
        guard let document = PDFDocument(url: url) else { throw ExtractError.unreadable("can't open PDF") }
        if document.isLocked { throw ExtractError.locked }
        var pages: [Page] = []
        for index in range(document.pageCount).clamped(to: 0..<document.pageCount) {
            try autoreleasepool {
                guard let page = document.page(at: index) else { return }
                var text = (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                var garbled: String?
                switch PageTextProblem.check(text) {
                case .lostLetters:
                    // OCR's reading replaces the text layer only when it's real Arabic; otherwise the layer stays as it is.
                    if OCR.readsArabic, let image = render(page, pixels: 2000) {
                        let read = OCR.text(in: image).trimmingCharacters(in: .whitespacesAndNewlines)
                        if read.count >= minText, PageTextProblem.check(read) == nil,
                           read.unicodeScalars.contains(where: { Script.arabic.contains($0.value) }) {
                            pages.append(Page(number: index + 1, text: read, imagePath: nil, ocr: true))
                            return
                        }
                    }
                    if text.count >= minText {
                        pages.append(Page(number: index + 1, text: text, imagePath: nil))
                        return
                    }
                case .glyphOrder:
                    (text, garbled) = ("", text)
                case nil:
                    if text.count >= minText {
                        pages.append(Page(number: index + 1, text: text, imagePath: nil))
                        return
                    }
                }
                guard let image = render(page, pixels: renderPixels) else { return }
                let out = folder.appendingPathComponent(UUID().uuidString + ".png")
                try ImageExtractor.write(image, to: out, png: true)
                // A scan, or a page that's mostly a picture: its words come from OCR, for keyword search only (an invoice
                // number on a scan, as on a screenshot), and its meaning stays the picture's vector. Not for a text layer
                // that came out in glyph order (Bengali), which OCR can't read either.
                var ocr = false
                if garbled == nil {
                    let read = OCR.text(in: image).trimmingCharacters(in: .whitespacesAndNewlines)
                    if read.count > text.count { (text, ocr) = (read, true) }
                }
                pages.append(Page(number: index + 1, text: text, imagePath: out.path, ocr: ocr, garbled: garbled))
            }
        }
        let title = title(of: document)
        return (pages, document.pageCount, title)
    }

    /// Reads only the PDF's `/Title` entry. `PDFDocument.documentAttributes` converts every `/Info` entry into an
    /// NSDictionary; PDFKit can raise an uncaught NSException during that enumeration for some PDFs, which terminates
    /// the indexing helper instead of letting the file be marked failed. A typed CoreGraphics lookup avoids converting
    /// unrelated metadata and keeps that one file from stopping the queue.
    private static func title(of document: PDFDocument) -> String? {
        guard let info = document.documentRef?.info else { return nil }
        var pdfTitle: CGPDFStringRef?
        guard CGPDFDictionaryGetString(info, "Title", &pdfTitle), let pdfTitle,
              let raw = CGPDFStringCopyTextString(pdfTitle) else { return nil }
        let trimmed = (raw as String).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Page `number` (from 1) as a JPEG for a preview, fitted into a square of `pixels`.
    static func renderPage(_ number: Int, of url: URL, pixels: Int, to out: URL) throws {
        try autoreleasepool {
            guard let document = PDFDocument(url: url) else { throw ExtractError.unreadable("can't open PDF") }
            if document.isLocked { throw ExtractError.locked }
            guard number >= 1, number <= document.pageCount else {
                throw ExtractError.unreadable("no page \(number)")
            }
            guard let page = document.page(at: number - 1), let image = render(page, pixels: pixels)
            else { throw ExtractError.unreadable("no page \(number)") }
            try ImageExtractor.write(image, to: out, png: false)
        }
    }

    /// The page as a picture, fitted into a square of `pixels`.
    static func render(_ page: PDFPage, pixels: Int) -> CGImage? {
        let side = CGFloat(min(max(1, pixels), 4096))
        return page.thumbnail(of: NSSize(width: side, height: side), for: .mediaBox)
            .cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
}

extension DocExtractor {
    /// rtf/docx/doc/odt through the Cocoa text system. (Cocoa's HTML import runs WebKit and must be on the main thread;
    /// the app indexes on a background queue, so HTML is stripped by hand in `plainText`.)
    static func richText(of url: URL, type ext: String) throws -> String {
        switch ext {
        case "docx":
            // Enforce zip entry caps and detect zip-level encryption before handing to Cocoa.
            let zip = try ZipArchive(url)
            let main = try OfficeText.mainPart(zip, default: "word/document.xml")
            _ = try zip.required(main)
        case "odt":
            let zip = try ZipArchive(url)
            if try OfficeText.isEncryptedOpenDocument(zip) { throw ExtractError.locked }
            _ = try zip.required("content.xml")
        case "rtf", "doc":
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value,
               size > Int64(maxTextBytes) {
                throw ExtractError.unreadable("\(url.lastPathComponent) is \(size >> 20) MB, more than is read")
            }
        default:
            break
        }
        let type: NSAttributedString.DocumentType
        switch ext {
        case "docx": type = .officeOpenXML
        case "doc": type = .docFormat
        case "odt": type = .openDocument
        default: type = .rtf
        }
        return try autoreleasepool {
            try NSAttributedString(url: url, options: [.documentType: type], documentAttributes: nil).string
        }
    }
}
#endif
