//
//  DocumentStructureTests.swift
//  MultiScanTests
//
//  What is on the pages besides their text: page numbers, running heads and footnotes. Each test is a case that decided a rule — most come from real scans, as Vision or a model read them — and most rules have two tests that pull in opposite directions: something that must be found, and something that looks just like it and must not be.
//

import Foundation
import Testing
@testable import MultiScan

// MARK: - Helpers

private func analyze(_ texts: [String], smallPrint: [Int: Int] = [:]) -> DocumentStructure {
    DocumentStructure.analyze(texts.enumerated().map { DocumentStructure.Source(pageNumber: $0.offset + 1, text: $0.element) }, smallPrint: smallPrint)
}

/// A page of prose with `top` above it and `foot` below.
private func page(_ number: Int, top: [String] = [], foot: [String] = [], sentences: Int = 4) -> String {
    (top + Fixtures.prose(number, sentences: sentences) + foot).joined(separator: "\n")
}

private extension DocumentStructure {
    /// The page numbers found, page by page.
    var numbers: [[Int]] {
        pages.map { page in page.furniture.compactMap { if case .pageNumber(let value) = $0.kind { value } else { nil } } }
    }

    /// The headers found, page by page, as they are written there.
    var heads: [[String]] {
        pages.map { page in page.furniture.filter { !$0.isPageNumber }.map(\.text) }
    }

    /// The footnotes found, page by page, by what they are called.
    var notes: [[String]] { pages.map { $0.footnotes.map(\.label) } }

    func running(_ text: String) -> RunningText? { runningTexts.first { $0.text == text } }
}

// MARK: - Page numbers

/// The first lines of seven pages each, with a number that goes up and isn't the page's.
private nonisolated let countedThings: [(kind: String, tops: [[String]])] = {
    func tops(_ line: (Int) -> [String]) -> [[String]] { (1...7).map(line) }
    var things: [(kind: String, tops: [[String]])] = []
    things.append(("an invoice", tops { ["ACME CORP", "Invoice No. \(1000 + $0)"] }))
    things.append(("an invoice in French", tops { ["ACME SARL", "N\u{B0} \(400 + $0)"] }))
    things.append(("an order", tops { ["Order #\(400 + $0)"] }))
    things.append(("a diary", tops { ["January \($0 + 4)"] }))
    things.append(("a diary in Spanish", tops { ["\($0 + 4) de enero"] }))
    things.append(("a lesson", tops { ["Lesson \($0)"] }))
    things.append(("a question", tops { ["\($0). What did they say about the accounts?"] }))
    things.append(("a year", tops { ["\(1940 + $0)"] }))
    return things
}()

@Suite("Page numbers")
struct PageNumberTests {
    /// The same count at the foot of every page — and beside it all the numbers that are something else: a year at the end of a page, a chapter's number over it, prices, a count in the text.
    @Test func whatCountsThePagesIsThePageNumber() {
        var texts = (1...12).map { page($0, foot: ["\($0 + 40)"]) }
        texts[2] = page(3, top: ["CHAPTER 7"], foot: ["43"])
        texts[4] = page(5, foot: ["Boston, 1887", "45"])
        texts[6] = page(7, top: ["12 bundles were delivered."], foot: ["47"])
        let structure = analyze(texts)
        #expect(structure.numbers == (1...12).map { [$0 + 40] })
        #expect(structure.pages.allSatisfy { page in page.furniture.allSatisfy { $0.isCertain } })
    }

    /// A history mentions one year on one page and the next on the next. The first version of Smart Cleanup took such numbers for page numbers and offered to remove them from the whole document.
    @Test func numbersInTheTextAreNotPageNumbers() {
        let texts = (0..<8).map { index in
            let prose = Fixtures.prose(index, sentences: 6)
            var lines = [prose[0], prose[1].dropLast() + " in \(1941 + index).", "All of \(101 + index) " + prose[2].lowercased(), prose[3], prose[4], prose[5]]
            lines.swapAt(1, 1 + index % 4)
            return lines.joined(separator: "\n")
        }
        #expect(analyze(texts).numbers.allSatisfy { $0.isEmpty })
        // A magazine has its number between the same words every time.
        #expect(analyze((1...8).map { page($0, foot: ["www.example.com   \($0 + 40)   March 2020"]) }).numbers == (41...48).map { [$0] })
    }

    /// An army manual prints the number of the paragraph at the top of the page and the page's at the foot.
    @Test func paragraphNumbersAtTheTopAreNotThePages() {
        let paragraphs = ["8", "8", "8", "8-9", "9", "9", "9-10", "10"]
        let texts = paragraphs.enumerated().map { page($0.offset, top: [$0.element, "U. S. RIFLE, CALIBER .30, M1"], foot: ["\($0.offset + 10)"]) }
        let structure = analyze(texts)
        #expect(structure.numbers == (10...17).map { [$0] })
        // Nor is the caliber.
        #expect(structure.running("U. S. RIFLE, CALIBER .30, M1")?.pages == Array(1...8))
        // On two pages the paragraph's number isn't a chapter's either: nothing runs on after it.
        let few = analyze([page(1, foot: ["2"]), page(2, top: ["U. S. RIFLE, CALIBER .30, M1", "5-8"], foot: ["3"]), page(3, top: ["8", "U. S. RIFLE, CALIBER .30, M1"], foot: ["4"])])
        #expect(few.running("U. S. RIFLE, CALIBER .30, M1")?.pages == [2, 3])
    }

    /// The pages around it say what a number must be, whatever became of it: letters for digits, a space inside, a digit off, a bracket that isn't there.
    @Test func aMisreadNumberIsKnownByItsNeighbors() {
        var feet = (98...112).map(String.init)
        feet[2] = "l00"
        feet[5] = "108"     // 103
        feet[7] = "1O5"
        feet[8] = "1 06"
        feet[12] = "11°"    // 110
        let structure = analyze(feet.enumerated().map { page($0.offset, foot: [$0.element]) })
        #expect(structure.numbers == (98...112).map { [$0] })
        #expect(structure.pages[5].furniture.map(\.text) == ["108"])
        #expect(structure.pages.allSatisfy { page in page.furniture.allSatisfy { $0.isCertain } })
    }

    /// Beside a header as well, where another number that is one off belongs to the header — at either end of a page, however long that is.
    @Test(arguments: [false, true]) func theChaptersNumberInAHeaderIsNotAMisreadOne(atFoot: Bool) {
        let texts = (20...29).map { number in
            let line = [number == 23 ? "CHAPTER 22" : "CHAPTER 22 \(number)"]
            return atFoot ? page(number, foot: line, sentences: 12) : page(number, top: line, sentences: 12)
        }
        let structure = analyze(texts)
        #expect(structure.numbers[3].isEmpty)
        #expect(structure.heads[3] == ["CHAPTER 22"])
        #expect(structure.numbers[4] == [24])
        // A number misread as the next page's is still that page's own.
        let next = analyze((98...112).map { page($0, foot: [$0 == 105 ? "106" : "\($0)"], sentences: 12) })
        #expect(next.numbers == (98...112).map { [$0] })
    }

