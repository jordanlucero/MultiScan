//
//  DetectedPageNumberTests.swift
//  MultiScanTests
//
//  Pages called by the numbers printed on them (`PageNumberDetector`): which number a page without one gets from its neighbors, whose reading is believed, and that the numbers stay right through everything that is done to a project — corrections, deleted pages, separated scans, combined projects, and switching to page ranges and back.
//

import CoreGraphics
import CoreText
import Foundation
import SwiftData
import Testing
@testable import MultiScan

/// A page of prose with `foot` as its last line.
private func text(_ number: Int, foot: String? = nil) -> String {
    (Fixtures.prose(number) + [foot].compactMap { $0 }).joined(separator: "\n")
}

/// The pages' names as the sidebar shows them, the ones without a number as "-".
private func names(_ document: Document) -> [String] {
    let labels = document.pageLabels()
    return Fixtures.sortedPages(of: document).map { labels[$0.pageNumber].printedLabel ?? "-" }
}

// MARK: - Numbers

@Suite("Printed numbers")
struct PrintedNumberTests {
    @Test(arguments: ["42", "xii", "XII", "3-12", "A4", "A-3", "42–43", "xii–xiii", "3-4–3-5"])
    func aLabelIsReadBackAsItWasWritten(label: String) throws {
        #expect(try #require(PrintedNumber(label)).label == label)
    }

    @Test(arguments: ["", "0", "Page 3", "12a", "Xii", "-5", "43–42", "42–xliii", "99999999999999999999", "iiii"])
    func whatIsNoPageNumberIsNotRead(label: String) {
        #expect(PrintedNumber(label) == nil)
    }

    /// Labels that are digits alone are read by a shorter way. It takes the same ones, and for the same numbers.
    @Test func digitsAloneAreReadLikeAnyOtherLabel() {
        #expect(PrintedNumber("1") == PrintedNumber(series: .arabic, first: 1))
        #expect(PrintedNumber("007") == PrintedNumber(series: .arabic, first: 7) && PrintedNumber("0000007") == PrintedNumber("007"))
        #expect(PrintedNumber("999999") == PrintedNumber(series: .arabic, first: PageNumbering.maximumStartValue))
        #expect(PrintedNumber("1000000") == nil && PrintedNumber("000000") == nil && PrintedNumber("0000000") == nil)
    }

    @Test func whatIsTypedIsTakenAsItIsMeant() {
        #expect(PrintedNumber(typed: " 41 ")?.label == "41")
        #expect(PrintedNumber(typed: "Xii")?.label == "xii")
        #expect(PrintedNumber(typed: "A-3")?.label == "A-3")
        // Facing pages, unless the project counts by chapter.
        #expect(PrintedNumber(typed: "42-43")?.label == "42–43")
        #expect(PrintedNumber(typed: "3-4", isCountedByChapter: true)?.label == "3-4")
        #expect(PrintedNumber(typed: "3-12")?.label == "3-12")
        #expect(PrintedNumber(typed: "12a") == nil && PrintedNumber(typed: "") == nil)
    }

    /// `?` shows no number, `x` was marked as unnumbered, `-` ends up without one.
    @Test(arguments: [
        // As many pages as numbers missing.
        ("100 ? 102", "100 101 102"),
        ("7 ? ? ? 11 12", "7 8 9 10 11 12"),
        ("x ? xii", "- xi xii"),
        // One page too many, or too few: that gap alone.
        ("100 ? ? 102 ? 104", "100 - - 102 103 104"),
        ("100 ? 104 ? 106", "100 - 104 105 106"),
        // Before the first number: back to 1. After the last: nothing.
        ("? ? ? 2 3 ? ?", "- - 1 2 3 - -"),
        ("? ? iii iv", "i ii iii iv"),
        ("? ? 41", "39 40 41"),
        // Roman numerals end, and the pages up to 1 are counted; what is left over isn't.
        ("xi xii ? ? 2 3", "xi xii - 1 2 3"),
        ("xi xii 1 ? 3", "xi xii 1 2 3"),
        ("xii ? 40 41", "xii - 40 41"),
        // The count starts over.
        ("250 ? ? 2", "250 - 1 2"),
        ("3-11 ? 4-2", "3-11 4-1 4-2"),
        // Scanned twice, or out of order.
        ("37 ? 37", "37 - 37"),
        ("250 ? 248", "250 - 248"),
        // A page that isn't counted isn't in the way.
        ("12 x ? 14", "12 - 13 14"),
        ("100 ? x 102", "100 101 - 102"),
        // Facing pages.
        ("42–43 ? 46–47", "42–43 44–45 46–47"),
        ("? ? 4–5", "1 2–3 4–5"),
        ("42–43 ? 45", "42–43 44 45"),
        ("? ?", "- -")
    ])
    func pagesInBetweenAreCounted(marks: String, expected: String) {
        let result = PrintedNumber.completing(marks.split(separator: " ").map { mark in
            switch mark {
            case "?": .unknown
            case "x": .uncounted
            default: .printed(PrintedNumber(String(mark))!)
            }
        })
        #expect(result.map { $0?.label ?? "-" }.joined(separator: " ") == expected)
    }
}

