//
//  PageImagePlannerTests.swift
//  MultiScanTests
//
//  **Goes with `PageImagePlanner.swift`** — code on trial behind a Debug switch, marked for removal; that file says what else to delete.
//
//  The pictures a page is sent to the system model as when the switch is on: how a picture is fitted to the model's tiles, when a page goes whole, how its text is grouped into regions that follow the reading order, where the strips are cut — and, where the model is there to ask, that the tile geometry the planner works from can be measured.
//
//  The layouts are made by hand, in the form Vision reports them, so every case says exactly what the page looks like. The reading itself (how many words come back right) was measured in a harness around the real model; `AppleIntelligenceTests` reads one page through it.
//

import Foundation
import Testing
import CoreGraphics
@testable import MultiScan

@Suite("Page pictures for the system model")
struct PageImagePlannerTests {
    /// AFM 3 Core Advanced, as measured.
    private let geometry = ModelImageGeometry.coreAdvanced3

    // A letter-size page at 300 dpi.
    private let width = 2550, height = 3300

    // MARK: Layouts

    /// Lines of `lineHeight` (normalized) filling `box` from the top, `leading` apart, as one paragraph each `linesPerParagraph`.
    private func paragraphs(in box: NormalizedBox, lineHeight: Double, leading: Double, linesPerParagraph: Int = 6) -> [VisionDocumentLayout.Paragraph] {
        var result: [VisionDocumentLayout.Paragraph] = []
        var lines: [VisionDocumentLayout.Line] = []
        var y = box.minY
        while y + lineHeight <= box.maxY {
            lines.append(VisionDocumentLayout.Line(text: "line", box: NormalizedBox(x: box.x, y: y, width: box.width, height: lineHeight)))
            y += leading
            if lines.count == linesPerParagraph || y + lineHeight > box.maxY {
                result.append(VisionDocumentLayout.Paragraph(text: "paragraph", box: NormalizedBox.union(of: lines.map(\.box))!, lines: lines))
                lines = []
                // A paragraph break.
                y += leading * 0.5
            }
        }
        return result
    }

    private func layout(_ paragraphs: [VisionDocumentLayout.Paragraph], tables: [VisionDocumentLayout.Table] = []) -> VisionDocumentLayout {
        VisionDocumentLayout(imageWidth: width, imageHeight: height, transcript: "text", title: nil, paragraphs: paragraphs, tables: tables, lists: [], languages: [])
    }

    private func regions(for layout: VisionDocumentLayout, maximumImages: Int = 8) -> [CGRect] {
        PageImagePlanner.regions(for: layout, imageWidth: width, imageHeight: height, geometry: geometry, maximumImages: maximumImages)
    }

    /// Body text at 8 pt (a line box of 40 px) in one column with ordinary margins.
    private var smallPrint: VisionDocumentLayout {
        layout(paragraphs(in: NormalizedBox(x: 0.12, y: 0.10, width: 0.76, height: 0.80), lineHeight: 40.0 / 3300, leading: 46.0 / 3300))
    }

    // MARK: Fitting a picture to the tiles

    @Test func aPictureIsScaledToFillTheGridItFits() {
        // The scan as imported needs far more tiles than a picture may have — which is when the framework hands it to a coarser grid.
        #expect(geometry.tiles(width: width, height: height) > geometry.maximumTiles)

        // Fitted, a page is three tiles by four: every tile a picture may have.
        let fitted = geometry.fittedSize(width: width, height: height)
        #expect(fitted.width <= 3 * 168 && fitted.height <= 4 * 168)
        #expect(fitted.height > 640)
        #expect(geometry.tiles(width: fitted.width, height: fitted.height) == 12)
        // The page's shape is kept.
        #expect(abs(Double(fitted.width) / Double(fitted.height) - Double(width) / Double(height)) < 0.01)

        // A strip is wider than it is tall, and gets a wide grid: more of its width survives than of the whole page's.
        let strip = geometry.fittedSize(width: width, height: height / 4)
        #expect(strip.width > fitted.width * 3 / 2)
        #expect(geometry.tiles(width: strip.width, height: strip.height) <= geometry.maximumTiles)
    }

