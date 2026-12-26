//
//  ProjectSelectionControls.swift
//  MultiScan
//
//  What Home shows and does for a selection of several projects. The selection itself, and how it is made on each platform, is `ProjectSelection.swift`.
//
//  - `HomeSelectionContext`: the selection as the grid, its cards and the menus see it — one value handed down, with the one rule for what a click or tap on a card does (`choose`).
//  - `ProjectSelectionMenuItems`: what can be done with the selected projects together — export their text, combine them, optimize their images, delete them. The toolbar's "…" menu (`ProjectSelectionToolbarMenu`) and the context menu of a selected card both show it. Only what applies is listed: Combine needs two projects.
//  - `ProjectGridArrowKeys` + `ProjectGridFocusLanding`: the arrow keys on the grid (`ProjectGridFocus` says why it takes two).
//  - `ProjectSelectModeButton`: "Select" / "Done" in the top bar (iOS).
//  - **Mac**: `ProjectMarqueeCatcher` + `ProjectMarqueeOverlay` — the selection rectangle drawn by dragging from the empty space around the cards.
//  - **iOS**: `ProjectGridTouchInteractions` — everything touch and pointer do beyond a tap, installed on the grid's own scroll view (see that type).
//

import SwiftUI
import SwiftData
#if os(iOS)
import UIKit
import UIKit.UIGestureRecognizerSubclass
#endif

// MARK: - The selection, as Home hands it down

/// What Home does for the selected projects. Each takes the projects in the order the grid shows them.
struct ProjectSelectionActions {
    /// Opens Project Options, which are one project's.
    var options: (Document) -> Void = { _ in }
    var export: ([Document]) -> Void = { _ in }
    var combine: ([Document]) -> Void = { _ in }
    var optimize: ([Document]) -> Void = { _ in }
    var delete: ([Document]) -> Void = { _ in }
}

struct HomeSelectionContext {
    let selection: ProjectSelection
    /// Every project on Home, in the order the grid shows them.
    let documents: [Document]
    let geometry: ProjectGridGeometry
    let actions: ProjectSelectionActions

    private var order: [PersistentIdentifier] {
        documents.map(\.persistentModelID)
    }

    /// The selected projects, in the grid's order.
    var selectedDocuments: [Document] {
        let ids = selection.ids
        guard !ids.isEmpty else { return [] }
        return documents.filter { ids.contains($0.persistentModelID) }
    }

    /// Whether a card shows the selection's menu instead of its own: it is one of several selected projects, or Select mode is on and it is selected.
    func showsSelectionMenu(for document: Document) -> Bool {
        selection.contains(document.persistentModelID) && (selection.count > 1 || selection.isSelecting)
    }

    /// A click (the Mac) or a tap that selects (iOS: in Select mode, or with ⌘ or ⇧ held on a keyboard) on a project's card.
    ///
    /// On the Mac a plain click selects just that project; ⌘ adds it or takes it out (and so do Space and the card's Select command, which come here with `.command`); ⇧ selects from the last project clicked through this one. On iOS a selection lives in Select mode, so the mode is turned on if it wasn't, and a tap selects or deselects.
    func choose(_ document: Document, modifiers: PageClickModifiers) {
        let id = document.persistentModelID
        #if os(macOS)
        if modifiers.contains(.shift) {
            selection.selectRange(to: id, in: order)
        } else if modifiers.contains(.command) {
            selection.toggle(id)
        } else {
            selection.set([id])
            selection.setAnchor(id)
        }
        #else
        if !selection.isSelecting { selection.begin() }
        if modifiers.contains(.shift) {
            selection.selectRange(to: id, in: order)
        } else {
            selection.toggle(id)
        }
        #endif
    }

    func selectAll() {
        #if os(iOS)
        selection.begin()
        #endif
        selection.set(order)
    }
}

// MARK: - Arrow keys

