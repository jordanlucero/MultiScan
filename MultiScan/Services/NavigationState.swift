import Foundation
import SwiftUI
import SwiftData

/// Per-review-view navigation state.
///
/// `@Observable`: observation is tracked per property, so a view that reads only
/// `pageOrderVersion` doesn't re-render when `currentPageNumber` changes. The macro
/// tracks *every* stored property, including the ordering arrays below.
@Observable
final class NavigationState {
    var isRandomized: Bool = false
    var selectedDocument: Document?

    // Sequential mode: index into originalOrder
    private var sequentialIndex: Int = 0

    // Shuffled mode: history-based navigation
    private var shuffledOrder: [Int] = []
    private var visitHistory: [Int] = []  // Page numbers in order visited
    private var historyIndex: Int = -1    // Current position in visitHistory

    /// Which page each entry of `visitHistory` stood for when it was last looked at (`nil`: no such page). The history is kept in page *numbers*, and numbers move whenever a page is deleted, inserted, separated, or rejoined; `remapVisitHistory` uses these to put every entry back on its own page — "Previous" in shuffled order used to land one page off after a deletion, or on a number that no longer existed.
    @ObservationIgnored private var visitHistoryPageIDs: [PersistentIdentifier?] = []

    private var originalOrder: [Int] = []

    // MARK: - Filter State (synced from ThumbnailSidebar)

    /// Current status filter (synced from ThumbnailSidebar)
    var activeStatusFilter: PageFilterOption = .all

    /// Current text search query (synced from ThumbnailSidebar)
    var activeSearchText: String = ""

    /// Navigation settings for filter-aware behavior. The app passes the shared instance (also bound to the Settings UI, so toggling filter-aware navigation takes effect immediately); tests inject their own.
    let navigationSettings: NavigationSettings

    /// The window's undo manager, wired in by ReviewView so page order changes can
    /// register undo (⌘Z). Weak: the window owns its undo manager.
    /// Not observed — no view reads it during `body`.
    @ObservationIgnored weak var undoManager: UndoManager?

    init(settings: NavigationSettings = .shared) {
        self.navigationSettings = settings
    }

    /// The page navigation points at (updated whenever navigation changes). `currentPageNumber` is this, except while the Import Status view is showing.
    private var selectedPageNumber: Int?

    /// Identity of the page navigation points at. Navigation itself goes by page number, so when an import inserts pages *before* this one (or Smart Separate splits a scan), `pagesDidChange()` uses it to find the page again at its new number.
    @ObservationIgnored private var trackedPageID: PersistentIdentifier?

    /// The page on screen, or `nil` when none is — no project, an empty one, or the Import Status view is showing in the pages' place.
    var currentPageNumber: Int? {
        showsImportStatus ? nil : selectedPageNumber
    }

    // MARK: - Import status

    /// Whether the Import Status view is showing instead of a page. Only offered while the project is being imported into; choosing a page (or the import finishing) leaves it.
    private(set) var showsImportStatus = false

    func showImportStatus() {
        showsImportStatus = true
    }

    func hideImportStatus() {
        showsImportStatus = false
    }

    /// While an import is working on this project, the pages it has are the import's to change: it inserts pages and separates scans as it goes. Reordering and deleting wait until it is done.
    var isStructureLocked: Bool {
        guard let document = selectedDocument else { return false }
        return ProjectImportPipeline.shared.isImporting(document)
    }

    /// Version counter that increments when page order changes, used to trigger view updates
    private(set) var pageOrderVersion: Int = 0

    // MARK: - Chapter sections (sidebar / page grid presentation state)

    /// Chapters folded away in the thumbnail sidebar and the page grid, by the ID of the page that opens the chapter (`ChapterSection.id`). Session state shared by both lists; not stored with the project. Stale IDs (a mark removed, a page deleted) are harmless **because the lists ask `ChapterSection.isFolded(in:)`**, which never folds a section that has no header to unfold it with.
    var collapsedChapters: Set<PersistentIdentifier> = []

    func isChapterCollapsed(_ id: PersistentIdentifier) -> Bool {
        collapsedChapters.contains(id)
    }

    func setChapter(_ id: PersistentIdentifier, collapsed: Bool) {
        if collapsed {
            collapsedChapters.insert(id)
        } else {
            collapsedChapters.remove(id)
        }
    }

    /// Unfolds the chapter holding the current page, so the selection is never hidden inside a collapsed section. The lists call this when the current page changes.
    func revealCurrentPage() {
        guard !collapsedChapters.isEmpty, let document = selectedDocument, let current = currentPageNumber else { return }
        let pages = document.sortedPages
        guard let section = ChapterSections.sections(for: pages).last(where: { ($0.pages.first?.pageNumber ?? .max) <= current }) else { return }
        collapsedChapters.remove(section.id)
    }