    @Test("One question the model doesn't answer ends the measurement, and is not taken for its limit")
    func aFailedMeasurementIsNoMeasurement() async throws {
        // A model like the one measured: beyond twelve tiles a picture costs what nine do.
        func cost(_ width: Int, _ height: Int) -> Int {
            let tiles = geometry.tiles(width: width, height: height)
            return (tiles > geometry.maximumTiles ? 9 : tiles) * geometry.tokensPerTile + geometry.tokenOverhead
        }
        var asked = 0
        #expect(await ModelImageGeometry.measuring { asked += 1; return cost($0, $1) } == geometry)

        // Busy once, whichever question that is: nothing to keep.
        for failing in 1...asked {
            var count = 0
            let measured = await ModelImageGeometry.measuring { width, height in
                count += 1
                return count == failing ? nil : cost(width, height)
            }
            #expect(measured == nil, "question \(failing) of \(asked)")
        }
    }

    @Test func aPictureIsNeverScaledUp() {
        #expect(geometry.scale(forWidth: 300, height: 200) == 1)
        let size = geometry.fittedSize(width: 300, height: 200)
        #expect(size.width == 300 && size.height == 200)
        // Nothing to divide by.
        #expect(geometry.scale(forWidth: 0, height: 100) == 1)
        #expect(ModelImageGeometry(tileSize: 0, maximumTiles: 0, tokensPerTile: 0, tokenOverhead: 0).scale(forWidth: 100, height: 100) == 1)
    }

    // MARK: Whole page, or parts

    @Test func largePrintGoesAsTheWholePage() {
        // 24 pt: a line box of 110 px is 21 px in the fitted page.
        let large = layout(paragraphs(in: NormalizedBox(x: 0.12, y: 0.10, width: 0.76, height: 0.80), lineHeight: 110.0 / 3300, leading: 140.0 / 3300))
        #expect(regions(for: large) == [NormalizedGeometry.unit])
    }

    @Test func aPageWithNothingVisionCouldMeasureGoesWhole() {
        #expect(regions(for: layout([])) == [NormalizedGeometry.unit])
        // One picture allowed: the whole page, whatever is on it.
        #expect(regions(for: smallPrint, maximumImages: 1) == [NormalizedGeometry.unit])
    }

    @Test func smallPrintGoesAsStripsCutBetweenLines() throws {
        let page = smallPrint
        let parts = regions(for: page)
        #expect(parts.count >= 3)
        #expect(parts.count <= 8)

        let lines = page.allLines.map(\.box)
        let top = try #require(lines.map(\.minY).min()), bottom = try #require(lines.map(\.maxY).max())
        // In order down the page, each beginning where the one before ended: nothing sent twice, nothing between them.
        for (upper, lower) in zip(parts, parts.dropFirst()) {
            #expect(abs(upper.maxY - lower.minY) < 0.0001)
            #expect(upper.minX == lower.minX && upper.width == lower.width)
            // The cut passes through no line.
            #expect(!lines.contains { $0.minY < upper.maxY && $0.maxY > upper.maxY })
        }
        // Every line is in a part, and the parts stay close to the text: the margins aren't sent.
        #expect(parts[0].minY <= top && parts[parts.count - 1].maxY >= bottom)
        #expect(parts[0].minX <= 0.12 && parts[0].maxX >= 0.88)
        #expect(parts[0].minX > 0.08 && parts[0].maxX < 0.92)
        #expect(parts[0].minY > 0.05)

        // Each strip's print is legible in the picture it becomes — which the whole page's wasn't.
        for part in parts {
            let scale = geometry.scale(forWidth: Int(part.width * Double(width)), height: Int(part.height * Double(height)))
            #expect(40 * scale >= PageImagePlanner.targetLineHeight * 0.9)
        }
        #expect(40 * geometry.scale(forWidth: width, height: height) < PageImagePlanner.targetLineHeight)
    }

    @Test func noMorePicturesThanAllowed() {
        for maximum in 2...5 {
            let parts = regions(for: smallPrint, maximumImages: maximum)
            #expect(parts.count <= maximum)
            #expect(parts.count >= 2)
        }
    }