/// The arrow keys, on the grid's scroll view: from the card that has the keyboard to the next one, scrolling to it where necessary. With ⇧ the selection goes along, from the card the first of them was pressed on.
///
/// On the scroll view and not on the cards, because **a key that is held down keeps going to the view that took its first press** (macOS 27.4), and that card may have scrolled away by then.
///
/// What has a use for the arrow keys itself keeps them: the name while it is edited, and the card's menu button (`ProjectGridFocusLanding.isFocusInside`).
struct ProjectGridArrowKeys: ViewModifier {
    let focus: ProjectGridFocus
    let home: HomeSelectionContext
    /// Cards in front of the projects (`ProjectGridArrangement.placeholders`).
    let placeholders: Int
    /// Between the columns.
    let spacing: CGFloat
    let scroll: ScrollViewProxy

    @Environment(\.layoutDirection) private var layoutDirection

    func body(content: Content) -> some View {
        // Not observed. SwiftUI keeps the closure below when Home has gone (see `PageListKeys`), and would keep every project with it.
        focus.home = home
        return content.onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow], phases: [.down, .repeat]) { [weak focus, placeholders, spacing, scroll, layoutDirection] press in
            guard let focus, let home = focus.home, press.modifiers.isDisjoint(with: [.command, .option, .control]), let current = focus.current,
                  let index = home.documents.firstIndex(where: { $0.persistentModelID == current }) else { return .ignored }
            let step: ProjectGridArrangement.Step = switch press.key {
            case .upArrow: .up
            case .downArrow: .down
            case .leftArrow: layoutDirection == .rightToLeft ? .next : .previous
            default: layoutDirection == .rightToLeft ? .previous : .next
            }
            let geometry = home.geometry
            // One that was asked for a moment ago may not be laid out yet; they are all as wide.
            let cardWidth = geometry.width(of: current) ?? focus.focused.flatMap(geometry.width) ?? 0
            let columns = ProjectGridArrangement.columnCount(gridWidth: geometry.gridWidth, cardWidth: cardWidth, spacing: spacing)
            let arrangement = ProjectGridArrangement(placeholders: placeholders, count: home.documents.count, columns: columns)
            // At the edge the key is used up all the same. Passed on, it would scroll the grid away from the card.
            guard let destination = arrangement.destination(from: index, step) else { return .handled }
            let document = home.documents[destination]

            if press.modifiers.contains(.shift) {
                if !home.selection.contains(current) { home.selection.setAnchor(current) }
                home.choose(document, modifiers: .shift)
            }
            focus.request(document.persistentModelID)
            scroll.scrollTo(document.persistentModelID)
            return .handled
        }
    }
}

/// Gives a card the keyboard when `ProjectGridFocus` asks for it, and tells it which card has it.
struct ProjectGridFocusLanding: ViewModifier {
    let id: PersistentIdentifier
    /// `nil` where the card isn't in the grid (previews).
    let focus: ProjectGridFocus?
    @FocusState.Binding var isFocused: Bool
    /// Something in the card has the keyboard: its name while that is edited, or its menu button. `isFocused` is set then as well.
    let isFocusInside: Bool

    func body(content: Content) -> some View {
        let isRequested = focus?.requested == id
        content
            .onChange(of: isFocused && !isFocusInside) { _, hasFocus in if hasFocus { focus?.cardHasFocus(id) } }
            .onChange(of: isFocusInside) { _, isInside in if isInside { focus?.focusIsInsideACard() } }
            .task(id: isRequested) {
                guard isRequested, let focus else { return }
                // More than once: a card that has only just been made may not get it the first time (seen with keys that came all at once).
                while !Task.isCancelled, focus.requested == id {
                    if isFocused {
                        focus.cardHasFocus(id)
                    } else {
                        isFocused = true
                        try? await Task.sleep(for: .milliseconds(20))
                    }
                }
            }
    }
}

// MARK: - The selection's menu

/// What can be done with the selected projects together. Top to bottom: Project Options (of a single one), export, combine (two or more), storage and Optimize Images, delete.
struct ProjectSelectionMenuItems: View {
    /// The selected projects, in the grid's order.
    let documents: [Document]
    let actions: ProjectSelectionActions
    /// Says how many projects the menu is about, as the first section's title.
    var showsCount = true

