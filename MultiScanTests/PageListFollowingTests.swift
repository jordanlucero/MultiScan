//
//  PageListFollowingTests.swift
//  MultiScanTests
//
//  Where the sidebar goes by itself, and where it must not: while a chapter's title is typed the list stays with the field, because a header scrolled out of the lazy stack ends the typing. Also that a page the list doesn't show isn't selected by a ⌘-click on another one. The sidebar tests run the real sidebar, low enough that most of the project is out of view, in a window that is never shown (Mac only). One at a time: focus belongs to the whole app, and a field that takes it in one window ends the typing in another.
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

@Suite("What the page list follows", .serialized)
struct PageListFollowingTests {
    let container = Fixtures.container()

    /// `pageCount` pages: "Near" from page 1, "Far" from page `far`.
    private func makeState(pageCount: Int, far: Int) -> (NavigationState, Document, [Page]) {
        let document = Fixtures.makeProject(texts: (1...pageCount).map { "Page \($0)" }, in: container.mainContext)
        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("page-list-following")))
        state.setupNavigation(for: document)
        let pages = Fixtures.sortedPages(of: document)
        pages[0].sectionTitle = "Near"
        pages[far - 1].sectionTitle = "Far"
        return (state, document, pages)
    }

    // MARK: ⌘-click with the page on screen out of the list

    @Test func aCommandClickLeavesOutAPageOnScreenInAFoldedChapter() {
        let (state, _, pages) = makeState(pageCount: 8, far: 5)
        state.goToPage(pageNumber: 2)
        state.setChapter(pages[0].persistentModelID, collapsed: true)
        #expect(state.currentPage === pages[1])

        state.choosePage(pages[5], modifiers: .command)
        #expect(state.actionPages.map(\.pageNumber) == [6])
        #expect(state.currentPage === pages[5])

        // From here on it is an ordinary selection.
        state.choosePage(pages[7], modifiers: .command)
        #expect(state.actionPages.map(\.pageNumber) == [6, 8])
    }

    @Test func aCommandClickLeavesOutAPageOnScreenThatAFilterHides() {
        let (state, _, pages) = makeState(pageCount: 8, far: 5)
        state.goToPage(pageNumber: 2)
        state.activeStatusFilter = .notDone
        pages[1].isDone = true

        state.choosePage(pages[3], modifiers: .command)
        #expect(state.actionPages.map(\.pageNumber) == [4])
        #expect(state.currentPage === pages[3])
    }

    // MARK: Typing a chapter's title

    #if os(macOS)
    /// Runs `body` with the sidebar in a low window and the title of the chapter "Far" being typed. `settle` lets the list finish scrolling; `typingPlace` says how high in the window the field is, and is `nil` when it is gone; `type` replaces what is in it.
    private func whileTypingTheFarTitle(
        _ state: NavigationState, _ document: Document, _ page: Page,
        _ body: (_ settle: () async throws -> Void, _ typingPlace: () -> CGFloat?, _ type: (String) throws -> Void) async throws -> Void
    ) async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 220, height: 500), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let sidebar = ThumbnailSidebar(document: document, navigationState: state)
            .environment(\.chapterSuggestionSource, ChapterSuggestionSource { AsyncStream { $0.finish() } })
            .modelContainer(container)
        let view = NSHostingView(rootView: sidebar)
        window.contentView = view

        func field(in view: NSView) -> NSView? {
            if (view as? NSTextField)?.stringValue == "Far" { return view }
            for subview in view.subviews {
                if let field = field(in: subview) { return field }
            }
            return nil
        }
        func typingPlace() -> CGFloat? {
            guard state.chapterBeingTitled == page.persistentModelID else { return nil }
            return field(in: view).map { $0.convert($0.bounds, to: nil).midY }
        }
        func settle() async throws {
            for _ in 0..<50 {
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        func type(_ text: String) throws {
            let editor = try #require(window.firstResponder as? NSTextView)
            editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        }

        try await settle()
        state.beginTitlingChapter(at: page)
        try await settle()
        try #require(typingPlace() != nil)
        try await body(settle, typingPlace, type)
    }

    /// The end of an import puts the page back on screen that navigation points at. The list doesn't go there.
    @Test func importStatusGivingWayLeavesTheListWhereATitleIsTyped() async throws {
        let (state, document, pages) = makeState(pageCount: 60, far: 50)
        try await whileTypingTheFarTitle(state, document, pages[49]) { settle, typingPlace, _ in
            state.showImportStatus()
            try await settle()
            state.hideImportStatus()
            try await settle()
            #expect(state.currentPage === pages[0])
            #expect(typingPlace() != nil)

            // Going to another page ends the typing.
            state.goToPage(pageNumber: 2)
            try await settle()
            #expect(state.chapterBeingTitled == nil)
        }
    }

    /// Nor does it unfold that page's chapter, which would push the field out of view.
    @Test func importStatusGivingWayUnfoldsNothingAboveATitleBeingTyped() async throws {
        let (state, document, pages) = makeState(pageCount: 60, far: 50)
        state.showImportStatus()
        state.setChapter(pages[0].persistentModelID, collapsed: true)
        try await whileTypingTheFarTitle(state, document, pages[49]) { settle, typingPlace, _ in
            state.hideImportStatus()
            try await settle()
            #expect(typingPlace() != nil)

            state.goToPage(pageNumber: 2)
            try await settle()
            #expect(!state.isChapterCollapsed(pages[0].persistentModelID))
        }
    }

    /// `count` new pages behind the first one.
    private func insertPages(_ count: Int, in document: Document, _ state: NavigationState) {
        for page in document.unwrappedPages where page.pageNumber > 1 { page.pageNumber += count }
        for number in 2..<(2 + count) {
            let half = Page(pageNumber: number, text: "Half", imageData: nil, originalFileName: nil)
            half.document = document
            document.pages?.append(half)
        }
        state.pagesDidChange()
    }

    /// Separated scans give the page on screen a new number and push the chapter being named down. The list stays with the chapter.
    @Test func pagesComingInFrontLeaveTheListWhereATitleIsTyped() async throws {
        let (state, document, pages) = makeState(pageCount: 60, far: 50)
        state.goToPage(pageNumber: 3)
        try await whileTypingTheFarTitle(state, document, pages[49]) { settle, typingPlace, _ in
            let place = try #require(typingPlace())
            for count in [1, 1, 2, 2] {
                insertPages(count, in: document, state)
                try await settle()
                // In the same place, and not just in view, which SwiftUI sees to: it leaves the field at the bottom edge.
                #expect(abs(try #require(typingPlace(), "\(count) at a time") - place) < 2)
            }
            #expect(state.currentPage === pages[2] && state.currentPageNumber == 9)
        }
    }

    /// Many pages at once push the field out of the list whatever is done. What was typed is the chapter's title then, and the typing is over.
    @Test func aTitleIsKeptWhenManyPagesPushItsFieldAway() async throws {
        let (state, document, pages) = makeState(pageCount: 60, far: 50)
        try await whileTypingTheFarTitle(state, document, pages[49]) { settle, _, type in
            try type("Farther")
            insertPages(16, in: document, state)
            try await settle()
            #expect(pages[49].sectionTitle == "Farther")
            #expect(state.chapterBeingTitled == nil)
        }
    }
    #endif
}
