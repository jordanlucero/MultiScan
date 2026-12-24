//
//  PictureWarpTests.swift
//  MultiScanTests
//
//  The picture turned in space (`PictureWarp.swift`): one projection, used three ways, and the three have to agree —
//  - **the projection itself**: nothing moves without a warp, the middle never moves, and each ruler does what its name says, the way its sign says;
//  - **the viewer's layer transform** puts a layer's points where the projection does — anchored at its middle counting down (UIKit) and at its corner counting up (AppKit);
//  - **the pixels** land there too: a dot drawn on a page is found, after Core Image has moved it, where the projection says;
//  - **places** carried from one warp to another, and the path between two warps.
//
//  What it looks like on screen, and going back in one motion, need a screen: the "perspective" preview in `ArtworkCaptureOverlay.swift`, and `ViewerOverlayTests` for what the scroll view does with it.
//

import CoreGraphics
import Foundation
import QuartzCore
import simd
import Testing
@testable import MultiScan

@Suite("Picture perspective")
struct PictureWarpTests {
    private let size = CGSize(width: 600, height: 800)
    private let warps = [
        PictureWarp(straighten: 12),
        PictureWarp(vertical: 20),
        PictureWarp(horizontal: -15),
        PictureWarp(straighten: -7, vertical: 11, horizontal: 6),
        PictureWarp(straighten: 45, vertical: 30, horizontal: 30)
    ]

