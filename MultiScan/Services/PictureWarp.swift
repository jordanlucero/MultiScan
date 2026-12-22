//
//  PictureWarp.swift
//  MultiScan
//
//  How the page's picture is turned in space while something is drawn on it: straightened, and its perspective shifted up–down and left–right — the three controls of Photos' crop tool. Capturing artwork has them (`ArtworkCaptureOverlay.swift`), so that an illustration photographed at an angle can be squared up before it is cut out. Nothing about a page is changed by it: it lasts as long as the overlay does, and what it leaves behind is the capture.
//
//  ## One model, three uses
//  The picture is a flat sheet, turned about its own middle and looked at from a fixed distance. `matrix(for:)` is that as a 3 × 3 projective matrix, and everything else comes from it — which is what keeps what is seen, what is found, and what is cut the same thing:
//  - **The viewer** shows it as a transform on the picture's layer (`layerTransform`). Nothing is rendered again while a ruler is dragged, and going back is an animation over the same path (`interpolated(to:progress:)`).
//  - **A capture** is cut from pixels moved the same way (`applied(to:)`): Core Image's `CIPerspectiveTransformWithExtent`, told where the four corners land.
//  - **Places on the page** — the pictures found on it, the rectangle a capture is remembered by — are carried across with `Projection`.
//
//  Core Image has a filter that takes the three angles itself (`CIPerspectiveRotate`). It isn't used: it doesn't say where it puts things (its `outputTransform` can't be read from Swift — asking for it by key raises an exception), it turns the camera rather than the sheet, so the picture slides away as it tilts, and what the viewer shows has to be exactly what is cut.
//
//  Pure, and tested (`PictureWarpTests`).
//

import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import QuartzCore
import simd

