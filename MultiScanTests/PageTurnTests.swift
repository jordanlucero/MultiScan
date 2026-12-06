//
//  PageTurnTests.swift
//  MultiScanTests
//
//  The decisions behind the viewer's rotation animation (`PageTurnAnimator`, ZoomableImageView.swift): which way the picture turns, which bitmap may take the place of the one on screen, and that a turn keeps the picture's middle where it is. The animation itself needs a screen to be looked at.
//

import CoreGraphics
import QuartzCore
import SwiftData
import Testing
@testable import MultiScan

@Suite("Page turn animation")
struct PageTurnTests {
    private typealias ContentID = ProcessedPageImage.ContentID

    private let container = Fixtures.container()

    /// Two pages' identifiers: the page on screen and another one.
    private func pageIDs() -> (shown: PersistentIdentifier, other: PersistentIdentifier) {
        let pages = Fixtures.sortedPages(of: Fixtures.makeProject(texts: ["one", "two"], in: container.mainContext))
        return (pages[0].persistentModelID, pages[1].persistentModelID)
    }

    private func makeBitmap() throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: 4, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try #require(context.makeImage())
    }

    /// A 1600×1000 picture shown at half size in an 800×600 area, already in the middle of it.
    private func makeGeometry() -> PageTurnAnimator.Geometry {
        let layer = CALayer()
        layer.bounds = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        return PageTurnAnimator.Geometry(layer: layer, zoom: 0.5, viewport: CGSize(width: 800, height: 600), centerOffset: .zero, clockwise: 1)
    }

    @Test func turnsTheWayItWasAsked() {
        // Rotate Clockwise adds 90°, Rotate Counterclockwise adds 270°: a quarter turn each, in opposite directions.
        #expect(PageTurnAnimator.shortestTurn(from: 0, to: 90) == 90)
        #expect(PageTurnAnimator.shortestTurn(from: 0, to: 270) == -90)
        #expect(PageTurnAnimator.shortestTurn(from: 270, to: 0) == 90)
        #expect(PageTurnAnimator.shortestTurn(from: 90, to: 0) == -90)
        #expect(PageTurnAnimator.shortestTurn(from: 0, to: 180) == 180)
        #expect(PageTurnAnimator.shortestTurn(from: 90, to: 90) == 0)
        // Where the picture stands is not reduced to 0…359: two turns one way, then a third.
        #expect(PageTurnAnimator.shortestTurn(from: 180, to: 270) == 90)
        #expect(PageTurnAnimator.shortestTurn(from: -180, to: 90) == -90)
        #expect(PageTurnAnimator.shortestTurn(from: 450, to: 0) == -90)
    }

    @Test func aSecondTurnCarriesOnFromTheFirst() {
        let page = pageIDs().shown
        let shown = ContentID(pageID: page, rotation: 0, crop: nil)
        let animator = PageTurnAnimator()

        animator.turn(toward: ContentID(pageID: page, rotation: 90, crop: nil), from: shown, geometry: makeGeometry()) {}
        #expect(animator.degrees == 90)
        #expect(animator.isAnimating)

        // Asked again with nothing new: the turn under way is left alone.
        animator.turn(toward: ContentID(pageID: page, rotation: 90, crop: nil), from: shown, geometry: makeGeometry()) {}
        #expect(animator.degrees == 90)

        // Clockwise again before the bitmap for 90° arrived: on to 180°, not back.
        animator.turn(toward: ContentID(pageID: page, rotation: 180, crop: nil), from: shown, geometry: makeGeometry()) {}
        #expect(animator.degrees == 180)

        // Counterclockwise twice: back where the bitmap is.
        animator.turn(toward: ContentID(pageID: page, rotation: 90, crop: nil), from: shown, geometry: makeGeometry()) {}
        animator.turn(toward: shown, from: shown, geometry: makeGeometry()) {}
        #expect(animator.degrees == 0)

        // Counterclockwise from rest turns the other way.
        animator.turn(toward: ContentID(pageID: page, rotation: 270, crop: nil), from: shown, geometry: makeGeometry()) {}
        #expect(animator.degrees == -90)
    }

    @Test func onlyTheSamePictureTurns() {
        let ids = pageIDs()
        let shown = ContentID(pageID: ids.shown, rotation: 0, crop: nil)
        let animator = PageTurnAnimator()

        // Another page is on its way: its rotation says nothing about the picture on screen.
        animator.turn(toward: ContentID(pageID: ids.other, rotation: 90, crop: nil), from: shown, geometry: makeGeometry()) {}
        #expect(animator.degrees == 0)

        // The same page showing another region of its scan (separated, rejoined) is another picture too.
        let half = CGRect(x: 0, y: 0, width: 0.5, height: 1)
        animator.turn(toward: ContentID(pageID: ids.shown, rotation: 90, crop: half), from: shown, geometry: makeGeometry()) {}
        #expect(animator.degrees == 0)

        // Nothing asked for (Reduce Motion, the original-scan sheet), nothing on screen yet, or no room to lay the picture out.
        animator.turn(toward: nil, from: shown, geometry: makeGeometry()) {}
        animator.turn(toward: ContentID(pageID: ids.shown, rotation: 90, crop: nil), from: nil, geometry: makeGeometry()) {}
        animator.turn(toward: ContentID(pageID: ids.shown, rotation: 90, crop: nil), from: shown, geometry: nil) {}
        #expect(animator.degrees == 0)
        #expect(!animator.isAnimating)
    }

    @Test func theNewBitmapWaitsForTheTurnToEnd() throws {
        let ids = pageIDs()
        let bitmap = try makeBitmap()
        let shown = ContentID(pageID: ids.shown, rotation: 0, crop: nil)
        let turned = ContentID(pageID: ids.shown, rotation: 90, crop: nil)
        let animator = PageTurnAnimator()

        // Before anything turns, every bitmap is shown as it comes.
        #expect(animator.admits(bitmap, contentID: turned, over: shown))
        #expect(animator.admits(bitmap, contentID: turned, over: nil))

        animator.turn(toward: turned, from: shown, geometry: makeGeometry()) {}

        // The bitmap the picture is turning toward is kept for when it has turned.
        #expect(!animator.admits(bitmap, contentID: turned, over: shown))
        #expect(animator.takeWaiting()?.contentID == turned)
        #expect(animator.takeWaiting() == nil)

        // One for an orientation the page has left again is passed over, and nothing is kept.
        let stale = ContentID(pageID: ids.shown, rotation: 180, crop: nil)
        #expect(!animator.admits(bitmap, contentID: stale, over: shown))
        #expect(animator.takeWaiting() == nil)

        // Another page's bitmap replaces the picture at once, turning or not.
        #expect(animator.admits(bitmap, contentID: ContentID(pageID: ids.other, rotation: 0, crop: nil), over: shown))

        // Replacing the bitmap ends the turn; the one that was asked for is then simply shown.
        #expect(!animator.admits(bitmap, contentID: turned, over: shown))
        animator.reset()
        #expect(animator.degrees == 0)
        #expect(!animator.isAnimating)
        #expect(animator.takeWaiting() == nil)
        #expect(animator.admits(bitmap, contentID: turned, over: shown))
    }

    @Test func aTurnKeepsThePictureCentered() {
        let quarterTurn = PageTurnAnimator.Pose(angle: .pi / 2, scale: 1.25, offset: .zero)
        func isClose(_ a: CGPoint, _ b: CGPoint) -> Bool { abs(a.x - b.x) < 0.001 && abs(a.y - b.y) < 0.001 }

        // AppKit: the layer is anchored at its corner, so its center is half its size away.
        let center = CGPoint(x: 800, y: 500)
        #expect(isClose(center.applying(quarterTurn.transform(aroundCenter: center)), center))
        // UIKit: anchored at its center.
        #expect(isClose(CGPoint.zero.applying(quarterTurn.transform(aroundCenter: .zero)), .zero))

        // A picture that was off-center ends up where its offset says, whatever the turn.
        let moved = PageTurnAnimator.Pose(angle: -.pi / 2, scale: 0.6, offset: CGPoint(x: 40, y: -25))
        #expect(isClose(center.applying(moved.transform(aroundCenter: center)), CGPoint(x: 840, y: 475)))

        // Turned and scaled as asked: a point one unit to the right of the center.
        let right = CGPoint(x: center.x + 1, y: center.y).applying(quarterTurn.transform(aroundCenter: center))
        #expect(isClose(right, CGPoint(x: center.x, y: center.y + 1.25)))

        // Halfway between two placements is halfway in each part.
        let halfway = PageTurnAnimator.Pose(angle: 0, scale: 1, offset: .zero).interpolated(to: moved, progress: 0.5)
        #expect(abs(halfway.angle + .pi / 4) < 0.001)
        #expect(abs(halfway.scale - 0.8) < 0.001)
        #expect(isClose(halfway.offset, CGPoint(x: 20, y: -12.5)))
    }
}
