//
//  FootnoteFinder.swift
//  MultiScan
//
//  The footnotes on a project's pages: where each begins and ends, what it is called, and where the text refers to it — part of `DocumentStructure`, which says what for. Nothing in MultiScan changes a footnote yet; a Debug build shows what was found (View ▸ Footnotes on This Page).
//
//  ## What a footnote is
//  A marker at the start of a line — "12 See…", "12. See…", "¹² See…", "* See…" — is as often a numbered list, a verse, a step in a manual. Two things make it a footnote: **it continues the count of the notes before it**, and **the text above refers to it**. Either can be missing on any one page: superscripts are the first thing to be misread ("rival.17" for rival¹⁰⁷), and a model may leave a note out. So a page only *proposes* what its markers could mean, and the document decides.
//
//  ## How
//  1. `marks` reads everything on a page that could be a marker or a reference, in all the ways it may have been written: raised, in brackets, with a full stop, `<sup>1</sup>`, `[^1]`, and "•" for the `*` of a model's Markdown.
//  2. `chains` strings together the markers that count up. A page can have several such chains (its notes, and a list in its text) and proposes the best few.
//  3. `linked` chooses among the proposals of all pages so that they fit together: 87–89, then 90 and 91, then 92 and 93. Notes that start over on every page are linked by that.
//  4. `areNotes` judges each run of linked chains as a whole: by how many of its notes are referred to, and by how crowded they stand at the foot of the page.
//  5. `fill` looks for what is missing where it must be: "&", "13°" or "151" between 130 and 132.
//  Notes with symbols or letters start over on every page and have to prove themselves there (`marked`).
//
//  **In the text of a model** the notes may run on without line breaks, even into the last paragraph ("…of the Vandal sacrilege.103 See this story"). A number stuck to a sentence is how a *reference* looks — but the second time it occurs, it is the note.
//
//  A note that began on the page before has no marker. Only the size of the type shows it (`SmallPrint`), so it is found when that is given.
//

import Foundation

/// A footnote found on a page.
nonisolated struct FoundFootnote: Sendable, Equatable {
    /// As the note is counted: "12", "*", "b".
    var label: String
    /// The number, for a numbered note.
    var number: Int?
    /// The whole note, marker included, up to the next one. It can run over several lines.
    var range: Range<Int>
    /// Where the marker is. Empty for the rest of a note that began on the page before.
    var marker: Range<Int>
    /// Where the page's text points to the note, if that was found.
    var reference: Range<Int>?
    /// The marker's text is not `label`; the notes before and after it say what it is.
    var isMisread: Bool
    /// The rest of the last note of the page before.
    var isContinuation: Bool
}

