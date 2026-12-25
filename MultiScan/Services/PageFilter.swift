//
//  PageFilter.swift
//  MultiScan
//
//  Single source of truth for narrowing a project's pages by review status, by chapter, and by free text. Shared by the thumbnail sidebar, the vertical size class' page grid, the View ▸ Filter By Status menu, and NavigationState's filter-aware page navigation.
//
//  ## Three filters, applied together
//  - **Status** (`PageFilterOption`): `NavigationState.activeStatusFilter`.
//  - **Chapters** (`ChapterFilterKey`): which chapters' pages are listed (`NavigationState.chapterFilter`). **Nothing selected means every chapter** — checking a chapter in the panel narrows the list to it, checking more adds them; that is the direct way to "search within just this chapter".
//  - **Text**: the search field. It looks in a page's text, in its file name, and at what the page is called in the lists (`PageDisplayLabel`): the printed number where the project has printed numbering.
//  A page is listed when it passes all three. **All three belong to the open project**: they are session state of its `NavigationState`, which has the only copy of each, gone when the project closes, and never carried into another project.
//
//  ## A chapter filter never hides everything by being out of date
//  A chapter is known by the page that opens it, and that page can stop opening one (its mark removed, the page deleted). `NavigationState` moves the filter along where a chapter's mark moves; whatever is left pointing at no chapter is ignored here (`ChapterFilter.effective`), and a filter that then names nothing — or names everything — narrows nothing.
//

import Foundation
import SwiftData

/// Review-status filter for a project's pages.
///
/// Kept per open project, in `NavigationState.activeStatusFilter`. (The raw values were a storage format while the filter was app-wide in `@AppStorage`; nothing stores them now.)
enum PageFilterOption: String, CaseIterable, Sendable {
    case all
    case done
    case notDone

    /// Keys of their own, not the English words: these are said of several pages, while "Reviewed" elsewhere is said of one, and other languages need a different form for each.
    var label: LocalizedStringResource {
        switch self {
        case .all: LocalizedStringResource("PageFilter.all", defaultValue: "All", comment: "Page filter: show all pages")
        case .done: LocalizedStringResource("PageFilter.reviewed", defaultValue: "Reviewed", comment: "Page filter: show the reviewed pages only. Said of several pages")
        case .notDone: LocalizedStringResource("PageFilter.notReviewed", defaultValue: "Not Reviewed", comment: "Page filter: show the pages that aren't reviewed only. Said of several pages")
        }
    }

    func matches(_ page: Page) -> Bool {
        switch self {
        case .all: true
        case .done: page.isDone
        case .notDone: !page.isDone
        }
    }
}

extension Page {
    /// Whether this page matches a free-text query. Matches what the page is called (`label`: its number, alone or as "Page N"), the original filename, and the recognized text — all case-insensitively.
    ///
    /// `query` must already be lowercased; callers filtering a whole document lowercase once.
    /// - Parameters:
    ///   - label: `nil` when no page can be called what is searched for (`PageDisplayLabel.canBeSearched(byLowercasedQuery:)`).
    ///   - textSearch: remembers what was found in the pages' text, for a list that is filtered again and again.
    func matches(lowercasedQuery query: String, label: PageDisplayLabel?, textSearch: PageTextSearch? = nil) -> Bool {
        guard !query.isEmpty else { return true }

        if let label, label.matches(lowercasedQuery: query) { return true }
        if let fileName = originalFileName, fileName.lowercased().contains(query), !PageFilter.isMadeUpName(fileName) { return true }

        return textSearch?.finds(query, in: self) ?? textContains(query)
    }

    /// `plainText` is a stored column, so this never touches external storage. (Compared like this and not by lowercasing the text first, which took four times as long.)
    fileprivate func textContains(_ query: String) -> Bool {
        plainText.localizedCaseInsensitiveContains(query)
    }
}

/// Which pages the search text was found in. Looking through the text of a whole project takes tens of milliseconds for a few hundred pages, and with a search on it was done half a dozen times for every page turned: for Previous and Next, in the toolbar and in the menu bar, and for the list itself. A page is looked through again when its text has been written since.
///
/// Another query starts over, also one that only goes on from the last ("harbo" after "harb"). A page without the shorter one could still have the longer: the beginning of "find" isn't found in a text that has it with the ligature "ﬁ", all of it is. It isn't what made typing slow, either: about a tenth of the time, measured with 489 pages. Most of it went into the pages' names, over and over.
nonisolated final class PageTextSearch {
    private var query = ""
    private var results: [PersistentIdentifier: (written: Date, isFound: Bool)] = [:]

    func finds(_ query: String, in page: Page) -> Bool {
        if query != self.query {
            self.query = query
            results = [:]
        }
        // Read every time, also so that a view that asks is updated when the text is written.
        guard let written = page.plainTextUpdatedAt else { return page.textContains(query) }
        let id = page.persistentModelID
        if let result = results[id], result.written == written { return result.isFound }
        let isFound = page.textContains(query)
        results[id] = (written, isFound)
        return isFound
    }
}

// MARK: - Chapters

/// One thing the chapter filter can show: a chapter, or the pages in front of the first one.
nonisolated enum ChapterFilterKey: Hashable, Sendable {
    /// The untitled group at the top of the page list.
    case pagesBeforeFirstChapter
    /// A chapter, by the page that opens it (`ChapterSection.id`).
    case chapter(PersistentIdentifier)
}

nonisolated extension ChapterSection {
    /// What the chapter filter calls this section.
    var filterKey: ChapterFilterKey {
        mark == nil ? .pagesBeforeFirstChapter : .chapter(id)
    }
}

