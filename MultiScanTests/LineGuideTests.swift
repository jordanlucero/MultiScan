//
//  LineGuideTests.swift
//  MultiScanTests
//
//  The Line Guide (`LineGuideOverlay.swift`) and what it stands on:
//  - **finding the editor's place on the page by its words** (`LineGuideMatcher.swift`) — in a paragraph the page breaks over several lines, through another reading's punctuation, hyphens and misreadings, with one side of the insertion point new; *not* finding text the page doesn't have; a short paragraph as a whole line only; one of several identical lines by the text around it; a selection's lines;
//  - **the band** (`LineGuideGeometry.swift`) — along a slanted line, as long as its line, one height for one size of type, a selection ending at the foot of its column, the line nearest a place;
//  - **the page's lines** — out of a stored layout, turned with the page; a layout without corners on a page photographed at an angle wanting a closer look; the closer look's merge telling slanted lines apart; and **through real Vision**, every line of a drawn page turned by 3°;
//  - **the editor's position** as the controller reports it, and the arithmetic of scrolling something into view;
//  - **the session** on a drawn page read by real Vision — the band on the line the editor is at, gone for text the page doesn't have and slow to go while that is being typed, moved by hand and staying put until Auto is back, on another page — and on a page with a stored layout, what happens when that layout is replaced.
//
//  How it looks and moves needs a screen: the previews in `LineGuideOverlay.swift`. What the scroll views do for it (the pointer's claims, scrolling into view) is in `ViewerOverlayTests`.
//

import CoreGraphics
import CoreText
import Foundation
import SwiftData
import SwiftUI
import Testing
@testable import MultiScan

@Suite("Line Guide")
struct LineGuideTests {
    private let container = Fixtures.container()

    // MARK: Helpers

    /// A page of prose as Vision might have read it, a line to an entry, each 0.02 high and 0.03 under the one before.
    private static let prose = [
        "The Mole had been working very hard all the morning, spring-cleaning his little home. First",
        "with brooms, then with dusters; then on ladders and steps and chairs, with a brush and a pail of",
        "whitewash; till he had dust in his throat and eyes, and splashes of whitewash all over his black",
        "fur, and an aching back and weary arms. Spring was moving in the air above and in the earth",
        "below and around him, penetrating even his dark and lowly little house with its spirit of divine",
        "discontent and longing.",
        "Chapter 2",
        "It was small wonder, then, that he suddenly flung down his brush on the floor, said \"Bother!\"",
        "and \"O blow!\" and also \"Hang spring-cleaning!\" and bolted out of the house without even wait-",
        "ing to put on his coat. Something up above was calling him imperiously, and he made for the",
        "steep little tunnel which answered in his case to the gravelled carriage-drive owned by animals",
        "whose residences are nearer to the sun and air.",
        "Yes",
        "No",
        "Yes",
        "42"
    ]

    private static func box(_ line: Int) -> NormalizedBox {
        NormalizedBox(x: 0.1, y: 0.1 + Double(line) * 0.03, width: 0.8, height: 0.02)
    }

    private static let proseLines = prose.enumerated().map { PageLine(text: $1, quad: NormalizedQuad(box($0))) }
    private static let proseIndex = PageLineIndex(lines: proseLines)

    /// A place in the editor's text, written with a bar where the insertion point is.
    private func place(_ text: String) -> ReadingPosition.Place {
        let parts = text.components(separatedBy: "|")
        return ReadingPosition.Place(before: parts[0], after: parts.count > 1 ? parts[1] : "")
    }

    /// The line of the prose page an insertion point is found on.
    private func line(_ text: String) -> Int? {
        Self.proseIndex.locate(ReadingPosition(start: place(text), end: nil))?.lines.lowerBound
    }

    /// The first paragraph as an editor has it: one paragraph, where the page has three lines of it.
    private static let joined = "The Mole had been working very hard all the morning, spring-cleaning his little home. First with brooms, then with dusters; then on ladders and steps and chairs, with a brush and a pail of whitewash; till he had dust in his throat and eyes"

