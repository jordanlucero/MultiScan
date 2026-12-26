//
//  PageSelectionTests.swift
//  MultiScanTests
//
//  Selecting several pages and acting on them together: the selection's own rules, what a click does on each platform's terms, and the batch operations — moving, rotating, the adjustments, deleting — each as one action that Undo takes back. (Reading several pages again is `NavigationStateTests`' replaced-text tests with more than one page; rejoining and its undo run through the real pipeline in `PageSeparationTests`.)
//

import Foundation
import SwiftData
import Testing
import CoreGraphics
@testable import MultiScan

@Suite("Page selection")
struct PageSelectionTests {
    let container = Fixtures.container()

    private func makeState(_ texts: [String]) -> (NavigationState, Document, [Page]) {
        let document = Fixtures.makeProject(texts: texts, in: container.mainContext)
        let settings = NavigationSettings(defaults: Fixtures.defaults("selection"))
        let state = NavigationState(settings: settings)
        state.setupNavigation(for: document)
        return (state, document, Fixtures.sortedPages(of: document))
    }

    private func makeUndoManager(for state: NavigationState) -> UndoManager {
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        state.undoManager = undoManager
        return undoManager
    }

    /// One user action: what it registers is one entry of the undo history, as an event is in the app.
    private func act(_ undoManager: UndoManager, _ body: () -> Void) {
        undoManager.beginUndoGrouping()
        body()
        undoManager.endUndoGrouping()
    }

    private func texts(of document: Document) -> [String] {
        Fixtures.sortedPages(of: document).map(\.plainText)
    }

    // MARK: The selection's rules

    @Test func rangesRunFromTheAnchorAndKeepIt() {
        let (_, _, pages) = makeState(["A", "B", "C", "D", "E"])
        let order = pages.map(\.persistentModelID)
        let selection = PageSelection()

        selection.toggle(order[1])
        selection.selectRange(to: order[3], in: order)
        #expect(selection.ids == Set(order[1...3]))

        // A second ⇧-click moves the far end of the same range, also to the other side of the anchor.
        selection.selectRange(to: order[0], in: order)
        #expect(selection.ids == Set(order[0...1]))

        // No anchor: the fallback starts the range; with neither, the page alone.
        selection.clear()
        selection.selectRange(to: order[4], in: order, fallbackAnchor: order[2])
        #expect(selection.ids == Set(order[2...4]))
        selection.clear()
        selection.selectRange(to: order[4], in: order)
        #expect(selection.ids == [order[4]])
    }

    @Test func pruningForgetsPagesThatAreNoLongerListed() {
        let (_, _, pages) = makeState(["A", "B", "C"])
        let order = pages.map(\.persistentModelID)
        let selection = PageSelection()
        selection.begin(with: order[0])
        selection.toggle(order[2])

        selection.prune(to: [order[0], order[1]])
        #expect(selection.ids == [order[0]])
        #expect(selection.isSelecting)

        selection.end()
        #expect(selection.isEmpty && !selection.isSelecting)
    }

    // MARK: Clicks (the Mac's rules)

    @Test func aCommandClickAddsToThePageOnScreenAndTakesOut() {
        let (state, _, pages) = makeState(["A", "B", "C", "D"])
        #expect(state.actionPages.map(\.plainText) == ["A"])

        // The page on screen is the first page of the selection; the viewer stays where it is.
        state.choosePage(pages[2], modifiers: .command)
        #expect(state.selectedPages.map(\.plainText) == ["A", "C"])
        #expect(state.currentPage === pages[0])
        #expect(state.actionPages.map(\.plainText) == ["A", "C"])

        state.choosePage(pages[3], modifiers: .command)
        #expect(state.selectedPages.map(\.plainText) == ["A", "C", "D"])

        // Taking the page on screen out moves the viewer to a page that is still selected.
        state.choosePage(pages[0], modifiers: .command)
        #expect(state.selectedPages.map(\.plainText) == ["C", "D"])
        #expect(state.currentPage === pages[2])

        // One page left selected is simply the page on screen.
        state.choosePage(pages[2], modifiers: .command)
        #expect(state.selection.isEmpty)
        #expect(state.currentPage === pages[3])
        #expect(state.actionPages.map(\.plainText) == ["D"])
    }

