//
//  LineGuideGeometry.swift
//  MultiScan
//
//  The Line Guide's band and the lines it is laid over: where a page's lines are (`PageLineReader` — from the layout Vision stored, or from a closer look at the picture), and what shape the band takes around one line or several (`LineGuideBand`, `PageLineLayout`). The words are `LineGuideMatcher.swift`'s business; this file is the geometry.
//
//  ## Units
//  A line's corners come normalized to the picture, 0…1 each way — which is not a space angles and distances can be taken in, since a page is not square. So the band is measured in **page widths, both ways**: x runs 0…1, y runs 0…(height ÷ width). One multiplication by the picture's width on screen turns it into points at any zoom, and an angle is an angle.
//
//  ## The band follows the line
//  Around a line of a scan the band is an upright rectangle. Around a line of a page that was photographed at an angle it is turned the way the line runs — the corners say how (`NormalizedQuad`); the upright box around such a line takes in the lines above and below it. A line in a narrow column gets a narrow band: the band is as long as the line, plus padding in proportion to the line's height.
//
//  ## One band's height for one size of type
//  Vision's line boxes hug the letters, so a line without descenders comes out lower than its neighbors. A band that grew and shrank with every line it moved to would be exactly the flicker a reading aid is meant to take away, so lines whose height is near the page's usual one all get that one (`PageLineLayout.typicalHeight`); a heading keeps its own.
//

import Foundation
import CoreGraphics

// MARK: - The band

/// A rectangle laid along a line of text, turned the way the line runs. In page widths (see the file comment).
nonisolated struct LineGuideBand: Equatable, Sendable {
    var center: CGPoint
    /// `width` along the line, `height` across it.
    var size: CGSize
    /// The direction the line runs in, in radians. Positive is clockwise on screen (y runs down): a line that climbs to the right has a negative angle.
    var angle: Double

    init(center: CGPoint, size: CGSize, angle: Double) {
        self.center = center
        self.size = size
        self.angle = angle
    }

    /// The band around lines given by their corners — one line, or several that run the same way (the first line's direction is the band's).
    /// - Parameter aspect: the page's height over its width.
    init?(around quads: [NormalizedQuad], aspect: CGFloat) {
        guard let first = quads.first else { return nil }
        func point(_ normalized: CGPoint) -> CGPoint { CGPoint(x: normalized.x, y: normalized.y * aspect) }
        // The way the text runs: along the top of the letters and along the bottom, taken together.
        let top = point(first.topRight) - point(first.topLeft)
        let bottom = point(first.bottomRight) - point(first.bottomLeft)
        let run = CGPoint(x: top.x + bottom.x, y: top.y + bottom.y)
        let angle = (run.x == 0 && run.y == 0) ? 0 : atan2(Double(run.y), Double(run.x))
        let along = CGPoint(x: cos(angle), y: sin(angle))
        let across = CGPoint(x: -sin(angle), y: cos(angle))

        var minAlong = CGFloat.infinity, maxAlong = -CGFloat.infinity
        var minAcross = CGFloat.infinity, maxAcross = -CGFloat.infinity
        for quad in quads {
            for corner in quad.corners.map(point) {
                let a = corner.x * along.x + corner.y * along.y
                let c = corner.x * across.x + corner.y * across.y
                minAlong = min(minAlong, a); maxAlong = max(maxAlong, a)
                minAcross = min(minAcross, c); maxAcross = max(maxAcross, c)
            }
        }
        let midAlong = (minAlong + maxAlong) / 2, midAcross = (minAcross + maxAcross) / 2
        self.center = CGPoint(x: along.x * midAlong + across.x * midAcross, y: along.y * midAlong + across.y * midAcross)
        self.size = CGSize(width: maxAlong - minAlong, height: maxAcross - minAcross)
        self.angle = angle
    }

    /// The band, larger by `along` at each end and by `across` above and below.
    func padded(along: CGFloat, across: CGFloat) -> LineGuideBand {
        LineGuideBand(center: center, size: CGSize(width: size.width + along * 2, height: size.height + across * 2), angle: angle)
    }

    /// A place on the page (in page widths) as the band sees it: how far along from its middle, and how far across.
    private func local(_ point: CGPoint) -> CGPoint {
        let dx = point.x - center.x, dy = point.y - center.y
        return CGPoint(x: dx * cos(angle) + dy * sin(angle), y: -dx * sin(angle) + dy * cos(angle))
    }

    /// How far a place on the page is from the band, in page widths: 0 inside it.
    func distance(to point: CGPoint) -> CGFloat {
        let local = local(point)
        let outsideAlong = max(abs(local.x) - size.width / 2, 0)
        let outsideAcross = max(abs(local.y) - size.height / 2, 0)
        return (outsideAlong * outsideAlong + outsideAcross * outsideAcross).squareRoot()
    }

    /// Whether a place on the page is on the band — or within `slop` of its long sides, which is what makes a band one line high something a finger can take hold of.
    func contains(_ point: CGPoint, slop: CGFloat = 0) -> Bool {
        let local = local(point)
        return abs(local.x) <= size.width / 2 && abs(local.y) <= size.height / 2 + slop
    }

    /// The band's four corners, in page widths: where it begins at the top, across, down, and back.
    var corners: [CGPoint] {
        let along = CGPoint(x: cos(angle) * size.width / 2, y: sin(angle) * size.width / 2)
        let across = CGPoint(x: -sin(angle) * size.height / 2, y: cos(angle) * size.height / 2)
        return [
            CGPoint(x: center.x - along.x - across.x, y: center.y - along.y - across.y),
            CGPoint(x: center.x + along.x - across.x, y: center.y + along.y - across.y),
            CGPoint(x: center.x + along.x + across.x, y: center.y + along.y + across.y),
            CGPoint(x: center.x - along.x + across.x, y: center.y - along.y + across.y)
        ]
    }

    /// The upright rectangle around the band, normalized to the picture — for scrolling it into view, and for where VoiceOver finds it.
    func normalizedBounds(aspect: CGFloat) -> CGRect {
        let corners = corners
        let xs = corners.map(\.x), ys = corners.map { $0.y / aspect }
        let minX = xs.min() ?? 0, minY = ys.min() ?? 0
        return CGRect(x: minX, y: minY, width: (xs.max() ?? 0) - minX, height: (ys.max() ?? 0) - minY)
    }

    /// A place along the band's middle, normalized to the picture: 0 where the line begins, 1 where it ends.
    func normalizedPoint(atProgress progress: Double, aspect: CGFloat) -> CGPoint {
        let offset = (CGFloat(progress) - 0.5) * size.width
        return CGPoint(x: center.x + cos(angle) * offset, y: (center.y + sin(angle) * offset) / aspect)
    }

    /// The same band with its angle written the nearest way round to `other` — so that going from one to the other never turns the long way.
    func angled(near other: Double) -> LineGuideBand {
        var band = self
        while band.angle - other > .pi { band.angle -= 2 * .pi }
        while band.angle - other < -.pi { band.angle += 2 * .pi }
        return band
    }
}