nonisolated struct FootnoteFinder {

    // MARK: Marks

    /// Something on a page that could be a note's marker, or a reference to a note.
    struct Mark {
        enum Kind: UInt8 { case number, symbol, letter }
        /// How it is set. `raised`: a superscript in the text itself, or one of the ways a model writes one (`<sup>1</sup>`, `[^1]`, `^1^`).
        enum Form: UInt8 { case bare, dotted, bracketed, raised }
        /// `letter`: right behind a word ("rival12"). `other`: behind something no reference follows — a lone letter ("M1", "H2"), a decimal, a date.
        enum Before: UInt8 { case lineStart, sentence, space, letter, punctuation, other }
        /// `nextLine`: the mark ends its line, and the next one begins with a capital.
        enum After: UInt8 { case capital, small, digit, nextLine, lineEnd, other }
        var range: Range<Int>
        var line: Int
        var kind: Kind
        var form: Form
        /// The number; for symbols, their place in the order they are used in (* 1, † 2, ‡ 3 … ** 7); for letters, their place in the alphabet. −1: a marker that can't be read.
        var value: Int
        var before: Before
        var after: After
        /// Nothing between the mark and what follows it.
        var isTight: Bool
    }

    static let symbols: [UInt16: Int] = [0x2A: 1, 0x2217: 1, 0x2020: 2, 0x2021: 3, 0xA7: 4, 0x2016: 5, 0x2225: 5, 0xB6: 6]
    static let symbolLabels = ["*", "†", "‡", "§", "‖", "¶"]

    private static let abbreviations = ["pp", "no", "nr", "ed", "st", "ch", "cf", "vs", "op", "ff", "fo", "nn", "ll", "vv", "sq"].map { Array($0.utf16) }

    /// The value of a superscript digit.
    private static func raisedDigit(_ unit: UInt16) -> Int? {
        switch unit {
        case 0xB9: 1
        case 0xB2: 2
        case 0xB3: 3
        case 0x2070: 0
        case 0x2074...0x2079: Int(unit) - 0x2070
        default: nil
        }
    }

    /// Every mark of the page, in order. `skipping`: page numbers and running heads, which are no part of the text.
    static func marks(on page: ScannedPage, lines: Range<Int>? = nil, skipping furniture: [Range<Int>]) -> [Mark] {
        let lines = lines ?? page.lines.indices
        var marks: [Mark] = []
        let table = CharacterTable.shared.entries
        page.units.withUnsafeBufferPointer { units in
            table.withUnsafeBufferPointer { table in
                func entry(_ position: Int) -> UInt16 { table[Int(units[position])] }
                func isDigit(_ position: Int) -> Bool { position < units.count && units[position] >= 0x30 && units[position] <= 0x39 }
                /// Two letters that a number follows for reasons of its own: "pp.12", "no.3".
                func isAbbreviation(_ position: Int) -> Bool {
                    let word = [units[position] | 0x20, units[position + 1] | 0x20]
                    return abbreviations.contains { $0.elementsEqual(word) }
                }

                for lineIndex in lines {
                    let line = page.lines[lineIndex]
                    let lineStart = Int(line.start), lineEnd = Int(line.end)
                    // Where the line's own text begins, behind a page number or a header in front of it.
                    var textStart = lineStart
                    for piece in furniture where piece.lowerBound <= textStart && piece.upperBound > textStart { textStart = piece.upperBound }
                    while textStart < lineEnd, entry(textStart) & CharacterTable.space != 0 { textStart += 1 }

                    var position = textStart
                    while position < lineEnd {
                        let unit = units[position]
                        // Nearly everything is a letter or a space, and out of here again at once.
                        if entry(position) & (CharacterTable.letter | CharacterTable.space | CharacterTable.sentenceEnd | CharacterTable.closing) != 0 { position += 1; continue }
                        var kind: Mark.Kind?
                        var form = Mark.Form.bare
                        var value = 0
                        var start = position, end = position

                        if isDigit(position) || raisedDigit(unit) != nil {
                            // A run of digits, plain or raised (never both in one).
                            let isRaised = !isDigit(position)
                            var digits = 0
                            while end < lineEnd, let digit = isRaised ? raisedDigit(units[end]) : (isDigit(end) ? Int(units[end]) - 0x30 : nil) {
                                value = min(value * 10 + digit, 100_000)
                                digits += 1
                                end += 1
                            }
                            if digits <= 3, value > 0 {
                                kind = .number
                                if isRaised { form = .raised }
                            }
                        } else if let symbol = symbols[unit] {
                            while end < lineEnd, units[end] == unit { end += 1 }
                            // ** is the seventh, after the six single ones. A longer row is an ornament.
                            if end - position <= 2 { kind = .symbol; value = symbol + 6 * (end - position - 1) }
                        } else if unit == 0x2022, position == textStart {
                            // A model's "* See the first." is a list item in Markdown, and stored as a bullet. (With a capital: a speck at the start of a line is read as one too.)
                            end += 1
                            var next = end
                            while next < lineEnd, entry(next) & CharacterTable.alphanumeric == 0 { next += 1 }
                            if next < lineEnd, entry(next) & CharacterTable.uppercase != 0 { kind = .symbol; value = 1 }
                        } else if unit == 0x28 || unit == 0x5B, position + 2 < lineEnd, units[position + 2] == (unit == 0x28 ? 0x29 : 0x5D), units[position + 1] >= 0x61, units[position + 1] <= 0x7A {
                            // (a)
                            start = position + 1; end = position + 2
                            kind = .letter
                            value = Int(units[start]) - 0x60
                        } else {
                            position += 1
                            continue
                        }
                        guard let kind else { position = max(end, position + 1); continue }

                        // The dress it wears: <sup>1</sup>, [^1], ^1^, $^{1}$, (1), [1], 1), 1.
                        func matches(_ text: StaticString, at index: Int) -> Bool {
                            let count = text.utf8CodeUnitCount
                            guard index >= textStart, index + count <= lineEnd else { return false }
                            return (0..<count).allSatisfy { units[index + $0] == UInt16(text.utf8Start[$0]) }
                        }
                        if matches("<sup>", at: start - 5), matches("</sup>", at: end) {
                            start -= 5; end += 6; form = .raised
                        } else if matches("[^", at: start - 2), matches("]", at: end) {
                            start -= 2; end += 1; form = .raised
                            if matches(":", at: end) { end += 1 }
                        } else if matches("$^{", at: start - 3), matches("}$", at: end) {
                            start -= 3; end += 2; form = .raised
                        } else if matches("^", at: start - 1) {
                            start -= 1; form = .raised
                            if matches("^", at: end) { end += 1 }
                        } else if start > textStart, end < lineEnd, (units[start - 1] == 0x28 && units[end] == 0x29) || (units[start - 1] == 0x5B && units[end] == 0x5D) {
                            start -= 1; end += 1; form = .bracketed
                        } else if start == textStart, end < lineEnd, units[end] == 0x29 {
                            end += 1; form = .bracketed
                        } else if kind == .number, form == .bare, end < lineEnd, units[end] == 0x2E, end + 1 >= lineEnd || entry(end + 1) & CharacterTable.space != 0 {
                            end += 1; form = .dotted
                        }

                        // What is around it.
                        let before: Mark.Before
                        if start == textStart {
                            before = .lineStart
                        } else if entry(start - 1) & CharacterTable.space != 0 {
                            var previous = start - 1
                            while previous > textStart, entry(previous) & CharacterTable.space != 0 { previous -= 1 }
                            // Also behind a dash that stands by itself: "(b) Fol. 203. — (c) Verso 684."
                            let isDash = [0x2014, 0x2013, 0x2D].contains(units[previous]) && (previous == textStart || entry(previous - 1) & CharacterTable.space != 0)
                            before = entry(previous) & (CharacterTable.sentenceEnd | CharacterTable.closing) != 0 || units[previous] == 0x3B || isDash ? .sentence : .space
                        } else if entry(start - 1) & CharacterTable.letter != 0 {
                            var letters = 1
                            while letters < 3, start - 1 - letters >= textStart, entry(start - 1 - letters) & CharacterTable.letter != 0 { letters += 1 }
                            before = letters >= 3 || form == .raised ? .letter : .other
                        } else if entry(start - 1) & CharacterTable.digit != 0 {
                            before = form == .raised ? .letter : .other
                        } else if units[start - 1] == 0x2C || units[start - 1] == 0x2E || units[start - 1] == 0x3A || units[start - 1] == 0x2F || units[start - 1] == 0x2D || units[start - 1] == 0x2013 {
                            // "rival.12" — but not "3.12", "10:30", "p.12", "1880-14".
                            var letters = 0
                            while letters < 3, start - 2 - letters >= textStart, entry(start - 2 - letters) & (CharacterTable.letter | CharacterTable.closing) != 0 { letters += 1 }
                            // Behind a bracket or a quotation mark and a full stop; and a number that itself ends with a full stop is no decimal ("…in 1865.42. Guesde").
                            let isClosed = start - 2 >= textStart && entry(start - 2) & CharacterTable.closing != 0
                            before = (letters >= 3 || (letters == 2 && !isAbbreviation(start - 3)) || isClosed || (form == .dotted && units[start - 1] == 0x2E)) && units[start - 1] != 0x2D && units[start - 1] != 0x2013 && units[start - 1] != 0x2F ? .punctuation : .other
                        } else {
                            before = entry(start - 1) & (CharacterTable.closing | CharacterTable.sentenceEnd) != 0 || form == .raised ? .punctuation : .other
                        }
                        var next = end
                        while next < lineEnd, entry(next) & CharacterTable.space != 0 { next += 1 }
                        let isTight = next == end && next < lineEnd
                        // Quotation marks, brackets and emphasis open a note as well as a capital does.
                        while next < lineEnd, entry(next) & (CharacterTable.alphanumeric | CharacterTable.space) == 0, next - end < 4 { next += 1 }
                        while next < lineEnd, entry(next) & CharacterTable.space != 0 { next += 1 }
                        let after: Mark.After
                        if next >= lineEnd {
                            let isFollowed = lineIndex + 1 < page.lines.count && { (following: ScannedLine) in
                                following.letters > 3 && entry(Int(following.start)) & (CharacterTable.digit | CharacterTable.lowercase) == 0
                            }(page.lines[lineIndex + 1])
                            after = isFollowed ? .nextLine : .lineEnd
                        }
                        else if entry(next) & CharacterTable.uppercase != 0 { after = .capital }
                        else if entry(next) & CharacterTable.lowercase != 0 { after = .small }
                        else if entry(next) & CharacterTable.digit != 0 { after = .digit }
                        else { after = .other }
                        if !furniture.contains(where: { $0.contains(start) }) {
                            marks.append(Mark(range: start..<end, line: lineIndex, kind: kind, form: form, value: value, before: before, after: after, isTight: isTight))
                        }
                        position = max(end, position + 1)
                    }
                    let first = marks.firstIndex { $0.line == lineIndex }
                    let opening = first.flatMap { marks[$0].before == .lineStart ? $0 : nil }
                    // Where the line's opening couldn't be read, or only the beginning of it.
                    if opening.map({ marks[$0].kind == .number && marks[$0].form == .bare && marks[$0].isTight }) ?? true,
                       let unreadable = unreadableMarker(on: page, line: lineIndex, from: textStart) {
                        if let opening { marks[opening] = unreadable } else { marks.insert(unreadable, at: first ?? marks.count) }
                    }
                }
            }
        }
        return marks
    }

    /// A line that starts with something that was a number once — "8s", "13°", "12^", "1^'^", or no more of it than "&" — and goes on like a note.
    private static func unreadableMarker(on page: ScannedPage, line index: Int, from start: Int) -> Mark? {
        let line = page.lines[index], table = CharacterTable.shared.entries
        var end = start
        var digits = 0, others = 0
        while end < Int(line.end), table[Int(page.units[end])] & CharacterTable.space == 0 {
            let unit = page.units[end], entry = table[Int(unit)]
            if raisedDigit(unit) != nil { return nil }
            if entry & CharacterTable.digit != 0 { digits += 1 }
            else if entry & CharacterTable.letter != 0, PageNumberFinder.digitLookalike(unit) == nil { return nil }
            // Punctuation that numbers in running text have (a date, a decimal, a range), and what opens a sentence.
            else if [0x2C, 0x2F, 0x3A, 0x2D, 0x2013, 0x2014, 0x25, 0x28, 0x5B, 0x22, 0x201C, 0xAB].contains(unit) { return nil }
            else { others += 1 }
            end += 1
        }
        guard end < Int(line.end), end - start <= 5, others > 0, digits > 0 || (end - start <= 2 && table[Int(page.units[start])] & CharacterTable.alphanumeric == 0) else { return nil }
        // "12." and "12)" can be read.
        if digits == end - start - 1, [0x2E, 0x29].contains(page.units[end - 1]) { return nil }
        // So can a lone symbol.
        if digits == 0, symbols[page.units[start]] != nil { return nil }
        var next = end
        while next < Int(line.end), table[Int(page.units[next])] & CharacterTable.alphanumeric == 0 { next += 1 }
        guard next < Int(line.end), table[Int(page.units[next])] & CharacterTable.uppercase != 0 else { return nil }
        return Mark(range: start..<end, line: index, kind: .number, form: .bare, value: -1, before: .lineStart, after: .capital, isTight: false)
    }
}

