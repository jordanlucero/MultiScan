//
//  NavigationStateTests.swift
//  MultiScanTests
//

import Foundation
import SwiftData
import Testing
@testable import MultiScan

@Suite("Navigation state")
struct NavigationStateTests {
    let container = Fixtures.container()

    private func makeState(_ texts: [String]) -> (NavigationState, Document) {
        let document = Fixtures.makeProject(texts: texts, in: container.mainContext)
        let settings = NavigationSettings(defaults: Fixtures.defaults("navigation-\(UUID().uuidString)"))
        let state = NavigationState(settings: settings)
        state.setupNavigation(for: document)
        return (state, document)
    }

    @Test func sequentialNavigationWalksPagesInOrder() {
        let (state, _) = makeState(["A", "B", "C"])
        #expect(state.currentPageNumber == 1)
        #expect(!state.hasPrevious)
        #expect(state.hasNext)
        #expect(state.totalPageCount == 3)
        #expect(state.donePageCount == 0)

        state.nextPage()
        #expect(state.currentPageNumber == 2)
        state.nextPage()
        #expect(state.currentPageNumber == 3)
        #expect(!state.hasNext)
        state.nextPage()
        #expect(state.currentPageNumber == 3)

        state.previousPage()
        #expect(state.currentPageNumber == 2)
        state.goToPage(pageNumber: 1)
        #expect(state.currentPageNumber == 1)
        #expect(state.currentPage?.plainText == "A")
    }

    @Test func togglingDoneUpdatesCounts() {
        let (state, _) = makeState(["A", "B"])
        state.toggleCurrentPageDone()
        #expect(state.currentPage?.isDone == true)
        #expect(state.donePageCount == 1)
        state.toggleCurrentPageDone()
        #expect(state.donePageCount == 0)
    }

    @Test func filteredSequentialNavigationSkipsNonMatchingPages() {
        let (state, document) = makeState(["A", "B", "C", "D", "E"])
        let pages = Fixtures.sortedPages(of: document)
        pages[1].isDone = true
        pages[3].isDone = true
        state.activeStatusFilter = .notDone
        #expect(state.isFilterActive)

        state.nextPage()
        #expect(state.currentPageNumber == 3)
        state.nextPage()
        #expect(state.currentPageNumber == 5)
        #expect(!state.hasNext)
        state.nextPage()
        #expect(state.currentPageNumber == 5)

        state.previousPage()
        #expect(state.currentPageNumber == 3)
        state.previousPage()
        #expect(state.currentPageNumber == 1)
        #expect(!state.hasPrevious)
    }

    @Test func textFilterNarrowsNavigationToo() {
        let (state, _) = makeState(["apple", "pear", "apple pie"])
        state.activeSearchText = "apple"
        state.nextPage()
        #expect(state.currentPageNumber == 3)
    }

    @Test func shuffledNavigationVisitsUndonePagesAndKeepsHistory() {
        let (state, document) = makeState(["A", "B", "C"])
        state.toggleRandomization()
        #expect(state.isRandomized)
        #expect(state.currentPageNumber == 1)

        state.nextPage()
        let visited = state.currentPageNumber
        #expect(visited == 2 || visited == 3)
        state.previousPage()
        #expect(state.currentPageNumber == 1)

        for page in document.unwrappedPages { page.isDone = true }
        #expect(!state.hasNext)

        state.toggleRandomization()
        #expect(!state.isRandomized)
        #expect(state.currentPageNumber == 1)
    }

    @Test func movePageRenumbersAndKeepsSelectionOnTheSamePage() {
        let (state, document) = makeState(["A", "B", "C"])
        let pages = Fixtures.sortedPages(of: document)
        let (a, b, c) = (pages[0], pages[1], pages[2])

        #expect(!state.canMoveCurrentPageUp)
        #expect(state.canMoveCurrentPageDown)

        state.goToPage(pageNumber: 2)
        let versionBefore = state.pageOrderVersion
        state.movePage(c, by: -1)

        #expect(a.pageNumber == 1)
        #expect(c.pageNumber == 2)
        #expect(b.pageNumber == 3)
        #expect(state.currentPage === b)
        #expect(state.currentPageNumber == 3)
        #expect(state.pageOrderVersion == versionBefore + 1)
        #expect(TextExportCacheService.loadFreshCache(from: document)?.pages.map(\.plainText) == ["A", "C", "B"])
    }

    @Test func applyReorderMovesDraggedPagesBeforeTarget() {
        let (state, document) = makeState(["A", "B", "C"])
        let pages = Fixtures.sortedPages(of: document)
        state.applyReorder(of: [pages[2].persistentModelID], before: pages[0].persistentModelID)
        #expect(pages.map(\.pageNumber) == [2, 3, 1])

        state.applyReorder(of: [pages[0].persistentModelID], before: nil)
        #expect(pages.map(\.pageNumber) == [3, 2, 1])
    }

