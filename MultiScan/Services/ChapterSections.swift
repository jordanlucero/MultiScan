//
//  ChapterSections.swift
//  MultiScan
//
//  Chapters as the user sees them: the page list cut into sections, one per chapter mark.
//
//  ## Storage vs. presentation
//  What is *stored* is a mark on a page: `Page.sectionTitle` says "a chapter starts here". What is *shown* (thumbnail sidebar, iPhone page grid, Digest, exports) is a list of sections — a titled, collapsible group of pages per mark, plus an untitled leading group for pages before the first mark. `sections(for:)` derives one from the other.
//
//  ## Reordering treats chapters as containers
//  When pages are dragged (or moved with Move Page Up/Down), a chapter behaves like the section the user is looking at, not like a property of its first page:
//  - a page dropped into a chapter joins that chapter, including at its very top;
//  - dragging a chapter's first page somewhere else moves *that page*, and the chapter stays where it is — its next page becomes the one carrying the mark;
//  - Move Page Up on a chapter's first page hops it over the header into the end of the previous chapter (and Move Page Down the other way).
//  So a one-page move is a one-page move. The alternative — the mark travels with the page — makes dragging a chapter's opening page drag the whole chapter boundary along, re-homing every page in between; and dropping a page just past a *collapsed* chapter would land it inside that chapter, out of sight.
//
//  `applyingMove` computes the result (new page order + which page carries each mark); `NavigationState` applies it, with undo restoring both the order and the marks. A chapter whose last page is moved out has no page left to carry its mark and goes away with it (undo brings it back).
//
//  Pure, `nonisolated`, unit-tested (`ChapterSectionTests`).
//

import Foundation
import SwiftData

/// A chapter mark as stored on a page.
nonisolated struct ChapterMark: Equatable, Sendable {
    var title: String
    var isAutomatic: Bool
}

nonisolated extension Page {
    /// The chapter mark this page carries, or `nil` when no chapter starts here. An empty title is no mark.
    ///
    /// The way to read and write a mark: its title and `sectionTitleIsAutomatic` always change together. (Code that only asks whether a chapter starts here can look at `sectionTitle`, which `Document.lightweightPages()` has loaded.) Only what differs is written, so putting the same mark on a page doesn't count as changing it.
    var chapterMark: ChapterMark? {
        get {
            guard let sectionTitle, !sectionTitle.isEmpty else { return nil }
            return ChapterMark(title: sectionTitle, isAutomatic: sectionTitleIsAutomatic)
        }
        set {
            let mark = newValue.flatMap { $0.title.isEmpty ? nil : $0 }
            if sectionTitle != mark?.title { sectionTitle = mark?.title }
            let isAutomatic = mark?.isAutomatic ?? false
            if sectionTitleIsAutomatic != isAutomatic { sectionTitleIsAutomatic = isAutomatic }
        }
    }
}

/// One section of the page list: a chapter and its pages (or the untitled pages before the first chapter).
nonisolated struct ChapterSection: Identifiable {
    /// The page that opens the section. It isn't among `pages` when a filter hides it.
    let openingPage: Page
    /// `nil` for the leading, untitled group.
    var mark: ChapterMark?
    var pages: [Page]

    /// The opening page's identity. This is also the reorder collection identifier SwiftUI hands back for a drop into this section, and the key for its collapsed state.
    var id: PersistentIdentifier { openingPage.persistentModelID }

    var title: String? { mark?.title }

    /// Whether the section's pages are folded away, given the folded chapters (`NavigationState.collapsedChapters`). Only a section with a header can be: the fold state is kept by first page, and a page can stop opening a chapter while it is in there (its mark removed, or handed on by a move) — the leading, untitled group then had its pages hidden and nothing on screen to bring them back.
    func isFolded(in collapsed: Set<PersistentIdentifier>) -> Bool {
        mark != nil && collapsed.contains(id)
    }
}

/// How much of a chapter has been reviewed — what its header's badge shows.
nonisolated struct ChapterReviewProgress: Equatable, Sendable {
    /// Every page of the chapter, whatever the list's filter is showing of it.
    var pageCount = 0
    var unreviewedCount = 0

    var isFullyReviewed: Bool { unreviewedCount == 0 }
}

