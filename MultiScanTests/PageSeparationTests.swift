//
//  PageSeparationTests.swift
//  MultiScanTests
//
//  Smart Separate's storage model and its after-import paths: normalized geometry, the crop-aware image pipeline, separating a two-page scan into two pages that share it, rejoining them, and reading a page again.
//
//  The separation tests run the real pipeline (Vision included) on a synthetic open-book image, so they exercise what the app does rather than a mock of it.
//

import Foundation
import SwiftData
import Testing
import CoreGraphics
import ImageIO
@testable import MultiScan

@Suite("Page separation")
struct PageSeparationTests {
    let container = Fixtures.container()

    private func close(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 0.0001) -> Bool {
        abs(a.minX - b.minX) < tolerance && abs(a.minY - b.minY) < tolerance && abs(a.width - b.width) < tolerance && abs(a.height - b.height) < tolerance
    }

    // MARK: Geometry

    @Test func rotationMapsRectanglesTheWayTheImageTurns() {
        // A box in the top-left corner of the upright image…
        let box = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1)
        // …is in the top-right after a clockwise quarter turn.
        #expect(close(NormalizedGeometry.rotated(box, clockwise: 90), CGRect(x: 0.7, y: 0.1, width: 0.1, height: 0.3)))
        #expect(close(NormalizedGeometry.rotated(box, clockwise: 180), CGRect(x: 0.6, y: 0.7, width: 0.3, height: 0.1)))
        #expect(close(NormalizedGeometry.rotated(box, clockwise: 270), CGRect(x: 0.2, y: 0.6, width: 0.1, height: 0.3)))
        #expect(close(NormalizedGeometry.rotated(box, clockwise: 0), box))
        for degrees in [0, 90, 180, 270] {
            #expect(close(NormalizedGeometry.unrotated(NormalizedGeometry.rotated(box, clockwise: degrees), clockwise: degrees), box))
        }
    }

    @Test func relativeAndAbsoluteAreInverses() {
        let half = CGRect(x: 0.5, y: 0, width: 0.5, height: 1)
        let capture = CGRect(x: 0.6, y: 0.4, width: 0.2, height: 0.2)
        let inHalf = NormalizedGeometry.relative(capture, to: half)
        #expect(close(inHalf, CGRect(x: 0.2, y: 0.4, width: 0.4, height: 0.2)))
        #expect(close(NormalizedGeometry.absolute(inHalf, in: half), capture))
        #expect(PageSeparationService.nearestRegion(to: CGPoint(x: 0.7, y: 0.5), among: [CGRect(x: 0, y: 0, width: 0.5, height: 1), half]) == 1)
        #expect(PageSeparationService.nearestRegion(to: CGPoint(x: 0.2, y: 0.5), among: [CGRect(x: 0, y: 0, width: 0.45, height: 1), CGRect(x: 0.55, y: 0, width: 0.45, height: 1)]) == 0)
    }

    // MARK: Image pipeline

    @Test func cropIsAppliedToTheUprightImageBeforeTheUsersRotation() throws {
        let image = Fixtures.scanImage(width: 800, height: 400, columns: [(0.1, 0.8, "WIDE")])
        let data = Fixtures.jpegData(image)
        let rightHalf = CGRect(x: 0.5, y: 0, width: 0.5, height: 1)

        let cropped = try #require(PlatformImage.processedCGImage(from: data, crop: rightHalf))
        #expect(cropped.width == 400 && cropped.height == 400)

        // A region that isn't square, so the rotation's effect on the size is visible.
        let strip = CGRect(x: 0, y: 0, width: 0.25, height: 1)
        let turned = try #require(PlatformImage.processedCGImage(from: data, crop: strip, userRotation: 90))
        #expect(turned.width == 400 && turned.height == 200)

        // No crop, no rotation: the fast path still returns the whole image.
        let whole = try #require(PlatformImage.processedCGImage(from: data))
        #expect(whole.width == 800 && whole.height == 400)
    }

    @Test func cropRespectsExifOrientation() throws {
        // Stored 800×400 with orientation 6: displayed as 400 wide × 800 tall.
        let image = Fixtures.scanImage(width: 800, height: 400, columns: [(0.1, 0.8, "TURNED")])
        let data = Fixtures.jpegData(image, exifOrientation: 6)
        let topHalf = CGRect(x: 0, y: 0, width: 1, height: 0.5)
        let cropped = try #require(PlatformImage.processedCGImage(from: data, crop: topHalf))
        #expect(cropped.width == 400 && cropped.height == 400)

        let recognition = try #require(PlatformImage.recognitionImage(from: PageImageSource(data: data, crop: nil), userRotation: 0))
        #expect(recognition.width == 400 && recognition.height == 800)
    }

    @Test func optimizingAnImageKeepsItsOrientation() throws {
        let image = Fixtures.scanImage(width: 800, height: 400, columns: [(0.1, 0.8, "PHOTO")])
        let data = Fixtures.jpegData(image, exifOrientation: 6)
        let optimized = try #require(PlatformImage.heicReencoding(data))
        let decoded = try #require(PlatformImage.decoded(optimized, maximumPixels: 1_000_000, turnedUpright: false))
        // The pixels are stored as before and the tag still says how to turn them; dropping it showed optimized phone photos sideways.
        #expect(decoded.orientation == .right)
        #expect(decoded.image.width == 800 && decoded.image.height == 400)
    }

    @Test func markingRegionsDimsEverythingButTheHighlightedPage() throws {
        // A plain white "scan".
        let context = CGContext(data: nil, width: 400, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 200))
        let scan = context.makeImage()!

        // Regions with an upper-left origin: the left page is the top-left quarter here, the right page the top-right.
        let left = CGRect(x: 0, y: 0, width: 0.5, height: 0.5)
        let right = CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5)
        let marked = try #require(PlatformImage.markingRegions([left, right], highlighted: right, accent: CGColor(red: 1, green: 0, blue: 0, alpha: 1), on: scan))
        #expect(marked.width == 400 && marked.height == 200)

        // Read pixels back (row 0 is the top row of the image).
        let bytesPerRow = marked.width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * marked.height)
        let reader = CGContext(data: &pixels, width: marked.width, height: marked.height, bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        reader.draw(marked, in: CGRect(x: 0, y: 0, width: marked.width, height: marked.height))
        func red(x: Int, y: Int) -> Int { Int(pixels[y * bytesPerRow + x * 4]) }

        #expect(red(x: 300, y: 50) > 240)   // inside the highlighted (right, top) page: untouched
        #expect(red(x: 100, y: 50) < 180)   // the other page: dimmed
        #expect(red(x: 300, y: 150) < 180)  // below both pages: dimmed — so the region really is the *top* half
    }

    // MARK: Model

    @Test func pageImageSourceFallsBackToTheSharedScan() {
        let context = container.mainContext
        let bytes = Data([1, 2, 3])
        let document = Fixtures.makeScannedProject(imageData: bytes, in: context)
        let page = Fixtures.sortedPages(of: document)[0]
        #expect(page.imageSource?.data == bytes)
        #expect(page.imageSource?.crop == nil)
        #expect(page.imageCrop == nil)
        #expect(!page.isSeparated)

        let scan = SharedScan(imageData: bytes, originalFileName: "scan.jpg", document: document)
        context.insert(scan)
        document.sharedScans?.append(scan)
        page.imageData = nil
        page.sharedScan = scan
        page.imageCrop = CGRect(x: 0, y: 0, width: 0.5, height: 1)
        #expect(page.isSeparated)
        #expect(page.imageSource?.data == bytes)
        #expect(page.imageSource?.crop == CGRect(x: 0, y: 0, width: 0.5, height: 1))

        page.imageCrop = nil
        #expect(page.cropWidth == 1 && page.cropX == 0)

        // Stored once, counted once, however many pages show it.
        let facing = Page(pageNumber: 2, text: "", imageData: nil)
        facing.document = document
        document.pages?.append(facing)
        facing.sharedScan = scan
        document.recalculateStorageSize()
        let withScan = document.cachedStorageBytes
        scan.imageData = nil
        document.recalculateStorageSize()
        #expect(withScan - document.cachedStorageBytes == Int64(bytes.count))
    }

    // MARK: Separate → rejoin (real pipeline)

    @Test(.timeLimit(.minutes(10)))
    func separatingASpreadMakesTwoPagesThatShareTheScan() async throws {
        let context = container.mainContext
        let data = Fixtures.jpegData(Fixtures.spreadImage())
        let document = Fixtures.makeScannedProject(imageData: data, text: "old text", extraPages: ["after"], in: context)
        let page = Fixtures.sortedPages(of: document)[0]
        page.sectionTitle = "Opening"
        document.printedNumbering = ResolvedPrintedNumbering.simple(startPage: 1, startValue: 41, frontMatter: .none)
            .anchored(to: Fixtures.sortedPages(of: document))

        // An illustration on the right-hand page of the spread.
        let capture = PageCapture(page: page, imageData: nil, thumbnailData: nil, normalizedRect: CGRect(x: 0.7, y: 0.4, width: 0.2, height: 0.2), pixelSize: CGSize(width: 10, height: 10))
        context.insert(capture)
        page.captures?.append(capture)

        let candidate = try #require(try await PageSeparationService.candidate(for: page))
        #expect(candidate.first.maxX <= candidate.second.minX + 0.0001)

        document.recalculateStorageSize()
        let second = try await PageSeparationService.separate(candidate, in: document, context: context)

        // The storage figure was kept by the pages that changed, and is what a full recount (which reads every image) would say.
        #expect(document.cachedStorageBytes == Self.recountedStorage(of: document))

        // Two pages where there was one; the page after them moved down.
        let pages = Fixtures.sortedPages(of: document)
        #expect(pages.count == 3 && document.totalPages == 3)
        #expect(pages[0] === page && pages[1] === second)
        #expect(pages[2].plainText == "after")
        #expect(page.splitPosition == 1 && second.splitPosition == 2)

        // One stored copy of the scan, shown by region.
        #expect(page.imageData == nil && second.imageData == nil)
        #expect(page.sharedScan === second.sharedScan)
        #expect(document.unwrappedSharedScans.count == 1)
        #expect(page.sourceImageData == data)
        let firstCrop = try #require(page.imageCrop)
        let secondCrop = try #require(second.imageCrop)
        #expect(firstCrop.maxX <= secondCrop.minX + 0.0001)
        #expect(page.thumbnailData != nil && second.thumbnailData != nil)
        #expect(page.originalFileName == "scan.jpg (1 of 2)")

        // Each page got its own half's text, not the old text and not the other half's.
        #expect(page.plainText.contains("LEFTSIDE") && !page.plainText.contains("RIGHTSIDE"))
        #expect(second.plainText.contains("RIGHTSIDE") && !second.plainText.contains("LEFTSIDE"))
        #expect(page.visionLayout != nil && second.visionLayout != nil)

        // What belonged to the page stays with the first page; the capture went with its half and is still referenced from the text.
        #expect(page.sectionTitle == "Opening" && second.sectionTitle == nil)
        #expect(page.printedPageLabel == "41" && second.printedPageLabel == "42")
        #expect(capture.page === second)
        #expect(second.unwrappedCaptures.count == 1 && page.unwrappedCaptures.isEmpty)
        #expect(InlineAttachments.captureIDs(in: second.attributedText) == [capture.uuid].compactMap { $0 })
        #expect(capture.normalizedRect.minX >= 0 && capture.normalizedRect.maxX <= 1)

        // The export cache has an entry per page, in order, matching the pages.
        let cache = try #require(TextExportCacheService.loadFreshCache(from: document))
        #expect(cache.pages.map(\.pageNumber) == [1, 2, 3])
        #expect(cache.pages[1].plainText.contains("RIGHTSIDE"))
        #expect(cache.pages[0].fileName == "scan.jpg (1 of 2)")

        // A separated page can't be separated again.
        #expect(try await PageSeparationService.candidate(for: page) == nil)

        // — Rejoin —
        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("separation")))
        state.setupNavigation(for: document)
        state.goToPage(pageNumber: 2)
        // An edit by hand, as the editor makes it: added to the text, whose reference to the illustration stays.
        let edited = NSMutableAttributedString(attributedString: second.attributedText)
        edited.append(NSAttributedString(string: "\nEDITED BY HAND", attributes: [.font: PageTextStyle.storageFont]))
        second.attributedText = edited
        TextExportCacheService.replaceEntry(for: second, in: document)

        document.recalculateStorageSize() // the hand edit above isn't a tracked change
        let secondID = try #require(second.uuid)
        let rightHalfText = second.plainText
        let leftHalfText = page.plainText
        let rejoinResult = try await PageSeparationService.rejoin(second, navigationState: state, context: context)
        let survivor = rejoinResult.survivor
        #expect(survivor === page)
        #expect(document.cachedStorageBytes == Self.recountedStorage(of: document))
        let rejoined = Fixtures.sortedPages(of: document)
        #expect(rejoined.count == 2 && document.totalPages == 2)
        #expect(rejoined[1].plainText == "after" && rejoined[1].pageNumber == 2)
        #expect(page.imageData == data && page.sharedScan == nil && page.imageCrop == nil && page.splitPosition == 0)
        #expect(document.unwrappedSharedScans.isEmpty)
        #expect(page.originalFileName == "scan.jpg")
        // Both texts, in order — including the edit — and the illustration is back on the one page.
        #expect(page.plainText.contains("LEFTSIDE") && page.plainText.contains("RIGHTSIDE") && page.plainText.contains("EDITED BY HAND"))
        #expect(page.plainText.range(of: "LEFTSIDE")!.lowerBound < page.plainText.range(of: "RIGHTSIDE")!.lowerBound)
        #expect(page.unwrappedCaptures.count == 1)
        #expect(abs(capture.normalizedRect.midX - 0.8) < 0.05)
        #expect(state.currentPage === page)
        #expect(page.printedPageLabel == "41" && rejoined[1].printedPageLabel == "42")
        let cacheAfter = try #require(TextExportCacheService.loadFreshCache(from: document))
        #expect(cacheAfter.pages.map(\.pageNumber) == [1, 2])

        // — Undo the rejoin: both pages again, each as it was, sharing the scan —
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        state.undoManager = undoManager
        undoManager.beginUndoGrouping()
        state.registerStructureChange(rejoinResult.change, actionName: "Rejoin Separated Pages")
        undoManager.endUndoGrouping()
        let joinedText = page.plainText

        undoManager.undo()
        let halves = Fixtures.sortedPages(of: document)
        #expect(halves.count == 3 && document.totalPages == 3)
        #expect(halves[0] === page && halves[2].plainText == "after" && halves[2].pageNumber == 3)
        let restored = halves[1]
        #expect(restored.uuid == secondID)
        #expect(restored.plainText == rightHalfText && page.plainText == leftHalfText)
        #expect(page.imageData == nil && restored.imageData == nil)
        #expect(page.sharedScan != nil && page.sharedScan === restored.sharedScan)
        #expect(document.unwrappedSharedScans.count == 1)
        #expect(page.sourceImageData == data)
        #expect(page.imageCrop == firstCrop && restored.imageCrop == secondCrop)
        #expect(page.splitPosition == 1 && restored.splitPosition == 2)
        #expect(page.originalFileName == "scan.jpg (1 of 2)" && restored.originalFileName == "scan.jpg (2 of 2)")
        // The illustration is back on the half it was cut from, and that half's text still refers to it.
        #expect(restored.unwrappedCaptures.count == 1 && page.unwrappedCaptures.isEmpty)
        #expect(InlineAttachments.captureIDs(in: restored.attributedText) == [capture.uuid].compactMap { $0 })
        #expect(page.printedPageLabel == "41" && restored.printedPageLabel == "42")
        #expect(document.cachedStorageBytes == Self.recountedStorage(of: document))
        let cacheUndone = try #require(TextExportCacheService.loadFreshCache(from: document))
        #expect(cacheUndone.pages.map(\.pageNumber) == [1, 2, 3])
        #expect(cacheUndone.pages[1].plainText == rightHalfText)

        // — Redo: one page again, with the text it had —
        #expect(undoManager.redoActionName == "Rejoin Separated Pages")
        undoManager.redo()
        #expect(Fixtures.sortedPages(of: document).count == 2 && document.totalPages == 2)
        #expect(page.imageData == data && page.sharedScan == nil && page.splitPosition == 0)
        #expect(document.unwrappedSharedScans.isEmpty)
        #expect(page.plainText == joinedText)
        #expect(page.unwrappedCaptures.count == 1)
        #expect(undoManager.canUndo)
    }

    /// What `recalculateStorageSize()` makes of the project, leaving the stored figure as it was.
    private static func recountedStorage(of document: Document) -> Int64 {
        let kept = document.cachedStorageBytes
        document.recalculateStorageSize()
        defer { document.cachedStorageBytes = kept }
        return document.cachedStorageBytes
    }

    @Test(.timeLimit(.minutes(10)))
    func aSinglePageIsNotACandidateButCanBeSplitByHandAndReadAgain() async throws {
        let context = container.mainContext
        let image = Fixtures.scanImage(width: 1300, height: 1650, columns: [(0.1, 0.8, "ONLYPAGE HEADING")])
        let document = Fixtures.makeScannedProject(imageData: Fixtures.jpegData(image), text: "stale", in: context)
        let page = Fixtures.sortedPages(of: document)[0]

        #expect(try await PageSeparationService.candidate(for: page) == nil)
        let manual = try #require(PageSeparationService.middleSplit(for: page))
        #expect(manual.first.maxX == 0.5 && manual.second.minX == 0.5)

        // Reading the page again replaces stale text and refreshes the stored layout and provenance.
        // Apple Vision explicitly: the default argument is this Mac's Debug OCR Engine setting, which a test must not depend on.
        try await PageRecognitionService.recognizeAgain(page, configuration: .default)
        #expect(page.plainText.contains("ONLYPAGE"))
        #expect(page.visionTranscript?.contains("ONLYPAGE") == true)
        #expect(page.ocrEngine == "vision")
        #expect(!PageRecognitionService.textCameFromModel(page))
        #expect(TextExportCacheService.loadFreshCache(from: document)?.pages.first?.plainText.contains("ONLYPAGE") == true)

        // "Restore Apple Vision Text" puts the stored transcript back over whatever is there.
        page.attributedText = NSAttributedString(string: "model output")
        page.ocrEngine = "server:some-model"
        #expect(PageRecognitionService.textCameFromModel(page))
        try await PageRecognitionService.restoreVisionText(page)
        #expect(page.plainText.contains("ONLYPAGE") && page.ocrEngine == "vision")
    }

    /// The stored text can't be read, and the plain copy beside it is all that is left of what was typed.
    @Test func undoingAReadingBringsBackTextOfWhichOnlyThePlainCopyIsLeft() async throws {
        let context = container.mainContext
        let page = try #require(Fixtures.makeProject(texts: ["placeholder"], in: context).unwrappedPages.first)
        page.richTextData = Data([1, 2, 3])
        page.plainText = "corrected by hand"
        page.visionTranscript = "as read"
        let capture = PageCapture(page: page, imageData: Data([1]), thumbnailData: nil, normalizedRect: .zero, pixelSize: .zero)
        context.insert(capture)
        page.captures?.append(capture)
        try context.save()

        let replaced = try await PageRecognitionService.restoreVisionText(page)
        try #require(page.plainText.contains("as read"))
        PageRecognitionService.restore(replaced, to: page)
        #expect(page.plainText.trimmingCharacters(in: .whitespacesAndNewlines) == "corrected by hand")
        #expect(InlineAttachments.captureIDs(in: page.attributedText) == [try #require(capture.uuid)])
    }

    /// Cancels the task it is asked from, once Vision has read the page: the reading itself still finishes.
    private struct CancellingTranscriber: PageTranscribing {
        var modelName: String { "cancelling" }
        var skipsPagesWithoutVisionText: Bool {
            withUnsafeCurrentTask { $0?.cancel() }
            return true
        }
        func transcribe(_ image: CGImage, prompt: String, layout: VisionDocumentLayout?) async throws -> String { "" }
    }

    @Test(.timeLimit(.minutes(10)))
    func aReadingThatWasStoppedDoesNotReplaceTheText() async throws {
        let context = container.mainContext
        let blank = Fixtures.scanImage(width: 600, height: 800, columns: [])
        let document = Fixtures.makeScannedProject(imageData: Fixtures.jpegData(blank), text: "corrected by hand", in: context)
        let page = Fixtures.sortedPages(of: document)[0]
        var configuration = OCREngineConfiguration.default
        configuration.kind = .appleIntelligence

        var saved = false
        let task = Task {
            _ = try await PageRecognitionService.recognizeAgain(page, configuration: configuration, transcriber: CancellingTranscriber()) { saved = true }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!saved)
        #expect(page.plainText == "corrected by hand")
    }

    // MARK: What can go wrong while a page is read

    /// A model that does `whileReading` on the main actor and then answers, or fails with `error`.
    private struct ScriptedTranscriber: PageTranscribing {
        var modelName: String { "scripted" }
        var whileReading: @MainActor @Sendable () -> Void = {}
        var error: ModelTranscriptionError?
        func transcribe(_ image: CGImage, prompt: String, layout: VisionDocumentLayout?) async throws -> String {
            await whileReading()
            if let error { throw error }
            return "what the model read"
        }
    }

    private static var modelConfiguration: OCREngineConfiguration {
        var configuration = OCREngineConfiguration.default
        configuration.kind = .appleIntelligence
        return configuration
    }

    private static let blankScan = Fixtures.jpegData(Fixtures.scanImage(width: 600, height: 800, columns: []))

    @Test(.timeLimit(.minutes(10)))
    func aPageSeparatedWhileItWasReadKeepsItsText() async throws {
        let document = Fixtures.makeScannedProject(imageData: Self.blankScan, text: "the left half", in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[0]
        let transcriber = ScriptedTranscriber(whileReading: {
            page.splitPosition = 1
            page.imageCrop = CGRect(x: 0, y: 0, width: 0.5, height: 1)
        })
        await #expect(throws: PageSeparationError.pageChanged) {
            try await PageRecognitionService.recognizeAgain(page, configuration: Self.modelConfiguration, transcriber: transcriber)
        }
        #expect(page.plainText == "the left half")

        // Turned meanwhile, it is still the same page.
        let turning = ScriptedTranscriber(whileReading: { page.rotateDisplay(by: 90) })
        try await PageRecognitionService.recognizeAgain(page, configuration: Self.modelConfiguration, transcriber: turning)
        #expect(page.plainText == "what the model read")
    }

    @Test(.timeLimit(.minutes(10)))
    func aModelThatFailsDoesNotReplaceTheText() async throws {
        let document = Fixtures.makeScannedProject(imageData: Self.blankScan, text: "corrected by hand", in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[0]
        page.isDone = true
        page.ocrEngine = "server:some-model"
        let failing = ScriptedTranscriber(error: .declined)

        await #expect(throws: TextKeptError(problem: .declined)) {
            try await PageRecognitionService.recognizeAgain(page, configuration: Self.modelConfiguration, transcriber: failing)
        }
        #expect(page.plainText == "corrected by hand" && page.isDone)
        #expect(page.ocrEngine == "server:some-model")

        // A page without text gets what there is, and says why.
        page.attributedText = NSAttributedString(string: "")
        try await PageRecognitionService.recognizeAgain(page, configuration: Self.modelConfiguration, transcriber: failing)
        #expect(page.ocrEngine == RecognitionProblem.declined.fallbackProvenance)
    }

    @Test func aFallbackIsReadBackFromItsCode() {
        for problem in RecognitionProblem.allCases {
            #expect(RecognitionProblem(fallbackProvenance: problem.fallbackProvenance) == problem)
            #expect(RecognitionProblem(fallbackProvenance: problem.failureProvenance) == nil)
        }
        #expect(RecognitionProblem(fallbackProvenance: "vision") == nil)
    }

    // MARK: Looking for two-page scans

    private func searchToEnd(_ model: SmartSeparateModel) async {
        for _ in 0..<3000 {
            guard case .scanning = model.phase else { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func aScanThatCannotBeLookedAtIsNotCalledASinglePage() async throws {
        let context = container.mainContext
        let document = Fixtures.makeProject(texts: ["still downloading", "damaged"], in: context)
        let pages = Fixtures.sortedPages(of: document)
        pages[1].imageData = Data([1, 2, 3])
        try context.save()
        for page in pages {
            await #expect(throws: PageSeparationError.imageUnavailable) { try await PageSeparationService.candidate(for: page) }
        }

        let model = SmartSeparateModel()
        model.begin(.project, in: document)
        await searchToEnd(model)
        #expect(model.phase == .nothingFound)
        #expect(model.uncheckedCount == 2 && model.checkedCount == 0)
    }

    @Test func aSheetThatIsSwipedAwayEndsTheSearch() {
        let document = Fixtures.makeProject(texts: ["one", "two"], in: container.mainContext)
        let model = SmartSeparateModel()
        model.begin(.project, in: document)
        // Up again for another search: that one goes on.
        model.sheetDidClose()
        #expect(model.phase == .scanning(done: 0, total: 2))

        model.isPresented = false
        model.sheetDidClose()
        #expect(model.phase == .idle)
    }

    @Test(.timeLimit(.minutes(10)))
    func aSearchThatWasCalledOffLeavesTheNextOneAlone() async throws {
        let context = container.mainContext
        let document = Fixtures.makeScannedProject(imageData: Self.blankScan, extraPages: ["no image"], in: context)
        let pages = Fixtures.sortedPages(of: document)
        let model = SmartSeparateModel()
        model.begin(.page(pages[0].persistentModelID), in: document)
        // Until the first page is with Vision.
        for _ in 0..<20 { await Task.yield() }
        model.cancel()
        model.begin(.page(pages[1].persistentModelID), in: document)
        await searchToEnd(model)
        #expect(model.phase == .nothingFound)
        // Long enough for the one that was called off to end: the same page read twice more, one after the other.
        for _ in 0..<2 { _ = try await PageSeparationService.candidate(for: pages[0]) }
        #expect(model.phase == .nothingFound)
    }

    /// A project of two scans of facing pages whose layouts are stored, as after an import.
    private func makeSpreads() -> Document {
        let context = container.mainContext
        let data = Fixtures.jpegData(Fixtures.spreadImage())
        let document = Fixtures.makeScannedProject(imageData: data, extraPages: ["second scan"], in: context)
        let lines = [0.06, 0.56].flatMap { x in
            (0..<15).map { VisionDocumentLayout.Line(text: "line", box: NormalizedBox(x: x, y: 0.1 + Double($0) * 0.04, width: 0.38, height: 0.03)) }
        }
        let paragraph = VisionDocumentLayout.Paragraph(text: "text", box: NormalizedBox(x: 0.06, y: 0.1, width: 0.88, height: 0.6), lines: lines)
        let layout = VisionDocumentLayout(imageWidth: 2400, imageHeight: 1650, transcript: "", title: nil, paragraphs: [paragraph], tables: [], lists: [], languages: [])
        for page in document.unwrappedPages {
            page.imageData = data
            page.visionLayoutData = layout.encoded()
        }
        try? context.save()
        return document
    }

    private func separateToEnd(_ model: SmartSeparateModel) async {
        while model.isSeparating, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
    }

    /// The layout that was stored is enough, unless the page was turned since.
    @Test func aStoredLayoutIsUsedWhileItDescribesThePage() async throws {
        let document = makeSpreads()
        let page = Fixtures.sortedPages(of: document)[0]
        page.imageData = nil
        try container.mainContext.save()
        let candidate = try #require(try await PageSeparationService.candidate(for: page))
        #expect(candidate.first.minX == 0 && candidate.second.maxX == 1)
        page.rotation = 90
        await #expect(throws: PageSeparationError.imageUnavailable) { try await PageSeparationService.candidate(for: page) }
    }

    @Test func aSeparationThatIsStoppedClosesTheSheet() async {
        let document = makeSpreads()
        let model = SmartSeparateModel()
        model.begin(.project, in: document)
        await searchToEnd(model)
        #expect(model.phase == .found && model.candidates.count == 2)

        model.confirm()
        model.stop()
        // Up until what is under way has ended.
        #expect(model.isStopping && model.isPresented)
        await separateToEnd(model)
        #expect(model.phase == .idle && !model.isPresented && !model.isStopping)
        #expect(document.unwrappedPages.count == 2)

        // And nothing is left that would refuse the next search.
        model.begin(.project, in: document)
        #expect(model.phase == .scanning(done: 0, total: 2))
        model.cancel()
    }

    /// Stopped in the very moment a scan is done: that one stays separated, and the run doesn't go on.
    @Test(.timeLimit(.minutes(10)))
    func aSeparationStoppedAsAScanIsDoneEndsThere() async {
        let document = makeSpreads()
        let model = SmartSeparateModel()
        model.onPageSeparated = { [weak model] _ in model?.stop() }
        model.begin(.project, in: document)
        await searchToEnd(model)
        model.confirm()
        await separateToEnd(model)
        #expect(model.phase == .idle && !model.isPresented)
        #expect(document.unwrappedPages.count == 3)
        #expect(document.unwrappedPages.count { $0.splitPosition == 0 } == 1)
    }

    // MARK: Illustrations

    @Test(.timeLimit(.minutes(10)))
    func anIllustrationAboveTheTextKeepsItsPlaceThroughSeparatingAndRejoining() async throws {
        let context = container.mainContext
        let document = Fixtures.makeScannedProject(imageData: Fixtures.jpegData(Fixtures.spreadImage()), in: context)
        let page = Fixtures.sortedPages(of: document)[0]
        // Above the right-hand column, where neither page has any text.
        let place = CGRect(x: 0.6, y: 0.005, width: 0.3, height: 0.05)
        let capture = PageCapture(page: page, imageData: nil, thumbnailData: nil, normalizedRect: place, pixelSize: CGSize(width: 30, height: 5))
        context.insert(capture)
        page.captures?.append(capture)

        let candidate = try #require(try await PageSeparationService.candidate(for: page))
        let second = try await PageSeparationService.separate(candidate, in: document, context: context, configuration: .default)
        #expect(capture.page === second)
        #expect(capture.normalizedRect.height > 0.04)

        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("illustration")))
        state.setupNavigation(for: document)
        try await PageSeparationService.rejoin(second, navigationState: state, context: context)
        #expect(capture.page === page)
        #expect(close(capture.normalizedRect, place))
    }

    @Test func deletingTheLastReaderDeletesTheScan() throws {
        let context = container.mainContext
        let document = Fixtures.makeProject(texts: ["left", "right", "other"], in: context)
        let pages = Fixtures.sortedPages(of: document)
        let scan = SharedScan(imageData: Data([9]), originalFileName: "s.jpg", document: document)
        context.insert(scan)
        document.sharedScans?.append(scan)
        for (index, page) in pages.prefix(2).enumerated() {
            page.sharedScan = scan
            page.splitPosition = index + 1
        }
        try context.save()
        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("scan-delete")))
        state.setupNavigation(for: document)

        state.deletePage(pages[0], modelContext: context)
        #expect(document.unwrappedSharedScans.count == 1) // the facing page still shows it
        state.deletePage(pages[1], modelContext: context)
        #expect(document.unwrappedSharedScans.isEmpty)
        #expect(Fixtures.sortedPages(of: document).map(\.plainText) == ["other"])
    }
}
