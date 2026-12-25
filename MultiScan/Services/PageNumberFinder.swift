//
//  PageNumberFinder.swift
//  MultiScan
//
//  The page numbers printed on a project's pages — part of `DocumentStructure`, which says what for.
//
//  ## Why not simply the number in the first or last line
//  Because most numbers there are something else: years, chapters, verses, the paragraphs of a manual, an invoice's number. Taking them all for page numbers is what the first version did, and its "Remove detected page numbers from the entire document" would have taken ten thousand numbers out of the *text* of a 650-page history. What makes a number a page number is that **it counts the pages**: subtract the page's place in the project from it, and the result is the same on page after page.
//
//  ## How
//  1. Every number near the top or the bottom of a page is a **candidate** (`collect`), weighted by how much it looks like one: alone on the outermost line, at the end of a header, somewhere in the middle. Also Roman numerals, "3-12", "Page 4 of 20", 第12頁, and other scripts' digits. On a scan of two pages they are looked for in the middle as well.
//  2. A **numbering** (`Key`) is one way of counting: the series, the step — one per page, or two on scans of facing pages — and the difference. `runs(of:)` finds the sequence of numberings that together explain the most candidates: a dynamic program with a price on every new numbering, so that a few numbers agreeing by chance don't make one, and a small price on every page without its number. Missing and doubled scans shift the difference; that is a new run at a reduced price.
//  3. Runs that aren't credible are thrown out and the search is made again without them (`isCredible`), and what is one numbering is put together (`joined`).
//  4. On each page of a run, the number standing **where the run prints its numbers** is taken (`resolve`). Where there is none, the number that must be there is looked for in what looks like it: "1O3", "l2", "7°", "1 6", or 108 for 103 (`misreadNumber`). A chapter's number can agree by chance as well, and then the title under it would pass for a header: where the run never prints otherwise, and at the top where the likeness is a poor one, a number is only likely (`isCertain`).
//
//  The words around a number can say that it counts something else ("Lesson 4", "January 5", "#401"; `countsSomethingElse`). Such a number may continue a count that other pages have established — "APPENDIX 563" is page 563 — but never makes one.
//

import Foundation

/// A printed page number found on a page.
nonisolated struct FoundPageNumber: Sendable, Equatable {
    /// Index of the line (into `ScannedPage.lines`).
    var line: Int
    /// What to take out of the line: the number with its brackets or dashes, or — where the line is nothing else — the whole line.
    var range: Range<Int>
    var value: Int
    /// The line holds nothing but the page number ("42", "- 42 -", "Page 42 of 300").
    var isWholeLine: Bool
    /// The text there doesn't say `value`: the number was misread, and the pages around it say what it is.
    var isMisread: Bool
    /// Part of a count that several pages confirm, in a place where that count is printed, or written the way only page numbers are ("Page 42", "- 42 -").
    var isCertain = true
    /// How it is written, as `PageNumberFinder.Candidate.series` says it.
    var series: Int32 = 0
}

