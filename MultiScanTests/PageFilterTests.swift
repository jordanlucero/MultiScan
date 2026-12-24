//
//  PageFilterTests.swift
//  MultiScanTests
//

import Foundation
import Testing
@testable import MultiScan

@Suite("Page filter")
struct PageFilterTests {
    private func pages() -> [Page] {
        let first = Page(pageNumber: 1, text: "Alpha text", imageData: nil, originalFileName: "scan-one.jpg")
        let second = Page(pageNumber: 2, text: "Beta", imageData: nil, originalFileName: "scan-two.jpg")
        second.isDone = true
        let third = Page(pageNumber: 3, text: "Gamma alpha", imageData: nil, originalFileName: "scan-three.jpg")
        return [third, first, second] // deliberately unsorted
    }

    @Test func sortsByPageNumber() {
        #expect(PageFilter.apply(to: pages()).map(\.pageNumber) == [1, 2, 3])
    }

    @Test func filtersByReviewStatus() {
        #expect(PageFilter.apply(to: pages(), option: .done).map(\.pageNumber) == [2])
        #expect(PageFilter.apply(to: pages(), option: .notDone).map(\.pageNumber) == [1, 3])
        #expect(PageFilterOption.done.matches(pages()[2]))
    }

    @Test func searchesTextNumberAndFilename() {
        #expect(PageFilter.apply(to: pages(), searchText: "ALPHA").map(\.pageNumber) == [1, 3])
        #expect(PageFilter.apply(to: pages(), searchText: "2").map(\.pageNumber) == [2])
        #expect(PageFilter.apply(to: pages(), searchText: "scan-three").map(\.pageNumber) == [3])
        #expect(PageFilter.apply(to: pages(), searchText: "zzz").isEmpty)
    }

    /// The letters of "Page" are in every page's label; a search for a word they contain is still a search for that word.
    @Test func partsOfTheWordPageDoNotMatchEveryPage() {
        let pages = pages() + [Page(pageNumber: 4, text: "The age of steam", imageData: nil, originalFileName: "scan-four.jpg")]
        #expect(PageFilter.apply(to: pages, searchText: "age").map(\.pageNumber) == [4])
        #expect(PageFilter.apply(to: pages, searchText: "Page").isEmpty)
        #expect(PageFilter.apply(to: pages, searchText: "pag").isEmpty)
        let label = PageDisplayLabel.plain(number: 3, total: 4).short
        #expect(PageFilter.apply(to: pages, searchText: label).map(\.pageNumber) == [3])
    }

    /// A page is searched for by the number the lists show, which is the printed one where there is one.
    @Test func searchesThePrintedNumbers() {
        // Pages i–iii, a plate without a number, then 1–16; the text says nothing about them.
        let pages = (1...20).map { Page(pageNumber: $0, text: "", imageData: nil, originalFileName: nil) }
        var printed = [1: "i", 2: "ii", 3: "iii"]
        for number in 5...20 { printed[number] = String(number - 4) }
        let labels = PageLabels(total: 20, isNumbered: true, printed: printed)
        func found(_ query: String) -> [Int] {
            PageFilter.apply(to: pages, searchText: query, labels: labels).map(\.pageNumber)
        }
        #expect(found("12") == [16])
        #expect(found(labels[16].short) == [16])
        // Roman numerals: the whole of it, or "i" would be every page with an i.
        #expect(found("II") == [2])
        #expect(found(labels[3].short) == [3])
        // The plate goes by its place in the import, and by no other number of its label.
        #expect(found("4") == [4, 8, 18])
        #expect(found(labels[4].short) == [4])
        #expect(found("20").isEmpty)
    }

    /// The pages of a PDF have no file name of their own; the one the import gives them is not something to search for.
    @Test func theMadeUpNamesOfPDFPagesAreNotSearched() {
        let made = PageDisplayLabel.plain(number: 12, total: 12).short
        #expect(PageFilter.isMadeUpName(made))
        #expect(PageFilter.isMadeUpName(OCRService.separatedFileName(made, position: 1)))
        #expect(!PageFilter.isMadeUpName(made + ".jpg"))
        #expect(!PageFilter.isMadeUpName("scan-one.jpg"))

        let pages = (1...3).map { Page(pageNumber: $0, text: "", imageData: nil, originalFileName: PageDisplayLabel.plain(number: $0, total: 3).short) }
        #expect(PageFilter.apply(to: pages, searchText: "page").isEmpty)
        #expect(PageFilter.apply(to: pages, searchText: "3").map(\.pageNumber) == [3])
    }

    /// Previous, Next and the page lists ask again and again. A page's text is looked through once, and again when it was written.
    @Test func whatASearchFoundIsRememberedUntilTheTextIsWritten() {
        let pages = pages()
        let search = PageTextSearch()
        func found(_ query: String) -> [Int] {
            PageFilter.apply(to: pages, searchText: query, textSearch: search).map(\.pageNumber)
        }
        #expect(found("alpha") == [1, 3])

        // Page 2, written the way everything writes a page's text.
        pages[2].attributedText = NSAttributedString(string: "now with Alpha")
        pages[1].attributedText = NSAttributedString(string: "no longer")
        #expect(found("alpha") == [2, 3])
        #expect(found("gamma") == [3])
        #expect(found("alpha") == [2, 3])

        // Not looked at again: nothing says that the text was written.
        pages[0].plainText = ""
        #expect(found("alpha") == [2, 3])
    }

    @Test func combinesStatusAndText() {
        #expect(PageFilter.apply(to: pages(), option: .notDone, searchText: "alpha").map(\.pageNumber) == [1, 3])
        #expect(PageFilter.apply(to: pages(), option: .done, searchText: "alpha").isEmpty)
    }
}
