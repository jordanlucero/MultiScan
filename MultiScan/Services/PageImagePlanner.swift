//
//  PageImagePlanner.swift
//  MultiScan
//
//  **ON TRIAL — CONSIDER REMOVING.** A workaround for how Foundation Models scales a large image, kept behind a Debug switch (`AppleIntelligencePageOptions.plansPictures`, on) and kept in this one file so it can go.
//
//  The API's own way is one `Attachment` of the scan; the framework "performs the necessary scaling". With the switch off that is exactly what `AppleIntelligenceTranscriber` does. This file is what the switch turns on: MultiScan choosing which pictures of a page the system model gets — which parts, in what order, at what size — from numbers measured from outside the framework, on one model. That is not how the API is meant to be used, and it is here only because, measured, the documented way reads a page badly (below). **Measure again before 2.0 ships — on the release OS, and on a device with AFM 3 Core — and delete this if one `Attachment` reads as well.**
//
//  ## To remove
//  1. Delete this file and `MultiScanTests/PageImagePlannerTests.swift`.
//  2. In `AppleIntelligenceTranscriber.read`: the lines marked "PICTURE PLANNER" (the `pictures` constant and what uses it — the prompt becomes `Attachment(image, orientation: orientation)` alone), and `Reading.pictureSizes`.
//  3. `AppleIntelligencePageOptions.plansPictures` (and that type with it, once the hybrid is gone too).
//  4. In `EngineRuntimeOptions.swift`: the toggle and the `PagePictureTilesRow` marked the same way.
//  5. In `AppleIntelligencePlaygrounds.swift`: the "Page pictures" tab, and the lines marked in "System model" and "Read a page".
//  6. In `AppleIntelligenceTests`: `aPageOfOrdinaryPrintIsSentInPreparedPictures`, the names checked at the end of `aPageIsReadFromThePictureAlone`, and `plansPictures` in the options tests.
//  7. The passages in CLAUDE.md ("The Quality engine") that describe it.
//  Nothing else knows about it. `PageTranscribing.transcribe(…layout:)` stays: the answer-length check and the hybrid read Vision's transcript from the layout.
//
//  ## Why this exists: the scan as imported is the worst picture to send
//  Foundation Models scales every image itself ("you don't need to scale or convert images"), and what it does with a scan is the problem. Measured with `SystemLanguageModel.tokenCount(for:)` on AFM 3 Core Advanced (macOS 27.3):
//  - The model takes a picture in as **tiles of 168 × 168 pixels, 16 tokens each (+3 per picture), at most 12 tiles**: `ceil(width / 168) × ceil(height / 168)`.
//  - A picture that needs more than 12 tiles is not cut down to 12: it **falls back to a coarser grid** (a letter-size page at any scan resolution: 9 tiles, 147 tokens) and reads far worse than the same page handed over small enough to fit. A page of 270 words at 11 pt, 2550 × 3300: **70 words wrong as imported, 11 wrong scaled to 504 × 652** — same page, same prompt, 9 s either way.
//  - One picture holds 12 tiles however it is cut, so small print needs **more pictures, each of less of the page**. A page of 575 words at 8 pt: 500 wrong as imported (and a loop), 198 wrong as one fitted picture, **6 wrong as four strips** (780 image tokens of an 8,192 window; the time went from 10 s to 20 s, all of it the longer — complete — answer).
//  - The parts have to follow the **reading order**. The same 575 words in two columns under a headline: horizontal strips read straight across the gutter (171 words wrong, the order gone); the headline, then each column in two pieces: **11 wrong, 564 of 575 words in order**.
//
//  ## What the planner does
//  1. **Whole page when that is enough.** If the page's text — by the height of Vision's line boxes — comes out at `targetLineHeight` pixels or more in one fitted picture, that picture is sent. Large print, title pages, and pages that are mostly illustration go this way, and the model sees the whole page.
//  2. **Otherwise, regions in reading order.** Vision's paragraphs come in reading order with their boxes. Consecutive paragraphs that are stacked one under the other, and whose common box takes in nothing that is read at another time, form a region (`readingRuns`): a single column is one region, two columns are two, a headline over them a third. A table is one block of its own.
//  3. **Each region in as few strips as make its text legible**, cut between lines — never through one (`strips`). More strips than that add tokens and nothing else: the scale stops rising once a strip is as wide as the tiles allow.
//  4. **Each picture scaled to fill the best grid of tiles it fits** (`ModelImageGeometry.scale`), never up.
//
//  Regions are padded boxes around what Vision found. In a page that is sent in parts, something Vision saw nothing in — an illustration outside the text, a note in a hand it can't read — is not shown to the model. Sent whole it is.
//
//  ## The geometry is measured, not assumed
//  The tile size and count are properties of the model on the device, not of the framework, and nothing documents them. `ModelImageGeometry.measuring(_:)` finds them by asking what blank pictures of chosen sizes cost (about 25 token counts, about 3.5 s, once per process — `ModelImageGeometryStore`). A model that doesn't take pictures in this way — the count never changes, or doesn't add up — yields `nil`, and the scan is sent as it is: the framework's own handling. **AFM 3 Core (the model on older devices) has not been measured.**
//
//  ## The context window
//  The pictures are counted for real before a page is sent (`tokenCount(for:)`), and the plan gives way — fewer pictures — until instructions, pictures and an answer the length of Vision's reading fit the window (`plannedPictures`, at the bottom of this file). On the 8K model that never came close in testing; it is there for the 4K one and for whatever comes next.
//
//  The planning is pure and unit-tested (`PageImagePlannerTests`); the numbers above were measured in a harness around the real model.
//
//  ## What is in this file
//  `ModelImageGeometry` (+ measuring, + the store) · `PageImagePlanner` (regions, strips, pictures) · and, at the bottom, the two extensions that connect it to the app: `AppleIntelligence.imageGeometry()` and `AppleIntelligenceTranscriber.plannedPictures`.
//