    /// What the menu and the accessibility actions offer in place of a ⌘-click. Not for the page on screen by itself, where a ⌘-click does nothing.
    @Test func aPageOffersTheStepACommandClickWouldTake() {
        #if os(macOS)
        #expect(PageSelectionStep(isSelected: false, isOnScreen: false) == .add)
        #expect(PageSelectionStep(isSelected: true, isOnScreen: false) == .remove)
        #expect(PageSelectionStep(isSelected: true, isOnScreen: true) == .remove)
        #expect(PageSelectionStep(isSelected: false, isOnScreen: true) == nil)
        #endif
        let (state, _, pages) = makeState(["A", "B"])
        state.choosePage(pages[0], modifiers: .command)
        #expect(state.selection.isEmpty && state.currentPage === pages[0])
    }

    /// The actions of a page in a list: a selected page moves with the others, any other by itself, and the ends of the project go nowhere.
    @Test func thePageListOffersTheMovesThatCanBeMade() {
        let (state, _, pages) = makeState(["A", "B", "C", "D"])
        func moves() -> [String] {
            let list = PageListActions(navigationState: state, sortedPages: pages)
            return pages.map { page in
                let actions = list.actions(for: page, isOnScreen: page === state.currentPage)
                return (actions.movesSelection ? "s" : "") + (actions.canMoveUp ? "u" : "") + (actions.canMoveDown ? "d" : "")
            }
        }
        #expect(moves() == ["d", "ud", "ud", "u"])
        state.selectPages([pages[0], pages[1]].map(\.persistentModelID))
        #expect(moves() == ["sd", "sd", "ud", "u"])
    }

    @Test func aShiftClickSelectsTheRangeAndAPlainClickEndsIt() {
        let (state, _, pages) = makeState(["A", "B", "C", "D", "E"])
        state.choosePage(pages[1])
        #expect(state.currentPage === pages[1] && state.selection.isEmpty)

        state.choosePage(pages[3], modifiers: .shift)
        #expect(state.selectedPages.map(\.plainText) == ["B", "C", "D"])
        #expect(state.currentPage === pages[1])

        // The other way from the same anchor: the page on screen stays in the range.
        state.choosePage(pages[0], modifiers: .shift)
        #expect(state.selectedPages.map(\.plainText) == ["A", "B"])

        state.choosePage(pages[4])
        #expect(state.selection.isEmpty)
        #expect(state.currentPage === pages[4])
    }

    /// While Import Status is showing, no page is on screen, though the project has one that navigation points at.
    @Test func clicksWhileImportStatusIsShowingPutAPageOnScreen() {
        let (state, _, pages) = makeState(["A", "B", "C", "D", "E"])
        state.showImportStatus()
        state.choosePage(pages[0], modifiers: .command)
        #expect(state.currentPage === pages[0])

        // A selection doesn't stay behind it.
        state.choosePage(pages[2], modifiers: .shift)
        #expect(state.selection.count == 3)
        state.showImportStatus()
        #expect(state.selection.isEmpty && state.actionPages.isEmpty)

        state.choosePage(pages[4], modifiers: .shift)
        #expect(state.currentPage === pages[4])

        state.showImportStatus()
        state.selectPages(state.listedPageIDs)
        #expect(state.selection.count == 5)
        #expect(state.currentPage === pages[0])
    }

    @Test func goingToAnotherPageEndsASelectionButNotSelectMode() {
        let (state, _, pages) = makeState(["A", "B", "C", "D"])
        state.choosePage(pages[1], modifiers: .command)
        #expect(state.selection.count == 2)
        state.nextPage()
        #expect(state.selection.isEmpty)

        // Select mode (iOS): a tap selects without showing the page, any number of pages — and looking at another page changes nothing.
        state.selection.begin()
        state.choosePage(pages[3])
        #expect(state.selectedPages.map(\.plainText) == ["D"])
        #expect(state.currentPage === pages[1])
        state.choosePage(pages[0])
        state.goToPage(pageNumber: 3)
        #expect(state.selectedPages.map(\.plainText) == ["A", "D"])
        state.choosePage(pages[3])
        state.choosePage(pages[0])
        #expect(state.selection.isEmpty && state.selection.isSelecting)
        // With nothing selected, commands are about the page on screen again.
        #expect(state.actionPages.map(\.plainText) == ["C"])
    }