private nonisolated func - (a: CGPoint, b: CGPoint) -> CGPoint {
    CGPoint(x: a.x - b.x, y: a.y - b.y)
}

// MARK: - A page's lines, measured

/// A page's lines with everything the Line Guide asks of them worked out once: the index its words are found in, each line's own band, and the height the page's type usually has.
nonisolated struct PageLineLayout: Sendable {
    let lines: [PageLine]
    /// The picture's height over its width.
    let aspect: CGFloat
    let index: PageLineIndex
    /// Each line's own band: its corners, nothing added.
    private let bands: [LineGuideBand]
    /// The height most of the page's lines have, in page widths.
    let typicalHeight: CGFloat

    /// How much longer than its line the band is at each end, and how much higher above and below, in line heights.
    static let paddingAlong: CGFloat = 0.55
    static let paddingAcross: CGFloat = 0.24
    /// A line this close to the usual height (as a share of it) is given the usual height.
    static let evenHeightTolerance: CGFloat = 0.32

    init(lines: [PageLine], pictureSize: CGSize) {
        let aspect = pictureSize.width > 0 ? pictureSize.height / pictureSize.width : 1
        self.lines = lines
        self.aspect = aspect
        self.index = PageLineIndex(lines: lines)
        let bands = lines.map { LineGuideBand(around: [$0.quad], aspect: aspect) ?? LineGuideBand(center: .zero, size: .zero, angle: 0) }
        self.bands = bands
        // Of the lines long enough to be lines of a paragraph: a page number or a two-letter cell says little about the type.
        let heights = bands.filter { $0.size.width > $0.size.height * 4 }.map(\.size.height).sorted()
        let all = bands.map(\.size.height).sorted()
        self.typicalHeight = heights.isEmpty ? (all.isEmpty ? 0 : all[all.count / 2]) : heights[heights.count / 2]
    }

    var isEmpty: Bool { lines.isEmpty }

    /// A normalized place on the picture, in page widths.
    func pagePoint(_ normalized: CGPoint) -> CGPoint {
        CGPoint(x: normalized.x, y: normalized.y * aspect)
    }

    /// The lines of `range` that the band can be around as one: from the first, each next one as long as it lies under the one before it and runs the same way. A selection that goes on into the next column ends, for the band, at the foot of the first.
    func stackedRun(in range: ClosedRange<Int>) -> ClosedRange<Int> {
        guard range.lowerBound >= 0, range.lowerBound < bands.count else { return range }
        var last = range.lowerBound
        let upper = min(range.upperBound, bands.count - 1)
        while last < upper {
            let current = bands[last], next = bands[last + 1]
            let height = max(current.size.height, next.size.height, typicalHeight)
            guard height > 0 else { break }
            // Where the next line's middle is, as the current line sees it.
            let dx = next.center.x - current.center.x, dy = next.center.y - current.center.y
            let along = dx * cos(current.angle) + dy * sin(current.angle)
            let across = -dx * sin(current.angle) + dy * cos(current.angle)
            let isBelow = across > height * 0.3 && across < height * 3.2
            let overlaps = abs(along) < (current.size.width + next.size.width) / 2
            var turn = abs(next.angle - current.angle).truncatingRemainder(dividingBy: 2 * .pi)
            if turn > .pi { turn = 2 * .pi - turn }
            guard isBelow, overlaps, turn < 0.2 else { break }
            last += 1
        }
        return range.lowerBound...last
    }

    /// The band for the lines of `range` — as much of it as can be one band (`stackedRun`) — padded, and with the page's usual height where the lines have about that.
    func band(for range: ClosedRange<Int>) -> LineGuideBand? {
        guard range.lowerBound >= 0, range.lowerBound < lines.count else { return nil }
        let run = stackedRun(in: range)
        guard var band = LineGuideBand(around: lines[run].map(\.quad), aspect: aspect) else { return nil }
        var lineHeight = bands[run.lowerBound].size.height
        if typicalHeight > 0, abs(lineHeight - typicalHeight) <= typicalHeight * Self.evenHeightTolerance {
            if run.count == 1 { band.size.height = typicalHeight }
            lineHeight = typicalHeight
        }
        return band.padded(along: lineHeight * Self.paddingAlong, across: lineHeight * Self.paddingAcross)
    }

    /// The line nearest to a normalized place on the picture — the one it is on, if it is on one.
    func nearestLine(to normalized: CGPoint) -> Int? {
        let point = pagePoint(normalized)
        var best: (index: Int, distance: CGFloat)?
        for (index, band) in bands.enumerated() where band.size.width > 0 {
            let distance = band.distance(to: point)
            if best == nil || distance < best!.distance { best = (index, distance) }
        }
        return best?.index
    }
}