import Foundation
import CoreGraphics
import ImageIO
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Geometry

/// How a model takes a picture in: square tiles, a number of tokens for each, and a limit on how many one picture may have.
nonisolated struct ModelImageGeometry: Equatable, Sendable {
    /// The side of a tile, in pixels.
    var tileSize: Int
    /// The most tiles one picture may need. A picture that needs more is handed to a coarser grid by the framework.
    var maximumTiles: Int
    var tokensPerTile: Int
    /// Tokens a picture costs beyond its tiles.
    var tokenOverhead: Int

    /// AFM 3 Core Advanced as measured on macOS 27.3. For tests and playgrounds; the app measures (`measuring(_:)`).
    static let coreAdvanced3 = ModelImageGeometry(tileSize: 168, maximumTiles: 12, tokensPerTile: 16, tokenOverhead: 3)

    /// The tiles a picture of this size needs.
    func tiles(width: Int, height: Int) -> Int {
        guard tileSize > 0 else { return 0 }
        return max(1, (width + tileSize - 1) / tileSize) * max(1, (height + tileSize - 1) / tileSize)
    }

    /// The largest scale, at most 1, at which a `width` × `height` picture fits some grid of `maximumTiles` tiles or fewer.
    func scale(forWidth width: Int, height: Int) -> Double {
        guard width > 0, height > 0, tileSize > 0, maximumTiles > 0 else { return 1 }
        var best = 0.0
        for columns in 1...maximumTiles {
            for rows in 1...(maximumTiles / columns) {
                best = max(best, min(Double(columns * tileSize) / Double(width), Double(rows * tileSize) / Double(height)))
            }
        }
        return min(best, 1)
    }

    /// The pixel size a picture is sent at: scaled by `scale(forWidth:height:)`, rounded down so it stays inside its grid.
    func fittedSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let scale = scale(forWidth: width, height: height)
        guard scale < 1 else { return (width, height) }
        return (max(1, Int(Double(width) * scale)), max(1, Int(Double(height) * scale)))
    }

    /// What a picture costs once fitted.
    func tokens(width: Int, height: Int) -> Int {
        let fitted = fittedSize(width: width, height: height)
        return tiles(width: fitted.width, height: fitted.height) * tokensPerTile + tokenOverhead
    }
}