// MARK: - Finding

@Suite("Detecting page numbers")
struct PageNumberDetectorTests {
    private func found(_ pages: [PageNumberDetector.Reading]) -> [String] {
        PageNumberDetector.numbers(on: pages).map { $0?.label ?? "-" }
    }

    /// Front matter in Roman numerals, then the body, with chapters that open without a number and a cover.
    @Test func aBookIsNumberedAsItIsPrinted() {
        let printed: [String?] = [nil, nil, "iii", "iv", "v", nil, "vii", "viii", nil, "2", "3", "4", nil, "6", "7", "8", "9", nil]
        let numbers = PageNumberDetector.numbers(on: printed.enumerated().map { .init(text: text($0.offset, foot: $0.element)) })
        #expect(numbers.map { $0?.label } == printed)
        #expect(PrintedNumber.completing(numbers.map { $0.map { .printed($0) } ?? .unknown }).map { $0?.label ?? "-" }
            == ["i", "ii", "iii", "iv", "v", "vi", "vii", "viii", "1", "2", "3", "4", "5", "6", "7", "8", "9", "-"])
        #expect(PageNumberDetector.isConvincing(numbers))
    }

    /// The way a number is written is kept, and a scan of facing pages has both.
    @Test func numbersKeepTheirForm() {
        #expect(found((1...6).map { .init(text: text($0, foot: "3-\($0 + 9)")) }) == (10...15).map { "3-\($0)" })
        let spreads = (0..<6).map { index in
            PageNumberDetector.Reading(text: "\(2 * index + 40)\n" + text(index) + "\n" + text(index + 30, foot: "\(2 * index + 41)"))
        }
        #expect(found(spreads) == (0..<6).map { "\(2 * $0 + 40)–\(2 * $0 + 41)" })
    }

    /// A misread number is what its neighbors say it is.
    @Test func aMisreadNumberIsPutRight() {
        let feet = ["101", "102", "1O3", "104", "105", "106"]
        #expect(found(feet.enumerated().map { .init(text: text($0.offset, foot: $0.element)) }) == (101...106).map(String.init))
    }

    /// Of a book's right-hand pages alone — or its left-hand ones — a misread number is still the one it looks like, and not the one on the page that wasn't scanned.
    @Test(arguments: [(1, [20: "4l", 28: "S7"]), (2, [19: "4O", 27: "S6"])])
    func aMisreadNumberIsOfTheSideThatWasScanned(first: Int, misread: [Int: String]) {
        let printed = (0..<40).map { String(first + 2 * $0) }
        let pages = printed.enumerated().map { PageNumberDetector.Reading(text: text($0.offset, foot: misread[$0.offset] ?? $0.element)) }
        #expect(found(pages) == printed)
    }

    /// What the model left out is taken from Apple Vision's transcript, and the model's own numbers stand.
    @Test func whatTheModelLeftOutIsTakenFromVision() {
        let model: [String?] = ["11", "12", nil, "15", nil, "17", "18", nil]
        let vision: [String?] = ["11", "12", "13", "15", nil, "17", "18", "19"]
        let pages = zip(model, vision).enumerated().map { index, feet in
            PageNumberDetector.Reading(text: text(index, foot: feet.0), visionTranscript: text(index, foot: feet.1))
        }
        #expect(found(pages) == ["11", "12", "13", "15", "-", "17", "18", "19"])
        // All of them missing, or taken out by Smart Cleanup.
        #expect(found(pages.map { .init(text: $0.text.components(separatedBy: "\n").prefix(4).joined(separator: "\n"), visionTranscript: $0.visionTranscript) })
            == ["11", "12", "13", "15", "-", "17", "18", "19"])
    }

    /// Vision's number counts only where it goes with the text's.
    @Test func aNumberOfVisionsThatDoesNotFitIsLeft() {
        let pages = (0..<8).map { index in
            PageNumberDetector.Reading(text: text(index, foot: index == 4 ? nil : "\(index + 20)"), visionTranscript: text(index, foot: "\(index + 50)"))
        }
        #expect(found(pages) == ["20", "21", "22", "23", "-", "25", "26", "27"])
    }

    /// "Introduction … vii" ends the table of contents. The pages before page vii are counted back from page vii.
    @Test func aNumberInTheTableOfContentsIsNoPageNumber() {
        let feet: [String?] = [nil, nil, "Introduction, . . . . vii", nil, "vii", "viii", "ix", "x", "xi", "xii"]
        #expect(found(feet.enumerated().map { .init(text: text($0.offset, foot: $0.element)) }) == ["-", "-", "-", "-", "vii", "viii", "ix", "x", "xi", "xii"])
        // Scans made twice, and a count that starts over, are as they should be.
        let twice = ["36", "37", "37", "38", "39", "40", "1", "2", "3", "4"]
        #expect(found(twice.enumerated().map { .init(text: text($0.offset, foot: $0.element)) }) == twice)
    }

    /// Two plates between 460 and 461, and a 461 that was read as "46]": the count before the plates would have a 463 there.
    @Test func aMisreadNumberBelongsToTheCountItLooksLike() {
        let before = (455...460).map(String.init), after = (462...468).map(String.init)
        let tops: [String?] = before + [nil, nil, "46]"] + after
        let pages = tops.enumerated().map { index, top in
            PageNumberDetector.Reading(text: ([top].compactMap { $0 } + Fixtures.prose(index)).joined(separator: "\n"))
        }
        let expected: [String] = before + ["-", "-", "461"] + after
        #expect(found(pages) == expected)
    }

    @Test func aProjectIsOnlyNumberedWhenMostOfItIs() {
        func numbers(_ labels: [String?]) -> [PrintedNumber?] { labels.map { $0.flatMap { PrintedNumber($0) } } }
        #expect(!PageNumberDetector.isConvincing([]))
        #expect(!PageNumberDetector.isConvincing(numbers([nil, nil, nil])))
        #expect(PageNumberDetector.isConvincing(numbers(["11", nil, "13", nil])))
        #expect(!PageNumberDetector.isConvincing(numbers(["11", "12"] + Array(repeating: nil, count: 10))))
        // A stack of letters, each with a page 1 and 2.
        #expect(!PageNumberDetector.isConvincing(numbers(["1", "2", "1", "2", "1", "2", "1", "2"])))
        // An appendix that starts over is no such thing.
        #expect(PageNumberDetector.isConvincing(numbers((1...40).map(String.init) + (1...8).map(String.init))))
    }
}

