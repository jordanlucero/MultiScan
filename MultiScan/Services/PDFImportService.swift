// PDFImportService may be useful for exaptation from MultiScan. PDF documents are rendered as images and passed to VisionKit.
// Based on the version from MultiScan v2.x releases

import Foundation
import PDFKit
import CoreGraphics
import CoreImage
import UniformTypeIdentifiers
import ImageIO

/// Errors that can occur during PDF import
nonisolated enum PDFImportError: LocalizedError {
    case cannotLoad
    case passwordProtected
    case noPages
    case renderingFailed(page: Int)

    var errorDescription: String? {
        switch self {
        case .cannotLoad:
            return String(localized: "The PDF file could not be opened.")
        case .passwordProtected:
            return String(localized: "Password-protected PDFs are not supported. Please unlock the document and save it without a password in Preview.")
        case .noPages:
            return String(localized: "This PDF is empty.")
        case .renderingFailed(let page):
            return String(localized: "Failed to render page \(page).")
        }
    }
}

/// Thrown out of the "Start New Project" intent as it is; the framework shows the message only of errors that say so with this protocol (a plain `LocalizedError` becomes "something went wrong").
nonisolated extension PDFImportError: CustomLocalizedStringResourceConvertible {
    var localizedStringResource: LocalizedStringResource { "\(errorDescription ?? "")" }
}

/// One page of a PDF, ready to draw on any thread.
///
/// `PDFDocument` itself stays on the task that opened it: PDFKit makes no promise about `page(at:)` being called from several threads at once (it creates its page objects lazily). What the render tasks get is the Core Graphics page underneath — `CGPDFPage` drawing *is* thread-safe — and the rotation, both read up front. The page keeps its document alive.
private nonisolated struct RenderablePage: @unchecked Sendable {
    let reference: CGPDFPage
    /// 0, 90, 180, or 270.
    let rotation: Int
}

