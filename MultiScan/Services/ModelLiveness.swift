//
//  ModelLiveness.swift
//  MultiScan
//
//  Whether a page or project someone is holding can still be read.
//
//  Reading a stored property of a deleted model crashes the app. Models get deleted while code waits: by the user, by an intent, or by a change from iCloud. So after every `await`, and before anything that runs later than the moment it was set up (an undo, a task, a callback), one of these is asked first.
//
//  ## Which one
//  - `isLive` knows what *this* context knows: the model is in a context and nobody has deleted it there. It costs nothing. It is enough where all deletions go through the same context, which is every deletion made on this device, because they are all made on the main context.
//  - `existsInStore` also asks the store. A row deleted by another device is gone from the store before the context has noticed: until then the model still has its context, `isDeleted` is still `false`, and reading a property that wasn't loaded yet crashes. What has been loaded can still be read, so it is mostly images, a page's stored text, layouts and the export cache that end the app: they are files of their own, read when they are asked for. It is one small query, so it belongs after a wait that can be long (reading a page, a download, the user answering a question) or in front of work that reads whole rows, and not inside a loop over a project's pages.
//  - **Such a loop** asks once, in front of it: `existsInStore` on the project, then `Document.refetchWithPages()`. After that the project's list no longer has the pages that are gone from the store, nor do the pages have their deleted illustrations (tried on macOS 27.4). That holds until the next `await`.
//  - **Unless it has a change that isn't saved yet**, and many commands leave the saving to autosave, which can take a quarter of a minute: such an object is left as it is when it is looked up again. The project then goes on listing the deleted pages, and the page its deleted illustrations. A loop that reads or changes whole pages goes over `Document.pagesInStore()`, and asks each illustration by itself (`TextExporter.captures(of:)`).
//

import Foundation
import SwiftData

nonisolated extension PersistentModel {
    /// The model is in a context and hasn't been deleted there. See the top of the file for when this is enough.
    var isLive: Bool {
        modelContext != nil && !isDeleted
    }

    /// `isLive`, and the store still has the row. `true` for a model that was inserted but not saved yet, which only its context knows about. `false` when the store can't be asked.
    var existsInStore: Bool {
        guard isLive, let modelContext else { return false }
        let id = persistentModelID
        guard !id.isTemporary else { return true }
        var descriptor = FetchDescriptor<Self>(predicate: #Predicate { $0.persistentModelID == id })
        // The store alone. Asked together with what isn't saved yet, the answer is yes for any model with an unsaved change, whether its row is there or not (macOS 27.4).
        descriptor.includePendingChanges = false
        return ((try? modelContext.fetchCount(descriptor)) ?? 0) > 0
    }
}

nonisolated extension Document {
    /// The project's pages that the store still has, looked up again, whatever isn't saved yet. **For reading or changing whole pages, use this list and not `pages`.** For the moment something is done with them, not for a view's body: a page with an unsaved change costs two queries of its own, because the answer about all pages counts it as there and leaves it as it is (macOS 27.4).
    func pagesInStore() -> [Page] {
        guard modelContext != nil else { return unwrappedPages }
        refetch()
        return lightweightPages().filter { page in
            guard page.hasChanges else { return true }
            guard page.existsInStore else { return false }
            // By itself: only then does such a page find the file that a long text is in now.
            page.refetch()
            return true
        }
    }
}