    @Test func reordersAreUndoable() {
        let (state, document) = makeState(["A", "B", "C"])
        let pages = Fixtures.sortedPages(of: document)
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        state.undoManager = undoManager

        undoManager.beginUndoGrouping()
        state.movePage(pages[2], by: -1)
        undoManager.endUndoGrouping()
        #expect(pages[2].pageNumber == 2)
        #expect(undoManager.canUndo)

        undoManager.undo()
        #expect(pages[2].pageNumber == 3)
        #expect(pages[1].pageNumber == 2)
        #expect(undoManager.canRedo)

        undoManager.redo()
        #expect(pages[2].pageNumber == 2)
    }

    @Test func rotationsAreUndoable() {
        let (state, document) = makeState(["A", "B"])
        let page = Fixtures.sortedPages(of: document)[0]
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        state.undoManager = undoManager

        undoManager.beginUndoGrouping()
        state.rotatePage(page, by: 90)
        undoManager.endUndoGrouping()
        undoManager.beginUndoGrouping()
        state.rotatePage(page, by: 90)
        undoManager.endUndoGrouping()
        #expect(page.rotation == 180)
        #expect(undoManager.undoActionName == String(localized: "Rotate Clockwise"))

        undoManager.undo()
        #expect(page.rotation == 90)
        undoManager.undo()
        #expect(page.rotation == 0)
        #expect(undoManager.redoActionName == String(localized: "Rotate Clockwise"))

        undoManager.redo()
        #expect(page.rotation == 90)

        undoManager.beginUndoGrouping()
        state.rotatePage(page, by: 270)
        undoManager.endUndoGrouping()
        #expect(page.rotation == 0)
        #expect(undoManager.undoActionName == String(localized: "Rotate Counterclockwise"))
        undoManager.undo()
        #expect(page.rotation == 90)
    }

    @Test func deletingTheCurrentPageMovesToItsSuccessor() {
        let (state, document) = makeState(["A", "B", "C"])
        let pages = Fixtures.sortedPages(of: document)
        state.goToPage(pageNumber: 2)

        state.deletePage(pages[1], modelContext: container.mainContext)

        #expect(document.totalPages == 2)
        #expect(document.unwrappedPages.count == 2)
        #expect(pages[0].pageNumber == 1)
        #expect(pages[2].pageNumber == 2)
        #expect(state.currentPageNumber == 2)
        #expect(state.currentPage?.plainText == "C")
        #expect(state.totalPageCount == 2)
        #expect(TextExportCacheService.loadFreshCache(from: document)?.pages.map(\.plainText) == ["A", "C"])
    }

    @Test func deletingTheLastPageSelectsTheNewLast() {
        let (state, document) = makeState(["A", "B"])
        let pages = Fixtures.sortedPages(of: document)
        state.goToPage(pageNumber: 2)
        state.deletePage(pages[1], modelContext: container.mainContext)
        #expect(state.currentPageNumber == 1)
        #expect(!state.hasNext)
    }

    /// A confirmation that came up a second time held the page its first answer had deleted; deleting it "again" took one more off the page count, dropped a live page's cache entry, and gave two pages the same number.
    @Test func deletingAPageThatIsAlreadyGoneChangesNothing() {
        let (state, document) = makeState(["A", "B", "C", "D"])
        let pages = Fixtures.sortedPages(of: document)
        state.goToPage(pageNumber: 4)
        state.deletePage(pages[1], modelContext: container.mainContext)
        let storage = document.cachedStorageBytes

        state.deletePage(pages[1], modelContext: container.mainContext)

        #expect(document.totalPages == 3)
        #expect(Fixtures.sortedPages(of: document).map(\.pageNumber) == [1, 2, 3])
        #expect(document.cachedStorageBytes == storage)
        #expect(state.currentPage?.plainText == "D")
        #expect(TextExportCacheService.loadFreshCache(from: document)?.pages.map(\.plainText) == ["A", "C", "D"])
    }

    @Test func deletingAPageKeepsTheStorageFigureExactWithoutRecountingTheProject() {
        let (state, document) = makeState(["A", "B is a longer page", "C"])
        document.recalculateStorageSize()
        let before = document.cachedStorageBytes
        #expect(before > 0)

        state.deletePage(Fixtures.sortedPages(of: document)[1], modelContext: container.mainContext)

        let kept = document.cachedStorageBytes
        #expect(kept < before)
        document.recalculateStorageSize()
        #expect(kept == document.cachedStorageBytes)
    }

    // MARK: A project that changes while it is open

    @Test func importStatusStandsInForThePageAndChoosingAPageLeavesIt() {
        let (state, _) = makeState(["A", "B", "C"])
        state.goToPage(pageNumber: 2)

        state.showImportStatus()
        #expect(state.showsImportStatus)
        #expect(state.currentPageNumber == nil)
        #expect(state.currentPage == nil)
        #expect(!state.hasNext && !state.hasPrevious)
        // Previous/Next do nothing while there is no page on screen.
        state.nextPage()
        #expect(state.showsImportStatus)

        // Leaving it comes back to the page it stood in for.
        state.hideImportStatus()
        #expect(state.currentPageNumber == 2)

        state.showImportStatus()
        state.goToPage(pageNumber: 3)
        #expect(!state.showsImportStatus)
        #expect(state.currentPageNumber == 3)
    }

