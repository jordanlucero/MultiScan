// PDFImportService may be useful for exaptation from MultiScan. PDF documents are rendered as images and passed to VisionKit.
// Based on the version from MultiScan v2.x releases

import Foundation
import PDFKit
import CoreGraphics
import UniformTypeIdentifiers
import ImageIO
import Synchronization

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
            return String(localized: "Failed to render page \(PageDisplayLabel.numeral(page)).")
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
///
/// That page is only what is printed on it. A filled-in form field, typed text, a stamp or a signature added in Preview is an *annotation*, which only PDFKit draws. A page that has any is therefore drawn by `renderAnnotatedPage`, on the task that owns the document, one after another; its encoding goes to the render tasks like the rest.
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

    /// How many pages have been rendered since the app was started, whoever asked for them. Rendering a long PDF takes minutes, and until it is done this is all there is to see of it (`NewProjectProgress`).
    static var renderedPageCount: Int { renderedPages.load(ordering: .relaxed) }
    private static let renderedPages = Atomic<Int>(0)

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

        let annotatedPages = Set((0..<pageCount).filter { index in
            document.page(at: index).map(preparingAnnotations(of:)) ?? false
        })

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

                // Here, not in the task below: this is PDFKit's part, and the document's own task is this one.
                try Task.checkCancellation()
                let isAnnotated = annotatedPages.contains(pageIndex)
                let drawn = isAnnotated ? autoreleasepool { document.page(at: pageIndex).flatMap { renderAnnotatedPage($0, dpi: dpi) } } : nil

                group.addTask(priority: .utility) {
                    try Task.checkCancellation()
                    let data: Data? = autoreleasepool {
                        guard let cgImage = isAnnotated ? drawn : renderPage(page, dpi: dpi) else { return nil }
                        return PlatformImage.encode(cgImage, as: .heic, quality: 0.8)
                    }
                    renderedPages.add(1, ordering: .relaxed)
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
                result.pages.append((data: data, fileName: PageDisplayLabel.plain(number: pageNumber, total: rendered.count).short))
            } else {
                result.failedPages.append(pageNumber)
            }
        }

        guard !result.pages.isEmpty else {
            throw PDFImportError.renderingFailed(page: 1)
        }
        return result
    }

    /// Upper bound on a rendered page's pixel count (~A3 at 300 DPI). Large-format pages (posters, plans) are rendered at a lower DPI instead of allocating hundreds of megabytes each.
    private static let maxPixelsPerPage: CGFloat = 18_000_000

    /// One side of a rendered page in pixels, or `nil` when the page box gives no usable one (empty, not a number, or longer than the whole pixel budget). Internal for the tests.
    static func pixelDimension(_ length: CGFloat) -> Int? {
        let whole = length.rounded(.down)
        guard whole.isFinite, whole >= 1, whole <= maxPixelsPerPage else { return nil }
        return Int(whole)
    }

    /// A white canvas for a page whose box is `size` (in points, turned the way it will be drawn), scaled so that a point is a point. `nil` when the box gives no usable size.
    private static func canvas(for size: CGSize, dpi: CGFloat) -> CGContext? {
        var scale = dpi / 72.0 // PDF points are 72 per inch
        let pixelCount = size.width * size.height * scale * scale
        if pixelCount > maxPixelsPerPage {
            scale *= (maxPixelsPerPage / pixelCount).squareRoot()
        }

        // The cap above bounds the page's *area*, not each side: a page box a file declares as 1e35 × 1 points still has a width far past `Int.max` after scaling, and converting that traps. Checked as floating point first, so such a page is reported as one that couldn't be rendered and the rest of the PDF comes in.
        guard let width = pixelDimension(size.width * scale),
              let height = pixelDimension(size.height * scale) else { return nil }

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
        return context
    }

    /// Whether `page` has annotations that belong in its picture. Those that don't are turned off, in the document in memory only: links and pop-up windows show nothing on paper, and a note's icon stands over the text it is about.
    private static func preparingAnnotations(of page: PDFPage) -> Bool {
        var hasContent = false
        for annotation in page.annotations where annotation.shouldDisplay {
            switch annotation.type {
            case "Link", "Popup", "Text": annotation.shouldDisplay = false
            default: hasContent = true
            }
        }
        return hasContent
    }

    /// A page with its annotations, drawn by PDFKit. Unlike the drawing below, PDFKit's applies the page's rotation and the offset of its crop box itself, to the annotations as to the page — which is why the annotations can't simply be drawn on top of what `renderPage` draws.
    private static func renderAnnotatedPage(_ page: PDFPage, dpi: CGFloat) -> CGImage? {
        guard let box = page.pageRef?.getBoxRect(.cropBox) else { return nil }
        let isOnItsSide = page.rotation % 180 != 0
        guard let context = canvas(for: isOnItsSide ? CGSize(width: box.height, height: box.width) : box.size, dpi: dpi) else { return nil }
        page.draw(with: .cropBox, to: context)
        return context.makeImage()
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
        guard let context = canvas(for: rawBox.size, dpi: dpi) else { return nil }

        // Render into the raw (unrotated) dimensions. We counter-rotate the
        // page's intrinsic rotation so getDrawingTransform maps content 1:1
        // into our context without any fitting/letterboxing artifacts.
        // The actual rotation is applied afterwards.
        let counterRotation = Int32((360 - pageRotation) % 360)
        let drawRect = CGRect(origin: .zero, size: rawBox.size)
        let transform = cgPDFPage.getDrawingTransform(
            .cropBox, rect: drawRect, rotate: counterRotation, preserveAspectRatio: true
        )
        context.concatenate(transform)
        context.drawPDFPage(cgPDFPage)

        guard let cgImage = context.makeImage() else { return nil }

        // Apply page rotation to the rendered image
        return PlatformImage.rotated(cgImage, clockwise: pageRotation)
    }
}