/// Renders PDF pages to HEIC images for the OCR pipeline. Stateless; `renderPDF` is `@concurrent` so a long document never touches the main actor.
nonisolated enum PDFImportService {

    /// What rendering a PDF produced.
    struct RenderedPDF: Sendable {
        /// The pages that rendered, in page order, ready for the OCR pipeline.
        var pages: [(data: Data, fileName: String)] = []
        /// 1-based numbers of the pages that couldn't be rendered or encoded and were left out. The caller tells the user: a 300-page PDF that quietly arrives as 298 pages is a mistake nobody notices until the book is exported.
        var failedPages: [Int] = []
    }

    /// Quickly get the page count from a PDF without rendering
    /// - Parameter url: PDF file URL
    /// - Returns: Number of pages, or 0 if the PDF couldn't be loaded
    static func pageCount(for url: URL) -> Int {
        PDFDocument(url: url)?.pageCount ?? 0
    }

    /// Render all pages of a PDF to HEIC image data using parallel processing
    /// - Parameters:
    ///   - url: PDF file URL
    ///   - dpi: Rendering resolution (default 300 for good OCR quality)
    /// - Returns: the rendered pages, and the numbers of any that failed. Throws only when the PDF can't be opened or *no* page could be rendered.
    /// - Note: Always outputs HEIC for optimal size since we're creating new images, not preserving originals
    @concurrent
    static func renderPDF(at url: URL, dpi: CGFloat = 300) async throws -> RenderedPDF {
        guard let document = PDFDocument(url: url) else {
            throw PDFImportError.cannotLoad
        }

        if document.isLocked {
            throw PDFImportError.passwordProtected
        }

        let pageCount = document.pageCount
        guard pageCount > 0 else {
            throw PDFImportError.noPages
        }

        // Every page is looked up here, one after another, before anything runs in parallel (see `RenderablePage`).
        let pages: [RenderablePage?] = (0..<pageCount).map { index in
            guard let page = document.page(at: index), let reference = page.pageRef else { return nil }
            return RenderablePage(reference: reference, rotation: page.rotation)
        }

        // Each in-flight page holds a full bitmap plus the HEIC encoder's working buffers, so concurrency is bounded by memory as well as cores — iOS kills the app outright when it exceeds its limit. That leaves no crash report; with lldb attached it shows as `EXC_RESOURCE`.
        let memoryBound = Int(ProcessInfo.processInfo.physicalMemory / (2 * 1024 * 1024 * 1024))
        let maxConcurrency = max(1, min(ProcessInfo.processInfo.activeProcessorCount, 6, memoryBound))

        // Render pages in parallel using TaskGroup
        let rendered = try await withThrowingTaskGroup(of: (Int, Data?).self) { group in
            var collected = [Data?](repeating: nil, count: pageCount)
            var inFlight = 0

            for (pageIndex, page) in pages.enumerated() {
                guard let page else { continue }

                // Limit concurrency
                if inFlight >= maxConcurrency, let (finished, data) = try await group.next() {
                    collected[finished] = data
                    inFlight -= 1
                }

                group.addTask(priority: .utility) {
                    try Task.checkCancellation()
                    let data: Data? = autoreleasepool {
                        guard let cgImage = renderPage(page, dpi: dpi) else { return nil }
                        return PlatformImage.encode(cgImage, as: .heic, quality: 0.8)
                    }
                    // A long PDF's pages all wait here until the last one is done; they wait on disk, not in memory.
                    return (pageIndex, data.map(ImportScratch.spilled))
                }
                inFlight += 1
            }

            // Collect remaining
            for try await (finished, data) in group {
                collected[finished] = data
            }

            return collected
        }

        var result = RenderedPDF()
        for (pageIndex, data) in rendered.enumerated() {
            let pageNumber = pageIndex + 1
            if let data {
                result.pages.append((data: data, fileName: String(localized: "Page \(pageNumber)")))
            } else {
                result.failedPages.append(pageNumber)
            }
        }

        guard !result.pages.isEmpty else {
            throw PDFImportError.renderingFailed(page: 1)
        }
        return result
    }

    /// Shared CIContext for rotating rendered pages (thread-safe, reusable)
    private static let ciContext = CIContext()

    /// Upper bound on a rendered page's pixel count (~A3 at 300 DPI). Large-format pages (posters, plans) are rendered at a lower DPI instead of allocating hundreds of megabytes each.
    private static let maxPixelsPerPage: CGFloat = 18_000_000

    /// One side of a rendered page in pixels, or `nil` when the page box gives no usable one (empty, not a number, or longer than the whole pixel budget). Internal for the tests.
    static func pixelDimension(_ length: CGFloat) -> Int? {
        let whole = length.rounded(.down)
        guard whole.isFinite, whole >= 1, whole <= maxPixelsPerPage else { return nil }
        return Int(whole)
    }

    /// Render a single PDF page to a CGImage
    /// - Parameters:
    ///   - page: PDF page to render
    ///   - dpi: Target resolution in dots per inch
    /// - Returns: Rendered CGImage, or nil if rendering failed
    private static func renderPage(_ page: RenderablePage, dpi: CGFloat) -> CGImage? {
        let cgPDFPage = page.reference
        let pageRotation = page.rotation // 0, 90, 180, or 270
        // Get the raw (unrotated) cropBox directly from Core Graphics.
        // Provides  actual stored dimensions. Falls back to mediaBox if no cropBox is defined.
        let rawBox = cgPDFPage.getBoxRect(.cropBox)
        var scale = dpi / 72.0 // PDF points are 72 per inch
        let pixelCount = rawBox.width * rawBox.height * scale * scale
        if pixelCount > maxPixelsPerPage {
            scale *= (maxPixelsPerPage / pixelCount).squareRoot()
        }

        // The cap above bounds the page's *area*, not each side: a page box a file declares as 1e35 × 1 points still has a width far past `Int.max` after scaling, and converting that traps. Checked as floating point first, so such a page is reported as one that couldn't be rendered and the rest of the PDF comes in.
        guard let width = pixelDimension(rawBox.width * scale),
              let height = pixelDimension(rawBox.height * scale) else { return nil }

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            // Opaque: the page is drawn over white, and an alpha channel would make the HEIC encoder un-premultiply a second full-size copy.
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return nil
        }

        // Fill with white background (PDFs may have transparency)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Scale context to match DPI
        context.scaleBy(x: scale, y: scale)

        // Render into the raw (unrotated) dimensions. We counter-rotate the
        // page's intrinsic rotation so getDrawingTransform maps content 1:1
        // into our context without any fitting/letterboxing artifacts.
        // The actual rotation is applied afterwards via CIImage.oriented().
        let counterRotation = Int32((360 - pageRotation) % 360)
        let drawRect = CGRect(origin: .zero, size: rawBox.size)
        let transform = cgPDFPage.getDrawingTransform(
            .cropBox, rect: drawRect, rotate: counterRotation, preserveAspectRatio: true
        )
        context.concatenate(transform)
        context.drawPDFPage(cgPDFPage)

        guard let cgImage = context.makeImage() else { return nil }

        // Apply page rotation to the rendered image
        guard pageRotation != 0 else { return cgImage }

        let orientation: CGImagePropertyOrientation = switch pageRotation {
        case 90: .right
        case 180: .down
        case 270: .left
        default: .up
        }
        let rotated = CIImage(cgImage: cgImage).oriented(orientation)
        return ciContext.createCGImage(rotated, from: rotated.extent)
    }
}