    // MARK: - Current Page

    var currentPage: Page? {
        guard let document = selectedDocument,
              let pn = currentPageNumber else { return nil }
        return document.unwrappedPages.first { $0.pageNumber == pn }
    }

    // MARK: - Filter-Aware Navigation

    /// Whether any filter is currently active
    var isFilterActive: Bool {
        activeStatusFilter != .all || !activeSearchText.isEmpty
    }

    /// Page numbers that match the current filter, sorted
    private var filteredPageNumbers: [Int] {
        guard let document = selectedDocument else { return [] }
        return PageFilter.apply(
            to: document.unwrappedPages,
            option: activeStatusFilter,
            searchText: activeSearchText
        ).map { $0.pageNumber }
    }

    /// Updates the selected page from the current mode and indices
    private func updateCurrentPageNumber() {
        if isRandomized {
            selectedPageNumber = historyIndex >= 0 && historyIndex < visitHistory.count
                ? visitHistory[historyIndex]
                : nil
        } else {
            selectedPageNumber = sequentialIndex >= 0 && sequentialIndex < originalOrder.count
                ? originalOrder[sequentialIndex]
                : nil
        }
        let pageIDs = pageIDsByNumber()
        trackedPageID = selectedPageNumber.flatMap { pageIDs[$0] }
        visitHistoryPageIDs = visitHistory.map { pageIDs[$0] }
    }

