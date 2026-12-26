//
//  PageDivision.swift
//  MultiScan
//
//  What happens to a page's own things when its scan turns out to show two pages: how it is displayed goes to both, and each illustration and printed number to the half it was cut from.
//
//  A scan is separated in two places, and both use this: `PageSeparationService.separate`, for a page of a finished project, and the import pipeline, for a page it is about to read. (A page that is waiting to be read can already be turned, and illustrations captured from it.)
//

import CoreGraphics
import Foundation

extension PageSeparationService {
    /// Gives `second`, the new page for the other half of `page`'s scan, the display settings of `page` and those of its captures that were cut from that half. Every capture's rectangle comes out measured on its own half.
    ///
    /// The inline references in the text are not touched: both callers write new text afterwards, and that is when they are put right (`PageRecognitionService.apply(_:to:keeping:)`).
    /// - Parameters:
    ///   - displayRegions: the two halves, first page first, on the scan **as it is displayed**, with the page's rotation. That is what captures are measured on.
    ///   - cut: the line between them, where it is slanted. The regions overlap then, and only the line says which half a capture is on.
    static func divide(_ page: Page, with second: Page, displayRegions: [CGRect], cut: ScanCutLine? = nil) {
        second.rotation = page.rotation
        second.increaseContrast = page.increaseContrast
        second.increaseBlackPoint = page.increaseBlackPoint

        // Two printed numbers are one for each half. A single one can be on either, unless someone set it: that was said of this page.
        if !page.isNumberWorkedOut, let number = page.printedNumber.flatMap({ PrintedNumber($0) }), number.isSpread {
            page.printedNumber = number.parts.first
            second.printedNumber = number.parts.last
            second.printedNumberOriginRaw = page.printedNumberOriginRaw
        } else if page.printedNumberOrigin != .byHand, page.printedNumberOrigin != .unnumbered {
            page.printedNumber = nil
            page.printedNumberOrigin = .detected
        }

        for capture in page.unwrappedCaptures {
            let rect = capture.normalizedRect
            let half = half(at: CGPoint(x: rect.midX, y: rect.midY), among: displayRegions, cut: cut)
            capture.normalizedRect = NormalizedGeometry.clampedToUnit(NormalizedGeometry.relative(rect, to: displayRegions[half]))
            guard half == 1 else { continue }
            page.captures?.removeAll { $0.persistentModelID == capture.persistentModelID }
            capture.page = second
            second.captures?.append(capture)
        }
    }

    /// Which of the halves of a scan a place is on: by the line between them if that is known, and by their rectangles otherwise.
    nonisolated static func half(at point: CGPoint, among regions: [CGRect], cut: ScanCutLine?) -> Int {
        guard let cut, regions.count == 2 else { return nearestRegion(to: point, among: regions) }
        return cut.separates(point, from: CGPoint(x: regions[0].midX, y: regions[0].midY)) ? 1 : 0
    }
}