nonisolated struct PictureWarp: Equatable, Sendable {
    /// Degrees. Positive turns the picture clockwise.
    var straighten: Double = 0
    /// Degrees. Positive tips the top of the picture toward the viewer — it gets wider, the bottom narrower.
    var vertical: Double = 0
    /// Degrees. Positive swings the right side toward the viewer — it gets taller, the left side shorter.
    var horizontal: Double = 0

    static let identity = PictureWarp()

    var isIdentity: Bool { self == .identity }

    /// The distance the sheet is looked at from, in units of its longer side. Closer exaggerates the perspective a given angle makes; this is about what a phone's main camera sees a page from.
    static let viewingDistance = 1.25

    // MARK: The three adjustments

    /// One of the three things that can be adjusted — what a ruler is for.
    enum Adjustment: String, CaseIterable, Identifiable, Sendable {
        case straighten, vertical, horizontal

        var id: Self { self }

        /// Degrees either way. Photos' own limits.
        var range: ClosedRange<Double> {
            self == .straighten ? -45...45 : -30...30
        }

        /// What it is called, everywhere: beside a ruler, in the menu, to VoiceOver. One word each, as in Photos — "Vertical Perspective" and "Horizontal Perspective" were tried and were too wordy.
        var title: String {
            switch self {
            case .straighten: String(localized: "Straighten", comment: "Perspective adjustment while capturing artwork: turns the picture")
            case .vertical: String(localized: "Vertical", comment: "Perspective adjustment while capturing artwork: tips the picture's top toward or away from the viewer")
            case .horizontal: String(localized: "Horizontal", comment: "Perspective adjustment while capturing artwork: swings the picture's side toward or away from the viewer")
            }
        }

        /// Photos' symbols for the three.
        var symbol: String {
            switch self {
            case .straighten: "level"
            case .vertical: "trapezoid.and.line.vertical"
            case .horizontal: "trapezoid.and.line.horizontal"
            }
        }
    }

    subscript(adjustment: Adjustment) -> Double {
        get {
            switch adjustment {
            case .straighten: straighten
            case .vertical: vertical
            case .horizontal: horizontal
            }
        }
        set {
            let value = min(max(newValue, adjustment.range.lowerBound), adjustment.range.upperBound)
            switch adjustment {
            case .straighten: straighten = value
            case .vertical: vertical = value
            case .horizontal: horizontal = value
            }
        }
    }

    /// Part of the way from this to `other` — the path the rulers would take if they were dragged there together.
    func interpolated(to other: PictureWarp, progress: Double) -> PictureWarp {
        PictureWarp(
            straighten: straighten + (other.straighten - straighten) * progress,
            vertical: vertical + (other.vertical - vertical) * progress,
            horizontal: horizontal + (other.horizontal - horizontal) * progress
        )
    }

    // MARK: The projection

    /// Where the points of a picture of `size` go, as a projective matrix on (x, y, 1) — in the units of `size`, counted from the upper-left corner. The middle of the picture stays where it is.
    func matrix(for size: CGSize) -> simd_double3x3 {
        guard !isIdentity, size.width > 0, size.height > 0 else { return matrix_identity_double3x3 }
        let distance = Self.viewingDistance * Double(max(size.width, size.height))
        let pitch = vertical * .pi / 180, yaw = horizontal * .pi / 180, roll = straighten * .pi / 180

        // About the middle, with x to the right, y down, and z toward the viewer: swung about the vertical axis, tipped about the horizontal one, and seen from `distance` — nearer is larger.
        let tilted = simd_double3x3(rows: [
            SIMD3(distance * cos(yaw), 0, 0),
            SIMD3(distance * sin(pitch) * sin(yaw), distance * cos(pitch), 0),
            SIMD3(-cos(pitch) * sin(yaw), sin(pitch), distance)
        ])
        // Then turned in the plane it is seen in. (With y down this is clockwise for a positive angle.)
        let turned = simd_double3x3(rows: [
            SIMD3(cos(roll), -sin(roll), 0),
            SIMD3(sin(roll), cos(roll), 0),
            SIMD3(0, 0, 1)
        ])
        let middle = SIMD2(Double(size.width) / 2, Double(size.height) / 2)
        return Self.translation(middle) * turned * tilted * Self.translation(-middle)
    }

    /// The same for places given as fractions of the picture (0…1 across and down) — what an overlay works in. The picture's proportions still matter: a turn isn't the same thing on a tall sheet as on a wide one.
    func projection(forPictureOfSize size: CGSize) -> Projection {
        guard !isIdentity, size.width > 0, size.height > 0 else { return .identity }
        let scale = simd_double3x3(diagonal: SIMD3(Double(size.width), Double(size.height), 1))
        return Projection(matrix: scale.inverse * matrix(for: size) * scale)
    }

    private static func translation(_ offset: SIMD2<Double>) -> simd_double3x3 {
        simd_double3x3(rows: [SIMD3(1, 0, offset.x), SIMD3(0, 1, offset.y), SIMD3(0, 0, 1)])
    }

    /// Where places on a picture go. Made by `projection(forPictureOfSize:)`.
    struct Projection: Sendable {
        let matrix: simd_double3x3

        static let identity = Projection(matrix: matrix_identity_double3x3)

        /// The other way round: where a place came from.
        var inverse: Projection {
            Projection(matrix: matrix.inverse)
        }

        func callAsFunction(_ point: CGPoint) -> CGPoint {
            let moved = matrix * SIMD3(Double(point.x), Double(point.y), 1)
            // Never zero for the angles the rulers allow: the sheet doesn't get near the viewer's eye.
            guard abs(moved.z) > 1e-9 else { return point }
            return CGPoint(x: moved.x / moved.z, y: moved.y / moved.z)
        }

        /// Where the corners of `rect` go: top left, top right, bottom right, bottom left.
        func corners(of rect: CGRect) -> [CGPoint] {
            [
                self(CGPoint(x: rect.minX, y: rect.minY)),
                self(CGPoint(x: rect.maxX, y: rect.minY)),
                self(CGPoint(x: rect.maxX, y: rect.maxY)),
                self(CGPoint(x: rect.minX, y: rect.maxY))
            ]
        }

        /// The upright rectangle around where `rect` goes. A rectangle doesn't stay one, so this is the least that holds all of it.
        func boundingBox(of rect: CGRect) -> CGRect {
            let corners = corners(of: rect)
            let xs = corners.map(\.x), ys = corners.map(\.y)
            guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { return rect }
            return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }
    }

    /// A rectangle on the picture as this warp shows it, as it is on the picture shown by `other` — the upright rectangle around it, kept to the picture. `nil` when none of it is on the picture any more.
    func rect(_ rect: CGRect, asSeenThrough other: PictureWarp, pictureSize: CGSize) -> CGRect? {
        guard self != other else { return rect }
        let flat = projection(forPictureOfSize: pictureSize).inverse
        let there = other.projection(forPictureOfSize: pictureSize)
        let corners = flat.corners(of: rect).map { there($0) }
        let xs = corners.map(\.x), ys = corners.map(\.y)
        guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { return nil }
        let bounds = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !bounds.isNull, bounds.width > 0, bounds.height > 0 else { return nil }
        return bounds
    }

    // MARK: The viewer

    /// The transform that shows a layer's contents this way.
    /// - Parameters:
    ///   - size: The layer's bounds — the picture, in the layer's own units.
    ///   - anchor: The layer's anchor point in its own coordinates. A layer's transform acts about it: the middle in UIKit, a corner in AppKit.
    ///   - yRunsUp: Whether the layer counts y from the bottom (AppKit).
    func layerTransform(size: CGSize, anchor: CGPoint, yRunsUp: Bool) -> CATransform3D {
        guard !isIdentity else { return CATransform3DIdentity }
        var matrix = matrix(for: size)
        if yRunsUp {
            let flip = simd_double3x3(rows: [SIMD3(1, 0, 0), SIMD3(0, -1, Double(size.height)), SIMD3(0, 0, 1)])
            matrix = flip * matrix * flip
        }
        let anchor = SIMD2(Double(anchor.x), Double(anchor.y))
        matrix = Self.translation(-anchor) * matrix * Self.translation(anchor)

        // A layer transform multiplies a row (x, y, z, 1) from the left; the matrix above multiplies a column. Flat, so z is left alone.
        let w = matrix[2][2]
        var transform = CATransform3DIdentity
        transform.m11 = matrix[0][0] / w
        transform.m12 = matrix[0][1] / w
        transform.m14 = matrix[0][2] / w
        transform.m21 = matrix[1][0] / w
        transform.m22 = matrix[1][1] / w
        transform.m24 = matrix[1][2] / w
        transform.m41 = matrix[2][0] / w
        transform.m42 = matrix[2][1] / w
        transform.m44 = 1
        return transform
    }

    // MARK: The pixels

    /// `image` with its pixels moved this way, on a canvas of the same size. What leaves the canvas is cut off. Where the picture no longer reaches — the corners a turn uncovers — its edge goes on: more of the desk a page was photographed on, more of the margin of a scan. (Not a hole, and not white: looking for pictures on a page takes the desk away by its reaching the sides of the image, and white corners in front of it made a page of pictures into "No artwork found" — seen in the simulator.)
    func applied(to image: CIImage) -> CIImage {
        let extent = image.extent
        guard !isIdentity, !extent.isInfinite, extent.width > 0, extent.height > 0 else { return image }
        let project = Projection(matrix: matrix(for: extent.size))
        // Core Image counts y from the bottom.
        func landing(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            let point = project(CGPoint(x: x, y: y))
            return CGPoint(x: extent.minX + point.x, y: extent.maxY - point.y)
        }
        // The filter that is told which rectangle of its input the four corners are those of — so the input can be the picture with its edges drawn out to infinity. (The plain `CIPerspectiveTransform` has no output at all for such an input.)
        let filter = CIFilter.perspectiveTransformWithExtent()
        filter.inputImage = image.clampedToExtent()
        filter.extent = extent
        filter.topLeft = landing(0, 0)
        filter.topRight = landing(extent.width, 0)
        filter.bottomLeft = landing(0, extent.height)
        filter.bottomRight = landing(extent.width, extent.height)
        guard let moved = filter.outputImage else { return image }
        return moved.cropped(to: extent)
    }

    /// A bitmap of `image` moved this way, the part given by `unitRect` (fractions of the picture, upper-left origin; all of it by default), no larger than `longestSide` pixels where that is given. With no warp and nothing else asked for, `image` itself.
    func applied(to image: CGImage, croppedTo unitRect: CGRect? = nil, longestSide: Int? = nil) -> CGImage? {
        let size = CGSize(width: image.width, height: image.height)
        let scale: CGFloat = longestSide.map { min(1, CGFloat($0) / max(size.width, size.height)) } ?? 1
        if isIdentity, unitRect == nil, scale == 1 { return image }

        var picture = CIImage(cgImage: image)
        if scale < 1 {
            picture = picture.transformed(by: CGAffineTransform(scaleX: scale, y: scale), highQualityDownsample: true)
        }
        // On a canvas of whole pixels, whatever the scaling left.
        let canvas = CGRect(x: 0, y: 0, width: max(1, (size.width * scale).rounded(.down)), height: max(1, (size.height * scale).rounded(.down)))
        picture = applied(to: picture.cropped(to: canvas))

        var region = canvas
        if let unitRect {
            // To the nearest pixel edges — a rectangle that was whole pixels to begin with stays the pixels it was.
            let minX = (unitRect.minX * canvas.width).rounded(), maxX = (unitRect.maxX * canvas.width).rounded()
            let minY = ((1 - unitRect.maxY) * canvas.height).rounded(), maxY = ((1 - unitRect.minY) * canvas.height).rounded()
            region = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).intersection(canvas)
        }
        guard region.width >= 1, region.height >= 1 else { return nil }
        // More than 8 bits per component is an HDR picture: rendered as half floats in its own color space, as the viewer's is, so that the headroom survives.
        if image.bitsPerComponent > 8, let colorSpace = image.colorSpace {
            return PlatformImage.ciContext.createCGImage(picture, from: region, format: .RGBAh, colorSpace: colorSpace)
        }
        return PlatformImage.ciContext.createCGImage(picture, from: region)
    }
}
