//
//  PDFImportTests.swift
//  MultiScanTests
//
//  What comes out of rendering a PDF: the page as it would print, with what was filled in, typed or stamped on it — which is not part of the page itself but lies on it as annotations, and is easy to lose.
//

import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import Testing
@testable import MultiScan

@Suite("PDF import")
struct PDFImportTests {
    /// A PDF of one empty page, letter size, with a frame printed on it and, filled in or not, a form field inside the frame.
    private func pdf(cropBox: CGRect?, rotation: Int, isFilledIn: Bool) throws -> URL {
        let field = CGRect(x: 110, y: 610, width: 280, height: 40)
        let data = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        let consumer = try #require(CGDataConsumer(data: data))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &mediaBox, nil))
        context.beginPDFPage(nil)
        context.setLineWidth(4)
        context.stroke(field.insetBy(dx: -10, dy: -10))
        context.endPDFPage()
        context.closePDF()

        let document = try #require(PDFDocument(data: data as Data))
        let page = try #require(document.page(at: 0))
        if let cropBox { page.setBounds(cropBox, for: .cropBox) }
        page.rotation = rotation
        if isFilledIn {
            let widget = PDFAnnotation(bounds: field, forType: .widget, withProperties: nil)
            widget.widgetFieldType = .text
            widget.fieldName = "name"
            widget.font = .boldSystemFont(ofSize: 24)
            widget.widgetStringValue = "MMMMMM"
            page.addAnnotation(widget)
        }
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).pdf")
        #expect(document.write(to: url))
        return url
    }

    /// The upright rectangle around the dark pixels, as fractions of the picture from its upper left, and how many there are.
    private func ink(in data: Data) throws -> (box: CGRect, count: Int, size: CGSize) {
        let image = try #require(PlatformImage.processedCGImage(from: data))
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var box = CGRect.null
        var count = 0
        for y in 0..<height {
            for x in 0..<width where bytes[y * width + x] < 100 {
                count += 1
                box = box.union(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        let unit = CGRect(x: box.minX / CGFloat(width), y: box.minY / CGFloat(height), width: box.width / CGFloat(width), height: box.height / CGFloat(height))
        return (unit, count, CGSize(width: width, height: height))
    }

    @Test func everyRenderedPageIsCounted() async throws {
        let url = try pdf(cropBox: nil, rotation: 0, isFilledIn: false)
        defer { try? FileManager.default.removeItem(at: url) }
        let before = PDFImportService.renderedPageCount
        _ = try await PDFImportService.renderPDF(at: url, dpi: 72)
        // At least: other tests may be rendering at the same time.
        #expect(PDFImportService.renderedPageCount > before)
    }

    @Test("What was filled in is on the page, inside its frame, however the page is turned or cut", arguments: [0, 90, 180, 270], [nil, CGRect(x: 50, y: 80, width: 500, height: 650)] as [CGRect?])
    func filledInFieldsAreRendered(rotation: Int, cropBox: CGRect?) async throws {
        let empty = try pdf(cropBox: cropBox, rotation: rotation, isFilledIn: false)
        let filled = try pdf(cropBox: cropBox, rotation: rotation, isFilledIn: true)
        defer { for url in [empty, filled] { try? FileManager.default.removeItem(at: url) } }

        let emptyPage = try await PDFImportService.renderPDF(at: empty, dpi: 72)
        let filledPage = try await PDFImportService.renderPDF(at: filled, dpi: 72)
        #expect(emptyPage.failedPages.isEmpty && filledPage.failedPages.isEmpty)
        let printed = try #require(emptyPage.pages.first), complete = try #require(filledPage.pages.first)
        let before = try ink(in: printed.data), after = try ink(in: complete.data)

        #expect(after.size == before.size)
        #expect(after.count > before.count + 100)
        // The two are drawn in different ways, and have to agree about where the page is: the frame is the outermost ink on both, in the same place.
        #expect(abs(after.box.minX - before.box.minX) < 0.01 && abs(after.box.minY - before.box.minY) < 0.01)
        #expect(abs(after.box.maxX - before.box.maxX) < 0.01 && abs(after.box.maxY - before.box.maxY) < 0.01)
    }
}