    /// Where a point of the picture goes, in the picture's own units.
    private func moved(_ warp: PictureWarp, _ x: CGFloat, _ y: CGFloat) -> CGPoint {
        let point = warp.matrix(for: size) * SIMD3(Double(x), Double(y), 1)
        return CGPoint(x: point.x / point.z, y: point.y / point.z)
    }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot(a.x - b.x, a.y - b.y)
    }

    /// A layer transform applied to a point given from the layer's anchor, the way Core Animation applies one.
    private func applied(_ transform: CATransform3D, to point: CGPoint) -> CGPoint {
        let x = point.x * transform.m11 + point.y * transform.m21 + transform.m41
        let y = point.x * transform.m12 + point.y * transform.m22 + transform.m42
        let w = point.x * transform.m14 + point.y * transform.m24 + transform.m44
        return CGPoint(x: x / w, y: y / w)
    }

    // MARK: The projection

    @Test func nothingMovesWithoutAWarp() {
        #expect(PictureWarp.identity.isIdentity)
        #expect(PictureWarp.identity.matrix(for: size) == matrix_identity_double3x3)
        #expect(CATransform3DIsIdentity(PictureWarp.identity.layerTransform(size: size, anchor: .zero, yRunsUp: true)))
        let place = CGPoint(x: 0.3, y: 0.8)
        #expect(PictureWarp.identity.projection(forPictureOfSize: size)(place) == place)
    }

    @Test func theMiddleStaysWhereItIs() {
        for warp in warps {
            #expect(distance(moved(warp, 300, 400), CGPoint(x: 300, y: 400)) < 0.0001, "\(warp)")
            #expect(distance(warp.projection(forPictureOfSize: size)(CGPoint(x: 0.5, y: 0.5)), CGPoint(x: 0.5, y: 0.5)) < 0.000001, "\(warp)")
        }
    }

    @Test func straighteningTurnsThePictureClockwise() {
        let warp = PictureWarp(straighten: 10)
        // The middle of the top edge swings to the right and down a little; nothing changes size.
        let top = moved(warp, 300, 0)
        #expect(top.x > 300 && top.y > 0)
        #expect(abs(distance(top, CGPoint(x: 300, y: 400)) - 400) < 0.001)
        #expect(abs(distance(moved(warp, 0, 0), moved(warp, 600, 0)) - 600) < 0.001)
        // By the angle asked for.
        #expect(abs(atan2(top.x - 300, 400 - top.y) * 180 / .pi - 10) < 0.0001)
    }

    @Test func verticalPerspectiveBringsTheTopCloser() {
        let warp = PictureWarp(vertical: 15)
        let top = distance(moved(warp, 0, 0), moved(warp, 600, 0))
        let bottom = distance(moved(warp, 0, 800), moved(warp, 600, 800))
        #expect(top > 600 && bottom < 600)
        // Level stays level, and the other way round is the mirror image.
        #expect(abs(moved(warp, 0, 0).y - moved(warp, 600, 0).y) < 0.0001)
        let away = PictureWarp(vertical: -15)
        #expect(abs(distance(moved(away, 0, 800), moved(away, 600, 800)) - top) < 0.0001)
    }

    @Test func horizontalPerspectiveBringsTheRightSideCloser() {
        let warp = PictureWarp(horizontal: 15)
        let left = distance(moved(warp, 0, 0), moved(warp, 0, 800))
        let right = distance(moved(warp, 600, 0), moved(warp, 600, 800))
        #expect(right > 800 && left < 800)
        #expect(abs(moved(warp, 600, 0).x - moved(warp, 600, 800).x) < 0.0001)
    }

    @Test func aProjectionAndItsInverseUndoEachOther() {
        for warp in warps {
            let projection = warp.projection(forPictureOfSize: size)
            for place in [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0.25), CGPoint(x: 0.4, y: 0.9)] {
                #expect(distance(projection.inverse(projection(place)), place) < 0.000001, "\(warp)")
            }
        }
    }

    @Test func aProjectionInFractionsIsTheSameAsInPixels() {
        for warp in warps {
            let there = warp.projection(forPictureOfSize: size)(CGPoint(x: 0.25, y: 0.1))
            let pixels = moved(warp, 150, 80)
            #expect(distance(CGPoint(x: there.x * 600, y: there.y * 800), pixels) < 0.0001, "\(warp)")
        }
    }

    // MARK: Places

    @Test func aPlaceIsCarriedFromOneWarpToAnother() throws {
        let area = CGRect(x: 0.3, y: 0.4, width: 0.3, height: 0.2)
        let warp = PictureWarp(straighten: 8, vertical: 10)

        // Shown the same way, a place is where it was.
        #expect(warp.rect(area, asSeenThrough: warp, pictureSize: size) == area)

        // Turned, it is the upright rectangle around where its corners went.
        let turned = try #require(PictureWarp.identity.rect(area, asSeenThrough: warp, pictureSize: size))
        let projection = warp.projection(forPictureOfSize: size)
        for corner in projection.corners(of: area) {
            #expect(turned.insetBy(dx: -0.000001, dy: -0.000001).contains(corner))
        }
        #expect(turned.width > area.width && turned.height > area.height)

        // And back: around where it was — the rectangle around a rectangle around it.
        let back = try #require(warp.rect(turned, asSeenThrough: .identity, pictureSize: size))
        #expect(back.insetBy(dx: -0.000001, dy: -0.000001).contains(area))

        // Kept to the picture, and gone once nothing of it is on the picture.
        let corner = CGRect(x: 0.9, y: 0, width: 0.1, height: 0.05)
        let kept = PictureWarp.identity.rect(CGRect(x: 0.8, y: 0.05, width: 0.2, height: 0.2), asSeenThrough: PictureWarp(straighten: 20), pictureSize: size)
        #expect(kept.map { $0.maxX <= 1 && $0.minY >= 0 } == true)
        #expect(PictureWarp.identity.rect(corner, asSeenThrough: PictureWarp(straighten: -40), pictureSize: size) == nil)
    }

    @Test func aSlantedLineOfTextIsTakenInPiecesNoLargerThanItIs() {
        // A line of text across the page, on a page turned by ten degrees: its four corners, as Vision gives them.
        let line = CGRect(x: 0.1, y: 0.3, width: 0.8, height: 0.02)
        let projection = PictureWarp(straighten: 10).projection(forPictureOfSize: size)
        let corners = projection.corners(of: line)
        let pieces = ArtworkDetector.pieces(ofLine: (corners[0], corners[1], corners[2], corners[3]), onPictureOfSize: size)
        // The upright rectangle around the whole line would be a tenth of the page high; no piece is anywhere near that.
        #expect((corners.map(\.y).max() ?? 0) - (corners.map(\.y).min() ?? 0) > 0.1)
        #expect(pieces.count >= 20)
        #expect(pieces.allSatisfy { $0.height < 0.05 })
        // Together they still cover the line, from one end to the other.
        for end in [projection(CGPoint(x: line.minX + 0.001, y: line.midY)), projection(CGPoint(x: line.maxX - 0.001, y: line.midY))] {
            #expect(pieces.contains { $0.insetBy(dx: -0.0001, dy: -0.0001).contains(end) })
        }

        // A level line is its own box, cut up: nothing more, nothing less.
        let level = ArtworkDetector.pieces(
            ofLine: (CGPoint(x: line.minX, y: line.minY), CGPoint(x: line.maxX, y: line.minY), CGPoint(x: line.maxX, y: line.maxY), CGPoint(x: line.minX, y: line.maxY)),
            onPictureOfSize: size
        )
        let union = level.reduce(CGRect.null) { $0.union($1) }
        #expect(abs(union.minX - line.minX) < 0.000001 && abs(union.maxX - line.maxX) < 0.000001)
        #expect(abs(union.minY - line.minY) < 0.000001 && abs(union.maxY - line.maxY) < 0.000001)
        #expect(abs(level.reduce(0) { $0 + $1.width * $1.height } - line.width * line.height) < 0.000001)
    }

    // MARK: The viewer

    @Test func theLayerTransformPutsPointsWhereTheProjectionDoes() {
        for warp in warps {
            for place in [CGPoint(x: 0, y: 0), CGPoint(x: 600, y: 0), CGPoint(x: 600, y: 800), CGPoint(x: 120, y: 650)] {
                let expected = moved(warp, place.x, place.y)

                // UIKit: the layer counts y down, and its transform acts about its middle.
                let middle = CGPoint(x: 300, y: 400)
                let down = applied(warp.layerTransform(size: size, anchor: middle, yRunsUp: false), to: CGPoint(x: place.x - middle.x, y: place.y - middle.y))
                #expect(distance(CGPoint(x: down.x + middle.x, y: down.y + middle.y), expected) < 0.001, "\(warp) at \(place), counting down")

                // AppKit: the layer counts y up, and its transform acts about its lower-left corner.
                let up = applied(warp.layerTransform(size: size, anchor: .zero, yRunsUp: true), to: CGPoint(x: place.x, y: 800 - place.y))
                #expect(distance(CGPoint(x: up.x, y: 800 - up.y), expected) < 0.001, "\(warp) at \(place), counting up")
            }
        }
    }

    @Test func aChangeGoesTheWayTheRulersWould() {
        let start = PictureWarp(straighten: 10, vertical: -20, horizontal: 6)
        #expect(start.interpolated(to: .identity, progress: 0) == start)
        #expect(start.interpolated(to: .identity, progress: 1) == .identity)
        let halfway = start.interpolated(to: .identity, progress: 0.5)
        #expect(halfway == PictureWarp(straighten: 5, vertical: -10, horizontal: 3))
    }

    @Test func aRulerStaysWithinItsRange() {
        var warp = PictureWarp()
        warp[.straighten] = 80
        warp[.vertical] = -80
        warp[.horizontal] = 12
        #expect(warp == PictureWarp(straighten: 45, vertical: -30, horizontal: 12))
        #expect(warp[.vertical] == -30)
    }

    // MARK: The pixels

    /// A white page with one dark dot on it, and where the middle of the dot is (from the upper-left corner).
    private func dottedPage(at place: CGPoint) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        // Core Graphics counts from the bottom.
        context.fillEllipse(in: CGRect(x: place.x - 7, y: size.height - place.y - 7, width: 14, height: 14))
        return try #require(context.makeImage())
    }

    /// `page` with a dark border all round it, the same size: a page photographed on a desk.
    private func onADesk(_ page: CGImage) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: page.width, height: page.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let bounds = CGRect(x: 0, y: 0, width: page.width, height: page.height)
        context.setFillColor(CGColor(gray: 0.1, alpha: 1))
        context.fill(bounds)
        context.draw(page, in: bounds.insetBy(dx: 40, dy: 40))
        return try #require(context.makeImage())
    }

    /// The middle of everything dark on `image`, from the upper-left corner. `nil` when nothing on it is dark.
    private func middleOfTheInk(on image: CGImage) throws -> CGPoint? {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var sumX = 0.0, sumY = 0.0, weight = 0.0
        for y in 0..<height {
            for x in 0..<width {
                let ink = 255 - Double(pixels[(y * width + x) * 4])
                guard ink > 40 else { continue }
                sumX += (Double(x) + 0.5) * ink
                sumY += (Double(y) + 0.5) * ink
                weight += ink
            }
        }
        // The bitmap's first row is the top one.
        return weight > 0 ? CGPoint(x: sumX / weight, y: sumY / weight) : nil
    }

    @Test func pixelsLandWhereTheProjectionSays() throws {
        let place = CGPoint(x: 180, y: 240)
        let page = try dottedPage(at: place)
        let drawn = try #require(try middleOfTheInk(on: page))
        #expect(distance(drawn, place) < 0.6)

        for warp in [PictureWarp(straighten: 12), PictureWarp(vertical: 20), PictureWarp(horizontal: -15), PictureWarp(straighten: -7, vertical: 11, horizontal: 6)] {
            let turned = try #require(warp.applied(to: page))
            #expect(turned.width == page.width && turned.height == page.height)
            let found = try #require(try middleOfTheInk(on: turned))
            #expect(distance(found, moved(warp, place.x, place.y)) < 1.5, "\(warp): the dot is at \(found)")
        }
    }

    @Test func aPartOfTheTurnedPictureIsCutWhereItIsShown() throws {
        let place = CGPoint(x: 180, y: 240)
        let page = try dottedPage(at: place)
        let warp = PictureWarp(straighten: -7, vertical: 11, horizontal: 6)
        let landed = moved(warp, place.x, place.y)

        // A hundred pixels square around where the dot is shown: the dot is in the middle of it.
        let around = CGRect(x: (landed.x.rounded() - 50) / 600, y: (landed.y.rounded() - 50) / 800, width: 100.0 / 600, height: 100.0 / 800)
        let cut = try #require(warp.applied(to: page, croppedTo: around))
        #expect(cut.width == 100 && cut.height == 100)
        let inTheCut = try #require(try middleOfTheInk(on: cut))
        #expect(distance(inTheCut, CGPoint(x: 50, y: 50)) < 2)

        // Where the picture no longer reaches, its edge goes on: the corner a white page was turned away from is white, not a hole…
        let unit = CGRect(x: 0, y: 0, width: 0.05, height: 0.04)
        let corner = try #require(PictureWarp(straighten: 20).applied(to: page, croppedTo: unit))
        #expect(try middleOfTheInk(on: corner) == nil)
        // …and the corner of a page photographed on a dark desk is more desk.
        let desk = try onADesk(page)
        let deskCorner = try #require(PictureWarp(straighten: 20).applied(to: desk, croppedTo: unit))
        let inkInTheCorner = try #require(try middleOfTheInk(on: deskCorner))
        #expect(distance(inkInTheCorner, CGPoint(x: CGFloat(deskCorner.width) / 2, y: CGFloat(deskCorner.height) / 2)) < 1)

        // And smaller, for looking at: the same picture at the size asked for.
        let small = try #require(warp.applied(to: page, longestSide: 400))
        #expect(small.width == 300 && small.height == 400)
        let inTheSmall = try #require(try middleOfTheInk(on: small))
        #expect(distance(inTheSmall, CGPoint(x: landed.x / 2, y: landed.y / 2)) < 1.5)
    }
}
