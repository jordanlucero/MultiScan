//
//  PageInsertion.swift
//  MultiScan
//
//  Where "Insert Pages Before" and "Insert Pages After" put their pages (iPhone and iPad).
//
//  It is the page that is remembered, not its number, until the new pages really go in. The photo picker or the file browser can be open for a long time, the addition then waits for its files to be read and for imports ahead of it, and an import that is still separating scans, or a deletion on another device, gives the pages other numbers meanwhile. The pages then went in one place too early for every scan that had been separated in front of them.
//

import Foundation
import SwiftData

struct PageInsertion {
    enum Side {
        case before, after
    }

    let side: Side
    let pageID: PersistentIdentifier
    /// Whether the page was one half of a scan when it was chosen.
    private let wasSeparated: Bool

    init(_ side: Side, _ page: Page) {
        self.side = side
        pageID = page.persistentModelID
        wasSeparated = page.isSeparated
    }

    /// Where that is now: the number of the page to insert after, or 0 for the beginning of the project. `nil` when the page is gone. The new pages then go at the end.
    func place(in document: Document) -> Int? {
        let pages = document.sortedPages
        guard var index = pages.firstIndex(where: { $0.persistentModelID == pageID }) else { return nil }
        switch side {
        case .before:
            index -= 1
        case .after:
            // Separated since: it is the first half now, and the second belongs to it. (Someone who chose the first half of a separated scan meant the place between the two.)
            if !wasSeparated, let scan = pages[index].sharedScan {
                while index + 1 < pages.count, pages[index + 1].sharedScan === scan { index += 1 }
            }
        }
        return index >= 0 ? pages[index].pageNumber : 0
    }
}
