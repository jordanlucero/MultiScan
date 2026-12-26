//
//  ScanCut.swift
//  MultiScan
//
//  Where a scan of two pages is cut in two: a straight line across it, upright or at a slant. Pure arithmetic, unit-tested (`ScanCutTests`).
//
//  ## Two forms of the same line
//  - **`ScanCut`** is the line as someone draws it on the scan (`OriginalScanView`), from the top edge of the picture *as it is displayed* to its bottom edge. Two numbers, and every pair of them makes two usable halves.
//  - **`ScanCutLine`** is the line as it is stored with the scan (`SharedScan.cutLine`): two points on the *upright* picture, like everything else that is stored about a scan (NormalizedGeometry.swift). On a scan that was turned by a quarter it runs from left to right.
//
//  ## What a slanted cut leaves
//  Each half is then a shape with a slanted side, and a picture is a rectangle. A page's `imageCrop` is the rectangle around its half, and the corner of the other page inside that rectangle is transparent in a picture of the half's own (`PlatformImage.cutOut`, `Page.isCutOut`). An upright cut leaves nothing over: its halves are rectangles, and go on showing the scan itself.
//

import CoreGraphics
import Foundation

/// The line on the scan as displayed: where it meets the top edge and the bottom edge, as a fraction of the width.
nonisolated struct ScanCut: Equatable, Sendable {
    private(set) var top: CGFloat
    private(set) var bottom: CGFloat

    /// How close to either side of the scan the line can come. Every half keeps at least this much of the width along its whole height.
    static let margin: CGFloat = 0.05
    /// Ends that are no further apart than this are an upright line: about two pixels on a scan from a phone.
    static let straightness: CGFloat = 0.0005

    static let middle = ScanCut(top: 0.5, bottom: 0.5)

    init(top: CGFloat, bottom: CGFloat) {
        self.top = Self.limited(top)
        self.bottom = Self.limited(bottom)
    }

    private static func limited(_ value: CGFloat) -> CGFloat {
        min(max(value, margin), 1 - margin)
    }

    /// One end of the line.
    enum End: CaseIterable, Sendable {
        case top, bottom
    }

    subscript(end: End) -> CGFloat {
        get { end == .top ? top : bottom }
        set {
            switch end {
            case .top: top = Self.limited(newValue)
            case .bottom: bottom = Self.limited(newValue)
            }
        }
    }

    /// Where the line is halfway down.
    var center: CGFloat { (top + bottom) / 2 }

    var isSlanted: Bool { abs(top - bottom) > Self.straightness }

    /// The whole line moved sideways, its slant unchanged: it stops when its first end has come as far as it can.
    func moved(by distance: CGFloat) -> ScanCut {
        let distance = min(max(distance, Self.margin - min(top, bottom)), 1 - Self.margin - max(top, bottom))
        return ScanCut(top: top + distance, bottom: bottom + distance)
    }

    /// Upright, through the middle of where it was.
    var straightened: ScanCut { ScanCut(top: center, bottom: center) }

    var line: ScanCutLine {
        ScanCutLine(start: CGPoint(x: top, y: 0), end: CGPoint(x: bottom, y: 1))
    }

    /// The rectangles around the left half and the right one. They overlap where the line is slanted.
    var regions: (left: CGRect, right: CGRect) {
        // Exactly halves of each other when it isn't: the two ends can differ by less than counts.
        guard isSlanted else {
            return (CGRect(x: 0, y: 0, width: center, height: 1), CGRect(x: center, y: 0, width: 1 - center, height: 1))
        }
        let (least, most) = (min(top, bottom), max(top, bottom))
        return (CGRect(x: 0, y: 0, width: most, height: 1), CGRect(x: least, y: 0, width: 1 - least, height: 1))
    }
}

/// The line between two points on the edge of a picture (0…1, upper-left origin).
nonisolated struct ScanCutLine: Equatable, Sendable {
    var start: CGPoint
    var end: CGPoint

    /// The same line when the picture is turned clockwise by `degrees` (a multiple of 90).
    func rotated(clockwise degrees: Int) -> ScanCutLine {
        ScanCutLine(start: NormalizedGeometry.rotated(start, clockwise: degrees), end: NormalizedGeometry.rotated(end, clockwise: degrees))
    }

    /// The inverse: from the picture as displayed back to the upright one.
    func unrotated(clockwise degrees: Int) -> ScanCutLine {
        rotated(clockwise: 360 - (((degrees % 360) + 360) % 360))
    }

    /// Which side of the line a point is on, by the sign. 0 on the line itself.
    private func side(_ point: CGPoint) -> CGFloat {
        (end.x - start.x) * (point.y - start.y) - (end.y - start.y) * (point.x - start.x)
    }

    func separates(_ point: CGPoint, from other: CGPoint) -> Bool {
        side(point) * side(other) < 0
    }

    /// The part of the picture on the side of the line that `point` is on, as the corners of its outline.
    func outline(containing point: CGPoint) -> [CGPoint] {
        let sign: CGFloat = side(point) < 0 ? -1 : 1
        let corners = [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 0, y: 1)]
        var outline: [CGPoint] = []
        for (index, corner) in corners.enumerated() {
            let next = corners[(index + 1) % corners.count]
            let (here, there) = (side(corner) * sign, side(next) * sign)
            if here >= 0 { outline.append(corner) }
            if here * there < 0 {
                let share = here / (here - there)
                outline.append(CGPoint(x: corner.x + (next.x - corner.x) * share, y: corner.y + (next.y - corner.y) * share))
            }
        }
        return outline
    }
}

nonisolated extension ScanCutLine {
    /// As it is stored and written into a project bundle: start and end, x before y. `nil` for numbers that are no line on a picture.
    init?(values: [Double]) {
        guard values.count == 4, values.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else { return nil }
        self.init(start: CGPoint(x: values[0], y: values[1]), end: CGPoint(x: values[2], y: values[3]))
        guard start != end else { return nil }
    }

    var values: [Double] { [start.x, start.y, end.x, end.y].map(Double.init) }
}