/// A row of the chapter filter panel.
nonisolated struct ChapterFilterOption: Identifiable, Equatable, Sendable {
    let id: ChapterFilterKey
    /// `nil` for the pages before the first chapter.
    let title: String?
    /// Every page of the chapter, whatever the other filters show of it.
    let pageCount: Int

    /// The title as a row, a menu, or VoiceOver shows it.
    var displayTitle: String {
        title ?? String(localized: "Before First Chapter", comment: "Chapter filter: the pages in front of the project's first chapter")
    }
}

/// What a chapter filter comes to for a project as it is now — what the filter control shows without knowing the pages.
nonisolated struct ChapterFilterSummary: Equatable, Sendable {
    /// Whether the project has a chapter to filter by.
    var hasChapters = false
    /// The chapters the page list is narrowed to, in order. Empty when it isn't narrowed.
    var shownTitles: [String] = []

    var isNarrowing: Bool { !shownTitles.isEmpty }

    /// "The River Bank" for one chapter, "3 chapters" for several; `nil` when the list isn't narrowed.
    var description: String? {
        switch shownTitles.count {
        case 0: nil
        case 1: shownTitles[0]
        default: String(localized: "\(shownTitles.count) chapters", comment: "How many chapters the page list is filtered to; always two or more")
        }
    }
}

nonisolated enum ChapterFilter {
    /// The panel's rows: the pages before the first chapter (when there are any), then every chapter. `sortedPages` is the whole project, in order.
    static func options(for sortedPages: [Page]) -> [ChapterFilterOption] {
        ChapterSections.sections(for: sortedPages).map {
            ChapterFilterOption(id: $0.filterKey, title: $0.title, pageCount: $0.pages.count)
        }
    }

    /// The part of `selected` that names something the project has now.
    static func effective(_ selected: Set<ChapterFilterKey>, among sections: [ChapterSection]) -> Set<ChapterFilterKey> {
        guard !selected.isEmpty else { return [] }
        return selected.intersection(sections.map(\.filterKey))
    }

    /// The pages of the selected chapters, in order. Every page when nothing (that still exists) is selected.
    static func pages(of sortedPages: [Page], in selected: Set<ChapterFilterKey>) -> [Page] {
        guard !selected.isEmpty else { return sortedPages }
        let chosen = ChapterSections.sections(for: sortedPages).filter { selected.contains($0.filterKey) }
        guard !chosen.isEmpty else { return sortedPages }
        return chosen.flatMap(\.pages)
    }

    static func summary(of selected: Set<ChapterFilterKey>, for sortedPages: [Page]) -> ChapterFilterSummary {
        let sections = ChapterSections.sections(for: sortedPages)
        var summary = ChapterFilterSummary(hasChapters: sections.contains { $0.mark != nil })
        let chosen = sections.filter { selected.contains($0.filterKey) }
        // Every chapter checked shows what none checked does.
        if !chosen.isEmpty, chosen.count < sections.count {
            summary.shownTitles = chosen.map { ChapterFilterOption(id: $0.filterKey, title: $0.title, pageCount: 0).displayTitle }
        }
        return summary
    }
}

// MARK: - Applying the filters

enum PageFilter {
    /// Whether a page's file name is only the one the import gives the pages of a PDF, which have none: "Page 12", its place in that PDF. Searching for a page doesn't look at it: "page" would find every page of the project, and "page 12" pages that are called something else here.
    nonisolated static func isMadeUpName(_ fileName: String) -> Bool {
        // "Page " in the app's language, from the same string the import uses.
        let beginning = PageDisplayLabel.wordBeforeNumber
        guard !beginning.isEmpty, fileName.hasPrefix(beginning), fileName.dropFirst(beginning.count).first?.isNumber == true else { return false }
        // Earlier imports wrote a thousands separator. After the number comes nothing, or which half of a separated scan it is ("Page 12 (1 of 2)"); a file of that name has its extension there ("Page 12.jpg").
        let rest = fileName.dropFirst(beginning.count).drop { $0.isNumber || $0 == "," || $0 == "." }
        return rest.isEmpty || rest.hasPrefix(" (")
    }

    /// Sorts a project's pages by page number and applies the chapter filter, the status filter and the search text.
    ///
    /// `pages` must be the whole project when `chapters` isn't empty: which chapter a page is in is a matter of the pages in front of it. `labels` is what those pages are called (`Document.pageLabels()`), only asked for when there is something to search for; without it they go by their place in the project. Every caller with a project passes it, or the search finds other pages than the ones the list names. `isSorted`: `pages` are in page order already (`Document.sortedPages`).
    static func apply(
        to pages: [Page],
        isSorted: Bool = false,
        option: PageFilterOption = .all,
        chapters: Set<ChapterFilterKey> = [],
        searchText: String = "",
        labels: @autoclosure () -> PageLabels? = nil,
        textSearch: PageTextSearch? = nil
    ) -> [Page] {
        let sorted = isSorted ? pages : pages.inPageOrder()
        let inChapters = ChapterFilter.pages(of: sorted, in: chapters)
        let byStatus = option == .all ? inChapters : inChapters.filter { option.matches($0) }

        let query = searchText.lowercased()
        guard !query.isEmpty else { return byStatus }
        // Asked for only when the query can be a page's name. Working the names of a project out takes longer than looking for a word in it.
        let labels = PageDisplayLabel.canBeSearched(byLowercasedQuery: query)
            ? labels() ?? PageLabels(total: pages.count, isNumbered: false, printed: [:])
            : nil
        return byStatus.filter { page in
            page.matches(lowercasedQuery: query, label: labels.map { $0[page.pageNumber] }, textSearch: textSearch)
        }
    }
}
