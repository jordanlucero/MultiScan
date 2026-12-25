//
//  VisionDocumentRecognizer.swift
//  MultiScan
//
//  The Vision side of OCR, on the Swift-native Vision API (iOS/macOS 26+): `RecognizeDocumentsRequest` instead of the Objective-C era `VNRecognizeTextRequest`.
//
//  ## Why RecognizeDocumentsRequest
//  `RecognizeTextRequest` returns a flat list of lines. `RecognizeDocumentsRequest` understands the *page*: it groups lines into paragraphs (so two narrow columns with a thin gutter don't get read straight across), detects tables and lists, flags a title, and still exposes every line with its geometry. That structure is what Smart Separate (gutter detection), chapter detection, and the per-page layout store all need — so Vision runs on **every** import, even when the user picked a transformer model as the primary OCR engine (see `OCRService`).
//
//  ## Orientation
//  Vision analyzes the pixels it is given. A phone photo stored with an EXIF orientation is *rotated pixels + a tag*, so the recognizer turns the bitmap upright first (`PlatformImage.oriented`) and then reads it; the old implementation read sideways text. Regions come back normalized to the upright image, which is also what the viewer shows, so `VisionDocumentLayout` records the upright pixel size.
//
//  ## Coordinates
//  Vision's normalized rectangles have a lower-left origin. `VisionDocumentLayout` stores everything with an **upper-left** origin (0…1), the convention of every drawing API the app uses (SwiftUI, Core Graphics contexts in the capture overlay, `PageCapture.normalizedRect`, `Page.imageCrop`). The flip happens once, here.
//
//  ## Quality over speed: the detail pass
//  Vision reads an image at a fixed working resolution, so what it can see depends on how big the text is *relative to the image*, not on how many pixels the scan has. Measured on macOS 27 with a synthetic 2550×3300 page: text at 1/90 of the image height is read completely, at 1/110 about 14 % of the words are missing, and at 1/140 the request returns **no text at all** — with no error. Upscaling the image changes nothing; cropping to a region reads the same text perfectly. Footnotes under normal body text are dropped the same way, silently.
//
//  So every page is read more than once: the whole image (which gives the page structure — paragraphs, tables, lists, title) plus two or three overlapping horizontal **bands**, in which the same text is proportionally larger. `merging(whole:bands:)` then adds every band line the whole-image pass has no counterpart for. A page the whole pass already read completely comes back unchanged — the bands only ever *add*. The passes run concurrently (Vision schedules them on the GPU/Neural Engine), which measured at roughly the wall-clock time of one pass on a Mac; where it does cost time, that is the trade this app makes on purpose.
//
//  Bands are horizontal only: a line of text never straddles a horizontal cut for long (the overlap covers it), whereas a vertical cut would slice every line in two.
//
//  ## Where a line is, exactly
//  A line keeps its **four corners** (`NormalizedQuad`) as well as the upright box around them. On a scan the two say the same; on a page photographed at an angle the box around a line takes in parts of the lines above and below it, and only the corners say where the line itself is — which is what the Line Guide lays itself over. Layouts stored before the corners were kept simply have none (`Line.quad == nil`).
//
//  ## Reading a page again, for its lines (`recognizeLines`)
//  The Line Guide looks a page over once more when what it is looking for isn't in the stored layout (and for a page that has none): more and narrower bands, and **the bands' reading of a line is taken over the whole image's** — the same line is several times larger in a band, and what the whole pass garbled, or ran together with the line under it, a band reads properly. The result is a list of lines and nothing else: it is not stored, and the import's own reading (`recognize`) is unchanged by it.
//
import Foundation
import CoreGraphics
import ImageIO
import Vision

// MARK: - Stored layout