    @Test func pagesInsertedBeforeTheCurrentPageDoNotChangeWhatIsOnScreen() throws {
        let (state, document) = makeState(["A", "B", "C"])
        state.goToPage(pageNumber: 2)
        let onScreen = try #require(state.currentPage)

        // What an import does when pages are inserted at the front: the existing pages move up, and the new ones arrive waiting to be read.
        for page in document.unwrappedPages { page.pageNumber += 2 }
        for number in 1...2 {
            let page = Page(pending: number, imageData: nil, originalFileName: nil)
            page.document = document
            document.pages?.append(page)
        }
        document.totalPages = 5

        state.pagesDidChange()

        #expect(state.currentPage === onScreen)
        #expect(state.currentPageNumber == 4)
        #expect(state.totalPageCount == 5)
        state.previousPage()
        #expect(state.currentPageNumber == 3)
    }

    @Test func aProjectOpenedBeforeItsFirstPageArrivesShowsTheFirstPageOnceItDoes() {
        let (state, document) = makeState([])
        #expect(state.currentPageNumber == nil)

        for number in 1...2 {
            let page = Page(pending: number, imageData: nil, originalFileName: nil)
            page.document = document
            document.pages?.append(page)
        }
        state.pagesDidChange()

        #expect(state.currentPageNumber == 1)
        #expect(state.hasNext)
    }

    // MARK: Deleting a page that isn't the one on screen

    @Test func deletingAnEarlierPageKeepsTheSamePageOnScreen() {
        let (state, document) = makeState(["A", "B", "C", "D", "E"])
        let pages = Fixtures.sortedPages(of: document)
        state.goToPage(pageNumber: 4)
        #expect(state.currentPage?.plainText == "D")

        // Page 2 goes: "D" is page 3 now, and it is still the page showing.
        state.deletePage(pages[1], modelContext: container.mainContext)
        #expect(state.currentPage?.plainText == "D")
        #expect(state.currentPageNumber == 3)

        // A later page going changes nothing about where we are.
        state.deletePage(pages[4], modelContext: container.mainContext)
        #expect(state.currentPage?.plainText == "D")
        #expect(state.currentPageNumber == 3)

        // And sequential navigation carries on from the page, not from the old slot.
        state.previousPage()
        #expect(state.currentPage?.plainText == "C")
    }

    @Test func shuffledHistoryFollowsItsPagesThroughADeletion() {
        let (state, document) = makeState(["A", "B", "C", "D", "E"])
        let pages = Fixtures.sortedPages(of: document)
        state.goToPage(pageNumber: 4)
        state.toggleRandomization()          // history: D
        state.goToPage(pageNumber: 5)        // history: D, E
        #expect(state.currentPage?.plainText == "E")

        state.deletePage(pages[0], modelContext: container.mainContext)
        #expect(state.currentPage?.plainText == "E")

        // "Previous" goes back to the page that was visited, at the number it has now.
        state.previousPage()
        #expect(state.currentPage?.plainText == "D")
        #expect(state.currentPageNumber == 3)
    }

    @Test func aVisitedPageThatWasDeletedLeavesTheShuffledHistory() {
        let (state, document) = makeState(["A", "B", "C", "D"])
        let pages = Fixtures.sortedPages(of: document)
        state.goToPage(pageNumber: 1)
        state.toggleRandomization()          // history: A
        state.goToPage(pageNumber: 2)        // history: A, B
        state.goToPage(pageNumber: 4)        // history: A, B, D

        state.deletePage(pages[1], modelContext: container.mainContext)   // B
        #expect(state.currentPage?.plainText == "D")
        state.previousPage()
        #expect(state.currentPage?.plainText == "A")

        // Whatever else is further back (shuffled order starts on a page of its own choosing), it is never the deleted page and never a number without a page.
        var earlier: [String] = []
        while state.hasPrevious {
            state.previousPage()
            earlier.append(state.currentPage?.plainText ?? "no page")
        }
        #expect(!earlier.contains("B"))
        #expect(!earlier.contains("no page"))
    }

    @Test func shuffledOrderInAProjectWithoutPagesDoesNotTrap() {
        let (state, _) = makeState([])
        state.toggleRandomization()
        #expect(!state.hasNext)
        #expect(!state.hasPrevious)
        state.nextPage()
        #expect(state.currentPage == nil)
    }

    @Test func goingToAPageThatDoesNotExistIsIgnoredInShuffledOrder() {
        let (state, _) = makeState(["A", "B", "C"])
        state.goToPage(pageNumber: 2)
        state.toggleRandomization()
        state.goToPage(pageNumber: 40)
        #expect(state.currentPage?.plainText == "B")
    }
}