    @Test func aListWithoutAPageDoesNotSelectIt() {
        let (state, _, pages) = makeState(["A", "B", "C", "D"])
        pages[1].isDone = true
        pages[2].sectionTitle = "Folded"
        state.setChapter(pages[2].persistentModelID, collapsed: true)

        // Not the pages of a folded chapter…
        state.selectPages(state.listedPageIDs)
        #expect(state.selectedPages.map(\.plainText) == ["A", "B"])

        // …and not the pages a filter hides.
        state.setChapter(pages[2].persistentModelID, collapsed: false)
        state.activeStatusFilter = .notDone
        state.selectPages(state.listedPageIDs)
        #expect(state.selectedPages.map(\.plainText) == ["A", "C", "D"])

        // A selected page the list stops showing stops being selected.
        pages[3].isDone = true
        state.pruneSelection(toVisible: Set(state.listedPageIDs))
        #expect(state.selectedPages.map(\.plainText) == ["A", "C"])
    }

    // MARK: The arrow keys

    @Test func anArrowKeyWithShiftMovesTheFreeEndOfTheRange() {
        let (state, _, pages) = makeState(["A", "B", "C", "D", "E"])
        func press(_ offset: Int) -> [String] {
            state.stepThroughList(by: offset, extendingSelection: true)
            return state.selectedPages.map(\.plainText)
        }
        state.choosePage(pages[1])
        #expect(press(1) == ["B", "C"])
        #expect(press(1) == ["B", "C", "D"])
        // The page the key is about is the one on screen.
        #expect(state.currentPage === pages[3])

        // Back to the page the range started at, which is then simply the page on screen, and out on its other side.
        #expect(press(-1) == ["B", "C"])
        #expect(press(-1) == [])
        #expect(state.currentPage === pages[1] && state.actionPages.map(\.plainText) == ["B"])
        #expect(press(-1) == ["A", "B"])
        #expect(press(-1) == ["A", "B"])
        #expect(state.currentPage === pages[0])

        // Without Shift the selection ends, and the next range starts at the page that key led to.
        state.stepThroughList(by: 1)
        #expect(state.selection.isEmpty && state.currentPage === pages[1])
        state.stepThroughList(by: 1)
        #expect(press(1) == ["C", "D"])
    }

    /// The keys go on with what the pointer began.
    @Test func anArrowKeyWithShiftContinuesAClickedRange() {
        let (state, _, pages) = makeState(["A", "B", "C", "D", "E"])
        state.choosePage(pages[1])
        state.choosePage(pages[3], modifiers: .shift)
        state.stepThroughList(by: 1, extendingSelection: true)
        #expect(state.selectedPages.map(\.plainText) == ["B", "C", "D", "E"])
        #expect(state.currentPage === pages[4])

        // Pages picked one by one are no range: a new one starts at the last of them.
        state.choosePage(pages[0])
        state.choosePage(pages[2], modifiers: .command)
        state.stepThroughList(by: 1, extendingSelection: true)
        #expect(state.selectedPages.map(\.plainText) == ["C", "D"])
    }

    @Test func anArrowKeyWithShiftSelectsOnlyWhatIsListed() {
        let (state, _, pages) = makeState(["A", "B", "C", "D", "E"])
        pages[1].sectionTitle = "Folded"
        pages[3].sectionTitle = "Open"
        state.setChapter(pages[1].persistentModelID, collapsed: true)
        state.stepThroughList(by: 1, extendingSelection: true)
        #expect(state.selectedPages.map(\.plainText) == ["A", "D"])

        // With the page on screen out of the list there is nothing to start a range from: an ordinary step.
        state.goToPage(pageNumber: 3)
        state.stepThroughList(by: 1, extendingSelection: true)
        #expect(state.selection.isEmpty && state.currentPage === pages[3])
    }

