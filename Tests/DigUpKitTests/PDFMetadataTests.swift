import Foundation
import Testing
@testable import DigUpKit

@Suite struct PDFMetadataTests {
    @Test func invalidInfoKeyDoesNotCrashPageExtraction() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("DigUp-PDFMetadata-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let pdf = folder.appendingPathComponent("notes.pdf")
        // PDF name escapes are bytes: #FF is invalid UTF-8 and made PDFKit's documentAttributes build an NSDictionary
        // with a nil key, aborting the indexer. The title remains readable through a typed CoreGraphics lookup.
        try TextPDF.write(["Find this sentence in the extracted page."], to: pdf,
                          info: "/Title (Quarterly notes) /Bad#FF (ignored metadata)")

        let result = try PDFExtractor.pages(of: pdf, range: { total in 0..<total }, minText: 1, renderPixels: 1400,
                                            to: folder.appendingPathComponent("rendered"))

        #expect(result.total == 1)
        #expect(result.title == "Quarterly notes")
        #expect(result.pages.count == 1)
        #expect(result.pages[0].text.contains("Find this sentence"))
    }

    @Test func blankAndPaddedPdfTitlesAreTrimmed() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("DigUp-PDFTitle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let renderedDir = folder.appendingPathComponent("rendered")
        try FileManager.default.createDirectory(at: renderedDir, withIntermediateDirectories: true)

        let blankPDF = folder.appendingPathComponent("blank-title.pdf")
        try TextPDF.write(["Body text on page one."], to: blankPDF, info: "/Title (   )")
        let blankResult = try PDFExtractor.pages(of: blankPDF, range: { 0..<$0 }, minText: 1, renderPixels: 400,
                                                 to: renderedDir)
        #expect(blankResult.title == nil)

        let paddedPDF = folder.appendingPathComponent("padded-title.pdf")
        try TextPDF.write(["Body text on page one."], to: paddedPDF, info: "/Title (  Trimmed Title  )")
        let paddedResult = try PDFExtractor.pages(of: paddedPDF, range: { 0..<$0 }, minText: 1, renderPixels: 400,
                                                  to: renderedDir)
        #expect(paddedResult.title == "Trimmed Title")

        #expect(throws: ExtractError.self) {
            try PDFExtractor.renderPage(2, of: paddedPDF, pixels: 400, to: folder.appendingPathComponent("out2.jpg"))
        }
    }

    #if !canImport(PDFKit)
    @Test func renderDimensionsAndZeroPagePDFDoNotCrash() throws {
        // Non-finite, non-positive, zero-pixel, and oversized (> 250 MP) dimensions must return nil instead of trapping.
        #expect(PDFium.renderDimensions(width: .infinity, height: 100, pixels: 1400) == nil)
        #expect(PDFium.renderDimensions(width: 100, height: .nan, pixels: 1400) == nil)
        #expect(PDFium.renderDimensions(width: 0, height: 100, pixels: 1400) == nil)
        #expect(PDFium.renderDimensions(width: -10, height: 100, pixels: 1400) == nil)
        #expect(PDFium.renderDimensions(width: 612, height: 792, pixels: 0) == nil)
        #expect(PDFium.renderDimensions(width: 612, height: 792, pixels: -1) == nil)
        #expect(PDFium.renderDimensions(width: 20_000, height: 20_000, pixels: 20_000) == nil)
        let normal = try #require(PDFium.renderDimensions(width: 612, height: 792, pixels: 1400))
        #expect(normal.width == 1082 && normal.height == 1400)

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("DigUp-PDFMalformed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let renderedDir = folder.appendingPathComponent("rendered")
        try FileManager.default.createDirectory(at: renderedDir, withIntermediateDirectories: true)

        // Valid zero-page PDF (with xref table) must return cleanly without range clamping traps.
        let emptyPDF = folder.appendingPathComponent("empty.pdf")
        try TextPDF.write([], to: emptyPDF)
        let emptyResult = try PDFExtractor.pages(of: emptyPDF, range: { 0..<$0 }, minText: 1, renderPixels: 1400,
                                                 to: renderedDir)
        #expect(emptyResult.total == 0)
        #expect(emptyResult.pages.isEmpty)
        #expect(Estimator.pages(of: emptyPDF.path) == 0)

        // Out-of-range page indices (0, 2, Int.max) must throw ExtractError instead of trapping Int32(number - 1).
        let onePagePDF = folder.appendingPathComponent("one.pdf")
        try TextPDF.write(["Sample page"], to: onePagePDF)
        #expect(throws: ExtractError.self) {
            try PDFExtractor.renderPage(0, of: onePagePDF, pixels: 400, to: folder.appendingPathComponent("out0.jpg"))
        }
        #expect(throws: ExtractError.self) {
            try PDFExtractor.renderPage(2, of: onePagePDF, pixels: 400, to: folder.appendingPathComponent("out2.jpg"))
        }
        #expect(throws: ExtractError.self) {
            try PDFExtractor.renderPage(Int.max, of: onePagePDF, pixels: 400,
                                        to: folder.appendingPathComponent("outMax.jpg"))
        }
        let previewOut = folder.appendingPathComponent("out1.jpg")
        try PDFExtractor.renderPage(1, of: onePagePDF, pixels: 400, to: previewOut)
        #expect(FileSystem.info(of: previewOut.path).map { $0.isRegular && $0.size > 0 } == true)
    }
    #endif
}