/// A normalized rectangle (0…1) with an upper-left origin. Codable scalars rather than `CGRect` so the plist encoding is stable across platforms.
nonisolated struct NormalizedBox: Codable, Sendable, Equatable, Hashable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    var minX: Double { x }
    var maxX: Double { x + width }
    var minY: Double { y }
    var maxY: Double { y + height }
    var midX: Double { x + width / 2 }
    var midY: Double { y + height / 2 }

    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    init(_ rect: CGRect) {
        self.init(x: rect.origin.x, y: rect.origin.y, width: rect.width, height: rect.height)
    }

    /// Converts a Vision `NormalizedRect` (lower-left origin) to upper-left origin.
    init(flippingVision rect: CGRect) {
        self.init(x: rect.origin.x, y: 1 - (rect.origin.y + rect.height), width: rect.width, height: rect.height)
    }

    /// Smallest box containing both.
    func union(_ other: NormalizedBox) -> NormalizedBox {
        let minX = min(self.minX, other.minX)
        let minY = min(self.minY, other.minY)
        let maxX = max(self.maxX, other.maxX)
        let maxY = max(self.maxY, other.maxY)
        return NormalizedBox(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    static func union(of boxes: [NormalizedBox]) -> NormalizedBox? {
        guard var result = boxes.first else { return nil }
        for box in boxes.dropFirst() { result = result.union(box) }
        return result
    }
}

/// The four corners of a line of text (0…1, upper-left origin), named the way the text reads: `topLeft` is where the line begins, at the top of its letters — wherever on the page that is. On a page photographed at an angle the corners keep the slant a box could only stand around; turned with the page (`rotated(clockwise:)`), they keep the direction the text runs in. Scalars, like `NormalizedBox`, so the plist encoding is stable across platforms.
nonisolated struct NormalizedQuad: Codable, Sendable, Equatable, Hashable {
    var topLeftX: Double
    var topLeftY: Double
    var topRightX: Double
    var topRightY: Double
    var bottomRightX: Double
    var bottomRightY: Double
    var bottomLeftX: Double
    var bottomLeftY: Double

    var topLeft: CGPoint { CGPoint(x: topLeftX, y: topLeftY) }
    var topRight: CGPoint { CGPoint(x: topRightX, y: topRightY) }
    var bottomRight: CGPoint { CGPoint(x: bottomRightX, y: bottomRightY) }
    var bottomLeft: CGPoint { CGPoint(x: bottomLeftX, y: bottomLeftY) }

    /// The corners in reading order: top left, top right, bottom right, bottom left.
    var corners: [CGPoint] { [topLeft, topRight, bottomRight, bottomLeft] }

    init(topLeft: CGPoint, topRight: CGPoint, bottomRight: CGPoint, bottomLeft: CGPoint) {
        topLeftX = topLeft.x; topLeftY = topLeft.y
        topRightX = topRight.x; topRightY = topRight.y
        bottomRightX = bottomRight.x; bottomRightY = bottomRight.y
        bottomLeftX = bottomLeft.x; bottomLeftY = bottomLeft.y
    }

    /// The corners of an upright box: a line of which nothing more is known.
    init(_ box: NormalizedBox) {
        self.init(
            topLeft: CGPoint(x: box.minX, y: box.minY), topRight: CGPoint(x: box.maxX, y: box.minY),
            bottomRight: CGPoint(x: box.maxX, y: box.maxY), bottomLeft: CGPoint(x: box.minX, y: box.maxY)
        )
    }

    /// Converts Vision's corners (lower-left origin) to upper-left origin.
    init(flippingVision topLeft: CGPoint, _ topRight: CGPoint, _ bottomRight: CGPoint, _ bottomLeft: CGPoint) {
        func flipped(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x, y: 1 - point.y) }
        self.init(topLeft: flipped(topLeft), topRight: flipped(topRight), bottomRight: flipped(bottomRight), bottomLeft: flipped(bottomLeft))
    }

    /// The upright box around the corners.
    var boundingBox: NormalizedBox {
        let xs = corners.map(\.x), ys = corners.map(\.y)
        let minX = xs.min() ?? 0, minY = ys.min() ?? 0
        return NormalizedBox(x: minX, y: minY, width: (xs.max() ?? 0) - minX, height: (ys.max() ?? 0) - minY)
    }

    /// Every corner put through `transform`, keeping its name.
    func mapped(_ transform: (CGPoint) -> CGPoint) -> NormalizedQuad {
        NormalizedQuad(topLeft: transform(topLeft), topRight: transform(topRight), bottomRight: transform(bottomRight), bottomLeft: transform(bottomLeft))
    }

    /// Where the corners end up when their image is turned clockwise by `degrees` (a multiple of 90). The names go with the text: a line that read left to right reads top to bottom on a page turned a quarter clockwise, and its `topLeft` is then at the top *right*.
    func rotated(clockwise degrees: Int) -> NormalizedQuad {
        switch ((degrees % 360) + 360) % 360 {
        case 90: mapped { CGPoint(x: 1 - $0.y, y: $0.x) }
        case 180: mapped { CGPoint(x: 1 - $0.x, y: 1 - $0.y) }
        case 270: mapped { CGPoint(x: $0.y, y: 1 - $0.x) }
        default: self
        }
    }

    /// The corners of a line found in a horizontal band of an image, on the image itself.
    func placed(inBand region: NormalizedBox) -> NormalizedQuad {
        mapped { CGPoint(x: region.x + $0.x * region.width, y: region.y + $0.y * region.height) }
    }
}

