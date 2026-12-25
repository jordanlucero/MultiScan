//
//  PageLabelBook.swift
//  MultiScan
//
//  What the pages of the open project are called, worked out once and kept until something about it changes.
//
//  Where numbers are detected, one page's name depends on the numbers of all the others (`PageNumbering.detectedLabels`), so asking for one name works out all of them. The sidebar, the text panel's header, the picture's name for VoiceOver and the announcement of a new page each did that, six times in all for every page turned: a sixth of what a page turn took in a book of 489 pages, and growing with the pages. Turning a page changes none of it.
//
//  ## How it knows
//  Whatever `Document.pageLabels()` reads is watched while it is worked out (Observation), so a change to any of it, made on the main context, throws the labels away: a page added, deleted or moved, a number found or set, the numbering switched. Whoever asked is told, as if it had read those things itself.
//
//  ⚠️ **Not what iCloud brings.** That goes into the store, and the objects are brought up to date without a word to anybody (ProjectLibrary.swift). `NavigationState.pagesDidChange()` is called whenever that has happened to the open project's pages, and calls `forget()`. Code that looks the pages up again by itself, for what may have changed in the store, has to go that way too.
//

import Foundation
import Observation
import SwiftData

@Observable
final class PageLabelBook {
    /// Moves when the labels are thrown away. Read by whoever asks for them, so that they ask again.
    private var edition = 0
    /// The labels, and the project they are of. Values only: nothing here can keep a page.
    @ObservationIgnored private var kept: (project: PersistentIdentifier, labels: PageLabels)?

    /// `document.pageLabels()`, worked out only if it isn't known. `document` is one of the main context.
    func labels(of document: Document) -> PageLabels {
        _ = edition
        let project = document.persistentModelID
        if let kept, kept.project == project { return kept.labels }

        let labels = withObservationTracking {
            document.pageLabels()
        } onChange: { [weak self] in
            // Told just before the change, on the thread that makes it. What asks again does so when it is made.
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.forget() }
            } else {
                Task { @MainActor in self?.forget() }
            }
        }
        kept = (project, labels)
        return labels
    }

    /// Throws the labels away.
    func forget() {
        guard kept != nil else { return }
        kept = nil
        edition += 1
    }
}
