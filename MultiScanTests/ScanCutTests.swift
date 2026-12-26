//
//  ScanCutTests.swift
//  MultiScanTests
//
//  The line a scan is separated along (`ScanCut`, `ScanCutLine`), and the pictures a slanted one makes (`PlatformImage.cutOut`).
//

import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import SwiftData
import Testing
@testable import MultiScan

@Suite("Cutting a scan")
struct ScanCutTests {
    let container = Fixtures.container()

    // MARK: The line

    @Test func aLineLeavesBothPagesSomeWidth() {
        var cut = ScanCut(top: -1, bottom: 2)
        #expect(cut.top == ScanCut.margin && cut.bottom == 1 - ScanCut.margin)
        cut[.top] = 0.4
        #expect(cut.top == 0.4 && cut.bottom == 1 - ScanCut.margin)
    }

    @Test func aTiltedLineKeepsItsTiltWhenItIsMoved() {
        let cut = ScanCut(top: 0.45, bottom: 0.55)
        let moved = cut.moved(by: 0.1)
        #expect(abs(moved.top - 0.55) < 1e-9 && abs(moved.bottom - 0.65) < 1e-9)
        // It stops when its first end is at the margin, and doesn't fold up there.
        let far = cut.moved(by: 5)
        #expect(abs(far.bottom - (1 - ScanCut.margin)) < 1e-9 && abs(far.bottom - far.top - 0.1) < 1e-9)
        #expect(cut.isSlanted && !cut.straightened.isSlanted && cut.straightened.center == cut.center)
    }

    @Test func theHalvesOfAnUprightCutMeetAndThoseOfASlantedOneOverlap() {
        let upright = ScanCut(top: 0.4, bottom: 0.4).regions
        #expect(upright.left == CGRect(x: 0, y: 0, width: 0.4, height: 1) && upright.right.minX == 0.4)
        let slanted = ScanCut(top: 0.4, bottom: 0.6).regions
        #expect(slanted.left.maxX == 0.6 && slanted.right.minX == 0.4 && slanted.right.maxX == 1)
    }

    @Test(arguments: [0, 90, 180, 270])
    func theLineTurnsWithThePicture(degrees: Int) throws {
        let line = ScanCut(top: 0.4, bottom: 0.6).line
        let turned = line.rotated(clockwise: degrees)
        let back = turned.unrotated(clockwise: degrees)
        #expect(abs(back.start.x - 0.4) < 1e-9 && abs(back.end.x - 0.6) < 1e-9 && abs(back.start.y) < 1e-9 && abs(back.end.y - 1) < 1e-9)
        // A place on the left page is still on that page's side.
        let left = CGPoint(x: 0.2, y: 0.3), right = CGPoint(x: 0.8, y: 0.3)
        #expect(line.separates(left, from: right))
        #expect(turned.separates(NormalizedGeometry.rotated(left, clockwise: degrees), from: NormalizedGeometry.rotated(right, clockwise: degrees)))
        #expect(turned.outline(containing: NormalizedGeometry.rotated(left, clockwise: degrees)).count == 4)
    }

