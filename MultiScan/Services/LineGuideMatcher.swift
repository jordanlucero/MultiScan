//
//  LineGuideMatcher.swift
//  MultiScan
//
//  Which line of the page is the editor at? The Line Guide's question, answered here with nothing but text: the page's lines as Vision read them (`PageLine`), and the words around the insertion point or the ends of the selection (`ReadingPosition`).
//
//  ## Why it has to be loose
//  The two texts are rarely the same. The editor's may have been written by a model that read the page better than Vision did; it has been corrected by hand; it runs a paragraph together where the page breaks it over six lines, and puts "inter-" and "national" back into one word. So nothing is compared word by word:
//  - both sides are **folded** to their letters and digits (`LineGuideText.folded`) — no spaces, no punctuation, no hyphens, no accents, one case — which makes the page one long run of characters with a line known for each;
//  - the characters before the insertion point are looked for as the end of a stretch of that run, and the ones after it as the beginning of one, each by **edit distance** (`endCosts` / `startCosts`, Sellers' algorithm: the pattern against every stretch of the text at once). The place where the two meet at the least total cost is where the editor is; up to about a third of the characters may be wrong.
//
//  ## Why it must not be too loose
//  Typing text that is not on the page is ordinary, and the guide is to go away then — not to wander off to the nearest line that shares a few words. So:
//  - **only the paragraph the insertion point is in counts** as evidence. A sentence typed between two paragraphs of the page has neighbours that are on it, and is not on it itself.
//  - where one side of the insertion point is new and the other is the page's (a word being put into a line), the side that is the page's is enough on its own — but it has to be long and nearly exact.
//  - a short paragraph (a heading, a page number, a table's cell) is only ever a whole line of the page, or the whole-word beginning or end of one: "the" is in every other line.
//
//  ## Telling repeated lines apart
//  A refrain, a table of "Yes" and "No", a running head: several places fit equally well. The text further out — the paragraphs before and after, which were not evidence — then decides between them (`ReadingPosition.Place.widerBefore` / `widerAfter`), and after that how far into the text the place is.
//
//  Pure and `nonisolated`; tested in `LineGuideTests`. About 100 characters of context against a page of a few thousand is a few hundred thousand steps — well under a millisecond in a release build — so this runs on the main actor as the insertion point moves.
//

import Foundation
import CoreGraphics

// MARK: - What is compared

/// A line of text on the page as it is displayed: what Vision read there, and its four corners (normalized, upper-left origin).
nonisolated struct PageLine: Equatable, Sendable {
    var text: String
    var quad: NormalizedQuad
}

/// Where the editor is: the insertion point, or the two ends of the selection — each with the text around it.
nonisolated struct ReadingPosition: Equatable, Sendable {
    /// A place between two characters of the editor's text.
    struct Place: Equatable, Sendable {
        /// The paragraph the place is in, up to it and from it on. What the place is found by.
        var before: String
        var after: String
        /// The text before and after the place across paragraphs (it includes `before` and `after`). Only ever used to choose between places on the page that fit `before` and `after` equally well.
        var widerBefore: String
        var widerAfter: String
        /// How far into the whole text the place is, 0…1.
        var fraction: Double

        init(before: String, after: String, widerBefore: String? = nil, widerAfter: String? = nil, fraction: Double = 0) {
            self.before = before
            self.after = after
            self.widerBefore = widerBefore ?? before
            self.widerAfter = widerAfter ?? after
            self.fraction = fraction
        }
    }

    /// The insertion point — or where the selection begins.
    var start: Place
    /// Where the selection ends. `nil`: nothing is selected.
    var end: Place?

    /// The letters and digits there are to go by, both sides of the place together.
    var evidenceLength: Int {
        LineGuideText.folded(start.before).units.count + LineGuideText.folded(start.after).units.count
    }
}

