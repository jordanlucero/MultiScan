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

    private func makeState(_ texts: [String], isSyncing: Bool = false, hasBeenMirrored: Bool = false) -> (NavigationState, Document) {
        let document = Fixtures.makeProject(texts: texts, in: container.mainContext)
        let settings = NavigationSettings(defaults: Fixtures.defaults("navigation"))
        let state = NavigationState(settings: settings, isSyncing: isSyncing, hasBeenMirrored: hasBeenMirrored)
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
        state.toggleReviewed(state.actionPages)
        #expect(state.currentPage?.isDone == true)
        #expect(state.donePageCount == 1)
        state.toggleReviewed(state.actionPages)
        #expect(state.donePageCount == 0)
    }

    // MARK: Going on after a page is marked reviewed

    @Test func markingReviewedStaysOnThePageByDefault() {
        let (state, _) = makeState(["A", "B"])
        state.toggleReviewed(state.actionPages)
        #expect(state.currentPageNumber == 1)
    }

    @Test func markingReviewedGoesToTheNextPageInOrder() {
        let (state, document) = makeState(["A", "B", "C"])
        state.navigationSettings.advancesAfterReview = true
        let pages = Fixtures.sortedPages(of: document)

        state.toggleReviewed(state.actionPages)
        #expect(pages.map(\.isDone) == [true, false, false])
        #expect(state.currentPageNumber == 2)

        // Taking the mark off stays.
        state.goToPage(pageNumber: 1)
        state.toggleReviewed(state.actionPages)
        #expect(!pages[0].isDone)
        #expect(state.currentPageNumber == 1)

        // So does marking the last page.
        state.goToPage(pageNumber: 3)
        state.toggleReviewed(state.actionPages)
        #expect(pages[2].isDone)
        #expect(state.currentPageNumber == 3)
    }

    @Test func markingReviewedInShuffledOrderVisitsEveryPageOnce() {
        let (state, document) = makeState(["A", "B", "C", "D", "E"])
        state.navigationSettings.advancesAfterReview = true
        state.toggleRandomization()

        var visited: [Int?] = []
        for _ in 1...5 {
            visited.append(state.currentPageNumber)
            state.toggleReviewed(state.actionPages)
        }
        #expect(Set(visited) == [1, 2, 3, 4, 5])
        #expect(document.unwrappedPages.allSatisfy { $0.isDone })
        // Nothing left to go to: the last one stays, and Previous leads back.
        #expect(state.currentPageNumber == visited.last)
        state.previousPage()
        #expect(state.currentPageNumber == visited[3])
    }

    /// The page just marked no longer matches the filter it was found by.
    @Test func markingReviewedFollowsTheFilter() {
        let (state, document) = makeState(["A", "B", "C"])
        state.navigationSettings.advancesAfterReview = true
        Fixtures.sortedPages(of: document)[1].isDone = true
        state.activeStatusFilter = .notDone

        state.toggleReviewed(state.actionPages)
        #expect(state.currentPageNumber == 3)
    }

    @Test func markingOtherOrSeveralPagesReviewedStaysOnThePage() {
        let (state, document) = makeState(["A", "B", "C", "D"])
        state.navigationSettings.advancesAfterReview = true
        let pages = Fixtures.sortedPages(of: document)

        state.toggleReviewed([pages[3]])
        #expect(state.currentPageNumber == 1)
        state.toggleReviewed([pages[0], pages[1]])
        #expect(pages.map(\.isDone) == [true, true, false, true])
        #expect(state.currentPageNumber == 1)

        state.goToPage(pageNumber: 3)
        state.selection.begin()
        state.toggleReviewed([pages[2]])
        #expect(pages[2].isDone)
        #expect(state.currentPageNumber == 3)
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
        // Nothing has been visited before this page.
        #expect(!state.hasPrevious)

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

        #expect(!state.canMovePages([a], by: -1))
        #expect(state.canMovePages([a], by: 1))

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
        state.rotatePages([page], by: 90)
        undoManager.endUndoGrouping()
        undoManager.beginUndoGrouping()
        state.rotatePages([page], by: 90)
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
        state.rotatePages([page], by: 270)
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

        #expect(!state.hasPrevious)
    }

    @Test func choosingThePageOnScreenIsNotAnotherVisit() {
        let (state, _) = makeState(["A", "B", "C"])
        state.toggleRandomization()          // history: A
        state.goToPage(pageNumber: 2)        // history: A, B
        state.goToPage(pageNumber: 2)
        state.previousPage()
        #expect(state.currentPage?.plainText == "A")
        #expect(!state.hasPrevious)
    }

    /// The way back leads over a page that is gone: what was visited before and after it is one place, not two.
    @Test func aDeletionBetweenTwoVisitsToAPageLeavesOne() {
        let (state, document) = makeState(["A", "B", "C", "D"])
        let pages = Fixtures.sortedPages(of: document)
        state.toggleRandomization()          // history: A
        for number in [3, 1, 2, 1] { state.goToPage(pageNumber: number) }   // A, C, A, B, A

        state.deletePage(pages[1], modelContext: container.mainContext)     // B
        #expect(state.currentPage?.plainText == "A")
        state.previousPage()
        #expect(state.currentPage?.plainText == "C")
        state.previousPage()
        #expect(state.currentPage?.plainText == "A")
        #expect(!state.hasPrevious)
    }

    // MARK: Pages changed by another window or another device

    @Test func aPageThatArrivesCanBeOpened() throws {
        let (state, document) = makeState(["A", "B"])
        let version = state.pageOrderVersion
        state.pagesDidChange()
        // Nothing has changed: the shuffled order and Smart Cleanup's analysis stay as they are.
        #expect(state.pageOrderVersion == version)

        let page = Page(pageNumber: 3, text: "C", imageData: nil)
        page.document = document
        document.pages?.append(page)
        try container.mainContext.save()
        state.pagesDidChange()
        #expect(state.pageOrderVersion == version + 1)
        state.goToPage(pageNumber: 3)
        #expect(state.currentPage === page)

        // This window's own changes are known already.
        state.movePages([page], by: -1)
        #expect(state.pageOrderVersion == version + 2)
        state.pagesDidChange()
        #expect(state.pageOrderVersion == version + 2)
    }

    @Test func renumberingFromElsewhereNeverSwitchesThePageOnScreen() throws {
        let (state, document) = makeState(["A", "B", "C", "D"])
        let pages = Fixtures.sortedPages(of: document)
        state.goToPage(pageNumber: 3)

        document.pages?.removeAll { $0 === pages[0] }
        container.mainContext.delete(pages[0])
        for page in pages.dropFirst() { page.pageNumber -= 1 }
        // Also before navigation has caught up: the viewer and the editor go by this.
        #expect(state.currentPage === pages[2])

        state.pagesDidChange()
        #expect(state.currentPage === pages[2])
        #expect(state.currentPageNumber == 2)
        state.nextPage()
        #expect(state.currentPage === pages[3])
        #expect(!state.hasNext)
    }

    // MARK: Pages that haven't arrived yet

    /// Pages 1, 2, 3, 40 and 41 of 300 are here.
    private func makeArrivingState(isSyncing: Bool, hasBeenMirrored: Bool = false) -> (NavigationState, [Page]) {
        let (state, document) = makeState(["1", "2", "3", "40", "41"], isSyncing: isSyncing, hasBeenMirrored: hasBeenMirrored)
        let pages = Fixtures.sortedPages(of: document)
        (pages[3].pageNumber, pages[4].pageNumber) = (40, 41)
        document.totalPages = 300
        state.pagesDidChange()
        return (state, pages)
    }

    enum PageChange: CaseIterable {
        case delete, move, reorder
    }

    /// Also when sync was turned off before all of it had come down: the missing pages are still in iCloud.
    @Test(arguments: PageChange.allCases, [true, false])
    func aProjectThatIsStillArrivingIsNotRenumberedWithoutAsking(change: PageChange, isSyncing: Bool) throws {
        let (state, pages) = makeArrivingState(isSyncing: isSyncing, hasBeenMirrored: true)
        let numbers = { pages.filter { !$0.isDeleted }.map(\.pageNumber) }
        func perform() {
            switch change {
            case .delete: state.deletePages([pages[1]], modelContext: container.mainContext)
            case .move: state.movePages([pages[1]], by: 1)
            case .reorder: state.applyReorder(of: [pages[1].persistentModelID], before: nil)
            }
        }
        perform()
        #expect(numbers() == [1, 2, 3, 40, 41])
        try #require(state.incompleteProjectQuestion != nil)

        state.dismissIncompleteProjectQuestion()
        #expect(numbers() == [1, 2, 3, 40, 41])

        // Pages can be missing for good. Whoever says so gets what was asked for, and isn't asked again.
        perform()
        state.changePagesAnyway(try #require(state.incompleteProjectQuestion))
        #expect(state.incompleteProjectQuestion == nil)
        #expect(numbers() != [1, 2, 3, 40, 41])
        #expect(state.mayChangePages(orElse: { _ in }))
    }

    /// The other half has no picture of its own.
    @Test(arguments: [true, false])
    func theScanOfAHalfThatHasNotArrivedIsNotDeletedWithoutAsking(isSyncing: Bool) throws {
        let (state, pages) = makeArrivingState(isSyncing: isSyncing, hasBeenMirrored: true)
        let document = try #require(state.selectedDocument)
        let scan = SharedScan(imageData: Data([1]), originalFileName: nil, document: document)
        container.mainContext.insert(scan)
        document.sharedScans?.append(scan)
        pages[2].sharedScan = scan
        pages[2].splitPosition = 1
        try container.mainContext.save()

        state.deletePages([pages[2]], modelContext: container.mainContext)
        #expect(state.incompleteProjectQuestion != nil)
        #expect(document.unwrappedSharedScans.count == 1 && pages[2].sharedScan === scan)
    }

    @Test func aProjectShortOfPagesIsLeftAloneOnlyInAStoreThatHasBeenInICloud() {
        let (state, pages) = makeArrivingState(isSyncing: false)
        state.deletePages([pages[1]], modelContext: container.mainContext)
        #expect(state.incompleteProjectQuestion == nil)
        #expect(pages[4].pageNumber == 4)

        // Everything is here.
        let (complete, _) = makeState(["A", "B"], isSyncing: true)
        #expect(complete.mayChangePages(orElse: { _ in }))
    }

    /// Undoing would renumber the pages, too. The deleted page is only in the undo history, so the action must not be used up.
    @Test func anUndoThatHasToWaitIsStillThereAfterwards() async throws {
        let (state, document) = makeState(["A", "B", "C", "D"], isSyncing: true)
        let pages = Fixtures.sortedPages(of: document)
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        state.undoManager = undoManager
        func act(_ body: () -> Void) {
            undoManager.beginUndoGrouping()
            body()
            undoManager.endUndoGrouping()
        }
        act { state.deletePages([pages[0]], modelContext: container.mainContext) }
        act { state.movePages([pages[1]], by: 1) }
        act { state.rotatePages([pages[1]], by: 90) }
        undoManager.undo()
        let (undoName, redoName) = (undoManager.undoActionName, undoManager.redoActionName)
        func texts() -> [String] { Fixtures.sortedPages(of: document).map(\.plainText) }
        #expect(texts() == ["C", "B", "D"])

        // The reorder, refused.
        document.totalPages += 1
        undoManager.undo()
        for _ in 0..<100 where undoManager.undoActionName != undoName { await Task.yield() }
        #expect(texts() == ["C", "B", "D"])
        #expect(undoManager.undoActionName == undoName && undoManager.redoActionName == redoName)
        try #require(state.incompleteProjectQuestion != nil)
        state.dismissIncompleteProjectQuestion()

        document.totalPages -= 1
        undoManager.undo()
        #expect(texts() == ["B", "C", "D"])

        // The deletion, refused; then the same for its redo.
        document.totalPages += 1
        undoManager.undo()
        for _ in 0..<100 where !undoManager.canUndo { await Task.yield() }
        #expect(undoManager.canUndo && texts() == ["B", "C", "D"])
        document.totalPages -= 1
        undoManager.undo()
        #expect(texts() == ["A", "B", "C", "D"])
        #expect(!undoManager.canUndo)

        document.totalPages += 1
        undoManager.redo()
        for _ in 0..<100 where undoManager.canUndo { await Task.yield() }
        #expect(!undoManager.canUndo && texts() == ["A", "B", "C", "D"])
        state.dismissIncompleteProjectQuestion()
        document.totalPages -= 1
        for expected in [["B", "C", "D"], ["C", "B", "D"]] {
            undoManager.redo()
            #expect(texts() == expected)
        }
        #expect(undoManager.redoActionName == redoName)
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

    // MARK: Replaced page text

    /// A page whose text a model wrote and the user then edited and reviewed, with Apple Vision's transcript beside it — and that transcript put back over it (the same replacement Recognize Text Again makes, without a picture to read).
    private func restoreVisionText(on page: Page) async throws -> PageReading {
        page.ocrEngine = "server:some-model"
        page.visionTranscript = "vision reading"
        page.isDone = true
        page.createdAt = Date(timeIntervalSinceNow: -60)
        #expect(page.isTextEditedSinceRead)
        return try await PageRecognitionService.restoreVisionText(page)
    }

    @Test func aReplacedPageTextCanBeUndoneAndRedone() async throws {
        let (state, document) = makeState(["typed by hand", "other"])
        let page = Fixtures.sortedPages(of: document)[0]
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        state.undoManager = undoManager

        let replaced = try await restoreVisionText(on: page)
        #expect(page.plainText == "vision reading")
        #expect(!page.hasBeenEditedOrReviewed)

        var swapped: [String] = []
        state.pageTextWillBeSwapped = { swapped.append("will: \($0.plainText)") }
        state.pageTextWasSwapped = { page, replacement in swapped.append("did: \(page.plainText), in effect: \(replacement.isInEffect)") }

        undoManager.beginUndoGrouping()
        state.registerTextReplacement(of: page, replacing: replaced, actionName: "Restore Apple Vision Text")
        undoManager.endUndoGrouping()
        #expect(undoManager.undoActionName == "Restore Apple Vision Text")

        // Undo: the text, what read it, the review mark, and its standing as text edited by hand.
        undoManager.undo()
        #expect(page.plainText == "typed by hand")
        #expect(page.ocrEngine == "server:some-model")
        #expect(page.isDone)
        #expect(page.isTextEditedSinceRead)
        #expect(TextExportCacheService.loadFreshCache(from: document)?.pages.first?.plainText == "typed by hand")
        #expect(swapped == ["will: vision reading", "did: typed by hand, in effect: false"])

        // Redo: the reading again, as it was left.
        #expect(undoManager.redoActionName == "Restore Apple Vision Text")
        undoManager.redo()
        #expect(page.plainText == "vision reading")
        #expect(page.ocrEngine == "vision")
        #expect(!page.hasBeenEditedOrReviewed)
        #expect(TextExportCacheService.loadFreshCache(from: document)?.pages.first?.plainText == "vision reading")

        // What was typed over the reading in the meantime is what the next redo brings back.
        page.attributedText = NSAttributedString(string: "vision reading, corrected")
        undoManager.undo()
        #expect(page.plainText == "typed by hand")
        undoManager.redo()
        #expect(page.plainText == "vision reading, corrected")
    }

    /// What was typed since the last save belongs to the text that Undo brings back. The editor is asked for it at the last moment.
    @Test func whatIsBeingTypedIsPartOfTheTextThatIsReplaced() async throws {
        let (_, document) = makeState(["saved"])
        let page = Fixtures.sortedPages(of: document)[0]
        page.visionTranscript = "vision reading"
        let replaced = try await PageRecognitionService.restoreVisionText(page) {
            page.attributedText = NSAttributedString(string: "saved, and typed since")
        }
        #expect(replaced.plainText == "saved, and typed since")
        #expect(page.plainText == "vision reading")
    }

    @Test func undoingAReplacementOfADeletedPageDoesNothing() async throws {
        let (state, document) = makeState(["typed by hand", "other"])
        let page = Fixtures.sortedPages(of: document)[0]
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        state.undoManager = undoManager

        let replaced = try await restoreVisionText(on: page)
        undoManager.beginUndoGrouping()
        state.registerTextReplacement(of: page, replacing: replaced, actionName: "Restore Apple Vision Text")
        undoManager.endUndoGrouping()

        state.deletePage(page, modelContext: container.mainContext)
        undoManager.undo()
        #expect(Fixtures.sortedPages(of: document).map(\.plainText) == ["other"])
    }

    @Test func anUndoChosenInTheEditorTakesTheWindowsEntryWithIt() async throws {
        let (state, document) = makeState(["typed by hand"])
        let page = Fixtures.sortedPages(of: document)[0]
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        state.undoManager = undoManager

        let replaced = try await restoreVisionText(on: page)
        undoManager.beginUndoGrouping()
        let replacement = state.registerTextReplacement(of: page, replacing: replaced, actionName: "Restore Apple Vision Text")
        undoManager.endUndoGrouping()
        #expect(undoManager.canUndo)

        // Undone from the editor's own history: the window must not go on offering to undo it.
        #expect(state.toggleFromEditor(replacement))
        #expect(page.plainText == "typed by hand")
        #expect(!replacement.isInEffect)
        #expect(!undoManager.canUndo)

        // Redone there: something to undo again, from either place.
        undoManager.beginUndoGrouping()
        #expect(state.toggleFromEditor(replacement))
        undoManager.endUndoGrouping()
        #expect(page.plainText == "vision reading")
        #expect(undoManager.canUndo)
        undoManager.undo()
        #expect(page.plainText == "typed by hand")

        // The project closes: nothing of it stays behind in the window's undo manager.
        undoManager.redo()
        state.forgetUndo()
        #expect(!undoManager.canUndo && !undoManager.canRedo)
    }

    @Test func aReadingComesBackReferringToTheIllustrationsThePageHasNow() throws {
        let (_, document) = makeState(["Line one"])
        let page = Fixtures.sortedPages(of: document)[0]
        func makeCapture() throws -> (PageCapture, UUID) {
            let capture = PageCapture(page: page, imageData: Data([1, 2, 3]), thumbnailData: nil, normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.4), pixelSize: CGSize(width: 100, height: 80), isDraft: false)
            container.mainContext.insert(capture)
            page.captures?.append(capture)
            return (capture, try #require(capture.uuid))
        }
        let (first, firstID) = try makeCapture()
        let withFirst = NSMutableAttributedString(string: "Line one\n", attributes: [.font: PageTextStyle.storageFont])
        withFirst.append(InlineAttachments.attributedString(for: InlineAttachments.makeCaptureAttachment(captureID: firstID), font: PageTextStyle.storageFont))
        withFirst.append(NSAttributedString(string: "\nLine two", attributes: [.font: PageTextStyle.storageFont]))
        page.attributedText = withFirst
        let before = PageReading(page)

        // Nothing changed about the illustrations: the reading goes back byte for byte.
        page.attributedText = NSAttributedString(string: "read again")
        PageRecognitionService.restore(before, to: page)
        #expect(page.richTextData == before.richTextData)

        // Since the reading was replaced, its illustration was removed and another captured.
        page.captures?.removeAll { $0 === first }
        container.mainContext.delete(first)
        let (_, secondID) = try makeCapture()
        PageRecognitionService.restore(before, to: page)
        // No reference to an illustration that is gone (a blank box in the editor), none missing for one that is there.
        #expect(InlineAttachments.captureIDs(in: page.attributedText) == [secondID])
        #expect(page.plainText.contains("Line one") && page.plainText.contains("Line two"))
    }

    // MARK: Pages another device has written to

    enum SmallChange: CaseIterable {
        case reviewCurrentPage, reviewPages, rotate, move, reorder, chapterTitle, deleteAnother, undoOfAMove, undoOfAReviewMark
    }

    /// The correction is in the store, and the page object here still says what it said before. Saving any other property of it must not write the old text back.
    @Test(arguments: SmallChange.allCases)
    func aSmallChangeKeepsWhatAnotherDeviceWrote(change: SmallChange) throws {
        let (state, document) = makeState(["One", "Two", "Three"])
        let pages = Fixtures.sortedPages(of: document)
        let undoManager = UndoManager()
        state.undoManager = undoManager
        switch change {
        case .undoOfAMove: state.movePage(pages[0], by: 1)
        case .undoOfAReviewMark: state.toggleReviewed(pages)
        default: break
        }
        try container.mainContext.save()
        _ = pages.map { ($0.richTextData, $0.plainText) }

        // The page after a deleted one gets another number.
        let corrected = change == .deleteAnother ? pages[2] : pages[0]
        let elsewhere = ModelContext(container)
        let same = try #require(elsewhere.model(for: corrected.persistentModelID) as? Page)
        same.attributedText = NSAttributedString(string: "Corrected", attributes: [.font: PageTextStyle.storageFont])
        try elsewhere.save()
        try #require(corrected.plainText != "Corrected")

        switch change {
        case .reviewCurrentPage: state.toggleReviewed(state.actionPages)
        case .reviewPages: state.toggleReviewed(pages)
        case .rotate: state.rotatePages([pages[0]], by: 90)
        case .move: state.movePage(pages[0], by: 1)
        case .reorder: state.applyReorder(of: [pages[0].persistentModelID], before: nil)
        case .chapterTitle: state.setChapterTitle("Chapter", for: pages[0])
        case .deleteAnother: state.deletePages([pages[1]], modelContext: container.mainContext)
        case .undoOfAMove, .undoOfAReviewMark: undoManager.undo()
        }
        #expect(container.mainContext.hasChanges)
        try container.mainContext.save()

        let stored = try #require(ModelContext(container).model(for: corrected.persistentModelID) as? Page)
        #expect(stored.plainText == "Corrected")
        #expect(stored.attributedText.string == "Corrected")
    }

    @Test func markingAPageThatAnotherDeviceHasMarkedKeepsTheMark() throws {
        let (state, _) = makeState(["One"])
        let page = try #require(state.currentPage)
        try container.mainContext.save()
        _ = page.isDone

        let elsewhere = ModelContext(container)
        try #require(elsewhere.model(for: page.persistentModelID) as? Page).isDone = true
        try elsewhere.save()
        try #require(!page.isDone)

        // The button said "Mark as Reviewed".
        state.toggleReviewed([page])
        #expect(page.isDone)
    }

    @Test func aDeletedPageComesBackWithWhatAnotherDeviceWrote() throws {
        let (state, document) = makeState(["One", "Two"])
        let pages = Fixtures.sortedPages(of: document)
        let undoManager = UndoManager()
        state.undoManager = undoManager
        try container.mainContext.save()
        _ = pages.map { ($0.richTextData, $0.plainText) }

        let elsewhere = ModelContext(container)
        try #require(elsewhere.model(for: pages[1].persistentModelID) as? Page).attributedText = NSAttributedString(string: "Corrected", attributes: [.font: PageTextStyle.storageFont])
        try elsewhere.save()
        try #require(pages[1].plainText == "Two")

        state.deletePages([pages[1]], modelContext: container.mainContext)
        undoManager.undo()
        #expect(document.sortedPages.map(\.attributedText.string) == ["One", "Corrected"])
    }
}