    /// The numbers alone at the top, and none there on the pages where chapters open: what stands in their place is the chapter's. "I" on page 1 and "II" on page 11 look like the number misread, and with it beside it the title would be a header.
    @Test func aChaptersNumeralIsNotTheMisreadPageNumber() throws {
        let chapters = [(1, "I", "THE RIVER BANK"), (11, "II", "THE OPEN ROAD"), (25, "III", "THE WILD WOOD")]
        let texts = (1...40).map { number in
            let chapter = chapters.last { $0.0 <= number }!
            return page(number, top: number == chapter.0 ? [chapter.1, chapter.2] : [number == 21 ? "2l" : "\(number)", number % 2 == 0 ? "THE WIND IN THE WILLOWS" : chapter.2])
        }
        let structure = analyze(texts)
        for (opening, _, title) in chapters {
            #expect(structure.pages[opening - 1].furniture.isEmpty, "\(title)")
            #expect(try #require(structure.running(title)).openingPages == [opening])
        }
        #expect(structure.numbers == (1...40).map { [1, 11, 25].contains($0) ? [] : [$0] })
        // At the foot there are no chapters, and "II" is what became of 11.
        #expect(analyze((1...20).map { page($0, foot: [$0 == 11 ? "II" : "\($0)"]) }).numbers == (1...20).map { [$0] })
    }

    /// Chapter 19 begins on page 190, 20 on 200, 21 on 211. Offered, as the page number may have lost a digit; but nothing takes it out unasked, and the title under it is a title.
    @Test func aChaptersNumberThatLooksLikeThePagesIsOnlyLikely() {
        var starts: [Int: Int] = [:]
        for chapter in 1...25 { starts[(chapter - 1) * 21 / 2 + 1] = chapter }
        let structure = analyze((1...260).map { number in
            page(number, top: starts[number].map { ["\($0)", "How Matter \(PageNumbering.romanNumeral($0)) Was Settled"] } ?? ["\(number)", "THE GREAT BOOK"])
        })
        let doubtful = structure.pages.filter { page in page.furniture.contains { !$0.isCertain } }
        #expect(doubtful.map(\.pageNumber) == [190, 200, 211, 221, 232, 242, 253])
        for number in starts.keys where number > 1 { #expect(structure.pages[number - 1].outsideReadingFlow.isEmpty, "page \(number)") }
        // Beside the header the number is the page's, whatever became of it.
        let misread = analyze((98...112).map { page($0, top: ["\($0 == 103 ? 108 : $0)", "THE GREAT BOOK"]) })
        #expect(misread.numbers == (98...112).map { [$0] })
        #expect(misread.pages[5].outsideReadingFlow.map(\.text) == ["108", "THE GREAT BOOK"])
    }

    /// A number can agree with the count by chance. Where the book never prints one otherwise, that is likely: the "1" over chapter 1, a row of a table.
    @Test func aNumberInAnUnusualPlaceIsOnlyLikely() {
        var texts = (1...30).map { page($0, foot: ["\($0)"]) }
        texts[0] = page(1, top: ["1", "The River Bank"])
        texts[6] = page(7, foot: ["7 1,250"])
        let structure = analyze(texts)
        #expect(structure.pages[0].outsideReadingFlow.isEmpty)
        #expect(structure.pages[6].outsideReadingFlow.isEmpty)
        #expect(structure.pages[1].outsideReadingFlow.map(\.text) == ["2"])
        // The first page of an article has its number at the foot, and the others at the top.
        let article = analyze((41...50).map { $0 == 41 ? page($0, top: ["On Tide Tables"], foot: ["41"]) : page($0, top: ["\($0)"]) })
        #expect(article.pages.allSatisfy { page in page.outsideReadingFlow.map(\.text) == ["\(page.pageNumber + 40)"] })
    }

    /// Two numbers on a line are "4 of 9" only when something says so.
    @Test func aSecondNumberIsNotPartOfThePageNumber() {
        // A table's last row, with the page's own number below it.
        #expect(analyze((1...12).map { page($0, foot: $0 == 7 ? ["7 1,250", "7"] : ["\($0)"]) }).pages[6].furniture.map(\.text) == ["7"])
        // Page and year on the left, year and page on the right.
        let years = analyze((40...51).map { page($0, top: [$0 % 2 == 0 ? "\($0) 1887" : "1887 \($0)"]) })
        #expect(years.pages.map { $0.furniture.filter(\.isPageNumber).map(\.text) } == (40...51).map { ["\($0)"] })
        // The foot of a scan of two pages.
        let spreads = analyze((0..<8).map { page($0, foot: ["\(2 * $0 + 44)    \(2 * $0 + 45)"]) })
        #expect(spreads.pages.map { $0.furniture.map(\.text) } == (0..<8).map { ["\(2 * $0 + 44)", "\(2 * $0 + 45)"] })
        #expect(analyze((1...9).map { page($0, foot: ["\($0) / 9"]) }).pages.map { $0.furniture.map(\.text) } == (1...9).map { ["\($0) / 9"] })
    }

    @Test func frontMatterHasItsOwnNumbers() {
        let roman = ["v", "vi", "vii", "viii", "ix", "x", "xi"]
        let structure = analyze(roman.enumerated().map { page($0.offset, foot: [$0.element]) } + (1...8).map { page($0 + 20, foot: ["\($0)"]) })
        #expect(structure.numbers == ((5...11).map { [$0] } + (1...8).map { [$0] }))
    }

    /// A scan left out, one made twice, a chapter that opens without a number: the count goes on.
    @Test func aCountSurvivesMissingAndDoubledScans() {
        let printed: [Int?] = [30, 31, 32, 33, 35, 36, 37, 37, 38, nil, 40, 41, 42]
        let structure = analyze(printed.enumerated().map { page($0.offset, foot: $0.element.map { ["\($0)"] } ?? []) })
        #expect(structure.numbers == printed.map { $0.map { [$0] } ?? [] })
    }

    /// A scan of facing pages has two numbers, the second in the middle of the text.
    @Test func aScanOfTwoPagesHasTwoNumbers() {
        let texts = (0..<6).map { index in
            page(index, top: ["\(2 * index + 40)", "THE GREAT BOOK"]) + "\n" + page(index + 30, top: ["THE WILD WOOD", "\(2 * index + 41)"])
        }
        let structure = analyze(texts)
        #expect(structure.numbers == (0..<6).map { [2 * $0 + 40, 2 * $0 + 41] })
        #expect(structure.heads == Array(repeating: ["THE GREAT BOOK", "THE WILD WOOD"], count: 6))
    }

    /// Everything here goes up by one from page to page and is what its page is about.
    @Test(arguments: countedThings)
    func otherThingsAreCountedToo(kind: String, tops: [[String]]) {
        let structure = analyze(tops.enumerated().map { page($0.offset, top: $0.element) })
        #expect(structure.numbers.allSatisfy { $0.isEmpty }, "\(kind)")
        #expect(structure.heads.allSatisfy { heads in !heads.contains { $0.contains { $0.isNumber } } }, "\(kind)")
        // With real page numbers below, those are found.
        #expect(analyze(tops.enumerated().map { page($0.offset, top: $0.element, foot: ["\($0.offset + 21)"]) }).numbers == (21...27).map { [$0] }, "\(kind)")
    }

    /// "APPENDIX 63" reads like "Appendix 5" — but it goes on with the book's own count.
    @Test func aCountedWordCanStandBesideThePageNumber() {
        let texts = (50...70).map { page($0, top: [$0 < 60 ? "THE GREAT BOOK \($0)" : "APPENDIX \($0)"]) }
        #expect(analyze(texts).numbers == (50...70).map { [$0] })
    }

    @Test(arguments: [
        (1...9).map { "Page \($0) of 9" }, (1...9).map { "- \($0) -" }, (1...9).map { "[\($0)]" }, (1...9).map { "Seite \($0)" }, (1...9).map { "Slide \($0)" },
        (1...9).map { "第\($0)頁" }, ["１", "２", "３", "４", "５", "６", "７", "８", "９"], ["١", "٢", "٣", "٤", "٥", "٦", "٧", "٨", "٩"]
    ])
    func aPageNumberIsWrittenInManyWays(written: [String]) {
        let structure = analyze(written.enumerated().map { page($0.offset, foot: [$0.element]) })
        #expect(structure.numbers == (1...9).map { [$0] }, "\(written[3])")
        // All of it is the page number, not the digits alone.
        #expect(structure.pages.map { $0.furniture.map(\.text) } == written.map { [$0] }, "\(written[3])")
    }

    /// A handful of pages from the middle of a book, the number alone on the left and beside the header on the right, or alone there as well: whether a header's line is read as one varies.
    @Test func aFewPagesAreEnough() {
        let tops = [["THE MIND-STUFF THEORY. 167"], ["168", "PSYCHOLOGY."], ["THE MIND-STUFF THEORY. 169"], ["170", "PSYCHOLOGY."], ["THE MIND-STUFF THEORY.", "171"], ["172", "PSYCHOLOGY."]]
        let structure = analyze(tops.enumerated().map { page($0.offset, top: $0.element) })
        #expect(structure.numbers == (167...172).map { [$0] })
        #expect(structure.heads == (0..<6).map { [$0 % 2 == 0 ? "THE MIND-STUFF THEORY." : "PSYCHOLOGY."] })
    }

    /// Some models put a line's gaps into its text, as spaces or tabs. The line isn't longer for it.
    @Test(arguments: [" ", "\t", "\u{A0}"]) func aWideGapIsAGap(space: String) {
        let gap = String(repeating: space, count: 140)
        let texts = (314...323).map { page($0, top: [$0 % 2 == 0 ? "\($0)\(gap)DEMOCRACY IN AMERICA" : "WHAT MODERATES THE TYRANNY OF THE MAJORITY\($0 == 317 ? gap : " ")\($0)"]) }
        let structure = analyze(texts)
        #expect(structure.numbers == (314...323).map { [$0] })
        #expect(structure.heads == (314...323).map { [$0 % 2 == 0 ? "DEMOCRACY IN AMERICA" : "WHAT MODERATES THE TYRANNY OF THE MAJORITY"] })
        let cleaned = NSMutableAttributedString(string: texts[3])
        TextManipulationService.remove(structure.pages[3].furniture, from: cleaned)
        #expect(cleaned.string == page(317))
    }

    /// Pages by chapter ("3-12"), and pages picked from all over a book.
    @Test func countsThatDoNotRunThroughTheProject() {
        #expect(analyze((1...6).map { page($0, foot: ["3-\($0 + 9)"]) }).numbers == (10...15).map { [$0] })
        #expect(analyze([12, 13, 45, 78, 79].map { page($0, foot: ["\($0)"]) }).numbers == [[12], [13], [45], [78], [79]])
    }

    /// One page can't confirm anything. A number at its foot is offered, and nothing acts on it unasked.
    @Test func aNumberNothingConfirmsIsOnlyLikely() {
        let structure = analyze([page(1, foot: ["42"])])
        #expect(structure.numbers == [[42]])
        #expect(structure.pages[0].furniture[0].isCertain == false)
        #expect(structure.pages[0].outsideReadingFlow.isEmpty)
        // With one at the top too, the foot's: always the same one of the two.
        #expect(analyze([page(1, top: ["3"], foot: ["42"])]).numbers == [[42]])
        #expect(analyze([page(1, foot: ["- 42 -"])]).pages[0].furniture[0].isCertain)
    }
}

// MARK: - Running heads

@Suite("Running heads")
struct RunningHeadTests {
    /// A novel as it is printed: the book's title on the left, the chapter's on the right, the page number at the foot, and each chapter opening with its number and its title.
    private func novel() -> [String] {
        let chapters = [("I", "THE RIVER BANK", 1...9), ("II", "THE OPEN ROAD", 10...17), ("III", "THE WILD WOOD", 18...26)]
        return (1...26).map { number in
            let chapter = chapters.first { $0.2.contains(number) }!
            let top = number == chapter.2.lowerBound ? [chapter.0, chapter.1] : [number % 2 == 0 ? "THE WIND IN THE WILLOWS" : chapter.1]
            return page(number, top: top, foot: ["\(number)"])
        }
    }

