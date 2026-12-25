//
//  DocumentStructure.swift
//  MultiScan
//
//  What is on the pages of a project besides its text: page numbers, running heads and feet, footnotes. This is the model behind Smart Cleanup, and behind everything else that needs to tell a page's text from what was printed around it: chapter and project titles (`ChapterTitleSuggester`, `ProjectTitleSuggester`), the Digest's reading flow (`DigestComposer`), and what pages are called once their printed numbers were detected (`PageNumberDetector`).
//
//  ## The idea: pages explain each other
//  Looked at alone, a page doesn't say what its lines are. "1941" at the top can be a page number, a year or a chapter; "HAMLET." a header or a speaker. Next to its neighbors it does. So nothing here is decided by what a line looks like, only by how it goes on from page to page:
//  - a **page number** is part of a count that runs through the pages (`PageNumberFinder`);
//  - a **running head** is the same words at the edge of page after page, with nothing but other such things between them and the edge (`RunningHeadFinder`);
//  - a **footnote** is a marker that continues the count of the notes before it and that the text above refers to (`FootnoteFinder`).
//  What the neighbors establish then helps where a page was read badly: the number that must be there is recognized in "1O3" or "7°", a header in three pieces or stuck to the first paragraph, a note's marker in "&".
//
//  ## Three kinds of text
//  The pages may have been read by Vision, by Apple Intelligence or by another model, and corrected by hand, and each fails in its own way:
//  - *Vision* breaks a header into several lines, runs a paragraph into one, damages superscripts, and sometimes attaches the header to the text;
//  - *models* write what they read cleanly, but leave out a header or a footnote now and then, run the notes together, and write a superscript as "¹", "<sup>1</sup>" or "[^1]" (MultiScan stores a model's `* note` as "• note");
//  - after *Remove Line Breaks* a page is one line.
//  All of them come as plain strings, and the same code reads them all.
//
//  ## Order
//  Page numbers first: they need nothing. Then running heads, which are judged by their place beside the numbers. Then the numbers once more, where a header was found in the middle of a line. Footnotes last, in what is left. `ScannedPage` (PageTextScan.swift) reads every page once for all of them.
//
//  ## Certain and likely
//  `isCertain` divides what plainly is page furniture from what merely looks like it (a line two pages happen to begin with, "Amen." at the end of every hymn, a chapter's "19" at the top of page 190, the name under every letter). Smart Cleanup offers both, since a person decides. What acts without asking takes only the certain: the Digest leaves nothing out on a guess.
//
//  ## Speed
//  Every step is linear in the text: candidates are compared with those of the pages nearby, never with the whole document. That is why the analysis can simply run again after every edit, and there is no incremental version of it to keep right. (Optimized, on an M5 Pro: a 660-page book in 22 ms, 1,400 pages in 70. The analysis before this one compared all lines with each other and took 3.4 seconds for the first.) A Debug build takes many times as long.
//
//  ## Changing it
//  It was tuned on ten scanned books (7,100 pages: novels, histories with notes, a play, a dictionary, a Bible, law reports, an army manual, in English, French and Spanish), on 335 of their pages as Vision reads them and about 170 as Apple Intelligence and a local model do, and on things that are not books — invoices, a diary, lessons, slides. `DocumentStructureTests` has the cases that decided the rules. Most of them pull in two directions: before loosening one, look for the test that made it tight.
//
//  Pure and `nonisolated`. Positions are UTF-16 offsets into the text that was given in.
//

import Foundation

// MARK: - Results

nonisolated struct DocumentStructure: Sendable, Equatable {
    /// One page's text, as the analysis takes it.
    struct Source: Sendable {
        var pageNumber: Int
        var text: String
    }

    /// Every page, in order — also those with nothing on them but text.
    private(set) var pages: [PageStructure] = []
    /// The texts that run along the top or the bottom of several pages.
    private(set) var runningTexts: [RunningText] = []

    subscript(page pageNumber: Int) -> PageStructure? {
        var low = 0, high = pages.count
        while low < high {
            let middle = (low + high) / 2
            if pages[middle].pageNumber < pageNumber { low = middle + 1 } else { high = middle }
        }
        return low < pages.count && pages[low].pageNumber == pageNumber ? pages[low] : nil
    }
}

