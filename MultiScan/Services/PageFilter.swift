//
//  PageFilter.swift
//  MultiScan
//
//  Single source of truth for narrowing a project's pages by review status, by chapter, and by free text. Shared by the thumbnail sidebar, the vertical size class' page grid, the View ▸ Filter By Status menu, and NavigationState's filter-aware page navigation.
//
//  ## Three filters, applied together
//  - **Status** (`PageFilterOption`): `NavigationState.activeStatusFilter`.
//  - **Chapters** (`ChapterFilterKey`): which chapters' pages are listed (`NavigationState.chapterFilter`). **Nothing selected means every chapter** — checking a chapter in the panel narrows the list to it, checking more adds them; that is the direct way to "search within just this chapter".
//  - **Text**: the search field.
//  A page is listed when it passes all three. **All three belong to the open project**: they are session state of its `NavigationState` (the text is typed in each list and mirrored there), gone when the project closes, and never carried into another project.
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

    var label: LocalizedStringResource {
        switch self {
        case .all: "All"
        case .done: "Reviewed"
        case .notDone: "Not Reviewed"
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
    /// Whether this page matches a free-text query. Matches the page number (either as a bare numeral or via the localized "Page N" label), the original filename, and the recognized text — all case-insensitively.
    ///
    /// `query` must already be lowercased; callers filtering a whole document lowercase once.
    func matches(lowercasedQuery query: String) -> Bool {
        guard !query.isEmpty else { return true }

        if String(pageNumber).contains(query) { return true }
        if String(localized: "Page \(pageNumber)").lowercased().contains(query) { return true }
        if let fileName = originalFileName?.lowercased(), fileName.contains(query) { return true }

        // `plainText` is a stored column, so this never touches external storage.
        return plainText.lowercased().contains(query)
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
    /// Sorts a project's pages by page number and applies the chapter filter, the status filter and the search text.
    ///
    /// `pages` must be the whole project when `chapters` isn't empty: which chapter a page is in is a matter of the pages in front of it.
    static func apply(
        to pages: [Page],
        option: PageFilterOption = .all,
        chapters: Set<ChapterFilterKey> = [],
        searchText: String = ""
    ) -> [Page] {
        let sorted = pages.sorted { $0.pageNumber < $1.pageNumber }
        let inChapters = ChapterFilter.pages(of: sorted, in: chapters)
        let byStatus = option == .all ? inChapters : inChapters.filter { option.matches($0) }

        let query = searchText.lowercased()
        guard !query.isEmpty else { return byStatus }
        return byStatus.filter { $0.matches(lowercasedQuery: query) }
    }
}
