//
//  ArtworkDetector.swift
//  MultiScan
//
//  Finds the pictures on a page — the areas the artwork capture overlay offers before anyone has drawn a rectangle (`ArtworkCaptureOverlay.swift`).
//
//  ## How
//  Vision has no request for "the illustrations on this page". What it does know is where the text is, and on a printed page a picture is what is left over: ink that isn't text, standing in a block of its own. So:
//  1. take the paper's colour from where the text sits (`Paper`),
//  2. mark every pixel that differs from it, and blank out the text (`Mask`),
//  3. cut what remains along its empty gutters, over and over (a recursive XY-cut),
//  4. judge each block by how solidly it is filled: a photo, a diagram, a paragraph Vision missed, or nothing (`classify`).
//
//  Steps 3 and 4 are `RegionSegmenter` from Study Room (its `.page` mode), which does this for the pages of a PDF. Three things differ here, because these are scans and photos rather than rendered pages:
//  - **The paper has no single colour.** A photographed page is brighter on one side than the other, and the gutter of a book is in shadow. The paper's colour is therefore sampled wherever there is text — a line of text is mostly paper — and interpolated in between. A page with no text falls back to the colour of its border.
//  - **A photo shows what the page was lying on.** Ink that reaches a side of the image most of which is ink is the desk, the scanner's lid, or the shadow down the spine, and is taken away before anything is cut (`removeSurroundings`).
//  - **A page that is one picture is a result.** Study Room drops a region the size of the page (it is the page). Here a plate that fills its page is exactly what someone wants to capture — it is kept unless there is text all over it.
//
//  ## Coordinates
//  Regions go in and come out as unit rectangles with an upper-left origin, on the image as it is given — for the overlay, the page as displayed, which is the space `PageCapture.normalizedRect` is stored in.
//
//  Pure and tested (`ArtworkCaptureTests`): everything but the one call to Vision for a page whose text boxes aren't known.
//

import CoreGraphics
import Foundation
import Vision