/// What the matcher found: the lines the position is on, and where along the first of them.
nonisolated struct LineGuideMatch: Equatable, Sendable {
    /// One line for an insertion point; for a selection, the first through the last it covers.
    var lines: ClosedRange<Int>
    /// How far along the first line the place is, 0 at its beginning to 1 at its end.
    var progress: Double
}

// MARK: - Folding

/// Text reduced to what two readings of the same line have in common.
nonisolated enum LineGuideText {
    struct Folded: Equatable, Sendable {
        /// Letters and digits only, in one case, without accents — as UTF-16 units.
        var units: [UInt16] = []
        /// For each unit, whether a word begins with it.
        var wordStarts: [Bool] = []
    }

    static func folded(_ text: some StringProtocol) -> Folded {
        var result = Folded()
        result.units.reserveCapacity(text.utf8.count)
        result.wordStarts.reserveCapacity(text.utf8.count)
        var atWordStart = true
        var foldings: [UInt32: [UInt16]] = [:]

        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value < 128 {
                var unit = UInt16(value)
                if unit >= 65, unit <= 90 { unit += 32 }
                if (unit >= 97 && unit <= 122) || (unit >= 48 && unit <= 57) {
                    result.units.append(unit)
                    result.wordStarts.append(atWordStart)
                    atWordStart = false
                } else if unit != 39, unit != 45 {
                    // Anything but a letter, a digit, an apostrophe or a hyphen ends the word ("it's" and "well-known" are one each, and so is a word broken over two lines).
                    atWordStart = true
                }
                continue
            }
            // Typographic apostrophes and hyphens, and the soft hyphen: inside a word, like their plain forms.
            if value == 0x2019 || value == 0x2010 || value == 0x2011 || value == 0x00AD { continue }
            let properties = scalar.properties
            guard properties.isAlphabetic || properties.numericType != nil else {
                // A combining accent belongs to its letter; everything else is between words.
                if properties.generalCategory != .nonspacingMark { atWordStart = true }
                continue
            }
            let units: [UInt16]
            if let known = foldings[value] {
                units = known
            } else {
                // Ligatures and wide forms to their plain letters, then one case and no accents.
                let plain = String(scalar).precomposedStringWithCompatibilityMapping
                    .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
                units = Array(plain.utf16)
                foldings[value] = units
            }
            for unit in units {
                result.units.append(unit)
                result.wordStarts.append(atWordStart)
                atWordStart = false
            }
        }
        return result
    }

    // MARK: Approximate matching

    /// For every place `end` in `text` (0…count), the fewest edits — a character changed, dropped or put in — that turn `pattern` into some stretch of `text` ending there. (Sellers' algorithm: edit distance with a free start.)
    static func endCosts(of pattern: [UInt16], in text: [UInt16]) -> [Int32] {
        let length = pattern.count
        guard length > 0 else { return [Int32](repeating: 0, count: text.count + 1) }
        var result = [Int32](repeating: Int32(length), count: text.count + 1)
        // One column of the table at a time: `column[i]` is the cost of the first `i` characters of the pattern.
        var column = (0...length).map(Int32.init)
        pattern.withUnsafeBufferPointer { pattern in
            text.withUnsafeBufferPointer { text in
                column.withUnsafeMutableBufferPointer { column in
                    result.withUnsafeMutableBufferPointer { result in
                        for position in 0..<text.count {
                            let character = text[position]
                            var diagonal = column[0]   // the row above, one column back
                            column[0] = 0              // a stretch may begin anywhere
                            for row in 1...length {
                                let above = column[row]
                                let changed = diagonal + (pattern[row - 1] == character ? 0 : 1)
                                column[row] = min(changed, min(above, column[row - 1]) + 1)
                                diagonal = above
                            }
                            result[position + 1] = column[length]
                        }
                    }
                }
            }
        }
        return result
    }

    /// For every place `start` in a text (0…count), the fewest edits that turn `pattern` into some stretch of the text beginning there. The text is given last character first: looking for a beginning is looking for an end from the other side.
    static func startCosts(of pattern: [UInt16], inReversed reversedText: [UInt16]) -> [Int32] {
        Array(endCosts(of: pattern.reversed(), in: reversedText).reversed())
    }

    /// The edits between two whole strings, given up on (`nil`) once they pass `limit`.
    static func editDistance(_ a: ArraySlice<UInt16>, _ b: ArraySlice<UInt16>, limit: Int) -> Int? {
        guard abs(a.count - b.count) <= limit else { return nil }
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var row = Array(0...b.count)
        for character in a {
            var diagonal = row[0]
            row[0] += 1
            var least = row[0]
            for (column, other) in b.enumerated() {
                let above = row[column + 1]
                row[column + 1] = min(diagonal + (character == other ? 0 : 1), min(above, row[column]) + 1)
                diagonal = above
                least = min(least, row[column + 1])
            }
            if least > limit { return nil }
        }
        return row[b.count] <= limit ? row[b.count] : nil
    }
}

