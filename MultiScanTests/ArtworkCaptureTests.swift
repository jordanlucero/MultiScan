//
//  ArtworkCaptureTests.swift
//  MultiScanTests
//
//  Capturing artwork on the page (`ArtworkCaptureOverlay.swift`) and what it stands on (`ReviewOverlay.swift`, `ArtworkDetector.swift`):
//  - **finding the pictures** — on a drawn page whose pictures are where the test put them: with the text boxes given (no Vision), through real Vision, on the same page "photographed" (on a desk, unevenly lit), on a page that is all text, and on a plate that fills its page;
//  - **the session** — what the pointer does: hovering highlights, a click takes a found area up as the selection or opens a rectangle on bare page, a rectangle opened around a spot takes the shape of the picture found there, a drag moves the selection or draws one, and a touch-screen drag is the overlay's only on the selection;
//  - **the arithmetic** of handles, of the viewport, and of where the button goes;
//  - **the capture itself** — the area cut out of the picture on screen and stored on the page;
//  - **perspective** — the picture turned in space for a capture (`PictureWarp`; its own arithmetic is in `PictureWarpTests`): the found areas go with it and are found again on the picture as shown, a capture is cut from what is shown and remembered by where it came from, turning the page starts over, and the pointer near an edge brings the Mac's rulers out.
//
//  How it looks and moves needs a screen: the previews in `ArtworkCaptureOverlay.swift`.
//

import CoreGraphics
import Foundation
import ImageIO
import SwiftData
import SwiftUI
import Testing
@testable import MultiScan

@Suite("Artwork capture")
struct ArtworkCaptureTests {
    private let container = Fixtures.container()

    // MARK: Helpers

    private func makePage(image: CGImage = ArtworkCaptureSamples.page()) throws -> Page {
        let document = Fixtures.makeScannedProject(imageData: Fixtures.jpegData(image), in: container.mainContext)
        return try #require(Fixtures.sortedPages(of: document).first)
    }

    /// A place on a picture shown 500 × 650 points large.
    private func location(_ x: CGFloat, _ y: CGFloat) -> ViewerPointerLocation {
        ViewerPointerLocation(point: CGPoint(x: x, y: y), pictureSize: CGSize(width: 500, height: 650))
    }

    /// A session that has found the sample page's two pictures.
    private func makeSession(seedPoint: CGPoint? = nil) throws -> ArtworkCaptureSession {
        let session = ArtworkCaptureSession(page: try makePage(), seedPoint: seedPoint)
        session.show([ArtworkCaptureSamples.photograph, ArtworkCaptureSamples.diagram])
        return session
    }

    private func expectClose(_ found: CGRect, to drawn: CGRect, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(ArtworkCaptureSession.overlap(found, drawn) > 0.85, "\(found) is not where \(drawn) was drawn", sourceLocation: sourceLocation)
    }

    /// A white page with grey bars for lines of text (whose boxes are returned — taller than the bars, as a line's box is mostly paper) and a filled, textured block for a picture.
    private func barPage(picture: CGRect?) -> (image: CGImage, textBoxes: [CGRect]) {
        let width = 850, height = 1100
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        func pixels(_ unit: CGRect) -> CGRect {
            CGRect(x: unit.minX * CGFloat(width), y: (1 - unit.maxY) * CGFloat(height), width: unit.width * CGFloat(width), height: unit.height * CGFloat(height))
        }
        var boxes: [CGRect] = []
        context.setFillColor(CGColor(gray: 0.25, alpha: 1))
        for line in 0..<34 {
            let box = CGRect(x: 0.1, y: 0.06 + CGFloat(line) * 0.026, width: line % 6 == 5 ? 0.45 : 0.8, height: 0.014)
            // No lines where the picture is.
            if let picture, box.intersects(picture.insetBy(dx: 0, dy: -0.03)) { continue }
            context.fill(pixels(box.insetBy(dx: 0, dy: 0.0045)))
            boxes.append(box)
        }
        if let picture {
            let rect = pixels(picture)
            for stripe in 0..<24 {
                context.setFillColor(CGColor(red: 0.2 + CGFloat(stripe % 5) * 0.12, green: 0.3, blue: 0.7 - CGFloat(stripe % 3) * 0.2, alpha: 1))
                context.fill(CGRect(x: rect.minX + rect.width * CGFloat(stripe) / 24, y: rect.minY, width: rect.width / 24 + 1, height: rect.height).intersection(rect))
            }
        }
        return (context.makeImage()!, boxes)
    }

    // MARK: Finding the pictures

    @Test func aPictureBetweenLinesOfTextIsFound() {
        let drawn = CGRect(x: 0.25, y: 0.36, width: 0.5, height: 0.24)
        let page = barPage(picture: drawn)
        let found = ArtworkDetector.analyze(page.image, textBoxes: page.textBoxes)
        #expect(found.count == 1)
        if let first = found.first { expectClose(first, to: drawn) }
    }

    @Test func aPageOfTextHasNoArtwork() {
        let page = barPage(picture: nil)
        #expect(ArtworkDetector.analyze(page.image, textBoxes: page.textBoxes).isEmpty)
        // And none when the text isn't known to be text: lines of it are recognized by their pattern.
        #expect(ArtworkDetector.analyze(page.image, textBoxes: []).isEmpty)
    }