/// Everything MultiScan keeps from a `RecognizeDocumentsRequest` pass over one page image. Persisted on `Page.visionLayoutData` as a binary plist.
nonisolated struct VisionDocumentLayout: Codable, Sendable, Equatable {
    /// Bump when the structure changes; `decode` returns nil for other versions so callers fall back gracefully (the layout is derived data and can be regenerated by re-running Vision on the page image).
    static let currentVersion = 1

    /// One recognized line: Vision's top transcript candidate, its box, and — in layouts written since they were kept — its four corners (see `NormalizedQuad`). Optional, so layouts stored before decode unchanged; `corners` is the one to read.
    struct Line: Codable, Sendable, Equatable {
        var text: String
        var box: NormalizedBox
        var quad: NormalizedQuad? = nil

        /// The line's corners: Vision's own, or those of its box where they weren't kept.
        var corners: NormalizedQuad { quad ?? NormalizedQuad(box) }
    }

    /// A paragraph: Vision's grouping of lines that read together (one column, one block). `box` is the union of the lines.
    struct Paragraph: Codable, Sendable, Equatable {
        var text: String
        var box: NormalizedBox
        var lines: [Line]
    }

    /// A table cell; ranges are row/column indices (a merged cell spans several).
    struct TableCell: Codable, Sendable, Equatable {
        var rowStart: Int
        var rowEnd: Int        // inclusive
        var columnStart: Int
        var columnEnd: Int     // inclusive
        var text: String
        var box: NormalizedBox
    }

    struct Table: Codable, Sendable, Equatable {
        var box: NormalizedBox
        /// Rows of cells, in reading order.
        var rows: [[TableCell]]
    }

    struct ListBlock: Codable, Sendable, Equatable {
        var box: NormalizedBox
        var items: [String]
    }

    var version: Int = currentVersion

    /// Pixel size of the *oriented* image the regions are normalized against — as it was read, which for a very large scan is smaller than the scan (`PlatformImage.recognitionPixels`). Good for its proportions.
    var imageWidth: Int
    var imageHeight: Int

    /// Full-page transcript in reading order (Vision's `Container.Text.transcript`).
    var transcript: String

    /// Vision's title detection (`Container.title`), if any — a strong hint for `ChapterDetector` and `ProjectTitleSuggester`.
    var title: String?

    var paragraphs: [Paragraph]
    var tables: [Table]
    var lists: [ListBlock]

    /// BCP-47 identifiers of the recognized languages, when Vision reports them. Nothing reads them, nor a list's `items`, but both have to be written: a build that knows this version of the layout can't decode one without them.
    var languages: [String]

    /// The page's user rotation (degrees clockwise) that was already applied to the bitmap Vision read; `nil` = none, which is every layout written at import. A page read again after the user turned it (`PageRecognitionService`, `PageSeparationService`) is read the way it is displayed, so its boxes are in *display* space. Geometry consumers compare this with `Page.rotation` and re-run Vision when they differ. Optional so layouts stored before this field decode unchanged.
    var recognizedAtRotation: Int?

    /// Every line across all paragraphs, in document order — what Smart Separate and the capture overlay snap to.
    var allLines: [Line] { paragraphs.flatMap(\.lines) }

    var imageSize: CGSize { CGSize(width: imageWidth, height: imageHeight) }

    // MARK: Persistence

    func encoded() -> Data? {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try? encoder.encode(self)
    }

    static func decode(_ data: Data?) -> VisionDocumentLayout? {
        guard let data,
              let layout = try? PropertyListDecoder().decode(VisionDocumentLayout.self, from: data),
              layout.version == currentVersion else { return nil }
        return layout
    }
}

