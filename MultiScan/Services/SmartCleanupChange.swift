//
//  SmartCleanupChange.swift
//  MultiScan
//
//  What a cleanup of several pages did to their text, as something undo and redo can go back and forth over.
//
//  Such a cleanup can take a line from every page of a project with one click, and it asks nothing first, because it can be taken back: `SmartCleanupModel.apply` returns one of these, and `NavigationState.registerCleanup` makes it **one** action of the window's undo manager, however many pages it covers.
//
//  ## Why it isn't a `PageTextReplacement`
//  Recognize Text Again replaces a whole reading of one page, so undoing it also brings back the review mark, the engine and the Vision layout. A cleanup only takes words away. A page marked as reviewed since stays reviewed. And hundreds of pages have to go back at once: here the export cache and the store are written once for all of them, not once for each.
//
//  ## Undoing says which way it goes
//  Undo and redo can be chosen in the window and in the editor, and the two histories don't follow each other: undone in the window, a cleanup is still the first entry in the history of an editor whose page had been edited and was left alone. An undo that only turned around what was done last would do the cleanup again there, on every other page. So `toggle` is told whether it is an undo. That one then takes back what is left to take back: the editor's page.
//
//  ## A page that was edited since stays as it is
//  Going back means putting a page's earlier text over the one it has. That is only done where the page still has exactly what the cleanup left there (or, for redo, what the undo put back). Otherwise what was typed since would be lost. That includes what was typed on another device, so the pages are looked up in the store first (`Document.pagesInStore()`). Both texts of every page are kept for that. They are the stored data, a few kilobytes a page: 5 MB for 500 full pages, both texts together.
//

import Foundation
import SwiftData

final class SmartCleanupChange {
    /// A page's text as it is stored, and whether it counted as edited by hand.
    struct StoredText {
        let richTextData: Data?
        let plainText: String
        let isEdited: Bool

        init(of page: Page) {
            richTextData = page.richTextData
            plainText = page.plainText
            isEdited = page.isTextEditedSinceRead
        }
    }

    struct PageChange {
        let pageID: PersistentIdentifier
        let before: StoredText
        let after: StoredText
    }

    /// The command's name, for "Undo …" / "Redo …".
    let actionName: String
    let pages: [PageChange]
    /// Whether the pages hold what the cleanup wrote. `false` while it is undone.
    private(set) var isInEffect = true

    init(actionName: String, pages: [PageChange]) {
        self.actionName = actionName
        self.pages = pages
    }

    func covers(_ page: Page) -> Bool {
        let id = page.persistentModelID
        return pages.contains { $0.pageID == id }
    }

    /// Undoes the cleanup (`undoing`), or does it again. An editor that shows one of the pages saves first and starts over afterwards (`NavigationState` sees to both).
    /// - Parameter currentIdentity: the identity a page has now. One that was deleted and brought back has a new one.
    /// - Returns: the pages whose text was swapped. Pages that are gone or were edited since aren't among them. When there are none, nothing has changed.
    func toggle(undoing: Bool, in document: Document, currentIdentity: (PersistentIdentifier) -> PersistentIdentifier) -> [Page] {
        guard document.existsInStore else { return [] }
        let pagesByID = Dictionary(document.pagesInStore().map { ($0.persistentModelID, $0) }, uniquingKeysWith: { first, _ in first })
        var swapped: [Page] = []
        for change in pages {
            guard let page = pagesByID[currentIdentity(change.pageID)], page.isLive else { continue }
            let (current, other) = undoing ? (change.after, change.before) : (change.before, change.after)
            guard current.isStill(on: page) else { continue }
            other.write(to: page)
            swapped.append(page)
        }
        guard !swapped.isEmpty else { return [] }

        isInEffect = !undoing
        TextExportCacheService.replaceEntries(for: swapped, in: document)
        document.lastModified = Date()
        document.modelContext?.saveOrReport()
        return swapped
    }
}

extension SmartCleanupChange.StoredText {
    /// Whether `page` has this text and nothing else.
    func isStill(on page: Page) -> Bool {
        guard let richTextData, let stored = page.richTextData else {
            return richTextData == page.richTextData && plainText == page.plainText
        }
        return richTextData == stored || Self.isSameText(richTextData, stored)
    }

    /// Whether two pieces of stored text say the same in the same formatting. Something typed and taken back again leaves other bytes behind: the editor writes the whole page anew, from the display font. So both are compared the way they come out of the editor. Illustrations and tables are compared by what they refer to, because the files an RTFD package holds aren't the same from one time to the next.
    static func isSameText(_ first: Data, _ second: Data) -> Bool {
        guard let first = RichTextArchiver.decodedText(from: first), let second = RichTextArchiver.decodedText(from: second),
              first.string == second.string else { return false }
        func asSaved(_ text: NSAttributedString) -> Data? {
            RichTextArchiver.rtfData(from: RichTextArchiver.normalizedForStorage(RichTextArchiver.normalizedForDisplay(text)))
        }
        func attachments(_ text: NSAttributedString) -> [InlineAttachmentKind] {
            var kinds: [InlineAttachmentKind] = []
            InlineAttachments.enumerateAttachments(in: text) { attachment, _ in kinds.append(InlineAttachments.kind(of: attachment)) }
            return kinds
        }
        guard let firstSaved = asSaved(first), firstSaved == asSaved(second) else { return false }
        let kinds = attachments(first)
        // A picture from elsewhere can't be told from another one.
        return kinds == attachments(second) && !kinds.contains(.image) && !kinds.contains(.unknown)
    }

    /// Puts the text back as it was, to the byte.
    fileprivate func write(to page: Page) {
        page.richTextData = richTextData
        page.plainText = plainText
        // Each page gets a moment of its own: with one date for all of them, pages that trade places afterwards would look unchanged to everything that goes by `TextExportCacheService.fingerprints(of:)`.
        let now = Date()
        page.lastModified = now
        page.plainTextUpdatedAt = now
        // The row changed now. What is kept is whether the text had been edited by hand since it was read.
        if isEdited {
            page.createdAt = min(page.createdAt, now.addingTimeInterval(-3))
        } else {
            page.markTextAsRead()
        }
    }
}