    /// Both sides are found on their own, and a chapter's title over the chapter is its title: cleaning up the copies leaves it where it is.
    @Test func leftAndRightHaveTheirOwnAndTitlesAreNotCopies() throws {
        let structure = analyze(novel())
        let book = try #require(structure.running("THE WIND IN THE WILLOWS"))
        #expect(book.pages == [2, 4, 6, 8, 12, 14, 16, 20, 22, 24, 26])
        #expect(book.openingPages.isEmpty)
        #expect(book.isCertain)

        let expected: [(String, [Int], Int)] = [("THE RIVER BANK", [3, 5, 7, 9], 1), ("THE OPEN ROAD", [11, 13, 15, 17], 10), ("THE WILD WOOD", [19, 21, 23, 25], 18)]
        for (text, pages, opening) in expected {
            let running = try #require(structure.running(text))
            #expect(running.pages == pages, "\(text)")
            #expect(running.openingPages == [opening], "\(text)")
        }
        #expect(structure.heads[0].isEmpty && structure.heads[9].isEmpty && structure.heads[17].isEmpty)
    }

    /// "Chapter 2" on the left, the chapter's name on the right — and "Chapter 2" once more over the chapter itself, where it stays. With the page numbers beside the headers, and with them at the foot.
    @Test(arguments: [false, true]) func everyNumberedChapterKeepsItsOpening(numbersAtFoot: Bool) throws {
        let names = ["The Judicial Power", "The Executive Power", "The Legislative Power"]
        let texts = (0..<30).map { index in
            let chapter = index / 10, number = index + 20
            if index % 10 == 0 { return page(index, top: ["Chapter \(chapter + 1)", "\(names[chapter]): An Inquiry into Its Future"]) }
            let header = index % 2 == 0 ? "Chapter \(chapter + 1)" : names[chapter]
            return numbersAtFoot ? page(index, top: [header], foot: ["\(number)"]) : page(index, top: [index % 2 == 0 ? "\(number) \(header)" : "\(header) \(number)"])
        }
        let structure = analyze(texts)
        let chapters = try #require(structure.running("Chapter …"))
        #expect(chapters.openingPages == [1, 11, 21])
        #expect(!chapters.isName)
        for opening in [0, 10, 20] { #expect(structure.heads[opening].isEmpty) }
        for index in 0..<30 where index % 10 != 0 { #expect(structure.heads[index] == [index % 2 == 0 ? "Chapter \(index / 10 + 1)" : names[index / 10]], "page \(index + 1)") }
    }

    /// Vision breaks one printed line into three, in either order; a model writes it as one. It is the same header.
    @Test func aHeaderInPiecesIsTheHeader() {
        var texts = (1...12).map { page($0, top: $0 % 2 == 0 ? ["\($0 + 80)", "THE DECLINE AND FALL [CHAP. XXXVII"] : ["CHAP. XXXVII] OF THE ROMAN EMPIRE \($0 + 80)"]) }
        texts[4] = page(5, top: ["CHAP. XXXVII]", "OF THE ROMAN EMPIRE", "85"])
        texts[8] = page(9, top: ["OF THE ROMAN EMPIRE", "CHAP. XXXVII]", "89"])
        let structure = analyze(texts)
        #expect(structure.heads[4] == ["CHAP. XXXVII]", "OF THE ROMAN EMPIRE"])
        #expect(structure.heads[8] == ["OF THE ROMAN EMPIRE", "CHAP. XXXVII]"])
        #expect(structure.running("CHAP. XXXVII] OF THE ROMAN EMPIRE")?.pages == [1, 3, 5, 7, 9, 11])
        #expect(structure.numbers == (81...92).map { [$0] })
    }

    /// The header attached to the first paragraph: on some of the pages, where the others tell; and on all of them, after Remove Line Breaks, where the pages only begin alike.
    @Test(arguments: [false, true]) func aHeaderStuckToTheTextIsFound(onEveryPage: Bool) {
        let texts = (1...12).map { number in
            let header = number % 2 == 0 ? "THE WIND IN THE WILLOWS" : "THE RIVER BANK"
            let isStuck = onEveryPage || number % 3 == 0
            return isStuck ? header + " " + Fixtures.prose(number, sentences: 6).joined(separator: " ") : page(number, top: [header], sentences: 6)
        }
        let structure = analyze(texts)
        #expect(structure.heads == (1...12).map { [$0 % 2 == 0 ? "THE WIND IN THE WILLOWS" : "THE RIVER BANK"] })
        // A text that merely begins with the same words, in small letters, keeps them.
        var sentence = (1...12).map { page($0, top: ["THE WIND IN THE WILLOWS"], sentences: 6) }
        sentence[5] = "The wind in the willows was cold that night. " + Fixtures.prose(6, sentences: 6).joined(separator: " ")
        #expect(analyze(sentence).heads[5].isEmpty)
    }

    /// Misread differently every time, and shown as it reads best. What changes from page to page is left out of the name.
    @Test func aMisreadHeaderIsStillTheHeader() throws {
        let readings = ["THE GREAT B0OK", "THE GREAT BOOK", "THK GREAT BOOK", "THE GREAT BOOK.", "THE CREAT BOOK", "THE GREAT BOOK", "TIIE GREAT BOOK", "THE GREAT BOOK"]
        let structure = analyze(readings.enumerated().map { page($0.offset, top: [$0.element]) })
        #expect(structure.heads == readings.map { [$0] })
        #expect(structure.runningTexts.map(\.text) == ["THE GREAT BOOK"])

        let numerals = ["XIV", "XV", "XV, XVI", "XVI", "XVll", "XVIII", "XVIII, XIX", "XIX"]
        let exodus = analyze(numerals.enumerated().map { page($0.offset, top: ["EXODUS \($0.element)"], foot: ["\($0.offset + 60)"]) })
        let running = try #require(exodus.runningTexts.first)
        #expect(running.pages == Array(1...8))
        #expect(running.text == "EXODUS …")
        #expect(running.title == "EXODUS")
    }

    /// A dictionary has other words at the top of every page. They are known by where they stand: beside the page number, on page after page.
    @Test func catchwordsAreKnownByTheirPlace() {
        let words = ["apropos", "arbutus", "ardent", "arrack", "arsenic", "Aryan", "askari", "assonance", "asunder", "atrip"]
        let structure = analyze(words.enumerated().map { page($0.offset, top: ["\($0.offset + 65)", $0.element]) })
        #expect(structure.heads == words.map { [$0] })
        // In a poem every line is short, and the one under the page number is the poem's.
        let syllables = ["mar", "sel", "ton", "ri", "bo", "len", "ta", "kir", "wen", "dos", "ul", "fe"]
        let verses = (0..<10).map { index in
            let lines = (0..<9).map { line in (0..<5).map { word in syllables[(index * 7 + line * 5 + word * 3) % 12] + syllables[(index * 5 + line * 11 + word * word) % 12] }.joined(separator: " ") }
            return (["\(index + 65)"] + lines).joined(separator: "\n")
        }
        #expect(analyze(verses).heads.allSatisfy { $0.isEmpty })
    }

    /// Lines that repeat for another reason: a speaker's name, a refrain, a heading in the text. There is text between them and the edge of the page.
    @Test func whatRepeatsInTheTextIsNoHeader() {
        let play = (1...10).map { index in
            let lines = Fixtures.prose(index, sentences: 6)
            return ["\(index + 14)", "ACT I.", lines[0], "Ham.", lines[1], "Hor.", lines[2], "Ham.", lines[3], "Nothing more.", lines[4], "Ham.", lines[5]].joined(separator: "\n")
        }
        let structure = analyze(play)
        #expect(structure.heads == Array(repeating: ["ACT I."], count: 10))
        #expect(structure.numbers == (15...24).map { [$0] })
    }

    /// Models write "[Illustration]" where the page has a picture, as MultiScan asks them to. It stands for the picture.
    @Test func whatStandsForAPictureIsNoHeader() {
        let structure = analyze((1...8).map { page($0, top: ["[Illustration]"], foot: ["\($0)"]) })
        #expect(structure.runningTexts.isEmpty)
        #expect(structure.pages.allSatisfy { page in page.outsideReadingFlow.map(\.text) == ["\(page.pageNumber)"] })
    }

    /// The title page and the half-title say what the headers say. They are not headers, and stay.
    @Test func titlePagesKeepTheirTitles() {
        var texts = ["THE WIND\nIN THE WILLOWS\nBY\nKENNETH GRAHAME", "THE WIND IN THE WILLOWS"]
        texts += (3...12).map { page($0, top: ["THE WIND IN THE WILLOWS"], foot: ["\($0)"]) }
        let structure = analyze(texts)
        #expect(structure.heads[0].isEmpty && structure.heads[1].isEmpty)
        #expect(structure.running("THE WIND IN THE WILLOWS")?.pages == Array(3...12))
    }

    /// A heading before the title page is a title too, however much there is under it. With the page number beside it, it is the header after all, and the page in between a plate.
    @Test(arguments: [false, true]) func aHeadingBeforeTheTitlePageIsATitle(isNumbered: Bool) {
        var texts = isNumbered ? (1...2).map { page($0, top: ["\($0)", "THE TRAGEDY OF HAMLET"]) } : [page(1, top: ["THE TRAGEDY OF HAMLET"], sentences: 6)]
        texts.append("THE TRAGEDY OF HAMLET\nBY\nWILLIAM SHAKESPEARE")
        let title = texts.count
        texts += (title + 1...14).map { page($0, top: isNumbered ? ["\($0)", "THE TRAGEDY OF HAMLET"] : ["THE TRAGEDY OF HAMLET"], foot: isNumbered ? [] : ["\($0)"]) }
        let structure = analyze(texts)
        #expect(structure.heads[title - 1].isEmpty)
        #expect(structure.running("THE TRAGEDY OF HAMLET")?.pages == (isNumbered ? [1, 2] : []) + Array(title + 1...14))
        #expect(structure.heads[0].isEmpty == !isNumbered)
    }

    /// A plate that shows the title doesn't make titles of the headers before it. Their text runs on under them in the middle of a sentence, which no title's does, wherever the page number is.
    @Test(arguments: [false, true]) func theHeadersBeforeAPlateAreHeaders(isNumbered: Bool) {
        var texts = (1...14).map { number in
            // From the middle of its first sentence.
            var lines = Fixtures.prose(number, sentences: 6)
            lines[0] = String(lines[0].drop { $0 != " " }.dropFirst())
            return (["THE TRAGEDY OF HAMLET"] + lines + (isNumbered ? ["\(number)"] : [])).joined(separator: "\n")
        }
        texts[2] = "THE TRAGEDY OF HAMLET\nPlate one"
        let structure = analyze(texts)
        #expect(structure.running("THE TRAGEDY OF HAMLET")?.pages == [1, 2] + Array(4...14))
        #expect(structure.heads[2].isEmpty)
    }

    /// After Remove Line Breaks a page has lost its header and its footer to the text, and both are found.
    @Test func aPageWithoutLineBreaksHasItsHeaderAndItsFooter() {
        var texts = (1...12).map { page($0, top: ["THE WIND IN THE WILLOWS"], foot: ["A PUFFIN CLASSIC", "\($0 + 40)"]) }
        texts[5] = texts[5].replacingOccurrences(of: "\n", with: " ")
        #expect(analyze(texts).heads == Array(repeating: ["THE WIND IN THE WILLOWS", "A PUFFIN CLASSIC"], count: 12))
    }

    /// On a plate the only line besides the page number is the first and the last at once. It is what the other pages have, their header or their footer, and it is that once.
    @Test(arguments: [true, false], [[5, 9], [1, 2]]) func aPageWithNothingButItsHeaderHasItOnce(isHeader: Bool, plates: [Int]) {
        for isNumberFirst in [true, false] {
            let structure = analyze((1...20).map { number in
                let line = ["THE GREAT BOOK"], count = ["\(number)"]
                if plates.contains(number) { return (isNumberFirst ? count + line : line + count).joined(separator: "\n") }
                return page(number, top: (isNumberFirst ? count : []) + (isHeader ? line : []), foot: (isHeader ? [] : line) + (isNumberFirst ? [] : count))
            })
            #expect(structure.heads == Array(repeating: ["THE GREAT BOOK"], count: 20))
            #expect(structure.runningTexts.map(\.pages) == [Array(1...20)])
        }
    }

    /// "Amen." closes every hymn of a book: offered, but nothing leaves it out unasked. A header beside the page number is certain.
    @Test func whatOnlyRepeatsIsNotCertain() throws {
        let hymns = analyze((1...8).map { page($0, foot: ["Amen."]) })
        #expect(hymns.running("Amen.")?.isCertain == false)
        #expect(hymns.pages.allSatisfy { $0.outsideReadingFlow.isEmpty })

        let headed = analyze((1...8).map { page($0, top: ["\($0 + 30) of the river bank"]) })
        #expect(headed.runningTexts.map(\.isCertain) == [true])
        #expect(headed.pages[3].outsideReadingFlow.map(\.text) == ["34", "of the river bank"])
    }

    /// Six letters of a page each: every one has the same salutation and the same signature, set like headers, and no page number says that this is a book. They are what the letters say. (Two that end without a full stop don't change it.)
    @Test func lettersKeepTheirSalutationAndSignature() {
        let letters = (1...6).map { number in
            page(number, top: ["Dear Mother,"], foot: number < 3 ? ["and so I remain", "Your Loving Son,", "Thomas"] : ["Your Loving Son,", "Thomas"])
        }
        let structure = analyze(letters)
        #expect(structure.heads[2] == ["Dear Mother,", "Your Loving Son,", "Thomas"])
        #expect(structure.pages.allSatisfy { $0.outsideReadingFlow.isEmpty })
        // Page numbers don't make a name a footer.
        #expect(analyze(letters.enumerated().map { "\($0.element)\n\($0.offset + 1)" }).pages.allSatisfy { $0.outsideReadingFlow.map(\.isPageNumber) == [true] })
    }

    /// Pages in another script, from its words: sentences that go on from line to line and, with `runsOn`, over the page break.
    private func foreignPage(_ number: Int, words: [String], separator: String, stop: String, runsOn: Bool) -> [String] {
        var lines: [String] = [], line = "", index = 0
        while lines.count < 9 {
            line += (line.isEmpty ? "" : separator) + words[(number * (index + 3) + index * index * (number % 5 + 1) + index / 7) % words.count]
            index += 1
            if line.count >= (separator.isEmpty ? 14 : 30) { lines.append(line); line = "" } else if index % 7 == 0 { line += stop }
        }
        return lines.dropLast() + [lines[8] + (runsOn ? "" : stop)]
    }

    /// A book's header stands in the middle of its sentences, and is known by that where there are no page numbers — and in a script without capitals, where the look of the line says nothing.
    @Test(arguments: [
        ("THE RIVER BANK", "river gazed water along softly boat meadow evening carried rushes lantern whisper", " ", ".", false),
        ("吾輩は猫である", "書生 薄暗い 泣いて 記憶 人間 種族 我々 捕えて 掌 落ち着 始めて 妙な", "", "。", true),
        ("אלף לילה ולילה", "האיש הלך השוק הגדול בעיר שב הביתה בערב סיפר לאשתו הדרך ארוכה", " ", ".", true)
    ]) func aHeaderInTheMiddleOfSentencesIsCertain(header: String, words: String, separator: String, stop: String, isNumbered: Bool) {
        func texts(runsOn: Bool) -> [String] {
            (1...10).map { number in
                ([header] + foreignPage(number, words: words.split(separator: " ").map(String.init), separator: separator, stop: stop, runsOn: runsOn) + (isNumbered ? ["\(number)"] : [])).joined(separator: "\n")
            }
        }
        let running = analyze(texts(runsOn: true))
        #expect(running.heads == Array(repeating: [header], count: 10))
        #expect(running.pages.allSatisfy { page in page.outsideReadingFlow.contains { $0.text == header } })
        // The same line over pages that are each complete in themselves is only offered.
        let complete = analyze(texts(runsOn: false))
        #expect(complete.heads == Array(repeating: [header], count: 10))
        #expect(complete.pages.allSatisfy { page in !page.outsideReadingFlow.contains { !$0.isPageNumber } })
    }

    /// Forms, letters and slides end in a sum, a name, an item, without a full stop. In a script without capitals that is no sign of a sentence that runs on, and the line they share stays.
    @Test func whatEndsWithoutAFullStopIsNotInterrupted() {
        let goods = ["鉛筆 十二本", "封筒 三箱", "洗剤 五個", "電池 八本", "毛布 二枚", "茶葉 六袋", "皿 十枚", "傘 四本"], sums = ["三千円", "五千円", "八百円", "九千円", "二千円", "七千円"]
        let children = ["יוסף", "דנה", "משה", "רותי", "אברהם", "נועה"], news = ["האיש הלך אל השוק.", "הדרך הייתה ארוכה.", "הוא שב הביתה בערב.", "סיפר לאשתו הכול.", "הילדים ישנו כבר.", "הגשם ירד לאט."]
        let senders = ["東京都新宿区二丁目 山田太郎", "大阪市北区梅田一丁目 佐藤花子", "京都市左京区 鈴木健一", "名古屋市中区栄 高橋直美", "札幌市中央区 田中次郎", "福岡市博多区 伊藤恵子"]
        func items(_ index: Int) -> [String] { (0..<4).map { goods[(index * 3 + $0 * 2 + index / 3) % 8] } }
        let stacks: [(kind: String, line: String, texts: [[String]])] = [
            ("delivery notes", "納品書兼請求書", (0..<6).map { ["納品書兼請求書"] + items($0) + ["合計 " + sums[$0]] }),
            ("delivery notes with a sentence", "納品書兼請求書", (0..<6).map { ["納品書兼請求書", "下記の通り納品いたしました。"] + items($0) + ["合計 " + sums[$0]] }),
            ("letters", "אמא היקרה שלי", (0..<6).map { index in ["אמא היקרה שלי"] + (0..<4).map { news[(index + $0) % 6] } + [children[index]] }),
            ("letters with an address", "拝啓お母さんへ", (0..<6).map { ["拝啓お母さんへ"] + items($0).map { $0 + "をありがとう。" } + [senders[$0]] }),
            ("slides", "季度业务汇报材料", (0..<6).map { ["季度业务汇报材料"] + items($0) })
        ]
        for stack in stacks {
            for isNumbered in [false, true] {
                let structure = analyze(stack.texts.enumerated().map { ($0.element + (isNumbered ? ["\($0.offset + 1)"] : [])).joined(separator: "\n") })
                #expect(structure.running(stack.line)?.isCertain == false, "\(stack.kind)")
                #expect(structure.pages.allSatisfy { page in !page.outsideReadingFlow.contains { !$0.isPageNumber } }, "\(stack.kind)")
            }
        }
    }

    /// Without capitals, a header stuck to the first paragraph is set apart from it by a space.
    @Test func aHeaderWithoutCapitalsStuckToTheTextIsFound() {
        let words = ["書生", "薄暗い", "泣いて", "記憶", "人間", "種族", "我々", "捕えて", "掌", "落ち着", "始めて", "妙な"]
        var texts = (1...10).map { (["吾輩は猫である"] + foreignPage($0, words: words, separator: "", stop: "。", runsOn: true) + ["\($0)"]).joined(separator: "\n") }
        let own = texts[4]
        texts[4] = own.replacingOccurrences(of: "\n", with: " ")
        #expect(analyze(texts).heads == Array(repeating: ["吾輩は猫である"], count: 10))
        // The book's first sentence has the same words.
        texts[4] = own.replacingOccurrences(of: "吾輩は猫である\n", with: "吾輩は猫である。名前はまだ無い。")
        #expect(analyze(texts).heads[4].isEmpty)
    }

    /// A stack of forms: the same lines at the top of every page are what each of them says. They can be cleaned up, but a reading text keeps them.
    @Test func formsKeepWhatTheySay() {
        let forms = (1...6).map { page($0, top: ["ACME CORPORATION", "123 MAIN STREET", "SPRINGFIELD", "DELIVERY NOTE", "GOODS RECEIVED BY"]) }
        let structure = analyze(forms)
        #expect(structure.heads[2].count == 5)
        #expect(structure.pages[2].outsideReadingFlow.isEmpty)
    }
}

// MARK: - Footnotes

@Suite("Footnotes")
struct FootnoteTests {
    /// Pages of Gibbon as Vision reads them: superscripts lost or damaged in the text ("rival.17" for rival¹⁰⁷), markers damaged in the notes ("13°", "&"), notes broken into several lines. The count from page to page holds them together.
    private let gibbon = [
        """
        102 THE DECLINE AND FALL
        The citizens who had been educated in the luxury of the Roman province were delivered to the Moors of the desert. 2 IV. A venerable train of bishops, with a faithful crowd of four thousand persons, were torn from their native homes.
        It is incumbent on the authors of persecution previously to reflect.
        102 See Procopius de Bell. Vandal. l. i. c. 7, p. 197, 198.
        A Moorish prince
        endeavoured to propitiate the God of the Christians.
        103 See this story in Victor, ii. 8-12, p. 30-34.
        104 See the fifth book of Victor. His passionate complaints are confirmed.
        """,
        """
        THE DECLINE AND FALL 103
        that many persons, among whom a bishop 105 and a proconsul 106 may be named, were entitled to the crown of martyrdom. Genseric might detest the brave and ambitious fugitive whom he dreaded as a rival.17 VI. A new mode of conversion was employed.
        105 Victor, ii. 18, p. 41.
        106 Victor, v. 4, p. 74, 75. His name was Victorianus.
        107 Victor, i. 6, p. 8, 9. After relating the firm resistance.
        """,
        """
        104 THE DECLINE AND FALL
        Two millions were added to the revenue of the province in 1689, and the magistrates of the city preferred their lawful sovereignty to the usurpation of the barbarous heretics.
        & The sword of Charlemagne added weight to the argument.
        109 Primate was more properly the title of the bishop of Carthage.
        11° The patriarch Cyrila himself publicly declared that he did not understand Latin.
        """,
        """
        THE DECLINE AND FALL 105
        usurpation of the Barbarous heretics. During an interval of peace the Catholics were restored to their churches, and their adversaries were far superior in numbers.
        111 Victor, ii. 1, 2, p. 22.
        112 Victor, v. 7, p. 77. He appeals to the ambassador of Zeno.
        """
    ]

    @Test func notesCountOnFromPageToPage() throws {
        let structure = analyze(gibbon)
        try #require(structure.notes == [["102", "103", "104"], ["105", "106", "107"], ["108", "109", "110"], ["111", "112"]])
        #expect(structure.pages[2].footnotes.map(\.isMisread) == [true, false, true])

        // A note is all of its lines, and the last one ends with the page's text.
        let first = gibbon[0] as NSString
        #expect(first.substring(with: structure.pages[0].footnotes[0].range).hasSuffix("the God of the Christians."))
        // The references that can still be read are found where they are.
        let second = gibbon[1] as NSString
        let references = structure.pages[1].footnotes.map { $0.reference.map { second.substring(with: NSRange(location: $0.location - 7, length: $0.length + 7)) } }
        #expect(references == ["bishop 105", "consul 106", " rival.17"])
    }

    /// All the ways a reference and a marker are written — by a scan's text recognition, by a model, and by a model in the forms Markdown has for it.
    @Test(arguments: [
        ("¹", "¹ "), ("²", "² "), ("1", "1 "), ("1", "1. "), ("[1]", "[1] "), ("<sup>1</sup>", "<sup>1</sup> "), ("[^1]", "[^1]: "), ("^1^", "^1^ "), ("$^{1}$", "1. "), ("*", "* "), ("*", "• "), ("†", "† ")
    ]) func aNoteAndItsReferenceAreWrittenInManyWays(reference: String, marker: String) throws {
        let text = "None of these facts appealed to so confidently in proof prove it.\(reference) They prove something else.\nThe soul is an entity that the same writers describe at length.\n\(marker)Zur Lehre vom Lichtsinne, p. 27."
        let notes = analyze([text]).pages[0].footnotes
        let note = try #require(notes.first, "\(marker)")
        #expect(notes.count == 1)
        #expect((text as NSString).substring(with: note.range) == "\(marker)Zur Lehre vom Lichtsinne, p. 27.")
        #expect(note.reference.map { (text as NSString).substring(with: $0) } == reference)
    }

    /// Apple Intelligence runs the notes on, without line breaks, into the last paragraph: there the marker looks like a reference, and is known by being the second.
    @Test func notesThatRunOnInTheTextAreFound() {
        let text = "The citizens were delivered to the Moors.102 A venerable train of bishops was torn from their homes.103 It is incumbent on the authors of persecution to reflect.104 The amputation of the ears was inflicted, and it is evident 102 See Procopius, p. 197.103 See this story in Victor, p. 30. 104 See the fifth book of Victor."
        let notes = analyze([text]).pages[0].footnotes
        #expect(notes.map(\.label) == ["102", "103", "104"])
        #expect(notes.map { (text as NSString).substring(with: $0.range) } == ["102 See Procopius, p. 197.", "103 See this story in Victor, p. 30.", "104 See the fifth book of Victor."])
        #expect(notes.allSatisfy { $0.reference != nil })
    }

    /// Symbols start over on every page, so each page has to show both the marker and what refers to it.
    @Test func starredNotesNeedTheirReference() {
        let referred = "This will do no harm, and may even do some good.* The commonest opinion is that the Soul is an entity.†\nBut even then the question remains.\nSome authors take high ground here.\n* Compare some remarks in Mill's Logic.\n† Logic, § 40."
        #expect(analyze([referred]).notes == [["*", "†"]])
        let list = "These are the things that were asked for in the letter.\nThe committee met in the afternoon.\n• Two bundles of tide tables\n• A crate of lamp oil\n* The parish register"
        #expect(analyze([list]).notes == [[]])
    }

    /// Lists, verses, numbered paragraphs and steps begin their lines like notes and count up like notes, some from page to page.
    @Test func otherNumberedTextIsNotNotes() {
        // Paragraphs numbered through the whole document.
        let paragraphs = (0..<8).map { index in ["continued from the page before."] + (1...3).map { "\(index * 3 + $0). " + Fixtures.prose(index * 3 + $0, sentences: 1)[0] } }.map { $0.joined(separator: "\n") }
        #expect(analyze(paragraphs).notes.allSatisfy { $0.isEmpty })
        // Verses, with the number of the next one stuck to a sentence now and then.
        let verses = (0..<6).map { index in (["EXODUS \(index + 2)", "the Jordan."] + (1...6).map { "\($0) And " + Fixtures.prose(index * 6 + $0, sentences: 1)[0] } + ["\(index + 67)"]).joined(separator: "\n") }
        #expect(analyze(verses).notes.allSatisfy { $0.isEmpty })
        // Steps, starting over on every page, at its foot.
        let steps = (0..<6).map { index in (Fixtures.prose(index, sentences: 5) + (1...3).map { "(\($0)) " + Fixtures.prose(index * 3 + $0 + 40, sentences: 1)[0] }).joined(separator: "\n") }
        #expect(analyze(steps).notes.allSatisfy { $0.isEmpty })
        // A table read as a column of numbers.
        #expect(analyze([(Fixtures.prose(1) + (1...12).flatMap { ["\($0)", "\($0 * 7 % 13)"] }).joined(separator: "\n")]).notes == [[]])
    }

    /// Every superscript lost: then it is where they stand that says it. Notes crowd at the foot of the page; numbered paragraphs are spread over all of it.
    @Test func notesWithoutAnyReferenceAreKnownByTheirPlace() {
        let texts = (0..<8).map { index in (Fixtures.prose(index, sentences: 12) + (1...3).map { "\(index * 3 + $0). Cf. " + Fixtures.prose(index * 3 + $0 + 50, sentences: 1)[0].prefix(30) }).joined(separator: "\n") }
        #expect(analyze(texts).notes == (0..<8).map { index in (1...3).map { "\(index * 3 + $0)" } })
    }

    /// Each side of a scan of facing pages has its own notes, and the first side's last note ends with that side.
    @Test func eachSideOfAScanHasItsNotes() {
        let texts = (0..<4).map { index in
            func side(_ number: Int, _ notes: ClosedRange<Int>, header: String) -> String {
                ([header, "\(number)"] + Fixtures.prose(number, sentences: 3).enumerated().map { $0.element.dropLast() + ".\(notes.lowerBound + min($0.offset, 1)) " + Fixtures.prose(number + 60 + $0.offset, sentences: 1)[0] } + notes.map { "\($0) See Victor, p. \($0 + 200)." }).joined(separator: "\n")
            }
            return side(2 * index + 20, (4 * index + 1)...(4 * index + 2), header: "THE DECLINE AND FALL") + "\n" + side(2 * index + 21, (4 * index + 3)...(4 * index + 4), header: "OF THE ROMAN EMPIRE")
        }
        let structure = analyze(texts)
        #expect(structure.notes == (0..<4).map { index in (1...4).map { "\(4 * index + $0)" } })
        #expect((texts[0] as NSString).substring(with: structure.pages[0].footnotes[1].range) == "2 See Victor, p. 202.")
    }

    /// The rest of a note from the page before has no marker. Where the small type begins, it does.
    @Test func theRestOfANoteBelongsToIt() throws {
        var texts = gibbon
        let rest = "the enchanted steed could not move from the stable till the price of his ransom had been doubled."
        texts[1] = texts[1].replacingOccurrences(of: "\n105 Victor", with: "\n\(rest)\n105 Victor")
        let start = (texts[1] as NSString).range(of: rest).location
        let without = analyze(texts), with = analyze(texts, smallPrint: [2: start])
        #expect(without.notes[1] == ["105", "106", "107"])
        #expect(with.notes[1] == ["104", "105", "106", "107"])
        let note = try #require(with.pages[1].footnotes.first)
        #expect(note.isContinuation)
        #expect((texts[1] as NSString).substring(with: note.range) == rest)
    }

    /// Vision's line positions tell the size of the type. The line is found in the page's text even where that reads it differently.
    @Test func smallPrintIsFoundByTheWidthOfItsLetters() throws {
        let body = Fixtures.prose(3, sentences: 9), notes = ["till the price of his ransom had been doubled by command.", "105 Victor, ii. 18, p. 41, and the remarks of Ruinart.", "106 Victor, v. 4, p. 74, 75. His name was Victorianus."]
        func layout(smaller: Bool) -> VisionDocumentLayout {
            var top = 0.1
            let lines = (body + notes).enumerated().map { index, text in
                let size = smaller && index >= body.count ? 0.0072 : 0.01
                top += size * 2.1
                return VisionDocumentLayout.Line(text: text, box: NormalizedBox(x: 0.1, y: top, width: Double(text.count) * size, height: size * 2), quad: nil)
            }
            return VisionDocumentLayout(imageWidth: 2000, imageHeight: 3000, transcript: (body + notes).joined(separator: "\n"), title: nil, paragraphs: [VisionDocumentLayout.Paragraph(text: "", box: NormalizedBox(x: 0, y: 0, width: 1, height: 1), lines: lines)], tables: [], lists: [], languages: [])
        }
        #expect(SmallPrint.firstLine(of: layout(smaller: true)) == notes[0])
        #expect(SmallPrint.firstLine(of: layout(smaller: false)) == nil)

        let text = (body.joined(separator: " ") + "\n" + notes.joined(separator: "\n")).replacingOccurrences(of: "ransom", with: "ramson")
        let start = try #require(SmallPrint.start(in: layout(smaller: true), text: text))
        #expect((text as NSString).substring(from: start).hasPrefix("till the price"))
        #expect(SmallPrint.start(in: layout(smaller: true), text: "Another page altogether, with nothing in common.") == nil)
    }
}

// MARK: - The analysis as a whole

@Suite("Document structure")
struct DocumentStructureTests {
    @Test func thereIsNothingToFindOnNothing() {
        #expect(analyze([]).pages.isEmpty)
        let structure = analyze(["", "\n\n  \n", "\u{FFFC}", "One line.", "7"])
        #expect(structure.pages.count == 5)
        #expect(structure.runningTexts.isEmpty)
        #expect(structure[page: 4]?.furniture.isEmpty == true)
        #expect(structure[page: 6] == nil)
    }

    /// Whatever is on the pages, every range lies inside its page's text and holds what it says it holds: edits are made with them.
    @Test(arguments: [7, 38] as [UInt64]) func everyRangeHoldsWhatItSays(start: UInt64) {
        var seed = start
        func next(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(bound))
        }
        let pieces = ["42", "7", "l3", "THE GREAT BOOK", "xiv", "* See", "12 See Smith.", "word.12 The", "\u{FFFC}", "👩‍👩‍👧 emoji", "é́ñ", "第3頁", "\t", "  ", "—", "(a) Item", "[^3]:", "<sup>4</sup>", "1,234", "3-12", "Page 9 of 20", "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore et dolore magna aliqua ut enim ad minim.", "]", "°", "1", "2 Two", "3 Three", "* * *", "———", "¹²"]
        let breaks = ["\n", "\r\n", "\n\n", " ", "\r", "\u{2028}"]
        for _ in 0..<60 {
            let texts = (0..<(1 + next(12))).map { index in
                (0..<next(24)).map { _ in (next(6) == 0 ? "\(index + 30)" : pieces[next(pieces.count)]) + breaks[next(breaks.count)] }.joined()
            }
            let structure = analyze(texts)
            for (page, text) in zip(structure.pages, texts) {
                let string = text as NSString
                for piece in page.furniture {
                    #expect(NSMaxRange(piece.range) <= string.length)
                    #expect(string.substring(with: piece.range) == piece.text)
                }
                // In order, and none inside another.
                for (first, second) in zip(page.furniture, page.furniture.dropFirst()) { #expect(NSMaxRange(first.range) <= second.range.location, "\(first.text) / \(second.text)") }
                for note in page.footnotes {
                    #expect(note.range.length > 0 && NSMaxRange(note.range) <= string.length)
                    #expect(note.marker.location >= note.range.location && NSMaxRange(note.marker) <= NSMaxRange(note.range))
                    if let reference = note.reference { #expect(NSMaxRange(reference) <= note.range.location) }
                }
                // Taking it all out leaves everything else.
                let removed = NSMutableAttributedString(string: text)
                TextManipulationService.remove(page.furniture, from: removed)
                func letters(_ text: String) -> [Character] { text.filter { !$0.isWhitespace } }
                var expected = text
                for piece in page.furniture.reversed() { expected = (expected as NSString).replacingCharacters(in: piece.range, with: "") }
                #expect(letters(removed.string) == letters(expected))
            }
        }
    }

    /// A book-length project, analyzed after every edit: linear work, however many different lines there are. (The analysis before this one compared all lines with each other.)
    @Test(.timeLimit(.minutes(1)))
    func aBookIsAnalyzedInOneGo() throws {
        let words = "the quick brown fox jumps over the lazy dog while the patient reader turns another page of this rather ordinary printed book and wonders what happens next".split(separator: " ").map(String.init)
        var seed = 1
        let texts = (1...500).map { number in
            var lines = [number % 7 == 0 ? "The Great B0ok" : "The Great Book"]
            for _ in 0..<34 {
                lines.append((0..<10).map { _ in
                    seed = (seed &* 1103515245 &+ 12345) & 0x7fffffff
                    return words[seed % words.count]
                }.joined(separator: " "))
            }
            return (lines + ["\(number)"]).joined(separator: "\n")
        }
        let structure = analyze(texts)
        #expect(structure.running("The Great Book")?.pages.count == 500)
        #expect(structure.numbers == (1...500).map { [$0] })
        #expect(structure.pages.allSatisfy { $0.footnotes.isEmpty })
    }
}

// MARK: - The Digest

@Suite("The Digest's reading flow")
struct DigestReadingFlowTests {
    private func digest(of texts: [String]) async -> String {
        let snapshots = texts.enumerated().map { index, text in
            let attributed = NSAttributedString(string: text, attributes: [.font: PageTextStyle.storageFont])
            return TextExporter.PageSnapshot(pageNumber: index + 1, fileName: nil, textData: RichTextArchiver.richTextData(from: attributed), wordCount: nil, charCount: nil)
        }
        return await DigestComposer.content(from: snapshots, showsChapterHeadings: true, showsPageMarkers: false).attributedText.string
    }

    /// A sentence that runs over the end of a page is one sentence, without the header and the page number that were printed between its halves.
    @Test func aSentenceIsNotInterruptedByWhatIsPrintedAroundThePages() async {
        let texts = (1...8).map { number in
            "\(number % 2 == 0 ? "THE WIND IN THE WILLOWS" : "THE RIVER BANK")\nand so the \(number)th page went on. " + Fixtures.prose(number, sentences: 2).joined(separator: " ") + " The Rat looked up\n\(number + 6)"
        }
        let text = await digest(of: texts)
        #expect(!text.contains("THE RIVER BANK") && !text.contains("THE WIND IN THE WILLOWS"))
        for number in 2...8 { #expect(text.contains("The Rat looked up and so the \(number)th page went on.")) }
        #expect(text.hasPrefix("and so the 1th page"))
        #expect(text.hasSuffix("The Rat looked up"))
    }

    /// The chapter's own title stays, and so does everything that only might be a header — and the footnotes.
    @Test func titlesAndDoubtfulLinesStay() async {
        var texts = (1...10).map { page($0, top: ["THE WILD WOOD"], foot: ["Amen.", "\($0)"]) }
        texts[0] = page(1, top: ["III", "THE WILD WOOD"], foot: ["Amen.", "1"])
        texts[4] = "THE WILD WOOD\nThe Mole had long wanted to make the acquaintance of the Badger.* He seemed to be such an important personage.\n\(Fixtures.prose(5).joined(separator: "\n"))\n* See the first chapter.\nAmen.\n5"
        let text = await digest(of: texts)
        #expect(text.hasPrefix("III\nTHE WILD WOOD\n"))
        #expect(text.components(separatedBy: "THE WILD WOOD").count == 2)
        #expect(text.components(separatedBy: "Amen.").count == 11)
        #expect(text.contains("* See the first chapter."))
    }

    /// One page, or a few with nothing in common, read as they are.
    @Test func aShortProjectIsLeftAsItIs() async {
        let receipt = "HARLOW & SONS HARDWARE\n214 Mill Street\n12 box nails 4.20\nTOTAL 22.70\n42"
        #expect(await digest(of: [receipt]) == receipt)
        let letters = [page(1, top: ["Dear Sir,"], foot: ["Yours, T. Crane"]), page(2, top: ["Dear Rosalind,"], foot: ["In haste, Tobias"])]
        #expect(await digest(of: letters) == letters.joined(separator: " "))
    }
}