    /// Select mode (iOS): without Shift the arrows look at pages and leave the selection alone.
    @Test func anArrowKeyLeavesASelectionMadeInSelectModeAlone() {
        let (state, _, pages) = makeState(["A", "B", "C", "D"])
        state.selection.begin()
        state.choosePage(pages[3])
        state.stepThroughList(by: 1)
        #expect(state.currentPage === pages[1])
        #expect(state.selectedPages.map(\.plainText) == ["D"])
        // With Shift the range goes on from the page tapped last.
        state.stepThroughList(by: -1, extendingSelection: true)
        #expect(state.selectedPages.map(\.plainText) == ["C", "D"])
        #expect(state.selection.isSelecting)
    }

    // MARK: Moving

    @Test func aSelectionMovesOneSlotAndClosesUpAtTheEdge() {
        let (state, document, pages) = makeState(["A", "B", "C", "D", "E"])
        let undoManager = makeUndoManager(for: state)

        act(undoManager) { state.movePages([pages[1], pages[3]], by: -1) }
        #expect(texts(of: document) == ["B", "A", "D", "C", "E"])
        #expect(undoManager.undoActionName == String(localized: "Move Pages Up"))

        // B is at the top and stays; D closes up to it.
        act(undoManager) { state.movePages([pages[1], pages[3]], by: -1) }
        #expect(texts(of: document) == ["B", "D", "A", "C", "E"])
        // Nowhere left to go: nothing moves, and nothing is registered.
        state.movePages([pages[1], pages[3]], by: -1)
        #expect(texts(of: document) == ["B", "D", "A", "C", "E"])
        #expect(!state.canMovePages([pages[1], pages[3]], by: -1))
        #expect(state.canMovePages([pages[1], pages[3]], by: 1))

        // Each move is one action to undo.
        undoManager.undo()
        #expect(texts(of: document) == ["B", "A", "D", "C", "E"])
        undoManager.undo()
        #expect(texts(of: document) == ["A", "B", "C", "D", "E"])
        let cache = TextExportCacheService.loadFreshCache(from: document)
        #expect(cache?.pages.map(\.plainText) == ["A", "B", "C", "D", "E"])
    }

    @Test func aSelectionMovingDownCrossesAChapterHeaderPageByPage() {
        let (state, document, pages) = makeState(["A", "B", "C", "D"])
        pages[2].sectionTitle = "Two"

        // Both are in front of the chapter's header and one slot down is past it: they join the chapter at its top, which A now opens. The order of the pages is what it was.
        state.movePages([pages[0], pages[1]], by: 1)
        #expect(texts(of: document) == ["A", "B", "C", "D"])
        #expect(pages.map(\.sectionTitle) == ["Two", nil, nil, nil])

        // Inside the chapter they move past its pages, together.
        state.movePages([pages[0], pages[1]], by: 1)
        #expect(texts(of: document) == ["C", "A", "B", "D"])
        #expect(pages[2].sectionTitle == "Two" && pages[0].sectionTitle == nil)
    }

    // MARK: Rotation, adjustments, review marks

    @Test func rotatingSeveralPagesIsOneActionToUndo() {
        let (state, _, pages) = makeState(["A", "B", "C"])
        pages[1].rotation = 90
        let undoManager = makeUndoManager(for: state)

        act(undoManager) { state.rotatePages([pages[0], pages[1]], by: 90) }
        #expect(pages.map(\.rotation) == [90, 180, 0])
        undoManager.undo()
        #expect(pages.map(\.rotation) == [0, 90, 0])
        #expect(undoManager.redoActionName == String(localized: "Rotate Clockwise"))
        undoManager.redo()
        #expect(pages.map(\.rotation) == [90, 180, 0])
    }

