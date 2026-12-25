//
//  PageListTests.swift
//  MultiScanTests
//
//  What the page lists (thumbnail sidebar, iPhone page grid) show, and what happens to it: chapters under a filter, a chapter being named while a filter hides its first page, the search text the lists share, and folding. The last tests run the real sidebar, in a window that is never shown (Mac only).
//

import Foundation
import SwiftData
import SwiftUI
import Testing
@testable import MultiScan
#if os(macOS)
import AppKit
#endif

/// SwiftUI has a `Document`, too.
private typealias Document = MultiScan.Document

@Suite("Page lists")
struct PageListTests {
    let container = Fixtures.container()

    /// Eight pages: two of front matter, "One" on pages 3–5, "Two" on pages 6–8.
    private func makeState() -> (NavigationState, Document, [Page]) {
        let texts = ["title", "contents", "apple", "pear", "apple pie", "plum", "apple tart", "fig"]
        let document = Fixtures.makeProject(texts: texts, in: container.mainContext)
        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("page-lists")))
        state.setupNavigation(for: document)
        let pages = Fixtures.sortedPages(of: document)
        pages[2].sectionTitle = "One"
        pages[5].sectionTitle = "Two"
        return (state, document, pages)
    }

    /// "1 2 | One: 3 4 5 | Two: 6 7 8"
    private func outline(_ state: NavigationState, _ document: Document) -> String {
        state.listedSections(of: document).map { section in
            let numbers = section.pages.map { String($0.pageNumber) }.joined(separator: " ")
            return section.title.map { "\($0): \(numbers)" } ?? numbers
        }.joined(separator: " | ")
    }

    private func numbers(_ ids: [PersistentIdentifier], in pages: [Page]) -> [Int] {
        ids.compactMap { id in pages.first { $0.persistentModelID == id }?.pageNumber }
    }

    // MARK: Chapters under a filter

    /// Reviewing front to back with only the unreviewed pages showing hides every chapter's first page before the others. They stay in their chapter.
    @Test func pagesStayInTheirChapterWhenItsFirstPageIsFilteredOut() throws {
        let (state, document, pages) = makeState()
        #expect(outline(state, document) == "1 2 | One: 3 4 5 | Two: 6 7 8")

        pages[0].isDone = true
        pages[5].isDone = true
        state.activeStatusFilter = .notDone
        #expect(outline(state, document) == "2 | One: 3 4 5 | Two: 7 8")
        // The header still names, folds and renames the chapter by the page that opens it.
        let two = try #require(state.listedSections(of: document).last)
        #expect(two.openingPage === pages[5])
        #expect(two.id == pages[5].persistentModelID)

        // Folding "One" hides the pages of "One".
        state.setChapter(pages[2].persistentModelID, collapsed: true)
        #expect(numbers(state.listedPageIDs, in: pages) == [2, 7, 8])

        state.activeStatusFilter = .all
        state.activeSearchText = "apple"
        #expect(outline(state, document) == "One: 3 5 | Two: 7")
        #expect(numbers(state.listedPageIDs, in: pages) == [7])

        // A chapter with nothing to show isn't there.
        state.activeSearchText = "pear"
        #expect(outline(state, document) == "One: 4")
    }

    /// The field for a chapter's title is in the header above its first page, so that page is listed for as long as the title is typed.
    @Test func aChapterCanBeNamedThoughAFilterHidesItsFirstPage() {
        let (state, document, pages) = makeState()
        pages[5].isDone = true
        state.activeStatusFilter = .notDone
        state.beginTitlingChapter(at: pages[5])
        #expect(outline(state, document) == "1 2 | One: 3 4 5 | Two: 6 7 8")
        state.endTitlingChapter()
        #expect(outline(state, document) == "1 2 | One: 3 4 5 | Two: 7 8")
        #expect(state.activeStatusFilter == .notDone)

        // A new chapter in the middle of what a search hides.
        state.activeSearchText = "apple"
        state.beginTitlingChapter(at: pages[3])
        #expect(state.listedSections(of: document).contains { $0.openingPage === pages[3] })
    }

    @Test func clearingTheFiltersListsEveryPage() {
        let (state, document, pages) = makeState()
        state.activeStatusFilter = .notDone
        state.activeSearchText = "apple"
        state.setChapters([.chapter(pages[5].persistentModelID)], shown: true)
        #expect(outline(state, document) == "Two: 7")

        state.clearFilters()
        #expect(!state.isFilterActive)
        #expect(outline(state, document) == "1 2 | One: 3 4 5 | Two: 6 7 8")
    }

    // MARK: Folding

    /// The page that takes the place of a deleted one also takes its number. It must not stay hidden in a folded chapter all the same.
    @Test func deletingTheLastPageOfAChapterUnfoldsTheNext() {
        let (state, _, pages) = makeState()
        state.goToPage(pageNumber: 5)
        state.setChapter(pages[5].persistentModelID, collapsed: true)
        state.deletePages([pages[4]], modelContext: container.mainContext)
        #expect(state.currentPage === pages[5] && state.currentPageNumber == 5)
        #expect(!state.isChapterCollapsed(pages[5].persistentModelID))
    }

    // MARK: The arrow keys

    /// The pages `count` presses of an arrow key lead to.
    private func steps(_ offset: Int, _ count: Int, _ state: NavigationState) -> [Int?] {
        (0..<count).map { _ in
            state.stepThroughList(by: offset)
            return state.currentPageNumber
        }
    }

    /// In the list's order whatever Previous and Next do, and no further than its ends.
    @Test func theArrowKeysFollowTheListInShuffledOrderToo() {
        let (state, document, _) = makeState()
        #expect(steps(-1, 1, state) == [1])
        #expect(steps(1, 8, state) == [2, 3, 4, 5, 6, 7, 8, 8])
        #expect(steps(-1, 2, state) == [7, 6])

        state.toggleRandomization()
        #expect(steps(1, 3, state) == [7, 8, 8])
        #expect(steps(-1, 8, state) == [7, 6, 5, 4, 3, 2, 1, 1])
        // Each was a visit, as after a click: Previous goes back through them.
        state.previousPage()
        #expect(state.currentPageNumber == 2)
        // With the sections a list hands over, which say what is listed.
        state.stepThroughList(by: 1, in: state.listedSections(of: document))
        #expect(state.currentPageNumber == 3)
    }

    @Test func theArrowKeysPassOverPagesThatAreNotListed() {
        let (state, _, pages) = makeState()
        // Also where Previous and Next don't keep to the filter.
        state.navigationSettings.usesFilteredNavigation = false
        state.activeSearchText = "apple"
        #expect(steps(1, 4, state) == [3, 5, 7, 7])
        #expect(steps(-1, 3, state) == [5, 3, 3])
        state.clearFilters()

        // "One" is folded, and stays that way.
        state.setChapter(pages[2].persistentModelID, collapsed: true)
        state.goToPage(pageNumber: 1)
        #expect(steps(1, 3, state) == [2, 6, 7])
        #expect(steps(-1, 3, state) == [6, 2, 1])
        #expect(state.isChapterCollapsed(pages[2].persistentModelID))
    }

    /// The page on screen can be out of the list: folded away since, or no longer matching the filter.
    @Test func theArrowKeysGoOnFromAPageThatIsNotListed() {
        let (state, _, pages) = makeState()
        state.goToPage(pageNumber: 4)
        state.setChapter(pages[2].persistentModelID, collapsed: true)
        #expect(steps(1, 1, state) == [6])
        state.goToPage(pageNumber: 4)
        #expect(steps(-1, 1, state) == [2])
        state.setChapter(pages[2].persistentModelID, collapsed: false)

        state.goToPage(pageNumber: 8)
        state.activeSearchText = "apple"
        // No match behind it.
        #expect(steps(1, 1, state) == [8])
        #expect(steps(-1, 1, state) == [7])

        // Nothing listed at all.
        state.activeSearchText = "no such text"
        #expect(steps(1, 1, state) == [7] && steps(-1, 1, state) == [7])
    }

    /// Import Status is pinned above the first page.
    @Test func downFromImportStatusLeadsToTheFirstPage() {
        let (state, _, _) = makeState()
        state.goToPage(pageNumber: 4)
        state.showImportStatus()
        #expect(steps(-1, 1, state) == [nil])
        #expect(steps(1, 1, state) == [1])
        #expect(!state.showsImportStatus)
    }

    // MARK: VoiceOver

    /// A cell's own label replaces what the marks on it say, so its value has to say all of it.
    @Test func theSpokenStateOfAPageHasEveryMarkInIt() {
        let (_, _, pages) = makeState()
        let plain = pages[0].spokenState(hasDraftCaptures: false)
        pages[0].isDone = true
        let reviewed = pages[0].spokenState(hasDraftCaptures: false)
        #expect(plain != reviewed)

        let flagged = pages[0].spokenState(hasDraftCaptures: true)
        #expect(flagged.contains(reviewed) && flagged.contains(String(localized: "Has draft illustrations")))
        #expect(pages[0].spokenState(hasDraftCaptures: true, reading: .queued).contains(String(localized: "Being processed")))
        #expect(pages[0].spokenState(hasDraftCaptures: false, reading: .waiting).contains(String(localized: "Not Recognized Yet")))
    }

    // MARK: The sidebar itself

    #if os(macOS)
    /// Runs `body` with the sidebar in a window, and closes it.
    private func withSidebar(_ state: NavigationState, _ document: Document, _ body: (_ update: () async throws -> Void) async throws -> Void) async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 220, height: 2400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: ThumbnailSidebar(document: document, navigationState: state).modelContainer(container))
        window.contentView = view
        func update() async throws {
            for _ in 0..<3 {
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try await update()
        try await body(update)
    }

    /// A search that is on when a list comes on screen goes on, and is in the list's field.
    @Test func aListTakesTheSearchUpAsItIs() async throws {
        let (state, document, _) = makeState()
        state.activeSearchText = "apple"
        try await withSidebar(state, document) { _ in
            #expect(state.activeSearchText == "apple")
        }
    }

    @Test func foldingAChapterDeselectsItsPages() async throws {
        let (state, document, pages) = makeState()
        try await withSidebar(state, document) { update in
            state.choosePage(pages[0])
            state.choosePage(pages[3], modifiers: .shift)
            try await update()
            #expect(state.selectedPages.map(\.pageNumber) == [1, 2, 3, 4])

            state.setChapter(pages[2].persistentModelID, collapsed: true)
            try await update()
            #expect(state.selectedPages.map(\.pageNumber) == [1, 2])
            #expect(state.actionPages.map(\.pageNumber) == [1, 2])
        }
    }

    /// Separating a scan gives every later page a new number. The page on screen is still the same one, and its chapter's title is still being typed.
    @Test func aNewPageNumberDoesNotEndTheTypingOfATitle() async throws {
        let (state, document, pages) = makeState()
        state.goToPage(pageNumber: 6)
        try await withSidebar(state, document) { update in
            state.beginTitlingChapter(at: pages[5])
            try await update()
            try #require(state.chapterBeingTitled != nil)

            for page in pages[1...] { page.pageNumber += 1 }
            let half = Page(pageNumber: 2, text: "title, right half", imageData: nil, originalFileName: nil)
            half.document = document
            document.pages?.append(half)
            state.pagesDidChange()
            try await update()
            #expect(state.currentPage === pages[5] && state.currentPageNumber == 7)
            #expect(state.chapterBeingTitled == pages[5].persistentModelID)

            // Going somewhere else does end it.
            state.goToPage(pageNumber: 1)
            try await update()
            #expect(state.chapterBeingTitled == nil)
        }
    }
    #endif
}