    @Test func aPlateThatFillsItsPageIsFound() {
        // No text anywhere: the paper is the colour of the border, and the picture is nearly all there is.
        let drawn = CGRect(x: 0.04, y: 0.04, width: 0.92, height: 0.92)
        let page = barPage(picture: drawn)
        let found = ArtworkDetector.analyze(page.image, textBoxes: [])
        #expect(found.count == 1)
        if let first = found.first { expectClose(first, to: drawn) }
    }

    @Test func aDrawingInAFrameIsNotLinesOfText() throws {
        // A line drawing in a box, standing upright: its border, a band of nothing, a stroke, a band, a stroke, a band, its border. Bands of nothing between rows of ink is what a paragraph looks like — but a paragraph has no rules down its sides, and those run through every one of these bands.
        let width = 850, height = 1100
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let frame = CGRect(x: 0.15, y: 0.4, width: 0.45, height: 0.22)
        // Core Graphics counts from the bottom.
        let box = CGRect(x: frame.minX * 850, y: (1 - frame.maxY) * 1100, width: frame.width * 850, height: frame.height * 1100)
        context.setStrokeColor(CGColor(gray: 0.05, alpha: 1))
        context.setLineWidth(3)
        context.stroke(box.insetBy(dx: 1.5, dy: 1.5))
        for step in [1.0, 2.0] {
            let y = box.minY + box.height * step / 3
            context.move(to: CGPoint(x: box.minX + box.width * 0.2, y: y))
            context.addLine(to: CGPoint(x: box.maxX - box.width * 0.2, y: y))
        }
        context.strokePath()

        let found = ArtworkDetector.analyze(try #require(context.makeImage()), textBoxes: [])
        #expect(found.count == 1)
        if let drawing = found.first { expectClose(drawing, to: frame) }
    }

    @Test func aPageWithNothingOnItHasNoArtwork() {
        let context = CGContext(
            data: nil, width: 600, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(gray: 0.96, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 600, height: 800))
        #expect(ArtworkDetector.analyze(context.makeImage()!, textBoxes: []).isEmpty)
    }

    @Test(.timeLimit(.minutes(10)))
    func thePicturesOnAPrintedPageAreFoundThroughVision() async {
        // A photograph between paragraphs and a line drawing beside one: Vision says where the text is.
        let found = await ArtworkDetector.regions(in: ArtworkCaptureSamples.page(), textBoxes: nil)
        #expect(found.count == 2)
        guard found.count == 2 else { return }
        // In reading order.
        expectClose(found[0], to: ArtworkCaptureSamples.photograph)
        expectClose(found[1], to: ArtworkCaptureSamples.diagram)
    }

    @Test(.timeLimit(.minutes(10)))
    func aPhotographedPageLosesTheDeskItLiesOn() async {
        // The same page smaller, on a dark desk, darker toward one corner. The desk is not a picture, and the pictures are where they were on the sheet.
        let found = await ArtworkDetector.regions(in: ArtworkCaptureSamples.page(photographed: true), textBoxes: nil)
        let sheet = CGRect(x: 150.0 / 1700, y: 170.0 / 2200, width: 1400.0 / 1700, height: 1860.0 / 2200)
        #expect(found.count == 2)
        guard found.count == 2 else { return }
        expectClose(found[0], to: NormalizedGeometry.absolute(ArtworkCaptureSamples.photograph, in: sheet))
        expectClose(found[1], to: NormalizedGeometry.absolute(ArtworkCaptureSamples.diagram, in: sheet))
    }

    @Test(.timeLimit(.minutes(10)))
    func aPagePhotographedAskewIsLookedAtAsItIsStraightened() async throws {
        // The photographed page again, this time askew by six degrees — and shown straightened by as much, which is what the rulers are for. The corners the turning uncovers are more desk (not white, which once made this "No artwork found"), and the pictures are found square, where they are on the sheet.
        let askew = try #require(PictureWarp(straighten: -6).applied(to: ArtworkCaptureSamples.page(photographed: true)))
        let found = await ArtworkDetector.regions(in: askew, textBoxes: nil, warp: PictureWarp(straighten: 6))
        let sheet = CGRect(x: 150.0 / 1700, y: 170.0 / 2200, width: 1400.0 / 1700, height: 1860.0 / 2200)
        #expect(found.count == 2)
        guard found.count == 2 else { return }
        expectClose(found[0], to: NormalizedGeometry.absolute(ArtworkCaptureSamples.photograph, in: sheet))
        expectClose(found[1], to: NormalizedGeometry.absolute(ArtworkCaptureSamples.diagram, in: sheet))
    }

    @Test func storedTextBoxesFollowThePageAsItIsDisplayed() throws {
        let page = try makePage()
        // No stored layout: nothing is known, and Vision is asked.
        #expect(ArtworkCaptureSession.textBoxes(on: page) == nil)

        let line = NormalizedBox(x: 0.1, y: 0.2, width: 0.6, height: 0.05)
        var layout = VisionDocumentLayout(
            imageWidth: 1700, imageHeight: 2200, transcript: "A line", title: nil,
            paragraphs: [.init(text: "A line", box: line, lines: [.init(text: "A line", box: line)])],
            tables: [.init(box: NormalizedBox(x: 0.1, y: 0.5, width: 0.4, height: 0.2), rows: [])],
            lists: [], languages: []
        )
        page.visionLayoutData = layout.encoded()
        #expect(ArtworkCaptureSession.textBoxes(on: page) == [line.cgRect, CGRect(x: 0.1, y: 0.5, width: 0.4, height: 0.2)])

        // Turned by the user since it was read: the boxes turn with the picture.
        page.rotation = 90
        #expect(ArtworkCaptureSession.textBoxes(on: page)?.first == NormalizedGeometry.rotated(line.cgRect, clockwise: 90))

        // Read again the way it is displayed: the boxes are already in that space.
        layout.recognizedAtRotation = 90
        page.visionLayoutData = layout.encoded()
        #expect(ArtworkCaptureSession.textBoxes(on: page)?.first == line.cgRect)
    }

    // MARK: The session

    @Test func theStatusSaysWhatToDoNext() throws {
        let session = ArtworkCaptureSession(page: try makePage())
        #expect(session.status?.showsActivity == true)
        #expect(session.status?.action?.isCancellation == true)

        session.show([])
        #expect(session.status?.title == String(localized: "No artwork found"))
        #expect(session.status?.detail != nil)

        session.show([ArtworkCaptureSamples.photograph])
        #expect(session.status?.showsActivity == false)
        #if os(macOS)
        #expect(session.status?.title == String(localized: "Hover over artwork"))
        #else
        #expect(session.status?.title == String(localized: "Tap artwork"))
        #endif

        session.pointerTapped(at: location(0.05, 0.05))
        #expect(session.status?.title == String(localized: "Drag the handles to adjust"))
    }

    @Test func thePointerHighlightsTheAreaItIsOver() throws {
        let session = try makeSession()
        #expect(session.highlightedRegion == nil)

        session.pointerMoved(to: location(0.5, 0.4))
        #expect(session.highlightedRegion?.rect == ArtworkCaptureSamples.photograph)

        session.pointerMoved(to: location(0.3, 0.75))
        #expect(session.highlightedRegion?.rect == ArtworkCaptureSamples.diagram)

        // Over bare page, and off the viewer.
        session.pointerMoved(to: location(0.5, 0.1))
        #expect(session.highlightedRegion == nil)
        session.pointerMoved(to: location(0.5, 0.4))
        session.pointerMoved(to: nil)
        #expect(session.highlightedRegion == nil)
    }

    @Test func aPointerAlreadyRestingOnAPictureHighlightsItWhenItIsFound() throws {
        let session = ArtworkCaptureSession(page: try makePage())
        session.pointerMoved(to: location(0.5, 0.4))
        #expect(session.highlightedRegion == nil)
        session.show([ArtworkCaptureSamples.photograph, ArtworkCaptureSamples.diagram])
        #expect(session.highlightedRegion?.rect == ArtworkCaptureSamples.photograph)
    }

    @Test func aClickTakesAHighlightedAreaUpAsTheSelection() throws {
        let session = try makeSession()
        session.pointerMoved(to: location(0.5, 0.4))
        session.pointerTapped(at: location(0.5, 0.4))

        #expect(session.selection?.rect == ArtworkCaptureSamples.photograph)
        #expect(session.selection?.isAdjusted == false)
        // The selection stands in for the area: that one is no longer offered, the other is.
        #expect(session.offeredRegions.map(\.rect) == [ArtworkCaptureSamples.diagram])
        #expect(session.highlightedRegion == nil)
        // Nothing under the selection reacts to the pointer.
        session.pointerMoved(to: location(0.5, 0.4))
        #expect(session.highlightedRegion == nil)
    }

    @Test func aTapWithoutAPointerHighlightsFirst() throws {
        // A touch screen: nothing has hovered. The first tap is what hovering is on a Mac; the second takes the area up.
        let session = try makeSession()
        session.pointerTapped(at: location(0.3, 0.75))
        #expect(session.highlightedRegion?.rect == ArtworkCaptureSamples.diagram)
        #expect(session.selection == nil)

        session.pointerTapped(at: location(0.3, 0.75))
        #expect(session.selection?.rect == ArtworkCaptureSamples.diagram)
    }

    @Test func aClickOnBarePageOpensARectangleThere() throws {
        let session = try makeSession()
        session.pointerMoved(to: location(0.5, 0.4))
        session.pointerTapped(at: location(0.7, 0.6))

        let selection = try #require(session.selection)
        #expect(selection.rect.contains(CGPoint(x: 0.7, y: 0.6)))
        #expect(selection.rect.size == ArtworkCaptureSession.seedSize)
        #expect(session.highlightedRegion == nil)
        // Both found areas are still offered.
        #expect(session.offeredRegions.count == 2)

        // Beside the picture: nothing.
        let other = try makeSession()
        other.pointerTapped(at: location(1.2, 0.5))
        #expect(other.selection == nil)

        // At the page's edge the rectangle stays on the page.
        other.pointerTapped(at: location(0.99, 0.99))
        #expect(NormalizedGeometry.unit.contains(try #require(other.selection).rect))
    }

    @Test func aRectangleOpenedAroundASpotTakesTheShapeOfThePictureFoundThere() throws {
        // "Capture Artwork Here…" on the photograph, before anything has been found.
        let onPicture = ArtworkCaptureSession(page: try makePage(), seedPoint: CGPoint(x: 0.5, y: 0.4))
        #expect(onPicture.selection?.rect.size == ArtworkCaptureSession.seedSize)
        onPicture.show([ArtworkCaptureSamples.photograph, ArtworkCaptureSamples.diagram])
        #expect(onPicture.selection?.rect == ArtworkCaptureSamples.photograph)
        #expect(onPicture.offeredRegions.map(\.rect) == [ArtworkCaptureSamples.diagram])

        // On bare page it stays as it was opened.
        let onText = ArtworkCaptureSession(page: try makePage(), seedPoint: CGPoint(x: 0.5, y: 0.15))
        let opened = onText.selection?.rect
        onText.show([ArtworkCaptureSamples.photograph])
        #expect(onText.selection?.rect == opened)

        // And one that has been moved since is left alone.
        let moved = ArtworkCaptureSession(page: try makePage(), seedPoint: CGPoint(x: 0.5, y: 0.4))
        moved.resizeSelection { _ in CGRect(x: 0.4, y: 0.35, width: 0.2, height: 0.1) }
        moved.show([ArtworkCaptureSamples.photograph])
        #expect(moved.selection?.rect == CGRect(x: 0.4, y: 0.35, width: 0.2, height: 0.1))
    }

    @Test func aDragMovesTheSelectionOrDrawsOne() throws {
        let session = try makeSession()

        // On bare page: a rectangle from where the drag began to where it is.
        session.pointerDragBegan(at: location(0.6, 0.05))
        session.pointerDragMoved(to: location(0.9, 0.2))
        session.pointerDragEnded()
        var selection = try #require(session.selection)
        #expect(selection.source == .drawn)
        #expect(abs(selection.rect.minX - 0.6) < 0.001 && abs(selection.rect.maxX - 0.9) < 0.001)
        #expect(abs(selection.rect.minY - 0.05) < 0.001 && abs(selection.rect.maxY - 0.2) < 0.001)

        // On the selection: it moves, and stays its size.
        session.pointerDragBegan(at: location(0.7, 0.1))
        session.pointerDragMoved(to: location(0.6, 0.3))
        session.pointerDragEnded()
        selection = try #require(session.selection)
        #expect(abs(selection.rect.minX - 0.5) < 0.001 && abs(selection.rect.minY - 0.25) < 0.001)
        #expect(abs(selection.rect.width - 0.3) < 0.001 && abs(selection.rect.height - 0.15) < 0.001)
        #expect(selection.isAdjusted)

        // Not off the page.
        session.pointerDragBegan(at: location(0.6, 0.3))
        session.pointerDragMoved(to: location(2, 2))
        session.pointerDragEnded()
        #expect(NormalizedGeometry.unit.insetBy(dx: -0.0001, dy: -0.0001).contains(try #require(session.selection).rect))
    }

    @Test func onATouchScreenOnlyADragOnTheSelectionIsTheOverlays() throws {
        let session = try makeSession()
        // Nothing selected: a drag scrolls, on a picture too.
        #expect(!session.pointerDragReplacesScrolling(at: location(0.5, 0.4)))

        session.pointerTapped(at: location(0.7, 0.6))
        #expect(session.pointerDragReplacesScrolling(at: location(0.7, 0.6)))
        #expect(!session.pointerDragReplacesScrolling(at: location(0.2, 0.1)))
    }

    @Test func recapturingStartsOnTheIllustration() throws {
        let page = try makePage()
        let rect = CGRect(x: 0.2, y: 0.3, width: 0.4, height: 0.2)
        let capture = PageCapture(page: page, imageData: nil, thumbnailData: nil, normalizedRect: rect, pixelSize: CGSize(width: 40, height: 20), isDraft: true)
        container.mainContext.insert(capture)

        let session = ArtworkCaptureSession(page: page, existingCapture: capture)
        #expect(session.selection?.rect == rect)
        #expect(session.selection?.source == .existing)
        #expect(session.actionTitle == String(localized: "Recapture"))
        #expect(ArtworkCaptureSession(page: page).actionTitle == String(localized: "Add…"))

        // An area found where the illustration already is isn't offered a second time.
        session.show([rect.insetBy(dx: 0.004, dy: 0.004), ArtworkCaptureSamples.diagram])
        #expect(session.offeredRegions.map(\.rect) == [ArtworkCaptureSamples.diagram])
        #expect(session.selection?.rect == rect)
    }

    // MARK: The arithmetic

    @Test func handlesResizeWithinThePage() {
        let start = CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.3)
        func isClose(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.minX - b.minX) < 0.0001 && abs(a.minY - b.minY) < 0.0001 && abs(a.width - b.width) < 0.0001 && abs(a.height - b.height) < 0.0001
        }
        #expect(isClose(SelectionHandle.bottomRight.resized(start, dx: 0.1, dy: 0.1), CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.4)))
        // A handle on a side moves that side only.
        #expect(isClose(SelectionHandle.left.resized(start, dx: -0.1, dy: 0.5), CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.3)))

