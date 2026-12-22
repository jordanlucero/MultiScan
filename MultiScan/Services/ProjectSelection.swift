//
//  ProjectSelection.swift
//  MultiScan
//
//  The projects chosen on Home when a command is to act on several at once: delete them, export their text together, combine them into one project.
//
//  ## How a selection is made, per platform
//  - **Mac**: the way the Finder does it, with no mode. A click selects a project (a double-click still opens it); ⌘-click adds a project or takes it out; ⇧-click selects from the last project clicked through the one clicked now; dragging from the empty space around the cards draws a selection rectangle; a click on empty space ends the selection.
//  - **iPhone and iPad**: a Select mode, as in Photos and Files — "Select" in the top bar. While it is on, a tap selects or deselects instead of opening, and a finger dragged sideways across the cards selects every project it passes. With a keyboard attached, ⌘- and ⇧-tap work as on the Mac (and turn the mode on); with a pointer, so does a selection rectangle drawn from empty space. ⚠️ The keyboard and pointer parts have not been tried on an iPad yet: the simulator had neither.
//
//  What can be done with the selection is one menu (`ProjectSelectionMenuItems`): the "…" button that Home's toolbar shows while projects are selected (the Mac) or Select mode is on (iOS), and the context menu of a selected card.
//
//  Session state of `HomeView`: never stored, and gone when a project is opened.
//
//  The rules are the page lists' — a set of identifiers, an anchor for ⇧, a Select mode — so the type is theirs too (`PageSelection`, tested in `PageSelectionTests`).
//

import Foundation
import SwiftData
import CoreGraphics

/// The projects selected on Home. See the file comment; the operations are `PageSelection`'s.
typealias ProjectSelection = PageSelection

/// What Home's grid knows about itself for hit-testing: where each card is, in the grid's own coordinate space (`space`), and — on iOS — which keys were down when the last touch began.
///
/// Deliberately not observable: it is written as cards are laid out and read only when a selection rectangle or a drag asks what is under it. Nothing is drawn from it.
final class ProjectGridGeometry {
    /// The name of the coordinate space the frames are in: the grid's scrolling content.
    nonisolated static let space = "homeProjectGrid"

    private var frames: [PersistentIdentifier: CGRect] = [:]

    /// iOS: the modifier keys held as the latest touch went down (a hardware keyboard). Always empty on the Mac, which asks `PageClickModifiers.current` at the click instead.
    var touchModifiers: PageClickModifiers = []

    func setFrame(_ frame: CGRect, for id: PersistentIdentifier) {
        frames[id] = frame
    }

    /// Forgets cards that are no longer among `existing` (deleted, combined away).
    func prune(to existing: some Sequence<PersistentIdentifier>) {
        let existing = Set(existing)
        frames = frames.filter { existing.contains($0.key) }
    }

    /// The projects whose cards `rect` touches.
    func ids(intersecting rect: CGRect) -> Set<PersistentIdentifier> {
        Set(frames.lazy.filter { $0.value.intersects(rect) }.map(\.key))
    }

    /// The project whose card is at `point`, if one is.
    func id(at point: CGPoint) -> PersistentIdentifier? {
        frames.first { $0.value.contains(point) }?.key
    }
}

/// The rectangle between the two corners of a drag.
nonisolated func selectionRectangle(from start: CGPoint, to end: CGPoint) -> CGRect {
    CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
}

/// A drag across the cards in Select mode (iOS): every project from the one the drag began on through the one under the finger is selected — or deselected, when the drag began on a selected project (as in Photos).
///
/// A value so the rule can be tested: `selection(reaching:)` is the whole of it.
nonisolated struct ProjectDragSelection: Sendable {
    /// The projects in the order the grid shows them.
    let order: [PersistentIdentifier]
    /// What was selected when the drag began.
    let base: Set<PersistentIdentifier>
    let start: PersistentIdentifier
    /// Whether the drag selects (it began on a project that wasn't selected) or deselects.
    let isAdding: Bool

    init(order: [PersistentIdentifier], base: Set<PersistentIdentifier>, start: PersistentIdentifier) {
        self.order = order
        self.base = base
        self.start = start
        isAdding = !base.contains(start)
    }

    /// The selection while the drag is over `current`.
    func selection(reaching current: PersistentIdentifier) -> Set<PersistentIdentifier> {
        guard let from = order.firstIndex(of: start), let to = order.firstIndex(of: current) else { return base }
        let passed = order[min(from, to)...max(from, to)]
        return isAdding ? base.union(passed) : base.subtracting(passed)
    }
}