// MARK: - Projects

/// Pages, the places of the ones that are deleted, and what the pages are called before and after.
private nonisolated let deletions: [(marks: String, deleted: [Int], before: String, after: String)] = [
    ("100 ? 102 103", [3], "100 101 102 103", "100 101 103"),
    ("99 100 ? 102", [2], "99 100 101 102", "99 101 102"),
    ("100 ? 102", [3], "100 101 102", "100 101"),
    ("99 100 ? 102 103", [2, 4], "99 100 101 102 103", "99 101 103"),
    ("100 ? ? 103 104", [2], "100 101 102 103 104", "100 102 103 104"),
    ("100 ? ? 103 104", [3, 4], "100 101 102 103 104", "100 101 104"),
    ("? ? iii iv ? 2 3", [3, 6], "i ii iii iv 1 2 3", "i ii iv 1 3"),
    ("40–41 ? 44–45 46–47", [3], "40–41 42–43 44–45 46–47", "40–41 42–43 46–47"),
    // A superfluous page goes, and the gap closes.
    ("12 ? ? 14", [2], "12 - - 14", "12 13 14"),
    // A plate doesn't become the page that was deleted beside it.
    ("12 ? 13 14", [3], "12 - 13 14", "12 - 14"),
    ("12 13 ? 14", [2], "12 13 - 14", "12 - 14"),
    ("12 ? ? 13 14 15", [4, 5], "12 - - 13 14 15", "12 - - 15"),
    ("10 11 12 ? ? 13", [2, 3], "10 11 12 - - 13", "10 - - 13"),
    // Nor does it get in the way of its other neighbors.
    ("100 ? 102 ? ? 104", [3], "100 101 102 - - 104", "100 101 - - 104"),
    ("100 ? 102 ? ? 104", [4], "100 101 102 - - 104", "100 101 102 103 104"),
    ("100 ? 102 ? ? 104", [3, 4], "100 101 102 - - 104", "100 101 - 104")
]

@Suite("Projects with detected page numbers")
struct DetectedNumberingTests {
    let container = Fixtures.container()
    private var context: ModelContext { container.mainContext }