        let grown = SelectionHandle.topLeft.resized(start, dx: -1, dy: -1)
        #expect(grown.minX == 0 && grown.minY == 0)
        #expect(abs(grown.maxX - 0.6) < 0.0001 && abs(grown.maxY - 0.5) < 0.0001)

        // Dragged past the opposite edge: no smaller than the minimum, and the opposite edge stays put.
        let pinched = SelectionHandle.right.resized(start, dx: -1, dy: 0)
        #expect(pinched.minX == 0.2)
        #expect(abs(pinched.width - SelectionHandle.minimumSize) < 0.0001)

        // Dragged while another finger has the opposite edge: each moves its own, from where that one was when it was taken hold of.
        let widened = CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.3)
        #expect(isClose(SelectionHandle.right.resized(widened, from: start, dx: 0.2, dy: 0), CGRect(x: 0.1, y: 0.2, width: 0.7, height: 0.3)))

        #expect(isClose(SelectionHandle.moved(start, dx: 5, dy: -5), CGRect(x: 0.6, y: 0, width: 0.4, height: 0.3)))

        let drawn = SelectionHandle.rect(from: CGPoint(x: 0.8, y: 0.9), to: CGPoint(x: 0.5, y: 1.4))
        #expect(abs(drawn.minX - 0.5) < 0.0001 && abs(drawn.maxX - 0.8) < 0.0001)
        #expect(abs(drawn.minY - 0.9) < 0.0001 && abs(drawn.maxY - 1) < 0.0001)
        // A click that barely moved still makes something that can be seen and grabbed.
        let dot = SelectionHandle.rect(from: CGPoint(x: 0.995, y: 0.5), to: CGPoint(x: 0.996, y: 0.5))
        #expect(abs(dot.width - SelectionHandle.minimumSize) < 0.0001 && dot.maxX <= 1.0001)
    }

    @Test func theViewportPlacesAreasOfThePicture() {
        let viewport = ViewerViewport()
        #expect(!viewport.hasPicture)
        viewport.report(pictureFrame: CGRect(x: 100, y: 50, width: 400, height: 600), visibleFrame: CGRect(x: 0, y: 40, width: 600, height: 660))
        #expect(viewport.hasPicture)
        #expect(viewport.frame(of: CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.25)) == CGRect(x: 200, y: 350, width: 200, height: 150))
        let fraction = viewport.normalized(CGSize(width: 40, height: -60))
        #expect(abs(fraction.width - 0.1) < 0.0001 && abs(fraction.height + 0.1) < 0.0001)
    }

    /// A selection opened under the status bar had its upper handles out of reach.
    @Test func theMiddleOfWhatIsInViewIsBelowTheStatusBar() {
        let viewport = ViewerViewport()
        #expect(viewport.visibleCenter(below: 100) == CGPoint(x: 0.5, y: 0.5))
        viewport.report(pictureFrame: CGRect(x: 0, y: 0, width: 400, height: 800), visibleFrame: CGRect(x: 0, y: 0, width: 400, height: 800))
        #expect(viewport.visibleCenter() == CGPoint(x: 0.5, y: 0.5))
        #expect(viewport.visibleCenter(below: 200) == CGPoint(x: 0.5, y: 0.625))
        // However high the bar is, the selection stays in view.
        #expect(viewport.visibleCenter(below: 5000) == CGPoint(x: 0.5, y: 0.75))
    }

    @Test func theButtonGoesInTheMiddleOrBesideASmallArea() {
        let visible = CGRect(x: 0, y: 0, width: 600, height: 700)
        let large = CGRect(x: 100, y: 100, width: 300, height: 200)
        #expect(PictureAreaButton.center(for: large, in: visible) == CGPoint(x: 250, y: 200))

        // Too small to hold it: under the area.
        let small = CGRect(x: 100, y: 100, width: 60, height: 40)
        let under = PictureAreaButton.center(for: small, in: visible)
        #expect(under.x == small.midX && under.y > small.maxY)

        // No room under it: over it.
        let low = CGRect(x: 100, y: 650, width: 60, height: 40)
        #expect(PictureAreaButton.center(for: low, in: visible).y < low.minY)
    }

    /// At the largest text sizes "Recapture" is more than twice as wide as usual.
    @Test func aLargeButtonLeavesTheHandlesAloneAndStaysInView() {
        let visible = CGRect(x: 0, y: 0, width: 390, height: 700)
        let large = CGSize(width: 240, height: 80)
        // A rectangle just opened on an iPhone has room for the usual button, and not for that one.
        let opened = CGRect(x: 136, y: 300, width: 117, height: 100)
        #expect(PictureAreaButton.center(for: opened, in: visible) == CGPoint(x: opened.midX, y: opened.midY))
        #expect(PictureAreaButton.center(for: opened, in: visible, size: large).y - large.height / 2 >= opened.maxY)

        // At the page's left edge, and at its right.
        for x in [0.0, 330.0] {
            let center = PictureAreaButton.center(for: CGRect(x: x, y: 300, width: 60, height: 60), in: visible, size: large)
            #expect(center.x - large.width / 2 >= 0 && center.x + large.width / 2 <= visible.width)
        }

        // Scrolled out of view, an area takes its button along.
        let gone = CGRect(x: 100, y: -400, width: 300, height: 200)
        #expect(PictureAreaButton.center(for: gone, in: visible) == CGPoint(x: gone.midX, y: gone.midY))
    }

    // MARK: Without a pointer

    private func percent(_ value: Double) -> String {
        value.formatted(.percent.precision(.fractionLength(0)))
    }

    @Test func aHandleSaysWhereItsEdgesAre() {
        let rect = CGRect(x: 0.2, y: 0.35, width: 0.4, height: 0.3)
        let left = String(localized: "\(percent(0.2)) from the left")
        let top = String(localized: "\(percent(0.35)) from the top")
        #expect(SelectionHandle.left.accessibilityValue(for: rect) == left)
        #expect(SelectionHandle.top.accessibilityValue(for: rect) == top)
        #expect(SelectionHandle.right.accessibilityValue(for: rect) == String(localized: "\(percent(0.6)) from the left"))
        #expect(SelectionHandle.bottom.accessibilityValue(for: rect) == String(localized: "\(percent(0.65)) from the top"))
        let corner = SelectionHandle.topLeft.accessibilityValue(for: rect)
        #expect(corner.contains(left) && corner.contains(top))
    }

    @Test func anArrowKeyMovesTheEdgesAHandleHolds() throws {
        let rect = CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.4)
        // In the arrow's direction, on both sides: not outward, as VoiceOver's adjusting is.
        #expect(SelectionHandle.left.shift(for: .leftArrow, by: 0.1) == CGSize(width: -0.1, height: 0))
        #expect(SelectionHandle.right.shift(for: .leftArrow, by: 0.1) == CGSize(width: -0.1, height: 0))
        #expect(SelectionHandle.bottomRight.shift(for: .downArrow, by: 0.1) == CGSize(width: 0, height: 0.1))
        // Nothing to this handle: left to whoever else has a use for the key.
        #expect(SelectionHandle.left.shift(for: .upArrow, by: 0.1) == nil)
        #expect(SelectionHandle.top.shift(for: .rightArrow, by: 0.1) == nil)

        let shift = try #require(SelectionHandle.top.shift(for: .upArrow, by: 0.05))
        let resized = SelectionHandle.top.resized(rect, dx: shift.width, dy: shift.height)
        #expect(abs(resized.minY - 0.15) < 0.0001 && abs(resized.maxY - 0.6) < 0.0001 && resized.minX == rect.minX)
    }

    @Test func aFoundAreaIsAdjustedWithoutAPointer() throws {
        let session = try makeSession()
        let region = try #require(session.offeredRegions.last)
        session.adjust(region)
        #expect(session.selection?.rect == region.rect)
        #expect(session.offeredRegions.count == 1)
        // VoiceOver is moved to the selection, which says what it is: nothing is announced on top of that.
        #expect(session.selectionRequest == 1)
        #expect(session.status?.spoken == nil)
    }

    @Test func anAreaIsSelectedInTheMiddleOfWhatIsInView() throws {
        let session = ArtworkCaptureSession(page: try makePage())
        #expect(session.status?.secondaryAction == nil)
        session.show([])
        // Zoomed in on the lower right quarter of the page.
        let viewport = ViewerViewport()
        viewport.report(pictureFrame: CGRect(x: -500, y: -600, width: 1000, height: 1200), visibleFrame: CGRect(x: 0, y: 0, width: 500, height: 600))
        session.viewport = viewport
        let action = try #require(session.status?.secondaryAction)
        #expect(!action.isCancellation)
        action.perform?()
        let rect = try #require(session.selection?.rect)
        #expect(abs(rect.midX - 0.75) < 0.001 && abs(rect.midY - 0.75) < 0.001)
        #expect(session.selectionRequest == 1)
        withExtendedLifetime(viewport) {}
    }

    @Test func selectAreaIsOfferedBesideFoundPicturesOnlyWithoutAPointer() throws {
        let session = try makeSession()
        #expect(session.status?.secondaryAction == nil)
        session.useWithoutPointer()
        #expect(session.status?.secondaryAction != nil)
        // The bar's other button is still the one that ends it.
        #expect(session.status?.action?.isCancellation == true)
    }

    @Test func whatIsAnnouncedIsNotAboutThePointer() throws {
        let session = ArtworkCaptureSession(page: try makePage())
        #expect(session.status?.spoken == session.status?.title)
        session.show([ArtworkCaptureSamples.photograph, ArtworkCaptureSamples.diagram])
        #expect(session.status?.spoken == String(localized: "\(2) pictures found"))
        session.pointerTapped(at: location(0.05, 0.05))
        #expect(session.status?.spoken == String(localized: "Area selected"))

        // Without words of its own, a status is announced as it reads.
        let spoken = try #require(ReviewStatus(title: "One", detail: "Two").spoken)
        #expect(spoken.contains("One") && spoken.contains("Two"))
    }

    // MARK: The capture

    @Test(.timeLimit(.minutes(10)))
    func anAreaIsCutOutOfThePictureOnScreenAndStored() async throws {
        let image = ArtworkCaptureSamples.page()
        let page = try makePage(image: image)
        let session = ArtworkCaptureSession(page: page)
        // What the viewer shows: this session looks at it, and cuts from it.
        await session.look(at: ProcessedPageImage(cgImage: image, contentID: .init(pageID: page.persistentModelID, rotation: 0, crop: nil)))
        #expect(!session.isLooking)
        let region = try #require(session.regions.first)
        expectClose(region.rect, to: ArtworkCaptureSamples.photograph)

        var reported: PageCapture?
        let wasNew: Bool = await withCheckedContinuation { continuation in
            session.onCapture = { capture, isNew in
                reported = capture
                continuation.resume(returning: isNew)
            }
            session.capture(region.rect)
        }
        let stored = try #require(reported)
        #expect(wasNew)
        #expect(stored.normalizedRect == region.rect)
        #expect(!stored.isDraft)
        #expect(stored.imageData != nil && stored.thumbnailData != nil)
        #expect(abs(stored.pixelSize.width - region.rect.width * CGFloat(image.width)) <= 2)
        #expect(page.unwrappedCaptures.count == 1)

        // Recapturing puts another area into the same illustration, and leaves its draft flag as it was.
        stored.isDraft = true
        let again = ArtworkCaptureSession(page: page, existingCapture: stored)
        await again.look(at: ProcessedPageImage(cgImage: image, contentID: .init(pageID: page.persistentModelID, rotation: 0, crop: nil)))
        var replaced: PageCapture?
        let wasNewAgain: Bool = await withCheckedContinuation { continuation in
            again.onCapture = { capture, isNew in
                replaced = capture
                continuation.resume(returning: isNew)
            }
            again.capture(ArtworkCaptureSamples.diagram)
        }
        #expect(!wasNewAgain)
        #expect(replaced === stored)
        #expect(stored.normalizedRect == ArtworkCaptureSamples.diagram)
        #expect(stored.isDraft)
        #expect(page.unwrappedCaptures.count == 1)
    }

    /// A session on `page` with `image` on screen, as after `look(at:)` — which it is, with the search for pictures called off.
    private func sessionShowing(_ image: CGImage, of page: Page, recapturing capture: PageCapture? = nil) async -> ArtworkCaptureSession {
        let session = ArtworkCaptureSession(page: page, existingCapture: capture)
        let looking = Task { await session.look(at: picture(image, of: page)) }
        looking.cancel()
        await looking.value
        return session
    }

    private func waitUntilCaptured(_ session: ArtworkCaptureSession) async throws {
        for _ in 0..<600 where session.isCapturing { try await Task.sleep(for: .milliseconds(50)) }
        try #require(!session.isCapturing, "the capture never ended")
    }

    @Test(.timeLimit(.minutes(10)))
    func cancellingLeavesTheIllustrationAsItWas() async throws {
        let image = ArtworkCaptureSamples.page()
        let page = try makePage(image: image)
        let rect = CGRect(x: 0.2, y: 0.3, width: 0.4, height: 0.2)
        let pixels = Data([1, 2, 3])
        let illustration = PageCapture(page: page, imageData: pixels, thumbnailData: nil, normalizedRect: rect, pixelSize: CGSize(width: 40, height: 20), isDraft: false)
        container.mainContext.insert(illustration)

        // Cancel while the new picture is being cut.
        let session = await sessionShowing(image, of: page, recapturing: illustration)
        var reported = false
        session.onCapture = { _, _ in reported = true }
        session.onFailure = { _ in reported = true }
        session.capture(ArtworkCaptureSamples.diagram)
        #expect(session.isCapturing)
        session.cancel()
        try await waitUntilCaptured(session)
        #expect(!reported)
        #expect(illustration.imageData == pixels)
        #expect(illustration.normalizedRect == rect)

        // A new one: nothing is added.
        let adding = await sessionShowing(image, of: page)
        let before = page.unwrappedCaptures.count
        adding.capture(ArtworkCaptureSamples.diagram)
        adding.cancel()
        try await waitUntilCaptured(adding)
        #expect(page.unwrappedCaptures.count == before)
    }

    @Test(.timeLimit(.minutes(10)))
    func aPageRotatedDuringACaptureTurnsItsPlaceToo() async throws {
        let image = ArtworkCaptureSamples.page()
        let page = try makePage(image: image)
        let area = ArtworkCaptureSamples.diagram

        // Rotated while the area is being cut.
        let session = await sessionShowing(image, of: page)
        var first: PageCapture?
        session.onCapture = { capture, _ in first = capture }
        session.capture(area)
        page.rotateDisplay(by: 90)
        try await waitUntilCaptured(session)
        #expect(try #require(first).normalizedRect == NormalizedGeometry.rotated(area, clockwise: 90))

        // Rotated before that: the picture on screen is still the one from before the turn, and the area was chosen on it.
        page.rotation = 0
        let early = await sessionShowing(image, of: page)
        var second: PageCapture?
        early.onCapture = { capture, _ in second = capture }
        page.rotateDisplay(by: 270)
        early.capture(area)
        try await waitUntilCaptured(early)
        #expect(try #require(second).normalizedRect == NormalizedGeometry.rotated(area, clockwise: 270))
    }

    @Test(.timeLimit(.minutes(10)))
    func otherPixelsOfThePageDoNotEndTheSearch() async throws {
        let image = ArtworkCaptureSamples.page()
        let page = try makePage(image: image)
        let session = ArtworkCaptureSession(page: page)
        let looking = Task { await session.look(at: picture(image, of: page)) }
        // Once the search has begun: contrast or black point is changed, and the page's picture made anew.
        await Task.yield()
        session.use(picture(ArtworkCaptureSamples.page(), of: page))
        await looking.value
        #expect(!session.isLooking)
        expectClose(try #require(session.regions.first).rect, to: ArtworkCaptureSamples.photograph)
    }

    @Test(.timeLimit(.minutes(10)))
    func anIllustrationRemovedMeanwhileIsNotLookedFor() async throws {
        let image = ArtworkCaptureSamples.page()
        let page = try makePage(image: image)
        let illustration = PageCapture(page: page, imageData: nil, thumbnailData: nil, normalizedRect: ArtworkCaptureSamples.photograph, pixelSize: CGSize(width: 40, height: 20), isDraft: false)
        container.mainContext.insert(illustration)
        try container.mainContext.save()
        let session = await sessionShowing(image, of: page, recapturing: illustration)
        #expect(session.selection?.source == .existing)

        // Removed from the text, and then the page is rotated under the overlay.
        container.mainContext.delete(illustration)
        try container.mainContext.save()
        page.rotateDisplay(by: 90)
        let looking = Task { await session.look(at: picture(image, of: page)) }
        looking.cancel()
        await looking.value
        #expect(session.selection == nil)
    }

    // MARK: Perspective

    private func picture(_ image: CGImage, of page: Page) -> ProcessedPageImage {
        ProcessedPageImage(cgImage: image, contentID: .init(pageID: page.persistentModelID, rotation: page.rotation, crop: nil))
    }

    @Test(.timeLimit(.minutes(10)))
    func theFoundAreasGoWithThePictureAndAreFoundAgain() async throws {
        // What the rulers are for: a page photographed askew — the sample page, turned six degrees the wrong way.
        let askew = try #require(PictureWarp(straighten: -6).applied(to: ArtworkCaptureSamples.page()))
        let page = try makePage(image: askew)
        let session = ArtworkCaptureSession(page: page)
        await session.look(at: picture(askew, of: page))
        // Askew, the photograph is found as the upright rectangle it lies in, more or less.
        let before = try #require(session.offeredRegions.first).rect
        #expect(before.intersects(ArtworkCaptureSamples.photograph))

        // Straightened: at once, the area is the upright rectangle around where the picture went…
        let warp = PictureWarp(straighten: 6)
        let size = CGSize(width: askew.width, height: askew.height)
        session.setPictureWarp(warp)
        #expect(session.pictureWarp == warp)
        let carried = try #require(session.offeredRegions.first).rect
        #expect(carried == PictureWarp.identity.rect(before, asSeenThrough: warp, pictureSize: size))

        // …and once the rulers have rested the page is looked at again, as it is shown now: the photograph, square, where it was drawn.
        var found: CGRect?
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(100))
            if let region = session.regions.first, region.rect != before {
                found = region.rect
                break
            }
        }
        let again = try #require(found, "the page was not looked at again")
        expectClose(again, to: ArtworkCaptureSamples.photograph)
        // Nothing is carried across any more: what was found is where it is shown.
        #expect(session.offeredRegions.first?.rect == again)
    }

    @Test(.timeLimit(.minutes(10)))
    func aCaptureIsCutFromThePictureAsItIsShown() async throws {
        let image = ArtworkCaptureSamples.page()
        let page = try makePage(image: image)
        let session = ArtworkCaptureSession(page: page)
        await session.look(at: picture(image, of: page))
        let warp = PictureWarp(straighten: -5, horizontal: 10)
        session.setPictureWarp(warp)

        let area = CGRect(x: 0.25, y: 0.3, width: 0.4, height: 0.2)
        var reported: PageCapture?
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            session.onCapture = { capture, _ in
                reported = capture
                continuation.resume()
            }
            session.capture(area)
        }
        let stored = try #require(reported)
        // As large as the area is on screen…
        #expect(abs(stored.pixelSize.width - area.width * CGFloat(image.width)) <= 2)
        #expect(abs(stored.pixelSize.height - area.height * CGFloat(image.height)) <= 2)
        // …and remembered by where it came from on the page as it is: the upright rectangle around it there.
        let place = try #require(warp.rect(area, asSeenThrough: .identity, pictureSize: CGSize(width: image.width, height: image.height)))
        #expect(stored.normalizedRect == place)
        #expect(stored.normalizedRect != area)

        // The same pixels the picture shows there.
        let shown = try #require(warp.applied(to: image, croppedTo: area))
        let data = try #require(stored.imageData)
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let crop = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(crop.width == shown.width && crop.height == shown.height)
    }

    @Test func turningThePageStartsThePerspectiveOver() throws {
        let page = try makePage()
        let session = ArtworkCaptureSession(page: page)
        session.setPictureWarp(PictureWarp(vertical: 12))
        #expect(session.pictureWarp == PictureWarp(vertical: 12))
        // Turned to another side, the page is another picture: shown as it is, from the moment it is turned.
        page.rotation = 90
        #expect(session.pictureWarp.isIdentity)
        // And a ruler moved from there counts from zero.
        var next = session.pictureWarp
        next[.straighten] = 3
        session.setPictureWarp(next)
        #expect(session.pictureWarp == PictureWarp(straighten: 3))
    }

    @Test func thePointerNearAnEdgeBringsTheRulersOut() throws {
        let session = try makeSession()
        let visible = CGRect(x: 0, y: 40, width: 800, height: 560)
        func pointer(at x: CGFloat, _ y: CGFloat) -> ViewerPointerLocation {
            ViewerPointerLocation(point: CGPoint(x: 2, y: 2), pictureSize: CGSize(width: 500, height: 650), viewPoint: CGPoint(x: x, y: y), visibleFrame: visible)
        }
        session.pointerMoved(to: pointer(at: 400, 300))
        #expect(session.pointerEdges.isEmpty)
        session.pointerMoved(to: pointer(at: 400, 570))
        #expect(session.pointerEdges == .bottom)
        session.pointerMoved(to: pointer(at: 770, 300))
        #expect(session.pointerEdges == .trailing)
        session.pointerMoved(to: pointer(at: 780, 590))
        #expect(session.pointerEdges == [.bottom, .trailing])
        // Gone from the viewer, or somewhere its place in the viewer isn't known.
        session.pointerMoved(to: nil)
        #expect(session.pointerEdges.isEmpty)
        session.pointerMoved(to: location(0.5, 0.5))
        #expect(session.pointerEdges.isEmpty)
    }

    @Test func thePointerOnTheRulersIsNotOnThePictureUnderThem() throws {
        let session = try makeSession()
        let onPhotograph = location(ArtworkCaptureSamples.photograph.midX, ArtworkCaptureSamples.photograph.midY)
        session.pointerMoved(to: onPhotograph)
        #expect(session.highlightedRegion != nil)
        // A capsule has come up over that spot, and the pointer is on it.
        session.pointerIsOnControls(true)
        #expect(session.highlightedRegion == nil)
        session.pointerMoved(to: onPhotograph)
        #expect(session.highlightedRegion == nil)
        session.pointerIsOnControls(false)
        session.pointerMoved(to: onPhotograph)
        #expect(session.highlightedRegion != nil)
    }
}