    @Test func moreStripsAreNotUsedThanHelp() {
        // Print so small that eight strips don't reach the target: the count stops where the scale stops rising (four strips are as wide as two rows of tiles allow), not at the limit.
        let count = PageImagePlanner.stripCount(width: 2040, height: 2700, lineHeight: 20, geometry: geometry, maximum: 8)
        #expect(count == 4)
        let reached = geometry.scale(forWidth: 2040, height: 2700 / count)
        #expect(20 * reached < PageImagePlanner.targetLineHeight)
        #expect(geometry.scale(forWidth: 2040, height: 2700 / 8) <= reached * 1.05)
        // Print that does reach it gets exactly as many as that takes.
        #expect(PageImagePlanner.stripCount(width: 2040, height: 2700, lineHeight: 40, geometry: geometry, maximum: 8) == 4)
        #expect(PageImagePlanner.stripCount(width: 2040, height: 2700, lineHeight: 55, geometry: geometry, maximum: 8) == 2)
        // And a region that reads as it is stays whole.
        #expect(PageImagePlanner.stripCount(width: 900, height: 300, lineHeight: 60, geometry: geometry, maximum: 8) == 1)
    }

    // MARK: Reading order

    /// A headline across the page, then two columns: Vision reports the headline, the left column top to bottom, then the right.
    private var twoColumns: VisionDocumentLayout {
        let headline = VisionDocumentLayout.Paragraph(
            text: "Headline", box: NormalizedBox(x: 0.12, y: 0.08, width: 0.70, height: 0.03),
            lines: [VisionDocumentLayout.Line(text: "Headline", box: NormalizedBox(x: 0.12, y: 0.08, width: 0.70, height: 0.03))]
        )
        let left = paragraphs(in: NormalizedBox(x: 0.12, y: 0.15, width: 0.36, height: 0.75), lineHeight: 36.0 / 3300, leading: 42.0 / 3300)
        let right = paragraphs(in: NormalizedBox(x: 0.52, y: 0.15, width: 0.36, height: 0.75), lineHeight: 36.0 / 3300, leading: 42.0 / 3300)
        return layout([headline] + left + right)
    }

    @Test func columnsAreRegionsOfTheirOwn() {
        let blocks = PageImagePlanner.blocks(of: twoColumns)
        let runs = PageImagePlanner.readingRuns(blocks)
        // The headline, the left column, the right column — not the headline with the column under it (their common box would take in the top of the other column).
        #expect(runs.count == 3)
        #expect(runs[0].count == 1)
        #expect(runs[1].allSatisfy { $0.box.maxX < 0.5 })
        #expect(runs[2].allSatisfy { $0.box.minX > 0.5 })
    }