    /// A project whose pages have `feet` printed on them, numbered by them.
    private func makeNumbered(_ feet: [String?], named name: String = "Book") async throws -> Document {
        let document = Fixtures.makeProject(named: name, texts: feet.enumerated().map { text($0.offset, foot: $0.element) }, in: context)
        PageNumberDetector.apply(try #require(await PageNumberDetector.find(in: document)).labels, to: document)
        try context.save()
        return document
    }

    private let feet: [String?] = [nil, "ii", "iii", "iv", nil, "2", "3", nil, "5", "6", "7", nil]

    @Test func pagesGoByWhatIsPrintedOnThem() async throws {
        let document = Fixtures.makeProject(texts: feet.enumerated().map { text($0.offset, foot: $0.element) }, in: context)
        let edited = document.sortedPages.map(\.lastModified)
        #expect(!document.hasPrintedNumbering && document.pageLabels()[2] == .plain(number: 2, total: 12))

        let found = try #require(await PageNumberDetector.find(in: document))
        #expect(found.isConvincing && found.labels.count == 8)
        PageNumberDetector.apply(found.labels, to: document)
        #expect(names(document) == ["i", "ii", "iii", "iv", "1", "2", "3", "4", "5", "6", "7", "-"])
        #expect(document.pageLabels()[12].short == "Import Page 12 of 12")
        #expect(document.sortedPages[4].printedPageLabel == "1")
        // Only what is printed is stored. No range was made, and the text counts as untouched: the export cache is still good.
        #expect(document.sortedPages.map(\.printedNumber) == feet)
        #expect(document.printedNumberingData == nil)
        #expect(document.sortedPages.map(\.lastModified) == edited)
        #expect(TextExportCacheService.loadFreshCache(from: document) != nil)
    }

    /// Correcting a page is about that page: the others keep what is printed on them, and the ones beside it are worked out from it.
    @Test func aCorrectionIsForOnePage() async throws {
        let document = try await makeNumbered(["11", "12", "13", nil, nil, "18", "19", "20", "21"])
        #expect(names(document) == ["11", "12", "13", "-", "-", "18", "19", "20", "21"])
        let pages = Fixtures.sortedPages(of: document)

        #expect(PageNumbering.setPrintedLabel("17", for: pages[4], in: document))
        #expect(names(document) == ["11", "12", "13", "-", "17", "18", "19", "20", "21"])
        #expect(PageNumbering.setPrintedLabel("15", for: pages[4], in: document))
        #expect(names(document) == ["11", "12", "13", "14", "15", "18", "19", "20", "21"])
        #expect(!PageNumbering.setPrintedLabel("12a", for: pages[4], in: document))
        #expect(pages[4].printedNumber == "15" && document.printedNumberingData == nil)

        // Not overwritten by looking again.
        await PageNumberDetector.refresh(document)
        #expect(pages[4].printedNumber == "15")
    }

    /// A page that isn't counted closes a gap that didn't add up — and gets its number back with the mark taken off.
    @Test func anUnnumberedPageIsLeftOut() async throws {
        let document = try await makeNumbered(["11", "12", "13", nil, nil, "15", "16", "17"])
        #expect(names(document) == ["11", "12", "13", "-", "-", "15", "16", "17"])
        let pages = Fixtures.sortedPages(of: document)
        PageNumbering.setUnnumbered(true, page: pages[3], in: document)
        #expect(PageNumbering.isMarkedUnnumbered(pages[3], in: document))
        #expect(names(document) == ["11", "12", "13", "-", "14", "15", "16", "17"])

        PageNumbering.setUnnumbered(true, page: pages[1], in: document)
        #expect(names(document)[1] == "-")
        PageNumbering.setUnnumbered(false, page: pages[1], in: document)
        PageNumbering.setUnnumbered(false, page: pages[3], in: document)
        #expect(names(document) == ["11", "12", "13", "-", "-", "15", "16", "17"])
        #expect(document.printedNumberingData == nil)
    }

    /// Numbers move with their pages, and a gap adds up once the superfluous page is gone. Undo brings the page back with its number.
    @Test func numbersStayRightThroughDeletingAndUndo() async throws {
        let document = try await makeNumbered(["11", "12", nil, nil, "14", "15", "16"])
        #expect(names(document) == ["11", "12", "-", "-", "14", "15", "16"])
        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("detected-numbers")))
        state.setupNavigation(for: document)
        state.deletePage(Fixtures.sortedPages(of: document)[2], modelContext: context)
        #expect(names(document) == ["11", "12", "13", "14", "15", "16"])