// MARK: - Chains

nonisolated extension FootnoteFinder {

    /// How surely a mark in the text refers to a note. A number stuck to a word or to the end of a sentence hardly means anything else; one between spaces may be any number.
    static func referenceStrength(_ mark: Mark) -> Float {
        switch mark.kind {
        case .number:
            if mark.value < 1 { return 0 }
            if mark.form == .raised { return mark.before == .lineStart ? 0 : 1 }
            switch mark.before {
            case .letter, .punctuation: return mark.after == .digit && mark.isTight ? 0 : 1
            case .space, .sentence:
                // "(2) The officer…" in the middle of a line is an item of a list; "as in (2) above" refers to one, or to a note.
                if mark.form == .bracketed { return mark.after == .capital ? 0 : 0.8 }
                return mark.form == .bare && !mark.isTight ? (mark.value >= 20 ? 0.5 : 0.2) : 0
            case .lineStart, .other: return 0
            }
        case .symbol:
            switch mark.before {
            case .lineStart: return 0
            case .letter, .punctuation, .other: return 1
            // Between spaces it may be a speck, or what became of a number — or belong to the word behind it, as in a dictionary ("VL. *mansionata").
            case .space, .sentence: return !mark.isTight && [.small, .lineEnd, .nextLine].contains(mark.after) ? 0.8 : 0.2
            }
        case .letter: return mark.before == .lineStart || mark.before == .sentence ? 0 : 0.8
        }
    }

    /// How much a mark looks like the beginning of a note; 0 and less: it can't be one.
    static func markerWeight(_ mark: Mark) -> Float {
        var weight: Float
        switch mark.before {
        case .lineStart: weight = mark.form == .raised ? 4 : (mark.form == .dotted ? 2 : 2.3)
        // Within a line — a model may run the notes together, or run them into the text. Any number in a sentence looks like that, so it takes a reference, or its neighbors, to make one of them a note.
        case .sentence: weight = mark.form == .raised ? 3 : (mark.form == .bare ? 0.4 : 0.2)
        case .space: weight = mark.form == .raised ? 1.4 : (mark.form == .bare ? -0.2 : (mark.form == .dotted ? -0.3 : -1))
        default: return -1
        }
        if mark.value < 0 { weight = 1 }
        switch mark.after {
        case .capital, .other: weight += 0.5
        case .small: weight -= mark.form == .raised ? 0.3 : 1.4
        case .digit: weight -= 1.6
        case .nextLine: weight -= mark.before == .lineStart ? 1 : 3
        // A number alone on its line, and no note under it: a table, the count of a poem's lines.
        case .lineEnd: weight -= 4
        }
        // "1st", "2d".
        if mark.isTight, mark.after == .small, mark.kind == .number { weight -= 2 }
        if mark.kind == .number, mark.value > 500 { weight -= 1 }
        return weight
    }

    /// Markers on one page that count up.
    struct Chain {
        var kind: Mark.Kind
        /// Indices into the page's marks, and what each stands for — for a misread one, not what it says.
        var marks: [Int]
        var values: [Int]
        var score: Float
        /// Evidence that these are notes and not a numbered list: how many of them the text above refers to, or are raised.
        var anchors: Float
        /// How far down the page they begin, 0…1.
        var place: Float
        var form: Mark.Form
        var first: Int { values[0] }
        var last: Int { values[values.count - 1] }
    }

    /// The runs of markers a page could mean, best first. Several, because a page can have a numbered list as well, and only its neighbors tell which of the two is the notes.
    static func chains(_ marks: [Mark], kind: Mark.Kind, start textStart: Int, end textEnd: Int) -> [Chain] {
        // Only what could begin a note, and not more of it than a page can have.
        // A model that runs the notes together leaves no space either: "…sacrilege.103 See this story". That is how a reference looks — but the text has had that one already, so this is the note.
        var seen = Set<Int>()
        let attached = Set(marks.indices.filter { index in
            guard marks[index].kind == kind, kind == .number, referenceStrength(marks[index]) >= 1 else { return false }
            return !seen.insert(marks[index].value).inserted && marks[index].after == .capital && marks[index].before == .punctuation
        })
        func weight(_ index: Int) -> Float { attached.contains(index) ? 0.6 : markerWeight(marks[index]) }
        let candidates = marks.indices.filter { marks[$0].kind == kind && weight($0) > 0 }.suffix(60)
        guard !candidates.isEmpty else { return [] }
        var references: [Int: Float] = [:]
        var nextMark = 0
        var continued = Set<Int>()
        var chains: [Chain] = []

        for start in candidates {
            // References stand above the notes.
            while nextMark < start {
                if marks[nextMark].kind == kind { references[marks[nextMark].value] = max(references[marks[nextMark].value] ?? 0, referenceStrength(marks[nextMark])) }
                nextMark += 1
            }
            // Part of a run that began earlier: it would only be the same one, shorter.
            if continued.contains(start) || marks[start].value < 1 { continue }
            var chain = Chain(kind: kind, marks: [], values: [], score: 0, anchors: 0, place: Float(marks[start].range.lowerBound - textStart) / Float(max(textEnd - textStart, 1)), form: marks[start].form)
            func add(_ index: Int, value: Int, cost: Float) {
                let reference = references[marks[index].value] ?? 0
                chain.marks.append(index)
                chain.values.append(value)
                chain.score += weight(index) + 2 * reference - cost
                // A number between spaces may be any number. In a long run some of them always fit.
                let evidence: Float = reference >= 0.8 ? reference : (reference >= 0.5 ? 0.25 : 0)
                chain.anchors += min(1, evidence + (marks[index].form == .raised && marks[index].before == .lineStart ? 1 : 0))
            }
            add(start, value: marks[start].value, cost: 0)

            var current = start, value = marks[start].value
            while true {
                /// The likeliest marker for a number: at the start of a line rather than in the middle of one; among equals the first.
                func strongest(_ wanted: Int) -> Int? {
                    var best: Int?
                    for index in candidates where index > current && marks[index].value == wanted {
                        if best == nil || weight(index) > weight(best!) { best = index }
                    }
                    return best
                }
                // The next number; else the one after it, the one in between being unreadable or lost.
                var found: (index: Int, step: Int)?
                for step in 1...4 {
                    if let index = strongest(value + step), step == 1 || weight(index) + 2 * (references[value + step] ?? 0) > 1.4 + Float(step) * 0.3 {
                        found = (index, step)
                        break
                    }
                }
                guard let found else { break }
                add(found.index, value: value + found.step, cost: Float(found.step - 1) * 0.8)
                // After a gap it may as well be a beginning: the number before it can be the misread one.
                if found.step == 1 { continued.insert(found.index) }
                current = found.index
                value += found.step
            }
            // A reference that lost a digit ("rival.17" for rival¹⁰⁷) is still one: half the evidence.
            for value in chain.values where value >= 10 && (references[value] ?? 0) < 0.8 {
                if references.contains(where: { $0.value >= 1 && isDamaged($0.key, from: value) && !chain.values.contains($0.key) }) { chain.anchors += 0.5 }
            }
            chains.append(chain)
        }
        return Array(chains.sorted { $0.score > $1.score }.prefix(4))
    }

    /// Whether `read` is what is left of `value` after a digit was lost: 17 or 10 of 107.
    static func isDamaged(_ read: Int, from value: Int) -> Bool {
        let digits = Array(String(read)), wanted = Array(String(value))
        guard digits.count == wanted.count - 1 else { return false }
        return wanted.indices.contains { dropped in digits.elementsEqual(wanted.enumerated().lazy.filter { $0.offset != dropped }.map(\.element)) }
    }

    // MARK: Linking

    /// A chain chosen for a page, and whether its count goes on from the page before.
    struct Link {
        var page: Int
        var chain: Chain
        var isLinked: Bool
    }

    /// What it takes for a chain to be chosen at all.
    private static let chainCost: Float = 3.4

    /// The chains that together make the most sense: 87–89 on one page, 90 and 91 on the next, 92 and 93 on the one after. Counts that go on from page to page are what notes numbered by the chapter have; where every page starts again at 1, that is the sign.
    private static func linked(_ proposals: [[Chain]]) -> [[Link]] {
        struct State { var score: Float; var page: Int; var chain: Int; var previous: Int?; var isLinked: Bool }
        var states: [State] = []
        /// States by page, for looking back.
        var byPage = [[Int]](repeating: [], count: proposals.count)
        /// The best way to end at or before each page.
        var bestUpTo = [Int?](repeating: nil, count: proposals.count + 1)

        for page in proposals.indices {
            for (index, chain) in proposals[page].enumerated() {
                let before = bestUpTo[page].map { states[$0].score } ?? 0
                var state = State(score: before + chain.score - chainCost, page: page, chain: index, previous: bestUpTo[page], isLinked: false)
                // Pages without notes don't interrupt a count; more than a few of them make it doubtful.
                for other in stride(from: page - 1, through: max(0, page - 5), by: -1) {
                    for candidate in byPage[other] {
                        let earlier = proposals[other][states[candidate].chain]
                        let bonus: Float
                        switch chain.first - earlier.last {
                        case 1: bonus = 4
                        case 2: bonus = 2.6
                        case 3: bonus = 1.6
                        // Notes that weren't found, on this page or on one in between.
                        case 4...(5 + 2 * (page - other - 1)): bonus = 0.8
                        default: bonus = chain.first == 1 && earlier.first == 1 && chain.form == earlier.form ? 1.4 : 0
                        }
                        guard bonus > 0 else { continue }
                        let score = states[candidate].score + chain.score - chainCost + bonus - 0.3 * Float(page - other - 1)
                        if score > state.score { state = State(score: score, page: page, chain: index, previous: candidate, isLinked: true) }
                    }
                }
                byPage[page].append(states.count)
                states.append(state)
            }
            bestUpTo[page + 1] = ([bestUpTo[page]].compactMap { $0 } + byPage[page]).max { states[$0].score < states[$1].score }.flatMap { states[$0].score > 0 ? $0 : nil }
        }

        var runs: [[Link]] = []
        var state = bestUpTo[proposals.count]
        var run: [Link] = []
        while let index = state {
            let current = states[index]
            run.append(Link(page: current.page, chain: proposals[current.page][current.chain], isLinked: current.isLinked))
            if !current.isLinked { runs.append(run.reversed()); run = [] }
            state = current.previous
        }
        return runs.reversed()
    }

    /// Whether a run of linked chains is notes. Numbered paragraphs, the verses of a Bible, exercises and lists count up as well, also from page to page — but nothing refers to them, and they are spread over the page, where notes crowd at its foot.
    ///
    /// (Measured on ten scanned books, on runs that count on from page to page. Of notes, 5 to 50 % have a reference left, however badly those were read; of lists, verses and steps 0 to 3 %. The crowding below comes to 0.21…0.51 for notes and −0.16…0.20 for the rest.)
    private static func areNotes(_ run: [Link]) -> Bool {
        let count = Float(run.reduce(0) { $0 + $1.chain.marks.count })
        let anchors = run.reduce(Float(0)) { $0 + $1.chain.anchors }
        let places = run.map(\.chain.place).sorted(), place = places[places.count / 2]
        // "(1)", "(2)": far more often a list.
        let isBracketed = run.count { $0.chain.form == .bracketed } * 2 > run.count
        if run.count == 1 || isBracketed {
            // Alone, it needs more: a good share of its notes referred to, and text above it.
            return anchors >= max(0.8, count * 0.34) && place >= 0.04
        }
        let goesOn = zip(run, run.dropFirst()).count { $1.chain.first > $0.chain.last }
        guard goesOn * 10 >= (run.count - 1) * 6 else {
            // Starting over on every page, the pages don't vouch for each other.
            return anchors >= max(1.6, count * 0.25) && place >= 0.3
        }
        if anchors >= max(1.6, count * 0.12) { return place >= 0.15 }
        if place >= 0.45, anchors >= max(1, count * 0.055) { return true }
        // Hardly a reference left (superscripts can all be lost): then where they stand has to say it. Spread evenly, the first of three items begins a quarter of the way down the page; how much lower than that they begin, on average, is how crowded they are at its foot.
        let crowding = run.reduce(Float(0)) { $0 + $1.chain.place - 1 / Float($1.chain.marks.count + 1) } / Float(run.count)
        return (run.count >= 5 && crowding >= 0.25) || (run.count >= 4 && crowding >= 0.15 && anchors >= 1)
    }

    // MARK: Damaged markers

    /// Fills the holes in a run: a number that is missing is looked for where it should be, among the lines that begin with something that was a number once ("13°", "&") or reads as another one ("151" between 130 and 132).
    private static func fill(_ run: inout [Link], marks: [[Mark]]) {
        func fits(_ mark: Mark, _ value: Int, on page: Int, form: Mark.Form, isInside: Bool) -> Bool {
            guard mark.after == .capital || mark.after == .other else { return false }
            // The very number, in the very place, needn't start a line.
            if isInside, mark.kind == .number, mark.value == value { return true }
            guard mark.before == .lineStart else { return false }
            // The remains of a number can look like a star.
            if mark.kind == .symbol { return isInside || !marks[page].contains { $0.kind == .symbol && $0.value == mark.value && $0.range.upperBound <= mark.range.lowerBound && referenceStrength($0) >= 0.8 } }
            guard mark.kind == .number, markerWeight(mark) > 0 else { return false }
            // Between two notes, a line that starts like a third is one, whatever it says.
            if mark.value < 0 || (isInside && mark.form == form) { return true }
            let read = String(mark.value), wanted = String(value)
            if read.count == wanted.count, read.contains(where: { wanted.contains($0) }) { return true }
            // A digit lost.
            if read.count + 1 == wanted.count, wanted.hasPrefix(read) || wanted.hasSuffix(read) { return true }
            // Misread the same way in the text above.
            return marks[page].contains { $0.kind == .number && $0.value == mark.value && $0.range.upperBound <= mark.range.lowerBound && referenceStrength($0) >= 1 }
        }
        var index = 0
        while index < run.count {
            let page = run[index].page, form = run[index].chain.form
            // Between two of the page's own.
            var position = 1
            while position < run[index].chain.marks.count {
                let value = run[index].chain.values[position - 1] + 1
                let between = (run[index].chain.marks[position - 1] + 1)..<run[index].chain.marks[position]
                if value < run[index].chain.values[position], let mark = between.first(where: { fits(marks[page][$0], value, on: page, form: form, isInside: true) }) {
                    run[index].chain.marks.insert(mark, at: position)
                    run[index].chain.values.insert(value, at: position)
                }
                position += 1
            }
            guard index + 1 < run.count, run[index + 1].isLinked, run[index + 1].chain.first > run[index].chain.last else { index += 1; continue }
            // Behind the last one of the page; in front of the first one of the next; on a page in between.
            let next = run[index + 1].page
            while run[index].chain.last + 1 < run[index + 1].chain.first {
                let value = run[index].chain.last + 1
                guard let mark = marks[page].indices.first(where: { $0 > run[index].chain.marks.last! && fits(marks[page][$0], value, on: page, form: form, isInside: false) }) else { break }
                run[index].chain.marks.append(mark)
                run[index].chain.values.append(value)
            }
            while run[index].chain.last + 1 < run[index + 1].chain.first {
                let value = run[index + 1].chain.first - 1
                guard let mark = marks[next].indices.last(where: { $0 < run[index + 1].chain.marks[0] && marks[next][$0].line >= marks[next][run[index + 1].chain.marks[0]].line - 6 && fits(marks[next][$0], value, on: next, form: form, isInside: false) }) else { break }
                run[index + 1].chain.marks.insert(mark, at: 0)
                run[index + 1].chain.values.insert(value, at: 0)
            }
            if next > page + 1, run[index].chain.last + 1 < run[index + 1].chain.first {
                for other in (page + 1)..<next {
                    let value = run[index].chain.last + 1
                    guard value < run[index + 1].chain.first, let mark = marks[other].indices.last(where: { fits(marks[other][$0], value, on: other, form: form, isInside: false) }) else { continue }
                    run.insert(Link(page: other, chain: Chain(kind: .number, marks: [mark], values: [value], score: 0, anchors: 0, place: 1, form: form), isLinked: true), at: index + 1)
                    break
                }
            }
            index += 1
        }
    }

    // MARK: Notes

    /// A page's text, or one side of a scan that shows two pages: its notes are its own.
    private struct Side {
        var page: Int
        var lines: Range<Int>
        var start: Int
        /// Where the text ends, page numbers and running feet aside.
        var end: Int
        var marks: [Mark]
    }

    /// The notes of every page. Each page proposes what it could mean; which of it is meant, the document decides.
    /// - Parameters:
    ///   - furniture: per page, the page numbers and running heads — no part of the text — in order.
    ///   - seams: per page, the line the second page begins with on a scan that shows two.
    ///   - smallPrint: per page, where the smaller type at its foot begins, if that is known (`SmallPrint`).
    static func find(in pages: [ScannedPage], furniture: [[Range<Int>]], seams: [Int?], smallPrint: [Int?] = []) -> [[FoundFootnote]] {
        var sides: [Side] = []
        for index in pages.indices {
            let lines = pages[index].lines
            for part in seams[index].map({ [0..<$0, $0..<lines.count] }) ?? [0..<lines.count] {
                let last = part.last { line in !furniture[index].contains { $0.lowerBound <= Int(lines[line].start) && $0.upperBound >= Int(lines[line].end) } }
                guard let last else { continue }
                sides.append(Side(page: index, lines: part, start: Int(lines[part.lowerBound].start), end: Int(lines[last].end), marks: marks(on: pages[index], lines: part, skipping: furniture[index])))
            }
        }
        var numbered = [Chain?](repeating: nil, count: sides.count)
        let marks = sides.map(\.marks)
        let runs = linked(sides.map { side in
            chains(side.marks, kind: .number, start: side.start, end: side.end).map { chain in
                var chain = chain
                // A rule above the first note: a model writes it down as a line of dashes.
                let line = side.marks[chain.marks[0]].line
                if line > side.lines.lowerBound, isRule(pages[side.page].lines[line - 1], on: pages[side.page]) { chain.anchors += 1; chain.score += 1 }
                // Set smaller than the text.
                if smallPrint.indices.contains(side.page), let small = smallPrint[side.page], side.marks[chain.marks[0]].range.upperBound >= small - 4 { chain.anchors += 1; chain.score += 1 }
                return chain
            }
        })
        for run in runs where areNotes(run) {
            var run = run
            fill(&run, marks: marks)
            for link in run { numbered[link.page] = link.chain }
        }
        var result = [[FoundFootnote]](repeating: [], count: pages.count)
        for (index, side) in sides.enumerated() where !side.marks.isEmpty {
            var entries: [Entry] = []
            if let chain = numbered[index] { entries = zip(chain.marks, chain.values).map { Entry(mark: $0, value: $1, kind: .number) } }
            for kind in [Mark.Kind.symbol, .letter] {
                let taken = Set(entries.map(\.mark))
                entries += marked(side.marks, kind: kind, start: side.start, end: side.end, below: numbered[index].map { side.marks[$0.marks[0]] }).filter { !taken.contains($0.mark) }
            }
            entries.sort { $0.mark < $1.mark }
            result[side.page] += notes(on: pages[side.page], marks: side.marks, entries: entries, end: side.end, furniture: furniture[side.page])
        }
        for (index, start) in smallPrint.enumerated() {
            guard let start, let side = sides.last(where: { $0.page == index }) else { continue }
            addContinuation(from: start, to: side.end, on: index, pages: pages, to: &result)
        }
        return result
    }

    /// Small print above a page's first marker — or on a page without one — is the rest of the last note of the page before.
    private static func addContinuation(from start: Int, to end: Int, on index: Int, pages: [ScannedPage], to notes: inout [[FoundFootnote]]) {
        // Notes a page or two back; without any, small print is something else: a caption, a colophon.
        guard let last = (index > 0 ? notes[index - 1].last : nil) ?? (index > 1 ? notes[index - 2].last : nil) else { return }
        let limit = notes[index].first?.range.lowerBound ?? end
        guard start < limit else { return }
        let range = pages[index].trimmed(start..<limit)
        let table = CharacterTable.shared.entries
        guard range.count(where: { table[Int(pages[index].units[$0])] & CharacterTable.letter != 0 }) >= 12 else { return }
        notes[index].insert(FoundFootnote(label: last.label, number: last.number, range: range, marker: range.lowerBound..<range.lowerBound, reference: nil, isMisread: false, isContinuation: true), at: 0)
    }

    /// A marker that begins a note: which mark it is, what it stands for, and in which count.
    private struct Entry {
        var mark: Int
        var value: Int
        var kind: Mark.Kind
    }

    /// Nothing but dashes: a printed rule.
    static func isRule(_ line: ScannedLine, on page: ScannedPage) -> Bool {
        line.alphanumerics == 0 && line.length >= 2 && line.range.allSatisfy { [0x2D, 0x2014, 0x2013, 0x5F, 0x2015, 0x2500, 0x20].contains(page.units[$0]) }
    }

    /// Notes marked with symbols or letters. They start over on every page, so the page has to say it all: the marker at the start of a line, the same one in the text above.
    private static func marked(_ marks: [Mark], kind: Mark.Kind, start: Int, end: Int, below first: Mark?) -> [Entry] {
        guard marks.contains(where: { $0.kind == kind }) else { return [] }
        guard let chain = chains(marks, kind: kind, start: start, end: end).first(where: { chain in
            let mark = marks[chain.marks[0]]
            // Among or right above the numbered notes, if the page has any; else in the lower part of the page, all the more when little refers to them.
            if let first, mark.line < first.line - 3 { return false }
            if first == nil, chain.place < (chain.anchors >= 1 ? 0.2 : 0.5) { return false }
            guard chain.anchors >= max(0.8, Float(chain.marks.count) * 0.4), mark.before == .lineStart || mark.form == .raised else { return false }
            return kind == .symbol ? chain.first <= 2 || chain.anchors >= 1 : chain.first == 1 && chain.place >= 0.4 && chain.marks.count >= 2
        }) else { return [] }
        return zip(chain.marks, chain.values).map { Entry(mark: $0, value: $1, kind: kind) }
    }

    /// Puts the notes together: where each begins and ends, and what in the text above refers to it.
    private static func notes(on page: ScannedPage, marks: [Mark], entries: [Entry], end: Int, furniture: [Range<Int>]) -> [FoundFootnote] {
        guard let first = entries.first else { return [] }
        let start = marks[first.mark].range.lowerBound
        var searchFrom: [Mark.Kind: Int] = [:]
        return entries.enumerated().map { position, entry in
            let mark = marks[entry.mark]
            var limit = position + 1 < entries.count ? marks[entries[position + 1].mark].range.lowerBound : end
            // It ends where the page's text goes on: at a page number or header with more below it, and before a line that refers to a note still to come — the next column.
            if let piece = furniture.first(where: { $0.lowerBound >= mark.range.upperBound && $0.lowerBound < limit }) { limit = piece.lowerBound }
            let later = entries[(position + 1)...]
            if let next = marks.first(where: { other in
                other.line > mark.line && other.range.upperBound <= limit && referenceStrength(other) >= 1 && later.contains { marks[$0.mark].kind == other.kind && $0.value == other.value }
            }) { limit = min(limit, Int(page.lines[next.line].start)) }
            func reference(_ value: Int, atLeast strength: Float) -> Int? {
                marks.indices.first { index in
                    index >= searchFrom[mark.kind] ?? 0 && marks[index].range.upperBound <= start && marks[index].kind == mark.kind && marks[index].value == value && referenceStrength(marks[index]) >= strength
                }
            }
            /// One that lost a digit, where the reference must be: before the next note's.
            func damagedReference() -> Int? {
                guard entry.kind == .number, entry.value >= 10 else { return nil }
                let following = position + 1 < entries.count ? reference(entries[position + 1].value, atLeast: 0.5) : nil
                return marks.indices.first { index in
                    index >= searchFrom[.number] ?? 0 && index < following ?? .max && marks[index].range.upperBound <= start && marks[index].kind == .number && isDamaged(marks[index].value, from: entry.value) && referenceStrength(marks[index]) >= 1
                }
            }
            let found = reference(entry.value, atLeast: 0.8) ?? reference(mark.value, atLeast: 0.8) ?? reference(entry.value, atLeast: 0.2) ?? damagedReference()
            if let found { searchFrom[mark.kind] = found + 1 }
            let label: String = switch entry.kind {
            case .number: String(entry.value)
            case .symbol: String(repeating: symbolLabels[(entry.value - 1) % 6], count: (entry.value - 1) / 6 + 1)
            case .letter: String(UnicodeScalar(UInt8(0x60 + entry.value)))
            }
            return FoundFootnote(
                label: label, number: entry.kind == .number ? entry.value : nil, range: page.trimmed(mark.range.lowerBound..<max(limit, mark.range.upperBound)), marker: mark.range,
                reference: found.map { marks[$0].range }, isMisread: mark.kind != entry.kind || mark.value != entry.value, isContinuation: false
            )
        }
    }
}