// MARK: - The page, ready to be searched

/// A page's lines as one run of folded characters, each knowing its line. Made once per page (and again when the page has been looked at more closely); asked every time the editor's position changes.
nonisolated struct PageLineIndex: Sendable {
    /// Every line's letters and digits, end to end, in the lines' order.
    private let units: [UInt16]
    /// The same, last character first — what looking for the beginning of a stretch is done on.
    private let reversedUnits: [UInt16]
    private let wordStarts: [Bool]
    /// Where each line's characters are in `units`. Empty for a line without letters or digits.
    private let ranges: [Range<Int>]
    /// The line of each unit.
    private let lineOfUnit: [Int32]

    init(lines: [PageLine]) {
        var units: [UInt16] = []
        var wordStarts: [Bool] = []
        var ranges: [Range<Int>] = []
        var lineOfUnit: [Int32] = []
        for (index, line) in lines.enumerated() {
            var folded = LineGuideText.folded(line.text)
            // A line begins a word, unless the one before it ended in a hyphen: "inter-" / "national" is one word across two lines.
            if !folded.wordStarts.isEmpty {
                let continuesWord = index > 0 && lines[index - 1].text.trimmingCharacters(in: .whitespaces).hasSuffix("-")
                folded.wordStarts[0] = !continuesWord
            }
            ranges.append(units.count..<(units.count + folded.units.count))
            units += folded.units
            wordStarts += folded.wordStarts
            lineOfUnit += [Int32](repeating: Int32(index), count: folded.units.count)
        }
        self.units = units
        self.reversedUnits = units.reversed()
        self.wordStarts = wordStarts
        self.ranges = ranges
        self.lineOfUnit = lineOfUnit
    }

    var isEmpty: Bool { units.isEmpty }

    // MARK: Limits

    /// How much text is looked at on each side of a place.
    static let contextLength = 48
    /// How much further out, for telling repeated lines apart.
    static let widerContextLength = 160
    /// Below this many characters a paragraph is matched as whole words against whole lines, not as a stretch of characters.
    static let shortLimit = 12
    /// One side alone (the other being new text) has to be at least this long.
    static let loneSideMinimum = 16

    /// The edits allowed between `length` characters of the editor's text and the page: generous for a good stretch of text, where chance can't produce a match, and tight for little.
    static func allowedEdits(for length: Int) -> Int {
        if length >= 32 { return length * 3 / 10 }
        if length >= 16 { return length / 4 }
        return length / 6
    }

    /// One side on its own is held to more: it is half the evidence.
    static func allowedEditsForLoneSide(_ length: Int) -> Int {
        length / 5
    }

    // MARK: Finding

    /// The line — for a selection, the lines — the position is at. `nil`: what the editor is at isn't on the page.
    func locate(_ position: ReadingPosition) -> LineGuideMatch? {
        guard !isEmpty else { return nil }
        let start = unit(of: position.start, leaning: position.end == nil || Self.beginsWithWhatEndsAWord(position.start) ? .toItsWord : .forward)
        guard let end = position.end else {
            return start.map { LineGuideMatch(lines: $0.line...$0.line, progress: $0.progress) }
        }
        let last = unit(of: end, leaning: .backward)
        switch (start, last) {
        case let (start?, last?) where last.line >= start.line:
            return LineGuideMatch(lines: start.line...last.line, progress: start.progress)
        case let (start?, _):
            return LineGuideMatch(lines: start.line...start.line, progress: start.progress)
        case let (nil, last?):
            return LineGuideMatch(lines: last.line...last.line, progress: last.progress)
        case (nil, nil):
            return nil
        }
    }

    /// Which of the two characters a place lies between says what line it is on, where a line of the page ends there.
    private enum Leaning {
        /// The one whose word it is at (`endsWhatIsBefore`): an insertion point, and the beginning of a selection whose first character is the punctuation after a word (`beginsWithWhatEndsAWord`).
        case toItsWord
        /// The character after it, which is the first one selected: the beginning of a selection.
        case forward
        /// The character before it: the end of a selection.
        case backward
    }

    private struct Found {
        var line: Int
        var progress: Double
    }

    private func unit(of place: ReadingPosition.Place, leaning: Leaning) -> Found? {
        let before = LineGuideText.folded(place.before)
        let after = LineGuideText.folded(place.after)
        let left = Array(before.units.suffix(Self.contextLength))
        let right = Array(after.units.prefix(Self.contextLength))
        let length = left.count + right.count
        guard length >= 2 else { return nil }

        let boundary: Int?
        if before.units.count + after.units.count < Self.shortLimit {
            boundary = shortBoundary(left: left, right: right, place: place)
        } else {
            boundary = longBoundary(left: left, right: right, place: place)
        }
        guard let boundary else { return nil }

        // The place is between `units[boundary - 1]` and `units[boundary]`. They are usually on one line; where a line ends between them, the place goes with the side it leans to.
        let preferBefore: Bool
        if left.isEmpty { preferBefore = false }
        else if right.isEmpty { preferBefore = true }
        else {
            switch leaning {
            case .toItsWord: preferBefore = Self.endsWhatIsBefore(place)
            case .forward: preferBefore = false
            case .backward: preferBefore = true
            }
        }
        let index = preferBefore ? max(boundary - 1, 0) : min(boundary, units.count - 1)
        let line = Int(lineOfUnit[index])
        let range = ranges[line]
        let progress = range.isEmpty ? 0 : Double(boundary - range.lowerBound) / Double(range.count)
        return Found(line: line, progress: min(max(progress, 0), 1))
    }

    /// Whether an insertion point goes with the text before it: right after a word — its closing punctuation, or a dash that follows it, included — it is at the end of that word's line, not at the start of the next. After a space it isn't, nor after what only opens the word that follows: a quotation mark, a bracket, the dash a line of dialogue begins with.
    private static func endsWhatIsBefore(_ place: ReadingPosition.Place) -> Bool {
        let before = place.before.unicodeScalars
        guard let last = before.last, !last.properties.isWhitespace else { return false }
        // With a space after it, whatever is before the place ends there.
        guard let next = place.after.unicodeScalars.first, !next.properties.isWhitespace else { return true }
        if opensAWord(last, after: before.dropLast(), before: next) { return false }
        // A plain " opens and closes alike: it closes when there is a word before it.
        return before.reversed().prefix { !$0.properties.isWhitespace }.contains(where: isLetterOrDigit)
    }

    /// Whether the first character of a selection that begins at `place` belongs to the word before it: a period, a hyphen, a closing quotation mark. Those have no letter of their own to be found by, and the next one may be on the next line.
    private static func beginsWithWhatEndsAWord(_ place: ReadingPosition.Place) -> Bool {
        let after = place.after.unicodeScalars
        guard let first = after.first else { return false }
        return !isLetterOrDigit(first) && !opensAWord(first, after: place.before.unicodeScalars[...], before: after.dropFirst().first)
    }

    /// Whether a mark is one that opens the word after it: a bracket or an opening quotation mark. “ and « open in some languages and close in others (German „…“, Danish »…«); they close where there is text right before them and none right after.
    private static func opensAWord(_ mark: Unicode.Scalar, after before: Substring.UnicodeScalarView, before next: Unicode.Scalar?) -> Bool {
        switch mark.properties.generalCategory {
        case .openPunctuation:
            return true
        case .initialPunctuation:
            if let next, isLetterOrDigit(next) { return true }
            // Past another such mark: the end of a quotation within a quotation.
            guard let previous = before.last(where: { $0.properties.generalCategory != .initialPunctuation }) else { return true }
            switch previous.properties.generalCategory {
            case .closePunctuation, .finalPunctuation, .otherPunctuation: return false
            default: return !isLetterOrDigit(previous)
            }
        default:
            return false
        }
    }

    private static func isLetterOrDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isAlphabetic || scalar.properties.numericType != nil
    }

    // MARK: A good stretch of text

    /// Where `left` ends and `right` begins on the page, when between them they are enough to go by.
    private func longBoundary(left: [UInt16], right: [UInt16], place: ReadingPosition.Place) -> Int? {
        let endOfLeft = LineGuideText.endCosts(of: left, in: units)
        let startOfRight = LineGuideText.startCosts(of: right, inReversed: reversedUnits)
        let length = left.count + right.count

        // Both sides, meeting at one place.
        var total = [Int32](repeating: 0, count: units.count + 1)
        var least = Int32.max
        for index in 0...units.count {
            total[index] = endOfLeft[index] + startOfRight[index]
            least = min(least, total[index])
        }
        if Int(least) <= Self.allowedEdits(for: length) {
            return choose(among: candidates(in: total, least: least, spacing: length / 2, slack: Int32(max(1, length / 16))), place: place)
        }

        // One side is new text, or has been rewritten: the other, if it is long and nearly exact, still says where this is.
        guard !left.isEmpty, !right.isEmpty else { return nil }
        func lone(_ costs: [Int32], _ side: [UInt16]) -> (boundary: Int, share: Double)? {
            guard side.count >= Self.loneSideMinimum, let least = costs.min(), Int(least) <= Self.allowedEditsForLoneSide(side.count) else { return nil }
            let found = candidates(in: costs, least: least, spacing: side.count / 2, slack: 0)
            return choose(among: found, place: place).map { ($0, Double(least) / Double(side.count)) }
        }
        switch (lone(endOfLeft, left), lone(startOfRight, right)) {
        case let (leftFound?, rightFound?):
            return leftFound.share <= rightFound.share ? leftFound.boundary : rightFound.boundary
        case let (leftFound?, nil):
            return leftFound.boundary
        case let (nil, rightFound?):
            return rightFound.boundary
        case (nil, nil):
            return nil
        }
    }

    /// The places that fit as well as the best one, or within `slack` of it — one for each stretch of the page (a place and the ones right beside it are the same place, a character out). A stretch that comes that close to the best is the same words somewhere else on the page: a rival, which the text further out has to decide about.
    private func candidates(in costs: [Int32], least: Int32, spacing: Int, slack: Int32) -> [Int] {
        var found: [(index: Int, cost: Int32)] = []
        for (index, cost) in costs.enumerated() where cost <= least + slack {
            if let last = found.last, index - last.index <= max(spacing, 4) {
                if cost < last.cost { found[found.count - 1] = (index, cost) }
            } else {
                found.append((index, cost))
            }
        }
        return found.map(\.index)
    }

    /// One place out of several that fit equally well: the one the text further out speaks for most, and then the one nearest to where the place is in the editor's text.
    ///
    /// The text further out is compared **only as far as the page goes**. Each of its characters that the page has there counts for the place, each edit against it three times over — so text that agrees is strong evidence, text that disagrees is strong evidence the other way, and **the page ending is neither**. (Counted as so many missing characters, the top of the page lost to any place further down as soon as something had been written above the page's first line: unrelated text is still a third right by chance, and nothing is all wrong.)
    private func choose(among candidates: [Int], place: ReadingPosition.Place) -> Int? {
        guard candidates.count > 1 else { return candidates.first }
        let widerLeft = Array(LineGuideText.folded(place.widerBefore).units.suffix(Self.widerContextLength))
        let widerRight = Array(LineGuideText.folded(place.widerAfter).units.prefix(Self.widerContextLength))
        let expected = place.fraction * Double(units.count)
        func distance(_ candidate: Int) -> Double { abs(Double(candidate) - expected) }

        func score(_ candidate: Int) -> Int {
            var score = 0
            let leftLength = min(widerLeft.count, candidate)
            if leftLength > 0 {
                // The stretch ending at the place, with a little room for it to be longer than the editor's.
                let window = Array(units[max(candidate - leftLength - Self.widerSlack, 0)..<candidate])
                let edits = LineGuideText.endCosts(of: Array(widerLeft.suffix(leftLength)), in: window).last ?? Int32(leftLength)
                score += leftLength - 3 * Int(edits)
            }
            let rightLength = min(widerRight.count, units.count - candidate)
            if rightLength > 0 {
                let window = Array(units[candidate..<min(candidate + rightLength + Self.widerSlack, units.count)])
                let edits = LineGuideText.startCosts(of: Array(widerRight.prefix(rightLength)), inReversed: window.reversed()).first ?? Int32(rightLength)
                score += rightLength - 3 * Int(edits)
            }
            return score
        }

        // A page of nothing but "Yes" and "No" has a great many places: the ones nearest to where the editor is are the ones worth weighing.
        let considered = candidates.count > Self.mostCandidates
            ? Array(candidates.sorted { distance($0) < distance($1) }.prefix(Self.mostCandidates))
            : candidates
        let scored = considered.map { (candidate: $0, score: score($0)) }
        guard let best = scored.map(\.score).max() else { return nil }
        // As good as the best, give or take a character: the nearest of those.
        return scored.filter { $0.score >= best - 3 }.min { distance($0.candidate) < distance($1.candidate) }?.candidate
    }

    /// How much longer than the editor's text a stretch of the page may be when the two are compared for `choose`.
    private static let widerSlack = 8
    /// How many places `choose` weighs.
    private static let mostCandidates = 24

    // MARK: A few words

    /// Where a short paragraph is on the page: as a whole line, or — given six characters or more — as the whole words a line begins or ends with. Returns the place between `left` and `right` in it.
    private func shortBoundary(left: [UInt16], right: [UInt16], place: ReadingPosition.Place) -> Int? {
        let pattern = left + right
        let allowed = pattern.count >= 6 ? 1 : 0
        var found: [(boundary: Int, cost: Int)] = []

        for range in ranges where !range.isEmpty {
            var best: (start: Int, end: Int, cost: Int)?
            func consider(_ start: Int, _ end: Int) {
                guard end > start, let cost = LineGuideText.editDistance(units[start..<end], pattern[...], limit: allowed) else { return }
                if best == nil || cost < best!.cost { best = (start, end, cost) }
            }
            // The whole line.
            consider(range.lowerBound, range.upperBound)
            if pattern.count >= 6, range.count > pattern.count {
                // The words the line begins with, and the ones it ends with — whole words only.
                for length in (pattern.count - allowed)...(pattern.count + allowed) where length < range.count {
                    let prefixEnd = range.lowerBound + length
                    if wordStarts[prefixEnd] { consider(range.lowerBound, prefixEnd) }
                    let suffixStart = range.upperBound - length
                    if wordStarts[suffixStart] { consider(suffixStart, range.upperBound) }
                }
            }
            if let best {
                // As far into the stretch as the place is into the paragraph.
                let share = Double(left.count) / Double(pattern.count)
                found.append((best.start + Int((Double(best.end - best.start) * share).rounded()), best.cost))
            }
        }
        guard let least = found.map(\.cost).min() else { return nil }
        return choose(among: found.filter { $0.cost == least }.map(\.boundary), place: place)
    }
}