    private let pipeline = ProjectImportPipeline.shared
    private let optimizer = ImageOptimizer.shared

    var body: some View {
        let count = documents.count
        // Exporting and optimizing wait for an import, as on a project's own card.
        let isImporting = documents.contains(where: pipeline.isImporting)
        let storage = ByteCountFormatter.string(fromByteCount: documents.reduce(0) { $0 + $1.cachedStorageBytes }, countStyle: .file)

        if count == 1, let document = documents.first {
            Section {
                Button("Project Options…", systemImage: "document.badge.gearshape") { actions.options(document) }
            }
        }

        Section {
            Button { actions.export(documents) } label: {
                if count == 1 {
                    Label("Export Project…", systemImage: "square.and.arrow.up")
                } else {
                    Label("Export \(count) Projects…", systemImage: "square.and.arrow.up")
                }
            }
            .disabled(isImporting)

            if count > 1 {
                Button { actions.combine(documents) } label: {
                    Label("Combine \(count) Projects…", systemImage: "arrow.triangle.merge")
                }
            }
        } header: {
            if showsCount, count > 1 {
                Text("\(count) Projects Selected", comment: "Title of the menu for several selected projects; the count is two or more")
            }
        }

        Section {
            Text("Using \(storage)")

            Button { actions.optimize(documents) } label: {
                Label("Optimize Images…", systemImage: "arrow.down.circle")
            }
            .disabled(isImporting || documents.allSatisfy(optimizer.isOptimizing))
        }

        Section {
            // Not disabled while a project imports: deleting it is how an import is stopped.
            Button(role: .destructive) { actions.delete(documents) } label: {
                if count == 1 {
                    Label("Delete…", systemImage: "trash")
                } else {
                    Label("Delete \(count) Projects…", systemImage: "trash")
                }
            }
        }
    }
}

/// The same commands as VoiceOver's actions on a selected card (`DocumentCardAccessibilityActions`). What can't be done now is left out.
struct ProjectSelectionAccessibilityActions: View {
    /// The selected projects, in the grid's order.
    let documents: [Document]
    let actions: ProjectSelectionActions

    private let pipeline = ProjectImportPipeline.shared
    private let optimizer = ImageOptimizer.shared

    var body: some View {
        let count = documents.count
        let isImporting = documents.contains(where: pipeline.isImporting)

        if count == 1, let document = documents.first {
            Button("Project Options…") { actions.options(document) }
        }
        if !isImporting {
            Button { actions.export(documents) } label: {
                if count == 1 {
                    Text("Export Project…")
                } else {
                    Text("Export \(count) Projects…")
                }
            }
        }
        if count > 1 {
            Button { actions.combine(documents) } label: {
                Text("Combine \(count) Projects…")
            }
        }
        if !isImporting, !documents.allSatisfy(optimizer.isOptimizing) {
            Button("Optimize Images…") { actions.optimize(documents) }
        }
        Button { actions.delete(documents) } label: {
            if count == 1 {
                Text("Delete…")
            } else {
                Text("Delete \(count) Projects…")
            }
        }
    }
}

/// The "…" button in Home's toolbar: there only while projects are selected (the Mac) or Select mode is on (iOS).
struct ProjectSelectionToolbarMenu: View {
    let context: HomeSelectionContext
    /// Off where the count is already on screen (iOS: Home's title in Select mode).
    var showsCount = true

    var body: some View {
        let selected = context.selectedDocuments
        let allSelected = !context.documents.isEmpty && selected.count == context.documents.count

        Menu {
            Section {
                if allSelected {
                    Button { context.selection.clear() } label: {
                        Label("Deselect All", systemImage: "circle")
                    }
                } else {
                    Button { context.selectAll() } label: {
                        Label("Select All", systemImage: "checkmark.circle")
                    }
                }
            }
            if !selected.isEmpty {
                ProjectSelectionMenuItems(documents: selected, actions: context.actions, showsCount: showsCount)
            }
        } label: {
            Label("Selection Actions", systemImage: "ellipsis")
        }
        .menuIndicator(.hidden)
        .help("Actions for the selected projects")
    }
}

