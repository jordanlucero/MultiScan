//
//  PageSplitterTests.swift
//  MultiScanTests
//
//  Smart Separate's gutter detection on synthetic layouts.
//

import Foundation
import Testing
@testable import MultiScan

@Suite("Smart Separate")
struct PageSplitterTests {
    /// `count` lines filling the horizontal band `x…x+width`, stacked from `y` downward.
    private func column(x: Double, width: Double, count: Int, y: Double = 0.1, lineHeight: Double = 0.03) -> [NormalizedBox] {
        (0..<count).map { index in
            NormalizedBox(x: x, y: y + Double(index) * lineHeight * 1.4, width: width, height: lineHeight)
        }
    }

    @Test func landscapeSpreadWithClearGutterSplits() throws {
        let lines = column(x: 0.06, width: 0.38, count: 20) + column(x: 0.56, width: 0.38, count: 20)
        let decision = PageSplitter.decide(lines: lines, imageAspect: 1.4)
        guard case .split(let first, let second, let gutter) = decision else {
            Issue.record("Expected a split, got \(decision)")
            return
        }
        #expect(gutter > 0.45 && gutter < 0.55)
        // Cut at the gutter, and nowhere else.
        #expect(first == NormalizedBox(x: 0, y: 0, width: gutter, height: 1))
        #expect(second == NormalizedBox(x: gutter, y: 0, width: 1 - gutter, height: 1))
    }

    @Test func aPictureAboveTheTextStaysOnItsPage() throws {
        // The right page has a photograph on its upper half — nothing Vision reports — and text below it.
        let lines = column(x: 0.06, width: 0.38, count: 20) + column(x: 0.56, width: 0.38, count: 9, y: 0.55)
        guard case .split(let first, let second, let gutter) = PageSplitter.decide(lines: lines, imageAspect: 1.4) else {
            Issue.record("Expected a split")
            return
        }
        #expect(second.minY == 0 && second.maxY == 1 && second.minX == gutter && second.maxX == 1)
        #expect(first.minY == 0 && first.maxY == 1)
    }

    @Test func singlePageWithFullWidthLinesKeeps() {
        let lines = column(x: 0.1, width: 0.8, count: 20)
        #expect(PageSplitter.decide(lines: lines, imageAspect: 1.4) == .keep)
    }

    @Test func portraitTwoColumnPageWithNarrowGapKeeps() {
        // Two columns 2.5 % apart on a portrait page: a normal two-column layout, not a spread.
        let lines = column(x: 0.08, width: 0.40, count: 20) + column(x: 0.505, width: 0.40, count: 20)
        #expect(PageSplitter.decide(lines: lines, imageAspect: 0.75) == .keep)
    }

    @Test func portraitImageSplitsOnlyWithAWideGutter() throws {
        let lines = column(x: 0.04, width: 0.40, count: 20) + column(x: 0.56, width: 0.40, count: 20)
        // 12 % gutter overrides the aspect requirement.
        guard case .split = PageSplitter.decide(lines: lines, imageAspect: 0.9) else {
            Issue.record("Expected the wide gutter to force a split")
            return
        }
    }

    @Test func tooFewLinesKeeps() {
        let lines = column(x: 0.05, width: 0.4, count: 2) + column(x: 0.55, width: 0.4, count: 2)
        #expect(PageSplitter.decide(lines: lines, imageAspect: 1.5) == .keep)
    }

    @Test func lopsidedSidesKeep() {
        // A caption on the right of an otherwise single page should not trigger a split.
        let lines = column(x: 0.05, width: 0.4, count: 30) + column(x: 0.6, width: 0.3, count: 2, y: 0.8)
        #expect(PageSplitter.decide(lines: lines, imageAspect: 1.5) == .keep)
    }

    @Test func layoutDrivenDecisionUsesImageAspect() throws {
        let paragraphs = [
            VisionDocumentLayout.Paragraph(text: "L", box: NormalizedBox(x: 0.05, y: 0.1, width: 0.4, height: 0.8), lines: column(x: 0.05, width: 0.4, count: 15).map { VisionDocumentLayout.Line(text: "l", box: $0) }),
            VisionDocumentLayout.Paragraph(text: "R", box: NormalizedBox(x: 0.55, y: 0.1, width: 0.4, height: 0.8), lines: column(x: 0.55, width: 0.4, count: 15).map { VisionDocumentLayout.Line(text: "r", box: $0) })
        ]
        let layout = VisionDocumentLayout(imageWidth: 4000, imageHeight: 2800, transcript: "", title: nil, paragraphs: paragraphs, tables: [], lists: [], languages: [])
        guard case .split = PageSplitter.decide(layout: layout) else {
            Issue.record("Expected a split for a landscape spread layout")
            return
        }
        // Encoding round-trips.
        let data = try #require(layout.encoded())
        #expect(VisionDocumentLayout.decode(data) == layout)
    }

    /// A book in Hebrew or Arabic is read from right to left, and so are its facing pages. A few quoted lines don't make it one.
    @Test(arguments: [
        ("في البداية كانت الكلمة 12", "ثم جاء الليل، وكان هادئا", true),
        ("בראשית ברא אלהים", "את השמים ואת הארץ 1:1", true),
        ("The word is", "written كتاب", false),
        ("In the beginning", "was the word", false),
        ("12", "13", false)
    ])
    func theRightPageComesFirstInABookReadFromRightToLeft(leftText: String, rightText: String, startsOnTheRight: Bool) {
        func paragraph(_ text: String, x: Double) -> VisionDocumentLayout.Paragraph {
            VisionDocumentLayout.Paragraph(text: text, box: NormalizedBox(x: x, y: 0.1, width: 0.38, height: 0.8), lines: column(x: x, width: 0.38, count: 15).map { VisionDocumentLayout.Line(text: text, box: $0) })
        }
        let layout = VisionDocumentLayout(imageWidth: 4000, imageHeight: 2800, transcript: "", title: nil, paragraphs: [paragraph(leftText, x: 0.06), paragraph(rightText, x: 0.56)], tables: [], lists: [], languages: [])
        guard case .split(let first, let second, let gutter) = PageSplitter.decide(layout: layout) else {
            Issue.record("Expected a split")
            return
        }
        let left = NormalizedBox(x: 0, y: 0, width: gutter, height: 1), right = NormalizedBox(x: gutter, y: 0, width: 1 - gutter, height: 1)
        #expect(first == (startsOnTheRight ? right : left))
        #expect(second == (startsOnTheRight ? left : right))
    }

    @Test func normalizedBoxFlipsVisionOrigin() {
        // Vision: lower-left origin. A box at the top of the image (y near 1) becomes y near 0.
        let box = NormalizedBox(flippingVision: CGRect(x: 0.1, y: 0.8, width: 0.2, height: 0.1))
        #expect(abs(box.y - 0.1) < 0.0001)
        #expect(abs(box.maxY - 0.2) < 0.0001)
    }
}