    /// Gives up after a minute, which only a failure or a very busy Mac takes: it returns as soon as `condition` is met.
    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(60)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(40))
        }
    }

    // MARK: Finding the place

    @Test("A place in a paragraph is found on the line of the page it falls on")
    func aPlaceInAParagraphIsOnItsLine() {
        #expect(line(Self.joined.replacingOccurrences(of: "then on ladders", with: "then on lad|ders")) == 1)
        #expect(line("|" + Self.joined) == 0)
        #expect(line(Self.joined + "|") == 2)
    }

    @Test("Where a line of the page ends, the place goes with the word it is at")
    func atTheEndOfALineThePlaceGoesWithItsWord() {
        // Before the word the next line begins with: on that line. Right after the last word of a line: still on its line.
        #expect(line(Self.joined.replacingOccurrences(of: "home. First with", with: "home. First |with")) == 1)
        #expect(line(Self.joined.replacingOccurrences(of: "home. First with", with: "home. First| with")) == 0)
    }

    @Test("Another reading of the page is found all the same: other punctuation, a word put back together, misreadings")
    func anotherReadingIsStillFound() {
        // The page breaks "wait-ing" over two lines; the editor has the word whole, and typographic quotation marks.
        #expect(line("and “O blow!” and also “Hang spring-cleaning!” and bolted out of the house without even wai|ting to put on his coat. Something up above was calling him imperiously") == 8)
        #expect(line("It was smal wonder then that he sudenly flung down his brush on the flor, said Bother|") == 7)
        // About one letter in four wrong.
        #expect(line("Tt wos smoll wander, thon, thot ho saddenly flang dewn his brash an tho fleer, s|aid") == 7)
    }

    @Test("Text the page doesn't have is not found")
    func whatIsNotOnThePageIsNotFound() {
        #expect(line("The weather that week was unusually fine and nobody thought of going indoors|") == nil)
        #expect(line("|") == nil)
        #expect(line("And then they|") == nil)
        // Nearly every line has a "the" in it; none *is* "The".
        #expect(line("The|") == nil)
    }

    @Test("With new text on one side of the place, the page's text on the other still says where it is")
    func oneSideOfThePageIsEnough() {
        #expect(line("a brand new opening that is not on the page at all, written by hand |It was small wonder, then, that he suddenly flung down his brush") == 7)
        #expect(line("It was small wonder, then, that he suddenly flung down his brush |and some words nobody printed here at all, not one of them") == 7)
        // But not once the place is at the far end of a long stretch of new text: nothing near it is the page's.
        #expect(line("It was small wonder, then, that he suddenly flung down his brush on the floor, said \"Bother!\" and here is something I am adding by hand that the page does not say|") == nil)
    }

    @Test("A short paragraph is a whole line of the page, or the whole words one begins or ends with")
    func aShortParagraphIsAWholeLine() {
        #expect(line("Chapter 2|") == 6)
        #expect(line("|42") == 15)
        #expect(line("Chapter|") == 6)
        #expect(line("discontent|") == 5)
        #expect(line("longing.|") == 5)
        // Part of a word is neither.
        #expect(line("content|") == nil)
    }

    @Test("One of several identical lines is told from the others by the text around it")
    func repeatedLinesAreToldApart() {
        func yes(after before: String, before after: String, fraction: Double) -> Int? {
            let place = ReadingPosition.Place(before: "Yes", after: "", widerBefore: before + "Yes", widerAfter: after, fraction: fraction)
            return Self.proseIndex.locate(ReadingPosition(start: place, end: nil))?.lines.lowerBound
        }
        #expect(yes(after: "whose residences are nearer to the sun and air.\n", before: "\nNo\nYes\n42", fraction: 0.9) == 12)
        #expect(yes(after: "whose residences are nearer to the sun and air.\nYes\nNo\n", before: "\n42", fraction: 0.95) == 14)
    }

    @Test("A selection is on the lines from where it begins to where it ends")
    func aSelectionCoversItsLines() {
        let position = ReadingPosition(
            start: place("It was small wonder, then, that he |suddenly flung down his brush on the floor"),
            end: place("ing to put on his coat. Something up above was calling him| imperiously, and he made for the")
        )
        #expect(Self.proseIndex.locate(position)?.lines == 7...9)
    }

    @Test("A selection that begins with the first word of a line leaves out the line above, whatever that ends with")
    func aSelectionBeginsOnItsFirstWordsLine() {
        func lines(_ page: [String], from start: String, to end: String) -> ClosedRange<Int>? {
            let index = PageLineIndex(lines: page.enumerated().map { PageLine(text: $1, quad: NormalizedQuad(Self.box($0))) })
            return index.locate(ReadingPosition(start: place(start), end: place(end)))?.lines
        }
        // A dash at the end of the line above, and no space after it.
        let dash = ["He waited a long time in the cold wind—", "nobody came out of the house to meet him"]
        #expect(lines(dash, from: "He waited a long time in the cold wind—|nobody came out of the house to meet him", to: "He waited a long time in the cold wind—nobody| came out of the house to meet him") == 1...1)
        // The quotation mark before the word isn't selected with it.
        let quotation = ["down his brush on the floor and said", "“Bother it all” and bolted out of the house"]
        #expect(lines(quotation, from: "down his brush on the floor and said “|Bother it all” and bolted out of the house", to: "down his brush on the floor and said “Bother| it all” and bolted out of the house") == 1...1)
        // Text without spaces.
        let japanese = ["吾輩は猫である名前はまだ無いどこで生れたか", "とんと見当がつかぬ何でも薄暗いじめじめした"]
        #expect(lines(japanese, from: "吾輩は猫である名前はまだ無いどこで生れたか|とんと見当がつかぬ何でも薄暗いじめじめした", to: "吾輩は猫である名前はまだ無いどこで生れたかとんと|見当がつかぬ何でも薄暗いじめじめした") == 1...1)
    }

    @Test("A selection that begins with the punctuation after a line's last word begins on that line")
    func aSelectedPeriodIsOnItsLine() {
        /// The selection is what is between the two bars.
        func lines(_ page: [String], _ text: String) -> ClosedRange<Int>? {
            let parts = text.components(separatedBy: "|")
            let index = PageLineIndex(lines: page.enumerated().map { PageLine(text: $1, quad: NormalizedQuad(Self.box($0))) })
            return index.locate(ReadingPosition(
                start: .init(before: parts[0], after: parts[1] + parts[2]),
                end: .init(before: parts[0] + parts[1], after: parts[2])
            ))?.lines
        }
        let period = ["fur, and an aching back and weary arms.", "Spring was moving in the air above him"]
        #expect(lines(period, "fur, and an aching back and weary arms|.| Spring was moving in the air above him") == 0...0)
        #expect(lines(period, "fur, and an aching back and weary arms|. Spring| was moving in the air above him") == 0...1)
        let hyphen = ["and bolted out of the house without even wait-", "ing to put on his coat"]
        #expect(lines(hyphen, "and bolted out of the house without even wait|-|ing to put on his coat") == 0...0)
        let closing = ["he said “I will be coming at once,”", "and bolted out of the house"]
        #expect(lines(closing, "he said “I will be coming at once|,”| and bolted out of the house") == 0...0)
        let german = ["da sagte er „ich komme gleich“", "und lief aus dem Haus hinaus"]
        #expect(lines(german, "da sagte er „ich komme gleich|“| und lief aus dem Haus hinaus") == 0...0)
        // What opens the next line's first word is on that line.
        let opening = ["down his brush on the floor and said", "“Bother it all” and bolted out of the house"]
        #expect(lines(opening, "down his brush on the floor and said |“|Bother it all” and bolted out of the house") == 1...1)
        let japanese = ["吾輩は猫である名前はまだ無い。", "「どこで生れたかとんと見当がつかぬ」"]
        #expect(lines(japanese, "吾輩は猫である名前はまだ無い。|「どこ|で生れたかとんと見当がつかぬ」") == 1...1)
    }

    @Test("An insertion point after what opens a word is on that word's line; after what closes one, on the line it closes")
    func punctuationBelongsToItsWord() {
        func line(_ text: String, on page: [String]) -> Int? {
            let index = PageLineIndex(lines: page.enumerated().map { PageLine(text: $1, quad: NormalizedQuad(Self.box($0))) })
            return index.locate(ReadingPosition(start: place(text), end: nil))?.lines.lowerBound
        }
        for (opening, closing) in [("“", "”"), ("\"", "\""), ("„", "“"), ("(", ")")] {
            let opens = ["down his brush on the floor and said", "\(opening)Bother it all\(closing) and bolted out of the house"]
            #expect(line("down his brush on the floor and said \(opening)|Bother it all\(closing) and bolted out of the house", on: opens) == 1, "\(opening)")
            let closes = ["down his brush and said \(opening)Bother it all\(closing)", "and bolted out of the house without waiting"]
            #expect(line("down his brush and said \(opening)Bother it all\(closing)| and bolted out of the house without waiting", on: closes) == 0, "\(closing)")
        }
        // A closing mark that opens in other languages, with more punctuation after it.
        let german = ["da sagte er: „ich komme gleich“,", "und lief aus dem Haus hinaus"]
        #expect(line("da sagte er: „ich komme gleich“|, und lief aus dem Haus hinaus", on: german) == 0)
        #expect(line("da sagte er: „ich komme gleich!“|, und lief aus dem Haus hinaus", on: german) == 0)
        #expect(line("da sagte er: „nenn mich ‚gleich‘“|, und lief aus dem Haus hinaus", on: ["da sagte er: „nenn mich ‚gleich‘“,", "und lief aus dem Haus hinaus"]) == 0)
        // The dash a line of dialogue begins with.
        #expect(line("down his brush on the floor and said —|Bother it all and bolted out of the house", on: ["down his brush on the floor and said", "—Bother it all and bolted out of the house"]) == 1)
    }

    @Test("Folding leaves the letters and digits, in one case and without accents")
    func foldingKeepsLettersAndDigits() {
        let folded = LineGuideText.folded("Café “inter-\nnational” ﬁrst, 2nd!")
        #expect(String(utf16CodeUnits: folded.units, count: folded.units.count) == "cafeinternationalfirst2nd")
        // Words begin after a space, a line break or punctuation — not after a hyphen or an apostrophe.
        let starts = folded.wordStarts.enumerated().filter(\.element).map(\.offset)
        #expect(starts == [0, 4, 9, 17, 22])
        #expect(LineGuideText.folded("well-known").wordStarts.filter { $0 }.count == 1)
        #expect(LineGuideText.folded("it’s").units.count == 3)
    }

    @Test("The cost of a stretch ending or beginning at a place is its edit distance to the pattern")
    func stretchCostsAreEditDistances() {
        let text = Array("xxabcdexx".utf16), pattern = Array("abXde".utf16)
        let ends = LineGuideText.endCosts(of: pattern, in: text)
        #expect(ends.count == text.count + 1)
        #expect(ends[7] == 1)   // "abcde" ends before the last two characters
        #expect(ends.min() == 1)
        let starts = LineGuideText.startCosts(of: pattern, inReversed: text.reversed())
        #expect(starts[2] == 1)   // …and begins after the first two
        #expect(LineGuideText.editDistance(pattern[...], Array("abcde".utf16)[...], limit: 1) == 1)
        #expect(LineGuideText.editDistance(pattern[...], Array("zzzzz".utf16)[...], limit: 1) == nil)
    }

    // MARK: The band

    @Test("The band lies along its line, slanted as the line is")
    func theBandFollowsTheLinesSlant() throws {
        // A line climbing to the right, on a page 1.3 times as high as wide.
        let slanted = NormalizedQuad(topLeft: CGPoint(x: 0.1, y: 0.20), topRight: CGPoint(x: 0.9, y: 0.16), bottomRight: CGPoint(x: 0.901, y: 0.18), bottomLeft: CGPoint(x: 0.101, y: 0.22))
        let band = try #require(LineGuideBand(around: [slanted], aspect: 1.3))
        #expect(band.angle < 0 && band.angle > -0.1)
        #expect(abs(band.size.width - 0.802) < 0.01)
        // As high as the line — not as the upright box around it, which is three times that.
        #expect(band.size.height < 0.03)
        #expect(band.contains(CGPoint(x: 0.5, y: 0.19 * 1.3)))
        #expect(!band.contains(CGPoint(x: 0.5, y: 0.23 * 1.3)))
        #expect(band.contains(CGPoint(x: 0.5, y: 0.205 * 1.3), slop: 0.02))
        #expect(band.distance(to: CGPoint(x: 0.5, y: 0.19 * 1.3)) == 0)
        // Its corners, back on the picture, are the line's.
        let bounds = band.normalizedBounds(aspect: 1.3)
        #expect(abs(bounds.minX - 0.1) < 0.005 && abs(bounds.maxX - 0.901) < 0.005)
        #expect(abs(bounds.minY - 0.16) < 0.005 && abs(bounds.maxY - 0.22) < 0.005)
    }

    @Test("A band never turns the long way round to its next line")
    func theBandTurnsTheShortWay() {
        let band = LineGuideBand(center: .zero, size: CGSize(width: 1, height: 0.1), angle: .pi - 0.05)
        #expect(abs(band.angled(near: -.pi + 0.05).angle - (-.pi - 0.05)) < 1e-9)
    }

    @Test("Lines of one size of type get one height of band, and a band is as long as its line")
    func bandsOfOneTypeSizeAreOneHeight() throws {
        // Lines whose boxes differ by a few percent, as Vision's do (one has descenders, the next has none) — and a heading twice as high.
        var lines = (0..<6).map { index in
            PageLine(text: "a line of body text number \(index)", quad: NormalizedQuad(NormalizedBox(x: 0.1, y: 0.2 + Double(index) * 0.03, width: index == 5 ? 0.3 : 0.8, height: index.isMultiple(of: 2) ? 0.020 : 0.017)))
        }
        lines.insert(PageLine(text: "A Heading", quad: NormalizedQuad(NormalizedBox(x: 0.1, y: 0.1, width: 0.5, height: 0.045))), at: 0)
        let layout = PageLineLayout(lines: lines, pictureSize: CGSize(width: 1000, height: 1000))
        let first = try #require(layout.band(for: 1...1)), second = try #require(layout.band(for: 2...2))
        #expect(first.size.height == second.size.height)
        let heading = try #require(layout.band(for: 0...0))
        #expect(heading.size.height > first.size.height * 1.8)
        // The short last line: its own length and the padding, nothing of the full measure.
        let last = try #require(layout.band(for: 6...6))
        #expect(last.size.width < 0.35 && last.size.width > 0.3)
        #expect(first.size.width > 0.8)
    }

    @Test("A selection that goes on into the next column is banded to the foot of the first")
    func aSelectionsBandEndsWithItsColumn() {
        // Three lines down the left column, then three down the right.
        let lines = (0..<6).map { index in
            PageLine(text: "line \(index)", quad: NormalizedQuad(NormalizedBox(x: index < 3 ? 0.1 : 0.55, y: 0.2 + Double(index % 3) * 0.03, width: 0.35, height: 0.02)))
        }
        let layout = PageLineLayout(lines: lines, pictureSize: CGSize(width: 1000, height: 1300))
        #expect(layout.stackedRun(in: 1...4) == 1...2)
        #expect(layout.stackedRun(in: 3...5) == 3...5)
        #expect(layout.nearestLine(to: CGPoint(x: 0.7, y: 0.235)) == 4)
        #expect(layout.nearestLine(to: CGPoint(x: 0.2, y: 0.9)) == 2)
    }

    // MARK: The page's lines

    @Test("A stored layout's lines turn with the page, and keep the way they read")
    func storedLinesTurnWithThePage() throws {
        let layout = VisionDocumentLayout(
            imageWidth: 1000, imageHeight: 1400, transcript: "one two", title: nil,
            paragraphs: [.init(text: "one two", box: Self.box(0), lines: [
                .init(text: "one", box: NormalizedBox(x: 0.1, y: 0.2, width: 0.6, height: 0.02)),
                .init(text: " ", box: NormalizedBox(x: 0.1, y: 0.3, width: 0.6, height: 0.02))
            ])],
            tables: [.init(box: NormalizedBox(x: 0.1, y: 0.5, width: 0.5, height: 0.1), rows: [[
                .init(rowStart: 0, rowEnd: 0, columnStart: 0, columnEnd: 0, text: "cell", box: NormalizedBox(x: 0.1, y: 0.5, width: 0.2, height: 0.05))
            ]])],
            lists: [], languages: []
        )
        let upright = PageLineReader.lines(of: layout, turnedClockwise: 0)
        // The blank line is no line; the table's cell, which no paragraph has, is one.
        #expect(upright.map(\.text) == ["one", "cell"])
        #expect(upright[0].quad.topLeft == CGPoint(x: 0.1, y: 0.2))

        // A quarter turn clockwise: the line now runs down the page, from where its beginning went.
        let turned = PageLineReader.lines(of: layout, turnedClockwise: 90)
        #expect(abs(turned[0].quad.topLeft.x - 0.8) < 1e-9 && abs(turned[0].quad.topLeft.y - 0.1) < 1e-9)
        let band = try #require(LineGuideBand(around: [turned[0].quad], aspect: 1000.0 / 1400.0))
        #expect(abs(band.angle - .pi / 2) < 0.01)
    }

    @Test("The cells of a ruled table, whose text the paragraphs have, are not lines a second time")
    func aRuledTablesCellsAreNotDoubled() {
        // Three rows of two cells, each as large as the space between the rules. The text stands at the bottom of its cell; the second and third rows' was read as one line across both cells, and the third's ends before the middle of the second cell.
        func cell(_ text: String, row: Int, column: Int) -> VisionDocumentLayout.TableCell {
            .init(rowStart: row, rowEnd: row, columnStart: column, columnEnd: column, text: text,
                  box: NormalizedBox(x: 0.1 + Double(column) * 0.3, y: 0.5 + Double(row) * 0.06, width: 0.3, height: 0.06))
        }
        let lines: [VisionDocumentLayout.Line] = [
            .init(text: "Item", box: NormalizedBox(x: 0.12, y: 0.54, width: 0.08, height: 0.014)),
            .init(text: "Price", box: NormalizedBox(x: 0.42, y: 0.54, width: 0.08, height: 0.014)),
            .init(text: "A brush and a pail 4s.", box: NormalizedBox(x: 0.12, y: 0.6, width: 0.5, height: 0.014)),
            .init(text: "A bucket of whitewash 2s.", box: NormalizedBox(x: 0.12, y: 0.66, width: 0.34, height: 0.014))
        ]
        let layout = VisionDocumentLayout(
            imageWidth: 1000, imageHeight: 1400, transcript: "", title: nil,
            paragraphs: [.init(text: "", box: Self.box(0), lines: lines)],
            tables: [.init(box: NormalizedBox(x: 0.1, y: 0.5, width: 0.6, height: 0.18), rows: [
                [cell("Item", row: 0, column: 0), cell("Price", row: 0, column: 1)],
                [cell("A brush and a pail", row: 1, column: 0), cell("4s.", row: 1, column: 1)],
                [cell("A bucket of whitewash", row: 2, column: 0), cell("2s.", row: 2, column: 1)]
            ])],
            lists: [], languages: []
        )
        #expect(PageLineReader.lines(of: layout, turnedClockwise: 0).map(\.text) == ["Item", "Price", "A brush and a pail 4s.", "A bucket of whitewash 2s."])
    }

    @Test("A layout without corners wants a closer look only where the page was photographed at an angle")
    func aSlantedPageWithoutCornersWantsACloserLook() {
        func layout(lineHeight: Double, withCorners: Bool) -> VisionDocumentLayout {
            let lines = (0..<5).map { index -> VisionDocumentLayout.Line in
                let box = NormalizedBox(x: 0.1, y: 0.1 + Double(index) * 0.03, width: 0.8, height: lineHeight)
                return .init(text: "line \(index)", box: box, quad: withCorners ? NormalizedQuad(box) : nil)
            }
            return VisionDocumentLayout(imageWidth: 1000, imageHeight: 1400, transcript: "", title: nil, paragraphs: [.init(text: "", box: Self.box(0), lines: lines)], tables: [], lists: [], languages: [])
        }
        // Level: each box clear of the next.
        #expect(!PageLineReader.needsCloserLook(layout(lineHeight: 0.02, withCorners: false)))
        // Slanted: the box around each line reaches well into the next.
        #expect(PageLineReader.needsCloserLook(layout(lineHeight: 0.06, withCorners: false)))
        // With corners there is nothing a closer look would add.
        #expect(!PageLineReader.needsCloserLook(layout(lineHeight: 0.06, withCorners: true)))
    }

    @Test("The closer look takes a band's reading over the whole image's, and tells slanted lines apart by their corners")
    func theCloserLooksLinesAreTheBands() {
        func slanted(_ text: String, top: Double) -> VisionDocumentLayout.Line {
            // Climbing 0.04 over its length: the upright box around it is three line heights.
            let quad = NormalizedQuad(topLeft: CGPoint(x: 0.1, y: top + 0.04), topRight: CGPoint(x: 0.9, y: top), bottomRight: CGPoint(x: 0.9, y: top + 0.02), bottomLeft: CGPoint(x: 0.1, y: top + 0.06))
            return .init(text: text, box: quad.boundingBox, quad: quad)
        }
        func layout(_ lines: [VisionDocumentLayout.Line]) -> VisionDocumentLayout {
            VisionDocumentLayout(imageWidth: 1000, imageHeight: 1400, transcript: "", title: nil, paragraphs: [.init(text: "", box: Self.box(0), lines: lines)], tables: [], lists: [], languages: [])
        }
        // The whole image ran two lines together and garbled them; one band read both, and a third line the whole pass also has.
        let whole = layout([
            .init(text: "garbled twoIines", box: NormalizedBox(x: 0.1, y: 0.20, width: 0.8, height: 0.09)),
            slanted("a heading no band has", top: 0.6)
        ])
        // The band is the whole height here, so its coordinates are the page's.
        let band = layout([slanted("the first line", top: 0.20), slanted("the second line", top: 0.225)])
        let lines = VisionDocumentRecognizer.mergingLines(whole: whole, bands: [(region: NormalizedBox(x: 0, y: 0, width: 1, height: 1), layout: band)])
        #expect(lines.map(\.text) == ["the first line", "the second line", "a heading no band has"])
        // Neighbors on a slanted page: their boxes overlap by more than half, their corners don't.
        #expect(VisionDocumentRecognizer.overlapShare(lines[0].box, lines[1].box) > 0.5)
        #expect(!VisionDocumentRecognizer.isSameLine(lines[0], lines[1]))
        #expect(VisionDocumentRecognizer.isSameLine(lines[0], slanted("the first line again", top: 0.201)))

        // Seen by two bands in the part they share: once.
        let upper = NormalizedBox(x: 0, y: 0, width: 1, height: 0.5), lower = NormalizedBox(x: 0, y: 0.3, width: 1, height: 0.5)
        func level(_ text: String, y: Double) -> VisionDocumentLayout.Line { .init(text: text, box: NormalizedBox(x: 0.1, y: y, width: 0.8, height: 0.04)) }
        let twice = VisionDocumentRecognizer.mergingLines(
            whole: layout([]),
            bands: [(region: upper, layout: layout([level("shared", y: 0.8)])), (region: lower, layout: layout([level("shared", y: 0.2), level("below", y: 0.6)]))]
        )
        #expect(twice.map(\.text) == ["shared", "below"])
        #expect(abs(twice[1].box.y - 0.6) < 1e-9)
    }

    @Test("Real Vision: every line of a page turned by three degrees is read, with its slant", .timeLimit(.minutes(3)))
    func aSlantedPagesLinesAreAllRead() async throws {
        let text = Self.prose[0..<6].joined(separator: " ")
        let image = Self.drawnPage(text, turnedBy: 3)
        let lines = try await VisionDocumentRecognizer.recognizeLines(image)
        // Six lines of the page's measure, give or take the last.
        #expect(lines.count >= 5 && lines.count <= 7, "\(lines.map(\.text))")
        #expect(lines.allSatisfy { $0.quad != nil })
        let layout = PageLineLayout(lines: lines.map { PageLine(text: $0.text, quad: $0.corners) }, pictureSize: CGSize(width: image.width, height: image.height))
        let found = try #require(layout.index.locate(ReadingPosition(start: place("Spring was moving in the air above and in the earth be|low and around him, penetrating even his dark"), end: nil)))
        let band = try #require(layout.band(for: found.lines))
        // Drawn turned counterclockwise as the eye sees it: the lines climb to the right.
        #expect(band.angle < -0.03 && band.angle > -0.08, "\(band.angle)")
        // And the stored kind of reading keeps its corners too.
        let stored = try await VisionDocumentRecognizer.recognize(image)
        #expect(!stored.allLines.isEmpty && stored.allLines.allSatisfy { $0.quad != nil })
        #expect(VisionDocumentLayout.decode(stored.encoded()) == stored)
    }

    /// A white page with `text` set across it, turned about its middle.
    private static func drawnPage(_ text: String, turnedBy degrees: CGFloat) -> CGImage {
        let width = 1700, height = 2200
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.translateBy(x: CGFloat(width) / 2, y: CGFloat(height) / 2)
        context.rotate(by: degrees * .pi / 180)
        context.translateBy(x: -CGFloat(width) / 2, y: -CGFloat(height) / 2)
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Times New Roman" as CFString, 34, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.05, alpha: 1)
        ])
        let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(attributed), CFRange(location: 0, length: 0), CGPath(rect: CGRect(x: 200, y: 1200, width: 1300, height: 700), transform: nil), nil)
        CTFrameDraw(frame, context)
        return context.makeImage()!
    }

    // MARK: The editor's position

    @Test("The editor's position is the insertion point's paragraph on both sides of it, and the text further out")
    func theEditorsPositionIsItsParagraph() {
        let text = "First paragraph here.\nSecond one, which is longer.\nThird."
        let location = (text as NSString).range(of: "which").location
        let position = PageTextController.readingPosition(in: text, selection: NSRange(location: location, length: 0))
        #expect(position.end == nil)
        #expect(position.start.before == "Second one, ")
        #expect(position.start.after.hasPrefix("which is longer."))
        #expect(position.start.widerBefore == "First paragraph here.\nSecond one, ")
        #expect(position.start.widerAfter.hasSuffix("Third."))
        #expect(abs(position.start.fraction - Double(location) / Double((text as NSString).length)) < 1e-9)
        #expect(position.evidenceLength == "Secondonewhichislonger".count)
    }

    @Test("A selection's two ends are where its first and last words are, not the line break a triple click takes along")
    func aSelectionEndsWithItsLastWord() throws {
        let text = "First paragraph here.\nSecond one, which is longer.\nThird."
        // The second paragraph with its line break, as a triple click selects it.
        let paragraph = (text as NSString).range(of: "Second one, which is longer.\n")
        let position = PageTextController.readingPosition(in: text, selection: paragraph)
        #expect(position.start.before.isEmpty)
        #expect(position.start.after.hasPrefix("Second one"))
        let end = try #require(position.end)
        #expect(end.before == "Second one, which is longer.")
        #expect(end.after == "\n")
        // Out of range, as a selection is for a moment when text is replaced under it: clamped.
        #expect(PageTextController.readingPosition(in: "abc", selection: NSRange(location: 10, length: 5)).start.before == "abc")
    }

    @Test("A controller without a view is at the top of its text until told otherwise, and says when that changes")
    func aControllerWithoutAViewReportsItsPosition() throws {
        let document = Fixtures.makeProject(texts: ["one two three\nfour five six"], in: container.mainContext)
        let controller = PageTextController(page: try #require(Fixtures.sortedPages(of: document).first))
        #expect(controller.readingPosition().start.before.isEmpty)
        var changes: [Bool] = []
        controller.onReadingPositionChanged = { changes.append($0) }
        controller.select(NSRange(location: 18, length: 0))
        #expect(changes == [false])
        #expect(controller.readingPosition().start.before == "four")
        // An edit made through the controller counts as editing.
        controller.performEdit(actionName: "Test") { $0.replaceCharacters(in: NSRange(location: 0, length: 3), with: "ONE") }
        #expect(changes == [false, true])
    }

    // MARK: Scrolling into view

    @Test("What is in view isn't moved; what isn't comes to rest a little above the middle, and no further than whole")
    func revealingMovesOnlyWhatIsOutOfView() {
        let visible: ClosedRange<CGFloat> = 100...500
        #expect(ViewerReveal.shift(of: 200...220, into: visible, resting: 0.4) == 0)
        #expect(ViewerReveal.shift(of: 100...120, into: visible, resting: 0.4) == 0)
        // Below: its middle to 40 % of the way down (260).
        #expect(ViewerReveal.shift(of: 600...620, into: visible, resting: 0.4) == 350)
        // Above: likewise, scrolling the other way.
        #expect(ViewerReveal.shift(of: 20...40, into: visible, resting: 0.4) == -230)
        // Tall enough that resting there would push its beginning out: only as far as it is whole.
        #expect(ViewerReveal.shift(of: 490...850, into: visible, resting: 0.4) == 390)
        // Longer than there is room: from its beginning.
        #expect(ViewerReveal.shift(of: 300...900, into: visible, resting: 0.4) == 200)
    }

    // MARK: The session

    /// A project of the drawn sample page, with the page's own text as its text (and one more page, of other text).
    private func makeSamplePage() throws -> (page: Page, picture: ProcessedPageImage) {
        let image = ArtworkCaptureSamples.page()
        let document = Fixtures.makeScannedProject(imageData: Fixtures.jpegData(image), text: ArtworkCaptureSamples.text, extraPages: ["another page"], in: container.mainContext)
        let page = try #require(Fixtures.sortedPages(of: document).first)
        return (page, ProcessedPageImage(cgImage: image, contentID: .init(pageID: page.persistentModelID, rotation: 0, crop: nil)))
    }

    /// A session over the sample page whose lines have been read (the page has no stored layout: real Vision, the closer look).
    private func makeSession(at location: Int = 0, length: Int = 0) async throws -> (session: LineGuideSession, controller: PageTextController, picture: ProcessedPageImage) {
        let (page, picture) = try makeSamplePage()
        let controller = PageTextController(page: page)
        controller.select(NSRange(location: location, length: length))
        let session = LineGuideSession(page: page, controller: controller)
        session.prepare(for: picture)
        await waitUntil { session.layout?.isEmpty == false }
        try #require(session.layout?.isEmpty == false, "Vision read no lines on the sample page")
        return (session, controller, picture)
    }

    /// Where a paragraph of the sample page begins in its text.
    private func start(ofParagraph index: Int) -> Int {
        ArtworkCaptureSamples.location(ofParagraph: index)
    }

    /// The band's upright bounds on the picture.
    private func bounds(_ session: LineGuideSession) -> CGRect? {
        session.isGuideVisible ? session.guide.map { $0.band.normalizedBounds(aspect: $0.aspect) } : nil
    }

    private func location(_ x: CGFloat, _ y: CGFloat) -> ViewerPointerLocation {
        ViewerPointerLocation(point: CGPoint(x: x, y: y), pictureSize: CGSize(width: 500, height: 650))
    }

    /// A layout as Vision stores it, a line to an entry (`box`) from `first` down — level and without corners, or climbing by `rise` over its length.
    private func storedLayout(_ texts: [String], first: Int = 0, rise: Double = 0) -> VisionDocumentLayout {
        let lines = texts.enumerated().map { index, text -> VisionDocumentLayout.Line in
            let box = Self.box(index + first)
            guard rise > 0 else { return .init(text: text, box: box) }
            let quad = NormalizedQuad(topLeft: CGPoint(x: box.minX, y: box.minY + rise), topRight: CGPoint(x: box.maxX, y: box.minY), bottomRight: CGPoint(x: box.maxX, y: box.maxY), bottomLeft: CGPoint(x: box.minX, y: box.maxY + rise))
            return .init(text: text, box: quad.boundingBox, quad: quad)
        }
        return VisionDocumentLayout(imageWidth: 1000, imageHeight: 1300, transcript: "", title: nil, paragraphs: [.init(text: "", box: Self.box(first), lines: lines)], tables: [], lists: [], languages: [])
    }

    /// A page of the first four lines of prose, as one paragraph, with a picture that has nothing on it: its lines can only come from a stored layout.
    private func makeStoredPage(_ layout: VisionDocumentLayout?) throws -> (page: Page, picture: ProcessedPageImage) {
        let document = Fixtures.makeProject(texts: [Self.prose[0..<4].joined(separator: " ")], in: container.mainContext)
        let page = try #require(Fixtures.sortedPages(of: document).first)
        page.visionLayoutData = layout?.encoded()
        let context = try #require(CGContext(data: nil, width: 100, height: 130, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        return (page, ProcessedPageImage(cgImage: image, contentID: .init(pageID: page.persistentModelID, rotation: 0, crop: nil)))
    }

    /// A place well into one of the four lines, in that page's text.
    private func place(inLine line: Int) -> NSRange {
        NSRange(location: Self.prose[0..<line].reduce(0) { $0 + $1.utf16.count + 1 } + 20, length: 0)
    }

    @Test("A page that is read while it is on screen has its lines from then on")
    func aPageReadOnScreenGetsItsLines() async throws {
        let (page, picture) = try makeStoredPage(nil)
        page.recognitionState = .pending
        let session = LineGuideSession(page: page, controller: nil)
        session.prepare(for: picture)
        #expect(session.layout?.isEmpty == true)

        // The import stores the layout, then the text; the editor is what the session is told of.
        page.visionLayoutData = storedLayout(Array(Self.prose[0..<4])).encoded()
        page.recognitionState = .recognized
        let controller = PageTextController(page: page)
        session.follow(page, controller: controller)
        #expect(session.layout?.lines.count == 4)
        await waitUntil { session.isGuideVisible }
        #expect(session.guide?.lines == 0...0)
        withExtendedLifetime(controller) {}
    }

    @Test("Without a band there is still a place for the Line Guide on the page, and it can be put on a line from there")
    func theGuideCanBeReachedWithoutABand() async throws {
        // Nothing of the page's text is in the layout: the editor is nowhere on the page.
        let (page, picture) = try makeStoredPage(storedLayout(["Something else altogether", "and one line more"]))
        let controller = PageTextController(page: page)
        let session = LineGuideSession(page: page, controller: controller)
        #expect(session.firstLineBounds == nil)
        session.prepare(for: picture)
        #expect(!session.isGuideVisible)
        let place = try #require(session.firstLineBounds)
        #expect(place.contains(CGPoint(x: Self.box(0).midX, y: Self.box(0).midY)))

        session.step(by: 1)
        #expect(session.isGuideVisible)
        #expect(session.guide?.lines == 0...0)
        #expect(bounds(session) == place)

        // Another page's lines are not this one's.
        let (other, _) = try makeStoredPage(nil)
        session.follow(other, controller: nil)
        #expect(session.firstLineBounds == nil)
        withExtendedLifetime(controller) {}
    }

    @Test("The band takes the shape its line has in a new layout, also when the line's number is the same")
    func theBandIsReshapedByANewLayout() async throws {
        let texts = Array(Self.prose[0..<4])
        let (page, picture) = try makeStoredPage(storedLayout(texts))
        let first = PageTextController(page: page)
        let session = LineGuideSession(page: page, controller: first)
        session.prepare(for: picture)
        await waitUntil { session.isGuideVisible }
        #expect(session.guide?.band.angle == 0)
        let reveals = session.revealRequest

        page.visionLayoutData = storedLayout(texts, rise: 0.03).encoded()
        let second = PageTextController(page: page)
        session.follow(page, controller: second)
        await waitUntil { (session.guide?.band.angle ?? 0) < 0 }
        #expect((session.guide?.band.angle ?? 0) < 0)
        #expect(session.guide?.lines == 0...0)
        // It is where it was: nothing to scroll to.
        #expect(session.revealRequest == reveals)
        withExtendedLifetime((first, second)) {}
    }

    @Test("The band is highlighted where the pointer is, not where the band was when the pointer came")
    func theHighlightStaysWithThePointer() async throws {
        let (page, picture) = try makeStoredPage(storedLayout(Array(Self.prose[0..<4])))
        let controller = PageTextController(page: page)
        let session = LineGuideSession(page: page, controller: controller)
        session.prepare(for: picture)
        await waitUntil { session.isGuideVisible }
        let band = try #require(bounds(session))
        session.pointerMoved(to: location(band.midX, band.midY))
        #expect(session.isHighlighted)

        // The insertion point goes three lines down, the pointer rests.
        controller.select(place(inLine: 3))
        await waitUntil { session.guide?.lines == 3...3 }
        #expect(session.guide?.lines == 3...3)
        #expect(!session.isHighlighted)

        // And back under it. On a touch screen where a pointer was last says nothing about where it is.
        controller.select(place(inLine: 0))
        await waitUntil { session.guide?.lines == 0...0 }
        #expect(session.guide?.lines == 0...0)
        #if os(macOS)
        #expect(session.isHighlighted)
        #else
        #expect(!session.isHighlighted)
        #endif
    }

    @Test("“Move Line Guide Here” goes to the line the menu was opened on, though the lines have been numbered anew since")
    func movingHereIsToThePlaceNotTheNumber() async throws {
        let texts = Array(Self.prose[0..<4])
        let (page, picture) = try makeStoredPage(storedLayout(texts, first: 1))
        let first = PageTextController(page: page)
        let session = LineGuideSession(page: page, controller: first)
        session.prepare(for: picture)
        await waitUntil { session.isGuideVisible }
        let third = Self.box(3)
        let item = try #require(session.pointerMenuItems(at: location(third.midX, third.midY)).first)
        #expect(item.title == String(localized: "Move Line Guide Here"))

        // Another reading of the page finds a line above the first.
        page.visionLayoutData = storedLayout(["A Running Head"] + texts).encoded()
        let second = PageTextController(page: page)
        session.follow(page, controller: second)
        try #require(session.layout?.lines.count == 5)
        item.action()
        #expect(session.guide?.text == texts[2])
        withExtendedLifetime((first, second)) {}
    }

    @Test("A page deleted while the editor's place is being looked up is left alone")
    func aDeletedPageIsNotLookedAt() async throws {
        // None of the page's text is in the layout, which is when the page itself is asked whether a closer look is worth it.
        let (page, picture) = try makeStoredPage(storedLayout(["Something else altogether"]))
        let controller = PageTextController(page: page)
        controller.select(place(inLine: 1))
        let session = LineGuideSession(page: page, controller: controller)
        session.prepare(for: picture)
        container.mainContext.delete(page)
        try container.mainContext.save()
        // Reading a deleted page stops the app, and the test with it.
        try await Task.sleep(for: .milliseconds(400))
        #expect(!session.isGuideVisible)
        withExtendedLifetime(controller) {}
    }

    @Test("A picture whose lines have been forgotten may be looked at again")
    func forgottenPicturesAreLookedAtAgain() {
        func id(_ number: Int) -> ProcessedPageImage.ContentID { .init(pageID: nil, rotation: number, crop: nil) }
        var looks = LineGuideSession.CloserLooks()
        // One picture more than there is room for.
        for number in 0...LineGuideSession.CloserLooks.capacity {
            looks.beginLooking(at: id(number))
            looks.remember([Self.proseLines[0]], for: id(number))
        }
        #expect(looks.lines(for: id(0)) == nil)
        #expect(!looks.hasLooked(at: id(0)))
        // The others are still there, and not to be read twice.
        #expect(looks.lines(for: id(1)) != nil && looks.hasLooked(at: id(1)))
        #expect(looks.lines(for: id(LineGuideSession.CloserLooks.capacity)) != nil)
        // One that nothing was found on isn't tried over and over.
        looks.beginLooking(at: id(-1))
        #expect(looks.lines(for: id(-1)) == nil && looks.hasLooked(at: id(-1)))
    }

    @Test("Real Vision: the band is on the line the editor is at — the page's first, then one in the narrow column", .timeLimit(.minutes(3)))
    func theBandIsOnTheEditorsLine() async throws {
        let (session, controller, _) = try await makeSession()
        await waitUntil { session.isGuideVisible }
        // The first paragraph is set from 0.08 down, across the page.
        let first = try #require(bounds(session))
        #expect(first.minY > 0.06 && first.maxY < 0.12, "\(first)")
        #expect(first.width > 0.7)
        #expect(session.status == nil)
        #expect(session.revealRequest > 0)

        // Well into the third paragraph, which is the narrow column beside the diagram (x 0.58…0.88, y from 0.68).
        controller.select(NSRange(location: start(ofParagraph: 2) + 90, length: 0))
        await waitUntil { (bounds(session)?.minY ?? 0) > 0.5 }
        let inColumn = try #require(bounds(session))
        #expect(inColumn.minX > 0.54 && inColumn.maxX < 0.92, "\(inColumn)")
        #expect(inColumn.minY > 0.66 && inColumn.maxY < 0.9, "\(inColumn)")
        // As long as a line of the column, not of the page.
        #expect(inColumn.width < 0.36)
    }

    @Test("Real Vision: a selection is banded over the lines it covers", .timeLimit(.minutes(3)))
    func aSelectionIsBandedOverItsLines() async throws {
        // From 40 characters into the second paragraph (set from 0.55 down), 260 characters on: three or four lines of it.
        // (The session only follows its editor; the review view is what keeps one. Here the test does.)
        let (session, controller, _) = try await makeSession(at: start(ofParagraph: 1) + 40, length: 260)
        await waitUntil { session.isGuideVisible }
        let band = try #require(bounds(session))
        #expect(band.minY > 0.53 && band.maxY < 0.68, "\(band)")
        #expect((session.guide?.lines.count ?? 0) >= 3)
        #expect(band.height > 0.04)
        withExtendedLifetime(controller) {}
    }

    @Test("Real Vision: text the page doesn't have takes the band away — after a moment while it is being typed, at once when it is gone to", .timeLimit(.minutes(3)))
    func textThatIsNotOnThePageHasNoBand() async throws {
        let (session, controller, _) = try await makeSession()
        await waitUntil { session.isGuideVisible }
        #expect(session.isGuideVisible)

        // A paragraph of the writer's own, put in front of the page's text. The insertion point is left at the top, in it.
        let added = "Here is a remark of my own that no page of this book has printed anywhere.\n"
        controller.performEdit(actionName: "Test") { $0.insert(NSAttributedString(string: added), at: 0) }
        // Typed: the band doesn't go the moment it stops fitting…
        try await Task.sleep(for: LineGuideSession.settleDelay + .milliseconds(150))
        #expect(session.isGuideVisible)
        // …but it goes.
        await waitUntil { !session.isGuideVisible }
        #expect(!session.isGuideVisible)

        // Back into the page's own text, by moving the insertion point: there again, without the wait.
        controller.select(NSRange(location: (added as NSString).length + 30, length: 0))
        await waitUntil { session.isGuideVisible }
        #expect(session.isGuideVisible)
        let band = try #require(bounds(session))
        #expect(band.minY > 0.06 && band.maxY < 0.12, "\(band)")
    }

    @Test("Real Vision: moved by hand, the band stays where it was put until Auto is back", .timeLimit(.minutes(3)))
    func movedByHandTheBandStaysPut() async throws {
        let (session, controller, _) = try await makeSession()
        await waitUntil { session.isGuideVisible }
        let first = try #require(bounds(session))
        let onBand = location(first.midX, first.midY)

        // The band's own menu: Auto, checked. Elsewhere on a line: the way to put the band there.
        let menu = session.pointerMenuItems(at: onBand)
        #expect(menu.map(\.title) == [String(localized: "Auto")])
        #expect(menu.first?.isOn == true)
        #expect(session.pointerMenuItems(at: location(0.7, 0.75)).map(\.title) == [String(localized: "Move Line Guide Here")])
        // Off the text altogether — in the middle of the photograph — nothing.
        #expect(session.pointerMenuItems(at: location(0.5, 0.41)).isEmpty)
        // Nothing of the viewer's stands back.
        #expect(session.pointerClaims.isEmpty)

        // A drag from the band to the narrow column. On a touch screen that drag is the band's; one from bare page scrolls.
        #expect(session.pointerDragReplacesScrolling(at: onBand))
        #expect(!session.pointerDragReplacesScrolling(at: location(0.5, 0.41)))
        session.pointerDragBegan(at: onBand)
        #expect(!session.isAutomatic)
        #expect(session.isHighlighted)
        session.pointerDragMoved(to: location(0.7, 0.75))
        session.pointerDragEnded()
        let moved = try #require(bounds(session))
        #expect(moved.minX > 0.54 && moved.minY > 0.66, "\(moved)")

        // The editor goes elsewhere: the band doesn't.
        controller.select(NSRange(location: start(ofParagraph: 1) + 60, length: 0))
        try await Task.sleep(for: .milliseconds(500))
        #expect(bounds(session) == moved)
        #expect(session.pointerMenuItems(at: location(moved.midX, moved.midY)).first?.isOn == false)

        // VoiceOver's swipe: the next line down.
        session.step(by: 1)
        let stepped = try #require(bounds(session))
        #expect(stepped.minY > moved.minY)

        // Auto again: to where the editor is, in the second paragraph (set from 0.55 down).
        session.pointerMenuItems(at: location(stepped.midX, stepped.midY)).first?.action()
        #expect(session.isAutomatic)
        await waitUntil { (bounds(session)?.maxY ?? 1) < 0.68 }
        let back = try #require(bounds(session))
        #expect(back.minY > 0.53 && back.maxY < 0.68, "\(back)")
    }

    @Test("Real Vision: on another page the band goes with the page before, and a drag that began nowhere moves nothing", .timeLimit(.minutes(3)))
    func theBandIsItsPagesOnly() async throws {
        let (session, controller, picture) = try await makeSession()
        await waitUntil { session.isGuideVisible }
        try #require(session.isGuideVisible)
        // A drag from bare page is not the band's.
        session.pointerDragBegan(at: location(0.5, 0.41))
        session.pointerDragMoved(to: location(0.7, 0.75))
        session.pointerDragEnded()
        #expect(session.isAutomatic)

        // The next page comes on screen: its picture isn't there yet, and the band was the other page's.
        let pages = Fixtures.sortedPages(of: try #require(session.page.document))
        session.follow(pages[1], controller: PageTextController(page: pages[1]))
        #expect(!session.isGuideVisible)
        #expect(session.layout == nil)
        // The picture of the page before, still up for a moment, changes nothing.
        session.prepare(for: picture)
        #expect(session.layout == nil)
        #expect(session.staysAcrossPages)
        withExtendedLifetime(controller) {}
    }

    @Test("Real Vision: without an editor there is nothing to follow, and so no band — until one is put there by hand", .timeLimit(.minutes(3)))
    func withoutAnEditorThereIsNoBandToFollow() async throws {
        let (page, picture) = try makeSamplePage()
        // A page that is waiting to be read has no editor.
        let session = LineGuideSession(page: page, controller: nil)
        session.prepare(for: picture)
        await waitUntil { session.layout?.isEmpty == false }
        try await Task.sleep(for: .milliseconds(300))
        #expect(!session.isGuideVisible)
        // The page's context menu offers to put it on a line all the same.
        let item = try #require(session.pointerMenuItems(at: location(0.5, 0.56)).first)
        #expect(item.title == String(localized: "Move Line Guide Here"))
        item.action()
        #expect(session.isGuideVisible)
        #expect(!session.isAutomatic)
        let band = try #require(bounds(session))
        #expect(band.minY > 0.53 && band.maxY < 0.59, "\(band)")
    }
}