nonisolated struct PageNumberFinder {
    // MARK: Candidates

    enum Zone: UInt8 { case top, bottom, interior }
    enum Form: UInt8 { case alone, leading, trailing, inner }

    struct Candidate {
        var page: Int32
        var line: Int32
        var rank: Int32
        var start: Int32
        var end: Int32
        var value: Int32
        /// 0 Arabic, 1 and 2 Roman (small and capital), from 3 on: the prefix with that number ("3-" in "3-12").
        var series: Int32
        var zone: Zone
        var form: Form
        /// The words around it say that it counts something else ("Lesson 4"). It can still continue a count that other pages have established ("APPENDIX 563"), but not make one.
        var isOther: Bool
        /// For a number in the middle of a line: the words on both sides of it, as a hash. In a magazine's foot ("www.example.com 45 March 2020") they stay the same.
        var neighbors: Int32 = 0
        var weight: Float
        var slot: Int { Int(zone.rawValue) * 4 + Int(form.rawValue) }
    }

    /// How many lines from the top and the bottom of a page count as its edge. Vision often breaks one printed header line into three ("CHAP. XXXVII]", "OF THE ROMAN EMPIRE", "93"), and a note from the margin may come before it.
    static let edgeDepth = 5
    /// A line longer than this is body text; only the page's very first and very last word can be a number then.
    static let longestHeadLine = 120

    static func collect(_ page: ScannedPage, index: Int, into candidates: inout [Candidate], prefixes: inout [String: Int32]) {
        let count = page.lines.count
        for lineIndex in 0..<count {
            let line = page.lines[lineIndex]
            let fromBottom = count - 1 - lineIndex
            let rank = min(lineIndex, fromBottom)
            let isEdge = rank < edgeDepth
            // Without a digit it can only be a Roman numeral, and those are looked for at the edges alone.
            guard line.digits > 0 || (isEdge && line.letters > 0) else { continue }
            let zone: Zone = isEdge ? (lineIndex <= fromBottom ? .top : .bottom) : .interior

            func add(_ word: ScannedWord, form: Form, weight: Float, isOther: Bool = false, neighbors: Int32 = 0) {
                let marked = withoutPageCharacters(word, on: page)
                guard let number = parse(marked ?? word, on: page, prefixes: &prefixes) else { return }
                var weight = isOther ? weight * 0.3 : weight
                if number.series == 1 { weight *= 0.8 }
                // "GENESIS XI", "PART II": behind a word, a capital Roman numeral counts chapters far more often than pages.
                if number.series == 2 { weight *= form == .alone ? 0.6 : 0.4 }
                if number.series >= 3 { weight *= 0.9 }
                // Small numbers are everywhere: chapters, sections, lists.
                if number.value <= 3 { weight *= 0.75 } else if number.value <= 12 { weight *= 0.85 }
                candidates.append(Candidate(
                    page: Int32(index), line: Int32(lineIndex), rank: Int32(rank), start: Int32(word.start), end: Int32(word.end),
                    value: Int32(number.value), series: number.series, zone: zone, form: form, isOther: isOther, neighbors: neighbors, weight: weight
                ))
            }

            if line.length > longestHeadLine {
                if lineIndex == 0, let word = page.word(from: Int(line.start), limit: Int(line.end)) { add(word, form: .leading, weight: 1.4) }
                if fromBottom == 0, let word = page.word(before: Int(line.end), limit: Int(line.start)) { add(word, form: .trailing, weight: 1.4) }
                continue
            }

            if zone == .interior {
                // Away from the edges: a number on a line of its own, or at either end of a line short enough to be a header (the inner edges of a two-page scan).
                guard line.digits <= 5, line.length <= 80 else { continue }
                let words = page.words(in: line.range, maximum: 12)
                guard let first = words.first, let last = words.last else { continue }
                if words.count == 1 { if !countsSomethingElse(words, at: 0, on: page) { add(first, form: .alone, weight: 1.4) }; continue }
                if !countsSomethingElse(words, at: 0, on: page) { add(first, form: .leading, weight: 0.7) }
                if !countsSomethingElse(words, at: words.count - 1, on: page) { add(last, form: .trailing, weight: 0.7) }
                continue
            }

            let words = page.words(in: line.range, maximum: 24)
            guard !words.isEmpty else { continue }
            let step = min(rank, 3)
            for (position, word) in words.enumerated() {
                if word.digits == 0, position != 0, position != words.count - 1, words.count > 3 { continue }
                let form: Form
                if words.count == 1 || isPageWordLine(words, except: position, on: page) { form = .alone }
                else if position == 0 { form = .leading }
                else if position == words.count - 1 { form = .trailing }
                else { form = .inner }
                let weight: Float = switch form {
                case .alone: [4.0, 3.4, 3.0, 2.4][step] + (words.count > 1 ? 1 : 0)
                case .leading, .trailing: [3.2, 2.6, 2.2, 1.6][step]
                case .inner: [1.2, 0.9, 0.8, 0.6][step]
                }
                // A number that begins a sentence belongs to the sentence: a footnote's, an item's in a list.
                let opensSentence = form == .leading && isSentence(line, behind: word, on: page)
                let neighbors = form == .inner ? hash(of: words[position - 1], words[position + 1], on: page) : 0
                add(word, form: form, weight: weight, isOther: opensSentence || (word.digits > 0 && countsSomethingElse(words, at: position, on: page)), neighbors: neighbors)
            }
        }
    }

    /// Whether what follows a number on its line is text and no header: mostly small letters, and as long as a sentence or ending like one.
    private static func isSentence(_ line: ScannedLine, behind word: ScannedWord, on page: ScannedPage) -> Bool {
        let table = CharacterTable.shared.entries
        var small = 0, capital = 0
        for position in word.end..<Int(line.end) {
            let entry = table[Int(page.units[position])]
            if entry & CharacterTable.lowercase != 0 { small += 1 } else if entry & CharacterTable.uppercase != 0 { capital += 1 }
        }
        let ends = table[Int(page.units[Int(line.end) - 1])] & (CharacterTable.sentenceEnd | CharacterTable.closing) != 0
        return small > capital * 2 && small >= 8 && (ends || line.length > 60)
    }

    /// The two words as one number; 0 when they are so short that they stand around numbers in any text ("of … the").
    private static func hash(of before: ScannedWord, _ after: ScannedWord, on page: ScannedPage) -> Int32 {
        guard max(before.core.count, after.core.count) >= 4 else { return 0 }
        var hash: UInt32 = 5381
        for position in [before.core, after.core].joined() { hash = hash &* 33 &+ UInt32(page.units[position] | 0x20) }
        return Int32(bitPattern: hash | 1)
    }

    // MARK: Reading a number

    /// The number a word stands for: "42", "1,234", "xiv", "3-12", "A-4". Dates, times, decimals and ranges of years are none.
    static func parse(_ word: ScannedWord, on page: ScannedPage, prefixes: inout [String: Int32]) -> (value: Int, series: Int32)? {
        let units = page.units
        if word.digits == 0 {
            guard word.letters <= 8, word.coreEnd - word.coreStart == word.letters else { return nil }
            var uppercase = 0
            for position in word.core {
                let unit = units[position] | 0x20
                // i v x l c d m
                guard unit == 0x69 || unit == 0x76 || unit == 0x78 || unit == 0x6C || unit == 0x63 || unit == 0x64 || unit == 0x6D else { return nil }
                if units[position] & 0x20 == 0 { uppercase += 1 }
            }
            guard uppercase == 0 || uppercase == word.letters,
                  let value = PageNumbering.value(ofRomanNumeral: page.string(word.core)), value <= 400 else { return nil }
            return (value, uppercase == 0 ? 1 : 2)
        }

        var value = 0
        var digits = 0
        var prefixEnd: Int?
        var letters = 0
        var position = word.coreStart
        while position < word.coreEnd {
            let unit = units[position]
            let entry = CharacterTable.shared.entries[Int(unit)]
            if entry & CharacterTable.digit != 0 {
                value = value * 10 + CharacterTable.digitValue(unit)
                digits += 1
                guard digits <= 5 else { return nil }
            } else if unit == 0x2C {
                // A thousands separator: three digits must follow, and nothing else.
                guard digits >= 1, digits <= 3, word.coreEnd - position == 4 else { return nil }
            } else if entry & CharacterTable.letter != 0 {
                // One or two capitals before the number: "A4", "B-12".
                guard digits == 0, letters < 2, entry & CharacterTable.uppercase != 0, prefixEnd == nil else { return nil }
                letters += 1
            } else if unit == 0x2D || unit == 0x2010 || unit == 0x2011 || unit == 0x2013 {
                guard prefixEnd == nil, digits <= 3 else { return nil }
                prefixEnd = position + 1
                value = 0
                digits = 0
            } else {
                return nil
            }
            position += 1
        }
        guard digits > 0 else { return nil }
        if letters > 0 || prefixEnd != nil {
            guard digits <= 3 else { return nil }
            let end = prefixEnd ?? (word.coreStart + letters)
            let prefix = page.string(word.coreStart..<end)
            let series = prefixes[prefix] ?? Int32(prefixes.count + 3)
            prefixes[prefix] = series
            return (value, series)
        }
        return (value, 0)
    }

    /// Whether everything in a line but one of its words only says that the word is a page number: "Page 42", "42 of 300", "p. 42", "Seite 42".
    static func isPageWordLine(_ words: [ScannedWord], except position: Int, on page: ScannedPage) -> Bool {
        guard words.count <= 4 else { return false }
        var sawPageWord = false
        for (index, word) in words.enumerated() where index != position {
            if word.isNumber {
                // "of 300": a second number is only fine behind the first, and doesn't make a page number by itself — "7 1,250" is a row of a table, "44    45" the foot of a scan of two pages. "4 / 9" needs no word.
                guard index > position, index == words.count - 1 else { return false }
                if index == position + 1, page.units[words[position].coreEnd..<word.coreStart].contains(0x2F) { sawPageWord = true }
                continue
            }
            guard word.letters <= 7, pageWords.contains(page.string(word.core).lowercased()) else { return false }
            sawPageWord = true
        }
        return sawPageWord
    }

    static let pageWords: Set<String> = [
        "page", "pages", "p", "pg", "pp", "of", "pag", "pág", "página", "pagina", "pàgina", "de", "seite", "s", "von", "sida", "side", "av", "af",
        "strona", "str", "z", "стр", "страница", "из", "sayfa", "sivu", "oldal", "sur", "di", "van", "blz", "folio", "fol", "slide", "sheet", "leaf",
        "diapositiva", "hoja", "folie", "blatt", "feuille", "diapo"
    ]

    /// Words that say a number counts something other than pages. One of these on every page — an invoice number, a lesson, the date in a diary — goes up just as page numbers do, and is what the page is about.
    static let counterWords: Set<String> = [
        "no", "nr", "num", "number", "número", "numero", "núm", "nº", "numéro", "nummer", "invoice", "order", "receipt", "case", "docket", "ref", "id",
        "chapter", "chap", "lesson", "section", "exercise", "problem", "question", "figure", "fig", "table", "step", "day", "week", "month", "item", "sonnet", "psalm",
        "canto", "hymn", "appendix", "part", "volume", "vol", "book", "act", "scene", "article", "art", "rule", "unit", "test", "quiz", "letter", "verse", "poem",
        "factura", "pedido", "recibo", "capítulo", "capitulo", "cap", "lección", "leccion", "sección", "seccion", "ejercicio", "problema", "pregunta", "figura", "tabla", "paso", "día", "dia", "semana", "artículo", "articulo", "unidad", "parte", "acto", "escena", "tomo", "libro", "salmo", "himno",
        "facture", "commande", "chapitre", "leçon", "exercice", "problème", "jour", "semaine", "partie", "livre", "scène", "acte", "tableau",
        "rechnung", "kapitel", "lektion", "abschnitt", "aufgabe", "frage", "abbildung", "abb", "tabelle", "tag", "woche", "teil", "akt", "szene", "artikel",
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december", "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "enero", "febrero", "marzo", "abril", "mayo", "junio", "julio", "agosto", "septiembre", "setiembre", "octubre", "noviembre", "diciembre",
        "janvier", "février", "mars", "avril", "mai", "juin", "juillet", "août", "septembre", "octobre", "novembre", "décembre",
        "januar", "februar", "märz", "juni", "juli", "oktober", "dezember"
    ]

    /// Whether a word is one of those. The French "N°" is usually typed with a degree sign, which is no letter and so not part of the word's core.
    static func isCounterWord(_ word: ScannedWord, on page: ScannedPage) -> Bool {
        guard word.digits == 0, word.letters <= 11 else { return false }
        if word.letters == 1, word.coreEnd < word.end, page.units[word.coreStart] | 0x20 == 0x6E, page.units[word.coreEnd] == 0xB0 { return true }
        return counterWords.contains(page.string(word.core).lowercased())
    }

    /// Whether the words around a number say that it isn't a page's: "Lesson 4", "Invoice No. 1001", "January 5", "5 de enero", "#401", "3. What did she say?".
    static func countsSomethingElse(_ words: [ScannedWord], at position: Int, on page: ScannedPage) -> Bool {
        let word = words[position]
        if word.start < word.coreStart, [0x23, 0x2116, 0xA7, 0x24, 0x20AC, 0xA3, 0xA5, 0x2B].contains(page.units[word.coreStart - 1]) { return true }   // # № § $ € £ ¥ +
        if word.coreEnd < word.end, page.units[word.coreEnd] == 0x25 { return true }                                                                      // %
        // The first of a line that goes on: a numbered item.
        if position == 0, words.count > 1, word.coreEnd < word.end, [0x2E, 0x29].contains(page.units[word.coreEnd]) { return true }
        func isCounter(_ index: Int) -> Bool {
            words.indices.contains(index) && isCounterWord(words[index], on: page)
        }
        // Right behind such a word, with little in front of that: "THE GREAT BOOK 43" ends in one as well, and 43 is the page.
        if isCounter(position - 1), position <= 2 { return true }
        // A date with the day in front.
        guard word.digits <= 2, let day = Int(page.string(word.core)), day <= 31 else { return false }
        return position <= 1 && words.count <= position + 4 && (isCounter(position + 1) || isCounter(position + 2)) && position + 1 < words.count && !words[position + 1].isNumber && dateLinks(words, after: position, on: page)
    }

    /// "5 January", "5 de enero": the month right behind the day, or with a small word between.
    private static func dateLinks(_ words: [ScannedWord], after position: Int, on page: ScannedPage) -> Bool {
        let next = page.string(words[position + 1].core).lowercased()
        return counterWords.contains(next) || ["de", "of", "di", "d"].contains(next)
    }

    /// Digits between characters that mean "page" where words aren't set apart: 第12頁, 12ページ, 12쪽.
    static func withoutPageCharacters(_ word: ScannedWord, on page: ScannedPage) -> ScannedWord? {
        guard word.digits > 0, word.letters > 0, word.letters <= 4 else { return nil }
        let characters: Set<UInt16> = [0x7B2C, 0x9801, 0x9875, 0x30DA, 0x30FC, 0x30B8, 0xCABD, 0xD398, 0xC774, 0xC9C0, 0x9762, 0x8449]
        var trimmed = word
        while trimmed.coreStart < trimmed.coreEnd, characters.contains(page.units[trimmed.coreStart]) { trimmed.coreStart += 1; trimmed.letters -= 1 }
        while trimmed.coreEnd > trimmed.coreStart, characters.contains(page.units[trimmed.coreEnd - 1]) { trimmed.coreEnd -= 1; trimmed.letters -= 1 }
        return trimmed.letters == 0 ? trimmed : nil
    }

    // MARK: Numberings

    /// How numbers go up from page to page.
    enum Step: UInt64, CaseIterable {
        /// One per page: a book scanned page by page.
        case one
        /// Two per page, counted from an even number (a two-page scan, 42 | 43) …
        case twoFromEven
        /// … or from an odd one (43 | 44; also a scan of the right-hand pages alone).
        case twoFromOdd
        /// One down per page: scanned back to front.
        case minusOne

        func offset(value: Int32, page: Int32) -> Int32 {
            switch self {
            case .one: value - page
            case .twoFromEven: (value >> 1) - page
            case .twoFromOdd: ((value + 1) >> 1) - page
            case .minusOne: value + page
            }
        }

        func values(offset: Int32, page: Int32) -> [Int32] {
            switch self {
            case .one: [offset + page]
            case .twoFromEven: [2 * (offset + page), 2 * (offset + page) + 1]
            case .twoFromOdd: [2 * (offset + page) - 1, 2 * (offset + page)]
            case .minusOne: [offset - page]
            }
        }
    }

    /// A numbering: the way of counting, and where it starts. Every page number of a run has the same one.
    struct Key: Hashable {
        var raw: UInt64
        init(series: Int32, step: Step, offset: Int32) {
            raw = UInt64(UInt32(bitPattern: offset)) | step.rawValue << 32 | UInt64(UInt32(bitPattern: series)) << 36
        }
        var offset: Int32 { Int32(bitPattern: UInt32(truncatingIfNeeded: raw)) }
        var step: Step { Step(rawValue: (raw >> 32) & 0xF)! }
        var series: Int32 { Int32(raw >> 36) }
    }

    struct Run {
        var key: Key
        /// Page indices, ascending, on which a candidate agrees with the numbering.
        var pages: [Int32]
    }

    /// What a page without its number costs a run.
    private static let missCost: Float = 0.3

    /// What it costs to say "a new numbering starts here". High, so that a few numbers agreeing by chance don't make one; lower for what is common — counting from the first page, front matter before page 1, and picking the count up again a page or two out after a skipped or doubled scan.
    private static func startCost(_ key: Key, value: Int32, after previous: Key?) -> Float {
        if let previous, previous.series == key.series, previous.step == key.step, abs(previous.offset - key.offset) <= 6 {
            return 2.2 + 0.2 * Float(abs(previous.offset - key.offset))
        }
        var cost: Float = switch key.step {
        case .one: 0
        case .twoFromEven, .twoFromOdd: 2.6
        case .minusOne: 2.4
        }
        switch key.series {
        case 0:
            let offset = key.step == .one ? key.offset : 0
            if offset == 0 || offset == 1 { cost += 2.4 }
            else if offset < 0 || value <= 2 { cost += 3.6 }
            else if value < 900 { cost += 5.2 }
            // A year looks like a page number, and years run on from letter to letter.
            else { cost += 8 }
        case 1: cost += value <= 40 ? 3.4 : 6
        case 2: cost += 5
        default: cost += value <= 2 ? 3 : 4.6
        }
        return cost
    }

    /// The numberings that together explain the most, by dynamic programming over the pages: for every page, the best explanation of everything up to it that ends in each numbering seen so far. Linear in the number of candidates.
    /// - Parameters:
    ///   - accepted: runs already settled; their pages are left out.
    ///   - rejected: explanations found wanting (`isCredible`), each for the pages it covered. Without them, the next best shows.
    static func runs(of candidates: [Candidate], except accepted: [Run] = [], rejected: [Run] = []) -> [Run] {
        struct Node { var key: Key; var page: Int32; var previous: Int32; var continues: Bool }
        struct Tail { var score: Float; var page: Int32; var node: Int32 }
        var nodes: [Node] = []
        nodes.reserveCapacity(candidates.count * 3)
        var tails: [Key: Tail] = [:]
        tails.reserveCapacity(candidates.count * 3)
        var best: Float = 0
        var bestNode: Int32 = -1
        var matches: [(key: Key, weight: Float, value: Int32, zone: Zone)] = []

        var cursor = 0
        while cursor < candidates.count {
            let page = candidates[cursor].page
            if !accepted.isEmpty, accepted.contains(where: { $0.pages.first! <= page && $0.pages.last! >= page }) {
                while cursor < candidates.count, candidates[cursor].page == page { cursor += 1 }
                continue
            }
            matches.removeAll(keepingCapacity: true)
            while cursor < candidates.count, candidates[cursor].page == page {
                let candidate = candidates[cursor]
                cursor += 1
                for step in Step.allCases {
                    if step == .minusOne, candidate.weight < 2 { continue }
                    let key = Key(series: candidate.series, step: step, offset: step.offset(value: candidate.value, page: page))
                    if !rejected.isEmpty, rejected.contains(where: { $0.key == key && $0.pages.first! <= page && $0.pages.last! >= page }) { continue }
                    if let index = matches.firstIndex(where: { $0.key == key }) {
                        // The same number twice (top and bottom), or both numbers of a spread: worth more than one, less than two — unless they are two different numbers, which is what a spread has.
                        let isSecondNumber = matches[index].value != candidate.value
                        let low = min(matches[index].weight, candidate.weight), high = max(matches[index].weight, candidate.weight)
                        matches[index].weight = high + low * (isSecondNumber ? 0.7 : 0.2)
                    } else {
                        matches.append((key, candidate.weight, candidate.value, candidate.zone))
                    }
                }
            }
            let bestBefore = best, bestNodeBefore = bestNode
            let previousKey = bestNodeBefore >= 0 ? nodes[Int(bestNodeBefore)].key : nil
            for match in matches {
                var score = bestBefore - startCost(match.key, value: match.value, after: previousKey) + match.weight
                var node = Node(key: match.key, page: page, previous: bestNodeBefore, continues: false)
                if let tail = tails[match.key] {
                    let continued = tail.score - missCost * Float(page - tail.page - 1) + match.weight
                    if continued >= score {
                        score = continued
                        node.previous = tail.node
                        node.continues = true
                    }
                }
                nodes.append(node)
                let index = Int32(nodes.count - 1)
                tails[match.key] = Tail(score: score, page: page, node: index)
                if score > best { best = score; bestNode = index }
            }
        }

        var runs: [Run] = []
        var current: [Int32] = []
        var node = bestNode
        while node >= 0 {
            let value = nodes[Int(node)]
            current.append(value.page)
            if !value.continues {
                runs.append(Run(key: value.key, pages: current.reversed()))
                current.removeAll()
            }
            node = value.previous
        }
        return runs.reversed()
    }
}

