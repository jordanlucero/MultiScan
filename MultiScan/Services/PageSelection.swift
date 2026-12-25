//
//  PageSelection.swift
//  MultiScan
//
//  The pages chosen in a page list (thumbnail sidebar, iPhone page grid) when a command is to act on several at once.
//
//  ## Two things, kept apart
//  - **The page on screen** is `NavigationState.currentPageNumber`, as before. With nothing else chosen, every command acts on it.
//  - **The selection** is this: a set of pages a command acts on *instead*. `NavigationState.actionPages` is the one place that says which it is.
//
//  ## How a selection is made, per platform
//  - **Mac**: the way the Finder does it. A click shows a page and ends any selection; ⌘-click adds a page or takes it out; ⇧-click selects from the last page clicked through the one clicked now. There is no mode. A selection made this way is always two or more pages and includes the page on screen — one page selected *is* the page on screen (`NavigationState.settleSelection`). Without the pointer: Add to Selection and Remove from Selection, in a page's menu and among its accessibility actions, do what a ⌘-click does (`PageSelectionStep`), and ⇧ with the arrow keys moves the end of a range by a page (`NavigationState.stepThroughList`).
//  - **iPhone and iPad**: a Select mode (`isSelecting`), as in Photos and Files. While it is on, a tap selects or deselects instead of showing the page, any number of pages can be selected (none, too), and the list shows a bar with what can be done with them. SwiftUI has no way to read ⌘ or ⇧ with a tap on iOS (`Gesture.modifiers` and `onModifierKeysChanged` are unavailable there), so there is no modifier-click on iPad.
//
//  Session state: it belongs to the review view's `NavigationState`, is never stored, and never outlives what shows it: a list that goes away ends it, and a page the list stops showing, because of a filter or because its chapter was folded, is no longer selected. A selection nobody can see must not be what Delete acts on.
//
//  The rules themselves (`toggle`, `selectRange`, `prune`) are plain set operations on identifiers, tested in `PageSelectionTests`.
//

import Foundation
import SwiftData
import CoreTransferable
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

/// The modifier keys that change what a click on a page does.
nonisolated struct PageClickModifiers: OptionSet, Sendable {
    let rawValue: Int

    /// Adds the page to the selection, or takes it out.
    static let command = PageClickModifiers(rawValue: 1 << 0)
    /// Selects every page from the last one clicked through this one.
    static let shift = PageClickModifiers(rawValue: 1 << 1)

    /// The keys that are down as a click is handled. Always none on iOS, which offers no way to ask (see the file comment).
    @MainActor static var current: PageClickModifiers {
        #if os(macOS)
        let flags = NSEvent.modifierFlags
        var result: PageClickModifiers = []
        if flags.contains(.command) { result.insert(.command) }
        if flags.contains(.shift) { result.insert(.shift) }
        return result
        #else
        []
        #endif
    }
}

@Observable
final class PageSelection {
    /// The selected pages. Empty means "no selection": commands act on the page on screen.
    private(set) var ids: Set<PersistentIdentifier> = []

    /// Select mode (iPhone, iPad): taps select instead of showing a page. Never set on the Mac.
    private(set) var isSelecting = false

    /// Where a ⇧-click's range starts: the page clicked last without Shift.
    @ObservationIgnored private(set) var anchor: PersistentIdentifier?

    var isEmpty: Bool { ids.isEmpty }
    var count: Int { ids.count }

    func contains(_ id: PersistentIdentifier) -> Bool {
        ids.contains(id)
    }

    // MARK: Select mode

    /// Enters Select mode, with `id` selected when the mode is entered from a page ("Select" in its menu).
    func begin(with id: PersistentIdentifier? = nil) {
        if !isSelecting { isSelecting = true }
        if let id {
            insert(id)
            anchor = id
        }
    }

    /// Leaves Select mode and drops the selection.
    func end() {
        if isSelecting { isSelecting = false }
        clear()
    }

    // MARK: Changing the selection

    /// Drops the selection (Select mode, if it is on, stays on). Writes only when there is something to drop: observers are told of every assignment.
    func clear() {
        if !ids.isEmpty { ids = [] }
        anchor = nil
    }

    func insert(_ id: PersistentIdentifier) {
        if !ids.contains(id) { ids.insert(id) }
    }

    /// Selects `id` or deselects it, and makes it the start of the next ⇧-click's range.
    func toggle(_ id: PersistentIdentifier) {
        if ids.contains(id) {
            ids.remove(id)
        } else {
            ids.insert(id)
        }
        anchor = id
    }

    /// Replaces the selection.
    func set(_ newIDs: some Sequence<PersistentIdentifier>) {
        let updated = Set(newIDs)
        if ids != updated { ids = updated }
    }

    /// Where the next ⇧-click's range starts.
    func setAnchor(_ id: PersistentIdentifier?) {
        anchor = id
    }

    /// ⇧-click: the selection becomes every page from the anchor through `id`, in `order` (the pages as the list shows them). The anchor stays where it is, so a second ⇧-click changes the far end of the same range. With no usable anchor — nothing clicked yet, or the page it named is no longer in the list — `fallbackAnchor` starts the range; with neither, `id` alone is selected.
    func selectRange(to id: PersistentIdentifier, in order: [PersistentIdentifier], fallbackAnchor: PersistentIdentifier? = nil) {
        let start = [anchor, fallbackAnchor].compactMap { $0 }.first { order.contains($0) }
        guard let start, let from = order.firstIndex(of: start), let to = order.firstIndex(of: id) else {
            set([id])
            anchor = id
            return
        }
        set(order[min(from, to)...max(from, to)])
        anchor = start
    }

    /// Forgets selected pages that are not among `existing` — deleted, or no longer in the list (a filter, a search, a folded chapter).
    func prune(to existing: Set<PersistentIdentifier>) {
        guard !ids.isSubset(of: existing) else { return }
        ids = ids.intersection(existing)
        if let anchor, !existing.contains(anchor) { self.anchor = nil }
    }
}

// MARK: - Dragging pages

/// What a page drag carries inside the page list. It exists for `dragContainer`, which is what tells SwiftUI's reorder container about the selection: with it, picking up a selected page picks up every selected page, as one stack with a count (see `ThumbnailPageList`).
///
/// The payload is a private type nothing else accepts — a page of the list is not something to drop on another app, or into the page's own text. Declared in `Info.plist`.
nonisolated struct PageDragItem: Identifiable, Codable, Sendable, Transferable {
    let id: PersistentIdentifier

    static let contentTypeIdentifier = "co.jservices.multiscan.page-reference"
    static var contentType: UTType { UTType(contentTypeIdentifier) ?? UTType(exportedAs: contentTypeIdentifier) }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: contentType)
    }
}