    @Test func anAdjustmentSetOnSeveralPagesComesBackAsEachPageHadIt() {
        let (state, _, pages) = makeState(["A", "B", "C"])
        pages[1].increaseContrast = true
        let undoManager = makeUndoManager(for: state)

        act(undoManager) { state.setFlag(.increaseContrast, to: true, for: pages) }
        #expect(pages.allSatisfy { $0.increaseContrast })
        #expect(undoManager.undoActionName == String(localized: "Increase Contrast"))

        // Not "all off": the page that already had it keeps it.
        undoManager.undo()
        #expect(pages.map(\.increaseContrast) == [false, true, false])
        undoManager.redo()
        #expect(pages.allSatisfy { $0.increaseContrast })

        // Nothing to change registers nothing.
        state.setFlag(.increaseContrast, to: true, for: pages)
        undoManager.undo()
        #expect(pages.map(\.increaseContrast) == [false, true, false])
    }

    @Test func markingSeveralPagesReviewedCanBeUndone() {
        let (state, _, pages) = makeState(["A", "B", "C"])
        pages[0].isDone = true
        let undoManager = makeUndoManager(for: state)

        // Not all reviewed yet: the command marks the rest.
        act(undoManager) { state.toggleReviewed(pages) }
        #expect(pages.allSatisfy { $0.isDone })
        // All reviewed: it takes the mark off.
        act(undoManager) { state.toggleReviewed(pages) }
        #expect(pages.allSatisfy { !$0.isDone })

        undoManager.undo()
        #expect(pages.allSatisfy { $0.isDone })
        undoManager.undo()
        #expect(pages.map(\.isDone) == [true, false, false])

        // One page's mark stays out of the undo history.
        state.toggleReviewed([pages[1]])
        #expect(pages[1].isDone)
        #expect(!undoManager.canUndo)
    }

    // MARK: Reading several pages again

    @Test func severalReplacedTextsAreOneActionToUndo() async throws {
        let (state, document, pages) = makeState(["first by hand", "second by hand", "untouched"])
        let undoManager = makeUndoManager(for: state)

        var replaced: [(page: Page, previous: PageReading)] = []
        for page in pages.prefix(2) {
            page.ocrEngine = "server:some-model"
            page.visionTranscript = "vision reading of \(page.pageNumber)"
            replaced.append((page, try await PageRecognitionService.restoreVisionText(page)))
        }
        #expect(texts(of: document) == ["vision reading of 1", "vision reading of 2", "untouched"])

        // Registered when the last page is done — the undo manager groups them itself.
        let replacements = state.registerTextReplacements(replaced, actionName: "Restore Apple Vision Text")
        #expect(replacements.count == 2)
        #expect(undoManager.undoActionName == "Restore Apple Vision Text")

        undoManager.undo()
        #expect(texts(of: document) == ["first by hand", "second by hand", "untouched"])
        #expect(!undoManager.canUndo)

        undoManager.redo()
        #expect(texts(of: document) == ["vision reading of 1", "vision reading of 2", "untouched"])
        #expect(!undoManager.canRedo)
        undoManager.undo()
        #expect(texts(of: document) == ["first by hand", "second by hand", "untouched"])
    }

    // MARK: Deleting

    @Test func deletingSeveralPagesClosesTheGapsAndKeepsTheCacheInStep() {
        let (state, document, pages) = makeState(["A", "B", "C", "D", "E", "F"])
        state.goToPage(pageNumber: 4)
        document.recalculateStorageSize()

        state.deletePages([pages[4], pages[1], pages[2]], modelContext: container.mainContext)
        #expect(texts(of: document) == ["A", "D", "F"])
        #expect(Fixtures.sortedPages(of: document).map(\.pageNumber) == [1, 2, 3])
        #expect(document.totalPages == 3)
        // The page on screen is still the page on screen, at its new number.
        #expect(state.currentPage === pages[3] && state.currentPageNumber == 2)
        let cache = TextExportCacheService.loadFreshCache(from: document)
        #expect(cache?.pages.map(\.plainText) == ["A", "D", "F"])
        #expect(cache?.pages.map(\.pageNumber) == [1, 2, 3])
        let figure = document.cachedStorageBytes
        document.recalculateStorageSize()
        #expect(figure == document.cachedStorageBytes)
    }