// MARK: - From numberings to the numbers on each page

nonisolated extension PageNumberFinder {
    struct Result: Sendable {
        /// Per page (by index), ascending by position.
        var numbers: [[FoundPageNumber]]
        /// Per page: the number it should carry by the numbering it lies in, whether or not it was found there.
        var expected: [[Int]]
        /// What stands before the numbers of a series from 3 on: "3-", in "3-12".
        var prefixes: [Int32: String] = [:]

        /// What is printed on a page, for `PageNumberDetector`. Only what is certain counts: nobody is asked before a page is called by it.
        ///
        /// A scan of facing pages goes by both of its numbers, also where only one of them could be read.
        func printedNumber(on page: Int) -> PrintedNumber? {
            let certain = numbers[page].filter(\.isCertain)
            let expected = expected[page]
            guard let number = certain.first(where: { expected.contains($0.value) }) ?? certain.first else { return nil }
            let series: PrintedNumber.Series
            switch number.series {
            case 0: series = .arabic
            case 1: series = .roman
            case 2: series = .capitalRoman
            default:
                guard let prefix = prefixes[number.series] else { return nil }
                series = .prefixed(PrintedNumber.normalized(prefix))
            }
            if expected.count == 2, expected.contains(number.value) {
                return PrintedNumber(series: series, first: expected[0], last: expected[1])
            }
            return PrintedNumber(series: series, first: number.value)
        }
    }

    static func find(in pages: [ScannedPage]) -> Result {
        var candidates: [Candidate] = []
        candidates.reserveCapacity(pages.count * 8)
        var prefixes: [String: Int32] = [:]
        var firstCandidate = [Int](repeating: 0, count: pages.count + 1)
        for (index, page) in pages.enumerated() {
            firstCandidate[index] = candidates.count
            collect(page, index: index, into: &candidates, prefixes: &prefixes)
        }
        firstCandidate[pages.count] = candidates.count

        var result = Result(numbers: Array(repeating: [], count: pages.count), expected: Array(repeating: [], count: pages.count))
        func candidatesOn(_ page: Int32) -> ArraySlice<Candidate> { candidates[firstCandidate[Int(page)]..<firstCandidate[Int(page) + 1]] }
        // Explanations that hold up are kept; those that don't are taken out and the search is made again for the pages that are left, a few times at most: what they stood in front of may be the real one.
        var accepted: [Run] = [], rejected: [Run] = []
        for _ in 0..<5 {
            let found = Self.runs(of: candidates, except: accepted, rejected: rejected)
            let credible = found.filter { isCredible($0, candidatesOn: candidatesOn) }
            accepted += credible
            if credible.count == found.count { break }
            rejected += found.filter { !isCredible($0, candidatesOn: candidatesOn) }
        }
        let runs = joined(accepted.sorted { $0.pages[0] < $1.pages[0] }, prefixes: prefixes)
        var claimed = [Bool](repeating: false, count: pages.count)
        for run in runs { for page in Int(run.pages.first!)...Int(run.pages.last!) { claimed[page] = true } }

        for run in runs {
            resolve(run, among: runs, pages: pages, candidates: candidates, firstCandidate: firstCandidate, claimed: &claimed, into: &result)
        }
        findStragglers(pages: pages, runs: runs, candidates: candidates, firstCandidate: firstCandidate, claimed: &claimed, into: &result)
        if runs.isEmpty {
            findUnsequenced(pages: pages, candidates: candidates, into: &result)
        }
        for index in result.numbers.indices where result.numbers[index].count > 1 {
            result.numbers[index].sort { $0.range.lowerBound < $1.range.lowerBound }
        }
        for (prefix, series) in prefixes { result.prefixes[series] = prefix }
        return result
    }

    // MARK: Which numberings to believe

    /// Whether a run is more than numbers that happen to go up. A long one is; a short one has to look like page numbers too: in the same place on every page, near its edge. The numbers on two pages of a table of contents, or the verses at the top of three pages of a Bible, count up just as nicely.
    private static func isCredible(_ run: Run, candidatesOn: (Int32) -> ArraySlice<Candidate>) -> Bool {
        guard run.pages.count >= 2 else { return false }
        // A chronicle with a year on every page. Only a thick book, scanned from the middle, has page numbers like that.
        if run.key.series == 0, run.key.step == .one, run.key.offset >= 900, (1400...2100).contains(run.key.offset + run.pages[0]), run.pages.count < 16 { return false }
        // "Lesson 1", "Lesson 2": a count of its own, whatever its length.
        let others = run.pages.count { page in
            let values = run.key.step.values(offset: run.key.offset, page: page)
            return candidatesOn(page).filter { $0.series == run.key.series && values.contains($0.value) }.max { $0.weight < $1.weight }?.isOther ?? false
        }
        guard others * 10 <= run.pages.count * 7 else { return false }
        // Numbers in the middle of lines: a header, if the rest of the line is the same on both sides of them; a text otherwise.
        let inner = run.pages.compactMap { page in
            let values = run.key.step.values(offset: run.key.offset, page: page)
            return candidatesOn(page).filter { $0.series == run.key.series && values.contains($0.value) }.max { $0.weight < $1.weight }
        }.filter { $0.form == .inner }
        if inner.count * 2 > run.pages.count {
            let common = Dictionary(grouping: inner.filter { $0.neighbors != 0 }, by: \.neighbors).values.map(\.count).sorted(by: >).prefix(2).reduce(0, +)
            guard common * 10 >= inner.count * 7 else { return false }
        }
        let counts = run.key.step == .one || run.key.step == .minusOne
        guard run.pages.count <= (counts ? 7 : 12) else { return true }
        // Two pages counting by two is nearly no evidence.
        guard counts || run.pages.count >= 3 else { return false }

        // Left and right number of a spread are each regular in their own way.
        var places: [[(zone: Zone, isAlone: Bool, rank: Int32)]] = [[], []]
        for page in run.pages {
            for (side, value) in run.key.step.values(offset: run.key.offset, page: page).enumerated() {
                guard let best = candidatesOn(page).filter({ $0.series == run.key.series && $0.value == value }).max(by: { $0.weight < $1.weight }) else { continue }
                places[side].append((best.zone, best.form == .alone, best.rank))
            }
        }
        for places in places where !places.isEmpty {
            if run.key.series == 2, !places.allSatisfy({ $0.isAlone }) { return false }
            // The same part of the page, and near its edge unless it is the middle, on all but one in four.
            let atTop = places.count { $0.zone == .top && $0.rank <= 2 }
            let atBottom = places.count { $0.zone == .bottom && $0.rank <= 2 }
            let inside = counts ? 0 : places.count { $0.zone == .interior || $0.rank > 2 }
            guard max(atTop, atBottom, inside) * 4 >= places.count * 3 else { return false }
            // Alone on its line, or beside the header: one or the other, on two or three pages. On more it may well vary — with the side of the book, and with whether the header's line was read as one.
            let alone = places.count { $0.isAlone }
            guard places.count > 3 || !counts || max(alone, places.count - alone) * 4 >= places.count * 3 else { return false }
        }
        return true
    }

    /// Runs that belong together, put back together: the same numbering on both sides of something that turned out to be nothing, and a stretch in between that is the same numbering *misread* — a typeface whose 5 always comes out as a 6 gives a perfectly regular 614, 615, 616 in the middle of 512…530.
    private static func joined(_ runs: [Run], prefixes: [String: Int32]) -> [Run] {
        var result = runs
        var changed = true
        while changed {
            changed = false
            for index in result.indices {
                // The same numbering resumes further on.
                if index + 1 < result.count, result[index].key == result[index + 1].key, result[index + 1].pages.first! - result[index].pages.last! <= 60 {
                    result[index].pages += result[index + 1].pages
                    result.remove(at: index + 1)
                    changed = true
                    break
                }
                guard result[index].key.series == 0 || result[index].key.series >= 3, result[index].key.step == .one else { continue }
                let size = result[index].pages.count
                let neighbors = [index - 1, index + 1].filter(result.indices.contains)
                if neighbors.contains(where: { neighbor in
                    let other = result[neighbor]
                    // Shorter than its host — by far, unless the host's numbering is on both sides of it.
                    let isEnclosed = index > 0 && index + 1 < result.count && result[index - 1].key == result[index + 1].key
                    guard other.key.series == 0, other.key.step == .one, isEnclosed || other.pages.count >= 2 * size, size <= 40 else { return false }
                    return isMisreading(result[index], of: other.key, prefixes: prefixes)
                }) {
                    // The pages stay in the other's stretch; its numbers there are found again as misread ones.
                    result.remove(at: index)
                    changed = true
                    break
                }
            }
        }
        return result
    }

    /// Whether the numbers of `run` are what is left of the ones `key` says should be there: one digit off, one digit short, or with their first digits read as letters ("II31", "U33" for 1131 and 1133).
    private static func isMisreading(_ run: Run, of key: Key, prefixes: [String: Int32]) -> Bool {
        let prefix: [UInt16] = run.key.series >= 3 ? (prefixes.first { $0.value == run.key.series }?.key).flatMap { digits(readFrom: Array($0.utf16)) } ?? [] : []
        guard run.key.series == 0 || !prefix.isEmpty else { return false }
        /// Which digit was taken for which, and where. A typeface makes the same mistake every time; a count that is one ahead because a scan is missing is another digit off on every page.
        var mistakes = Set<[Int]>()
        for page in run.pages {
            let expected = Array(String(key.offset + page).utf16)
            var read = Array(String(run.key.offset + page).utf16)
            if !prefix.isEmpty {
                guard expected.count >= prefix.count + read.count else { return false }
                read = prefix + [UInt16](repeating: 0x30, count: expected.count - prefix.count - read.count) + read
            }
            if read.count == expected.count {
                let wrong = read.indices.filter { read[$0] != expected[$0] }
                guard read.count >= 2, wrong.count <= 1 else { return false }
                if let place = wrong.first { mistakes.insert([read.count - place, Int(read[place]), Int(expected[place])]) }
            } else {
                // The first or the last digit lost.
                guard read.count + 1 == expected.count, expected.starts(with: read) || expected.dropFirst().elementsEqual(read) else { return false }
            }
        }
        return mistakes.count <= 1
    }

    /// Characters as the digits they were read from; `nil` when one of them isn't mistaken for a digit.
    private static func digits(readFrom units: [UInt16]) -> [UInt16]? {
        var result: [UInt16] = []
        for unit in units {
            if CharacterTable.shared.entries[Int(unit)] & CharacterTable.digit != 0 { result.append(UInt16(0x30 + CharacterTable.digitValue(unit))) }
            else if unit == 0x55 { result += [0x31, 0x31] }                         // U: two ones with their serifs run together
            else if let digit = digitLookalike(unit) { result.append(UInt16(0x30 + digit)) }
            else { return nil }
        }
        return result
    }

    private static func found(_ candidate: Candidate, on page: ScannedPage, value: Int) -> FoundPageNumber {
        let line = page.lines[Int(candidate.line)]
        let whole = candidate.form == .alone
        return FoundPageNumber(line: Int(candidate.line), range: whole ? line.range : Int(candidate.start)..<Int(candidate.end), value: value, isWholeLine: whole, isMisread: false, series: candidate.series)
    }

    /// Where on the page a run prints its numbers. Books are regular: a number that agrees with the count *and* stands where the others stand is the page number; one that merely agrees (a year, an entry in an index) is not. Kept separately for even and odd numbers, because left and right pages mirror each other.
    private struct Slots {
        var counts = [[Int]](repeating: [Int](repeating: 0, count: 12), count: 2)
        var totals = [0, 0]

        mutating func add(_ slot: Int, value: Int32) { counts[Int(value & 1)][slot] += 1 }
        /// Whether the numbering prints in `slot` at all, and not just this once. A few pages can't say: every one of them may be another case (left, right, a chapter's first).
        func isUsual(_ slot: Int) -> Bool { totals[0] + totals[1] < 5 || counts[0][slot] + counts[1][slot] >= 2 }
        /// The share of pages that have their number in `slot`; both sides count, the number's own side more.
        func share(_ slot: Int, value: Int32) -> Float {
            let side = Int(value & 1), other = 1 - side
            let own = totals[side] > 0 ? Float(counts[side][slot]) / Float(totals[side]) : 0
            let across = totals[other] > 0 ? Float(counts[other][slot]) / Float(totals[other]) : 0
            return max(own, across * 0.6)
        }
    }

    private static func resolve(_ run: Run, among runs: [Run], pages: [ScannedPage], candidates: [Candidate], firstCandidate: [Int], claimed: inout [Bool], into result: inout Result) {
        let step = run.key.step, series = run.key.series

        func matching(_ page: Int32, _ value: Int32) -> [Candidate] {
            candidates[firstCandidate[Int(page)]..<firstCandidate[Int(page) + 1]].filter { $0.series == series && $0.value == value }
        }

        // Where the numbers are, as a rule.
        var slots = Slots()
        var bothOnOnePage = 0
        for page in run.pages {
            var seen = 0
            for value in step.values(offset: run.key.offset, page: page) {
                let found = matching(page, value)
                guard !found.isEmpty else { continue }
                seen += 1
                slots.totals[Int(value & 1)] += 1
                for slot in Set(found.map(\.slot)) { slots.add(slot, value: value) }
            }
            if seen > 1 { bothOnOnePage += 1 }
        }
        let isSpread = bothOnOnePage * 5 >= run.pages.count * 2
        /// Of the two numbers a step of two allows on a page, the one of the side that was scanned: in a scan of the right-hand pages alone, every page could just as well have the even number before its own. With as many of either, the first.
        func usual(of values: [Int32]) -> Int32? { values.max { slots.totals[Int($0 & 1)] < slots.totals[Int($1 & 1)] } }

        let first = Int(run.pages.first!), last = Int(run.pages.last!)
        // A little past both ends as well: the first and last pages of a run are the ones whose number was misread, or they would have been in it.
        var low = first, high = last
        while low > 0, first - low < 3, !claimed[low - 1] { low -= 1 }
        while high + 1 < pages.count, high - last < 3, !claimed[high + 1] { high += 1 }

        for page in low...high {
            let values = step.values(offset: run.key.offset, page: Int32(page)).filter { $0 > 0 }
            var foundAny = false
            for value in values {
                // Best placed first.
                let options = matching(Int32(page), value).map { (candidate: $0, share: slots.share($0.slot, value: value)) }
                    .filter { option in
                        switch option.candidate.zone {
                        case .top, .bottom:
                            switch option.candidate.form {
                            case .alone: true
                            case .leading, .trailing: option.share >= 0.08 || option.candidate.rank <= 1
                            case .inner: option.share >= 0.2
                            }
                        // In the middle of the page only where this numbering is known to print there — the inner edges of a spread — or alone on its line.
                        case .interior: option.candidate.form == .alone ? (option.share >= 0.05 || isSpread) : (isSpread && option.share >= 0.15)
                        }
                    }
                    .sorted { ($0.share, $0.candidate.weight) > ($1.share, $1.candidate.weight) }
                guard let best = options.first else { continue }
                var number = found(best.candidate, on: pages[page], value: Int(value))
                number.isCertain = isCertain(best.candidate.slot, slots: slots)
                guard Self.add(number, to: &result.numbers[page]) else { continue }
                foundAny = true
                claimed[page] = true
                // Printed twice — at the top and again at the bottom — when that is what this numbering does. Never in the middle of a line: a text that mentions the page's own number, page after page, is still a text.
                if let again = options.dropFirst().first(where: { $0.candidate.zone != best.candidate.zone && $0.candidate.line != best.candidate.line && $0.candidate.form != .inner && $0.share >= 0.3 }) {
                    _ = Self.add(found(again.candidate, on: pages[page], value: Int(value)), to: &result.numbers[page])
                }
            }
            if series < 3, !foundAny || (isSpread && result.numbers[page].count < values.count) {
                var misread = values.filter { value in !result.numbers[page].contains { $0.value == Int(value) } }
                    .compactMap { misreadNumber($0, of: run, on: page, pages: pages, slots: slots) }
                if !isSpread, misread.count > 1 {
                    // One number on the page, and two it could be: the one it looks more like. "S7" is 57, and only one digit off 56, which was taken because it was looked for first.
                    let highest = misread.map { $0.score }.max()
                    let alike = misread.filter { $0.score == highest }
                    let value = usual(of: alike.map { Int32($0.found.value) })
                    misread = alike.filter { Int32($0.found.value) == value }
                }
                for (number, _) in misread {
                    guard (first...last).contains(page) || !isCloser(number, on: page, pages: pages, toOneOf: runs, than: run),
                          Self.add(number, to: &result.numbers[page]) else { continue }
                    foundAny = true
                    claimed[page] = true
                }
            }
            if (first...last).contains(page) || foundAny { result.expected[page] = isSpread ? values.map(Int.init) : usual(of: values).map { [Int($0)] } ?? [] }
        }
    }

    /// Puts a number to those of its page, unless its place is taken: the pages of one run can lie among those of another, and the two numbers of a spread be read from the same digits. What says its number goes before what was misread.
    private static func add(_ number: FoundPageNumber, to numbers: inout [FoundPageNumber]) -> Bool {
        if let taken = numbers.firstIndex(where: { $0.range.overlaps(number.range) }) {
            guard numbers[taken].isMisread, !number.isMisread else { return false }
            numbers.remove(at: taken)
        }
        numbers.append(number)
        return true
    }

    /// Whether a number that agrees with the count is certain where it stands. One in a place the numbering never uses otherwise may agree by chance: the "1" over chapter 1, on page 1 of a book numbered at the foot, or a table's row "7 1,250" at the end of page 7. (Alone at the foot it is certain anyway: that is where the first page of a chapter or an article has its number when the others have it at the top.)
    private static func isCertain(_ slot: Int, slots: Slots) -> Bool {
        slot == Int(Zone.bottom.rawValue) * 4 + Int(Form.alone.rawValue) || slots.isUsual(slot)
    }

    // MARK: Misread numbers

    /// A number as its characters, in the way a series writes it.
    private static func characters(of value: Int32, series: Int32) -> [UInt16] {
        let text = series == 0 ? String(value) : (series == 1 ? PageNumbering.romanNumeral(Int(value)).lowercased() : PageNumbering.romanNumeral(Int(value)))
        return Array(text.utf16)
    }

    /// Whether a misread number past the end of `run` looks more like the one that the numbering next to it has there. 460, two plates, "46]", 462: the first numbering would have a 463 there, one digit off, and the second one the 461 it is.
    private static func isCloser(_ number: FoundPageNumber, on index: Int, pages: [ScannedPage], toOneOf runs: [Run], than run: Run) -> Bool {
        func likeness(to value: Int32) -> Float {
            Self.likeness(of: number.range, on: pages[index], to: characters(of: value, series: run.key.series), isArabic: run.key.series == 0) ?? 0
        }
        let own = likeness(to: Int32(number.value))
        return runs.contains { other in
            other.key != run.key && other.key.series == run.key.series && index >= Int(other.pages.first!) - 3 && index <= Int(other.pages.last!) + 3
                && other.key.step.values(offset: other.key.offset, page: Int32(index)).contains { $0 > 0 && likeness(to: $0) > own }
        }
    }

    /// The number a page should carry, found as something that *looks* like it: "1O3", "l2", "7°", "1 6" — or one digit off ("108" where 103 belongs). With how good a match it is, likeness and place together.
    private static func misreadNumber(_ value: Int32, of run: Run, on index: Int, pages: [ScannedPage], slots: Slots) -> (found: FoundPageNumber, score: Float)? {
        let page = pages[index], series = run.key.series
        let expectedDigits = characters(of: value, series: series)
        let count = page.lines.count
        var best: (found: FoundPageNumber, score: Float)?

        for lineIndex in 0..<count where min(lineIndex, count - 1 - lineIndex) < edgeDepth {
            let line = page.lines[lineIndex]
            guard line.length <= longestHeadLine else { continue }
            let rank = min(lineIndex, count - 1 - lineIndex)
            let zone: Zone = lineIndex <= count - 1 - lineIndex ? .top : .bottom
            // Split on spaces, punctuation-only words included: "¥)" has no letter and no digit and is a page number all the same.
            let pieces = pieces(of: line, on: page)
            guard !pieces.isEmpty else { continue }

            func consider(_ range: Range<Int>, form: Form, closeness: Float) {
                let slot = Int(zone.rawValue) * 4 + Int(form.rawValue)
                let share = slots.share(slot, value: value)
                // Where the numbering never prints, only a perfect likeness counts.
                guard share >= 0.15 || (closeness >= 0.9 && rank <= 1) else { return }
                let score = closeness + share - 0.05 * Float(rank)
                guard best == nil || score > best!.score else { return }
                let whole = form == .alone
                // At the top, a number that is a digit off or a digit short is often a chapter's: 19 on page 190, 21 on page 211.
                let isCertain = isCertain(slot, slots: slots) && (closeness >= 0.8 || zone == .bottom)
                best = (FoundPageNumber(line: lineIndex, range: whole ? line.range : range, value: Int(value), isWholeLine: whole, isMisread: true, isCertain: isCertain, series: series), score)
            }

            // One piece, or two neighbors that a space came between ("1 6").
            for width in 1...2 where pieces.count >= width {
                for start in 0...(pieces.count - width) {
                    guard start == 0 || start + width == pieces.count else { continue }
                    let range = pieces[start].lowerBound..<pieces[start + width - 1].upperBound
                    guard let closeness = likeness(of: range, on: page, to: expectedDigits, isArabic: series == 0) else { continue }
                    let form: Form = pieces.count == width ? .alone : (start == 0 ? .leading : .trailing)
                    // "II" at the top of page 11 looks like the number, and is the chapter's. (At the foot no chapter has its number.)
                    if series == 0, zone == .top, isCapitalNumeral(range, on: page) { continue }
                    // One wrong digit is a different number unless the page is known to print its number right there — and a number that its neighbors carry too belongs to the header ("CHAPTER 22" on page 23).
                    if closeness < 0.8 {
                        guard slots.share(Int(zone.rawValue) * 4 + Int(form.rawValue), value: value) >= 0.25,
                              !repeats(range, atTop: zone == .top, on: index, pages: pages, run: run) else { continue }
                    }
                    consider(range, form: form, closeness: closeness)
                }
            }
        }
        return best
    }

    private static func pieces(of line: ScannedLine, on page: ScannedPage) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var start: Int?
        for position in line.range {
            if CharacterTable.shared.entries[Int(page.units[position])] & CharacterTable.space != 0 {
                if let begun = start { result.append(begun..<position); start = nil }
            } else if start == nil {
                start = position
            }
        }
        if let start { result.append(start..<Int(line.end)) }
        return result
    }

    /// Whether a piece is a Roman numeral in capitals, whatever punctuation is around it, without a digit in it.
    private static func isCapitalNumeral(_ range: Range<Int>, on page: ScannedPage) -> Bool {
        guard let word = page.word(from: range.lowerBound, limit: range.upperBound), word.digits == 0, word.end == range.upperBound else { return false }
        let text = page.string(word.core)
        return text.utf8.allSatisfy { $0 & 0x20 == 0 } && PageNumbering.value(ofRomanNumeral: text) != nil
    }

    /// Whether the same characters stand at the same edge of a neighboring page, and are not that page's own number: a 105 read as 106 comes right before 106.
    private static func repeats(_ range: Range<Int>, atTop: Bool, on index: Int, pages: [ScannedPage], run: Run) -> Bool {
        let text = pages[index].units[range]
        for other in [index - 2, index - 1, index + 1, index + 2] where pages.indices.contains(other) {
            let own = run.key.step.values(offset: run.key.offset, page: Int32(other)).map { Array(String($0).utf16) }
            if own.contains(where: { $0.elementsEqual(text) }) { continue }
            let lines = pages[other].lines
            for candidate in atTop ? lines.prefix(edgeDepth) : lines.suffix(edgeDepth) where candidate.length <= longestHeadLine {
                if pieces(of: candidate, on: pages[other]).contains(where: { pages[other].units[$0] == text }) { return true }
            }
        }
        return false
    }

    /// How much a piece of text looks like a number, 0…1; `nil`: not at all.
    private static func likeness(of range: Range<Int>, on page: ScannedPage, to expected: [UInt16], isArabic: Bool) -> Float? {
        guard range.count <= expected.count + 4 else { return nil }
        var read: [UInt16] = []
        var exactDigits = 0
        for position in range {
            let unit = page.units[position]
            let entry = CharacterTable.shared.entries[Int(unit)]
            if entry & CharacterTable.space != 0 { continue }
            // Punctuation around the number that could be read as a digit is, first of all, punctuation: "[42]".
            if isArabic {
                if entry & CharacterTable.digit != 0 {
                    read.append(UInt16(0x30 + CharacterTable.digitValue(unit)))
                    exactDigits += 1
                } else if let digit = digitLookalike(unit) {
                    read.append(UInt16(0x30 + digit))
                } else if unit == 0x55 {
                    read += [0x31, 0x31]
                } else if entry & CharacterTable.alphanumeric != 0 {
                    return nil
                }
            } else if entry & CharacterTable.alphanumeric != 0 {
                read.append(entry & CharacterTable.uppercase != 0 && expected[0] & 0x20 != 0 ? unit | 0x20 : unit)
            }
        }
        guard !read.isEmpty else { return nil }
        if read == expected { return exactDigits > 0 || !isArabic ? 1 : 0.85 }
        if !isArabic {
            // Roman numerals lose their strokes: "xiu" for xiii, "vn" for vii. Compared by strokes.
            return strokes(read) == strokes(expected) ? 0.9 : nil
        }
        // A bracket or a speck taken for a digit at either end.
        if read.count == expected.count + 1, exactDigits >= expected.count, read.dropFirst().elementsEqual(expected) || read.dropLast().elementsEqual(expected) { return 0.8 }
        if expected.count >= 3, read.count == expected.count - 1, exactDigits == read.count, expected.starts(with: read) || expected.dropFirst().elementsEqual(read) { return 0.6 }
        guard read.count == expected.count, expected.count >= 2, exactDigits >= expected.count - 1 else { return nil }
        let wrong = zip(read, expected).count { $0 != $1 }
        return wrong == 1 ? 0.6 : nil
    }

    /// The digit a character is mistaken for.
    static func digitLookalike(_ unit: UInt16) -> Int? {
        switch unit {
        case 0x6C, 0x49, 0x69, 0x131, 0x7C, 0x21, 0x5D, 0x5B, 0x6A, 0x4A, 0x2F: 1   // l I i ı | ! ] [ j J /
        case 0x4F, 0x6F, 0x51, 0x44, 0xB0, 0xBA: 0                                  // O o Q D ° º
        case 0x53, 0x73, 0x24, 0xA7: 5                                              // S s $ §
        case 0x42: 8                                                                // B
        case 0x5A, 0x7A: 2                                                          // Z z
        case 0x47, 0x62: 6                                                          // G b
        case 0x67, 0x71: 9                                                          // g q
        case 0x54, 0x3F: 7                                                          // T ?
        case 0x41, 0xA5: 4                                                          // A ¥
        default: nil
        }
    }

    /// A Roman numeral as the strokes it is drawn with: i is one, v and u and n are two, m three.
    private static func strokes(_ units: [UInt16]) -> [UInt8] {
        var result: [UInt8] = []
        for unit in units {
            switch unit | 0x20 {
            case 0x69, 0x6C, 0x6A, 0x31, 0x74, 0x72: result.append(1)               // i l j 1 t r
            case 0x76, 0x75, 0x6E, 0x79: result += [1, 1]                           // v u n y
            case 0x6D, 0x77: result += [1, 1, 1]                                    // m w
            case 0x78: result.append(2)
            case 0x63, 0x65: result.append(3)
            default: result.append(UInt8(truncatingIfNeeded: unit))
            }
        }
        return result
    }

    // MARK: Beside a header

    /// The page number next to a header that turned out to be stuck to the page's text ("THE WIND IN THE WILLOWS 43 to be resting…"): it stands at neither end of a line, so nothing looked at it. Only the number the page should have counts.
    ///
    /// And a number that was in doubt because of where it stands (`isCertain`) isn't any more when a header is beside it: Vision reads one page's header in three lines and the next one's in one. A number with something else beside it has to be on the header's own line, and that no chapter's ("CHAPTER 19").
    static func addNumbers(besides heads: [[FoundHead]], on pages: [ScannedPage], to result: inout Result) {
        for index in pages.indices where !heads[index].isEmpty {
            for position in result.numbers[index].indices where !result.numbers[index][position].isCertain && !result.expected[index].isEmpty {
                let number = result.numbers[index][position]
                result.numbers[index][position].isCertain = heads[index].contains { head in
                    guard head.evidence != .placed, abs(head.line - number.line) <= (number.isWholeLine ? 1 : 0) else { return false }
                    let words = pages[index].words(in: head.range, maximum: 3)
                    return words.count > 2 || !words.contains { isCounterWord($0, on: pages[index]) }
                }
            }
        }
        for index in pages.indices where !heads[index].isEmpty && !result.expected[index].isEmpty {
            let page = pages[index]
            for value in result.expected[index] where !result.numbers[index].contains(where: { $0.value == value }) {
                for head in heads[index] {
                    let line = page.lines[head.line]
                    let words = [page.word(from: head.range.upperBound, limit: Int(line.end)), page.word(before: head.range.lowerBound, limit: Int(line.start))].compactMap { $0 }
                    guard let word = words.first(where: { word in
                        guard word.isNumber, word.start - head.range.upperBound <= 3, head.range.lowerBound - word.end <= 3 else { return false }
                        return page.string(word.core) == String(value)
                    }) else { continue }
                    result.numbers[index].append(FoundPageNumber(line: head.line, range: word.range, value: value, isWholeLine: false, isMisread: false))
                    result.numbers[index].sort { $0.range.lowerBound < $1.range.lowerBound }
                    break
                }
            }
        }
    }

    // MARK: Single pages

    /// A page whose number belongs to no run because a scan is missing or doubled on both sides of it: 88, (89 wasn't scanned), 90, 91… One page is no sequence, but next to one, a number where that sequence prints its numbers, and only a few off, is.
    private static func findStragglers(pages: [ScannedPage], runs: [Run], candidates: [Candidate], firstCandidate: [Int], claimed: inout [Bool], into result: inout Result) {
        for run in runs where run.key.step == .one && run.pages.count >= 4 {
            /// Where the run's own numbers are, on either side of the book.
            var slots: [Int: Int] = [:]
            for page in run.pages {
                let value = run.key.offset + page
                if let best = candidates[firstCandidate[Int(page)]..<firstCandidate[Int(page) + 1]].filter({ $0.series == run.key.series && $0.value == value }).max(by: { $0.weight < $1.weight }) { slots[best.slot, default: 0] += 1 }
            }
            for (from, step) in [(Int(run.pages.first!) - 1, -1), (Int(run.pages.last!) + 1, 1)] {
                var page = from
                while pages.indices.contains(page), abs(page - from) < 3, !claimed[page] {
                    let expected = run.key.offset + Int32(page)
                    if let found = candidates[firstCandidate[page]..<firstCandidate[page + 1]].filter({ candidate in
                        !candidate.isOther && candidate.series == run.key.series && candidate.zone != .interior && candidate.rank <= 2 && abs(candidate.value - expected) <= 4 && slots[candidate.slot, default: 0] * 5 >= run.pages.count
                    }).max(by: { $0.weight < $1.weight }) {
                        claimed[page] = true
                        result.numbers[page].append(self.found(found, on: pages[page], value: Int(found.value)))
                    }
                    page += step
                }
            }
        }
        // Pages picked from all over a book — 12, 13, 45, 78, 79 — go up without counting: a number alone at the edge that lies between the ones before and after it.
        let isEdge: (Candidate) -> Bool = { !$0.isOther && $0.series == 0 && $0.form == .alone && $0.zone != .interior && $0.rank <= 1 }
        for page in pages.indices where !claimed[page] {
            guard let before = result.numbers[..<page].last(where: { !$0.isEmpty })?.last, let after = result.numbers[(page + 1)...].first(where: { !$0.isEmpty })?.first,
                  let found = candidates[firstCandidate[page]..<firstCandidate[page + 1]].filter(isEdge).first(where: { Int($0.value) > before.value && Int($0.value) < after.value }) else { continue }
            claimed[page] = true
            result.numbers[page].append(self.found(found, on: pages[page], value: Int(found.value)))
        }
    }

    // MARK: Without a sequence

    /// Numbers that nothing confirms: a single page, or pages picked from all over a book (12, 45, 78). A number alone on the outermost line counts when it is written as page numbers are ("Page 42", "- 42 -"), when there is next to nothing else to compare with, or when most pages have one in the same place and they go up.
    private static func findUnsequenced(pages: [ScannedPage], candidates: [Candidate], into result: inout Result) {
        guard !pages.isEmpty else { return }
        var foot: [Candidate] = [], top: [Candidate] = []
        for candidate in candidates where !candidate.isOther && candidate.form == .alone && candidate.rank <= 1 && candidate.zone != .interior && candidate.series != 2 {
            if candidate.zone == .top { top.append(candidate) } else { foot.append(candidate) }
        }
        // The edge that has more of them first; with as many at both, the foot: what stands at the top may be a chapter's.
        for slot in top.count > foot.count ? [top, foot] : [foot, top] {
            // One per page, the outermost.
            var perPage: [Candidate] = []
            for candidate in slot.sorted(by: { ($0.page, $0.rank) < ($1.page, $1.rank) }) where perPage.last?.page != candidate.page { perPage.append(candidate) }
            let ascending = zip(perPage, perPage.dropFirst()).count { $0.value < $1.value }
            let areYears = perPage.allSatisfy { (1400...2100).contains($0.value) }
            let isRegular = !areYears && perPage.count >= 3 && perPage.count * 10 >= pages.count * 6 && ascending * 10 >= (perPage.count - 1) * 8
            var accepted: [(Candidate, isCertain: Bool)] = []
            for candidate in perPage {
                let line = pages[Int(candidate.page)].lines[Int(candidate.line)]
                let isDecorated = line.length > Int(candidate.end - candidate.start) || isInDashesOrBrackets(candidate, on: pages[Int(candidate.page)])
                if isRegular || (isDecorated && !areYears) { accepted.append((candidate, true)) }
                else if pages.count <= 3, candidate.value < 1000, candidate.rank == 0 { accepted.append((candidate, false)) }
            }
            guard !accepted.isEmpty else { continue }
            for (candidate, isCertain) in accepted where result.numbers[Int(candidate.page)].isEmpty {
                var number = found(candidate, on: pages[Int(candidate.page)], value: Int(candidate.value))
                number.isCertain = isCertain
                result.numbers[Int(candidate.page)] = [number]
            }
        }
    }

    /// "- 42 -", "[42]", "(42)": something on both sides of the number.
    private static func isInDashesOrBrackets(_ candidate: Candidate, on page: ScannedPage) -> Bool {
        let first = page.units[Int(candidate.start)], last = page.units[Int(candidate.end) - 1]
        let table = CharacterTable.shared.entries
        return table[Int(first)] & CharacterTable.alphanumeric == 0 && table[Int(last)] & CharacterTable.alphanumeric == 0
    }
}