        let page = Fixtures.sortedPages(of: document)[4]
        let record = PageArchiveService.record(of: [page], in: document)
        state.deletePage(page, modelContext: context)
        #expect(names(document) == ["11", "12", "13", "14", "16"])
        PageArchiveService.restore(record, in: document, context: context)
        #expect(names(document) == ["11", "12", "13", "14", "15", "16"])
        #expect(Fixtures.sortedPages(of: document)[4].printedNumber == "15")
    }

    /// A project whose pages are written as in `marks`, "?" for one that shows no number, and navigation with an undo manager.
    private func makeOpen(_ marks: String) throws -> (document: Document, state: NavigationState, undo: UndoManager) {
        let marks = marks.split(separator: " ").map(String.init)
        let document = Fixtures.makeProject(texts: marks.indices.map { text($0) }, in: context)
        for (page, mark) in zip(document.sortedPages, marks) where mark != "?" { page.printedNumber = mark }
        document.usesDetectedPageNumbers = true
        try context.save()
        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("kept-numbers")))
        state.setupNavigation(for: document)
        let undo = UndoManager()
        undo.groupsByEvent = false
        state.undoManager = undo
        return (document, state, undo)
    }

    private func undoable(_ undo: UndoManager, _ change: () -> Void) {
        undo.beginUndoGrouping()
        change()
        undo.endUndoGrouping()
    }

    /// A page that has its number from its neighbors keeps it when they are deleted, whichever and however many. Undo and redo change nothing about that.
    @Test(arguments: deletions)
    func numbersOutlastTheirNeighbors(marks: String, deleted: [Int], before: String, after: String) throws {
        let (document, state, undo) = try makeOpen(marks)
        #expect(names(document).joined(separator: " ") == before)
        let pages = Fixtures.sortedPages(of: document)
        undoable(undo) { state.deletePages(deleted.map { pages[$0 - 1] }, modelContext: context) }
        #expect(names(document).joined(separator: " ") == after)
        undo.undo()
        #expect(names(document).joined(separator: " ") == before)
        undo.redo()
        #expect(names(document).joined(separator: " ") == after)
    }

    /// One after the other, until nothing is left that says so.
    @Test func numbersOutlastAllOfTheirNeighbors() throws {
        let (document, state, _) = try makeOpen("100 ? 102 ? 104")
        for number in ["102", "100", "104"] {
            let page = try #require(document.sortedPages.first { $0.printedNumber == number })
            state.deletePages([page], modelContext: context)
        }
        #expect(names(document) == ["101", "103"])
        // Another reading doesn't change it. Someone can, and so does detection when it is turned on anew.
        let pages = document.sortedPages
        PageNumberDetector.apply([pages[0].uuid!: "99", pages[1].uuid!: "104"], to: document, added: [])
        #expect(names(document) == ["101", "103"])
        #expect(PageNumbering.setPrintedLabel("102", for: pages[1], in: document))
        #expect(names(document) == ["101", "102"])
        PageNumberDetector.apply([pages[0].uuid!: "99", pages[1].uuid!: "104"], to: document)
        #expect(names(document) == ["99", "102"])
    }

    /// Moving pages takes no number away either, and undoing it brings everything back as it was.
    @Test func numbersOutlastPagesThatAreMoved() throws {
        let (document, state, undo) = try makeOpen("50 52 53 100 ? 102 ? ? 104")
        let before = ["50", "52", "53", "100", "101", "102", "-", "-", "104"]
        #expect(names(document) == before)
        var pages = Fixtures.sortedPages(of: document)

        // 102 goes to the front; 101 stays what it is.
        undoable(undo) { state.applyReorder(of: [pages[5].persistentModelID], before: pages[0].persistentModelID) }
        #expect(names(document) == ["102", "50", "52", "53", "100", "101", "-", "-", "104"])
        undo.undo()
        #expect(names(document) == before)

        // A page without a number goes where one is missing, and gets it — and loses it again.
        pages = Fixtures.sortedPages(of: document)
        undoable(undo) { state.applyReorder(of: [pages[7].persistentModelID], before: pages[1].persistentModelID) }
        #expect(names(document) == ["50", "51", "52", "53", "100", "101", "102", "103", "104"])
        undo.undo()
        #expect(names(document) == before)
    }

    /// What was found stays when the text has lost it, and when a new reading says something else.
    @Test func readingAgainReplacesNoNumber() async throws {
        let printed: [String?] = ["21", "22", nil, "24", "25", nil, nil, "27", "28", "29"]
        let document = try await makeNumbered(printed)
        let before = ["21", "22", "23", "24", "25", "-", "-", "27", "28", "29"]
        #expect(names(document) == before)
        let pages = Fixtures.sortedPages(of: document)
        // Smart Cleanup took the numbers out.
        for (index, page) in pages.enumerated() { page.attributedText = NSAttributedString(string: text(index)) }
        try context.save()
        await PageNumberDetector.refresh(document)
        #expect(names(document) == before)

        // Every page is read again, and shows another number — also the one that had its own from its neighbors. Only the two without a number get theirs.
        for (index, page) in pages.enumerated() { page.attributedText = NSAttributedString(string: text(index, foot: "\(index + 51)")) }
        try context.save()
        await PageNumberDetector.refresh(document)
        #expect(names(document) == ["21", "22", "23", "24", "25", "56", "57", "27", "28", "29"])
    }

    /// A page without a number can get one by being read again, and closes the gap it was in. Seeing the number a page already had makes it the page's own.
    @Test func readingAgainAddsNumbers() throws {
        let document = try makeOpen("12 ? ? 15 16 ? 18").document
        #expect(names(document) == ["12", "13", "14", "15", "16", "17", "18"])
        let pages = Fixtures.sortedPages(of: document)
        PageNumberDetector.apply([pages[1].uuid!: "13", pages[2].uuid!: "41", pages[5].uuid!: "71"], to: document, added: [])
        #expect(names(document) == ["12", "13", "14", "15", "16", "17", "18"])
        #expect(pages.map(\.printedNumber) == ["12", "13", nil, "15", "16", nil, "18"])

        let other = try makeOpen("12 ? ? 14 ? 16").document
        #expect(names(other) == ["12", "-", "-", "14", "15", "16"])
        PageNumberDetector.apply([other.sortedPages[1].uuid!: "13"], to: other, added: [])
        #expect(names(other) == ["12", "13", "-", "14", "15", "16"])
    }

    /// A page that was just added goes by what is printed on it, whatever its neighbors say. Theirs stay.
    @Test func anAddedPageGoesByWhatIsPrintedOnIt() throws {
        let document = try makeOpen("12 ? 14 ? 16").document
        let pages = Fixtures.sortedPages(of: document)
        PageNumberDetector.apply([pages[1].uuid!: "57", pages[3].uuid!: "58"], to: document, added: [pages[1].uuid!])
        #expect(names(document) == ["12", "57", "14", "15", "16"])
    }

    /// Pages that are still in iCloud count as pages without a number.
    @Test func pagesOnTheirWayAreCounted() async throws {
        let document = try await makeNumbered((21...28).map(String.init))
        let missing = Fixtures.sortedPages(of: document)[3]
        document.pages?.removeAll { $0 === missing }
        context.delete(missing)
        Fixtures.sortedPages(of: document)[3].printedNumber = nil
        let labels = document.pageLabels()
        #expect(labels.printed == [1: "21", 2: "22", 3: "23", 4: "24", 5: "25", 6: "26", 7: "27", 8: "28"])
    }

    // MARK: The sheet

    @Test func theSheetSwitchesBetweenDetectionAndRanges() async throws {
        let document = Fixtures.makeProject(texts: feet.enumerated().map { text($0.offset, foot: $0.element) }, in: context)
        document.printedNumbering = ResolvedPrintedNumbering.simple(startPage: 3, startValue: 1, frontMatter: .roman).anchored(to: document.sortedPages)
        let ranges = names(document)
        let stored = document.printedNumberingData

        var draft = PageNumberingDraft(document: document)
        #expect(draft.isEnabled && !draft.usesDetection)
        draft.usesDetection = true
        draft.found = try #require(await PageNumberDetector.find(in: document)).labels
        draft.store(in: document)
        #expect(names(document) == ["i", "ii", "iii", "iv", "1", "2", "3", "4", "5", "6", "7", "-"])
        #expect(document.printedNumberingData == stored)

        // Opened and saved again: nothing happens.
        draft = PageNumberingDraft(document: document)
        #expect(draft.isEnabled && draft.usesDetection)
        let modified = document.lastModified
        draft.store(in: document)
        #expect(document.lastModified == modified && document.usesDetectedPageNumbers)

        // Back to the ranges, which are as they were; the numbers stay on the pages.
        draft.usesDetection = false
        draft.store(in: document)
        #expect(!document.usesDetectedPageNumbers && names(document) == ranges && document.printedNumberingData == stored)
        #expect(document.sortedPages[1].printedNumber == "ii")

        document.usesDetectedPageNumbers = true
        draft = PageNumberingDraft(document: document)
        draft.isEnabled = false
        draft.store(in: document)
        #expect(!document.hasPrintedNumbering)
    }

    /// Without ranges to go back to, turning detection off gives the ones the sheet shows.
    @Test func turningDetectionOffStartsWithTheRangesInTheSheet() async throws {
        let document = try await makeNumbered(feet)
        var draft = PageNumberingDraft(document: document)
        draft.usesDetection = false
        draft.startPage = 5
        draft.store(in: document)
        #expect(!document.usesDetectedPageNumbers)
        #expect(names(document) == ["i", "ii", "iii", "iv", "1", "2", "3", "4", "5", "6", "7", "8"])
    }

    // MARK: Separated and combined

    @Test func aSeparatedScanDividesItsNumbers() throws {
        func divided(_ number: String?, _ origin: PrintedNumberOrigin) -> [String?] {
            let page = Page(pageNumber: 1, text: "", imageData: nil), second = Page(pageNumber: 2, text: "", imageData: nil)
            page.printedNumber = number
            page.printedNumberOrigin = origin
            PageSeparationService.divide(page, with: second, displayRegions: [CGRect(x: 0, y: 0, width: 0.5, height: 1), CGRect(x: 0.5, y: 0, width: 0.5, height: 1)])
            return [page.printedNumber, second.printedNumber]
        }
        #expect(divided("42–43", .detected) == ["42", "43"])
        // It could be on either half; the new reading of both says which.
        #expect(divided("42", .detected) == [nil, nil])
        #expect(divided("42", .byHand) == ["42", nil])
    }

    /// Every page is called after combining what it was called before: detected, counted from ranges, or not numbered at all.
    @Test func combinedProjectsKeepTheirNumbers() async throws {
        let detected = try await makeNumbered(["ii", "iii", "iv", "v", nil, nil], named: "Detected")
        let ranges = Fixtures.makeProject(named: "Ranges", texts: ["a", "b", "c"], in: context)
        PageNumbering.startNumbering(at: ranges.sortedPages[1], style: .arabic, startValue: 7, in: ranges)
        let plain = Fixtures.makeProject(named: "Plain", texts: ["d", "e"], in: context)
        // Its first number is 5: the pages in front of it in the combined project must not be 4, 3, 2 and 1.
        let second = try await makeNumbered([nil, "5", "6", "7", "8"], named: "Second")
        #expect(names(second) == ["4", "5", "6", "7", "8"])
        let before = names(detected) + names(ranges) + ["-", "-"] + names(second)
        let numbersBefore = [detected, ranges, plain, second].map { $0.sortedPages.map(\.printedNumber) }

        struct Refused: Error {}
        #expect(throws: Refused.self) {
            try ProjectCombiner.combine([ranges, detected, plain, second], named: "All", context: context, save: { _ in throw Refused() })
        }
        #expect([detected, ranges, plain, second].map { $0.sortedPages.map(\.printedNumber) } == numbersBefore)
        #expect(!ranges.usesDetectedPageNumbers && names(ranges) == ["-", "7", "8"])
        #expect(detected.sortedPages.allSatisfy { $0.printedNumberOrigin == .detected })

        let combined = try ProjectCombiner.combine([detected, ranges, plain, second], named: "All", context: context).project
        #expect(combined.usesDetectedPageNumbers)
        #expect(names(combined) == before)
        #expect(combined.sortedPages.allSatisfy { !PageNumbering.isMarkedUnnumbered($0, in: combined) })
    }

    /// What doesn't add up inside one of the projects can still be put right in the combined one. The blank pages between two books stay out of both counts.
    @Test func aGapInACombinedProjectCanStillClose() throws {
        let first = try makeOpen("12 ? ? 14 ? ? ?").document
        let second = try makeOpen("? 2 3").document
        #expect(names(first) == ["12", "-", "-", "14", "-", "-", "-"] && names(second) == ["1", "2", "3"])
        let combined = try ProjectCombiner.combine([first, second], named: "Both", context: context).project
        #expect(names(combined) == ["12", "-", "-", "14", "-", "-", "-", "1", "2", "3"])
        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("combined-numbers")))
        state.setupNavigation(for: combined)
        state.deletePages([combined.sortedPages[1]], modelContext: context)
        #expect(names(combined) == ["12", "13", "14", "-", "-", "-", "1", "2", "3"])
    }

    // MARK: Names

    /// A scan of facing pages is found by either number, and a range of them reads as one.
    @Test func facingPagesHaveOneName() {
        let labels = PageLabels(total: 6, isNumbered: true, printed: [1: "40–41", 2: "42–43", 3: "44–45", 5: "48–49", 6: "50"])
        #expect(labels[2].short == "Page 42–43")
        for query in ["42", "43", "page 42", "page 43", "42–43", "42-43", "page 42-43"] { #expect(labels[2].matches(lowercasedQuery: query), "\(query)") }
        #expect(!labels[2].matches(lowercasedQuery: "44") && !labels[2].matches(lowercasedQuery: "page"))
        #expect(labels.rangeDescription(ofPages: [2]) == "42–43")
        #expect(labels.rangeDescription(ofPages: [1, 2, 3]) == "40–45")
        #expect(labels.rangeDescription(ofPages: [5, 6]) == "48–50")
        #expect(labels.turningPoints() == [1, 3, 4, 5, 6])
    }
}