    @Test func aProjectKeepsAPage() {
        let (state, document, pages) = makeState(["A", "B"])
        state.deletePages(pages, modelContext: container.mainContext)
        #expect(texts(of: document) == ["A", "B"])
    }

    @Test func whatDeletedPagesCarriedGoesToTheFirstPageThatStays() {
        let (state, document, pages) = makeState(["A", "B", "C", "D", "E"])
        pages[1].sectionTitle = "Chapter One"
        PageNumbering.startNumbering(at: pages[1], style: .arabic, startValue: 7, in: document)
        #expect(pages[3].printedPageLabel == "9")

        // The chapter's first two pages go: its mark and the numbering range move on to D, which counts on from where B started.
        state.deletePages([pages[1], pages[2]], modelContext: container.mainContext)
        #expect(texts(of: document) == ["A", "D", "E"])
        #expect(pages[3].sectionTitle == "Chapter One")
        #expect(pages[3].printedPageLabel == "7" && pages[4].printedPageLabel == "8")
    }

    @Test func deletedPagesComeBackWithUndoAndGoAgainWithRedo() throws {
        let (state, document, pages) = makeState(["A", "B", "C", "D", "E"])
        let context = container.mainContext
        pages[1].sectionTitle = "Chapter One"
        pages[1].isDone = true
        pages[1].rotation = 90
        pages[2].createdAt = Date(timeIntervalSinceNow: -60)
        pages[2].attributedText = NSAttributedString(string: "C, edited")
        TextExportCacheService.replaceEntry(for: pages[2], in: document)
        PageNumbering.startNumbering(at: pages[1], style: .roman, in: document)
        PageNumbering.setUnnumbered(true, page: pages[2], in: document)
        let capture = PageCapture(page: pages[1], imageData: Data([1, 2, 3]), thumbnailData: nil, normalizedRect: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4), pixelSize: CGSize(width: 30, height: 40))
        context.insert(capture)
        pages[1].captures?.append(capture)
        capture.isDraft = true
        try context.save()
        document.recalculateStorageSize()
        let storageBefore = document.cachedStorageBytes
        let labelsBefore = Fixtures.sortedPages(of: document).map(\.displayLabel)
        let ids = pages.map(\.uuid)
        let editedDate = pages[2].lastModified

        let undoManager = makeUndoManager(for: state)
        state.goToPage(pageNumber: 2)
        act(undoManager) { state.deletePages([pages[1], pages[2]], modelContext: context) }
        #expect(texts(of: document) == ["A", "D", "E"])
        #expect(pages[3].sectionTitle == "Chapter One")
        #expect(undoManager.undoActionName == String(localized: "Delete Pages"))
        // The viewer went to the page that took the deleted one's place.
        #expect(state.currentPage === pages[3])

        // — Undo —
        undoManager.undo()
        let restored = Fixtures.sortedPages(of: document)
        #expect(restored.map(\.plainText) == ["A", "B", "C, edited", "D", "E"])
        #expect(restored.map(\.pageNumber) == [1, 2, 3, 4, 5])
        #expect(document.totalPages == 5)
        // The same pages as far as anything durable can tell: identity, review mark, rotation, dates.
        #expect(restored.map(\.uuid) == ids)
        #expect(restored[1].isDone && restored[1].rotation == 90)
        #expect(restored[2].lastModified == editedDate && restored[2].isTextEditedSinceRead)
        // The chapter mark is back on its page and off the page that had taken it; the numbering reads as before.
        #expect(restored[1].sectionTitle == "Chapter One" && restored[3].sectionTitle == nil)
        #expect(restored.map(\.displayLabel) == labelsBefore)
        // The illustration came back with its page.
        let restoredCapture = try #require(restored[1].unwrappedCaptures.first)
        #expect(restoredCapture.uuid == capture.uuid && restoredCapture.isDraft)
        #expect(restoredCapture.imageData == Data([1, 2, 3]))
        #expect(restoredCapture.normalizedRect == CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))
        // The cache matches the pages again, and the storage figure is what it was.
        let cache = try #require(TextExportCacheService.loadFreshCache(from: document))
        #expect(cache.pages.map(\.plainText) == ["A", "B", "C, edited", "D", "E"])
        #expect(document.cachedStorageBytes == storageBefore)
        // The page that was on screen is still on screen.
        #expect(state.currentPage === pages[3] && state.currentPageNumber == 4)