nonisolated enum ArtworkDetector {
    /// The longest side of the bitmap that is analysed. Enough to tell a picture from a paragraph; the capture itself is cut from the full image.
    static let analysisPixels = 1200

    /// More areas than this on one page is a misreading of the page, not a page of pictures. The largest are kept.
    static let maximumRegions = 12

    /// The pictures on `image`, in reading order.
    /// - Parameters:
    ///   - known: where the text is, if that is known already (the page's stored Vision layout, turned the way the page is displayed). `nil` has Vision look.
    ///   - warp: how the picture is shown turned in space, if it is (`PictureWarp`). The pictures are then looked for on the picture as shown — which is where they will be cut from — and come back as places on that.
    @concurrent
    static func regions(in image: CGImage, textBoxes known: [CGRect]?, warp: PictureWarp = .identity) async -> [CGRect] {
        var image = image
        var known = known
        if !warp.isIdentity {
            guard let turned = warp.applied(to: image, longestSide: analysisPixels) else { return [] }
            image = turned
            // Where the text was is no use on a picture that has been turned: a line that was level is slanted now — or the other way round, which is what turning it is for. Vision looks at the picture as it is shown.
            known = nil
        }
        guard let raster = Raster(image, longestSide: analysisPixels) else { return [] }
        let text: TextPlaces
        if let known {
            text = TextPlaces(lines: known, pieces: known)
        } else {
            text = await textPlaces(in: raster.image)
        }
        guard !Task.isCancelled else { return [] }
        return regions(in: raster, text: text)
    }

    /// The same with the text boxes given, and nothing awaited: the whole decision with no Vision in it.
    static func analyze(_ image: CGImage, textBoxes: [CGRect]) -> [CGRect] {
        guard let raster = Raster(image, longestSide: analysisPixels) else { return [] }
        return regions(in: raster, text: TextPlaces(lines: textBoxes, pieces: textBoxes))
    }

    /// Where the text is, twice over, as unit rectangles with an upper-left origin.
    struct TextPlaces {
        /// A rectangle to a line (or a table, a list): what a figure's labels are told from body text by — a label lies alongside its figure, a line of body text is longer than it.
        var lines: [CGRect]
        /// The same text as what is to be taken off the page before pictures are looked for. For level text these are the lines themselves; a slanted line is cut into pieces (`pieces(ofLine:)`), because the upright rectangle around all of it covers far more than the line.
        var pieces: [CGRect]
    }

    /// Where Vision finds lines of text. Only the places matter, not the words — but it takes the accurate recognizer to get them: measured on macOS 27.4 with a drawn page of 25 lines, the fast one returned no lines at all, and `DetectTextRectanglesRequest` found all 25 on a clean page and 2 on the same page photographed. The accurate one found every line on both, in about 130 ms.
    static func textPlaces(in image: CGImage) async -> TextPlaces {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        guard let observations = try? await request.perform(on: image) else { return TextPlaces(lines: [], pieces: []) }
        let size = CGSize(width: image.width, height: image.height)
        var places = TextPlaces(lines: [], pieces: [])
        for observation in observations {
            // Vision counts from the bottom.
            func place(_ point: NormalizedPoint) -> CGPoint { CGPoint(x: point.x, y: 1 - point.y) }
            let box = observation.boundingBox.cgRect
            places.lines.append(CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height))
            places.pieces += pieces(
                ofLine: (place(observation.topLeft), place(observation.topRight), place(observation.bottomRight), place(observation.bottomLeft)),
                onPictureOfSize: size
            )
        }
        return places
    }

    /// A line of text — its four corners, clockwise from the top left — as upright rectangles: pieces about as long as the line is high, each the rectangle around its part of the line. A level line comes out as its own box, cut up. A slanted one comes out as far less than the upright rectangle around all of it, which would take in what is above and below — the corner of a picture between two paragraphs, for one, on a page photographed at an angle or shown turned (`PictureWarp`).
    static func pieces(ofLine corners: (topLeft: CGPoint, topRight: CGPoint, bottomRight: CGPoint, bottomLeft: CGPoint), onPictureOfSize size: CGSize) -> [CGRect] {
        func pixels(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
            hypot((b.x - a.x) * size.width, (b.y - a.y) * size.height)
        }
        let length = max(pixels(corners.topLeft, corners.topRight), pixels(corners.bottomLeft, corners.bottomRight))
        let height = max(pixels(corners.topLeft, corners.bottomLeft), pixels(corners.topRight, corners.bottomRight))
        guard length > 0, height > 0 else { return [] }
        let count = min(max(Int((length / height).rounded(.up)), 1), 120)

        func along(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint {
            CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
        }
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        return (0..<count).compactMap { index in
            let start = CGFloat(index) / CGFloat(count), end = CGFloat(index + 1) / CGFloat(count)
            let points = [
                along(corners.topLeft, corners.topRight, start), along(corners.topLeft, corners.topRight, end),
                along(corners.bottomLeft, corners.bottomRight, start), along(corners.bottomLeft, corners.bottomRight, end)
            ]
            let xs = points.map(\.x), ys = points.map(\.y)
            let piece = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!).intersection(unit)
            return piece.isNull || piece.width <= 0 || piece.height <= 0 ? nil : piece
        }
    }

    // MARK: - Deciding

    private static func regions(in raster: Raster, text: TextPlaces) -> [CGRect] {
        func pixels(_ boxes: [CGRect]) -> [PixelRect] {
            boxes
                .map { PixelRect(unit: $0, width: raster.width, height: raster.height) }
                .filter { $0.width > 0 && $0.height > 0 }
        }
        let pieces = pixels(text.pieces)
        guard let paper = Paper(raster: raster, text: pieces) else { return [] }
        let mask = Mask(raster: raster, paper: paper, text: pieces)
        let found = classify(mask.cut(), mask: mask, raster: raster, text: pixels(text.lines))

        // Reading order: rows of the page first, then along each row.
        let rowHeight = max(1, raster.height / 20)
        return found
            .sorted { $0.area > $1.area }
            .prefix(maximumRegions)
            .sorted { ($0.y / rowHeight, $0.x) < ($1.y / rowHeight, $1.x) }
            .map { $0.unit(width: raster.width, height: raster.height) }
    }

    private enum Kind {
        /// Solidly filled and textured: a photo, a painting, a screenshot.
        case picture
        /// Sparse but substantial: a drawing, a chart, a diagram.
        case figure
        /// Big enough to be a figure, but striped like lines of text.
        case text
        /// Too small, too flat or too empty to be anything.
        case loose
    }

    private static func classify(_ leaves: [PixelRect], mask: Mask, raster: Raster, text: [PixelRect]) -> [PixelRect] {
        let shortSide = Double(min(raster.width, raster.height))
        let totalArea = Double(raster.width * raster.height)

        func kind(of leaf: PixelRect) -> Kind {
            let area = Double(leaf.area)
            let narrowSide = Double(min(leaf.width, leaf.height))
            // Flat fills (banners, shaded boxes) are decoration, not pictures.
            guard narrowSide >= shortSide * 0.1, area >= totalArea * 0.015,
                  raster.contrast(in: leaf, ignoring: mask) >= 7 else { return .loose }
            let fill = Double(mask.count(in: leaf)) / area
            if fill >= 0.8 { return .picture }
            guard narrowSide >= shortSide * 0.15, area >= totalArea * 0.04, fill >= 0.03 else { return .loose }
            return mask.looksLikeTextLines(leaf) ? .text : .figure
        }

        var pictures: [PixelRect] = []
        var figures: [PixelRect] = []

        // `refined` marks the parts of a block that was already taken for text.
        var pending = leaves.map { (rect: $0, refined: false) }
        while let (leaf, refined) = pending.popLast() {
            switch kind(of: leaf) {
            case .picture:
                pictures.append(leaf)
            case .figure:
                figures.append(leaf)
            case .text:
                // A figure may be stuck to the paragraphs around it. Cut again more finely and judge the parts on their own.
                if !refined {
                    let parts = mask.cut(leaf, minimumGap: max(3, Int(shortSide * 0.008)), depth: 0)
                    if parts.count > 1 {
                        pending.append(contentsOf: parts.map { ($0, true) })
                    }
                }
            case .loose:
                break
            }
        }

        let bounds = PixelRect(x: 0, y: 0, width: raster.width, height: raster.height)
        let labelReach = max(2, Int(shortSide * 0.012))
        let found = pictures.map { $0.insetByOnePixel() }
            + figures.map { $0.absorbing(labels: text, within: labelReach, bounds: bounds) }

        // One region the size of the page: a plate, if the page is the picture — or the whole page mistaken for one, if there is text all over it.
        if found.count == 1, Double(found[0].area) >= totalArea * 0.9 {
            let textArea = text.reduce(0) { $0 + $1.intersectionArea(with: found[0]) }
            if Double(textArea) >= Double(found[0].area) * 0.15 { return [] }
        }
        return found
    }

    // MARK: - Pixels

    struct PixelRect: Equatable {
        var x: Int, y: Int, width: Int, height: Int
        var area: Int { width * height }
        var maxX: Int { x + width }
        var maxY: Int { y + height }

        init(x: Int, y: Int, width: Int, height: Int) {
            self.x = x; self.y = y; self.width = width; self.height = height
        }

        /// Unit coordinates to whole pixels, clamped to the raster.
        init(unit: CGRect, width totalWidth: Int, height totalHeight: Int) {
            let x0 = max(0, min(totalWidth, Int((unit.minX * CGFloat(totalWidth)).rounded(.down))))
            let x1 = max(0, min(totalWidth, Int((unit.maxX * CGFloat(totalWidth)).rounded(.up))))
            let y0 = max(0, min(totalHeight, Int((unit.minY * CGFloat(totalHeight)).rounded(.down))))
            let y1 = max(0, min(totalHeight, Int((unit.maxY * CGFloat(totalHeight)).rounded(.up))))
            self.init(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
        }

        func unit(width totalWidth: Int, height totalHeight: Int) -> CGRect {
            CGRect(x: CGFloat(x) / CGFloat(totalWidth), y: CGFloat(y) / CGFloat(totalHeight),
                   width: CGFloat(width) / CGFloat(totalWidth), height: CGFloat(height) / CGFloat(totalHeight))
        }

        /// Trims the soft, anti-aliased edge off a picture.
        func insetByOnePixel() -> PixelRect {
            guard width > 8, height > 8 else { return self }
            return PixelRect(x: x + 1, y: y + 1, width: width - 2, height: height - 2)
        }

        func union(_ other: PixelRect) -> PixelRect {
            let x0 = min(x, other.x), y0 = min(y, other.y)
            return PixelRect(x: x0, y: y0, width: max(maxX, other.maxX) - x0, height: max(maxY, other.maxY) - y0)
        }

        func intersectionArea(with other: PixelRect) -> Int {
            let w = min(maxX, other.maxX) - max(x, other.x)
            let h = min(maxY, other.maxY) - max(y, other.y)
            return w > 0 && h > 0 ? w * h : 0
        }

        /// Grows a figure to take in text sitting right against it (axis labels, a legend) without reaching for the body text further away.
        func absorbing(labels: [PixelRect], within reach: Int, bounds: PixelRect) -> PixelRect {
            var result = self
            for label in labels where label.width > 0 && label.height > 0 {
                let near = label.x < maxX + reach && label.maxX > x - reach && label.y < maxY + reach && label.maxY > y - reach
                // Only labels that sit alongside the figure, not ones that merely touch a corner.
                let alongside = (label.x >= x - reach && label.maxX <= maxX + reach)
                    || (label.y >= y - reach && label.maxY <= maxY + reach)
                if near && alongside { result = result.union(label) }
            }
            // A little breathing room, so thin strokes at the edge aren't shaved off.
            let pad = max(1, reach / 2)
            let x0 = max(bounds.x, result.x - pad), y0 = max(bounds.y, result.y - pad)
            return PixelRect(x: x0, y: y0, width: min(bounds.maxX, result.maxX + pad) - x0,
                             height: min(bounds.maxY, result.maxY + pad) - y0)
        }
    }

    /// 8-bit RGBA pixels with row 0 at the top, no larger than asked for.
    struct Raster {
        let width: Int
        let height: Int
        let pixels: [UInt8]
        /// The same pixels as an image — what Vision is shown when the text boxes aren't known.
        let image: CGImage

        struct Color: Equatable {
            var r: Int, g: Int, b: Int
        }

        init?(_ source: CGImage, longestSide: Int) {
            let longest = max(source.width, source.height)
            let scale = longest > longestSide ? CGFloat(longestSide) / CGFloat(longest) : 1
            let width = max(1, Int((CGFloat(source.width) * scale).rounded()))
            let height = max(1, Int((CGFloat(source.height) * scale).rounded()))
            guard width >= 32, height >= 32, let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }

            var buffer = [UInt8](repeating: 0, count: width * height * 4)
            var rendered: CGImage?
            buffer.withUnsafeMutableBytes { bytes in
                guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                              bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
                let bounds = CGRect(x: 0, y: 0, width: width, height: height)
                // Anything transparent is paper.
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                context.fill(bounds)
                context.interpolationQuality = .medium
                context.draw(source, in: bounds)
                rendered = context.makeImage()
            }
            guard let rendered else { return nil }
            self.width = width
            self.height = height
            self.pixels = buffer
            self.image = rendered
        }

        /// The colour that fills at least half of the outer edge, if there is one.
        var edgeColor: Color? {
            var bins: [Int: (count: Int, r: Int, g: Int, b: Int)] = [:]
            var total = 0
            func sample(_ x: Int, _ y: Int) {
                let i = (y * width + x) * 4
                let key = (Int(pixels[i]) >> 3) << 10 | (Int(pixels[i + 1]) >> 3) << 5 | Int(pixels[i + 2]) >> 3
                var bin = bins[key] ?? (0, 0, 0, 0)
                bin.count += 1
                bin.r += Int(pixels[i]); bin.g += Int(pixels[i + 1]); bin.b += Int(pixels[i + 2])
                bins[key] = bin
                total += 1
            }
            for x in 0..<width {
                for y in [0, 1, height - 2, height - 1] { sample(x, y) }
            }
            for y in 2..<(height - 2) {
                for x in [0, 1, width - 2, width - 1] { sample(x, y) }
            }
            guard total > 0, let top = bins.values.max(by: { $0.count < $1.count }), top.count * 2 >= total else { return nil }
            return Color(r: top.r / top.count, g: top.g / top.count, b: top.b / top.count)
        }

        /// Standard deviation of luminance, sampled on a coarse grid and skipping anything known to be text. Near zero for flat fills.
        func contrast(in rect: PixelRect, ignoring mask: Mask) -> Double {
            let step = max(1, min(rect.width, rect.height) / 48)
            var sum = 0.0, sumOfSquares = 0.0, count = 0.0
            var y = rect.y
            while y < rect.maxY {
                var x = rect.x
                while x < rect.maxX {
                    if !mask.isText(x, y) {
                        let i = (y * width + x) * 4
                        let luminance = 0.299 * Double(pixels[i]) + 0.587 * Double(pixels[i + 1]) + 0.114 * Double(pixels[i + 2])
                        sum += luminance
                        sumOfSquares += luminance * luminance
                        count += 1
                    }
                    x += step
                }
                y += step
            }
            guard count > 1 else { return 0 }
            let mean = sum / count
            return max(0, sumOfSquares / count - mean * mean).squareRoot()
        }
    }

    /// The paper's colour across the page, on a coarse grid.
    ///
    /// A line of text is mostly paper, so the middle colour of each stretch of a text box is the paper's colour there — whichever of paper and ink is the lighter. Cells without text take theirs from the nearest that have some. A page with no text at all is given the colour of its border, if it has one.
    struct Paper {
        static let cellSize = 48

        private let columns: Int
        private let rows: Int
        private let red: [Float]
        private let green: [Float]
        private let blue: [Float]

        init?(raster: Raster, text: [PixelRect]) {
            columns = max(1, (raster.width + Self.cellSize - 1) / Self.cellSize)
            rows = max(1, (raster.height + Self.cellSize - 1) / Self.cellSize)
            let count = columns * rows

            // The middle colour of every cell-wide stretch of every line.
            var samples: [(cell: Int, r: Float, g: Float, b: Float, luminance: Float)] = []
            for box in text {
                var x = box.x
                while x < box.maxX {
                    let stretch = PixelRect(x: x, y: box.y, width: min(Self.cellSize, box.maxX - x), height: box.height)
                    if let color = Self.middleColor(of: stretch, in: raster) {
                        let column = min(columns - 1, (stretch.x + stretch.width / 2) / Self.cellSize)
                        let row = min(rows - 1, (stretch.y + stretch.height / 2) / Self.cellSize)
                        let luminance = 0.299 * color.r + 0.587 * color.g + 0.114 * color.b
                        samples.append((row * columns + column, color.r, color.g, color.b, luminance))
                    }
                    x += Self.cellSize
                }
            }

            // Text set on a picture (a caption inside a photo) samples the picture, not the paper. The paper is what most of the text agrees on.
            if !samples.isEmpty {
                let middle = samples.map(\.luminance).sorted()[samples.count / 2]
                samples.removeAll { abs($0.luminance - middle) > 70 }
            }

            var r = [Float](repeating: 0, count: count)
            var g = [Float](repeating: 0, count: count)
            var b = [Float](repeating: 0, count: count)
            var weight = [Float](repeating: 0, count: count)
            for sample in samples {
                r[sample.cell] += sample.r; g[sample.cell] += sample.g; b[sample.cell] += sample.b
                weight[sample.cell] += 1
            }

            if samples.isEmpty {
                guard let edge = raster.edgeColor else { return nil }
                red = [Float](repeating: Float(edge.r), count: count)
                green = [Float](repeating: Float(edge.g), count: count)
                blue = [Float](repeating: Float(edge.b), count: count)
                return
            }
            for cell in 0..<count where weight[cell] > 0 {
                r[cell] /= weight[cell]; g[cell] /= weight[cell]; b[cell] /= weight[cell]
            }

            // Spread outward into the cells that have no text, a ring at a time.
            var known = weight.map { $0 > 0 }
            var remaining = known.filter { !$0 }.count
            while remaining > 0 {
                var filled: [(cell: Int, r: Float, g: Float, b: Float)] = []
                for row in 0..<rows {
                    for column in 0..<columns where !known[row * columns + column] {
                        var sumR: Float = 0, sumG: Float = 0, sumB: Float = 0, neighbours: Float = 0
                        for dy in -1...1 {
                            for dx in -1...1 {
                                let nx = column + dx, ny = row + dy
                                guard nx >= 0, nx < columns, ny >= 0, ny < rows, known[ny * columns + nx] else { continue }
                                sumR += r[ny * columns + nx]; sumG += g[ny * columns + nx]; sumB += b[ny * columns + nx]
                                neighbours += 1
                            }
                        }
                        if neighbours > 0 {
                            filled.append((row * columns + column, sumR / neighbours, sumG / neighbours, sumB / neighbours))
                        }
                    }
                }
                guard !filled.isEmpty else { break }
                for cell in filled {
                    r[cell.cell] = cell.r; g[cell.cell] = cell.g; b[cell.cell] = cell.b
                    known[cell.cell] = true
                }
                remaining -= filled.count
            }

            red = r
            green = g
            blue = b
        }

        /// The per-channel median of a patch, sampled sparsely.
        private static func middleColor(of rect: PixelRect, in raster: Raster) -> (r: Float, g: Float, b: Float)? {
            guard rect.width > 0, rect.height > 0 else { return nil }
            let step = max(1, Int((Double(rect.area) / 240).squareRoot()))
            var histogramR = [Int](repeating: 0, count: 256)
            var histogramG = [Int](repeating: 0, count: 256)
            var histogramB = [Int](repeating: 0, count: 256)
            var count = 0
            var y = rect.y
            while y < rect.maxY {
                var x = rect.x
                while x < rect.maxX {
                    let i = (y * raster.width + x) * 4
                    histogramR[Int(raster.pixels[i])] += 1
                    histogramG[Int(raster.pixels[i + 1])] += 1
                    histogramB[Int(raster.pixels[i + 2])] += 1
                    count += 1
                    x += step
                }
                y += step
            }
            guard count > 0 else { return nil }
            func median(_ histogram: [Int]) -> Float {
                var seen = 0
                for value in 0..<256 {
                    seen += histogram[value]
                    if seen * 2 >= count { return Float(value) }
                }
                return 255
            }
            return (median(histogramR), median(histogramG), median(histogramB))
        }

        /// For every x of a row `width` pixels wide: the grid column to its left and how far along it is to the next. The same for every row, so it is worked out once.
        func columnLookup(width: Int) -> (index: [Int], fraction: [Float]) {
            let half = Float(Self.cellSize) / 2
            var index = [Int](repeating: 0, count: width)
            var fraction = [Float](repeating: 0, count: width)
            for x in 0..<width {
                let position = min(max((Float(x) - half) / Float(Self.cellSize), 0), Float(columns - 1))
                index[x] = min(Int(position), max(0, columns - 2))
                fraction[x] = columns > 1 ? position - Float(index[x]) : 0
            }
            return (index, fraction)
        }

        /// The paper's colour for every pixel of one row: the grid, blended between the centres of its cells.
        func colors(forRow y: Int, lookup: (index: [Int], fraction: [Float]), into r: inout [Float], _ g: inout [Float], _ b: inout [Float]) {
            let half = Float(Self.cellSize) / 2
            let position = min(max((Float(y) - half) / Float(Self.cellSize), 0), Float(rows - 1))
            let row0 = min(Int(position), max(0, rows - 2))
            let row1 = min(rows - 1, row0 + 1)
            let ty = rows > 1 ? position - Float(row0) : 0
            let next = columns > 1 ? 1 : 0
            for x in 0..<lookup.index.count {
                let tx = lookup.fraction[x]
                let top = row0 * columns + lookup.index[x]
                let bottom = row1 * columns + lookup.index[x]
                let redTop = red[top] + (red[top + next] - red[top]) * tx
                let redBottom = red[bottom] + (red[bottom + next] - red[bottom]) * tx
                r[x] = redTop + (redBottom - redTop) * ty
                let greenTop = green[top] + (green[top + next] - green[top]) * tx
                let greenBottom = green[bottom] + (green[bottom + next] - green[bottom]) * tx
                g[x] = greenTop + (greenBottom - greenTop) * ty
                let blueTop = blue[top] + (blue[top + next] - blue[top]) * tx
                let blueBottom = blue[bottom] + (blue[bottom + next] - blue[bottom]) * tx
                b[x] = blueTop + (blueBottom - blueTop) * ty
            }
        }
    }

    /// What on the page is neither paper nor text, backed by a summed-area table so that any rectangle's ink count is O(1).
    struct Mask {
        let width: Int
        let height: Int
        private let table: [Int32]
        private let text: [Bool]

        init(raster: Raster, paper: Paper, text boxes: [PixelRect]) {
            width = raster.width
            height = raster.height
            let w = width, h = height

            // Ink: anything that isn't the colour the paper has there. The darker the paper (a shadow), the less it takes — ink in a shadow is closer to it too.
            var ink = [UInt8](repeating: 0, count: w * h)
            var paperR = [Float](repeating: 0, count: w)
            var paperG = [Float](repeating: 0, count: w)
            var paperB = [Float](repeating: 0, count: w)
            let lookup = paper.columnLookup(width: w)
            raster.pixels.withUnsafeBufferPointer { pixels in
                for y in 0..<h {
                    paper.colors(forRow: y, lookup: lookup, into: &paperR, &paperG, &paperB)
                    for x in 0..<w {
                        let i = (y * w + x) * 4
                        let difference = max(abs(Float(pixels[i]) - paperR[x]), abs(Float(pixels[i + 1]) - paperG[x]), abs(Float(pixels[i + 2]) - paperB[x]))
                        let luminance = 0.299 * paperR[x] + 0.587 * paperG[x] + 0.114 * paperB[x]
                        if difference > max(14, 26 * luminance / 255) { ink[y * w + x] = 1 }
                    }
                }
            }

            // Text is not a picture and must not bridge the gutters between pictures.
            var covered = [Bool](repeating: false, count: w * h)
            for box in boxes {
                let pad = max(1, box.height / 5)
                let x0 = max(0, box.x - pad), x1 = min(w, box.maxX + pad)
                let y0 = max(0, box.y - pad), y1 = min(h, box.maxY + pad)
                guard x0 < x1, y0 < y1 else { continue }
                for y in y0..<y1 {
                    for x in x0..<x1 {
                        ink[y * w + x] = 0
                        covered[y * w + x] = true
                    }
                }
            }
            text = covered

            Self.removeSurroundings(from: &ink, width: w, height: h)

            var sums = [Int32](repeating: 0, count: (w + 1) * (h + 1))
            for y in 0..<h {
                var row: Int32 = 0
                for x in 0..<w {
                    row += Int32(ink[y * w + x])
                    sums[(y + 1) * (w + 1) + x + 1] = sums[y * (w + 1) + x + 1] + row
                }
            }
            table = sums
        }

        /// Takes away what the page is lying on. A side of the image most of which is ink isn't the page's own edge — it is the desk, the scanner's lid, the shadow down the spine — and everything joined to it goes with it. (So does a picture printed right up to such a side; that one has to be selected by hand.)
        private static func removeSurroundings(from ink: inout [UInt8], width w: Int, height h: Int) {
            guard w > 8, h > 8 else { return }
            let depth = 2
            var stack: [Int] = []

            func seed(_ strip: [Int]) {
                let inked = strip.filter { ink[$0] == 1 }
                guard inked.count * 2 > strip.count else { return }
                stack.append(contentsOf: inked)
            }
            seed((0..<depth).flatMap { y in (0..<w).map { y * w + $0 } })
            seed((0..<depth).flatMap { y in (0..<w).map { (h - 1 - y) * w + $0 } })
            seed((0..<depth).flatMap { x in (0..<h).map { $0 * w + x } })
            seed((0..<depth).flatMap { x in (0..<h).map { $0 * w + (w - 1 - x) } })

            while let index = stack.popLast() {
                guard ink[index] == 1 else { continue }
                ink[index] = 0
                let x = index % w, y = index / w
                if x > 0, ink[index - 1] == 1 { stack.append(index - 1) }
                if x < w - 1, ink[index + 1] == 1 { stack.append(index + 1) }
                if y > 0, ink[index - w] == 1 { stack.append(index - w) }
                if y < h - 1, ink[index + w] == 1 { stack.append(index + w) }
            }
        }

        func count(in r: PixelRect) -> Int {
            let stride = width + 1
            return Int(table[r.maxY * stride + r.maxX] - table[r.y * stride + r.maxX]
                       - table[r.maxY * stride + r.x] + table[r.y * stride + r.x])
        }

        func isText(_ x: Int, _ y: Int) -> Bool {
            text[y * width + x]
        }

        /// Lines of text leave a tell-tale stack of thin empty bands between them. Catches paragraphs that text recognition missed, such as small print in a scan.
        ///
        /// A row that has ink at both its ends is not one of those bands, however little there is in between: that is a box — a diagram in a frame, a chart with its axes drawn all round — whose side rules run down through the "empty" rows between its border and what is in it. (Text has no rules down its sides. Without this, a framed line drawing was text as soon as it stood upright: found on a page photographed askew, and lost when the page was straightened — seen in the simulator.)
        func looksLikeTextLines(_ r: PixelRect) -> Bool {
            let end = max(2, r.width / 50)
            var bands = 0, emptyRows = 0
            var inBand = false
            for y in r.y..<r.maxY {
                var empty = count(in: PixelRect(x: r.x, y: y, width: r.width, height: 1)) * 50 <= r.width
                if empty, r.width > end * 4,
                   count(in: PixelRect(x: r.x, y: y, width: end, height: 1)) > 0,
                   count(in: PixelRect(x: r.maxX - end, y: y, width: end, height: 1)) > 0 {
                    empty = false
                }
                if empty {
                    emptyRows += 1
                    if !inBand { bands += 1 }
                }
                inBand = empty
            }
            return bands >= 3 && emptyRows * 8 >= r.height
        }

        private func rowIsEmpty(_ y: Int, in r: PixelRect) -> Bool {
            count(in: PixelRect(x: r.x, y: y, width: r.width, height: 1)) * 200 <= r.width
        }

        private func columnIsEmpty(_ x: Int, in r: PixelRect) -> Bool {
            count(in: PixelRect(x: x, y: r.y, width: 1, height: r.height)) * 200 <= r.height
        }

        /// Shrinks a rectangle until every edge touches ink.
        private func trimmed(_ rect: PixelRect) -> PixelRect? {
            var r = rect
            while r.height > 0, rowIsEmpty(r.y, in: r) { r.y += 1; r.height -= 1 }
            while r.height > 0, rowIsEmpty(r.maxY - 1, in: r) { r.height -= 1 }
            while r.width > 0, columnIsEmpty(r.x, in: r) { r.x += 1; r.width -= 1 }
            while r.width > 0, columnIsEmpty(r.maxX - 1, in: r) { r.width -= 1 }
            return r.width > 0 && r.height > 0 ? r : nil
        }

        /// The page cut into its blocks. The gutters have to be wide, so that a chart and its legend stay together.
        func cut() -> [PixelRect] {
            let shortSide = Double(min(width, height))
            return cut(PixelRect(x: 0, y: 0, width: width, height: height), minimumGap: max(6, Int(shortSide * 0.025)), depth: 0)
        }

        func cut(_ rect: PixelRect, minimumGap: Int, depth: Int) -> [PixelRect] {
            guard let r = trimmed(rect) else { return [] }
            guard depth < 6 else { return [r] }

            let rowGaps = gaps(count: r.height, minimumGap: minimumGap) { rowIsEmpty(r.y + $0, in: r) }
            let columnGaps = gaps(count: r.width, minimumGap: minimumGap) { columnIsEmpty(r.x + $0, in: r) }
            let widestRow = rowGaps.map(\.count).max() ?? 0
            let widestColumn = columnGaps.map(\.count).max() ?? 0
            guard max(widestRow, widestColumn) > 0 else { return [r] }

            var parts: [PixelRect] = []
            if widestRow >= widestColumn {
                var start = 0
                for gap in rowGaps + [r.height..<r.height] {
                    if gap.lowerBound > start {
                        parts.append(PixelRect(x: r.x, y: r.y + start, width: r.width, height: gap.lowerBound - start))
                    }
                    start = gap.upperBound
                }
            } else {
                var start = 0
                for gap in columnGaps + [r.width..<r.width] {
                    if gap.lowerBound > start {
                        parts.append(PixelRect(x: r.x + start, y: r.y, width: gap.lowerBound - start, height: r.height))
                    }
                    start = gap.upperBound
                }
            }
            return parts.flatMap { cut($0, minimumGap: minimumGap, depth: depth + 1) }
        }

        /// Runs of at least `minimumGap` consecutive empty lines.
        private func gaps(count: Int, minimumGap: Int, isEmpty: (Int) -> Bool) -> [Range<Int>] {
            var result: [Range<Int>] = []
            var runStart: Int?
            for index in 0..<count {
                if isEmpty(index) {
                    if runStart == nil { runStart = index }
                } else if let start = runStart {
                    if index - start >= minimumGap { result.append(start..<index) }
                    runStart = nil
                }
            }
            return result
        }
    }
}
