//
//  ProjectSelection.swift
//  MultiScan
//
//  The projects chosen on Home when a command is to act on several at once: delete them, export their text together, combine them into one project.
//
//  ## How a selection is made, per platform
//  - **Mac**: the way the Finder does it, with no mode. A click selects a project (a double-click still opens it); ⌘-click adds a project or takes it out; ⇧-click selects from the last project clicked through the one clicked now; dragging from the empty space around the cards draws a selection rectangle; a click on empty space ends the selection. From the keyboard, Tab and the arrow keys go from card to card (`ProjectGridFocus`), Space adds the project or takes it out, Return opens it and Escape ends the selection; an arrow key with ⇧ extends the selection. VoiceOver has Select and Deselect among a card's actions. The context menu doesn't: a click selects already.
//  - **iPhone and iPad**: a Select mode, as in Photos and Files — "Select" in the top bar. While it is on, a tap selects or deselects instead of opening, and a finger dragged sideways across the cards selects every project it passes. With a keyboard attached, ⌘- and ⇧-tap work as on the Mac (and turn the mode on); with a pointer, so does a selection rectangle drawn from empty space; the arrow keys go from card to card there too. ⚠️ ⌘- and ⇧-tap and the pointer have not been tried on an iPad yet: the simulator had neither.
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
///
/// **Only cards the grid has laid out now count.** A lazy grid says nothing about a card that has scrolled away, whose last frame is wrong as soon as the number of columns changes: after scrolling down and widening the window, a rectangle also selected projects far up the list, and Delete took them along. Their frames are kept all the same. A card that comes back where it was is the same view with the same frame, and doesn't report it again (macOS 27.4), so a frame thrown away when it left would be missing.
final class ProjectGridGeometry {
    /// The name of the coordinate space the frames are in: the grid's scrolling content.
    nonisolated static let space = "homeProjectGrid"

    private var frames: [PersistentIdentifier: CGRect] = [:]
    /// The cards the grid has laid out, and those that were when the drag under way began or since.
    private var present: Set<PersistentIdentifier> = []
    /// Cards that have scrolled away during the drag under way.
    private var departed: Set<PersistentIdentifier> = []
    private var isTracking = false

    /// How wide the grid is, from the first column's edge to the last one's, and any free space after that (`ProjectGridArrangement.columnCount`).
    var gridWidth: CGFloat = 0

    /// iOS: the modifier keys held as the latest touch went down (a hardware keyboard). Always empty on the Mac, which asks `PageClickModifiers.current` at the click instead.
    var touchModifiers: PageClickModifiers = []

    func setFrame(_ frame: CGRect, for id: PersistentIdentifier) {
        frames[id] = frame
    }

    /// How wide the cards are. All are the same, so one card says it; `nil` before that card has been laid out.
    func width(of id: PersistentIdentifier) -> CGFloat? {
        frames[id]?.width
    }

    func cardAppeared(_ id: PersistentIdentifier) {
        present.insert(id)
        departed.remove(id)
    }

    func cardDisappeared(_ id: PersistentIdentifier) {
        if isTracking {
            departed.insert(id)
        } else {
            present.remove(id)
        }
    }

    /// A rectangle or a drag begins. Until `endTracking()`, a card it has passed still counts when the grid scrolls on under it.
    func beginTracking() {
        // One that was called off without saying so.
        endTracking()
        isTracking = true
    }

    func endTracking() {
        isTracking = false
        present.subtract(departed)
        departed = []
    }

    /// Forgets cards that are no longer among `existing` (deleted, combined away).
    func prune(to existing: some Sequence<PersistentIdentifier>) {
        let existing = Set(existing)
        frames = frames.filter { existing.contains($0.key) }
        present.formIntersection(existing)
    }

    /// The projects whose cards `rect` touches.
    func ids(intersecting rect: CGRect) -> Set<PersistentIdentifier> {
        present.filter { frames[$0]?.intersects(rect) == true }
    }

    /// The project whose card is at `point`, if one is.
    func id(at point: CGPoint) -> PersistentIdentifier? {
        present.first { frames[$0]?.contains(point) == true }
    }
}

// MARK: - Arrow keys