#if os(iOS)
/// "Select" — and "Done" while Select mode is on.
struct ProjectSelectModeButton: View {
    let selection: ProjectSelection

    var body: some View {
        let isSelecting = selection.isSelecting
        Button {
            withAnimation {
                if isSelecting {
                    selection.end()
                } else {
                    selection.begin()
                }
            }
        } label: {
            if isSelecting {
                Text("Done").fontWeight(.semibold)
            } else {
                Text("Select", comment: "Button that turns on the page list's selection mode")
            }
        }
        .accessibilityHint(isSelecting ? "Ends selecting projects" : "Select several projects to act on them together")
    }
}
#endif

// MARK: - Selection rectangle (macOS)

#if os(macOS)
/// The selection rectangle while it is being dragged. Its own object, so that only the overlay that draws it follows the pointer — not the grid.
@Observable
final class ProjectMarquee {
    /// In the grid's coordinate space (`ProjectGridGeometry.space`); `nil` when nothing is being dragged.
    var rect: CGRect?
    /// What was selected when the drag began, kept when ⌘ or ⇧ was held (the rectangle then adds to it).
    @ObservationIgnored var base: Set<PersistentIdentifier> = []
}

/// Sits behind the cards and fills the grid: a click on the empty space ends the selection, and a drag from it draws the selection rectangle — every project the rectangle touches is selected, as in the Finder.
///
/// Behind the cards on purpose: a press that begins on a card is that card's (its click, its double-click, its name field), and never starts a rectangle.
struct ProjectMarqueeCatcher: View {
    let context: HomeSelectionContext
    let marquee: ProjectMarquee

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture {
                // With ⌘ or ⇧ held a selection is being built; a click that misses the cards doesn't throw it away.
                guard PageClickModifiers.current.isEmpty else { return }
                context.selection.clear()
                // The card clicked last also has the keyboard; left there, its focus ring read as "still selected" (seen on macOS 27).
                NSApp.keyWindow?.makeFirstResponder(nil)
            }
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .named(ProjectGridGeometry.space))
                    .onChanged { value in
                        if marquee.rect == nil {
                            // From a search or name field: ⌘⌫ is about the projects now.
                            TextEditingFocus.endEditing()
                            marquee.base = PageClickModifiers.current.isEmpty ? [] : context.selection.ids
                            context.geometry.prune(to: context.documents.map(\.persistentModelID))
                            context.geometry.beginTracking()
                        }
                        let rect = selectionRectangle(from: value.startLocation, to: value.location)
                        marquee.rect = rect
                        context.selection.set(marquee.base.union(context.geometry.ids(intersecting: rect)))
                    }
                    .onEnded { _ in
                        marquee.rect = nil
                        marquee.base = []
                        context.geometry.endTracking()
                    }
            )
            .accessibilityHidden(true)
    }
}

/// Draws the selection rectangle over the cards.
struct ProjectMarqueeOverlay: View {
    let marquee: ProjectMarquee

