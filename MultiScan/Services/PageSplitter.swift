//
//  PageSplitter.swift
//  MultiScan
//
//  Smart Separate: decides whether one scanned image shows **two physical pages** (an open book photographed as a spread) and, if so, where to cut it — using nothing but the text geometry Vision already produced.
//
//  ## Heuristic
//  A spread has a *gutter*: a vertical band near the middle of the image that no line of text crosses, with a substantial block of text on either side. A single page with two columns also has a gap, but it is narrow and the page is usually portrait; a spread is wide and its gap is wide. So:
//  1. Project every recognized line's horizontal extent onto a 1-D histogram (200 bins across the image width).
//  2. Find the widest run of empty bins whose center falls in the middle band (30 %–70 % of the width).
//  3. Accept it as a gutter only if it is wide enough (≥ 4 % of the width; ≥ 8 % overrides the aspect-ratio check), the image is landscape-ish (w/h ≥ 1.05), and *both* sides carry real text (≥ 3 lines each, ≥ 25 % of the lines each, spanning ≥ 30 % of the image height).
//  4. Cut down the middle of the gutter, and nowhere else: each page is its whole side of the scan. Only the text's place is known here, so a page cut closer to its text loses what isn't text — a photograph over a short paragraph fell outside its page, and the user was never told.
//
//  ## Which page comes first
//  The left one — except in a book in Hebrew or Arabic script, which is read from right to left: there the right-hand page has the lower number. The letters of the text say so (`readsRightToLeft`). A Japanese book set vertically is read that way too, but Japanese is printed horizontally as well and its letters don't say which, so its left page still comes first.
//
//  Pure, `nonisolated`, and unit-tested (`PageSplitterTests`). Tuning constants are the `static let`s below.
//

import Foundation
import CoreGraphics

nonisolated enum PageSplitter {

    /// What to do with one image.
    enum Decision: Equatable, Sendable {
        /// Keep the scan as one page.
        case keep
        /// Split into two pages; the boxes are normalized (0…1, upper-left origin) crop rectangles, in the order the pages are read: the left one first, or the right one in a book read from right to left.
        case split(first: NormalizedBox, second: NormalizedBox, gutterCenterX: Double)
    }

    // Tuning
    static let histogramBins = 200
    static let minimumLineCount = 6
    static let minimumLinesPerSide = 3
    static let minimumSideShare = 0.25
    static let minimumSideHeightSpan = 0.30
    static let gutterSearchBand = 0.30...0.70
    static let minimumGutterWidth = 0.04
    static let aspectOverrideGutterWidth = 0.08
    static let minimumLandscapeAspect = 1.05

    /// Decides for `layout`: whether and where to cut by where its lines are, and which page comes first by what they say.
    static func decide(layout: VisionDocumentLayout) -> Decision {
        let size = layout.imageSize
        let aspect = size.height > 0 ? Double(size.width / size.height) : 1
        let lines = layout.allLines
        let decision = decide(lines: lines.map(\.box), imageAspect: aspect)
        guard case .split(let left, let right, let gutterCenter) = decision, readsRightToLeft(lines.lazy.map(\.text)) else { return decision }
        return .split(first: right, second: left, gutterCenterX: gutterCenter)
    }

    /// Whether a text is in Hebrew or Arabic script (or a related one, all of them written from right to left). At least two thirds of its letters have to be: a page that quotes a few lines is no such page. Digits and punctuation, which every script shares, say nothing.
    static func readsRightToLeft(_ texts: some Sequence<String>) -> Bool {
        var letters = 0, rightToLeft = 0
        for text in texts {
            for scalar in text.unicodeScalars {
                switch scalar.properties.generalCategory {
                case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: letters += 1
                default: continue
                }
                switch scalar.value {
                case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF: rightToLeft += 1
                default: break
                }
            }
        }
        return rightToLeft > 0 && rightToLeft * 3 >= letters * 2
    }

    /// Model-free core, for tests. It knows nothing of the text, so the left page comes first.
    static func decide(lines: [NormalizedBox], imageAspect: Double) -> Decision {
        guard lines.count >= minimumLineCount else { return .keep }

        // 1. Horizontal coverage histogram.
        var covered = [Bool](repeating: false, count: histogramBins)
        for box in lines {
            let start = max(0, Int(box.minX * Double(histogramBins)))
            let end = min(histogramBins - 1, Int(box.maxX * Double(histogramBins)))
            guard start <= end else { continue }
            for bin in start...end { covered[bin] = true }
        }

        // 2. Widest empty run centered in the search band.
        var bestRun: (start: Int, end: Int)?
        var runStart: Int?
        for bin in 0...histogramBins {
            let isEmpty = bin < histogramBins && !covered[bin]
            if isEmpty {
                if runStart == nil { runStart = bin }
            } else if let start = runStart {
                let end = bin - 1
                let center = (Double(start) + Double(end) + 1) / 2 / Double(histogramBins)
                if gutterSearchBand.contains(center) {
                    if let best = bestRun {
                        if end - start > best.end - best.start { bestRun = (start, end) }
                    } else {
                        bestRun = (start, end)
                    }
                }
                runStart = nil
            }
        }
        guard let gutter = bestRun else { return .keep }

        let gutterWidth = Double(gutter.end - gutter.start + 1) / Double(histogramBins)
        guard gutterWidth >= minimumGutterWidth else { return .keep }
        if imageAspect < minimumLandscapeAspect && gutterWidth < aspectOverrideGutterWidth { return .keep }
        let gutterCenter = (Double(gutter.start) + Double(gutter.end) + 1) / 2 / Double(histogramBins)

        // 3. Both sides must carry real text.
        let leftLines = lines.filter { $0.maxX <= gutterCenter }
        let rightLines = lines.filter { $0.minX >= gutterCenter }
        guard leftLines.count >= minimumLinesPerSide, rightLines.count >= minimumLinesPerSide else { return .keep }
        let total = Double(lines.count)
        guard Double(leftLines.count) / total >= minimumSideShare, Double(rightLines.count) / total >= minimumSideShare else { return .keep }
        guard let leftUnion = NormalizedBox.union(of: leftLines), let rightUnion = NormalizedBox.union(of: rightLines) else { return .keep }
        guard leftUnion.height >= minimumSideHeightSpan, rightUnion.height >= minimumSideHeightSpan else { return .keep }

        // 4. Everything on either side of the gutter.
        let first = NormalizedBox(x: 0, y: 0, width: gutterCenter, height: 1)
        let second = NormalizedBox(x: gutterCenter, y: 0, width: 1 - gutterCenter, height: 1)
        return .split(first: first, second: second, gutterCenterX: gutterCenter)
    }
}