// MARK: - Where the lines come from

/// A page's lines as it is displayed: out of the layout Vision stored when the page was read, or from looking at the picture again.
nonisolated enum PageLineReader {
    /// The lines of a stored layout, on the page as it is displayed now.
    /// - Parameter turn: how far the page has been turned clockwise since Vision read it (`Page.rotation` less `recognizedAtRotation`). The corners go with it, names and all — a line read left to right on a page since turned a quarter runs down it.
    static func lines(of layout: VisionDocumentLayout, turnedClockwise turn: Int) -> [PageLine] {
        var lines: [VisionDocumentLayout.Line] = layout.allLines
        // A table's cells are lines of the layout's paragraphs as a rule (macOS 27.3); where one isn't, it is a line here all the same. A cell of a ruled table is the whole space between the rules and its text only a part of that, so what says that it is there already is a line with its middle in the cell — or, where Vision ran several cells together into one, a line that runs through the cell. That is asked of each direction on its own: the text need not be at the middle of the cell's height, and a short last cell ("4s." in a wide column) ends before the middle of its width, where the words have to say it.
        for cell in layout.tables.flatMap(\.rows).flatMap({ $0 }) {
            let area = cell.box.cgRect
            let isThere = lines.contains { line in
                let box = line.box.cgRect
                let sharesHeight = (area.minY...area.maxY).contains(box.midY) || (box.minY...box.maxY).contains(area.midY)
                let sharesWidth = (area.minX...area.maxX).contains(box.midX) || (box.minX...box.maxX).contains(area.midX)
                return sharesHeight && (sharesWidth || (area.intersects(box) && line.text.contains(cell.text)))
            }
            if !isThere {
                lines.append(VisionDocumentLayout.Line(text: cell.text, box: cell.box))
            }
        }
        return lines
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { PageLine(text: $0.text, quad: $0.corners.rotated(clockwise: turn)) }
    }

    /// Whether a stored layout is worth less than a new look at the picture: it has no corners (it was stored before they were kept), and its boxes say the page was photographed at an angle — those of neighboring lines lie over one another, as the upright boxes around slanted lines do. On a level scan the boxes are all there is to know.
    static func needsCloserLook(_ layout: VisionDocumentLayout) -> Bool {
        let lines = layout.allLines
        guard !lines.isEmpty, lines.allSatisfy({ $0.quad == nil }) else { return false }
        var overlaps: [Double] = []
        for paragraph in layout.paragraphs where paragraph.lines.count > 1 {
            for (upper, lower) in zip(paragraph.lines, paragraph.lines.dropFirst()) {
                // Lines long enough for a slant to show.
                guard upper.box.width > 0.25, lower.box.width > 0.25 else { continue }
                let height = min(upper.box.height, lower.box.height)
                guard height > 0 else { continue }
                let shared = min(upper.box.maxY, lower.box.maxY) - max(upper.box.minY, lower.box.minY)
                overlaps.append(shared / height)
            }
        }
        guard overlaps.count >= 2 else { return false }
        return overlaps.sorted()[overlaps.count / 2] > 0.3
    }

    /// The lines of the picture on screen, read now and as closely as Vision will (`VisionDocumentRecognizer.recognizeLines`). `nil` when Vision couldn't read it at all. Off the main actor: several Vision passes.
    @concurrent
    static func read(_ image: CGImage) async -> [PageLine]? {
        guard let lines = try? await VisionDocumentRecognizer.recognizeLines(image) else { return nil }
        return lines
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { PageLine(text: $0.text, quad: $0.corners) }
    }
}
