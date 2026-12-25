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

    /// What is typed in the page lists' search field. **The only copy**, like the status filter: the fields of both lists are bound to it, so a search that still decides where Previous and Next go is there to be seen and ended whenever a list is on screen. (Each list used to have its own. The iPhone's page grid came up with an empty field while its last search went on limiting navigation.)
    ///
    /// The lists can be out of sight: the iPhone's Pages button and the subtitle of the Mac's window say that something is filtered, and View ▸ Clear Filters ends it.
    var activeSearchText: String = ""

    /// Edit ▸ Search was chosen, and the search field of the page list hasn't got the insertion point yet. Set after the list was asked to come on screen; its field withdraws it (`SearchFieldRequest`).
    var isSearchFieldRequested = false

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

    /// Whether the store is syncing with iCloud (`AppModelContainer.isSyncing`), and whether it is or was a copy of what is there (`AppModelContainer.hasBeenMirrored`). Tests pass their own answers.
    @ObservationIgnored let isSyncing: Bool
    @ObservationIgnored private let hasBeenMirrored: Bool

    init(settings: NavigationSettings = .shared, isSyncing: Bool = AppModelContainer.isSyncing, hasBeenMirrored: Bool = AppModelContainer.hasBeenMirrored) {
        self.navigationSettings = settings
        self.isSyncing = isSyncing
        self.hasBeenMirrored = isSyncing || hasBeenMirrored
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

    /// No page is on screen then, so a selection made with ⌘ or ⇧ ends as it does when going to another page: it would be what commands act on, with nothing to show for it.
    func showImportStatus() {
        endSelectionForNavigation()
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

    // MARK: Pages that are still on their way

    /// The user is being asked whether to change a project's pages although some of them haven't arrived from iCloud. `ReviewView` and the iPhone's page grid show the question (`incompleteProjectQuestion(for:isActive:)`).
    ///
    /// ⚠️ What it holds can hold the review view. It goes with the answer, and with the project (`forgetUndo`).
    private(set) var incompleteProjectQuestion: IncompleteProjectQuestion?

    /// The user has said that the pages may be changed all the same. For as long as the project is open: with pages missing for good, every change would ask again.
    @ObservationIgnored private(set) var changesIncompleteProject = false

    /// **Asked before anything that gives pages new numbers or removes a scan**: moving, deleting, separating, rejoining and adding pages, and the undo of each. A project comes down from iCloud in pieces. Numbering the pages that are here 1, 2, 3… sends those numbers to every device, and the pages still on their way then arrive with the same ones: the order is lost for good. A scan is deleted when no page that is here shows it, and the other half arrives without a picture.
    ///
    /// Also with sync turned off since: the pages are still in iCloud, and what is changed here meanwhile goes there when it is turned on again.
    ///
    /// Pages can also be missing for good, which can't be told from here (the check at launch waits a week before it believes that). So this is a question, and `again` is what happens if the answer is to go on. It runs a query and is for the moment a command is carried out; what only draws a menu asks `isStructureLocked`.
    /// - Returns: `false` when an import has the pages, or the user is being asked.
    func mayChangePages(orElse again: @escaping (NavigationState) -> Void) -> Bool {
        guard let document = selectedDocument, document.isLive, !isStructureLocked else { return false }
        guard hasBeenMirrored, !changesIncompleteProject else { return true }
        document.refetch()
        guard document.isAwaitingCloudData else { return true }
        incompleteProjectQuestion = IncompleteProjectQuestion(proceed: again)
        return false
    }

    /// The question has been answered, or its alert is gone.
    func dismissIncompleteProjectQuestion() {
        incompleteProjectQuestion = nil
    }

    /// The answer was to go on. Given the question, because its alert may be dismissed before the button's action runs.
    func changePagesAnyway(_ question: IncompleteProjectQuestion) {
        incompleteProjectQuestion = nil
        changesIncompleteProject = true
        question.proceed(self)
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

    /// Ends the search and both filters: the lists show every page again.
    func clearFilters() {
        activeStatusFilter = .all
        activeSearchText = ""
        clearChapterFilter()
    }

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
        page.refetch()
        guard !trimmed.isEmpty, page.sectionTitle != trimmed else { return }
        // A chapter marked inside one the lists are filtered to is shown as well: its pages were on screen a moment ago, and the header its title is typed in has to be.
        if !chapterFilter.isEmpty, page.sectionTitle?.isEmpty != false,
           let pages = (page.document ?? selectedDocument)?.sortedPages,
           let section = ChapterSections.sections(for: pages).first(where: { $0.pages.contains { $0 === page } }),
           chapterFilter.contains(section.filterKey) {
            chapterFilter.insert(.chapter(page.persistentModelID))
        }
        page.chapterMark = ChapterMark(title: trimmed, isAutomatic: false)
        page.document?.lastModified = Date()
    }

    /// Unfolds the chapter holding the current page, so the selection is never hidden inside a collapsed section. The lists call this when the current page changes.
    func revealCurrentPage() {
        guard !collapsedChapters.isEmpty, let document = selectedDocument, let current = currentPageNumber else { return }
        let pages = document.sortedPages
        guard let section = ChapterSections.sections(for: pages).last(where: { ($0.pages.first?.pageNumber ?? .max) <= current }) else { return }
        // Written only when there is something to unfold: the lists are told of every assignment, and would run twice for each page turned while another chapter is folded.
        if collapsedChapters.contains(section.id) { collapsedChapters.remove(section.id) }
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
            .inPageOrder()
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
            // The page on screen is what was "selected" until now: it is the first page of the selection. Not when the list doesn't show it (its chapter folded, a filter): it would be selected and acted on unseen.
            if selection.isEmpty, let current = currentPage?.persistentModelID, listedPageIDs.contains(current) { selection.insert(current) }
            selection.toggle(id)
            settleSelection(preferring: page)
        } else {
            goToPage(pageNumber: page.pageNumber)
            selection.setAnchor(id)
        }
    }

    /// The pages the page list shows, top to bottom: those matching the filter and the search, without the pages of folded chapters. What Select All selects and what a ⇧-click's range runs through — never a page that can't be seen.
    var listedPageIDs: [PersistentIdentifier] {
        selectedDocument.map { listedPageIDs(in: listedSections(of: $0)) } ?? []
    }

    /// The same for a list that has its sections already.
    func listedPageIDs(in sections: [ChapterSection]) -> [PersistentIdentifier] {
        sections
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
        guard !selection.isSelecting else { return }
        let selected = selectedPages
        guard selected.count > 1 else {
            let anchor = selection.anchor
            selection.clear()
            selection.setAnchor(anchor)
            // Compared with what is on screen: while Import Status is, no page is.
            if let only = selected.first, only.pageNumber != currentPageNumber { show(pageNumber: only.pageNumber) }
            return
        }
        let preferred = preferred.flatMap { page in selected.first { $0 === page } }
        guard let current = currentPageNumber else {
            if let target = preferred ?? selected.first { show(pageNumber: target.pageNumber) }
            return
        }
        guard !selected.contains(where: { $0.pageNumber == current }) else { return }
        if let target = preferred ?? selected.min(by: { abs($0.pageNumber - current) < abs($1.pageNumber - current) }) {
            show(pageNumber: target.pageNumber)
        }
    }

    /// Forgets selected pages the list no longer shows (deleted, hidden by a filter or a search, or folded away with their chapter): nothing may be acted on that can't be seen to be selected. The lists call this with what they show (`listedPageIDs`) whenever that changes.
    func pruneSelection(toVisible visible: Set<PersistentIdentifier>) {
        guard !selection.isEmpty else { return }
        selection.prune(to: visible)
        settleSelection(preferring: nil)
    }

    // MARK: Going through the list with the arrow keys

    /// Up (`offset` -1) or Down (1) in a page list: shows the previous or the next page **as the list has it**. That is what an arrow means in a list, so it goes in page order in shuffled order too, and only to pages that are listed, whatever Previous and Next are set to (`nextPage`, `previousPage`). Like a click it ends a selection made with ⌘ or ⇧ and is where the next range starts. At either end nothing happens.
    ///
    /// From a page that isn't listed (its chapter folded, a filter) it goes to the nearest listed one on that side. Import Status is above the first page, so from there Down leads to it.
    ///
    /// With `extendingSelection` (⇧) the page at the moving end of the range is the one on screen: it is the page the key is about, and the list scrolls to it. With no page to start a range from, it is an ordinary step.
    /// - Parameter sections: What the list shows, from the list, which has it: working it out looks through the whole project, and a key that is held down asks thirty times a second.
    func stepThroughList(by offset: Int, extendingSelection: Bool = false, in sections: [ChapterSection]? = nil) {
        guard let document = selectedDocument else { return }
        let listed = (sections ?? listedSections(of: document))
            .filter { !$0.isFolded(in: collapsedChapters) }
            .flatMap(\.pages)
        if extendingSelection, extendSelection(by: offset, in: listed) { return }

        let target: Page?
        if let number = currentPage?.pageNumber {
            target = offset > 0 ? listed.first { $0.pageNumber > number } : listed.last { $0.pageNumber < number }
        } else {
            target = offset > 0 ? listed.first : nil
        }
        guard let target else { return }
        goToPage(pageNumber: target.pageNumber)
        if !selection.isSelecting { selection.setAnchor(target.persistentModelID) }
    }

    /// Moves the free end of the selected range by one page, with the rules of a ⇧-click.
    /// - Returns: `false` when no listed page can start a range.
    private func extendSelection(by offset: Int, in listed: [Page]) -> Bool {
        let order = listed.map(\.persistentModelID)
        // With nothing selected the range starts at the page on screen. An anchor can then be left from a page that was just taken out.
        let candidates = selection.isEmpty ? [currentPage?.persistentModelID] : [selection.anchor, currentPage?.persistentModelID]
        guard let start = candidates.compactMap({ $0 }).first(where: { order.contains($0) }), let from = order.firstIndex(of: start) else { return false }

        // The free end is the other end of the range. Pages picked one by one are no range: a new one begins at the anchor, as with a ⇧-click.
        var end = from
        let selected = order.indices.filter { selection.contains(order[$0]) }
        if let first = selected.first, let last = selected.last, last - first == selected.count - 1 {
            if from == first { end = last } else if from == last { end = first }
        }
        guard order.indices.contains(end + offset) else { return true }
        selection.setAnchor(start)
        selection.selectRange(to: order[end + offset], in: order)
        show(pageNumber: listed[end + offset].pageNumber)
        settleSelection(preferring: nil)
        return true
    }

    // MARK: - Current Page

    /// The page on screen. By identity: another window or another device can renumber the pages, and until navigation has caught up (`pagesDidChange`) the number belongs to a different page, which the viewer and the text editor would switch to.
    var currentPage: Page? {
        guard let document = selectedDocument,
              let pn = currentPageNumber else { return nil }
        let pages = document.unwrappedPages
        return pages.first { $0.persistentModelID == trackedPageID } ?? pages.first { $0.pageNumber == pn }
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

    // MARK: - What pages are called

    @ObservationIgnored private let labelBook = PageLabelBook()

    /// `document.pageLabels()`, for the project that is open: worked out once and kept (PageLabelBook.swift). **What the interface shows of an open project asks here.**
    func pageLabels(of document: Document) -> PageLabels {
        labelBook.labels(of: document)
    }

    /// `page.displayLabel`, for a page of the project that is open.
    func displayLabel(of page: Page) -> PageDisplayLabel {
        guard let document = page.document else { return page.displayLabel }
        return pageLabels(of: document)[page.pageNumber]
    }

    /// What the search found in the pages' text. Shared by the page lists and by Previous/Next, which ask several times for every page turned.
    @ObservationIgnored let textSearch = PageTextSearch()

    /// The pages of `document`, the project that is open, that pass the filters and the search, in order. For the page lists and for Previous/Next alike.
    ///
    /// While a chapter's title is being typed, the page that opens the chapter is among them whatever the filters say: the field is in the header above that page. Otherwise Edit Chapter Title did nothing on a page that had just been marked reviewed with only the others showing.
    /// - Parameters:
    ///   - sortedPages: `document.sortedPages`, from a caller that has them.
    ///   - labels: `document.pageLabels()`, likewise.
    func filteredPages(of document: Document, sortedPages: [Page]? = nil, labels: PageLabels? = nil) -> [Page] {
        let pages = sortedPages ?? document.sortedPages
        let filtered = PageFilter.apply(
            to: pages,
            isSorted: true,
            option: activeStatusFilter,
            chapters: chapterFilter,
            searchText: activeSearchText,
            labels: labels ?? pageLabels(of: document),
            textSearch: textSearch
        )
        guard let chapterBeingTitled, filtered.count < pages.count,
              !filtered.contains(where: { $0.persistentModelID == chapterBeingTitled }),
              let opening = pages.first(where: { $0.persistentModelID == chapterBeingTitled }) else { return filtered }
        return (filtered + [opening]).inPageOrder()
    }

    /// What the page lists show of `document`: those pages, in their chapters. (A folded chapter is among them, with its pages; see `listedPageIDs`.) The parameters are those of `filteredPages`.
    func listedSections(of document: Document, sortedPages: [Page]? = nil, labels: PageLabels? = nil) -> [ChapterSection] {
        // Read so that a list is updated when the page order changes.
        _ = pageOrderVersion
        let pages = sortedPages ?? document.sortedPages
        return ChapterSections.sections(for: pages, showing: filteredPages(of: document, sortedPages: pages, labels: labels))
    }

    /// Page numbers that match the current filter, sorted
    private var filteredPageNumbers: [Int] {
        selectedDocument.map { filteredPages(of: $0).map(\.pageNumber) } ?? []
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

    /// Rewrites the visit history in the pages' *current* numbers, by the identities recorded for it, dropping entries whose page is gone. Two visits to one page with only such an entry between them become one. Called from `refreshPageOrder()`, i.e. after anything that can have moved a page number.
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
            if let last = remappedIDs.last, last == pageID {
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
        readPageOrder(of: document)

        // Reset sequential index to first page
        sequentialIndex = 0

        // Reset the shuffled history. It is of pages that were visited, so in sequential order it stays empty: `toggleRandomization` starts it with the page on screen.
        visitHistory = []
        historyIndex = -1

        if isRandomized, !shuffledOrder.isEmpty {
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
        AccessibilityNotification.Announcement(boundaryMessage(for: direction)).post()
    }

    private func boundaryMessage(for direction: NavigationDirection) -> String {
        switch direction {
        case .next: String(localized: "No more matching pages ahead")
        case .previous: String(localized: "No more matching pages behind")
        }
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
            // The page that is up already is not another visit: Previous would then seem to do nothing.
            if visitHistory.indices.contains(historyIndex), visitHistory[historyIndex] == pageNumber {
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
        // The page stays the same, so nothing else says that the order is another one.
        AccessibilityNotification.Announcement(isRandomized ? String(localized: "Shuffled") : String(localized: "Sequential")).post()
    }

    // MARK: - Page State

    // Whatever is changed about a page below, the save writes its whole row, its text included. So each change looks the pages up again first (`Document.refetchWithPages()` says why): rotating a page put back the text another device had just corrected.

    /// Has the context look up `pages`, which are about to be changed, as they are in the store now.
    /// - Returns: those that are still there. Another device can have deleted some of them, and reading what they hold ends the app (ModelLiveness.swift).
    private func lookUpAgain(_ pages: [Page]) -> [Page] {
        guard pages.count > 1, let document = selectedDocument else {
            let there = pages.filter(\.existsInStore)
            for page in there { page.refetch() }
            return there
        }
        let there = Set(document.pagesInStore().map(\.persistentModelID))
        return pages.filter { there.contains($0.persistentModelID) }
    }

    /// Marks `pages` reviewed — or, when every one of them already is, not reviewed. For several pages at once it can be undone; the single page's toggle (⌘D, pressed once per page all through a review) stays out of the undo history.
    ///
    /// Marking the page on screen reviewed then goes to the next page, if the user wants that (`NavigationSettings.advancesAfterReview`). It is `nextPage()`, so the page order and the filters decide which page that is, and at the end it stays where it is. Taking the mark off, marking several pages, and marking in Select mode, where pages are being chosen and not read, stay on the page.
    ///
    /// VoiceOver is told which of the two it was: ⌘D is pressed in the text, away from everything that shows the mark, and pressing it again to be sure would undo it. Not when that goes to the next page. Then the name of that page is announced (`ReviewView`), which says as much, and one announcement cuts the other off.
    func toggleReviewed(_ pages: [Page]) {
        guard !pages.isEmpty else { return }
        // Decided before the pages are looked up again: what the button said, also when another device has marked a page meanwhile.
        let marksReviewed = !pages.allSatisfy(\.isDone)
        let advances = navigationSettings.advancesAfterReview && marksReviewed && !selection.isSelecting
            && pages.count == 1 && pages.first === currentPage
        let marked = setFlag(.reviewed, to: marksReviewed, for: pages, registersUndo: pages.count > 1)
        guard !marked.isEmpty else {
            // The page is gone. That is no reason to stay on it.
            if advances { nextPage() }
            return
        }
        var spoken = [marked.count == 1
            ? (marksReviewed
                ? String(localized: "Reviewed", comment: "Accessibility value for reviewed page")
                : String(localized: "Not reviewed", comment: "Accessibility value for unreviewed page"))
            : String(localized: marksReviewed ? PageFilterOption.done.label : PageFilterOption.notDone.label)]
        if advances {
            // After the mark: a "Not Reviewed" filter and shuffled order both look for pages without it.
            if hasNext {
                nextPage()
                return
            }
            // `nextPage` would only say this, over the mark.
            if isFilteredNavigationActive { spoken.append(boundaryMessage(for: .next)) }
        }
        AccessibilityNotification.Announcement(spoken.formatted(.list(type: .and, width: .narrow))).post()
    }

    /// Turns the pictures of `pages` by `degrees` clockwise (`Page.rotateDisplay`, which takes the capture rectangles along) and registers the opposite turn with `undoManager`, as one action, so ⌘Z/⇧⌘Z turn them back and forth. Undo finds the pages by identity at fire time and leaves out those deleted since.
    func rotatePages(_ pages: [Page], by degrees: Int) {
        guard !pages.isEmpty else { return }
        let actionName = degrees % 360 == 90
            ? String(localized: "Rotate Clockwise")
            : String(localized: "Rotate Counterclockwise")
        rotate(pages, by: degrees, actionName: actionName)
        AccessibilityNotification.Announcement(actionName).post()
    }

    /// `actionName` is the command the user chose, kept through undo and redo — undoing a clockwise turn is "Redo Rotate Clockwise", not "Redo Rotate Counterclockwise".
    private func rotate(_ pages: [Page], by degrees: Int, actionName: String) {
        let pages = lookUpAgain(pages)
        guard !pages.isEmpty else { return }
        for page in pages {
            page.rotateDisplay(by: degrees)
        }

        let pageIDs = pages.map(\.persistentModelID)
        let inverse = (360 - degrees % 360) % 360
        undoManager?.registerUndo(withTarget: self) { state in
            // The pages that are still there; one deleted since is simply left out.
            let pages = state.pages(withIDs: pageIDs)
            guard !pages.isEmpty else { return }
            state.rotate(pages, by: inverse, actionName: actionName)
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
    /// - Returns: the pages that have it now. Not one that another device has deleted.
    @discardableResult
    func setFlag(_ flag: PageFlag, to isOn: Bool, for pages: [Page], registersUndo: Bool = true) -> [Page] {
        let pages = lookUpAgain(pages)
        var previous: [PersistentIdentifier: Bool] = [:]
        for page in pages where flag.value(of: page) != isOn {
            previous[page.persistentModelID] = !isOn
            flag.set(isOn, on: page)
        }
        if !previous.isEmpty, registersUndo {
            registerFlagUndo(flag, restoring: previous, actionName: flag.actionName(turningOn: isOn))
        }
        return pages
    }

    private func registerFlagUndo(_ flag: PageFlag, restoring values: [PersistentIdentifier: Bool], actionName: String) {
        undoManager?.registerUndo(withTarget: self) { state in
            var replaced: [PersistentIdentifier: Bool] = [:]
            let values = Dictionary(values.map { (state.currentIdentity(of: $0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
            for page in state.lookUpAgain(state.pages(withIDs: Array(values.keys))) {
                guard let value = values[page.persistentModelID], flag.value(of: page) != value else { continue }
                replaced[page.persistentModelID] = !value
                flag.set(value, on: page)
            }
            if !replaced.isEmpty { state.registerFlagUndo(flag, restoring: replaced, actionName: actionName) }
        }
        undoManager?.setActionName(actionName)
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
        return ChapterSections.canStep(pages.map(\.persistentModelID), by: offset, in: sections)
    }

    /// Moves each of `pages` one visual slot up or down, together and as one action to undo — a selection moves the way it does in any list (see `ChapterSections.applyingStep(of:by:in:)`).
    func movePages(_ pages: [Page], by offset: Int) {
        guard let document = selectedDocument, !pages.isEmpty, mayChangePages(orElse: { $0.movePages(pages, by: offset) }) else { return }
        document.refetchWithPages()
        let sections = ChapterSections.sections(for: document.sortedPages)
        guard let arrangement = ChapterSections.applyingStep(of: pages.map(\.persistentModelID), by: offset, in: sections) else { return }
        let actionName: String = switch (offset < 0, pages.count == 1) {
        case (true, true): String(localized: "Move Page Up")
        case (false, true): String(localized: "Move Page Down")
        case (true, false): String(localized: "Move Pages Up")
        case (false, false): String(localized: "Move Pages Down")
        }
        let numberBefore = pages.count == 1 ? document.unwrappedPages.first { $0.persistentModelID == pages[0].persistentModelID }?.pageNumber : nil
        apply(arrangement, actionName: actionName)
        // A page moved into a folded chapter shouldn't vanish.
        let moved = Set(pages.map(\.persistentModelID))
        for landed in ChapterSections.sections(for: document.sortedPages) where landed.pages.contains(where: { moved.contains($0.persistentModelID) }) {
            collapsedChapters.remove(landed.id)
        }
        // The project's own: one of `pages` can have been deleted elsewhere.
        announceMove(of: document.unwrappedPages.filter { moved.contains($0.persistentModelID) }, by: offset, numberBefore: numberBefore)
    }

    /// Tells VoiceOver where a page has gone: the command is chosen in the text or in a menu, and the page moves in a list somewhere else. Said here and not by the command, because the move may have had to wait for an answer (`mayChangePages`). Undo says nothing.
    ///
    /// By its place in the project, which is what has changed. The number printed on it may be the same as before. Over a chapter's header a page keeps its place, too: then the chapter it is in now is said as well.
    private func announceMove(of pages: [Page], by offset: Int, numberBefore: Int?) {
        guard let first = pages.first else { return }
        var message: String
        if pages.count == 1 {
            let label = first.displayLabel
            if case .plain = label { message = label.full } else { message = label.importOrder }
            if first.pageNumber == numberBefore, let document = selectedDocument,
               let section = ChapterSections.sections(for: document.sortedPages).first(where: { $0.pages.contains { $0 === first } }) {
                let chapter = section.title ?? String(localized: "Before First Chapter", comment: "Chapter filter: the pages in front of the project's first chapter")
                message = [message, chapter].formatted(.list(type: .and, width: .narrow))
            }
        } else {
            message = offset < 0
                ? String(localized: "\(pages.count) pages moved up", comment: "VoiceOver announcement after Move Pages Up; the count is two or more")
                : String(localized: "\(pages.count) pages moved down", comment: "VoiceOver announcement after Move Pages Down; the count is two or more")
        }
        AccessibilityNotification.Announcement(message).post()
    }

    /// Applies a drag reorder from a `reorderContainer` (thumbnail sidebar / page grid): the dragged pages move into the chapter section `chapterID` (the reorder collection the drop landed in), in front of the page with `targetID` (nil = to that section's end).
    func applyReorder(of pageIDs: [PersistentIdentifier], toChapter chapterID: PersistentIdentifier? = nil, before targetID: PersistentIdentifier?) {
        guard let document = selectedDocument, !pageIDs.isEmpty,
              mayChangePages(orElse: { $0.applyReorder(of: pageIDs, toChapter: chapterID, before: targetID) }) else { return }
        document.refetchWithPages()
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
        guard mayUndoPageChange(actionName: actionName, putBack: {
            $0.registerPageOrder(orderedIDs, marksBefore: marksBefore, marksAfter: marksAfter, actionName: actionName)
        }) else { return }
        document.refetchWithPages()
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
    ///
    /// It lets go of the manager, too. Work that is still running when the project closes (pages being read again, say) ends a moment later and registers what it has done; that would be in the manager after everything else was taken out. Whoever goes on with this state sets `undoManager` again.
    func forgetUndo() {
        undoManager?.removeAllActions(withTarget: self)
        for replacement in textReplacements {
            undoManager?.removeAllActions(withTarget: replacement)
        }
        textReplacements.removeAll()
        for batch in textReplacementBatches {
            undoManager?.removeAllActions(withTarget: batch)
        }
        textReplacementBatches.removeAll()
        for change in cleanups {
            undoManager?.removeAllActions(withTarget: change)
        }
        cleanups.removeAll()
        for step in structureSteps {
            undoManager?.removeAllActions(withTarget: step)
        }
        structureSteps.removeAll()
        incompleteProjectQuestion = nil
        undoManager = nil
    }

    /// Smart Separate has split the page with this identity, which can't be undone. What was registered before and would write to the page as a whole goes: a replaced text (it is the text of both halves, and would land on the first), and the undo of a rejoin or the redo of a deletion that has the page in it (the halves of before would come back beside the ones of now). Everything else stays. A deleted page is only in the undo history, and an undone deletion finds its place between separated pages.
    func forgetUndo(aboutSeparatedPage id: PersistentIdentifier) {
        for replacement in textReplacements where currentIdentity(of: replacement.pageID) == id {
            undoManager?.removeAllActions(withTarget: replacement)
            leaveBatch(replacement)
        }
        textReplacements.removeAll { currentIdentity(of: $0.pageID) == id }

        guard let uuid = selectedDocument?.unwrappedPages.first(where: { $0.persistentModelID == id })?.uuid else { return }
        for step in structureSteps where step.pages.contains(uuid) {
            undoManager?.removeAllActions(withTarget: step)
        }
        structureSteps.removeAll { $0.pages.contains(uuid) }
    }

    // MARK: Undo that has to wait

    /// Whether an undo or redo of a change to the project's pages may go ahead. If not, the user is told why (or asked), and the action goes back where it was.
    private func mayUndoPageChange(actionName: String, putBack register: @escaping (NavigationState) -> Void) -> Bool {
        let isUndoing = refusedAnUndo ?? undoManager?.isUndoing ?? true
        // By the time the question is answered the action is back in its place.
        guard !mayChangePages(orElse: { state in
            if isUndoing { state.undoManager?.undo() } else { state.undoManager?.redo() }
        }) else { return true }
        if isStructureLocked { structureChangeFailed?(PageSeparationError.projectImporting.localizedDescription) }
        putBack(actionName: actionName, register)
        return false
    }

    /// An undo or redo that can't be carried out now, called while the manager is performing it: puts the action back on the stack it was taken from. It is used up otherwise, and with it the only copy of a deleted page.
    ///
    /// What is registered now lands on the *other* stack. So that is where a placeholder goes, and a moment later the manager is told to go the other way again: performing the placeholder, it registers `register` where it came from. That way the actions keep their order, several of one group stay one, and the other stack isn't emptied (which registering outside an undo does).
    ///
    /// Going the other way also takes back what the rest of the group had already done, and that can be refused in turn: one rejoin was undone, the disk was too full to undo the next, and is too full to rejoin the first again. **Such an action only leaves its placeholder**, or undo and redo would alternate by themselves until there is room. The whole group is on its stack again even so, and choosing the command once more carries out what is left of it.
    private func putBack(actionName: String, _ register: @escaping (NavigationState) -> Void) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { register($0) }
        undoManager.setActionName(actionName)
        // Once for a whole group.
        guard refusedAnUndo == nil else { return }
        let wasUndoing = undoManager.isUndoing
        refusedAnUndo = wasUndoing
        Task { [weak self] in
            guard let self else { return }
            // Only after the step: what is refused during it must not start another.
            defer { refusedAnUndo = nil }
            if wasUndoing { self.undoManager?.redo() } else { self.undoManager?.undo() }
        }
    }

    /// Set while refused actions are being put back, until the step the other way is over: whether the user had chosen Undo (`true`) or Redo.
    @ObservationIgnored private var refusedAnUndo: Bool?

    // MARK: - Replaced page text (undo)

    // Recognize Text Again and Restore Apple Vision Text replace a page's text wholesale, without asking first; this is what lets the user take that back. The replacement is an action of the *window's* undo manager, like a rotation or a reorder — it can be any page's, not only the one in the editor — and undo and redo swap the page between the two readings (`PageRecognitionService.restore`, which returns what it replaced).
    //
    // On the Mac ⌘Z goes to the text editor's own undo manager while the editor has focus, and on iOS to the text view's while the keyboard is up; either would find nothing there. So the editor that shows the new text is also given the replacement as the first entry of its history (`PageTextController.historyOrigin`, set by `ReviewView`), which ends up here through `toggleFromEditor`.

    /// The replacements registered with the undo manager. Kept here because the manager holds its targets unowned.
    @ObservationIgnored private var textReplacements: [PageTextReplacement] = []
    /// The groups of replacements registered with it, for the same reason.
    @ObservationIgnored private var textReplacementBatches: [PageTextReplacementBatch] = []

    /// Called before a page's text is swapped by an undo or redo: the editor showing that page saves what it holds, so it is part of what the swap keeps for the way back.
    @ObservationIgnored var pageTextWillBeSwapped: ((Page) -> Void)?
    /// Called after: the editor showing that page has to start over from the stored text.
    @ObservationIgnored var pageTextWasSwapped: ((Page, PageTextReplacement) -> Void)?
    /// Called after pages were rewritten wholesale by an undo or redo of a change to the project's pages (a rejoin undone, deleted pages brought back): an editor showing one of them has to start over from the stored text.
    @ObservationIgnored var pagesWereRewritten: (([Page]) -> Void)?
    /// Called when an undo or redo of a change to the project's pages couldn't be carried out, with the reason to show.
    @ObservationIgnored var structureChangeFailed: ((String) -> Void)?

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
        // Not for a single one: there is nothing to do once for all of them.
        let batch = replaced.count > 1 && undoManager != nil ? PageTextReplacementBatch(actionName: actionName) : nil
        groupingUndo {
            // On either side of them, because undo goes through a group backwards and redo forwards.
            if let batch {
                textReplacementBatches.append(batch)
                registerEdge(of: batch)
            }
            for entry in replaced {
                replacements.append(registerTextReplacement(of: entry.page, replacing: entry.previous, actionName: actionName))
            }
            if let batch {
                batch.members = replacements
                registerEdge(of: batch)
            }
        }
        return replacements
    }

    /// While a group of replacements is undone or done again: the pages swapped so far, with their entries for the export cache. Writing one page into the cache decodes and encodes the text of the whole project, which for a few hundred pages took seconds, so it is done once, at the group's other edge.
    @ObservationIgnored private var swappedInBatch: [PersistentIdentifier: PageCacheEntry]?

    /// Registers the beginning or end of a group of replacements: the first one that is reached begins it, the other one ends it.
    private func registerEdge(of batch: PageTextReplacementBatch) {
        undoManager?.registerUndo(withTarget: batch) { [weak self] batch in
            guard let self else { return }
            if let swapped = swappedInBatch {
                swappedInBatch = nil
                finishBatch(swapped)
            } else {
                swappedInBatch = [:]
            }
            registerEdge(of: batch)
        }
        undoManager?.setActionName(batch.actionName)
    }

    /// Takes a replacement out of the group it was registered in, if it was. The last one takes the group's edges along: alone they would be an Undo that does nothing, in front of what the user did before.
    private func leaveBatch(_ replacement: PageTextReplacement) {
        guard let index = textReplacementBatches.firstIndex(where: { $0.members.contains { $0 === replacement } }) else { return }
        let batch = textReplacementBatches[index]
        batch.members.removeAll { $0 === replacement }
        guard batch.members.isEmpty else { return }
        undoManager?.removeAllActions(withTarget: batch)
        textReplacementBatches.remove(at: index)
    }

    /// Ends a run through several pages whose text was replaced with `isPartOfBatch`: brings the export cache up to date with all of them in one write, and saves.
    /// - Parameter entries: the pages' new entries, made when each was written. One that was edited since then is read again.
    func finishBatch(_ entries: [PersistentIdentifier: PageCacheEntry]) {
        guard !entries.isEmpty, let document = selectedDocument, document.existsInStore else { return }
        // While a project is importing its cache is the import's to write, when it ends.
        if !ProjectImportPipeline.shared.isImporting(document) {
            // The pages without an entry are read from the store, and reading them all took a while.
            document.refetchWithPages()
            TextExportCacheService.reconcile(document, known: entries)
        }
        document.modelContext?.saveOrReport()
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
            replacement.state?.swapFromUndoManager(replacement)
        }
        undoManager.setActionName(replacement.actionName)
    }

    /// Undo or redo, chosen with the window in focus.
    private func swapFromUndoManager(_ replacement: PageTextReplacement) {
        // A page deleted since: nothing to do, as for a rotation.
        guard let page = page(of: replacement) else { return }
        pageTextWillBeSwapped?(page)
        swap(replacement, on: page, isPartOfBatch: swappedInBatch != nil)
        if swappedInBatch != nil { swappedInBatch?[page.persistentModelID] = PageCacheEntry(from: page) }
        registerUndo(of: replacement)
        pageTextWasSwapped?(page, replacement)
    }

    /// Undo or redo, chosen in the text editor that shows the page (see `PageTextController.historyOrigin`). The editor saves before calling and reloads afterwards itself, keeping its history.
    ///
    /// The window's undo manager is kept honest rather than in step: its own entry for the replacement is taken out — it would otherwise offer to undo what has just been undone — and put back, as something to undo, when the replacement is in effect again. One of several pages that were replaced together leaves their group this way and is an action of its own from then on.
    /// - Returns: `false` when the page is gone and nothing was done.
    func toggleFromEditor(_ replacement: PageTextReplacement) -> Bool {
        guard let page = page(of: replacement) else { return false }
        swap(replacement, on: page)
        undoManager?.removeAllActions(withTarget: replacement)
        leaveBatch(replacement)
        if replacement.isInEffect { registerUndo(of: replacement) }
        return true
    }

    private func swap(_ replacement: PageTextReplacement, on page: Page, isPartOfBatch: Bool = false) {
        replacement.other = PageRecognitionService.restore(replacement.other, to: page, isPartOfBatch: isPartOfBatch)
        replacement.isInEffect.toggle()
    }

    private func page(of replacement: PageTextReplacement) -> Page? {
        let id = currentIdentity(of: replacement.pageID)
        // Asked of the store: what is replaced is read from the page as a whole.
        return selectedDocument?.unwrappedPages.first { $0.persistentModelID == id && $0.existsInStore }
    }

    // MARK: - Smart Cleanup of several pages (undo)

    // Works like a replaced page text, above, except that all the pages of a cleanup are one action (`SmartCleanupChange` says why). The editor that shows one of them has it as the first entry of its history, and undoing it there undoes all of it, too.

    /// The cleanups registered with the undo manager, which holds its targets unowned.
    @ObservationIgnored private var cleanups: [SmartCleanupChange] = []

    /// Called after a cleanup was undone or done again, with the pages that were rewritten: an editor showing one of them has to start over from the stored text — unless it was chosen in that editor (`fromEditor`), which sees to it itself.
    @ObservationIgnored var cleanupWasToggled: ((_ change: SmartCleanupChange, _ pages: [Page], _ fromEditor: Bool) -> Void)?

    /// Makes a cleanup that just happened undoable (what `SmartCleanupModel.apply` returned).
    func registerCleanup(_ change: SmartCleanupChange) {
        guard let undoManager else { return }
        if !cleanups.contains(where: { $0 === change }) { cleanups.append(change) }
        undoManager.registerUndo(withTarget: change) { [weak self] change in
            self?.toggleFromUndoManager(change)
        }
        undoManager.setActionName(change.actionName)
    }

    /// Undo or redo, chosen with the window in focus.
    private func toggleFromUndoManager(_ change: SmartCleanupChange) {
        guard let document = selectedDocument else { return }
        // What is in the editor and not saved yet counts as an edit made since.
        if let currentPage { pageTextWillBeSwapped?(currentPage) }
        let pages = change.toggle(undoing: change.isInEffect, in: document, currentIdentity: currentIdentity(of:))
        // Every page was edited since, or is gone: nothing was done, and there is nothing to take back.
        guard !pages.isEmpty else { return }
        registerCleanup(change)
        cleanupWasToggled?(change, pages, false)
    }

    /// The cleanup as the first entry in the history of an editor that shows one of its pages: undone there first, then done again, and so on, whatever has been chosen in the window meanwhile.
    func historyOrigin(for change: SmartCleanupChange) -> PageTextController.HistoryOrigin {
        var isUndone = false
        return PageTextController.HistoryOrigin(actionName: change.actionName) { [weak self] in
            guard let self, toggleFromEditor(change, undoing: !isUndone) else { return false }
            isUndone.toggle()
            return true
        }
    }

    /// Undo or redo, chosen in the text editor that shows one of the pages; see `toggleFromEditor(_:)` for a replaced text. The editor saves before calling and reloads afterwards.
    /// - Returns: `false` when nothing was done.
    private func toggleFromEditor(_ change: SmartCleanupChange, undoing: Bool) -> Bool {
        guard let document = selectedDocument else { return false }
        let wasInEffect = change.isInEffect
        let pages = change.toggle(undoing: undoing, in: document, currentIdentity: currentIdentity(of:))
        guard !pages.isEmpty else { return false }
        // Undone in the window already, except for the page in the editor: what the window offers is still right.
        if change.isInEffect != wasInEffect {
            undoManager?.removeAllActions(withTarget: change)
            if change.isInEffect { registerCleanup(change) }
        }
        cleanupWasToggled?(change, pages, true)
        return true
    }

    /// Renumbers the document's pages to match `orderedPages` and puts each chapter mark on the page given in `chapterMarks` (every other page ends up unmarked), keeping the export cache and navigation state in sync. The current page stays selected by identity — the viewer keeps showing the same page at its new position, which also leaves the text editor attached so its undo stack survives the reorder. Registers an inverse action with `undoManager` so ⌘Z/⇧⌘Z walk the change — order *and* marks — back and forth.
    private func setPageOrder(_ orderedPages: [Page], chapterMarks: [PersistentIdentifier: ChapterMark], actionName: String) {
        guard let document = selectedDocument, !isStructureLocked else { return }
        let oldOrder = document.sortedPages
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
            // Not when this is undone or done again, see there.
            let pageNumbers = undoManager?.isUndoing == true || undoManager?.isRedoing == true ? nil : PageNumberKeeper(document)
            // Old page number -> new page number, for the cache
            var newNumbers: [Int: Int] = [:]
            for (index, page) in orderedPages.enumerated() {
                newNumbers[page.pageNumber] = index + 1
            }
            for (index, page) in orderedPages.enumerated() where page.pageNumber != index + 1 {
                page.pageNumber = index + 1
            }
            TextExportCacheService.renumberEntries(newNumbers, in: document)
            pageNumbers?.settle()
        }

        if marksChanged {
            for page in orderedPages { page.chapterMark = chapterMarks[page.persistentModelID] }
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

        registerPageOrder(oldOrder.map(\.persistentModelID), marksBefore: oldMarks, marksAfter: chapterMarks, actionName: actionName)
    }

    private func registerPageOrder(_ orderedIDs: [PersistentIdentifier], marksBefore: [PersistentIdentifier: ChapterMark], marksAfter: [PersistentIdentifier: ChapterMark], actionName: String) {
        undoManager?.registerUndo(withTarget: self) { state in
            state.restorePageOrder(orderedIDs, marksBefore: marksBefore, marksAfter: marksAfter, actionName: actionName)
        }
        undoManager?.setActionName(actionName)
    }

    // MARK: - Deleting pages

    /// Deletes pages from the project, **as one action that can be undone**: what the pages held is kept (`PageStructureRecord`) and Undo puts them back where they were — until the project is closed, when the undo history goes.
    ///
    /// What every Delete command calls. Refused while the project imports, and for a set that would leave the project without a page.
    func deletePages(_ pages: [Page], modelContext: ModelContext) {
        guard let document = selectedDocument, mayChangePages(orElse: { $0.deletePages(pages, modelContext: modelContext) }) else { return }
        // Also for the record: Undo brings the pages back as it has them.
        let pagesThere = document.pagesInStore()
        let doomed = pagesOfProject(among: pages, in: pagesThere)
        guard !doomed.isEmpty, doomed.count < pagesThere.count else { return }

        // What is in the editor belongs to the page as it comes back.
        for page in doomed { pageTextWillBeSwapped?(page) }
        var record = PageArchiveService.record(of: doomed, in: document)
        let ids = record.pageIDs
        removePages(doomed, from: document, modelContext: modelContext, knownSizes: record.storageBytes)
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
        let doomed = pagesOfProject(among: [page], in: document.unwrappedPages)
        guard !doomed.isEmpty else { return }
        removePages(doomed, from: document, modelContext: modelContext)
    }

    /// `pages` without repeats and without any that isn't one of the project's (deleted already), in page order.
    private func pagesOfProject(among pages: [Page], in projectPages: [Page]) -> [Page] {
        let wanted = Set(pages.map(\.persistentModelID))
        return projectPages
            .filter { wanted.contains($0.persistentModelID) }
            .inPageOrder()
    }

    /// Removes `doomed` (pages of `document`, in page order) from the project: hands on what must outlive them, renumbers the pages that stay, syncs the export cache, deletes the models, and refreshes navigation. When the page on screen is among them, navigation moves to the page that took its place (or the new last page).
    ///
    /// **The single owner of page deletion**, and one pass however many pages go: the cache is written once and the pages are renumbered once. (Deleting a selection page by page rewrote the whole cache and every later page's number for each of them.)
    /// - Parameter knownSizes: `Page.storageBytes` of the pages whose record was just taken (`PageStructureRecord.storageBytes`). Counting reads a page's image, which then stays in memory with the page: for many pages at once that is all their scans.
    private func removePages(_ doomed: [Page], from document: Document, modelContext: ModelContext, knownSizes: [PersistentIdentifier: Int64] = [:]) {
        let doomedIDs = Set(doomed.map(\.persistentModelID))
        let ordered = document.sortedPages
        let chaptersBefore = chapterOpenings()
        let pageNumbers = PageNumberKeeper(document)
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
            if let mark = page.chapterMark, let next, next.chapterMark == nil {
                next.chapterMark = mark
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
        var freedBytes = doomed.reduce(Int64(0)) { $0 + (knownSizes[$1.persistentModelID] ?? $1.storageBytes) }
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
        // The pages beside the deleted ones are still the pages they were.
        pageNumbers?.settle()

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
            // It may be the first page of a folded chapter, and it has the number of the page that is gone: a list that watches the number sees nothing change.
            revealCurrentPage()
        } else {
            selectedPageNumber = nil
            trackedPageID = nil
        }
    }

    // MARK: - Changes to the project's pages (undo)

    // Deleting pages and rejoining separated pages remove `Page` models. What they removed is kept as values (`PageStructureRecord`, see `PageArchive.swift`); Undo builds the pages again from it, and Redo performs the operation again — which makes a new record for the next Undo. Pages are named by `Page.uuid` throughout: a page that was made again has a new `PersistentIdentifier`.

    /// Makes a change to the project's pages undoable.
    func registerStructureChange(_ change: PageStructureChange, actionName: String) {
        registerStep(about: change.record.pageIDs, actionName: actionName) { state in
            state.undoStructureChange(change, actionName: actionName)
        }
    }

    /// The undo and redo of such changes that are registered with the undo manager, which holds its targets unowned.
    @ObservationIgnored private var structureSteps: [PageStructureStep] = []

    /// Registers what undoes, or does again, a change to the pages with these identities. Each has a target of its own, so that it can be taken out by itself (`forgetUndo(aboutSeparatedPage:)`).
    private func registerStep(about pages: [UUID], actionName: String, _ perform: @escaping (NavigationState) -> Void) {
        guard let undoManager else { return }
        let step = PageStructureStep(pages: Set(pages))
        structureSteps.append(step)
        undoManager.registerUndo(withTarget: step) { [weak self] _ in
            if let self { perform(self) }
        }
        undoManager.setActionName(actionName)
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
        guard let document = selectedDocument, let context = document.modelContext else { return }
        // Not into an import: it owns the page structure while it runs.
        guard mayUndoPageChange(actionName: actionName, putBack: { $0.registerStructureChange(change, actionName: actionName) }) else { return }
        document.refetchWithPages()
        do {
            let missing = change.record.missingBytes(in: document)
            try PageSeparationService.makeSureItCanBeSaved(document, writing: missing.total, largest: missing.largest, in: context)
        } catch {
            structureChangeFailed?(error.localizedDescription)
            // What was deleted is only in this action, and there may be room for it later.
            putBack(actionName: actionName) { $0.registerStructureChange(change, actionName: actionName) }
            return
        }
        let onScreen = trackedPageID

        // A rejoin being undone: the joined page as it is now — with whatever was typed on it since — is what Redo should bring back, as long as the halves aren't worked on in between.
        var joinedReading: PageReading?
        if case .rejoin(let pageID, _, _) = change.redo,
           let joined = document.unwrappedPages.first(where: { $0.uuid == pageID }) {
            pageTextWillBeSwapped?(joined)
            joinedReading = PageReading(joined)
        }

        let chaptersBefore = chapterOpenings()
        let outcome = PageArchiveService.restore(change.record, in: document, context: context)
        remadePages.merge(outcome.identityChanges) { _, new in new }
        // The pages that are back take their chapter marks back from the pages that had been handed them.
        chapterFilterFollows(from: chaptersBefore)
        refreshPageOrder()
        reselectPage(withID: onScreen)
        if !outcome.rewritten.isEmpty { pagesWereRewritten?(outcome.rewritten) }

        var redo = change.redo
        if case .rejoin(let pageID, let thumbnailData, _) = redo, let joinedReading {
            // The halves' dates as they are now: one that was given an illustration of the joined page isn't as the record has it.
            let halves = Dictionary((outcome.rewritten + outcome.inserted).compactMap { page in page.uuid.map { ($0, page.lastModified) } }, uniquingKeysWith: { first, _ in first })
            redo = .rejoin(page: pageID, thumbnailData: thumbnailData, joined: PageStructureChange.JoinedPage(reading: joinedReading, halves: halves))
        }

        registerRedo(redo, about: change.record.pageIDs, actionName: actionName)
    }

    private func registerRedo(_ redo: PageStructureChange.Redo, about pages: [UUID], actionName: String) {
        registerStep(about: pages, actionName: actionName) { state in
            state.redoStructureChange(redo, about: pages, actionName: actionName)
        }
    }

    private func redoStructureChange(_ redo: PageStructureChange.Redo, about pages: [UUID], actionName: String) {
        guard let document = selectedDocument, let context = document.modelContext,
              mayUndoPageChange(actionName: actionName, putBack: { $0.registerRedo(redo, about: pages, actionName: actionName) }) else { return }
        document.refetchWithPages()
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
            let rejoined: PageSeparationService.Rejoined
            do {
                rejoined = try PageSeparationService.rejoin(page, thumbnailData: thumbnailData, navigationState: self, context: context)
            } catch {
                // It throws only before it has changed anything.
                structureChangeFailed?(error.localizedDescription)
                putBack(actionName: actionName) { $0.registerRedo(redo, about: pages, actionName: actionName) }
                return
            }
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

    /// The project's pages may have changed underneath the view: an import inserted a batch or separated a scan, pages arrived from iCloud, or another window or device moved or deleted some. Rebuilds the order and stays on the page that was on screen, wherever it is now. With nothing selected yet (the project was opened before its first page arrived), the first page becomes current.
    ///
    /// Does nothing when the pages are the ones the order was made from, which is how this window's own changes come out: rebuilding it shuffles the pages anew and has Smart Cleanup start over.
    func pagesDidChange() {
        // Also when no page has moved: a number may have been found on one, on another device.
        labelBook.forget()
        guard let document = selectedDocument, document.isLive, Self.order(of: document) != knownOrder else { return }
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
        readPageOrder(of: document)
        remapVisitHistory()
        // A selected page that is gone is no longer selected.
        if !selection.isEmpty {
            selection.prune(to: Set(document.unwrappedPages.map(\.persistentModelID)))
            if !selection.isSelecting, selection.count < 2 { selection.clear() }
        }
        pageOrderVersion += 1
    }

    /// The pages and their numbers as they were when the order was last made from them.
    @ObservationIgnored private var knownOrder: [PersistentIdentifier: Int] = [:]

    private func readPageOrder(of document: Document) {
        knownOrder = Self.order(of: document)
        originalOrder = document.unwrappedPages.map { $0.pageNumber }.sorted()
        shuffledOrder = originalOrder.shuffled()
    }

    /// Which pages the project has, and where: what `pagesDidChange` compares, and what is watched to know when to call it (`PageOrderFollower`).
    static func order(of document: Document) -> [PersistentIdentifier: Int] {
        Dictionary(document.unwrappedPages.map { ($0.persistentModelID, $0.pageNumber) }, uniquingKeysWith: { first, _ in first })
    }
}

// MARK: - Pages that are still on their way

/// See `NavigationState.incompleteProjectQuestion`.
struct IncompleteProjectQuestion {
    /// What the user had asked for.
    let proceed: (NavigationState) -> Void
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

/// The undo or redo of such a change on the undo manager, and the pages it is about (`NavigationState.registerStep`).
private final class PageStructureStep {
    let pages: Set<UUID>

    init(pages: Set<UUID>) {
        self.pages = pages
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

/// Replacements that were registered as one action to undo. The target of what is registered around them (`NavigationState.registerEdge`), so that it can be taken out again.
private final class PageTextReplacementBatch {
    let actionName: String
    /// Those that are still in the group; see `NavigationState.leaveBatch`.
    var members: [PageTextReplacement] = []

    init(actionName: String) {
        self.actionName = actionName
    }
}