#if canImport(FoundationModels)
nonisolated extension ModelImageGeometry {
    /// Measures how `model` takes pictures in, by asking what blank pictures of chosen sizes cost. `nil` when the model can't be asked or doesn't answer like a model that works in tiles.
    static func measuring(_ model: SystemLanguageModel) async -> ModelImageGeometry? {
        func cost(_ width: Int, _ height: Int) async -> Int? {
            guard let image = blankImage(width: width, height: height) else { return nil }
            return try? await model.tokenCount(for: Prompt { Attachment(image) })
        }

        // One tile: the cost of a picture too small to need two.
        let smallest = 16, largest = 2048
        guard let one = await cost(smallest, smallest), let many = await cost(largest, largest), many > one else { return nil }

        // The tile's side: the largest square that still costs one tile.
        var low = smallest, high = largest
        while high - low > 1 {
            let middle = (low + high) / 2
            guard let value = await cost(middle, middle) else { return nil }
            if value == one { low = middle } else { high = middle }
        }
        let tile = low
        guard tile >= 32 else { return nil }

        // A second tile costs what every further one does.
        guard let two = await cost(tile * 2, tile), two > one else { return nil }
        let perTile = two - one
        let overhead = one - perTile
        guard overhead >= 0 else { return nil }

        // The limit: tiles in a row for as long as each adds its cost.
        var maximum = 2
        while maximum < 64, let next = await cost(tile * (maximum + 1), tile), next == overhead + (maximum + 1) * perTile {
            maximum += 1
        }
        return ModelImageGeometry(tileSize: tile, maximumTiles: maximum, tokensPerTile: perTile, tokenOverhead: overhead)
    }

    private static func blankImage(width: Int, height: Int) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}

/// The measured geometry of the system model, kept for the life of the process: the model on a device doesn't change while an app runs.
actor ModelImageGeometryStore {
    nonisolated static let shared = ModelImageGeometryStore()

    private var measured: ModelImageGeometry?
    private var measurement: Task<ModelImageGeometry?, Never>?

    /// The geometry of `model`, measuring it the first time. A measurement that fails isn't kept — the model may only have been busy — so the next page asks again.
    func geometry(of model: SystemLanguageModel) async -> ModelImageGeometry? {
        if let measured { return measured }
        if let measurement { return await measurement.value }
        let task = Task { await ModelImageGeometry.measuring(model) }
        measurement = task
        let result = await task.value
        measurement = nil
        measured = result
        return result
    }
}
#endif

// MARK: - Planner