// MARK: - While an import runs

@Suite("Page numbers during an import")
struct SeenPageNumberTests {
    let container = Fixtures.container()

    private func name(_ page: Page, _ activity: ImportActivity?) -> String {
        ImportActivity.name(of: page, otherwise: page.displayLabel, in: activity)?.short ?? "?"
    }

    @Test func numbersComeWithThePagesThatAreRead() async throws {
        let feet: [String?] = ["11", "12", nil, "14", "15", nil, nil, nil]
        let document = Fixtures.makeProject(texts: feet.enumerated().map { text($0.offset, foot: $0.element) }, in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        for page in pages[6...] { page.recognitionState = .pending }
        try container.mainContext.save()
        let activity = ImportActivity(documentID: document.persistentModelID, isNewProject: true, phase: .reading, queuedPageIDs: Set(pages[6...].map(\.persistentModelID)), currentPageID: pages[6].persistentModelID, totalCount: 8)

        // An import that doesn't look for numbers changes nothing.
        #expect(pages.map { name($0, activity) } == (1...8).map { "Page \($0)" })
        activity.seenPageNumbers = [:]
        #expect(pages.allSatisfy { name($0, activity) == "?" })
        activity.seenPageNumbers = try #require(await PageNumberDetector.preview(ofProject: document.persistentModelID, in: container, added: nil))
        #expect(pages.map { name($0, activity) } == ["Page 11", "Page 12", "Page 13", "Page 14", "Page 15", "?", "?", "?"])

        // Only to look at.
        #expect(!document.usesDetectedPageNumbers && !container.mainContext.hasChanges)
        #expect(pages.allSatisfy { $0.printedNumber == nil } && document.pageLabels()[1].short == "Page 1")
        #expect(name(pages[0], nil) == "Page 1")
        // Someone sets page ranges: those count at once.
        PageNumbering.startNumbering(at: pages[0], style: .roman, in: document)
        #expect(name(pages[0], activity) == "Page i" && name(pages[7], activity) == "Page viii")
    }

    /// Pages are added to a project that has its numbers: those stay in sight, with or without one.
    @Test func pagesFromBeforeKeepTheirNames() async throws {
        let feet: [String?] = ["11", "12", "13", nil, "17", "18", nil]
        let document = Fixtures.makeProject(texts: feet.enumerated().map { text($0.offset, foot: $0.element) }, in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        for (page, foot) in zip(pages, feet).prefix(4) { page.printedNumber = foot }
        document.usesDetectedPageNumbers = true
        pages[6].recognitionState = .pending
        try container.mainContext.save()

        let activity = ImportActivity(documentID: document.persistentModelID, isNewProject: false, phase: .reading, queuedPageIDs: [pages[6].persistentModelID], totalCount: 3)
        activity.readPageIDs = Set(pages[4...5].compactMap(\.uuid))
        activity.seenPageNumbers = [:]
        #expect(pages.map { name($0, activity) } == ["Page 11", "Page 12", "Page 13", "Import Page 4 of 7", "?", "?", "?"])
        activity.seenPageNumbers = try #require(await PageNumberDetector.preview(ofProject: document.persistentModelID, in: container, added: Set(pages[4...].compactMap(\.uuid))))
        #expect(pages.map { name($0, activity) } == ["Page 11", "Page 12", "Page 13", "Import Page 4 of 7", "Page 17", "Page 18", "?"])
        #expect(pages[4].printedNumber == nil)
    }
}

// MARK: - Importing

@Suite("Importing with page numbers", .serialized)
struct PageNumberImportTests {
    /// A page of large print with `number` at its foot.
    private static func scan(_ index: Int, number: String?) -> Data {
        let size = CGSize(width: 1200, height: 1700)
        let drawing = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        drawing.setFillColor(CGColor(gray: 1, alpha: 1))
        drawing.fill(CGRect(origin: .zero, size: size))
        func draw(_ text: String, in rect: CGRect, alignment: CTTextAlignment) {
            var alignment = alignment
            let style = withUnsafePointer(to: &alignment) { value in
                CTParagraphStyleCreate([CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: value)], 1)
            }
            let attributed = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Times New Roman" as CFString, 40, nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
                NSAttributedString.Key(kCTParagraphStyleAttributeName as String): style
            ])
            CTFrameDraw(CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(attributed), CFRange(location: 0, length: 0), CGPath(rect: rect, transform: nil), nil), drawing)
        }
        draw(Fixtures.prose(index, sentences: 8).joined(separator: " "), in: CGRect(x: 120, y: 400, width: 960, height: 1150), alignment: .left)
        if let number { draw(number, in: CGRect(x: 120, y: 120, width: 960, height: 70), alignment: .center) }
        return Fixtures.jpegData(drawing.makeImage()!)
    }

    /// From pictures to names, read by Vision — and with the setting off, as it always was.
    @Test(.timeLimit(.minutes(10)), arguments: [true, false])
    func aNewProjectIsNumbered(isOn: Bool) async throws {
        let defaults = UserDefaults.standard
        let before = defaults.object(forKey: DefaultsKey.detectPageNumbers)
        defaults.set(isOn, forKey: DefaultsKey.detectPageNumbers)
        defer { defaults.set(before, forKey: DefaultsKey.detectPageNumbers) }

        let numbers: [String?] = ["114", "115", nil, "117", "118", "119"]
        let images = numbers.enumerated().map { (data: Self.scan($0.offset, number: $0.element), fileName: "\($0.offset).jpg") }
        let pipeline = ProjectImportPipeline.shared
        let context = AppModelContainer.shared.mainContext
        let name = "Numbered \(UUID().uuidString.prefix(8))"
        // What is shown while the pages are read: looked at whenever one is done.
        var isLooking: [Bool] = [], hasStored = false, places: [Int] = []
        var activity: ImportActivity?
        let uuid = try await pipeline.createProject(named: name, images: images, engine: EngineChoice(configuration: .default)) { _ in
            guard let document = try? context.fetch(FetchDescriptor<Document>(predicate: #Predicate { $0.name == name })).first else { return }
            activity = pipeline.activity(for: document) ?? activity
            isLooking.append(activity?.seenPageNumbers != nil)
            places.append(activity?.currentPlace ?? 0)
            hasStored = hasStored || document.usesDetectedPageNumbers || document.unwrappedPages.contains { $0.printedNumber != nil }
        }
        let document = try #require(ProjectMaintenance.document(uuid: uuid, context: context))
        defer {
            context.delete(document)
            try? context.save()
        }
        #expect(isLooking == Array(repeating: isOn, count: 6) && !hasStored)
        #expect(places == Array(1...6))
        // The numbers did come while pages were being read.
        #expect(activity?.seenPageNumbers?.isEmpty == (isOn ? false : nil))
        #expect(pipeline.activity(for: document) == nil)
        guard isOn else {
            #expect(!document.usesDetectedPageNumbers && document.sortedPages.allSatisfy { $0.printedNumber == nil })
            return
        }
        #expect(document.usesDetectedPageNumbers)
        #expect(names(document) == ["114", "115", "116", "117", "118", "119"])

        // Added pages are looked at too, whatever the setting says by then.
        defaults.set(false, forKey: DefaultsKey.detectPageNumbers)
        try await pipeline.addPages(to: document, images: [(data: Self.scan(7, number: nil), fileName: "7.jpg"), (data: Self.scan(8, number: "121"), fileName: "8.jpg")], engine: EngineChoice(configuration: .default))
        #expect(names(document) == ["114", "115", "116", "117", "118", "119", "120", "121"])

        // A page put in behind 115 takes nothing from 116, and isn't one that is missing.
        try await pipeline.addPages(to: document, images: [(data: Self.scan(9, number: nil), fileName: "9.jpg")], insertAfter: 2, engine: EngineChoice(configuration: .default))
        #expect(names(document) == ["114", "115", "-", "116", "117", "118", "119", "120", "121"])
    }
}