    @Test func aPageInColumnsIsSentColumnByColumn() {
        let parts = regions(for: twoColumns)
        #expect(parts.count >= 3)
        // First the headline, across the page.
        #expect(parts[0].width > 0.6 && parts[0].maxY < 0.15)
        // Then every piece of the left column before any piece of the right, each column top to bottom, and no piece reaching across the gutter.
        let columns = Array(parts.dropFirst())
        let leftPieces = columns.filter { $0.maxX <= 0.51 }
        let rightPieces = columns.filter { $0.minX >= 0.49 }
        #expect(leftPieces.count + rightPieces.count == columns.count)
        #expect(!leftPieces.isEmpty && !rightPieces.isEmpty)
        #expect(Array(columns.prefix(leftPieces.count)) == leftPieces)
        for pieces in [leftPieces, rightPieces] {
            for (upper, lower) in zip(pieces, pieces.dropFirst()) { #expect(upper.maxY <= lower.minY + 0.0001) }
        }
    }

    @Test func oneColumnIsOneRegionWhateverItsParagraphsLookLike() {
        // A centered heading, body text, an indented quotation, a page number: all under one another.
        func paragraph(x: Double, y: Double, width: Double, lines: Int) -> VisionDocumentLayout.Paragraph {
            let boxes = (0..<lines).map { NormalizedBox(x: x, y: y + Double($0) * 0.014, width: width, height: 0.012) }
            return VisionDocumentLayout.Paragraph(text: "p", box: NormalizedBox.union(of: boxes)!, lines: boxes.map { VisionDocumentLayout.Line(text: "l", box: $0) })
        }
        let page = layout([
            paragraph(x: 0.35, y: 0.10, width: 0.30, lines: 1),
            paragraph(x: 0.12, y: 0.14, width: 0.76, lines: 12),
            paragraph(x: 0.20, y: 0.32, width: 0.60, lines: 5),
            paragraph(x: 0.12, y: 0.41, width: 0.76, lines: 30),
            paragraph(x: 0.48, y: 0.90, width: 0.04, lines: 1)
        ])
        #expect(PageImagePlanner.readingRuns(PageImagePlanner.blocks(of: page)).count == 1)
        // Strips of the one region: all the same width.
        let parts = regions(for: page)
        #expect(parts.count >= 2)
        #expect(Set(parts.map(\.width)).count == 1)
    }

    @Test func aPageInManyPiecesIsReadTopToBottom() {
        // A form: short fields side by side, row after row. Not columns — far too many regions — so it goes as strips across the page.
        var fields: [VisionDocumentLayout.Paragraph] = []
        for row in 0..<24 {
            for column in 0..<3 {
                let box = NormalizedBox(x: 0.12 + Double(column) * 0.27, y: 0.10 + Double(row) * 0.033, width: 0.20, height: 0.011)
                fields.append(VisionDocumentLayout.Paragraph(text: "field", box: box, lines: [VisionDocumentLayout.Line(text: "field", box: box)]))
            }
        }
        let page = layout(fields)
        #expect(PageImagePlanner.readingRuns(PageImagePlanner.blocks(of: page)).count > PageImagePlanner.maximumRegions)
        let parts = regions(for: page)
        #expect(parts.count >= 2)
        #expect(parts.allSatisfy { $0.width > 0.7 })
        for (upper, lower) in zip(parts, parts.dropFirst()) {
            #expect(abs(upper.maxY - lower.minY) < 0.0001)
            // Between rows of fields, never through one.
            #expect(!fields.contains { $0.box.minY < upper.maxY && $0.box.maxY > upper.maxY })
        }
    }

    @Test func aTableIsOneBlock() {
        // Cells side by side would read as columns; the table is one thing, cut only between its rows.
        var rows: [[VisionDocumentLayout.TableCell]] = []
        var cellParagraphs: [VisionDocumentLayout.Paragraph] = []
        for row in 0..<20 {
            var cells: [VisionDocumentLayout.TableCell] = []
            for column in 0..<3 {
                let box = NormalizedBox(x: 0.14 + Double(column) * 0.25, y: 0.30 + Double(row) * 0.02, width: 0.2, height: 0.011)
                cells.append(VisionDocumentLayout.TableCell(rowStart: row, rowEnd: row, columnStart: column, columnEnd: column, text: "cell", box: box))
                // Vision may report a cell's text as a paragraph as well.
                cellParagraphs.append(VisionDocumentLayout.Paragraph(text: "cell", box: box, lines: [VisionDocumentLayout.Line(text: "cell", box: box)]))
            }
            rows.append(cells)
        }
        let table = VisionDocumentLayout.Table(box: NormalizedBox(x: 0.12, y: 0.29, width: 0.76, height: 0.42), rows: rows)
        let above = paragraphs(in: NormalizedBox(x: 0.12, y: 0.10, width: 0.76, height: 0.17), lineHeight: 0.011, leading: 0.014)
        let below = paragraphs(in: NormalizedBox(x: 0.12, y: 0.74, width: 0.76, height: 0.16), lineHeight: 0.011, leading: 0.014)
        let page = layout(above + cellParagraphs + below, tables: [table])

        let blocks = PageImagePlanner.blocks(of: page)
        #expect(blocks.count == above.count + 1 + below.count)
        // In its place: after the text above it, before the text below.
        #expect(blocks[above.count].box == table.box)
        #expect(blocks[above.count].lines.count == 60)
        #expect(PageImagePlanner.readingRuns(blocks).count == 1)

        // A cut inside the table falls between two rows.
        let cells = rows.flatMap { $0 }.map(\.box)
        for part in regions(for: page).dropLast() {
            #expect(!cells.contains { $0.minY < part.maxY && $0.maxY > part.maxY })
        }
    }

    // MARK: Cuts

    @Test func cutsFallBetweenRowsOfLines() {
        // Three rows; the middle one is two lines side by side, a little out of step (a tilted scan).
        let lines = [
            NormalizedBox(x: 0.1, y: 0.10, width: 0.8, height: 0.02),
            NormalizedBox(x: 0.1, y: 0.20, width: 0.3, height: 0.02),
            NormalizedBox(x: 0.5, y: 0.205, width: 0.3, height: 0.02),
            NormalizedBox(x: 0.1, y: 0.30, width: 0.8, height: 0.02)
        ]
        let candidates = PageImagePlanner.cutCandidates(between: lines)
        #expect(candidates.count == 2)
        #expect(abs(candidates[0] - 0.16) < 0.0001)
        #expect(abs(candidates[1] - 0.2625) < 0.0001)
        #expect(PageImagePlanner.cutCandidates(between: []).isEmpty)
        #expect(PageImagePlanner.cutCandidates(between: [lines[0]]).isEmpty)
    }

    @Test func aRegionWithNowhereToCutStaysWhole() {
        let box = NormalizedBox(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        // No lines known (a list Vision reported without them): a cut could go through anything.
        #expect(PageImagePlanner.strips(of: box, count: 4, lines: []) == [box])
        // One place to cut: two strips, however many were asked for.
        let lines = [NormalizedBox(x: 0.1, y: 0.1, width: 0.8, height: 0.3), NormalizedBox(x: 0.1, y: 0.5, width: 0.8, height: 0.4)]
        let strips = PageImagePlanner.strips(of: box, count: 4, lines: lines)
        #expect(strips.count == 2)
        #expect(abs(strips[0].maxY - 0.45) < 0.0001)
        #expect(abs(strips[1].maxY - box.maxY) < 0.0001)
    }

    // MARK: Pictures

    @Test func thePicturesAreCutFromThePageAndFitted() {
        let page = Fixtures.scanImage(width: 1700, height: 2200, columns: [(0.1, 0.8, "HEADING")])
        // The whole page: one picture, on a full grid.
        let whole = PageImagePlanner.images(of: page, regions: [NormalizedGeometry.unit], geometry: geometry)
        #expect(whole.count == 1)
        #expect(geometry.tiles(width: whole[0].width, height: whole[0].height) == 12)

        // Two strips: each wider in pixels than the whole page's picture, each within the tiles.
        let strips = PageImagePlanner.images(of: page, regions: [CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.2), CGRect(x: 0.1, y: 0.3, width: 0.8, height: 0.2)], geometry: geometry)
        #expect(strips.count == 2)
        for strip in strips {
            #expect(strip.width > whole[0].width)
            #expect(geometry.tiles(width: strip.width, height: strip.height) <= geometry.maximumTiles)
            #expect(abs(Double(strip.width) / Double(strip.height) - (0.8 * 1700) / (0.2 * 2200)) < 0.05)
        }
        // A region too small to be a picture is left out, not sent as a speck.
        #expect(PageImagePlanner.images(of: page, regions: [CGRect(x: 0.5, y: 0.5, width: 0.001, height: 0.001)], geometry: geometry).isEmpty)
    }

    // MARK: The model's own geometry

    /// Where the system model is there to ask: its tiles can be measured, twice with the same answer (the second from the store), and a fitted page costs what the geometry says it does.
    @Test(.enabled(if: AppleIntelligence.readsImages), .timeLimit(.minutes(2)))
    func theModelsTilesCanBeMeasured() async throws {
        let measured = try #require(await AppleIntelligence.imageGeometry())
        #expect(measured.tileSize >= 32)
        #expect(measured.maximumTiles >= 2)
        #expect(measured.tokensPerTile > 0)
        #expect(await AppleIntelligence.imageGeometry() == measured)
        if AppleIntelligence.modelName == "AFM 3 Core Advanced" {
            #expect(measured == .coreAdvanced3)
        }
    }
}