    private func pageIDsByNumber() -> [Int: PersistentIdentifier] {
        Dictionary(
            (selectedDocument?.unwrappedPages ?? []).map { ($0.pageNumber, $0.persistentModelID) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// Rewrites the visit history in the pages' *current* numbers, by the identities recorded for it, dropping entries whose page is gone. Called from `refreshPageOrder()`, i.e. after anything that can have moved a page number.
    private func remapVisitHistory() {
        guard !visitHistory.isEmpty, visitHistoryPageIDs.count == visitHistory.count, let document = selectedDocument else { return }
        let numbers = Dictionary(
            document.unwrappedPages.map { ($0.persistentModelID, $0.pageNumber) },
            uniquingKeysWith: { first, _ in first }
        )
        var remapped: [Int] = []
        var remappedIDs: [PersistentIdentifier?] = []
        var index = historyIndex
        for (position, pageID) in visitHistoryPageIDs.enumerated() {
            guard let pageID, let number = numbers[pageID] else {
                // An entry at or before the current position is gone: the position moves back with it.
                if position <= historyIndex { index -= 1 }
                continue
            }
            remapped.append(number)
            remappedIDs.append(pageID)
        }
        visitHistory = remapped
        visitHistoryPageIDs = remappedIDs
        historyIndex = remapped.isEmpty ? -1 : min(max(index, 0), remapped.count - 1)
    }

    /// Whether previous/next should only visit pages matching the filter (one setting for both orders)
    private var isFilteredNavigationActive: Bool {
        navigationSettings.usesFilteredNavigation && isFilterActive
    }

    // MARK: - Navigation Availability

    var hasNext: Bool {
        guard let document = selectedDocument, !showsImportStatus else { return false }

        if isRandomized {
            // Shuffled mode: check for undone pages, respecting filter if enabled
            return findNextUndoneInShuffledOrder(from: selectedPageNumber, in: document) != nil
        } else {
            // Sequential mode: check if we can advance, respecting filter if enabled
            if isFilteredNavigationActive {
                return findNextInFilteredSequentialOrder() != nil
            }
            return sequentialIndex < originalOrder.count - 1
        }
    }

    var hasPrevious: Bool {
        guard selectedDocument != nil, !showsImportStatus else { return false }

        if isRandomized {
            // Shuffled mode: can go back if there's history behind us
            return historyIndex > 0
        } else {
            // Sequential mode: check if we can go back, respecting filter if enabled
            if isFilteredNavigationActive {
                return findPreviousInFilteredSequentialOrder() != nil
            }
            return sequentialIndex > 0
        }
    }

    // MARK: - Setup

    func setupNavigation(for document: Document) {
        selectedDocument = document
        showsImportStatus = false
        originalOrder = document.unwrappedPages.map { $0.pageNumber }.sorted()
        shuffledOrder = originalOrder.shuffled()

        // Reset sequential index to first page
        sequentialIndex = 0

        // Reset shuffled history and start with first shuffled page
        visitHistory = []
        historyIndex = -1

        if !shuffledOrder.isEmpty {
            // Add first shuffled page to history
            visitHistory.append(shuffledOrder[0])
            historyIndex = 0
        }

        updateCurrentPageNumber()
    }

    // MARK: - Navigation

    func nextPage() {
        guard selectedDocument != nil, !showsImportStatus else { return }

        if isRandomized {
            nextPageShuffled()
        } else {
            if isFilteredNavigationActive {
                nextPageSequentialFiltered()
            } else {
                nextPageSequential()
            }
        }
    }

    func previousPage() {
        guard selectedDocument != nil, !showsImportStatus else { return }

        if isRandomized {
            // Shuffled mode: history-based
            previousPageShuffled()
        } else {
            if isFilteredNavigationActive {
                previousPageSequentialFiltered()
            } else {
                previousPageSequential()
            }
        }
    }

    private func nextPageSequential() {
        guard sequentialIndex < originalOrder.count - 1 else { return }
        sequentialIndex += 1
        updateCurrentPageNumber()
    }

    private func previousPageSequential() {
        guard sequentialIndex > 0 else { return }
        sequentialIndex -= 1
        updateCurrentPageNumber()
    }

    private func nextPageShuffled() {
        guard let document = selectedDocument, !shuffledOrder.isEmpty else { return }

        // Find the next undone page in shuffled order (matching the filter, if filtered navigation is on)
        guard let nextPN = findNextUndoneInShuffledOrder(from: selectedPageNumber, in: document) else {
            if isFilteredNavigationActive {
                announceFilterBoundary(direction: .next)
            }
            return // No undone pages left
        }

        // Truncate forward history if we went back
        if historyIndex < visitHistory.count - 1 {
            visitHistory = Array(visitHistory.prefix(historyIndex + 1))
        }

        visitHistory.append(nextPN)
        historyIndex = visitHistory.count - 1
        updateCurrentPageNumber()
    }

    private func previousPageShuffled() {
        guard historyIndex > 0 else { return }
        historyIndex -= 1
        updateCurrentPageNumber()
    }

    /// Finds the next undone page in shuffled order, starting after the given page.
    /// With filtered navigation active, only pages matching the filter qualify.
    private func findNextUndoneInShuffledOrder(from pageNumber: Int?, in document: Document) -> Int? {
        // Nothing else to go to — and with no pages at all (a project whose pages haven't arrived yet) the range below would be `1..<0`, which traps.
        guard shuffledOrder.count > 1 else { return nil }
        let filtered: Set<Int>? = isFilteredNavigationActive ? Set(filteredPageNumbers) : nil
        // Looked up once. This backs `hasNext`, which the toolbar and the menu bar read on every update — searching the page list for each candidate made the end of a long shuffled review quadratic.
        let undone = Set(document.unwrappedPages.lazy.filter { !$0.isDone }.map(\.pageNumber))
        let startIndex: Int
        if let pn = pageNumber, let idx = shuffledOrder.firstIndex(of: pn) {
            startIndex = idx
        } else {
            startIndex = shuffledOrder.count - 1 // Will wrap to 0
        }

        // Search through all OTHER pages in shuffled order (exclude current)
        for offset in 1..<shuffledOrder.count {
            let checkIndex = (startIndex + offset) % shuffledOrder.count
            let checkPageNumber = shuffledOrder[checkIndex]

            if let filtered, !filtered.contains(checkPageNumber) { continue }

            if undone.contains(checkPageNumber) {
                return checkPageNumber
            }
        }

        return nil // All (matching) pages are done
    }

    // MARK: - Filtered Sequential Navigation

    private func nextPageSequentialFiltered() {
        guard let nextPN = findNextInFilteredSequentialOrder() else {
            announceFilterBoundary(direction: .next)
            return
        }
        if let index = originalOrder.firstIndex(of: nextPN) {
            sequentialIndex = index
            updateCurrentPageNumber()
        }
    }

    private func previousPageSequentialFiltered() {
        guard let prevPN = findPreviousInFilteredSequentialOrder() else {
            announceFilterBoundary(direction: .previous)
            return
        }
        if let index = originalOrder.firstIndex(of: prevPN) {
            sequentialIndex = index
            updateCurrentPageNumber()
        }
    }

    private func findNextInFilteredSequentialOrder() -> Int? {
        let filtered = filteredPageNumbers
        guard let currentPN = selectedPageNumber,
              let currentFilteredIndex = filtered.firstIndex(of: currentPN) else {
            // Current page not in filter, find first matching page after current position
            if let currentPN = selectedPageNumber {
                return filtered.first { $0 > currentPN }
            }
            return filtered.first
        }
        let nextIndex = currentFilteredIndex + 1
        return nextIndex < filtered.count ? filtered[nextIndex] : nil
    }

    private func findPreviousInFilteredSequentialOrder() -> Int? {
        let filtered = filteredPageNumbers
        guard let currentPN = selectedPageNumber,
              let currentFilteredIndex = filtered.firstIndex(of: currentPN) else {
            // Current page not in filter, find last matching page before current position
            if let currentPN = selectedPageNumber {
                return filtered.last { $0 < currentPN }
            }
            return nil
        }
        let prevIndex = currentFilteredIndex - 1
        return prevIndex >= 0 ? filtered[prevIndex] : nil
    }

    // MARK: - Filter Boundary Announcement

    enum NavigationDirection {
        case next, previous
    }

    private func announceFilterBoundary(direction: NavigationDirection) {
        let message: String
        switch direction {
        case .next:
            message = String(localized: "No more matching pages ahead")
        case .previous:
            message = String(localized: "No more matching pages behind")
        }
        AccessibilityNotification.Announcement(message).post()
    }

    // MARK: - Direct Navigation

    func goToPage(pageNumber: Int) {
        guard selectedDocument != nil else { return }
        // Choosing a page leaves the Import Status view.
        showsImportStatus = false

        if isRandomized {
            // A number no page has (a deep link that went stale) is ignored, as it is in sequential order: in the history it would be a page that can't be shown.
            guard originalOrder.contains(pageNumber) else {
                updateCurrentPageNumber()
                return
            }
            // In shuffled mode, add to history (truncating forward history)
            if historyIndex < visitHistory.count - 1 {
                // Truncate forward history
                visitHistory = Array(visitHistory.prefix(historyIndex + 1))
            }
            visitHistory.append(pageNumber)
            historyIndex = visitHistory.count - 1
        } else {
            // In sequential mode, just find the index
            if let index = originalOrder.firstIndex(of: pageNumber) {
                sequentialIndex = index
            }
        }
        updateCurrentPageNumber()
    }

    // MARK: - Mode Toggle

    func toggleRandomization() {
        let currentPN = selectedPageNumber

        isRandomized.toggle()

        if let pageNumber = currentPN {
            if isRandomized {
                // Switching TO shuffled: add current page to history if not already there
                if visitHistory.isEmpty || visitHistory[historyIndex] != pageNumber {
                    if historyIndex < visitHistory.count - 1 {
                        visitHistory = Array(visitHistory.prefix(historyIndex + 1))
                    }
                    visitHistory.append(pageNumber)
                    historyIndex = visitHistory.count - 1
                }
            } else {
                // Switching TO sequential: find page in original order
                if let index = originalOrder.firstIndex(of: pageNumber) {
                    sequentialIndex = index
                }
            }
        }
        updateCurrentPageNumber()
    }

    // MARK: - Page State

    func toggleCurrentPageDone() {
        currentPage?.isDone.toggle()
    }

    /// Turns a page's picture by `degrees` clockwise (`Page.rotateDisplay`, which takes the capture rectangles along) and registers the opposite turn with `undoManager`, so ⌘Z/⇧⌘Z turn it back and forth. Undo finds the page by identity at fire time and does nothing if it was deleted since.
    func rotatePage(_ page: Page, by degrees: Int) {
        rotatePage(page, by: degrees, actionName: degrees % 360 == 90
            ? String(localized: "Rotate Clockwise")
            : String(localized: "Rotate Counterclockwise"))
    }

    /// `actionName` is the command the user chose, kept through undo and redo — undoing a clockwise turn is "Redo Rotate Clockwise", not "Redo Rotate Counterclockwise".
    private func rotatePage(_ page: Page, by degrees: Int, actionName: String) {
        page.rotateDisplay(by: degrees)

        let pageID = page.persistentModelID
        let inverse = (360 - degrees % 360) % 360
        undoManager?.registerUndo(withTarget: self) { state in
            MainActor.assumeIsolated {
                guard let page = state.selectedDocument?.unwrappedPages.first(where: { $0.persistentModelID == pageID }) else { return }
                state.rotatePage(page, by: inverse, actionName: actionName)
            }
        }
        undoManager?.setActionName(actionName)
    }

    /// Whether the current page can be moved up
    var canMoveCurrentPageUp: Bool {
        guard !isStructureLocked, let page = currentPage, let document = selectedDocument else { return false }
        return document.unwrappedPages.contains { $0.pageNumber == page.pageNumber - 1 }
    }

    /// Whether the current page can be moved down
    var canMoveCurrentPageDown: Bool {
        guard !isStructureLocked, let page = currentPage, let document = selectedDocument else { return false }
        return document.unwrappedPages.contains { $0.pageNumber == page.pageNumber + 1 }
    }

    /// Move current page up by swapping with adjacent page
    func moveCurrentPageUp() {
        guard let page = currentPage else { return }
        movePage(page, by: -1)
    }

    /// Move current page down by swapping with adjacent page
    func moveCurrentPageDown() {
        guard let page = currentPage else { return }
        movePage(page, by: 1)
    }

    /// Moves a page one visual slot up (`offset` -1) or down (+1), registering undo: within its chapter, or over the neighboring chapter header when it sits at the chapter's edge (see `ChapterSections`).
    /// Backs the Move Page Up/Down menu commands and thumbnail context menus.
    func movePage(_ page: Page, by offset: Int) {
        guard let document = selectedDocument, !isStructureLocked else { return }
        let sections = ChapterSections.sections(for: document.sortedPages)
        guard let arrangement = ChapterSections.applyingStep(of: page.persistentModelID, by: offset, in: sections) else { return }
        apply(arrangement, actionName: offset < 0
            ? String(localized: "Move Page Up")
            : String(localized: "Move Page Down"))
        // A page moved into a folded chapter shouldn't vanish.
        if let landed = ChapterSections.sections(for: document.sortedPages).first(where: { $0.pages.contains { $0 === page } }) {
            collapsedChapters.remove(landed.id)
        }
    }

    /// Applies a drag reorder from a `reorderContainer` (thumbnail sidebar / page grid): the dragged pages move into the chapter section `chapterID` (the reorder collection the drop landed in), in front of the page with `targetID` (nil = to that section's end).
    func applyReorder(of pageIDs: [PersistentIdentifier], toChapter chapterID: PersistentIdentifier? = nil, before targetID: PersistentIdentifier?) {
        guard let document = selectedDocument, !pageIDs.isEmpty, !isStructureLocked else { return }
        let sections = ChapterSections.sections(for: document.sortedPages)
        let arrangement = ChapterSections.applyingMove(of: pageIDs, toSection: chapterID, before: targetID, in: sections)
        apply(arrangement, actionName: String(localized: "Reorder Pages"))
    }

    private func apply(_ arrangement: ChapterSections.Arrangement, actionName: String) {
        // A chapter whose first page changed keeps its folded state.
        for (old, new) in arrangement.renamedSections where collapsedChapters.contains(old) {
            collapsedChapters.remove(old)
            collapsedChapters.insert(new)
        }
        setPageOrder(arrangement.pages, chapterMarks: arrangement.marks, actionName: actionName)
    }

    /// Looks up pages by ID and restores their order, and takes back what the change being undone did to the chapter marks. Used by undo/redo, where only Sendable values are captured; skips silently if pages were added/deleted since.
    ///
    /// **Only the marks the change itself moved go back**, and only where they still are as it left them. Marking a chapter or fixing a title registers no undo of its own, so restoring the whole mark set as it was before the move silently threw away every chapter edit made since.
    private func restorePageOrder(
        _ orderedIDs: [PersistentIdentifier],
        marksBefore: [PersistentIdentifier: ChapterMark],
        marksAfter: [PersistentIdentifier: ChapterMark],
        actionName: String
    ) {
        guard let document = selectedDocument else { return }
        let pagesByID = Dictionary(document.unwrappedPages.map { ($0.persistentModelID, $0) }, uniquingKeysWith: { first, _ in first })
        let ordered = orderedIDs.compactMap { pagesByID[$0] }
        guard ordered.count == orderedIDs.count else { return }

        var marks = ChapterSections.marks(of: document.sortedPages)
        for id in Set(marksBefore.keys).union(marksAfter.keys) where marksBefore[id] != marksAfter[id] && marks[id] == marksAfter[id] {
            marks[id] = marksBefore[id]
        }
        setPageOrder(ordered, chapterMarks: marks, actionName: actionName)
    }

    /// Drops this state's actions from the undo manager it registered them with. The manager is the window's: it outlives the review view and holds its targets unowned, so they must not outlive this object — call it when the project closes.
    func forgetUndo() {
        undoManager?.removeAllActions(withTarget: self)
        for replacement in textReplacements {
            undoManager?.removeAllActions(withTarget: replacement)
        }
        textReplacements.removeAll()
    }

    // MARK: - Replaced page text (undo)

    // Recognize Text Again and Restore Apple Vision Text replace a page's text wholesale, without asking first; this is what lets the user take that back. The replacement is an action of the *window's* undo manager, like a rotation or a reorder — it can be any page's, not only the one in the editor — and undo and redo swap the page between the two readings (`PageRecognitionService.restore`, which returns what it replaced).
    //
    // On the Mac ⌘Z goes to the text editor's own undo manager while the editor has focus, and on iOS to the text view's while the keyboard is up; either would find nothing there. So the editor that shows the new text is also given the replacement as the first entry of its history (`PageTextController.historyOrigin`, set by `ReviewView`), which ends up here through `toggleFromEditor`.

    /// The replacements registered with the undo manager. Kept here because the manager holds its targets unowned.
    @ObservationIgnored private var textReplacements: [PageTextReplacement] = []

    /// Called before a page's text is swapped by an undo or redo: the editor showing that page saves what it holds, so it is part of what the swap keeps for the way back.
    @ObservationIgnored var pageTextWillBeSwapped: ((Page) -> Void)?
    /// Called after: the editor showing that page has to start over from the stored text.
    @ObservationIgnored var pageTextWasSwapped: ((Page, PageTextReplacement) -> Void)?

    /// Makes the replacement of `page`'s text that just happened undoable: `previous` is what it replaced (what `PageRecognitionService.recognizeAgain` / `restoreVisionText` returned). `actionName` is the command, as the Edit menu will show it after "Undo".
    @discardableResult
    func registerTextReplacement(of page: Page, replacing previous: PageReading, actionName: String) -> PageTextReplacement {
        let replacement = PageTextReplacement(pageID: page.persistentModelID, previous: previous, actionName: actionName, state: self)
        registerUndo(of: replacement)
        return replacement
    }

    /// Puts the replacement on the undo manager: on its undo stack normally, on its redo stack while it is undoing (and back).
    private func registerUndo(of replacement: PageTextReplacement) {
        guard let undoManager else { return }
        // The manager holds its target unowned: whatever is registered with it is kept alive here (an editor can bring back a replacement that `forgetUndo` had let go of).
        if !textReplacements.contains(where: { $0 === replacement }) { textReplacements.append(replacement) }
        undoManager.registerUndo(withTarget: replacement) { replacement in
            MainActor.assumeIsolated {
                replacement.state?.swapFromUndoManager(replacement)
            }
        }
        undoManager.setActionName(replacement.actionName)
    }

    /// Undo or redo, chosen with the window in focus.
    private func swapFromUndoManager(_ replacement: PageTextReplacement) {
        // A page deleted since: nothing to do, as for a rotation.
        guard let page = page(of: replacement) else { return }
        pageTextWillBeSwapped?(page)
        swap(replacement, on: page)
        registerUndo(of: replacement)
        pageTextWasSwapped?(page, replacement)
    }

    /// Undo or redo, chosen in the text editor that shows the page (see `PageTextController.historyOrigin`). The editor saves before calling and reloads afterwards itself, keeping its history.
    ///
    /// The window's undo manager is kept honest rather than in step: its own entry for the replacement is taken out — it would otherwise offer to undo what has just been undone — and put back, as something to undo, when the replacement is in effect again.
    /// - Returns: `false` when the page is gone and nothing was done.
    func toggleFromEditor(_ replacement: PageTextReplacement) -> Bool {
        guard let page = page(of: replacement) else { return false }
        swap(replacement, on: page)
        undoManager?.removeAllActions(withTarget: replacement)
        if replacement.isInEffect { registerUndo(of: replacement) }
        return true
    }

    private func swap(_ replacement: PageTextReplacement, on page: Page) {
        replacement.other = PageRecognitionService.restore(replacement.other, to: page)
        replacement.isInEffect.toggle()
    }

    private func page(of replacement: PageTextReplacement) -> Page? {
        selectedDocument?.unwrappedPages.first { $0.persistentModelID == replacement.pageID && !$0.isDeleted }
    }

    /// Renumbers the document's pages to match `orderedPages` and puts each chapter mark on the page given in `chapterMarks` (every other page ends up unmarked), keeping the export cache and navigation state in sync. The current page stays selected by identity — the viewer keeps showing the same page at its new position, which also leaves the text editor attached so its undo stack survives the reorder. Registers an inverse action with `undoManager` so ⌘Z/⇧⌘Z walk the change — order *and* marks — back and forth.
    private func setPageOrder(_ orderedPages: [Page], chapterMarks: [PersistentIdentifier: ChapterMark], actionName: String) {
        // Also what stops an undo of an earlier reorder from running into an import.
        guard let document = selectedDocument, !isStructureLocked else { return }
        let oldOrder = document.unwrappedPages.sorted { $0.pageNumber < $1.pageNumber }
        let oldMarks = ChapterSections.marks(of: oldOrder)

        // A stale undo (pages added or deleted since) must not renumber a changed document
        guard orderedPages.count == oldOrder.count,
              Set(orderedPages.map(\.persistentModelID)) == Set(oldOrder.map(\.persistentModelID)) else { return }
        let orderChanged = orderedPages.map(\.persistentModelID) != oldOrder.map(\.persistentModelID)
        let marksChanged = chapterMarks != oldMarks
        guard orderChanged || marksChanged else { return }

        let currentPageID = currentPage?.persistentModelID

        if orderChanged {
            // Old page number -> new page number, for the cache and history remapping
            var newNumbers: [Int: Int] = [:]
            for (index, page) in orderedPages.enumerated() {
                newNumbers[page.pageNumber] = index + 1
            }
            for (index, page) in orderedPages.enumerated() where page.pageNumber != index + 1 {
                page.pageNumber = index + 1
            }
            TextExportCacheService.renumberEntries(newNumbers, in: document)

            // Keep shuffled visit history pointing at the same pages
            visitHistory = visitHistory.map { newNumbers[$0] ?? $0 }
        }

        if marksChanged {
            for page in orderedPages {
                let mark = chapterMarks[page.persistentModelID]
                if page.sectionTitle != mark?.title { page.sectionTitle = mark?.title }
                let isAutomatic = mark?.isAutomatic ?? false
                if page.sectionTitleIsAutomatic != isAutomatic { page.sectionTitleIsAutomatic = isAutomatic }
            }
            document.lastModified = Date()
        }

        refreshPageOrder()

        // Selection follows the page, not the slot
        if let currentPageID,
           let newNumber = orderedPages.first(where: { $0.persistentModelID == currentPageID })?.pageNumber {
            if !isRandomized, let index = originalOrder.firstIndex(of: newNumber) {
                sequentialIndex = index
            }
            updateCurrentPageNumber()
        }

        let oldOrderIDs = oldOrder.map(\.persistentModelID)
        undoManager?.registerUndo(withTarget: self) { state in
            MainActor.assumeIsolated {
                state.restorePageOrder(oldOrderIDs, marksBefore: oldMarks, marksAfter: chapterMarks, actionName: actionName)
            }
        }
        undoManager?.setActionName(actionName)
    }

    /// Delete the current page from the document
    func deleteCurrentPage(modelContext: ModelContext) {
        guard let page = currentPage else { return }
        deletePage(page, modelContext: modelContext)
    }

    /// Deletes a page from its document: renumbers the pages after it, syncs the export cache, removes the model, and refreshes navigation. When the deleted page was the current one, navigation moves to the page that took its number (or the new last page).
    ///
    /// The single owner of page deletion — the thumbnail context menu and the vertical size class page grid both route here rather than repeating the renumber/cache bookkeeping.
    func deletePage(_ page: Page, modelContext: ModelContext) {
        guard let document = page.document ?? selectedDocument, !ProjectImportPipeline.shared.isImporting(document) else { return }
        // A page that is no longer one of the project's has been deleted already. Going on would take one more off `totalPages`, drop a live page's cache entry, and move every later page up a number — for nothing.
        guard document.unwrappedPages.contains(where: { $0.persistentModelID == page.persistentModelID }) else { return }

        let deletedPageNumber = page.pageNumber
        let wasCurrentPage = selectedPageNumber == deletedPageNumber
        // The page navigation points at, by identity. Navigation goes by number, and deleting an *earlier* page moves every later page up one: without this the viewer silently switched to the next page.
        let selectedPageID = wasCurrentPage ? nil : trackedPageID

        // A printed-numbering range that starts on this page moves to the page taking its place (before anything is renumbered).
        PageNumbering.pageWillBeDeleted(page, from: document)

        // A chapter outlives its first page: the mark moves to the page taking its place, unless that page opens a chapter of its own.
        if let title = page.sectionTitle,
           let successor = document.unwrappedPages.first(where: { $0.pageNumber == deletedPageNumber + 1 }),
           successor.sectionTitle == nil {
            successor.sectionTitle = title
            successor.sectionTitleIsAutomatic = page.sectionTitleIsAutomatic
            if collapsedChapters.remove(page.persistentModelID) != nil {
                collapsedChapters.insert(successor.persistentModelID)
            }
        }

        // A separated page may be the last reader of its shared scan.
        let scan = page.sharedScan
        let scanIsOrphaned = scan.map { $0.unwrappedPages.allSatisfy { $0.persistentModelID == page.persistentModelID } } ?? false

        // What the project's storage figure loses: this page, its scan if nothing else shows it, and its cache entry. Counted here, from this page alone — recounting the project reads every page's image.
        var freedBytes = page.storageBytes
        if scanIsOrphaned { freedBytes += Int64(scan?.imageData?.count ?? 0) }
        let cacheBytesBefore = Int64(document.textExportCache?.count ?? 0)

        // Remove page entry from export cache (also renumbers subsequent pages)
        TextExportCacheService.removeEntry(pageNumber: deletedPageNumber, from: document)
        freedBytes += cacheBytesBefore - Int64(document.textExportCache?.count ?? 0)

        // Decrement pageNumber for all pages after the deleted one
        for otherPage in document.unwrappedPages where otherPage.pageNumber > deletedPageNumber {
            otherPage.pageNumber -= 1
        }

        // Remove from document's pages array
        document.pages?.removeAll { $0.persistentModelID == page.persistentModelID }
        document.totalPages -= 1

        // Delete the page from the model context — and its scan, if no other page shows it
        if let scan {
            scan.pages?.removeAll { $0.persistentModelID == page.persistentModelID }
            if scanIsOrphaned {
                document.sharedScans?.removeAll { $0.persistentModelID == scan.persistentModelID }
                modelContext.delete(scan)
            }
        }
        modelContext.delete(page)
        document.adjustStorageSize(by: -freedBytes)

        // Refresh navigation state
        refreshPageOrder()

        guard wasCurrentPage else {
            // Selection follows the page, not the slot.
            reselectPage(withID: selectedPageID)
            return
        }

        // Navigate to an adjacent page: the one that took the deleted page's number, or the last one. From the pages that are here — `totalPages` runs ahead of them while a project is still arriving from iCloud, and a number without a page selects nothing.
        if let newPageNumber = originalOrder.first(where: { $0 >= deletedPageNumber }) ?? originalOrder.last {
            goToPage(pageNumber: newPageNumber)
        } else {
            selectedPageNumber = nil
            trackedPageID = nil
        }
    }

    var donePageCount: Int {
        selectedDocument?.unwrappedPages.filter { $0.isDone }.count ?? 0
    }

    var totalPageCount: Int {
        selectedDocument?.unwrappedPages.count ?? 0
    }

    /// Points navigation back at a specific page after pages were inserted or removed around it (Smart Separate after import, rejoining). The current page is tracked by number, so a page added *before* it would otherwise silently swap what the viewer shows. Capture the page's ID before the change, call `refreshPageOrder()`, then this.
    func reselectPage(withID id: PersistentIdentifier?) {
        guard let id, let document = selectedDocument,
              let page = document.unwrappedPages.first(where: { $0.persistentModelID == id }) else { return }
        if isRandomized {
            if visitHistory.indices.contains(historyIndex) {
                visitHistory[historyIndex] = page.pageNumber
            } else {
                visitHistory = [page.pageNumber]
                historyIndex = 0
            }
        } else if let index = originalOrder.firstIndex(of: page.pageNumber) {
            sequentialIndex = index
        }
        updateCurrentPageNumber()
    }

    /// The project's pages changed underneath the view — an import inserted a batch, or separated a scan — so page numbers may have moved. Rebuilds the order and stays on the page that was on screen, wherever it is now. With nothing selected yet (the project was opened before its first page arrived), the first page becomes current.
    func pagesDidChange() {
        let tracked = trackedPageID
        refreshPageOrder()
        if let tracked, selectedDocument?.unwrappedPages.contains(where: { $0.persistentModelID == tracked }) == true {
            reselectPage(withID: tracked)
        } else {
            if isRandomized, visitHistory.isEmpty, let first = shuffledOrder.first {
                visitHistory = [first]
                historyIndex = 0
            }
            if !isRandomized { sequentialIndex = min(max(sequentialIndex, 0), max(originalOrder.count - 1, 0)) }
            updateCurrentPageNumber()
        }
    }

    /// Refreshes the page ordering arrays after pages were added, removed, or renumbered.
    func refreshPageOrder() {
        guard let document = selectedDocument else { return }
        originalOrder = document.unwrappedPages.map { $0.pageNumber }.sorted()
        shuffledOrder = originalOrder.shuffled()
        remapVisitHistory()
        pageOrderVersion += 1
    }
}

// MARK: - Replaced page text

/// One replacement of a page's text by a reading of its image (Recognize Text Again, Restore Apple Vision Text), as something undo and redo can go back and forth over. Made by `NavigationState.registerTextReplacement`, which is also what owns it.
final class PageTextReplacement {
    let pageID: PersistentIdentifier
    /// The command's name, for "Undo …" / "Redo …".
    let actionName: String
    /// The reading that is **not** on the page right now: what the replacement took away while it is in effect, what it wrote while it is undone.
    fileprivate var other: PageReading
    /// Whether the page holds what the replacement wrote. `false` while it is undone.
    fileprivate(set) var isInEffect = true
    fileprivate weak var state: NavigationState?

    fileprivate init(pageID: PersistentIdentifier, previous: PageReading, actionName: String, state: NavigationState) {
        self.pageID = pageID
        self.actionName = actionName
        self.other = previous
        self.state = state
    }
}
