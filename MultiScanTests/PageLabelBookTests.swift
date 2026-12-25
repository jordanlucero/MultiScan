//
//  PageLabelBookTests.swift
//  MultiScanTests
//
//  The kept page names (`PageLabelBook`) are never out of date. Each change that can give a page another name is made, and the names that are kept are compared with names worked out anew.
//

import Foundation
import Observation
import SwiftData
import Testing
@testable import MultiScan

// SwiftUI has a `Document` too.
private typealias Document = MultiScan.Document

@Suite("Kept page names")
struct PageLabelBookTests {
    private let container = Fixtures.container()

    private func makeOpenProject(detected: Bool) -> (state: NavigationState, document: Document) {
        let document = Fixtures.makeProject(texts: (1...8).map { "text \($0)" }, in: container.mainContext)
        if detected {
            for (page, number) in zip(document.sortedPages, ["i", nil, "iii", "1", nil, "3", nil, "5"]) { page.printedNumber = number }
            document.usesDetectedPageNumbers = true
        } else {
            PageNumbering.startNumbering(at: document.sortedPages[2], style: .arabic, in: document)
        }
        let state = NavigationState()
        state.setupNavigation(for: document)
        return (state, document)
    }

    @Test(arguments: [true, false]) func aChangeToThePagesIsNoticed(detected: Bool) throws {
        let (state, document) = makeOpenProject(detected: detected)
        let context = container.mainContext
        #expect(state.pageLabels(of: document) == document.pageLabels())

        let changes: [(String, () throws -> Void)] = [
            ("a number is set by hand", { _ = PageNumbering.setPrintedLabel("7", for: document.sortedPages[3], in: document) }),
            ("a page has no number", { PageNumbering.setUnnumbered(true, page: document.sortedPages[4], in: document) }),
            ("two pages change places", {
                let pages = document.sortedPages
                (pages[0].pageNumber, pages[1].pageNumber) = (2, 1)
            }),
            ("a page is added", {
                let page = Page(pageNumber: 9, text: "nine", imageData: nil)
                context.insert(page)
                page.document = document
                document.totalPages = 9
            }),
            ("the project says it has more pages", { document.totalPages = 12 }),
            ("a page is moved", { state.movePages([document.sortedPages[2]], by: 1) }),
            ("pages are deleted", { state.deletePages([document.sortedPages[0], document.sortedPages[5]], modelContext: context) }),
            ("the numbering is switched", { document.usesDetectedPageNumbers.toggle() }),
            ("the ranges are gone", { document.printedNumbering = nil; document.usesDetectedPageNumbers = false })
        ]
        var renaming = 0
        for (name, change) in changes {
            let before = document.pageLabels()
            try change()
            #expect(state.pageLabels(of: document) == document.pageLabels(), "\(name)")
            if document.pageLabels() != before { renaming += 1 }
            for page in document.unwrappedPages { #expect(state.displayLabel(of: page) == page.displayLabel) }
        }
        // So that the comparison says something. (Not each of them does in both kinds of numbering.)
        #expect(renaming >= 6)
    }

    /// Whoever shows a name is told when it may be another one, whether it was worked out for them or was there already.
    @Test func whoeverAskedIsTold() {
        let (state, document) = makeOpenProject(detected: true)
        nonisolated(unsafe) var told: Set<String> = []
        withObservationTracking { _ = state.pageLabels(of: document) } onChange: { told.insert("first") }
        withObservationTracking { _ = state.pageLabels(of: document) } onChange: { told.insert("second") }

        state.nextPage()
        document.sortedPages[2].isDone = true
        document.sortedPages[2].sectionTitle = "The Harbour"
        #expect(told.isEmpty, "none of this gives a page another name")

        document.sortedPages[2].printedNumber = "iv"
        #expect(told == ["first", "second"])
    }

    /// What another device has changed is in the objects without a word to anybody, once they have been looked up again.
    @Test func aNumberFromAnotherDeviceIsShown() throws {
        let (state, document) = makeOpenProject(detected: true)
        try container.mainContext.save()
        #expect(state.pageLabels(of: document)[4].bare == "1")

        let elsewhere = ModelContext(container)
        let id = document.persistentModelID
        try #require(try elsewhere.fetch(FetchDescriptor<Page>(predicate: Page.isPage(ofProject: id))).first { $0.pageNumber == 4 }).printedNumber = "11"
        try elsewhere.save()

        // As `PageOrderFollower` does it.
        document.refetchWithPages()
        state.pagesDidChange()
        #expect(document.sortedPages[3].printedNumber == "11")
        #expect(state.pageLabels(of: document) == document.pageLabels())
    }
}