    var body: some View {
        if let rect = marquee.rect {
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .overlay(Rectangle().strokeBorder(Color.primary.opacity(0.3), lineWidth: 1))
                .frame(width: rect.width, height: rect.height)
                .offset(x: rect.minX, y: rect.minY)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
#endif

// MARK: - Touch, pointer and keyboard (iOS)

#if os(iOS)
extension PageClickModifiers {
    init(_ flags: UIKeyModifierFlags) {
        self = []
        if flags.contains(.command) { insert(.command) }
        if flags.contains(.shift) { insert(.shift) }
    }
}

/// Everything a finger, a pointer and a hardware keyboard do on Home's grid beyond a plain tap — three things, all UIKit's, installed on the grid's own scroll view:
///
/// 1. **Which keys are down when a touch begins** (`TouchModifierObserver`). SwiftUI's tap doesn't say, and iOS has no way to ask outside an event; a touch's `UIEvent` carries them. The card's tap reads what was noted (`ProjectGridGeometry.touchModifiers`), which is how ⌘-tap and ⇧-tap select on an iPad with a keyboard.
/// 2. **Dragging across the cards in Select mode** selects every project the finger passes, as in Photos (`ProjectDragSelection`). Only a drag that starts sideways, on a card: anything else scrolls, as before. The scroll view's own pan waits for this one to say no — which it does the moment a drag turns out to be vertical, so scrolling isn't held up.
/// 3. **A selection rectangle with a pointer** (`UIBandSelectionInteraction`, the system's own, which draws it): dragged from the empty space around the cards with a trackpad or mouse, it selects what it touches and turns Select mode on. It never answers to a finger.
///
/// The view this representable makes is only an anchor: it takes no touches, lies behind the cards with the grid's frame, and is what points are converted to — its coordinates are the grid's (`ProjectGridGeometry.space`).
///
/// ⚠️ 1 and 3 were checked only as far as a simulator without a hardware keyboard or pointer allows: taps, scrolling and the drag behave. ⌘-/⇧-tap and the pointer's rectangle have not been tried on a device.
struct ProjectGridTouchInteractions: UIViewRepresentable {
    let home: HomeSelectionContext
    /// Passed in, not read from `home`, so the view is updated when the mode changes.
    let isSelecting: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isUserInteractionEnabled = false
        view.coordinator = context.coordinator
        context.coordinator.home = home
        return view
    }

    func updateUIView(_ view: AnchorView, context: Context) {
        context.coordinator.home = home
        context.coordinator.setSelecting(isSelecting)
    }

    static func dismantleUIView(_ view: AnchorView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    final class AnchorView: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else {
                coordinator?.uninstall()
                return
            }
            // The grid's scroll view: the nearest one above.
            var ancestor = superview
            while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
            if let scrollView = ancestor as? UIScrollView {
                coordinator?.install(on: scrollView, anchor: self)
            }
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var home: HomeSelectionContext?

        private weak var scrollView: UIScrollView?
        private weak var anchor: UIView?
        private var modifierObserver: TouchModifierObserver?
        private var dragRecognizer: UIPanGestureRecognizer?
        private var band: UIBandSelectionInteraction?

        private var drag: ProjectDragSelection?
        private var bandBase: Set<PersistentIdentifier> = []
        /// Whether the rectangle itself turned Select mode on (so that one that selects nothing can turn it off again).
        private var bandBeganSelectMode = false

        func install(on scrollView: UIScrollView, anchor: UIView) {
            guard self.scrollView !== scrollView else { return }
            uninstall()
            self.scrollView = scrollView
            self.anchor = anchor

            let observer = TouchModifierObserver { [weak self] flags in
                self?.home?.geometry.touchModifiers = PageClickModifiers(flags)
            }
            scrollView.addGestureRecognizer(observer)
            modifierObserver = observer

            let pan = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            pan.isEnabled = home?.selection.isSelecting ?? false
            scrollView.addGestureRecognizer(pan)
            dragRecognizer = pan

            let band = UIBandSelectionInteraction { [weak self] interaction in
                self?.bandChanged(interaction)
            }
            band.shouldBeginHandler = { [weak self] _, point in
                self?.isEmptySpace(at: point) ?? false
            }
            scrollView.addInteraction(band)
            self.band = band
        }

        func uninstall() {
            if let modifierObserver { scrollView?.removeGestureRecognizer(modifierObserver) }
            if let dragRecognizer { scrollView?.removeGestureRecognizer(dragRecognizer) }
            if let band { scrollView?.removeInteraction(band) }
            modifierObserver = nil
            dragRecognizer = nil
            band = nil
            scrollView = nil
            drag = nil
        }

        /// The drag exists only in Select mode; switched off, it is out of the scroll view's way entirely.
        func setSelecting(_ isSelecting: Bool) {
            dragRecognizer?.isEnabled = isSelecting
        }

        /// A point of the scroll view in the grid's coordinates.
        private func gridPoint(_ point: CGPoint) -> CGPoint {
            guard let scrollView, let anchor else { return point }
            return anchor.convert(point, from: scrollView)
        }

        private var order: [PersistentIdentifier] {
            home?.documents.map(\.persistentModelID) ?? []
        }

        // MARK: Dragging across cards

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === dragRecognizer, let pan = dragRecognizer, let home, let scrollView else { return true }
            guard home.selection.isSelecting else { return false }
            // Sideways: up and down is scrolling.
            let velocity = pan.velocity(in: scrollView)
            guard abs(velocity.x) > abs(velocity.y) else { return false }
            // And on a card, where it began.
            let location = pan.location(in: scrollView)
            let translation = pan.translation(in: scrollView)
            let start = CGPoint(x: location.x - translation.x, y: location.y - translation.y)
            return home.geometry.id(at: gridPoint(start)) != nil
        }

        /// The scroll view's pan waits for the drag to turn a touch down, so the two never both take one.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            gestureRecognizer === dragRecognizer && otherGestureRecognizer === scrollView?.panGestureRecognizer
        }

        @objc private func dragged(_ pan: UIPanGestureRecognizer) {
            guard let home, let scrollView else { return }
            let location = pan.location(in: scrollView)
            switch pan.state {
            case .began:
                let translation = pan.translation(in: scrollView)
                let start = CGPoint(x: location.x - translation.x, y: location.y - translation.y)
                guard let first = home.geometry.id(at: gridPoint(start)) ?? home.geometry.id(at: gridPoint(location)) else { return }
                home.geometry.prune(to: order)
                home.geometry.beginTracking()
                drag = ProjectDragSelection(order: order, base: home.selection.ids, start: first)
                reach(location)
            case .changed:
                reach(location)
            default:
                drag = nil
                home.geometry.endTracking()
            }
        }

        private func reach(_ location: CGPoint) {
            // Between two cards the selection stays as the last card left it.
            guard let home, let drag, let current = home.geometry.id(at: gridPoint(location)) else { return }
            let updated = drag.selection(reaching: current)
            guard updated != home.selection.ids else { return }
            home.selection.set(updated)
            UISelectionFeedbackGenerator().selectionChanged()
        }

        // MARK: Selection rectangle (pointer)

        private func isEmptySpace(at point: CGPoint) -> Bool {
            guard let home else { return false }
            return home.geometry.id(at: gridPoint(point)) == nil
        }

        private func bandChanged(_ interaction: UIBandSelectionInteraction) {
            guard let home, let scrollView, let anchor else { return }
            switch interaction.state {
            case .began, .selecting:
                if interaction.state == .began {
                    let extends = !interaction.initialModifierFlags.intersection([.command, .shift]).isEmpty
                    bandBase = extends ? home.selection.ids : []
                    home.geometry.prune(to: order)
                    home.geometry.beginTracking()
                    bandBeganSelectMode = !home.selection.isSelecting
                    if bandBeganSelectMode {
                        withAnimation { home.selection.begin() }
                    }
                }
                guard let selectionRect = interaction.selectionRect else { return }
                let rect = anchor.convert(selectionRect, from: scrollView)
                home.selection.set(bandBase.union(home.geometry.ids(intersecting: rect)))
            case .ended:
                // A rectangle that caught nothing leaves things as they were.
                if bandBeganSelectMode, home.selection.isEmpty {
                    withAnimation { home.selection.end() }
                }
                bandBeganSelectMode = false
                bandBase = []
                home.geometry.endTracking()
            default:
                break
            }
        }
    }
}

/// Notes the modifier keys held as each touch goes down, and never recognizes anything: it fails at once, so no other gesture waits for it or loses a touch to it.
private final class TouchModifierObserver: UIGestureRecognizer {
    private let onTouch: (UIKeyModifierFlags) -> Void

    init(onTouch: @escaping (UIKeyModifierFlags) -> Void) {
        self.onTouch = onTouch
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        onTouch(event.modifierFlags)
        state = .failed
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }
}
#endif