/// Where the arrow keys go from a card, in the grid as it is laid out at the moment. A value so the rule can be tested.
///
/// Left and right go through the projects in their order, on into the next row; up and down stay in the column. Where the last row has no card in that column, down goes to the last project, as in Photos.
nonisolated struct ProjectGridArrangement: Equatable, Sendable {
    enum Step: Sendable {
        case up, down, previous, next
    }

    /// The cards in front of the projects: those of imports that have no project yet. They take up places in the grid, and the arrow keys pass them by.
    var placeholders = 0
    /// How many projects there are.
    let count: Int
    let columns: Int

    /// The project to go to from the one at `index`, or `nil` where there is none that way.
    func destination(from index: Int, _ step: Step) -> Int? {
        guard (0..<count).contains(index) else { return nil }
        let columns = max(columns, 1)
        let place = placeholders + index
        let places = placeholders...(placeholders + count - 1)
        let target: Int
        switch step {
        case .previous: target = place - 1
        case .next: target = place + 1
        case .up:
            target = max(place - columns, places.lowerBound)
            guard target / columns < place / columns else { return nil }
        case .down:
            target = min(place + columns, places.upperBound)
            guard target / columns > place / columns else { return nil }
        }
        return places.contains(target) ? target - placeholders : nil
    }

    /// How many columns the grid has, from what was measured: the grid decides by itself how many cards of at least 200 points fit, and doesn't say. Rounded down, because cards have a largest width and may leave free space at the end of each row.
    static func columnCount(gridWidth: CGFloat, cardWidth: CGFloat, spacing: CGFloat) -> Int {
        guard gridWidth > 0, cardWidth > 0 else { return 1 }
        // The little on top is for fractions of a point.
        return max(1, Int((gridWidth + spacing) / (cardWidth + spacing) + 0.01))
    }
}

/// Which card has the keyboard, and which is to have it next.
///
/// **A card that is out of sight can't be given the focus: it doesn't exist yet.** Naming it all the same (one `FocusState` for the whole grid, set right after scrolling to it) left the keyboard with nobody, and every later key was lost. So an arrow key only *asks* for the focus here, and the grid scrolls; the card takes it when it is there (`ProjectGridFocusLanding`). Until then the next arrow key goes on from the card that was asked for, so that keys that come faster than cards aren't lost either.
///
/// Tried in a program of the same structure with 400 cards. On macOS 27.4, key events posted to its window: 60 rows down and up again, with a key every 250, 33 and 8 ms and all at once, held down and one by one. In the iPad simulator (iPadOS 27.3) the keys of a hardware keyboard, 30 rows down and up. After changing any of this, try it again, also on a busy machine: that is when the cards come late.
@Observable
final class ProjectGridFocus {
    /// The projects and their selection, for the arrow keys (`ProjectGridArrowKeys`), as Home last showed them.
    @ObservationIgnored var home: HomeSelectionContext?

    /// The card that is to take the focus. Read by a small modifier on each card and not by the cards, so that a key press evaluates none of them.
    private(set) var requested: PersistentIdentifier?
    /// The card that has the focus, or had it last.
    ///
    /// **That a card says it has lost the focus doesn't count.** When others come in front of it (the placeholders of an import), its `FocusState` turns false, and the keys still go to it (macOS 27.4): the arrow keys were dead from then on. And nothing is lost by it: only keys that go to something in the grid are asked about here.
    @ObservationIgnored private(set) var focused: PersistentIdentifier?
    @ObservationIgnored private var expiry: Task<Void, Never>?

    /// The card an arrow key starts from.
    var current: PersistentIdentifier? { requested ?? focused }

    func request(_ id: PersistentIdentifier) {
        requested = id
        startExpiry()
    }

    /// It takes a few hundredths of a second, longer on a busy Mac. A card that hasn't come by then (its project was deleted) must not take the keyboard later on, from whatever has it then.
    private func startExpiry() {
        expiry?.cancel()
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.requested = nil
        }
    }

    // Called by the cards.

    func cardHasFocus(_ id: PersistentIdentifier) {
        focused = id
        guard let requested else { return }
        if requested == id {
            expiry?.cancel()
            self.requested = nil
        } else {
            // Of an older request, when the keys come faster than the cards: the newer one stands, and gets its time from here.
            startExpiry()
        }
    }

    /// Something in a card has the keyboard, and uses the arrow keys itself: its name while that is edited, its menu button.
    func focusIsInsideACard() {
        focused = nil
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
