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

    // MARK: - Filter State

    /// The review-status filter of the page lists. **The only copy**: the filter control, the View ▸ Filter By Status menu, both lists and Previous/Next read and write it here. It belongs to the project that is open — session state, like the chapter filter below — so one project left on "Not Reviewed" doesn't narrow the next one opened. (It used to be app-wide, in `@AppStorage("filterOption")`; nothing reads that key now.)
    var activeStatusFilter: PageFilterOption = .all

    /// Current text search query (synced from ThumbnailSidebar)
    var activeSearchText: String = ""

    /// The chapters the page lists are narrowed to; empty = every chapter (see `PageFilter.swift`). Kept here rather than synced in: it names chapters of this project, so it is session state like `collapsedChapters`, shared by the thumbnail sidebar, the page grid and Previous/Next. Changed through `setChapters(_:shown:)` / `clearChapterFilter()`.
    ///
    /// A key can outlive its chapter (the mark removed by hand). That is harmless — `ChapterFilter` ignores what names no chapter — and such keys go the next time the filter is changed.
    private(set) var chapterFilter: Set<ChapterFilterKey> = []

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

    // MARK: - Chapter filter

    /// Adds chapters to the ones the page lists show (`shown`), or takes them out. With none left the lists show every chapter again.
    func setChapters(_ keys: some Collection<ChapterFilterKey>, shown: Bool) {
        var filter = chapterFilter
        if shown {
            filter.formUnion(keys)
            // A chapter someone asked to see isn't shown folded.
            for case .chapter(let id) in keys { collapsedChapters.remove(id) }
        } else {
            filter.subtract(keys)
        }
        // Whatever names a chapter that is gone goes too.
        if let document = selectedDocument {
            filter = ChapterFilter.effective(filter, among: ChapterSections.sections(for: document.sortedPages))
        }
        if filter != chapterFilter { chapterFilter = filter }
    }

    func clearChapterFilter() {
        if !chapterFilter.isEmpty { chapterFilter = [] }
    }

    /// What the chapter filter comes to for the project as it is now: whether there are chapters to filter by, and which the lists are narrowed to.
    var chapterFilterSummary: ChapterFilterSummary {
        guard let document = selectedDocument else { return ChapterFilterSummary() }
        return ChapterFilter.summary(of: chapterFilter, for: document.sortedPages)
    }

    /// A chapter as the filter has to recognize it again after its mark moved to another page.
    private typealias ChapterOpening = (id: PersistentIdentifier, title: String)

    /// The project's chapters in order, by opening page — taken before a change that can hand a chapter's mark to another page (a move, a deletion, their undo), for `chapterFilterFollows(from:)` afterwards. Empty, and free, while nothing is filtered by chapter.
    private func chapterOpenings() -> [ChapterOpening] {
        guard !chapterFilter.isEmpty, let document = selectedDocument else { return [] }
        return document.sortedPages.compactMap { page in
            guard let title = page.sectionTitle, !title.isEmpty else { return nil }
            return (page.persistentModelID, title)
        }
    }

    /// Keeps the chapter filter on its chapters across a change that handed their marks to other pages: filtered to a chapter, moving its first page out (or deleting it) must leave the list on that chapter, not on nothing.
    ///
    /// None of these changes reorders chapters, so while their number is the same the n-th chapter before is the n-th after (the titles are compared to be sure). When a chapter went away or came back there is nothing to match, and the filter keeps what still exists.
    private func chapterFilterFollows(from before: [ChapterOpening]) {
        guard !chapterFilter.isEmpty, !before.isEmpty else { return }
        let after = chapterOpenings()
        guard before.count == after.count else { return }
        var moved: [PersistentIdentifier: PersistentIdentifier] = [:]
        for (old, new) in zip(before, after) where old.id != new.id && old.title == new.title {
            moved[old.id] = new.id
        }
        guard !moved.isEmpty else { return }
        // In one pass: one chapter's new first page can be the page another chapter used to open with.
        let followed = Set(chapterFilter.map { key -> ChapterFilterKey in
            if case .chapter(let id) = key, let new = moved[id] { return .chapter(new) }
            return key
        })
        if followed != chapterFilter { chapterFilter = followed }
    }

    // MARK: - Naming a chapter (in the page list)

    /// The chapter whose title is being typed in the page list (thumbnail sidebar, iPhone page grid), by the page that opens it. Session state: the list's header for that chapter shows a text field instead of the title while this names it, and `ReviewView` brings the list on screen when it is set.
    private(set) var chapterBeingTitled: PersistentIdentifier?

    /// Whether the list should scroll the chapter being titled into view. Not when the typing began on its header (a Force click): that is on screen already, and the list jumping under the pointer helps nobody.
    @ObservationIgnored private(set) var revealsChapterBeingTitled = true

    /// Starts typing a chapter title in the page list. A page that opens no chapter yet is marked first, as "Chapter N" — the chapter exists from that moment, whatever becomes of the typing (the Finder's New Folder).
    func beginTitlingChapter(at page: Page, reveal: Bool = true) {
        revealsChapterBeingTitled = reveal
        if page.sectionTitle?.isEmpty != false {
            let pages = (page.document ?? selectedDocument)?.sortedPages ?? [page]
            let number = ChapterSections.defaultChapterNumber(forChapterStartingAt: page, in: pages)
            setChapterTitle(ChapterSections.defaultTitle(forChapterNumber: number), for: page)
        }
        chapterBeingTitled = page.persistentModelID
    }

    /// Ends the typing. The field commits what was typed as it goes away (`ChapterTitleField`). Writes only when there is something to end: observers are told of every assignment.
    func endTitlingChapter() {
        if chapterBeingTitled != nil { chapterBeingTitled = nil }
    }

    /// The one write of a chapter's title: by hand, so never automatic.
    func setChapterTitle(_ title: String, for page: Page) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, page.sectionTitle != trimmed else { return }
        // A chapter marked inside one the lists are filtered to is shown as well: its pages were on screen a moment ago, and the header its title is typed in has to be.
        if !chapterFilter.isEmpty, page.sectionTitle?.isEmpty != false,
           let pages = (page.document ?? selectedDocument)?.sortedPages,
           let section = ChapterSections.sections(for: pages).first(where: { $0.pages.contains { $0 === page } }),
           chapterFilter.contains(section.filterKey) {
            chapterFilter.insert(.chapter(page.persistentModelID))
        }
        page.sectionTitle = trimmed
        page.sectionTitleIsAutomatic = false
        page.document?.lastModified = Date()
    }

    /// Unfolds the chapter holding the current page, so the selection is never hidden inside a collapsed section. The lists call this when the current page changes.
    func revealCurrentPage() {
        guard !collapsedChapters.isEmpty, let document = selectedDocument, let current = currentPageNumber else { return }
        let pages = document.sortedPages
        guard let section = ChapterSections.sections(for: pages).last(where: { ($0.pages.first?.pageNumber ?? .max) <= current }) else { return }
        collapsedChapters.remove(section.id)
    }

    // MARK: - Selecting several pages

    /// The pages chosen in the page list for a command to act on together (`PageSelection.swift` has the rules per platform). Empty most of the time: commands then act on the page on screen.
    let selection = PageSelection()

    /// The selected pages that are in the project, in page order.
    var selectedPages: [Page] {
        let ids = selection.ids
        guard !ids.isEmpty, let document = selectedDocument else { return [] }
        return document.unwrappedPages
            .filter { ids.contains($0.persistentModelID) }
            .sorted { $0.pageNumber < $1.pageNumber }
    }

    /// **What a page command acts on**: the selection when there is one, otherwise the page on screen. Every menu item, toolbar button and shortcut that does something to "the page" asks this, so they all agree.
    var actionPages: [Page] {
        let selected = selectedPages
        if !selected.isEmpty { return selected }
        return currentPage.map { [$0] } ?? []
    }

    /// A click or tap on a page in a page list.
    ///
    /// In Select mode (iOS) it selects the page or deselects it. Otherwise it shows the page — unless ⌘ or ⇧ is held (the Mac), which builds a selection the way the Finder does: ⌘ adds the page or takes it out, ⇧ selects from the last page clicked through this one.
    func choosePage(_ page: Page, modifiers: PageClickModifiers = []) {
        let id = page.persistentModelID
        if selection.isSelecting {
            if modifiers.contains(.shift) {
                selection.selectRange(to: id, in: listedPageIDs)
            } else {
                selection.toggle(id)
            }
        } else if modifiers.contains(.shift) {
            // A range runs through the pages as the list shows them.
            selection.selectRange(to: id, in: listedPageIDs, fallbackAnchor: currentPage?.persistentModelID)
            settleSelection(preferring: page)
        } else if modifiers.contains(.command) {
            // The page on screen is what was "selected" until now: it is the first page of the selection.
            if selection.isEmpty, let current = currentPage { selection.insert(current.persistentModelID) }
            selection.toggle(id)
            settleSelection(preferring: page)
        } else {
            goToPage(pageNumber: page.pageNumber)
            selection.setAnchor(id)
        }
    }

    /// The pages the page list shows, top to bottom: those matching the filter and the search, without the pages of folded chapters. What Select All selects and what a ⇧-click's range runs through — never a page that can't be seen.
    var listedPageIDs: [PersistentIdentifier] {
        guard let document = selectedDocument else { return [] }
        let pages = PageFilter.apply(to: document.unwrappedPages, option: activeStatusFilter, chapters: chapterFilter, searchText: activeSearchText)
        guard !collapsedChapters.isEmpty else { return pages.map(\.persistentModelID) }
        return ChapterSections.sections(for: pages)
            .filter { !$0.isFolded(in: collapsedChapters) }
            .flatMap(\.pages)
            .map(\.persistentModelID)
    }

    /// Selects every page the list shows (`listedPageIDs`).
    func selectAllPages() {
        selectPages(listedPageIDs)
    }

    /// Makes `ids` the selection.
    func selectPages(_ ids: [PersistentIdentifier]) {
        selection.set(ids)
        if !selection.isSelecting { settleSelection(preferring: currentPage) }
    }

    /// Ends the selection: commands act on the page on screen again. (Select mode, where it is on, stays on with nothing selected.)
    func deselectAllPages() {
        selection.clear()
    }

    /// Keeps a selection made without Select mode in the one shape it has there: two or more pages, the page on screen among them. A single page left selected simply becomes the page on screen; when the page on screen leaves the selection, the viewer moves to one that is in it — `preferred` if it is, else the nearest.
    private func settleSelection(preferring preferred: Page?) {
        guard !selection.isSelecting, let document = selectedDocument else { return }
        let selected = selectedPages
        guard selected.count > 1 else {
            let anchor = selection.anchor
            selection.clear()
            selection.setAnchor(anchor)
            if let only = selected.first, only.pageNumber != selectedPageNumber { show(pageNumber: only.pageNumber) }
            return
        }
        guard let current = selectedPageNumber, !selected.contains(where: { $0.pageNumber == current }) else {
            if selectedPageNumber == nil, let first = selected.first { show(pageNumber: first.pageNumber) }
            return
        }
        let target = preferred.flatMap { page in selected.first { $0 === page } }
            ?? selected.min { abs($0.pageNumber - current) < abs($1.pageNumber - current) }
        if let target, document.unwrappedPages.contains(where: { $0 === target }) {
            show(pageNumber: target.pageNumber)
        }
    }

    /// Forgets selected pages the list no longer shows (deleted, or hidden by a filter or a search): nothing may be acted on that can't be seen to be selected.
    func pruneSelection(toVisible visible: Set<PersistentIdentifier>) {
        guard !selection.isEmpty else { return }
        selection.prune(to: visible)
        settleSelection(preferring: nil)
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
        activeStatusFilter != .all || !activeSearchText.isEmpty || isChapterFilterActive
    }

    /// Whether the chapter filter hides anything. (Not merely "isn't empty": a filter left naming no chapter, or naming all of them, shows every page.)
    var isChapterFilterActive: Bool {
        !chapterFilter.isEmpty && chapterFilterSummary.isNarrowing
    }

    /// Page numbers that match the current filter, sorted
    private var filteredPageNumbers: [Int] {
        guard let document = selectedDocument else { return [] }
        return PageFilter.apply(
            to: document.unwrappedPages,
            option: activeStatusFilter,
            chapters: chapterFilter,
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
        endSelectionForNavigation()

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
        endSelectionForNavigation()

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
        endSelectionForNavigation()
        show(pageNumber: pageNumber)
    }

    /// Going to another page ends a selection made with ⌘ or ⇧, as moving through a list does anywhere. Select mode is ended by its own Done button, not by looking at another page.
    private func endSelectionForNavigation() {
        if !selection.isSelecting { selection.clear() }
    }

    /// Puts a page on screen, leaving the selection as it is.
    private func show(pageNumber: Int) {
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

    /// Marks `pages` reviewed — or, when every one of them already is, not reviewed. For several pages at once it can be undone; the single page's toggle (⌘D, pressed once per page all through a review) stays out of the undo history.
    func toggleReviewed(_ pages: [Page]) {
        guard !pages.isEmpty else { return }
        setFlag(.reviewed, to: !pages.allSatisfy(\.isDone), for: pages, registersUndo: pages.count > 1)
    }

    /// Turns a page's picture by `degrees` clockwise (`Page.rotateDisplay`, which takes the capture rectangles along) and registers the opposite turn with `undoManager`, so ⌘Z/⇧⌘Z turn it back and forth. Undo finds the page by identity at fire time and does nothing if it was deleted since.
    func rotatePage(_ page: Page, by degrees: Int) {
        rotatePages([page], by: degrees)
    }

    /// Turns several pages' pictures together, as one action to undo.
    func rotatePages(_ pages: [Page], by degrees: Int) {
        guard !pages.isEmpty else { return }
        rotate(pages, by: degrees, actionName: degrees % 360 == 90
            ? String(localized: "Rotate Clockwise")
            : String(localized: "Rotate Counterclockwise"))
    }

    /// `actionName` is the command the user chose, kept through undo and redo — undoing a clockwise turn is "Redo Rotate Clockwise", not "Redo Rotate Counterclockwise".
    private func rotate(_ pages: [Page], by degrees: Int, actionName: String) {
        for page in pages {
            page.rotateDisplay(by: degrees)
        }

        let pageIDs = pages.map(\.persistentModelID)
        let inverse = (360 - degrees % 360) % 360
        undoManager?.registerUndo(withTarget: self) { state in
            MainActor.assumeIsolated {
                // The pages that are still there; one deleted since is simply left out.
                let pages = state.pages(withIDs: pageIDs)
                guard !pages.isEmpty else { return }
                state.rotate(pages, by: inverse, actionName: actionName)
            }
        }
        undoManager?.setActionName(actionName)
    }

    private func pages(withIDs ids: [PersistentIdentifier]) -> [Page] {
        let wanted = Set(ids.map(currentIdentity(of:)))
        return (selectedDocument?.unwrappedPages ?? []).filter { wanted.contains($0.persistentModelID) }
    }

    // MARK: Pages that were made again

    /// A page brought back by an undo (a deletion undone, a rejoin undone) is a new row with a new identity. Undo entries registered before it went — a reorder, a rotation, a replaced text — still name the old one; this is how they find the page: old identity → the identity it has now.
    @ObservationIgnored private var remadePages: [PersistentIdentifier: PersistentIdentifier] = [:]

    /// The identity a page goes by now, given one it had when an undo entry was registered.
    private func currentIdentity(of id: PersistentIdentifier) -> PersistentIdentifier {
        var id = id
        // A page can be deleted and brought back more than once; the bound is against a loop that can't happen.
        for _ in 0..<remadePages.count {
            guard let next = remadePages[id] else { break }
            id = next
        }
        return id
    }

    /// Turns one of a page's on/off states on or off for `pages` (the display adjustments, the review mark), as one action to undo. Undo puts back what each page had — the pages of a selection need not have agreed.
    func setFlag(_ flag: PageFlag, to isOn: Bool, for pages: [Page], registersUndo: Bool = true) {
        var previous: [PersistentIdentifier: Bool] = [:]
        for page in pages where flag.value(of: page) != isOn {
            previous[page.persistentModelID] = !isOn
            flag.set(isOn, on: page)
        }
        guard !previous.isEmpty, registersUndo else { return }
        registerFlagUndo(flag, restoring: previous, actionName: flag.actionName(turningOn: isOn))
    }

    private func registerFlagUndo(_ flag: PageFlag, restoring values: [PersistentIdentifier: Bool], actionName: String) {
        undoManager?.registerUndo(withTarget: self) { state in
            MainActor.assumeIsolated {
                var replaced: [PersistentIdentifier: Bool] = [:]
                let values = Dictionary(values.map { (state.currentIdentity(of: $0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
                for page in state.pages(withIDs: Array(values.keys)) {
                    guard let value = values[page.persistentModelID], flag.value(of: page) != value else { continue }
                    replaced[page.persistentModelID] = !value
                    flag.set(value, on: page)
                }
                if !replaced.isEmpty { state.registerFlagUndo(flag, restoring: replaced, actionName: actionName) }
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
        movePages([page], by: offset)
    }

    /// Whether any of `pages` has somewhere to go, one slot up (`offset` -1) or down (+1).
    func canMovePages(_ pages: [Page], by offset: Int) -> Bool {
        guard let document = selectedDocument, !isStructureLocked, !pages.isEmpty else { return false }
        if pages.count == 1, let page = pages.first {
            // The common case, asked on every menu update: no need to work the sections out.
            return document.unwrappedPages.contains { $0.pageNumber == page.pageNumber + (offset < 0 ? -1 : 1) }
        }
        let sections = ChapterSections.sections(for: document.sortedPages)
        return ChapterSections.applyingStep(of: pages.map(\.persistentModelID), by: offset, in: sections) != nil
    }

    /// Moves each of `pages` one visual slot up or down, together and as one action to undo — a selection moves the way it does in any list (see `ChapterSections.applyingStep(of:by:in:)`).
    func movePages(_ pages: [Page], by offset: Int) {
        guard let document = selectedDocument, !isStructureLocked, !pages.isEmpty else { return }
        let sections = ChapterSections.sections(for: document.sortedPages)
        guard let arrangement = ChapterSections.applyingStep(of: pages.map(\.persistentModelID), by: offset, in: sections) else { return }
        let actionName: String = switch (offset < 0, pages.count == 1) {
        case (true, true): String(localized: "Move Page Up")
        case (false, true): String(localized: "Move Page Down")
        case (true, false): String(localized: "Move Pages Up")
        case (false, false): String(localized: "Move Pages Down")
        }
        apply(arrangement, actionName: actionName)
        // A page moved into a folded chapter shouldn't vanish.
        let moved = Set(pages.map(\.persistentModelID))
        for landed in ChapterSections.sections(for: document.sortedPages) where landed.pages.contains(where: { moved.contains($0.persistentModelID) }) {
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
        // By the identities the pages have now: one of them may have been deleted and brought back since.
        let orderedIDs = orderedIDs.map(currentIdentity(of:))
        func current(_ marks: [PersistentIdentifier: ChapterMark]) -> [PersistentIdentifier: ChapterMark] {
            Dictionary(marks.map { (currentIdentity(of: $0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        }
        let marksBefore = current(marksBefore), marksAfter = current(marksAfter)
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
    /// Called after pages were rewritten wholesale by an undo or redo of a change to the project's pages (a rejoin undone, deleted pages brought back): an editor showing one of them has to start over from the stored text.
    @ObservationIgnored var pagesWereRewritten: (([Page]) -> Void)?

    /// Makes the replacement of `page`'s text that just happened undoable: `previous` is what it replaced (what `PageRecognitionService.recognizeAgain` / `restoreVisionText` returned). `actionName` is the command, as the Edit menu will show it after "Undo".
    @discardableResult
    func registerTextReplacement(of page: Page, replacing previous: PageReading, actionName: String) -> PageTextReplacement {
        let replacement = PageTextReplacement(pageID: page.persistentModelID, previous: previous, actionName: actionName, state: self)
        registerUndo(of: replacement)
        return replacement
    }

    /// Makes the replacement of several pages' text undoable **as one action**: a selection read again, or put back to Apple Vision's text. Each page is its own replacement (the editor showing one of them can take that one back by itself — `toggleFromEditor`); the undo manager is given them as one group.
    ///
    /// Call it once, when the last page is done. A group can't stay open across the waits of a long operation: the undo manager closes the event's group itself at the end of every turn of the run loop.
    @discardableResult
    func registerTextReplacements(_ replaced: [(page: Page, previous: PageReading)], actionName: String) -> [PageTextReplacement] {
        guard !replaced.isEmpty else { return [] }
        var replacements: [PageTextReplacement] = []
        groupingUndo {
            for entry in replaced {
                replacements.append(registerTextReplacement(of: entry.page, replacing: entry.previous, actionName: actionName))
            }
        }
        return replacements
    }

    /// Registers what `body` registers as one undo group. Undoing a group re-registers its members inside the group being undone, so the group stays one action through redo and back.
    private func groupingUndo(_ body: () -> Void) {
        guard let undoManager else {
            body()
            return
        }
        undoManager.beginUndoGrouping()
        body()
        undoManager.endUndoGrouping()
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
        let id = currentIdentity(of: replacement.pageID)
        return selectedDocument?.unwrappedPages.first { $0.persistentModelID == id && !$0.isDeleted }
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
        let chaptersBefore = chapterOpenings()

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
        // Here rather than where a move is made, so that its undo and redo are covered.
        chapterFilterFollows(from: chaptersBefore)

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

    // MARK: - Deleting pages

    /// Deletes the pages a command acts on (`actionPages`).
    func deleteCurrentPage(modelContext: ModelContext) {
        deletePages(actionPages, modelContext: modelContext)
    }

    /// Deletes pages from the project, **as one action that can be undone**: what the pages held is kept (`PageStructureRecord`) and Undo puts them back where they were — until the project is closed, when the undo history goes.
    ///
    /// What every Delete command calls. Refused while the project imports, and for a set that would leave the project without a page.
    func deletePages(_ pages: [Page], modelContext: ModelContext) {
        guard let document = selectedDocument, !isStructureLocked else { return }
        let doomed = pagesOfProject(among: pages, in: document)
        guard !doomed.isEmpty, doomed.count < document.unwrappedPages.count else { return }

        // What is in the editor belongs to the page as it comes back.
        for page in doomed { pageTextWillBeSwapped?(page) }
        var record = PageArchiveService.record(of: doomed, in: document)
        let ids = record.pageIDs
        removePages(doomed, from: document, modelContext: modelContext)
        PageArchiveService.finish(&record, in: document)

        registerStructureChange(
            PageStructureChange(record: record, redo: .delete(ids)),
            actionName: doomed.count == 1 ? String(localized: "Delete Page") : String(localized: "Delete Pages")
        )
    }

    /// Deletes one page **without** registering an undo — for an operation that removes a page as part of something larger and keeps its own record (rejoining separated pages). Commands use `deletePages`.
    func deletePage(_ page: Page, modelContext: ModelContext) {
        guard let document = page.document ?? selectedDocument, !ProjectImportPipeline.shared.isImporting(document) else { return }
        // A page that is no longer one of the project's has been deleted already. Going on would take one more off `totalPages`, drop a live page's cache entry, and move every later page up a number — for nothing.
        let doomed = pagesOfProject(among: [page], in: document)
        guard !doomed.isEmpty else { return }
        removePages(doomed, from: document, modelContext: modelContext)
    }

    /// `pages` without repeats and without any that isn't one of the project's (deleted already), in page order.
    private func pagesOfProject(among pages: [Page], in document: Document) -> [Page] {
        let wanted = Set(pages.map(\.persistentModelID))
        return document.unwrappedPages
            .filter { wanted.contains($0.persistentModelID) }
            .sorted { $0.pageNumber < $1.pageNumber }
    }

    /// Removes `doomed` (pages of `document`, in page order) from the project: hands on what must outlive them, renumbers the pages that stay, syncs the export cache, deletes the models, and refreshes navigation. When the page on screen is among them, navigation moves to the page that took its place (or the new last page).
    ///
    /// **The single owner of page deletion**, and one pass however many pages go: the cache is written once and the pages are renumbered once. (Deleting a selection page by page rewrote the whole cache and every later page's number for each of them.)
    private func removePages(_ doomed: [Page], from document: Document, modelContext: ModelContext) {
        let doomedIDs = Set(doomed.map(\.persistentModelID))
        let ordered = document.sortedPages
        let chaptersBefore = chapterOpenings()
        let survivors = ordered.filter { !doomedIDs.contains($0.persistentModelID) }

        // The page navigation points at, by identity. Navigation goes by number, and deleting an *earlier* page moves every later page up one: without this the viewer silently switched to the next page.
        let currentID = trackedPageID
        let currentIsDoomed = currentID.map(doomedIDs.contains) ?? false
        // Where the viewer goes when its page is deleted: the page that takes its place, or the last one. From the pages that are here — `totalPages` runs ahead of them while a project is still arriving from iCloud.
        var successorOfCurrent: Page?
        if currentIsDoomed, let index = ordered.firstIndex(where: { $0.persistentModelID == currentID }) {
            successorOfCurrent = ordered[index...].first { !doomedIDs.contains($0.persistentModelID) } ?? survivors.last
        }

        // What outlives a page goes to the page after it — one page at a time, front to back, so that a run of deleted pages passes it along to the first page that stays.
        var plan = document.printedNumbering
        var planChanged = false
        for (index, page) in ordered.enumerated() where doomedIDs.contains(page.persistentModelID) {
            let next = index + 1 < ordered.count ? ordered[index + 1] : nil

            // A printed-numbering range that starts on this page moves to the page taking its place.
            if let deleted = page.uuid, let current = plan,
               current.ranges.contains(where: { $0.startPageID == deleted }) || current.unnumberedPageIDs.contains(deleted) {
                plan = current.reanchoring(deleted: deleted, to: next?.uuid)
                planChanged = true
            }

            // A chapter outlives its first page: the mark moves to the page taking its place, unless that page opens a chapter of its own.
            if let title = page.sectionTitle, let next, next.sectionTitle == nil {
                next.sectionTitle = title
                next.sectionTitleIsAutomatic = page.sectionTitleIsAutomatic
                if collapsedChapters.remove(page.persistentModelID) != nil {
                    collapsedChapters.insert(next.persistentModelID)
                }
            }
        }
        if planChanged {
            document.printedNumbering = plan.flatMap { $0.ranges.isEmpty ? nil : $0 }
        }

        // Separated pages: a scan goes when every page showing it does.
        var orphanedScans: [SharedScan] = []
        var seenScans = Set<PersistentIdentifier>()
        for page in doomed {
            guard let scan = page.sharedScan, seenScans.insert(scan.persistentModelID).inserted else { continue }
            if scan.unwrappedPages.allSatisfy({ doomedIDs.contains($0.persistentModelID) }) {
                orphanedScans.append(scan)
            }
        }

        // What the project's storage figure loses: these pages, a scan nothing else shows, and their cache entries. Counted here, from these pages alone — recounting the project reads every page's image.
        var freedBytes = doomed.reduce(Int64(0)) { $0 + $1.storageBytes }
        freedBytes += orphanedScans.reduce(Int64(0)) { $0 + Int64($1.imageData?.count ?? 0) }
        let cacheBytesBefore = Int64(document.textExportCache?.count ?? 0)
        TextExportCacheService.removeEntries(pageNumbers: Set(doomed.map(\.pageNumber)), from: document)
        freedBytes += cacheBytesBefore - Int64(document.textExportCache?.count ?? 0)

        // The pages that stay close up.
        for (index, page) in survivors.enumerated() where page.pageNumber != index + 1 {
            page.pageNumber = index + 1
        }

        document.pages?.removeAll { doomedIDs.contains($0.persistentModelID) }
        document.totalPages -= doomed.count
        for page in doomed {
            page.sharedScan?.pages?.removeAll { $0.persistentModelID == page.persistentModelID }
        }
        for scan in orphanedScans {
            document.sharedScans?.removeAll { $0.persistentModelID == scan.persistentModelID }
            modelContext.delete(scan)
        }
        for page in doomed {
            modelContext.delete(page)
        }
        document.adjustStorageSize(by: -freedBytes)

        // A chapter whose first page went is still the chapter the lists are filtered to.
        chapterFilterFollows(from: chaptersBefore)

        // Refresh navigation state
        refreshPageOrder()

        guard currentIsDoomed else {
            // Selection follows the page, not the slot.
            reselectPage(withID: currentID)
            return
        }
        if let successorOfCurrent {
            goToPage(pageNumber: successorOfCurrent.pageNumber)
        } else {
            selectedPageNumber = nil
            trackedPageID = nil
        }
    }

    // MARK: - Changes to the project's pages (undo)

    // Deleting pages and rejoining separated pages remove `Page` models. What they removed is kept as values (`PageStructureRecord`, see `PageArchive.swift`); Undo builds the pages again from it, and Redo performs the operation again — which makes a new record for the next Undo. Pages are named by `Page.uuid` throughout: a page that was made again has a new `PersistentIdentifier`.

    /// Makes a change to the project's pages undoable.
    func registerStructureChange(_ change: PageStructureChange, actionName: String) {
        undoManager?.registerUndo(withTarget: self) { state in
            MainActor.assumeIsolated {
                state.undoStructureChange(change, actionName: actionName)
            }
        }
        undoManager?.setActionName(actionName)
    }

    /// Several such changes as one action to undo — a selection of separated pages rejoined.
    func registerStructureChanges(_ changes: [PageStructureChange], actionName: String) {
        guard !changes.isEmpty else { return }
        groupingUndo {
            for change in changes {
                registerStructureChange(change, actionName: actionName)
            }
        }
    }

    private func undoStructureChange(_ change: PageStructureChange, actionName: String) {
        // Not into an import: it owns the page structure while it runs. (The action is used up, as an undo of a reorder is.)
        guard let document = selectedDocument, let context = document.modelContext, !isStructureLocked else { return }
        let onScreen = trackedPageID

        // A rejoin being undone: the joined page as it is now — with whatever was typed on it since — is what Redo should bring back, as long as the halves aren't worked on in between.
        var redo = change.redo
        if case .rejoin(let pageID, let thumbnailData, _) = redo,
           let joined = document.unwrappedPages.first(where: { $0.uuid == pageID }) {
            pageTextWillBeSwapped?(joined)
            let halves = Dictionary(change.record.pages.map { ($0.uuid, $0.lastModified) }, uniquingKeysWith: { first, _ in first })
            redo = .rejoin(page: pageID, thumbnailData: thumbnailData, joined: PageStructureChange.JoinedPage(reading: PageReading(joined), halves: halves))
        }

        let chaptersBefore = chapterOpenings()
        let outcome = PageArchiveService.restore(change.record, in: document, context: context)
        remadePages.merge(outcome.identityChanges) { _, new in new }
        // The pages that are back take their chapter marks back from the pages that had been handed them.
        chapterFilterFollows(from: chaptersBefore)
        refreshPageOrder()
        reselectPage(withID: onScreen)
        if !outcome.rewritten.isEmpty { pagesWereRewritten?(outcome.rewritten) }

        undoManager?.registerUndo(withTarget: self) { state in
            MainActor.assumeIsolated {
                state.redoStructureChange(redo, actionName: actionName)
            }
        }
        undoManager?.setActionName(actionName)
    }

    private func redoStructureChange(_ redo: PageStructureChange.Redo, actionName: String) {
        guard let document = selectedDocument, let context = document.modelContext, !isStructureLocked else { return }
        switch redo {
        case .delete(let ids):
            let wanted = Set(ids)
            // Registers its own undo, with a record of the pages as they are now.
            deletePages(document.unwrappedPages.filter { $0.uuid.map(wanted.contains) ?? false }, modelContext: context)
        case .rejoin(let pageID, let thumbnailData, let joined):
            guard let page = document.unwrappedPages.first(where: { $0.uuid == pageID }), page.isSeparated else { return }
            let halves = [page] + page.facingPages
            for half in halves { pageTextWillBeSwapped?(half) }
            // Whether the halves are as the undo left them. If they were edited since, the rejoin joins them as they are now; otherwise the joined page comes back exactly as it was.
            let halvesAreUntouched = joined.map { joined in
                halves.allSatisfy { half in half.uuid.flatMap { joined.halves[$0] } == half.lastModified }
            } ?? false
            guard let rejoined = try? PageSeparationService.rejoin(page, thumbnailData: thumbnailData, navigationState: self, context: context) else { return }
            if let joined, halvesAreUntouched {
                PageRecognitionService.restore(joined.reading, to: rejoined.survivor)
            }
            pagesWereRewritten?([rejoined.survivor])
            registerStructureChange(rejoined.change, actionName: actionName)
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
        // A selected page that is gone is no longer selected.
        if !selection.isEmpty {
            selection.prune(to: Set(document.unwrappedPages.map(\.persistentModelID)))
            if !selection.isSelecting, selection.count < 2 { selection.clear() }
        }
        pageOrderVersion += 1
    }
}

// MARK: - Page flags

/// A page's on/off states that a command can set on several pages at once (`NavigationState.setFlag`).
nonisolated enum PageFlag: Sendable {
    /// The review mark.
    case reviewed
    /// The two display adjustments of the Adjust menu.
    case increaseContrast
    case increaseBlackPoint

    func value(of page: Page) -> Bool {
        switch self {
        case .reviewed: page.isDone
        case .increaseContrast: page.increaseContrast
        case .increaseBlackPoint: page.increaseBlackPoint
        }
    }

    func set(_ isOn: Bool, on page: Page) {
        switch self {
        case .reviewed: page.isDone = isOn
        case .increaseContrast: page.increaseContrast = isOn
        case .increaseBlackPoint: page.increaseBlackPoint = isOn
        }
    }

    /// The command's name for Undo and Redo. The adjustments are toggles of one command each; the review mark is two commands.
    func actionName(turningOn isOn: Bool) -> String {
        switch self {
        case .reviewed: isOn ? String(localized: "Mark as Reviewed") : String(localized: "Mark as Not Reviewed")
        case .increaseContrast: String(localized: "Increase Contrast")
        case .increaseBlackPoint: String(localized: "Increase Black Point")
        }
    }
}

// MARK: - Changes to the project's pages

/// A change that removed pages from the project, as something undo and redo can go back and forth over (`NavigationState.registerStructureChange`): what Undo restores, and what Redo does again.
nonisolated struct PageStructureChange: Sendable {
    /// What performing the change again means. Pages by `Page.uuid`.
    enum Redo: Sendable {
        case delete([UUID])
        /// Rejoin the scan that the page with this identity shows part of. The whole scan's thumbnail is kept from the first time, so that doing it again needs no wait; `joined` is the joined page as it was when the rejoin was undone.
        case rejoin(page: UUID, thumbnailData: Data?, joined: JoinedPage?)
    }

    /// A rejoined page's text as it stood when its rejoin was undone, and the halves' dates as that undo left them — so that Redo can tell whether the halves were worked on since.
    struct JoinedPage: Sendable {
        var reading: PageReading
        var halves: [UUID: Date]
    }

    var record: PageStructureRecord
    var redo: Redo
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
