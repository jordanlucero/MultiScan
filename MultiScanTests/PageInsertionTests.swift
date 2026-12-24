//
//  PageInsertionTests.swift
//  MultiScanTests
//
//  Where "Insert Pages Before" and "After" put their pages when the project has changed while the photo picker was open.
//

import Foundation
import SwiftData
import Testing
@testable import MultiScan

@Suite("Page insertion")
struct PageInsertionTests {
    let container = Fixtures.container()

    /// What an import does to a two-page scan: the page keeps its identity as the first half, and the second goes in right after it.
    private func split(_ page: Page, in document: Document) throws {
        for other in document.unwrappedPages where other.pageNumber > page.pageNumber { other.pageNumber += 1 }
        let second = Page(pageNumber: page.pageNumber + 1, text: "\(page.plainText)2", imageData: nil)
        second.document = document
        document.pages?.append(second)
        let scan = SharedScan(imageData: Data([1]), originalFileName: nil, document: document)
        container.mainContext.insert(scan)
        document.sharedScans?.append(scan)
        for (index, half) in [page, second].enumerated() {
            half.sharedScan = scan
            half.splitPosition = index + 1
        }
        try container.mainContext.save()
    }

    /// The text of the page the new ones go behind.
    private func pageText(at place: Int?, in document: Document) -> String? {
        document.unwrappedPages.first { $0.pageNumber == place }?.plainText
    }

    @Test func thePlaceIsThePageAndNotItsNumber() throws {
        let document = Fixtures.makeProject(texts: ["A", "B", "C", "D"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        let (before, after) = (PageInsertion(.before, pages[2]), PageInsertion(.after, pages[2]))
        let first = PageInsertion(.before, pages[0])

        try split(pages[0], in: document)
        #expect(pageText(at: after.place(in: document), in: document) == "C")
        #expect(pageText(at: before.place(in: document), in: document) == "B")
        #expect(first.place(in: document) == 0)
    }

    @Test func aPageThatWasSeparatedMeanwhileStaysTogether() throws {
        let document = Fixtures.makeProject(texts: ["A", "B", "C"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        let (after, beforeNext) = (PageInsertion(.after, pages[1]), PageInsertion(.before, pages[2]))
        try split(pages[1], in: document)
        #expect(pageText(at: after.place(in: document), in: document) == "B2")
        #expect(pageText(at: beforeNext.place(in: document), in: document) == "B2")

        // Chosen on a half: between the two is what was meant.
        #expect(pageText(at: PageInsertion(.after, pages[1]).place(in: document), in: document) == "B")
    }

    @Test func aPageThatIsGoneIsNoPlace() throws {
        let document = Fixtures.makeProject(texts: ["A", "B"], in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[0]
        let insertion = PageInsertion(.after, page)
        document.pages?.removeAll { $0 === page }
        container.mainContext.delete(page)
        #expect(insertion.place(in: document) == nil)
    }
}