nonisolated enum PageImagePlanner {
    /// The height a line of body text should have in the picture the model gets, in pixels — Vision's line box, which is about 1.2 times the type size. Measured on AFM 3 Core Advanced, by type size in the picture: at 7 px a third of the words are misread, at 9 px one in 25, at 12 px one in 45, at 13.5 px and above about one in 100 — and no better beyond. 17 px of line box is 14 px of type.
    static let targetLineHeight = 17.0

    /// Space left around a region, as a share of the page's width and height. What Vision boxes is the ink; a descender or a comma at the edge must not be cut.
    static let padding = 0.015

    /// More regions than this and the page isn't columns but a form or a diagram: it is cut into horizontal strips instead, which is the order such a page is read in.
    static let maximumRegions = 6

    /// The most pictures one page is sent as. Four strips are where a column of small print stops gaining; eight leaves room for two columns of it.
    static let maximumPictures = 8

    /// Something Vision found that is read at one time: a paragraph, or a table. `lines` are what a cut must not pass through.
    struct Block: Equatable, Sendable {
        var box: NormalizedBox
        var lines: [NormalizedBox]
    }

    // MARK: Plan

    /// The parts of the page to send, in reading order (normalized, upper-left origin). One whole-page region means the page as one picture.
    /// - Parameters:
    ///   - layout: what Vision made of **this** bitmap.
    ///   - maximumImages: the most parts. 1 is always the whole page.
    static func regions(for layout: VisionDocumentLayout, imageWidth: Int, imageHeight: Int, geometry: ModelImageGeometry, maximumImages: Int) -> [CGRect] {
        let whole = [NormalizedGeometry.unit]
        guard imageWidth > 0, imageHeight > 0, maximumImages > 1 else { return whole }

        let blocks = blocks(of: layout)
        let lineHeights = blocks.flatMap(\.lines).map { $0.height * Double(imageHeight) }
        guard let lineHeight = median(lineHeights), lineHeight > 0 else { return whole }

        // Legible as it is: the whole page, which also shows the model whatever Vision made nothing of.
        if lineHeight * geometry.scale(forWidth: imageWidth, height: imageHeight) >= targetLineHeight { return whole }

        var runs = readingRuns(blocks)
        if runs.count > min(maximumRegions, maximumImages) {
            // Too many pieces to be columns (or more than may be sent): one region, read top to bottom.
            runs = [blocks]
        }
        let boxes = paddedBoxes(of: runs)

        // Strips per region, the fewest that make its text legible…
        var counts: [Int] = []
        for (run, box) in zip(runs, boxes) {
            let width = Int(box.width * Double(imageWidth)), height = Int(box.height * Double(imageHeight))
            let regionLineHeight = median(run.flatMap(\.lines).map { $0.height * Double(imageHeight) }) ?? lineHeight
            counts.append(stripCount(width: width, height: height, lineHeight: regionLineHeight, geometry: geometry, maximum: maximumImages))
        }
        // …and no more in all than may be sent: the region in the most pieces gives one up.
        while counts.reduce(0, +) > maximumImages, let most = counts.indices.max(by: { counts[$0] < counts[$1] }), counts[most] > 1 {
            counts[most] -= 1
        }

        var regions: [CGRect] = []
        for ((run, box), count) in zip(zip(runs, boxes), counts) {
            regions += strips(of: box, count: count, lines: run.flatMap(\.lines)).map(\.cgRect)
        }
        return regions.isEmpty ? whole : regions
    }

    /// The fewest equal strips of a `width` × `height` region at which a line `lineHeight` pixels tall reaches `targetLineHeight` — or, when none does, the fewest at which the scale is as good as it gets.
    static func stripCount(width: Int, height: Int, lineHeight: Double, geometry: ModelImageGeometry, maximum: Int) -> Int {
        guard width > 0, height > 0, maximum > 1 else { return 1 }
        var best = 1
        var bestScale = geometry.scale(forWidth: width, height: height)
        for count in 1...maximum {
            let scale = geometry.scale(forWidth: width, height: max(1, height / count))
            if lineHeight * scale >= targetLineHeight { return count }
            // Worth another picture only when it is a real gain.
            if scale > bestScale * 1.05 {
                best = count
                bestScale = scale
            }
        }
        return best
    }

    // MARK: Blocks

    /// What Vision found, in reading order: its paragraphs, with each table as one block (a table's cells are side by side, and would otherwise read as columns).
    static func blocks(of layout: VisionDocumentLayout) -> [Block] {
        let tables = layout.tables.map(\.box).filter { $0.width > 0 && $0.height > 0 }
        var blocks: [Block] = layout.paragraphs.compactMap { paragraph in
            guard paragraph.box.width > 0, paragraph.box.height > 0 else { return nil }
            if tables.contains(where: { $0.cgRect.contains(CGPoint(x: paragraph.box.midX, y: paragraph.box.midY)) }) { return nil }
            return Block(box: paragraph.box, lines: paragraph.lines.map(\.box).filter { $0.height > 0 })
        }
        for table in layout.tables where table.box.width > 0 && table.box.height > 0 {
            // Its place in the reading order: after the last block that starts above its middle.
            let index = (blocks.lastIndex { $0.box.minY <= table.box.midY }).map { $0 + 1 } ?? 0
            let cells = table.rows.flatMap { $0 }.map(\.box).filter { $0.height > 0 }
            blocks.insert(Block(box: table.box, lines: cells), at: index)
        }
        // A list Vision reported without paragraphs of its own is still part of the page.
        for list in layout.lists where list.box.width > 0 && list.box.height > 0 {
            let covered = blocks.contains { VisionDocumentRecognizer.overlapShare($0.box, list.box) > 0.5 }
            if !covered {
                let index = (blocks.lastIndex { $0.box.minY <= list.box.midY }).map { $0 + 1 } ?? 0
                blocks.insert(Block(box: list.box, lines: []), at: index)
            }
        }
        return blocks
    }

    /// Groups `blocks` (in reading order) into runs that can each be shown as one picture: every block of a run lies under the one before it, and the run's common box takes in nothing that belongs to another run. One column is one run; two columns are two.
    static func readingRuns(_ blocks: [Block]) -> [[Block]] {
        var runs: [[Block]] = []
        var memberOfCurrent: Set<Int> = []
        var union: NormalizedBox?

        for (index, block) in blocks.enumerated() {
            if let current = union, let last = runs.last?.last,
               // Under the block before it (its top below that block's middle: a tilted scan's boxes overlap a little).
               block.box.minY >= last.box.midY {
                let joined = current.union(block.box)
                // And joining it must not take in a block that is read at another time.
                let takesInAnother = blocks.enumerated().contains { other in
                    other.offset != index && !memberOfCurrent.contains(other.offset)
                        && VisionDocumentRecognizer.overlapShare(joined, other.element.box) > 0.15
                }
                if !takesInAnother {
                    runs[runs.count - 1].append(block)
                    memberOfCurrent.insert(index)
                    union = joined
                    continue
                }
            }
            runs.append([block])
            memberOfCurrent = [index]
            union = block.box
        }
        return runs
    }

    /// Each run's box with `padding` around it — less on a side where that much would reach into another run.
    static func paddedBoxes(of runs: [[Block]]) -> [NormalizedBox] {
        let unions = runs.map { NormalizedBox.union(of: $0.map(\.box)) ?? NormalizedBox(NormalizedGeometry.unit) }
        return unions.enumerated().map { index, box in
            let others = unions.enumerated().filter { $0.offset != index }.map(\.element)
            func reaches(_ candidate: NormalizedBox) -> Bool {
                others.contains { other in
                    min(candidate.maxX, other.maxX) - max(candidate.minX, other.minX) > 0
                        && min(candidate.maxY, other.maxY) - max(candidate.minY, other.minY) > 0
                        && VisionDocumentRecognizer.overlapShare(box, other) == 0
                }
            }
            var result = box
            // One side at a time, halving the padding until it reaches into nothing.
            for side in 0..<4 {
                var amount = padding
                for _ in 0..<4 {
                    var candidate = result
                    switch side {
                    case 0: candidate.x -= amount; candidate.width += amount
                    case 1: candidate.width += amount
                    case 2: candidate.y -= amount; candidate.height += amount
                    default: candidate.height += amount
                    }
                    if !reaches(candidate) {
                        result = candidate
                        break
                    }
                    amount /= 2
                }
            }
            return NormalizedBox(NormalizedGeometry.clampedToUnit(result.cgRect))
        }
    }

    // MARK: Strips

    /// `box` cut into `count` strips of about equal height, each cut in the space between two lines. Fewer strips when there aren't that many places to cut; never a cut through a line.
    static func strips(of box: NormalizedBox, count: Int, lines: [NormalizedBox]) -> [NormalizedBox] {
        guard count > 1 else { return [box] }
        let candidates = cutCandidates(between: lines).filter { $0 > box.minY && $0 < box.maxY }
        guard !candidates.isEmpty else { return [box] }

        let stripHeight = box.height / Double(count)
        var cuts: [Double] = []
        for index in 1..<count {
            let target = box.minY + stripHeight * Double(index)
            // The nearest place to cut that leaves the strip above it a real strip.
            let floor = (cuts.last ?? box.minY) + stripHeight * 0.4
            guard let cut = candidates.filter({ $0 > floor && $0 < box.maxY - stripHeight * 0.4 })
                .min(by: { abs($0 - target) < abs($1 - target) }) else { continue }
            cuts.append(cut)
        }

        var result: [NormalizedBox] = []
        var top = box.minY
        for cut in cuts + [box.maxY] {
            result.append(NormalizedBox(x: box.x, y: top, width: box.width, height: cut - top))
            top = cut
        }
        return result
    }

    /// The heights at which a horizontal cut passes between lines: the middle of the space between one row of lines and the next. Lines side by side (a table's cells, two columns in one region) are one row.
    static func cutCandidates(between lines: [NormalizedBox]) -> [Double] {
        var rows: [(top: Double, bottom: Double)] = []
        for line in lines.sorted(by: { $0.midY < $1.midY }) {
            if let last = rows.last, line.midY <= last.bottom {
                rows[rows.count - 1] = (min(last.top, line.minY), max(last.bottom, line.maxY))
            } else {
                rows.append((line.minY, line.maxY))
            }
        }
        return zip(rows, rows.dropFirst()).map { ($0.bottom + $1.top) / 2 }
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }

    // MARK: Pictures

    /// The pictures for `regions`: each cut from `image` (upright) and scaled to fill its grid. A region too small to be a picture is left out.
    static func images(of image: CGImage, regions: [CGRect], geometry: ModelImageGeometry) -> [CGImage] {
        regions.compactMap { region in
            let part: CGImage?
            if region == NormalizedGeometry.unit {
                part = image
            } else {
                part = PlatformImage.cropped(image, to: region)
            }
            guard let part else { return nil }
            let size = geometry.fittedSize(width: part.width, height: part.height)
            guard size.width < part.width || size.height < part.height else { return part }
            return resized(part, width: size.width, height: size.height) ?? part
        }
    }

    /// `image` redrawn at `width` × `height` pixels with high-quality interpolation, 8 bits a channel in sRGB (a grayscale image stays grayscale).
    static func resized(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let isGray = image.colorSpace?.model == .monochrome
        guard let colorSpace = isGray ? CGColorSpace(name: CGColorSpace.genericGrayGamma2_2) : CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                bitmapInfo: isGray ? CGImageAlphaInfo.none.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
              ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}

// MARK: - Where the app meets the planner

nonisolated extension AppleIntelligence {
    /// How the system model takes pictures in — measured the first time it is asked for, then kept. `nil` where there is no model, or one that can't be measured.
    static func imageGeometry() async -> ModelImageGeometry? {
        #if canImport(FoundationModels)
        guard readsImages else { return nil }
        return await ModelImageGeometryStore.shared.geometry(of: SystemLanguageModel.default)
        #else
        return nil
        #endif
    }
}

#if canImport(FoundationModels)
nonisolated extension AppleIntelligenceTranscriber {
    /// What the instructions add when a page is sent as more than one picture. The wording is the one the measurements were made with.
    static func partsGuidance(count: Int) -> String {
        "The page is given as \(count) images: parts of the same page, in reading order. Transcribe them as one continuous page."
    }

    /// The tokens an answer may need, from the tokens of Vision's reading of the same page: the text again, with room for markdown.
    static func answerAllowance(transcriptTokens: Int) -> Int {
        transcriptTokens * 5 / 4 + 128
    }

    /// The page as the pictures to send, or `nil` to send the scan as it is (how this model takes pictures in couldn't be measured).
    ///
    /// The plan gives way to the context window: instructions, pictures and an answer the length of Vision's reading have to fit it, and a plan that doesn't is made again with fewer pictures.
    func plannedPictures(of image: CGImage, orientation: CGImagePropertyOrientation, layout: VisionDocumentLayout?, model: SystemLanguageModel, instructions: String, visionTranscript: String) async -> [CGImage]? {
        guard let geometry = await ModelImageGeometryStore.shared.geometry(of: model),
              let upright = PlatformImage.oriented(image, orientation) else { return nil }

        // A layout is used only if it is of this bitmap.
        var layout = layout
        if let known = layout, known.imageWidth > 0, known.imageHeight > 0 {
            let difference = abs(Double(known.imageWidth) / Double(known.imageHeight) - Double(upright.width) / Double(upright.height))
            if difference > 0.02 { layout = nil }
        }

        var maximum = PageImagePlanner.maximumPictures
        var budget: Int?
        while true {
            let regions = layout.map {
                PageImagePlanner.regions(for: $0, imageWidth: upright.width, imageHeight: upright.height, geometry: geometry, maximumImages: maximum)
            } ?? [NormalizedGeometry.unit]
            let pictures = PageImagePlanner.images(of: upright, regions: regions, geometry: geometry)
            guard pictures.count > 1 else { return pictures.isEmpty ? nil : pictures }

            if budget == nil {
                let instructionTokens = (try? await model.tokenCount(for: Instructions(instructions + "\n" + Self.partsGuidance(count: pictures.count)))) ?? instructions.utf8.count / 3
                let transcriptTokens = visionTranscript.isEmpty ? 0 : ((try? await model.tokenCount(for: Prompt(visionTranscript))) ?? visionTranscript.utf8.count / 3)
                // The hybrid sends Vision's text in as well.
                let sentText = page.usesVisionText ? transcriptTokens : 0
                budget = model.contextSize - instructionTokens - sentText - Self.answerAllowance(transcriptTokens: transcriptTokens)
            }
            let estimate = pictures.reduce(0) { $0 + geometry.tiles(width: $1.width, height: $1.height) * geometry.tokensPerTile + geometry.tokenOverhead }
            let cost = (try? await model.tokenCount(for: Prompt { for picture in pictures { Attachment(picture) } })) ?? estimate
            if cost <= budget ?? .max { return pictures }
            maximum = pictures.count - 1
        }
    }
}
#endif