    @Test func anOutlineIsThePartOnOneSideOfTheLine() {
        let outline = ScanCut(top: 0.4, bottom: 0.6).line.outline(containing: CGPoint(x: 0.1, y: 0.5))
        let expected = [CGPoint(x: 0, y: 0), CGPoint(x: 0.4, y: 0), CGPoint(x: 0.6, y: 1), CGPoint(x: 0, y: 1)]
        #expect(outline.count == 4)
        for corner in expected { #expect(outline.contains { hypot($0.x - corner.x, $0.y - corner.y) < 1e-9 }, "\(corner)") }
    }

    @Test func onlyALineIsReadBackFromNumbers() {
        let line = ScanCut(top: 0.4, bottom: 0.6).line
        #expect(ScanCutLine(values: line.values) == line)
        for values in [[], [0, 0, 0, 0], [0.4, 0, .nan, 1], [0.4, 0, 7, 1], [0.4, 0, 0.6]] as [[Double]] { #expect(ScanCutLine(values: values) == nil) }
    }

    // MARK: The pictures

    /// 8-bit sRGB pixels, row 0 at the top.
    private struct Pixels {
        let width: Int, height: Int
        private var bytes: [UInt8]

        init(_ image: CGImage) {
            (width, height) = (image.width, image.height)
            bytes = [UInt8](repeating: 0, count: width * height * 4)
            let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }

        func alpha(_ x: Int, _ y: Int) -> UInt8 { bytes[(y * width + x) * 4 + 3] }
        func red(_ x: Int, _ y: Int) -> UInt8 { bytes[(y * width + x) * 4] }
    }

    private static func isHEIC(_ data: Data) -> Bool {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap(CGImageSourceGetType) as String? == "public.heic"
    }

    @Test func theCornerOfTheOtherPageIsTransparent() throws {
        let scan = Fixtures.jpegData(Fixtures.scanImage(width: 1000, height: 500, columns: []))
        let cut = ScanCut(top: 0.4, bottom: 0.6)
        let left = try #require(PlatformImage.cutOut(cut.line.outline(containing: CGPoint(x: 0.1, y: 0.5)), region: cut.regions.left, of: scan))
        #expect(Self.isHEIC(left.data))

        // As it is shown, from the stored bytes.
        let shown = Pixels(try #require(PlatformImage.processedCGImage(from: left.data)))
        #expect(shown.width == 600 && shown.height == 500)
        // At the top the page ends at 400, at the bottom at 600.
        #expect(shown.alpha(380, 5) == 255 && shown.red(380, 5) > 245)
        #expect(shown.alpha(420, 5) == 0)
        #expect(shown.alpha(580, 490) == 255)
        // Optimize Images leaves it so.
        let optimized = try #require(PlatformImage.heicReencoding(left.data))
        let smaller = Pixels(try #require(PlatformImage.processedCGImage(from: optimized)))
        #expect(smaller.alpha(420, 5) == 0 && smaller.alpha(380, 5) == 255)

        // Whoever reads the page sees white paper there, and so does a JPEG.
        let read = Pixels(try #require(PlatformImage.recognitionImage(from: PageImageSource(data: left.data, crop: nil), userRotation: 0)))
        #expect(read.red(420, 5) > 245 && read.alpha(420, 5) == 255)
        let encoded = try #require(PlatformImage.encode(left.image, as: .jpeg, quality: 0.9))
        let jpeg = Pixels(try #require(PlatformImage.decoded(encoded, maximumPixels: 1_000_000)?.image))
        #expect(jpeg.red(550, 5) > 245)
    }

    @Test func aPhotoStoredOnItsSideIsCutTheWayItIsSeen() throws {
        // Stored 1000 × 500 and shown 500 wide, 1000 tall.
        let scan = Fixtures.jpegData(Fixtures.scanImage(width: 1000, height: 500, columns: []), exifOrientation: 6)
        let cut = ScanCut(top: 0.6, bottom: 0.4)
        let right = try #require(PlatformImage.cutOut(cut.line.outline(containing: CGPoint(x: 0.9, y: 0.5)), region: cut.regions.right, of: scan))
        let shown = Pixels(try #require(PlatformImage.processedCGImage(from: right.data)))
        #expect(shown.width == 300 && shown.height == 1000)
        #expect(shown.alpha(10, 10) == 0 && shown.alpha(290, 10) == 255 && shown.alpha(10, 990) == 255)
    }

    /// Made like the HDR photo in `PlatformImageTests`.
    @Test func anHDRScanStaysHDR() throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let whole = CGRect(x: 0, y: 0, width: 400, height: 200)
        let base = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: whole)
        let linear = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let bright = try #require(CIColor(red: 4, green: 4, blue: 4, colorSpace: linear))
        let hdr = CIImage(color: bright).cropped(to: CGRect(x: 0, y: 0, width: 100, height: 200)).composited(over: base)
        let photo = try #require(CIContext().jpegRepresentation(of: base, colorSpace: space, options: [.hdrImage: hdr]))
        let before = try #require(PlatformImage.processedCGImage(from: photo))
        try #require(before.contentHeadroom > 1)

        let cut = ScanCut(top: 0.4, bottom: 0.6)
        let left = try #require(PlatformImage.cutOut(cut.line.outline(containing: CGPoint(x: 0.1, y: 0.5)), region: cut.regions.left, of: photo))
        let shown = try #require(PlatformImage.processedCGImage(from: left.data))
        #expect(shown.contentHeadroom > 1)
        #expect(Pixels(shown).alpha(230, 5) == 0 && Pixels(shown).alpha(100, 5) == 255)
    }

    // MARK: The pages

    /// An open book that was photographed askew, its fold leaning to the left at the top.
    private static func slantedSpread() -> Data { Fixtures.jpegData(Fixtures.spreadImage()) }

    @Test(.timeLimit(.minutes(10)))
    func aScanCutAtASlantCanBePutTogetherAgainWithoutALoss() async throws {
        let context = AppModelContainer.shared.mainContext
        let data = Self.slantedSpread()
        let document = Fixtures.makeScannedProject(imageData: data, text: "old text", in: context)
        defer { Fixtures.delete(document) }
        let page = Fixtures.sortedPages(of: document)[0]
        // In the corner that both rectangles have: right of the line, although it is in the left page's rectangle too.
        let capture = PageCapture(page: page, imageData: nil, thumbnailData: nil, normalizedRect: CGRect(x: 0.5, y: 0.02, width: 0.02, height: 0.02), pixelSize: CGSize(width: 10, height: 10))
        context.insert(capture)
        page.captures?.append(capture)
        try context.save()
        document.recalculateStorageSize()

        let candidate = try #require(PageSeparationService.candidate(for: page, cut: ScanCut(top: 0.48, bottom: 0.53)))
        #expect(try await Fixtures.separate([candidate], in: document).separatedCount == 1)

        let halves = Fixtures.sortedPages(of: document)
        try #require(halves.count == 2)
        let scan = try #require(page.sharedScan)
        #expect(scan.imageData == data && scan.cutLine == candidate.cut)
        for half in halves {
            let picture = try #require(half.imageData)
            #expect(half.isCutOut && Self.isHEIC(picture))
            // The rectangle it was cut to isn't cut from it once more.
            #expect(half.imageSource?.crop == nil)
            let loaded = try #require(await half.loadImageSource())
            #expect(loaded.crop == nil && loaded.data == picture)
            #expect(await half.loadWholeScan() == data)
        }
        #expect(halves[0].plainText.contains("LEFTSIDE") && !halves[0].plainText.contains("RIGHTSIDE"))
        #expect(halves[1].plainText.contains("RIGHTSIDE") && !halves[1].plainText.contains("LEFTSIDE"))
        #expect(capture.page === halves[1])
        let kept = document.cachedStorageBytes
        document.recalculateStorageSize()
        #expect(kept == document.cachedStorageBytes)

        // — Rejoin, and undo that —
        let pictures = halves.map(\.imageData)
        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("scan-cut")))
        state.setupNavigation(for: document)
        let rejoined = try await PageSeparationService.rejoin(halves[1], navigationState: state, context: context)
        #expect(page.imageData == data && !page.isCutOut && page.imageCrop == nil && document.unwrappedSharedScans.isEmpty)
        #expect(abs(capture.normalizedRect.midX - 0.51) < 0.01 && capture.page === page)

        PageArchiveService.restore(rejoined.change.record, in: document, context: context)
        let restored = Fixtures.sortedPages(of: document)
        #expect(restored.map(\.imageData) == pictures)
        #expect(restored[0].sharedScan?.cutLine == candidate.cut && restored[0].sharedScan === restored[1].sharedScan)
        #expect(capture.page === restored[0] || restored[1].unwrappedCaptures.count == 1)
    }

    /// From iCloud a page can arrive before its scan. Its own half was shown as the original then.
    @Test func aHalfIsNotTakenForItsScan() async throws {
        let context = container.mainContext
        let document = Fixtures.makeScannedProject(imageData: Data([1]), in: context)
        let page = Fixtures.sortedPages(of: document)[0]
        let scan = SharedScan(imageData: Data([1, 2]), originalFileName: nil, document: document)
        context.insert(scan)
        page.splitPosition = 1
        page.sharedScan = scan
        try context.save()
        #expect(await page.loadWholeScan() == Data([1, 2]))
        #expect(await page.loadImageSource()?.data == Data([1]))
        scan.imageData = nil
        try context.save()
        #expect(await page.loadWholeScan() == nil)
        #expect(await page.loadImageSource()?.data == Data([1]))
        page.sharedScan = nil
        page.splitPosition = 0
        try context.save()
        #expect(await page.loadWholeScan() == Data([1]))
    }

    /// The picture is stored upright, whichever way the page is turned.
    @Test(.timeLimit(.minutes(10)))
    func aScanThatLiesOnItsSideIsCutTheWayItIsShown() async throws {
        let context = AppModelContainer.shared.mainContext
        // Turned a quarter to the left, it is turned back by the user.
        let spread = try #require(PlatformImage.rotated(Fixtures.spreadImage(), clockwise: 270))
        let document = Fixtures.makeScannedProject(imageData: Fixtures.jpegData(spread), text: "old text", in: context)
        defer { Fixtures.delete(document) }
        let page = Fixtures.sortedPages(of: document)[0]
        page.rotation = 90
        try context.save()

        let candidate = try #require(PageSeparationService.candidate(for: page, cut: ScanCut(top: 0.48, bottom: 0.52)))
        _ = try await Fixtures.separate([candidate], in: document)
        let halves = Fixtures.sortedPages(of: document)
        try #require(halves.count == 2)
        #expect(halves[0].plainText.contains("LEFTSIDE") && !halves[0].plainText.contains("RIGHTSIDE"))
        #expect(halves[1].plainText.contains("RIGHTSIDE") && !halves[1].plainText.contains("LEFTSIDE"))
        #expect(halves.map(\.rotation) == [90, 90] && halves[0].visionLayout?.recognizedAtRotation == 90)
        let source = try #require(halves[0].imageSource)
        let shown = try #require(PlatformImage.processedCGImage(from: source, userRotation: 90))
        #expect(shown.width < shown.height)
    }

    /// Someone who draws an upright line gets what Smart Separate makes: no pictures, only regions of the scan.
    @Test func anUprightCutStoresNothingTwice() async throws {
        let document = Fixtures.makeScannedProject(imageData: Self.slantedSpread(), in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[0]
        let candidate = try #require(PageSeparationService.candidate(for: page, cut: ScanCut(top: 0.45, bottom: 0.45)))
        #expect(candidate.cut == nil && candidate.first.maxX == candidate.second.minX)
        let prepared = try #require(try await PageSeparationService.prepare(candidate, in: document))
        #expect(prepared.cut == nil && prepared.halves.allSatisfy { $0.picture == nil && $0.thumbnailData != nil })
        #expect(prepared.pictureSizes == [page.imageData?.count])
    }

    @Test func aBookReadFromTheRightBeginsWithItsRightPage() throws {
        let document = Fixtures.makeScannedProject(imageData: Data([1]), text: "בראשית ברא אלהים את השמים ואת הארץ", in: container.mainContext)
        let candidate = try #require(PageSeparationService.candidate(for: document.unwrappedPages[0], cut: ScanCut(top: 0.4, bottom: 0.6)))
        #expect(candidate.first.maxX == 1 && candidate.second.minX == 0)
    }
}