// MARK: - Recognizer

/// Stateless, `nonisolated`: called from `OCRService`'s `@concurrent` per-image work.
nonisolated enum VisionDocumentRecognizer {

    /// Images shorter than this are read in one pass: there is nothing a band could enlarge usefully.
    static let minimumHeightForDetailPass = 600

    /// Runs document recognition on a decoded bitmap that is already upright (`PlatformImage.decoded` turns it): the whole image plus the detail bands (see the file header), merged.
    static func recognize(_ upright: CGImage) async throws -> VisionDocumentLayout {
        let regions = detailBands(forImageWidth: upright.width, height: upright.height)
        async let wholePass = recognizeSinglePass(upright)
        let bands = await readBands(regions, of: upright)
        return merging(whole: try await wholePass, bands: bands)
    }

    /// One pass over each of `regions` of an upright image, side by side, top band first. A band that fails only costs its own contribution; the whole-image pass decides whether the page fails.
    private static func readBands(_ regions: [NormalizedBox], of upright: CGImage) async -> [(region: NormalizedBox, layout: VisionDocumentLayout)] {
        await withTaskGroup(of: (NormalizedBox, VisionDocumentLayout)?.self) { group -> [(region: NormalizedBox, layout: VisionDocumentLayout)] in
            for region in regions {
                group.addTask {
                    guard let crop = PlatformImage.cropped(upright, to: region.cgRect),
                          let layout = try? await recognizeSinglePass(crop) else { return nil }
                    return (region, layout)
                }
            }
            var results: [(region: NormalizedBox, layout: VisionDocumentLayout)] = []
            for await result in group {
                if let result { results.append((region: result.0, layout: result.1)) }
            }
            return results.sorted { $0.region.y < $1.region.y }
        }
    }

    // MARK: Lines, at the highest fidelity

    /// The lines of an upright, page-sized bitmap, read as closely as Vision will: the whole image and the narrow bands of `fineBands`, with a band's reading of a line taken over the whole image's (see the file header). For the Line Guide, which has to find a line by its words; nothing here is stored.
    static func recognizeLines(_ upright: CGImage) async throws -> [VisionDocumentLayout.Line] {
        let regions = fineBands(forImageWidth: upright.width, height: upright.height)
        async let wholePass = recognizeSinglePass(upright)
        let bands = await readBands(regions, of: upright)
        return mergingLines(whole: try await wholePass, bands: bands)
    }

    /// The bands of the closer reading: five for a portrait page, three for a landscape one, each overlapping its neighbors by more than the tallest line that is still body text. Empty for small images.
    static func fineBands(forImageWidth width: Int, height: Int) -> [NormalizedBox] {
        guard height >= minimumHeightForDetailPass else { return [] }
        let spans: [(start: Double, end: Double)] = height >= width
            ? [(0, 0.28), (0.18, 0.46), (0.36, 0.64), (0.54, 0.82), (0.72, 1)]
            : [(0, 0.42), (0.29, 0.71), (0.58, 1)]
        return spans.map { NormalizedBox(x: 0, y: $0.start, width: 1, height: $0.end - $0.start) }
    }

    /// The lines of a page from a whole-image pass and its bands, **the bands first**: every line a band read whole (not one its cut went through), once; then the whole pass's lines that no band has anything for — a heading too tall for a band, most of all. In the order the page is read in (`inReadingOrder`). Pure; unit-tested.
    ///
    /// The other way round from `merging(whole:bands:)`, which keeps the whole pass's reading and only fills its gaps: that one makes the stored layout, where the whole pass's paragraphs and transcript are the page's structure. Here only the lines matter, and a band reads them better.
    ///
    /// Two readings are **the same line when the middle of one lies within the corners of the other** (`isSameLine`) — not when their boxes overlap. On a page photographed at an angle the upright boxes of neighboring lines lie over one another by more than half, and told apart by their boxes every second line was thrown out as a repeat of the one above it (seen on a page turned by 3°: 9 of 13 lines).
    static func mergingLines(whole: VisionDocumentLayout, bands: [(region: NormalizedBox, layout: VisionDocumentLayout)]) -> [VisionDocumentLayout.Line] {
        var lines: [VisionDocumentLayout.Line] = []
        for band in bands {
            for line in band.layout.allLines {
                guard let placed = placed(line, inBand: band.region) else { continue }
                // The band above saw the same line, in the part the two share.
                if lines.contains(where: { isSameLine($0, placed) }) { continue }
                lines.append(placed)
            }
        }
        for line in whole.allLines where !lines.contains(where: { isSameLine($0, line) }) {
            lines.append(line)
        }
        return inReadingOrder(lines, following: whole.allLines)
    }

    /// A line of a band on the page itself; `nil` for one the band's cut went through, which the neighboring band sees whole. Only the cuts count: the image's own top and bottom are real edges.
    private static func placed(_ line: VisionDocumentLayout.Line, inBand region: NormalizedBox) -> VisionDocumentLayout.Line? {
        // How near the cut is too near, by the line's own height — the box around a slanted line is far taller than the line.
        let corners = line.corners
        let height = ((corners.bottomLeft.y - corners.topLeft.y) + (corners.bottomRight.y - corners.topRight.y)) / 2
        let margin = abs(height) * 0.25
        if region.minY > 0.0001, line.box.minY < margin { return nil }
        if region.maxY < 0.9999, line.box.maxY > 1 - margin { return nil }
        return VisionDocumentLayout.Line(
            text: line.text,
            box: NormalizedBox(x: line.box.x, y: region.y + line.box.y * region.height, width: line.box.width, height: line.box.height * region.height),
            quad: line.quad?.placed(inBand: region)
        )
    }

    /// `lines` in the order the page is read in. Bands go across the whole page, so on a page in columns their own order is a piece of the left column, a piece of the right one, and back to the left — which ended the Line Guide's band at the foot of the first band, and sent VoiceOver from column to column.
    ///
    /// The whole-image pass knows the order (`reference`): a line it has too takes that line's place. One it missed goes after the last line above it in its column — under a heading over several columns, after the columns to its left. With no reference at all, as for print too small for the whole pass, that alone puts the columns one after the other.
    static func inReadingOrder(_ lines: [VisionDocumentLayout.Line], following reference: [VisionDocumentLayout.Line]) -> [VisionDocumentLayout.Line] {
        /// Where the middle of the line is at `x`, along its slant.
        func height(of line: VisionDocumentLayout.Line, at x: Double) -> Double {
            let corners = line.corners
            let start = CGPoint(x: (corners.topLeft.x + corners.bottomLeft.x) / 2, y: (corners.topLeft.y + corners.bottomLeft.y) / 2)
            let end = CGPoint(x: (corners.topRight.x + corners.bottomRight.x) / 2, y: (corners.topRight.y + corners.bottomRight.y) / 2)
            // Not for text that runs down the page.
            guard abs(end.x - start.x) > abs(end.y - start.y) else { return line.box.midY }
            return start.y + (x - start.x) * (end.y - start.y) / (end.x - start.x)
        }
        func isAbove(_ a: VisionDocumentLayout.Line, _ b: VisionDocumentLayout.Line) -> Bool {
            height(of: a, at: b.box.midX) < b.box.midY
        }
        func sharesColumn(_ a: VisionDocumentLayout.Line, _ b: VisionDocumentLayout.Line) -> Bool {
            min(a.box.maxX, b.box.maxX) - max(a.box.minX, b.box.minX) > 0.25 * min(a.box.width, b.box.width)
        }
        func isLeft(_ a: VisionDocumentLayout.Line, of b: VisionDocumentLayout.Line) -> Bool {
            a.box.midX < b.box.midX && !sharesColumn(a, b)
        }

        var known: [(place: Int, line: VisionDocumentLayout.Line)] = []
        var missed: [VisionDocumentLayout.Line] = []
        for line in lines {
            if let place = reference.firstIndex(where: { isSameLine($0, line) }) {
                known.append((place, line))
            } else {
                missed.append(line)
            }
        }
        // Several lines in one place: the whole pass ran them together, one under the other or side by side.
        var ordered = known.sorted {
            if $0.place != $1.place { return $0.place < $1.place }
            return sharesColumn($0.line, $1.line) ? $0.line.box.midY < $1.line.box.midY : $0.line.box.midX < $1.line.box.midX
        }.map(\.line)

        for line in missed.sorted(by: { $0.box.midY < $1.box.midY }) {
            var index: Int
            if let above = ordered.lastIndex(where: { sharesColumn($0, line) && isAbove($0, line) }) {
                index = above + 1
                while index < ordered.count, isLeft(ordered[index], of: line), sharesColumn(ordered[above], ordered[index]) { index += 1 }
            } else {
                index = ordered.firstIndex { sharesColumn($0, line) } ?? ordered.firstIndex { isLeft(line, of: $0) } ?? ordered.count
            }
            ordered.insert(line, at: index)
        }
        return ordered
    }

    /// Whether two readings are of one line of the page: the middle of either lies within the corners of the other. (One reading may be the line whole and the other a part of it, or two lines run together and one of them.) Not whether their boxes overlap: on a page turned by 3° the upright boxes of neighboring lines overlap by more than half, and every second line was thrown out as a repeat (9 of 13 read).
    static func isSameLine(_ a: VisionDocumentLayout.Line, _ b: VisionDocumentLayout.Line) -> Bool {
        let cornersA = a.corners.corners, cornersB = b.corners.corners
        func middle(_ corners: [CGPoint]) -> CGPoint {
            CGPoint(x: corners.map(\.x).reduce(0, +) / 4, y: corners.map(\.y).reduce(0, +) / 4)
        }
        return contains(cornersA, middle(cornersB)) || contains(cornersB, middle(cornersA))
    }

    /// Whether `point` is inside the four-cornered shape `corners` (given in order round it).
    private static func contains(_ corners: [CGPoint], _ point: CGPoint) -> Bool {
        var sign: CGFloat = 0
        for index in corners.indices {
            let a = corners[index], b = corners[(index + 1) % corners.count]
            let cross = (b.x - a.x) * (point.y - a.y) - (b.y - a.y) * (point.x - a.x)
            if cross == 0 { continue }
            if sign == 0 { sign = cross } else if (sign > 0) != (cross > 0) { return false }
        }
        return true
    }

    // MARK: Detail bands

    /// The overlapping horizontal bands read in addition to the whole image: three for a portrait page, two for a landscape one (bands of a landscape image are already wide and short). Empty for small images.
    static func detailBands(forImageWidth width: Int, height: Int) -> [NormalizedBox] {
        guard height >= minimumHeightForDetailPass else { return [] }
        let spans: [(start: Double, end: Double)] = height >= width
            ? [(0, 0.4), (0.3, 0.7), (0.6, 1)]
            : [(0, 0.58), (0.42, 1)]
        return spans.map { NormalizedBox(x: 0, y: $0.start, width: 1, height: $0.end - $0.start) }
    }

    /// Adds to `whole` every line the band passes found that the whole-image pass has no counterpart for. Pure; unit-tested.
    ///
    /// - A band line counts as already known when it is one of the whole pass's lines (`isSameLine`; or lies inside a whole-pass table or list, whose text isn't necessarily repeated in `paragraphs`), or one an earlier band already contributed.
    /// - Lines touching a band's cut edge are ignored: they may be sliced, and the neighboring band sees them whole.
    /// - Recovered lines keep the band's paragraph grouping and are placed by vertical position; their text is spliced into the transcript after the paragraph that precedes them (or appended when that can't be located).
    static func merging(whole: VisionDocumentLayout, bands: [(region: NormalizedBox, layout: VisionDocumentLayout)]) -> VisionDocumentLayout {
        guard !bands.isEmpty else { return whole }

        var knownLines = whole.allLines
        let structuredRegions = whole.tables.map(\.box) + whole.lists.map(\.box)
        var recovered: [VisionDocumentLayout.Paragraph] = []
        var languages = whole.languages

        for band in bands {
            for paragraph in band.layout.paragraphs {
                var newLines: [VisionDocumentLayout.Line] = []
                for line in paragraph.lines {
                    guard let placed = placed(line, inBand: band.region) else { continue }
                    let middle = CGPoint(x: placed.box.midX, y: placed.box.midY)
                    if structuredRegions.contains(where: { $0.cgRect.contains(middle) }) { continue }
                    if knownLines.contains(where: { isSameLine($0, placed) }) { continue }
                    knownLines.append(placed)
                    newLines.append(placed)
                }
                guard !newLines.isEmpty, let union = NormalizedBox.union(of: newLines.map(\.box)) else { continue }
                recovered.append(VisionDocumentLayout.Paragraph(text: newLines.map(\.text).joined(separator: "\n"), box: union, lines: newLines))
            }
            for language in band.layout.languages where !languages.contains(language) { languages.append(language) }
        }

        guard !recovered.isEmpty else { return whole }

        var merged = whole
        merged.languages = languages
        if merged.title == nil { merged.title = bands.first?.layout.title }

        for paragraph in recovered.sorted(by: { $0.box.minY < $1.box.minY }) {
            // Reading position: after the last paragraph that starts above the recovered text's middle.
            let index = (merged.paragraphs.lastIndex { $0.box.minY <= paragraph.box.midY }).map { $0 + 1 } ?? 0
            let anchorText = index > 0 ? merged.paragraphs[index - 1].text : nil
            merged.paragraphs.insert(paragraph, at: index)
            merged.transcript = splicing(paragraph.text, into: merged.transcript, after: anchorText, atStart: index == 0)
        }
        return merged
    }

    /// Intersection area over the smaller box's area: 1 when one box contains the other.
    static func overlapShare(_ a: NormalizedBox, _ b: NormalizedBox) -> Double {
        let width = min(a.maxX, b.maxX) - max(a.minX, b.minX)
        let height = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        guard width > 0, height > 0 else { return 0 }
        let smaller = min(a.width * a.height, b.width * b.height)
        return smaller > 0 ? (width * height) / smaller : 0
    }

    /// Inserts `text` into `transcript` after the last occurrence of `anchor`'s final line (Vision's transcript reflows paragraphs, so a whole-paragraph match is not reliable; its last line is). Falls back to the start or the end.
    private static func splicing(_ text: String, into transcript: String, after anchor: String?, atStart: Bool) -> String {
        guard !transcript.isEmpty else { return text }
        if atStart { return text + "\n" + transcript }
        if let lastLine = anchor?.split(whereSeparator: \.isNewline).last.map(String.init), !lastLine.isEmpty {
            // The last occurrence that *ends a line*. A short last line ("it.") also turns up inside later sentences, and text put in after one of those lands in the middle of a line.
            var searchEnd = transcript.endIndex
            while let range = transcript.range(of: lastLine, options: .backwards, range: transcript.startIndex..<searchEnd) {
                if range.upperBound == transcript.endIndex || transcript[range.upperBound].isNewline {
                    var result = transcript
                    result.insert(contentsOf: "\n" + text, at: range.upperBound)
                    return result
                }
                guard range.lowerBound > transcript.startIndex else { break }
                // Continue before this match's last character (overlapping matches included).
                searchEnd = transcript.index(before: range.upperBound)
            }
        }
        return transcript + "\n" + text
    }

    // MARK: One Vision pass

    /// One `RecognizeDocumentsRequest` over one upright bitmap.
    static func recognizeSinglePass(_ upright: CGImage) async throws -> VisionDocumentLayout {
        var request = RecognizeDocumentsRequest()
        request.textRecognitionOptions.useLanguageCorrection = true
        request.textRecognitionOptions.automaticallyDetectLanguage = true
        // No lower bound on text size: the default (1/32 of the image height) asks Vision to skip small print.
        request.textRecognitionOptions.minimumTextHeightFraction = 0
        // Language detection still runs; this only tells Vision which languages to try first — the user's own, then English — instead of English alone.
        let preferred = preferredRecognitionLanguages(supported: request.supportedRecognitionLanguages)
        if !preferred.isEmpty { request.textRecognitionOptions.recognitionLanguages = preferred }

        let handler = ImageRequestHandler(upright)
        let observations = try await handler.perform(request)

        let layouts = observations.map { layout(from: $0.document, imageWidth: upright.width, imageHeight: upright.height) }
        guard var combined = layouts.first else {
            // Vision found no document structure at all (blank page, photo of a wall). Return an empty layout so the page still gets created.
            return VisionDocumentLayout(
                imageWidth: upright.width, imageHeight: upright.height,
                transcript: "", title: nil, paragraphs: [], tables: [], lists: [], languages: []
            )
        }
        // One image normally yields one document; if Vision reports several (two sheets in one photo), keep them all, in the order reported.
        for extra in layouts.dropFirst() {
            if !extra.transcript.isEmpty {
                combined.transcript += (combined.transcript.isEmpty ? "" : "\n\n") + extra.transcript
            }
            combined.title = combined.title ?? extra.title
            combined.paragraphs += extra.paragraphs
            combined.tables += extra.tables
            combined.lists += extra.lists
            for language in extra.languages where !combined.languages.contains(language) { combined.languages.append(language) }
        }
        return combined
    }

    /// The user's preferred languages that Vision can recognize, in preference order, followed by English.
    ///
    /// A language written in two scripts is two languages to Vision (zh-Hans and zh-Hant), so the script has to match as well; where Vision has the language only in the other script, that one is better than none. "zh-TW" doesn't name its script, `maximalIdentifier` always does.
    static func preferredRecognitionLanguages(supported: [Locale.Language], preferredIdentifiers: [String] = Locale.preferredLanguages) -> [Locale.Language] {
        var result: [Locale.Language] = []
        func script(of language: Locale.Language) -> Locale.Script? {
            Locale.Language(identifier: language.maximalIdentifier).script
        }
        func add(_ language: Locale.Language) {
            guard let code = language.languageCode else { return }
            let candidates = supported.filter { $0.languageCode == code }
            let wanted = script(of: language)
            guard let match = candidates.first(where: { script(of: $0) == wanted }) ?? candidates.first,
                  !result.contains(match) else { return }
            result.append(match)
        }
        for identifier in preferredIdentifiers { add(Locale.Language(identifier: identifier)) }
        add(Locale.Language(identifier: "en"))
        return result
    }

    /// Builds the stored layout from a Vision container. Separate so a cell's nested container can reuse the paragraph/line mapping.
    private static func layout(from document: DocumentObservation.Container, imageWidth: Int, imageHeight: Int) -> VisionDocumentLayout {
        let paragraphs: [VisionDocumentLayout.Paragraph] = document.paragraphs.map { paragraph in
            let lines: [VisionDocumentLayout.Line] = paragraph.lines.map { line in
                VisionDocumentLayout.Line(
                    text: line.transcript,
                    box: NormalizedBox(flippingVision: line.boundingRegion.boundingBox.cgRect),
                    quad: NormalizedQuad(flippingVision: line.topLeft.cgPoint, line.topRight.cgPoint, line.bottomRight.cgPoint, line.bottomLeft.cgPoint)
                )
            }
            return VisionDocumentLayout.Paragraph(
                text: paragraph.transcript,
                box: NormalizedBox(flippingVision: paragraph.boundingRegion.boundingBox.cgRect),
                lines: lines
            )
        }

        let tables: [VisionDocumentLayout.Table] = document.tables.map { table in
            let rows: [[VisionDocumentLayout.TableCell]] = table.rows.map { row in
                row.map { cell in
                    VisionDocumentLayout.TableCell(
                        rowStart: cell.rowRange.lowerBound,
                        rowEnd: cell.rowRange.upperBound,
                        columnStart: cell.columnRange.lowerBound,
                        columnEnd: cell.columnRange.upperBound,
                        text: cell.content.text.transcript,
                        box: NormalizedBox(flippingVision: cell.content.boundingRegion.boundingBox.cgRect)
                    )
                }
            }
            return VisionDocumentLayout.Table(
                box: NormalizedBox(flippingVision: table.boundingRegion.boundingBox.cgRect),
                rows: rows
            )
        }

        let lists: [VisionDocumentLayout.ListBlock] = document.lists.map { list in
            VisionDocumentLayout.ListBlock(
                box: NormalizedBox(flippingVision: list.boundingRegion.boundingBox.cgRect),
                items: list.items.map(\.itemString)
            )
        }

        // Languages are reported per line; collect the distinct set in first-seen order.
        var languages: [String] = []
        for paragraph in document.paragraphs {
            for line in paragraph.lines {
                for language in line.recognitionLanguages {
                    let identifier = language.minimalIdentifier
                    if !languages.contains(identifier) { languages.append(identifier) }
                }
            }
        }

        return VisionDocumentLayout(
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            transcript: document.text.transcript,
            title: document.title?.transcript,
            paragraphs: paragraphs,
            tables: tables,
            lists: lists,
            languages: languages
        )
    }
}