        // — Redo —
        #expect(undoManager.redoActionName == String(localized: "Delete Pages"))
        undoManager.redo()
        #expect(texts(of: document) == ["A", "D", "E"])
        #expect(document.totalPages == 3)
        #expect(pages[3].sectionTitle == "Chapter One")

        // — And back once more: a page made again can be deleted and made again —
        undoManager.undo()
        #expect(texts(of: document) == ["A", "B", "C, edited", "D", "E"])
        #expect(Fixtures.sortedPages(of: document).map(\.uuid) == ids)
    }

    @Test func aChapterEditedSinceTheDeletionIsLeftAlone() {
        let (state, document, pages) = makeState(["A", "B", "C"])
        pages[1].sectionTitle = "Chapter One"
        let undoManager = makeUndoManager(for: state)
        act(undoManager) { state.deletePages([pages[1]], modelContext: container.mainContext) }
        #expect(pages[2].sectionTitle == "Chapter One")

        // Retitled where it landed: the undo brings the page back with its mark and doesn't touch this one.
        state.setChapterTitle("Renamed", for: pages[2])
        undoManager.undo()
        let restored = Fixtures.sortedPages(of: document)
        #expect(restored.map(\.sectionTitle) == [nil, "Chapter One", "Renamed"])
    }

    @Test func deletingBothPagesOfASeparatedScanTakesTheScanAndUndoBringsItBack() throws {
        let context = container.mainContext
        let (state, document, pages) = makeState(["left", "right", "after"])
        let scanBytes = Data(repeating: 7, count: 2048)
        let scan = SharedScan(imageData: scanBytes, originalFileName: "spread.jpg", document: document)
        context.insert(scan)
        document.sharedScans?.append(scan)
        for (index, page) in pages.prefix(2).enumerated() {
            page.sharedScan = scan
            page.splitPosition = index + 1
            page.imageCrop = CGRect(x: 0.5 * Double(index), y: 0, width: 0.5, height: 1)
        }
        try context.save()
        let scanID = scan.uuid
        let undoManager = makeUndoManager(for: state)

        // One half: the scan stays for the other.
        act(undoManager) { state.deletePages([pages[1]], modelContext: context) }
        #expect(document.unwrappedSharedScans.count == 1)
        undoManager.undo()
        #expect(Fixtures.sortedPages(of: document)[1].sharedScan === scan)

        // Both: the scan goes with them, and comes back with them.
        let halves = Array(Fixtures.sortedPages(of: document).prefix(2))
        act(undoManager) { state.deletePages(halves, modelContext: context) }
        #expect(document.unwrappedSharedScans.isEmpty)
        #expect(texts(of: document) == ["after"])

        undoManager.undo()
        let restored = Fixtures.sortedPages(of: document)
        #expect(restored.map(\.plainText) == ["left", "right", "after"])
        let restoredScan = try #require(document.unwrappedSharedScans.first)
        #expect(restoredScan.uuid == scanID && restoredScan.imageData == scanBytes)
        #expect(restored[0].sharedScan === restoredScan && restored[1].sharedScan === restoredScan)
        #expect(restored[0].sourceImageData == scanBytes)
        #expect(restored[1].imageCrop == CGRect(x: 0.5, y: 0, width: 0.5, height: 1))
        #expect(restored[0].splitPosition == 1 && restored[1].splitPosition == 2)
    }

    @Test func undoneDeletionsNestInTheOrderTheyWereMade() {
        let (state, document, pages) = makeState(["A", "B", "C", "D", "E"])
        let undoManager = makeUndoManager(for: state)
        act(undoManager) { state.deletePages([pages[3]], modelContext: container.mainContext) }
        act(undoManager) { state.movePages([pages[4]], by: -1) }
        act(undoManager) { state.deletePages([pages[0], pages[4]], modelContext: container.mainContext) }
        #expect(texts(of: document) == ["B", "C"])

        undoManager.undo()
        #expect(texts(of: document) == ["A", "B", "E", "C"])
        undoManager.undo()
        #expect(texts(of: document) == ["A", "B", "C", "E"])
        undoManager.undo()
        #expect(texts(of: document) == ["A", "B", "C", "D", "E"])
        #expect(TextExportCacheService.loadFreshCache(from: document)?.pages.map(\.plainText) == ["A", "B", "C", "D", "E"])
    }

    // MARK: Exporting some pages

    @Test func anExportOfSelectedPagesHoldsThosePagesAndSaysSo() async {
        let (_, document, pages) = makeState(["alpha", "bravo", "charlie", "delta"])
        let options = ExportOptions.simple(separatePages: true)

        let selected = await TextExporter.export(document, options: options, only: [pages[0].persistentModelID, pages[2].persistentModelID, pages[3].persistentModelID])
        #expect(selected.plainText.contains("alpha") && selected.plainText.contains("charlie") && selected.plainText.contains("delta"))
        #expect(!selected.plainText.contains("bravo"))
        #expect(selected.documentName.contains("Test Project") && selected.documentName.contains("1"))
        #expect(selected.documentName != document.name)

        // The whole project when nothing limits it.
        let all = await TextExporter.export(document, options: options)
        #expect(all.plainText.contains("bravo"))
        #expect(all.documentName == document.name)
    }

    // MARK: Naming several pages

    @Test func pagesAreNamedAsRanges() {
        let plain = PageLabels(total: 40, isNumbered: false, printed: [:])
        #expect(plain.rangeDescription(ofPages: [10]) == "10")
        #expect(plain.rangeDescription(ofPages: [5, 3, 4, 7, 6]) == "3–7")
        let several = plain.rangeDescription(ofPages: [3, 4, 5, 12])
        #expect(several.contains("3–5") && several.contains("12"))

        // Too many runs to list: the rest are counted.
        let long = plain.rangeDescription(ofPages: [1, 3, 5, 7, 9, 11, 13])
        #expect(long.contains("1") && long.contains("5") && !long.contains("13"))
        #expect(long.contains(String(localized: "\(4) more")))

        // Printed numbers where the project has them; a page without one says it is counted by import order, and Roman and Arabic pages don't share a range.
        let numbered = PageLabels(total: 6, isNumbered: true, printed: [1: "i", 2: "ii", 3: "1", 4: "2", 6: "3"])
        #expect(numbered.rangeDescription(ofPages: [1, 2]) == "i–ii")
        let mixed = numbered.rangeDescription(ofPages: [1, 2, 3, 4, 5])
        #expect(mixed.contains("i–ii") && mixed.contains("1–2") && mixed.contains(String(localized: "import \("5")")))

        // A jump in the printed numbers ends a range: "12–41" would be thirty pages, "42–1" none.
        let jumping = PageLabels(total: 9, isNumbered: true, printed: [1: "10", 2: "11", 3: "12", 4: "41", 5: "42", 6: "1", 7: "2", 8: "ix", 9: "xii"])
        #expect(jumping.rangeDescription(ofPages: [3, 4]) == ["12", "41"].formatted(.list(type: .and)))
        #expect(jumping.rangeDescription(ofPages: [5, 6]) == ["42", "1"].formatted(.list(type: .and)))
        #expect(jumping.rangeDescription(ofPages: Array(1...7)) == ["10–12", "41–42", "1–2"].formatted(.list(type: .and)))
        #expect(jumping.rangeDescription(ofPages: [8, 9]) == ["ix", "xii"].formatted(.list(type: .and)))
    }

    // MARK: Cache

    @Test func removingSeveralCacheEntriesRenumbersTheRestInOneStep() {
        let (_, document, _) = makeState(["A", "B", "C", "D", "E"])
        TextExportCacheService.removeEntries(pageNumbers: [1, 4], from: document)
        let cache = TextExportCacheService.loadCache(from: document)
        #expect(cache?.pages.map(\.plainText) == ["B", "C", "E"])
        #expect(cache?.pages.map(\.pageNumber) == [1, 2, 3])
    }
}
