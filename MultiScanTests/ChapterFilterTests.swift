//
//  ChapterFilterTests.swift
//  MultiScanTests
//
//  Filtering the page lists by chapter (and the filters being the open project's own): which pages a set of chapters comes to (alone, and with the status filter and the search), what a filter that is out of date does (nothing), what the filter control is told, and — in `NavigationState` — Previous/Next, Select All, and the filter staying on its chapters when their marks move to other pages (a move, a deletion, and the undo of each).
//

import Foundation
import SwiftData
import Testing
@testable import MultiScan

@Suite("Chapter filter")
struct ChapterFilterTests {
    let container = Fixtures.container()

    /// Eight pages: two of front matter, "One" on pages 3–5, "Two" on pages 6–8.
    private func makeState() -> (NavigationState, Document, [Page]) {
        let texts = ["title", "contents", "apple", "pear", "apple pie", "plum", "apple tart", "fig"]
        let document = Fixtures.makeProject(texts: texts, in: container.mainContext)
        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("chapter-filter-\(UUID().uuidString)")))
        state.setupNavigation(for: document)
        let pages = Fixtures.sortedPages(of: document)
        pages[2].sectionTitle = "One"
        pages[5].sectionTitle = "Two"
        return (state, document, pages)
    }

    private func key(_ page: Page) -> ChapterFilterKey { .chapter(page.persistentModelID) }

    private func numbers(_ pages: [Page]) -> [Int] { pages.map(\.pageNumber) }

    // MARK: Which pages

    @Test func noChapterSelectedShowsEveryPage() {
        let (_, document, _) = makeState()
        #expect(numbers(PageFilter.apply(to: document.unwrappedPages, chapters: [])) == Array(1...8))
    }

    @Test func oneChapterOrSeveral() {
        let (_, document, pages) = makeState()
        let all = document.unwrappedPages
        #expect(numbers(PageFilter.apply(to: all, chapters: [key(pages[2])])) == [3, 4, 5])
        #expect(numbers(PageFilter.apply(to: all, chapters: [key(pages[5])])) == [6, 7, 8])
        #expect(numbers(PageFilter.apply(to: all, chapters: [.pagesBeforeFirstChapter])) == [1, 2])
        // In page order, whatever order they were chosen in.
        #expect(numbers(PageFilter.apply(to: all, chapters: [key(pages[5]), .pagesBeforeFirstChapter])) == [1, 2, 6, 7, 8])
    }

    @Test func combinesWithStatusAndSearch() {
        let (_, document, pages) = makeState()
        let all = document.unwrappedPages
        pages[3].isDone = true
        pages[6].isDone = true
        #expect(numbers(PageFilter.apply(to: all, option: .notDone, chapters: [key(pages[2])])) == [3, 5])
        #expect(numbers(PageFilter.apply(to: all, option: .done, chapters: [key(pages[2]), key(pages[5])])) == [4, 7])
        // Searching within just a chapter.
        #expect(numbers(PageFilter.apply(to: all, chapters: [key(pages[2])], searchText: "apple")) == [3, 5])
        #expect(numbers(PageFilter.apply(to: all, chapters: [key(pages[5])], searchText: "apple")) == [7])
        #expect(numbers(PageFilter.apply(to: all, option: .notDone, chapters: [key(pages[5])], searchText: "apple")).isEmpty)
    }

    /// A page that no longer opens a chapter can't be what the list is narrowed to.
    @Test func aChapterThatIsGoneFiltersNothing() {
        let (_, document, pages) = makeState()
        let all = document.unwrappedPages
        let gone = key(pages[5])
        pages[5].sectionTitle = nil
        #expect(numbers(PageFilter.apply(to: all, chapters: [gone])) == Array(1...8))
        // Beside one that is still there, only that one counts.
        #expect(numbers(PageFilter.apply(to: all, chapters: [gone, .pagesBeforeFirstChapter])) == [1, 2])
        // A project whose first page opens a chapter has no pages before the first chapter.
        pages[0].sectionTitle = "Preface"
        #expect(numbers(PageFilter.apply(to: all, chapters: [.pagesBeforeFirstChapter])) == Array(1...8))
    }

    // MARK: What the panel and the control show

    @Test func optionsListTheLeadingPagesAndEveryChapterWithItsPageCount() {
        let (_, document, pages) = makeState()
        let options = ChapterFilter.options(for: document.sortedPages)
        #expect(options.map(\.id) == [.pagesBeforeFirstChapter, key(pages[2]), key(pages[5])])
        #expect(options.map(\.title) == [nil, "One", "Two"])
        #expect(options.map(\.pageCount) == [2, 3, 3])

        // No leading row when the project opens with a chapter.
        pages[0].sectionTitle = "Preface"
        #expect(ChapterFilter.options(for: document.sortedPages).map(\.title) == ["Preface", "One", "Two"])
    }

    @Test func summarySaysWhatTheListIsNarrowedTo() {
        let (state, _, pages) = makeState()
        #expect(state.chapterFilterSummary == ChapterFilterSummary(hasChapters: true, shownTitles: []))
        #expect(!state.isChapterFilterActive)
        #expect(!state.isFilterActive)

        state.setChapters([key(pages[5])], shown: true)
        #expect(state.chapterFilterSummary.shownTitles == ["Two"])
        #expect(state.chapterFilterSummary.description == "Two")
        #expect(state.isChapterFilterActive)
        #expect(state.isFilterActive)

        state.setChapters([key(pages[2])], shown: true)
        #expect(state.chapterFilterSummary.shownTitles == ["One", "Two"])

        // Everything checked hides nothing, so nothing is "filtered".
        state.setChapters([.pagesBeforeFirstChapter], shown: true)
        #expect(state.chapterFilter.count == 3)
        #expect(!state.chapterFilterSummary.isNarrowing)
        #expect(!state.isChapterFilterActive)

        state.setChapters([key(pages[2]), .pagesBeforeFirstChapter], shown: false)
        #expect(state.chapterFilter == [key(pages[5])])
        state.clearChapterFilter()
        #expect(state.chapterFilter.isEmpty)
    }

    @Test func aProjectWithoutChaptersHasNothingToFilterBy() {
        let document = Fixtures.makeProject(texts: ["a", "b"], in: container.mainContext)
        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("chapter-filter-\(UUID().uuidString)")))
        state.setupNavigation(for: document)
        #expect(!state.chapterFilterSummary.hasChapters)
    }

    @Test func changingTheFilterDropsWhatNamesNoChapter() {
        let (state, _, pages) = makeState()
        state.setChapters([key(pages[2]), key(pages[5])], shown: true)
        pages[5].sectionTitle = nil
        // Still held, and harmless: the list is narrowed to the chapter that is there.
        #expect(state.chapterFilterSummary.shownTitles == ["One"])
        state.setChapters([.pagesBeforeFirstChapter], shown: true)
        #expect(state.chapterFilter == [key(pages[2]), .pagesBeforeFirstChapter])
    }

    @Test func showingAChapterUnfoldsIt() {
        let (state, _, pages) = makeState()
        state.setChapter(pages[5].persistentModelID, collapsed: true)
        state.setChapters([key(pages[5])], shown: true)
        #expect(!state.isChapterCollapsed(pages[5].persistentModelID))
    }

    /// The status filter is the open project's, like the chapter filter: a project left on "Not Reviewed" doesn't narrow the next one.
    @Test func aProjectsFiltersAreItsOwn() {
        let (first, _, pages) = makeState()
        first.activeStatusFilter = .notDone
        first.setChapters([key(pages[2])], shown: true)

        let (second, _, _) = makeState()
        #expect(second.activeStatusFilter == .all)
        #expect(second.chapterFilter.isEmpty)
        #expect(!second.isFilterActive)
        #expect(first.activeStatusFilter == .notDone)
    }

    // MARK: Navigation and selection

    @Test func previousAndNextStayInsideTheChapters() {
        let (state, _, pages) = makeState()
        state.setChapters([key(pages[5])], shown: true)
        // From a page outside the filter, Next goes to the first page inside it.
        state.nextPage()
        #expect(state.currentPageNumber == 6)
        state.nextPage()
        state.nextPage()
        #expect(state.currentPageNumber == 8)
        #expect(!state.hasNext)
        state.previousPage()
        state.previousPage()
        #expect(state.currentPageNumber == 6)
        #expect(!state.hasPrevious)

        // With the status filter as well.
        pages[6].isDone = true
        state.activeStatusFilter = .notDone
        state.nextPage()
        #expect(state.currentPageNumber == 8)
    }

    @Test func selectAllSelectsWhatTheListShows() {
        let (state, _, pages) = makeState()
        state.setChapters([key(pages[2])], shown: true)
        #expect(state.listedPageIDs == pages[2...4].map(\.persistentModelID))
    }

    // MARK: The filter stays on its chapters

    /// Move Page Up on a chapter's first page puts that page into the chapter before; the chapter goes on with its next page, and so does the filter.
    @Test func theFilterFollowsAChapterWhoseFirstPageMovesOut() {
        let (state, document, pages) = makeState()
        let undoManager = UndoManager()
        state.undoManager = undoManager
        state.setChapters([key(pages[5])], shown: true)

        state.movePage(pages[5], by: -1)
        #expect(pages[6].sectionTitle == "Two")
        #expect(state.chapterFilter == [key(pages[6])])
        #expect(numbers(PageFilter.apply(to: document.unwrappedPages, chapters: state.chapterFilter)) == [7, 8])

        undoManager.undo()
        #expect(pages[5].sectionTitle == "Two")
        #expect(state.chapterFilter == [key(pages[5])])
        #expect(numbers(PageFilter.apply(to: document.unwrappedPages, chapters: state.chapterFilter)) == [6, 7, 8])

        undoManager.redo()
        #expect(state.chapterFilter == [key(pages[6])])
    }

    /// Two chapters trade first pages in one move: the page that leaves the second chapter's top becomes… nothing of the first's, but the keys must not be chained onto each other.
    @Test func chaptersThatHandMarksOnAtOnceAreNotConfused() {
        let (state, _, pages) = makeState()
        pages[3].sectionTitle = "One and a half"   // pages 4–5; "One" is page 3 alone
        state.setChapters([key(pages[2])], shown: true)

        // Page 4 (the first of "One and a half") hops up into "One": "One" keeps page 3 as its first, "One and a half" goes on with page 5.
        state.movePage(pages[3], by: -1)
        #expect(pages[4].sectionTitle == "One and a half")
        #expect(state.chapterFilter == [key(pages[2])])
        #expect(state.chapterFilterSummary.shownTitles == ["One"])
    }

    @Test func theFilterFollowsAChapterWhoseFirstPageIsDeleted() {
        let (state, document, pages) = makeState()
        state.setChapters([key(pages[5])], shown: true)
        let successor = pages[6]

        state.deletePages([pages[5]], modelContext: container.mainContext)
        #expect(successor.sectionTitle == "Two")
        #expect(state.chapterFilter == [key(successor)])
        #expect(numbers(PageFilter.apply(to: document.unwrappedPages, chapters: state.chapterFilter)) == [6, 7])
    }

    /// Undo brings the deleted page back with its chapter mark, and the page that had been handed the mark gives it up: the filter goes back with it.
    @Test func theFilterFollowsTheChapterBackWhenTheDeletionIsUndone() {
        let (state, document, pages) = makeState()
        let undoManager = UndoManager()
        state.undoManager = undoManager
        state.setChapters([key(pages[5])], shown: true)

        state.deletePages([pages[5]], modelContext: container.mainContext)
        undoManager.undo()

        let restored = Fixtures.sortedPages(of: document)
        #expect(restored.count == 8)
        #expect(restored[5].sectionTitle == "Two")
        #expect(restored[6].sectionTitle == nil)
        #expect(state.chapterFilter == [key(restored[5])])
        #expect(numbers(PageFilter.apply(to: document.unwrappedPages, chapters: state.chapterFilter)) == [6, 7, 8])
    }

    /// Filtered to a chapter, marking a new chapter inside it must not make half of what was on screen vanish — nor the header its title is about to be typed in.
    @Test func aChapterMarkedInsideAShownChapterIsShownToo() {
        let (state, document, pages) = makeState()
        state.setChapters([key(pages[2])], shown: true)

        state.beginTitlingChapter(at: pages[3])
        #expect(state.chapterFilter == [key(pages[2]), key(pages[3])])
        #expect(numbers(PageFilter.apply(to: document.unwrappedPages, chapters: state.chapterFilter)) == [3, 4, 5])

        // Not so for a chapter marked somewhere the filter doesn't show.
        state.beginTitlingChapter(at: pages[7])
        #expect(!state.chapterFilter.contains(key(pages[7])))
    }
}