nonisolated enum ChapterSections {

    // MARK: Naming a new chapter

    /// The number a chapter starting on `page` goes by until it has a name: one more than the chapters that begin before it, whatever those are called. (`pages` in order.)
    static func defaultChapterNumber(forChapterStartingAt page: Page, in pages: [Page]) -> Int {
        var earlier = 0
        for candidate in pages {
            if candidate.persistentModelID == page.persistentModelID { break }
            if let title = candidate.sectionTitle, !title.isEmpty { earlier += 1 }
        }
        return earlier + 1
    }

    /// "Chapter 3": what a chapter is called from the moment it is marked, so the mark exists before anything has been typed.
    static func defaultTitle(forChapterNumber number: Int) -> String {
        String(localized: "Chapter \(number)", comment: "Default title of a newly marked chapter; the number counts the chapters before it")
    }

    // MARK: Review progress

    /// Each chapter's review progress, by the page that opens it (`ChapterSection.id`), counted over *all* of the project's pages in order — not over what a filter leaves of them, which is what the lists' own sections hold.
    static func reviewProgress(for pages: [Page]) -> [PersistentIdentifier: ChapterReviewProgress] {
        var result: [PersistentIdentifier: ChapterReviewProgress] = [:]
        var current: PersistentIdentifier?
        for page in pages {
            if let title = page.sectionTitle, !title.isEmpty { current = page.persistentModelID }
            guard let current else { continue }
            result[current, default: ChapterReviewProgress()].pageCount += 1
            if !page.isDone { result[current, default: ChapterReviewProgress()].unreviewedCount += 1 }
        }
        return result
    }

    // MARK: Sections

    /// Splits an ordered page list into sections: a page with a `sectionTitle` starts a new one; pages before the first chapter form an untitled leading section.
    static func sections(for pages: [Page]) -> [ChapterSection] {
        var sections: [ChapterSection] = []
        for page in pages {
            if let mark = page.chapterMark {
                sections.append(ChapterSection(openingPage: page, mark: mark, pages: [page]))
            } else if sections.isEmpty {
                sections.append(ChapterSection(openingPage: page, mark: nil, pages: [page]))
            } else {
                sections[sections.count - 1].pages.append(page)
            }
        }
        return sections
    }

    /// The sections of a filtered list: `pages` is the whole project, in order, and `shown` what the filters leave of it. A chapter with nothing to show is left out.
    ///
    /// Which chapter a page is in is a matter of the pages in front of it, so the filter comes second. Made from the pages that are shown, a chapter whose first page is hidden would lose its header, and the rest of it would be listed under the chapter before.
    static func sections(for pages: [Page], showing shown: [Page]) -> [ChapterSection] {
        let all = sections(for: pages)
        guard shown.count < pages.count else { return all }
        let shownIDs = Set(shown.map(\.persistentModelID))
        return all.compactMap { section in
            var section = section
            section.pages.removeAll { !shownIDs.contains($0.persistentModelID) }
            return section.pages.isEmpty ? nil : section
        }
    }

    /// The outcome of a move: the pages in their new order, and the mark each chapter-opening page should carry (pages not listed carry none).
    struct Arrangement {
        var pages: [Page]
        var marks: [PersistentIdentifier: ChapterMark]
        /// Section identity before → after, for sections whose first page changed (so collapsed state can follow the chapter).
        var renamedSections: [PersistentIdentifier: PersistentIdentifier]
    }

    /// Moves `movingIDs` into the section `destinationSectionID` — in front of `targetID`, or to the section's end when `targetID` is nil or isn't in that section. An unknown section falls back to the section containing the target, then to the last section.
    static func applyingMove(
        of movingIDs: [PersistentIdentifier],
        toSection destinationSectionID: PersistentIdentifier?,
        before targetID: PersistentIdentifier?,
        in sections: [ChapterSection]
    ) -> Arrangement {
        let moving = Set(movingIDs)
        // Moving pages keep their relative document order.
        let movingPages = sections.flatMap(\.pages).filter { moving.contains($0.persistentModelID) }

        let destinationIndex = sections.firstIndex { $0.id == destinationSectionID }
            ?? targetID.flatMap { target in sections.firstIndex { $0.pages.contains { $0.persistentModelID == target } } }
            ?? max(sections.count - 1, 0)

        var updated = sections
        for index in updated.indices {
            updated[index].pages.removeAll { moving.contains($0.persistentModelID) }
        }
        if updated.indices.contains(destinationIndex) {
            let insertAt = targetID.flatMap { target in
                updated[destinationIndex].pages.firstIndex { $0.persistentModelID == target }
            } ?? updated[destinationIndex].pages.count
            updated[destinationIndex].pages.insert(contentsOf: movingPages, at: insertAt)
        }
        return arrangement(of: updated)
    }

    /// Moves each of `pageIDs` a single visual slot up (`offset` < 0) or down — within its section, or across the neighboring header when it sits at the section's edge — the way a selection moves in any list: the pages keep their order, and one that has nowhere to go — it is at the end of the project, or right behind another moving page that is — stays where it is while the rest close up to it. `nil` when none of them can move.
    static func applyingStep(of pageIDs: [PersistentIdentifier], by offset: Int, in sections: [ChapterSection]) -> Arrangement? {
        guard offset != 0 else { return nil }
        let moving = Set(pageIDs)
        // In the direction of travel, front first: by the time a page is looked at, a moving page still in front of it is one that couldn't go any further.
        let inOrder = sections.flatMap(\.pages).map(\.persistentModelID).filter(moving.contains)
        let order = offset < 0 ? inOrder : inOrder.reversed()

        var updated = sections
        var movedAny = false
        for pageID in order {
            guard let sectionIndex = updated.firstIndex(where: { $0.pages.contains { $0.persistentModelID == pageID } }),
                  let pageIndex = updated[sectionIndex].pages.firstIndex(where: { $0.persistentModelID == pageID }) else { continue }
            if offset < 0 {
                if pageIndex > 0 {
                    guard !moving.contains(updated[sectionIndex].pages[pageIndex - 1].persistentModelID) else { continue }
                    updated[sectionIndex].pages.swapAt(pageIndex, pageIndex - 1)
                } else if sectionIndex > 0 {
                    let page = updated[sectionIndex].pages.remove(at: pageIndex)
                    updated[sectionIndex - 1].pages.append(page)
                } else {
                    continue
                }
            } else {
                if pageIndex < updated[sectionIndex].pages.count - 1 {
                    guard !moving.contains(updated[sectionIndex].pages[pageIndex + 1].persistentModelID) else { continue }
                    updated[sectionIndex].pages.swapAt(pageIndex, pageIndex + 1)
                } else if sectionIndex < updated.count - 1 {
                    let page = updated[sectionIndex].pages.remove(at: pageIndex)
                    updated[sectionIndex + 1].pages.insert(page, at: 0)
                } else {
                    continue
                }
            }
            movedAny = true
        }
        return movedAny ? arrangement(of: updated) : nil
    }

    /// Whether `applyingStep` would move any of `pageIDs`, for a menu that is drawn again and again while hundreds of pages are selected: one look at each page, where making the move looks for each of them in the whole project.
    ///
    /// Only pages that are already packed against the project's edge have nowhere to go: all of them in the first section, at its very top (or in the last, at its end). Any other has a page that stays, or a chapter's header, to pass. So a whole project of several chapters can still be moved.
    static func canStep(_ pageIDs: [PersistentIdentifier], by offset: Int, in sections: [ChapterSection]) -> Bool {
        guard offset != 0, let edge = offset < 0 ? sections.first : sections.last else { return false }
        let moving = Set(pageIDs)
        // Counted among the pages there are: one that was deleted meanwhile can still be selected.
        let count = sections.reduce(0) { $0 + $1.pages.count { moving.contains($0.persistentModelID) } }
        guard count > 0 else { return false }
        guard count <= edge.pages.count else { return true }
        let packed = offset < 0 ? edge.pages.prefix(count) : edge.pages.suffix(count)
        return !packed.allSatisfy { moving.contains($0.persistentModelID) }
    }

    /// Flattens sections back to a page order, with each surviving chapter's mark on its (possibly new) first page.
    private static func arrangement(of sections: [ChapterSection]) -> Arrangement {
        var marks: [PersistentIdentifier: ChapterMark] = [:]
        var renamed: [PersistentIdentifier: PersistentIdentifier] = [:]
        for section in sections {
            guard let first = section.pages.first else { continue }
            if let mark = section.mark { marks[first.persistentModelID] = mark }
            if first.persistentModelID != section.id { renamed[section.id] = first.persistentModelID }
        }
        return Arrangement(pages: sections.flatMap(\.pages), marks: marks, renamedSections: renamed)
    }

    /// The marks currently on `pages`, in the shape `Arrangement.marks` uses.
    static func marks(of pages: [Page]) -> [PersistentIdentifier: ChapterMark] {
        var marks: [PersistentIdentifier: ChapterMark] = [:]
        for page in pages {
            if let mark = page.chapterMark { marks[page.persistentModelID] = mark }
        }
        return marks
    }
}