/// What was found on one page.
nonisolated struct PageStructure: Sendable, Equatable {
    var pageNumber: Int
    /// Page numbers and running heads, in the order they stand on the page.
    var furniture: [PageFurniture] = []
    /// The page's footnotes, in order.
    var footnotes: [Footnote] = []
    /// The page's number as it is printed there, where that is certain. What pages are called goes by it (`PageNumberDetector`).
    var printedNumber: PrintedNumber?

    /// What a continuous text leaves out (see "Certain and likely" in the file comment).
    ///
    /// Not where there is more of it than a header has: with the same four or five lines at the top of every page, the project is a stack of forms or letters, and those lines are what they say.
    var outsideReadingFlow: [PageFurniture] {
        let heads = furniture.filter { !$0.isPageNumber && $0.isCertain }
        let isForm = Set(heads.filter(\.isAtTop).map(\.line)).count > 3 || Set(heads.filter { !$0.isAtTop }.map(\.line)).count > 3
        return furniture.filter { $0.isCertain && ($0.isPageNumber || !isForm) }
    }
}

/// A page number, or a running head or foot, where it stands on its page.
nonisolated struct PageFurniture: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        /// The number, as the pages around it say it is. The page may say something else (`text`): numbers are misread.
        case pageNumber(Int)
        /// Index into `DocumentStructure.runningTexts`; `nil` for a header no other page has.
        case runningText(Int?)
    }
    var kind: Kind
    /// As it is written on the page. A page number has the brackets or dashes around it with it, and the word "Page".
    var text: String
    /// Where it is in the page's text.
    var range: NSRange
    /// What stands around it on its line, a couple of words each way; empty where the line begins or ends with it. With `text`, that is how it is found again in a text that has changed since (`TextManipulationService.removalRanges`): what doesn't match exactly any more isn't touched.
    var before = ""
    var after = ""
    /// Which of the page's lines it is on (lines that have something on them, from 0).
    var line: Int
    var isAtTop: Bool
    var isCertain: Bool
    /// How much text there is behind it on its page. With where it begins, this tells it from another line with the same words when the page was edited in between (`SmartCleanupOption.asOffered(by:)`).
    var lengthAfter = 0
    /// How many other lines of its page begin or end with the same words. One fewer than there were, and it may be this one that is gone, and another that stands in its place (`SmartCleanupOption.asOffered(by:)`).
    var copies = 0

    /// How much of `before` and `after` is kept.
    static let contextLength = 24

    var isPageNumber: Bool {
        if case .pageNumber = kind { true } else { false }
    }
}

/// A text that runs along the top or the bottom of several pages: a book's title on the left, the chapter's on the right.
nonisolated struct RunningText: Sendable, Equatable {
    /// Whether `title` is what something is called, and doesn't only say what kind of part it is ("Chapter", of "Chapter 3").
    var isName: Bool {
        title.count >= 3 && !RunningHeadFinder.chapterWords.contains(title.lowercased())
    }

    /// How it reads. A number that changes from page to page is an ellipsis: "CHAP. … OF THE ROMAN EMPIRE".
    var text: String
    /// The longest stretch of it that is the same on every page: "OF THE ROMAN EMPIRE". What a title can be made of.
    var title: String
    /// The pages it runs on, by number, ascending. Left and right pages have different ones, so there are gaps.
    var pages: [Int]
    /// The pages on which the same words are the title itself — a chapter's opening page, the title page — and not a copy of it. More than one where the text is numbered: "Chapter 1", "Chapter 2" are one text. They are not in `pages`: cleaning up the copies leaves the originals alone.
    var openingPages: [Int]
    var isAtTop: Bool
    var isCertain: Bool
}

/// A footnote.
nonisolated struct Footnote: Sendable, Equatable {
    /// As the notes are counted: "12", "*", "b".
    var label: String
    /// For a numbered note.
    var number: Int?
    /// The whole note, from its marker to where the next one begins or the notes end. It can go over several lines.
    var range: NSRange
    /// Its marker. Empty for the rest of a note from the page before.
    var marker: NSRange
    /// Where the page's text refers to it. `nil`: that wasn't found — superscripts are the first thing to be misread.
    var reference: NSRange?
    /// The marker doesn't say `label`; the notes before and after it do.
    var isMisread: Bool
    /// The rest of the last note of an earlier page.
    var isContinuation: Bool
}

// MARK: - Analysis

nonisolated extension DocumentStructure {
    /// Finds everything there is to find on `sources`, which are in page order.
    /// - Parameter smallPrint: for pages whose picture has been looked at, where in the text the smaller type at the foot begins (`SmallPrint`). It shows what the text can't: the rest of a footnote from the page before, which has no marker.
    static func analyze(_ sources: [Source], smallPrint: [Int: Int] = [:]) -> DocumentStructure {
        let scanned = sources.map { ScannedPage(pageNumber: $0.pageNumber, text: $0.text) }
        var numbers = PageNumberFinder.find(in: scanned)
        let heads = RunningHeadFinder.find(in: scanned, numbers: numbers)
        PageNumberFinder.addNumbers(besides: heads.heads, on: scanned, to: &numbers)

        var structure = DocumentStructure()
        structure.runningTexts = heads.texts.map { text in
            RunningText(
                text: text.display, title: text.core, pages: text.pages.map { scanned[$0].pageNumber },
                openingPages: text.openings.map { scanned[$0].pageNumber }, isAtTop: text.isAtTop, isCertain: text.isCertain
            )
        }
        let furniture: [[PageFurniture]] = scanned.indices.map { index in
            let page = scanned[index]
            func piece(_ kind: PageFurniture.Kind, _ range: Range<Int>, line: Int, isCertain: Bool) -> PageFurniture {
                let whole = page.lines[line].range
                let units = page.units[range]
                let copies = page.lines.indices.count { other in
                    guard other != line else { return false }
                    let text = page.units[page.lines[other].range]
                    return text.starts(with: units) || text.suffix(units.count).elementsEqual(units)
                }
                return PageFurniture(
                    kind: kind, text: page.string(range), range: NSRange(range),
                    before: page.string(max(whole.lowerBound, range.lowerBound - PageFurniture.contextLength)..<range.lowerBound),
                    after: page.string(range.upperBound..<min(whole.upperBound, range.upperBound + PageFurniture.contextLength)),
                    line: line, isAtTop: line * 2 < page.lines.count, isCertain: isCertain,
                    lengthAfter: page.units.count - range.upperBound, copies: copies
                )
            }
            let pieces = numbers.numbers[index].map { piece(.pageNumber($0.value), $0.range, line: $0.line, isCertain: $0.isCertain) }
                + heads.heads[index].map { piece(.runningText($0.text >= 0 ? $0.text : nil), $0.range, line: $0.line, isCertain: $0.text < 0 || heads.texts[$0.text].isCertain) }
            return pieces.sorted { $0.range.location < $1.range.location }
        }
        let notes = FootnoteFinder.find(
            in: scanned,
            furniture: furniture.map { $0.map { $0.range.lowerBound..<$0.range.upperBound } },
            seams: scanned.indices.map { seam(numbers: numbers.numbers[$0], heads: heads.heads[$0]) },
            smallPrint: scanned.map { smallPrint[$0.pageNumber] }
        )
        structure.pages = scanned.indices.map { index in
            PageStructure(pageNumber: scanned[index].pageNumber, furniture: furniture[index], footnotes: notes[index].map { note in
                Footnote(label: note.label, number: note.number, range: NSRange(note.range), marker: NSRange(note.marker), reference: note.reference.map { NSRange($0) }, isMisread: note.isMisread, isContinuation: note.isContinuation)
            }, printedNumber: numbers.printedNumber(on: index))
        }
        return structure
    }

    /// The analysis of a project's export cache.
    static func analyze(_ cache: TextExportCache) -> DocumentStructure {
        analyze(cache.pages.sorted { $0.pageNumber < $1.pageNumber }.map { Source(pageNumber: $0.pageNumber, text: $0.plainText) })
    }

    /// The analysis of an encoded export cache, off the main actor. `nil` when it can't be read or no longer matches the pages.
    @concurrent
    static func analysis(ofCache data: Data, fingerprints: [Int: Date]) async -> DocumentStructure? {
        guard let cache = TextExportCacheService.decodeCache(from: data),
              TextExportCacheService.isFresh(cache, against: fingerprints) else { return nil }
        return analyze(cache)
    }

    /// On a scan that shows two pages, the line the second one begins with. Such a scan has two page numbers, one after the other.
    private static func seam(numbers: [FoundPageNumber], heads: [FoundHead]) -> Int? {
        guard let first = numbers.first, let second = numbers.last, second.value == first.value + 1, second.line > first.line else { return nil }
        // Printed at the foot, the first number is the end of the first page; at the top, the second one is the beginning of the second, with whatever header stands over it.
        if first.line >= RunningHeadFinder.edgeDepth { return first.line + 1 }
        var line = second.line
        while line - 1 > first.line, heads.contains(where: { $0.line == line - 1 }) { line -= 1 }
        return line
    }
}
