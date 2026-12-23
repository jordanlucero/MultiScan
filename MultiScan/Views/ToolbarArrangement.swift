//
//  ToolbarArrangement.swift
//  MultiScan
//
//  **WORKAROUND — REMOVE once macOS is fixed.** The Mac's review toolbar is declared in the order the person has it in. SwiftUI scrambles a customized toolbar that is declared in any other order, and can crash the app while doing it.
//
//  **It is only on the branch `toolbar-workaround`, and only on with the launch argument `-declaresToolbarAsArranged YES`** (since 2026-12-23). `main` has the native toolbar. The branch is there to go back and forth between the two on each macOS beta: `main` is merged into it now and then, and it is merged into `main` only if the app has to ship before macOS is fixed.
//  ⚠️ Off is off in a release build too, and nobody passes launch arguments to one. To ship the workaround, have `isAskedFor` return `true`; merging the branch isn't enough.
//
//  Its logic is all in this file. The places in `ReviewView` that use it are numbered: search for "TOOLBAR ARRANGEMENT", there are four. Each says what it replaces and holds the native code to put back.
//
//  Contents: how it is meant to be · the bug · what is done instead, piece by piece · what is different for the person · is it still needed? · to remove · what was tried before.
//
//  ## How it is meant to be, natively
//  The app declares its tools once, in one fixed order, with `toolbar(id:)`. SwiftUI and AppKit do everything else: they save what a person changes, bring it back, and fill the Customize Toolbar sheet. No code in the app knows what the person's toolbar looks like. That is how `ReviewView` is on `main`, and it is what to go back to.
//
//  ## The bug (macOS 27.4 beta 1, found by taking SwiftUI apart; not checked on other versions)
//  SwiftUI remembers what a person changed in a dictionary: `added`, `removed` or `reordered` for each item. Whenever it puts the toolbar together again it starts from the declared order and applies those changes **in the dictionary's order, which is random**, each at the place the item has in the window right now. From two changes on, the result depends on that order:
//  - Tools end up in other places, and that is then saved as the person's layout. The divider that belongs to the text panel is an item like the others, so tools leave the panel's part of the toolbar or enter it.
//  - A `reordered` item is taken out and put back at an index that may not exist yet: `AppKitToolbarStrategy.applyItemCustomizations` traps (`EXC_BREAKPOINT`, no app code on the stack). A layout that does this never heals, because the crash comes before the next save.
//  MultiScan's toolbar is put together again on the first thing that happens after a project opens (a page turned, a page marked as reviewed, a pane shown or hidden) and again after each change someone makes to it. Of 48 random layouts opened in the app, none came through: 39 scrambled, 9 crashed.
//
//  It takes a toolbar that is declared in two places, as this one is: by the window's content and, over the text panel, by the inspector. A sample app of a hundred lines went wrong in 20 of 24 launches with the inspector's part, and in none of 24 without it. The part has to stay all the same: it makes the panel a full-height column (`ReviewView.textPanelToolbar`).
//
//  ## What is done instead, piece by piece
//  If the declared order *is* the person's order, every change in SwiftUI's dictionary leads back to the same layout, whichever comes first: an item that was moved goes back to the place it already has, one that was added is there, one that was taken out isn't declared. Nothing has to be timed or put right afterwards.
//
//  Piece 1 is the workaround. The others are there only because of it, and none of them has a counterpart in a native app:
//  1. **The declared order** (`window`, `panel`, `trailing`, `palette`). *Natively:* fixed, written down in `ReviewView`.
//  2. **Reading the saved layout** (`init`). The app has to know the order before the toolbar is made. *Natively:* AppKit loads the layout, and the app never sees it.
//  3. **Following the toolbar** (`ToolbarArrangementReader`, `itemsChanged`, `read`). When someone changes the toolbar, the declaration has to change with it. *Natively:* the declaration never changes.
//  4. **Waiting for the end of a drag** (`afterAnyDrag`). Declaring the toolbar again while AppKit is still dropping a tool crashes. *Natively:* nobody does that.
//  5. **Putting back what can't be declared** (the second half of `read`). SwiftUI adds items of its own, and the app can't declare them in another place. *Natively:* SwiftUI is supposed to cope with them being moved.
//  6. **Spaces** (`settleSpaces`). All spaces of a kind share one entry in SwiftUI's dictionary, so taking out one of several takes out the others too. *Natively:* the same bug, and a second space someone adds disappears again.
//  7. **The Customize Toolbar sheet** (`SheetDelegate`, `defaultSet`, `offer`). SwiftUI fills the sheet from the declaration. With piece 1 the default set would be the layout someone already has, with no way back to the default, and once the last space is taken out of the toolbar there would be none left to put in. *Natively:* the sheet is right by itself.
//  8. **The buttons** (`arrangedToolbar`, `ArrangedButtons`, `ArrangedTool`). An order that is only known at runtime takes a `ForEach`, and SwiftUI asks a `ForEach` in a toolbar for its content once and never again: a button written into it stays as it was when the project opened. So `ReviewView` makes the buttons apart from the toolbar and puts them where the tools find them. *Natively:* a button is written into its `ToolbarItem`, and SwiftUI keeps it up to date.
//
//  ## What is different for the person while this is on
//  - A tool dropped left of Back, over the sidebar, moves to the right of Back. The dividers and the space before the sidebar's button can't be moved.
//  - The sheet always lists the tools in the same order, with one Space and one Flexible Space. SwiftUI by itself lists Flexible Space twice.
//  Everything else is meant to be as it would be without this. The layout is saved by AppKit, under the key it always had.
//
//  ## Is it still needed? (try it after a macOS update)
//  1. Run the app without the launch argument: `-declaresToolbarAsArranged YES` is not checked in the scheme (Product ▸ Scheme ▸ Edit Scheme… ▸ Run ▸ Arguments). Then everything in this file but piece 8 is off, which makes no difference here: the toolbar is declared in its default order, and SwiftUI and AppKit are on their own. `main` does without piece 8 too.
//  2. In View ▸ Customize Toolbar…, drag Line Guide, Export and Digest in, move two of the tools that were there over the text panel, and add a second Space.
//  3. Turn a page. Go back to the projects, open the project again and turn a page, ten times over.
//  4. SwiftUI is fixed if every tool and both spaces are where they were put, **every time**, and nothing crashed. With the bug this doesn't take long: on macOS 27.4 beta 1, nine of nine tries crashed at the first or second opening.
//  If the crash is gone but tools still move, this is still needed; the order is random, so one good try means nothing. If the tools stay and only the second Space disappears, it is a matter of taste: without this file someone can't have two of them, and everything else is native.
//  Afterwards, run it with the argument, to compare. If the toolbar was left scrambled, drag the default set into it: what SwiftUI makes of a layout is saved.
//
//  ## To remove
//  As long as this is only on its branch, there is nothing to remove: delete the branch. The steps are for when it has been merged into `main`.
//
//  The places in `ReviewView` have the same numbers. iOS isn't touched by any of this.
//  1. `regularLayout`: take out `arrangedToolbar`, and the comment on the inspector's `toolbar(id:)` above it. That `toolbar(id:)` itself stays.
//  2. The Mac's `reviewToolbar`, `ArrangedTools` and `toolButton`: replace them with the native code in the comment above them.
//  3. `textPanelToolbar`: replace its content with the native code in the comment inside it.
//  4. `ReviewToolbarID`: take out `arrangement`, and the sentence about it in the comment above the enum. In the overview under "MARK: - Toolbar", take out the paragraph that names this file.
//  5. Delete this file and `MultiScanTests/ToolbarArrangementTests.swift`. (Both are in synced folders, so the project file doesn't change.)
//  Take the launch argument out of the scheme `MultiScan` as well.
//  Then do the check above once more.
//
//  This was tried on 2026-12-22, step by step, in a copy of the project. It built for the Mac and for iOS, and the toolbar was the same as before the workaround: its layout, the default set, what the sheet offers, and the bug.
//
//  Nothing has to be migrated. The identifiers and AppKit's saved layouts stay as they are, so everyone keeps the toolbar they have. The buttons that were pulled out into properties for this (`previousPageButton`, `exportButton`, `chapterButton` and so on) stay too: the native code uses them, and so does iOS.
//
//  ## What was tried before
//  Declaring the default order, and putting the layout right each time SwiftUI had changed it. It worked for a project that opens, but it had to know when SwiftUI's update comes, it had to tell a person's changes from SwiftUI's, and it did nothing for the crash right after customizing. ⚠️ Changing the items as soon as the window gets its toolbar is in the middle of a layout pass, and AppKit throws "NSToolbarItemViewer's min/max size is nan".
//
//  Writing the buttons straight into the `ForEach`. The first version of this file did, and Previous, Next, Capture Artwork and Mark Chapter Start stayed grayed out in every project. ⚠️ It went unnoticed because pages had only been turned from the menu bar, and the tests only looked at the order of the tools. After a change here, click the tools.
//
//  The buttons in the environment. They worked, and they were current, but every update of `ReviewView` changed the environment of everything in it: turning a page took 130 ms instead of 87, marking one as reviewed 86 instead of 45 (Debug, 200 pages; as it is now, it takes about as long as natively).
//
//  A fixed number of places instead of a `ForEach`, each with `if` around it. The buttons were native and current, but the toolbar was put together again on every update.
//

#if os(macOS)
import SwiftUI
import AppKit

/// The order the person has the toolbar in: what `ReviewView` declares its toolbar from (pieces 1 to 6 above).
///
/// *Natively there is nothing like this.* SwiftUI has the person's order to itself, and the app only knows its own.
@Observable
final class ToolbarArrangement {
    /// The tools and spaces in the toolbar, in order, by identifier. SwiftUI's own items aren't in here: the ones left of Back, and the divider between `window` and `panel`.
    struct Layout: Equatable {
        /// Between the first item and the text panel's divider.
        var window: [String]
        /// Over the text panel, before its toggle.
        var panel: [String]
        /// After the toggle.
        var trailing: [String] = []
    }

    /// A place in the toolbar, for `ForEach`. Spaces repeat, so a place is known by its item and by how many of the same come before it.
    struct Slot: Identifiable, Equatable {
        let item: String
        let number: Int
        var id: String { "\(item) \(number)" }
    }

    static let space = NSToolbarItem.Identifier.space.rawValue
    static let flexibleSpace = NSToolbarItem.Identifier.flexibleSpace.rawValue

    /// The button of every tool (piece 8).
    fileprivate func buttons(_ button: (String) -> some View) -> [String: AnyView] {
        Dictionary(uniqueKeysWithValues: tools.map { ($0, AnyView(button($0))) })
    }

    // MARK: The declared order (piece 1)

    // `ReviewView` reads these four while it declares the toolbar, so a change to one has the toolbar declared again.
    // Natively: the same tools, written out in `ReviewView` in their default order, whatever the person's toolbar looks like.

    /// Between Back and the text panel's divider.
    private(set) var window: [Slot] = []
    /// Over the text panel, before its toggle.
    private(set) var panel: [Slot] = []
    /// After the toggle.
    private(set) var trailing: [Slot] = []
    /// The tools that aren't in the toolbar. They are declared too, as hidden: that is what puts them into the customization palette. Natively it is the same modifier, but always on the same tools.
    private(set) var palette: [Slot] = []

    let toolbarID: String
    /// The two items that can't be moved: Back, and the text panel's toggle.
    private let first: String, last: String
    /// The toolbar until someone changes it. Natively this is simply the order the tools are declared in.
    private let standard: Layout
    /// Every tool, in the order the palette lists them.
    private let tools: [String]

    /// The spaces of each kind that were in the toolbar when it was last read (piece 6).
    @ObservationIgnored private var spaces: [String: Int] = [:]
    /// The toolbar has changed and is about to be read, or is being read and put in order.
    @ObservationIgnored private var isReading = false
    /// Off is native: the default order is declared, nothing follows the toolbar, and the sheet is SwiftUI's own.
    fileprivate let isOn: Bool

    // MARK: The saved layout (piece 2)

    /// Declares the toolbar as it was left. This has to happen before the toolbar is made: SwiftUI compares the two then, and notes every difference as a change to apply later, which is where the bug starts.
    ///
    /// Natively AppKit loads the layout by itself. It still does; the app only reads along.
    init(toolbarID: String, first: String, last: String, standard: Layout, tools: [String], defaults: UserDefaults = .standard, isOn: Bool = ToolbarArrangement.isAskedFor) {
        self.toolbarID = toolbarID
        self.first = first
        self.last = last
        self.standard = standard
        self.tools = tools
        self.isOn = isOn
        // ⚠️ The one thing here that isn't API. AppKit documents that it saves the layout in the defaults, but not under which keys. If they ever change, nothing is found, the default order is declared, and SwiftUI does what it does without this file.
        let saved = defaults.dictionary(forKey: "NSToolbar Configuration \(toolbarID)")?["TB Item Identifiers"] as? [String]
        declare(isOn ? saved.flatMap(layout(of:)) ?? standard : standard)
    }

    // MARK: The switch

    /// Whether this run is to have the workaround: only with the launch argument `-declaresToolbarAsArranged YES`, which the scheme `MultiScan` has, unchecked. Without it the toolbar is native, in a release build too (see the top of the file before shipping this).
    static var isAskedFor: Bool { UserDefaults.standard.bool(forKey: "declaresToolbarAsArranged") }

    // MARK: From AppKit's identifiers to a layout, and back

    /// The person's part of a toolbar's item identifiers. `nil` when the two fixed items aren't both there: this isn't the whole toolbar.
    func layout(of identifiers: [String]) -> Layout? {
        guard let start = identifiers.firstIndex(of: first), let end = identifiers.lastIndex(of: last), start < end else { return nil }
        // The only one of SwiftUI's own items after Back is the divider that follows the text panel's edge. Where SwiftUI has pushed it out of there, it belongs after the last tool: the space before the toggle keeps the toggle at the panel's far end.
        let divider = identifiers[start..<end].firstIndex { $0.hasPrefix("com.apple.") }
            ?? identifiers[start..<end].lastIndex(where: tools.contains).map { $0 + 1 } ?? start + 1
        func own(_ part: ArraySlice<String>) -> [String] { part.filter { tools.contains($0) || $0 == Self.space || $0 == Self.flexibleSpace } }
        // Nothing is declared left of Back, so a tool someone put there comes after it.
        let early = identifiers[..<start].filter(tools.contains)
        return Layout(window: early + own(identifiers[start..<divider]), panel: own(identifiers[divider..<end]), trailing: own(identifiers[end...]))
    }

    /// The other way around: all the toolbar's items for `layout`. SwiftUI's own, which are the ones before Back and the divider, are taken from `declared`, the default set as SwiftUI has it.
    func identifiers(for layout: Layout, declared: [String]) -> [String]? {
        guard let start = declared.firstIndex(of: first), let end = declared.lastIndex(of: last), start < end else { return nil }
        let divider = declared[start..<end].filter { $0.hasPrefix("com.apple.") }
        return declared[..<start].filter { !tools.contains($0) } + [first] + layout.window + divider + layout.panel + [last] + layout.trailing
    }

    private func declare(_ layout: Layout) {
        var count: [String: Int] = [:]
        func slots(_ items: [String]) -> [Slot] {
            items.map { item in
                count[item, default: 0] += 1
                return Slot(item: item, number: count[item, default: 1])
            }
        }
        let window = slots(layout.window), panel = slots(layout.panel), trailing = slots(layout.trailing)
        let palette = tools.filter { count[$0] == nil }.map { Slot(item: $0, number: 0) }
        // Only what is different: `ReviewView` declares its toolbar again for every change, and SwiftUI puts it together again.
        if self.window != window { self.window = window }
        if self.panel != panel { self.panel = panel }
        if self.trailing != trailing { self.trailing = trailing }
        if self.palette != palette { self.palette = palette }
    }

    // MARK: Following the toolbar (piece 3)

    /// The window has the toolbar now, or its items changed. They are read a moment later, once: moving a tool is two changes.
    ///
    /// Natively SwiftUI follows the toolbar for itself, through its delegate, and the app isn't told.
    fileprivate func itemsChanged(in toolbar: NSToolbar) {
        // Also `true` for the changes made here, and for the same change in the project's other windows, whose toolbars AppKit keeps in step.
        guard !isReading else { return }
        isReading = true
        // ⚠️ `weak`: the event monitor in there can outlive its event, and a toolbar holds on to its buttons and so to the whole project. Every project someone closed stayed in memory.
        afterAnyDrag { [self, weak toolbar] in
            if let toolbar { read(toolbar) }
            isReading = false
        }
    }

    /// Calls `work` from the app's own event loop (piece 4).
    ///
    /// This has nothing to do with SwiftUI's bug. It is needed because the toolbar is declared again right after someone has changed it, which a native app never does, and it goes with that.
    ///
    /// ⚠️ That is never in the middle of a drag, and it mustn't be. AppKit still needs the item someone has just dropped when the drag ends a moment later, and throws ("object cannot be nil") if SwiftUI has made a new one by then. A drag has an event loop of its own, which leaves an event like this one in the queue. Neither a `Task` nor `RunLoop.perform(inModes: [.default])` waits for it: that loop runs in the default mode too.
    private func afterAnyDrag(_ work: @escaping () -> Void) {
        let id = Int.random(in: 1...Int.max)
        guard let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil, subtype: 0, data1: id, data2: 0) else { return work() }
        var monitor: Any?
        monitor = NSEvent.addLocalMonitorForEvents(matching: .applicationDefined) { event in
            guard event.data1 == id else { return event }
            monitor.map(NSEvent.removeMonitor)
            monitor = nil
            work()
            return nil
        }
        NSApp.postEvent(event, atStart: false)
    }

    /// Declares the toolbar as it is now, and sees to it that it can be: from here on the window's order and the declared one are the same, which is all that keeps SwiftUI from changing anything.
    private func read(_ toolbar: NSToolbar) {
        var wasPutInOrder = false
        if let layout = layout(of: toolbar.itemIdentifiers.map(\.rawValue)) {
            declare(layout)
            // Piece 5. What can't be declared goes back to its place: a divider someone moved, the space before the sidebar's button, a tool over the sidebar. It is also what puts a layout in order that SwiftUI scrambled before this file was there.
            let items = identifiers(for: layout, declared: SheetDelegate.declared(in: toolbar))?.map { NSToolbarItem.Identifier($0) }
            if let items, toolbar.itemIdentifiers != items {
                toolbar.itemIdentifiers = items
                wasPutInOrder = true
            }
        }
        settleSpaces(in: toolbar, always: wasPutInOrder)
    }

    /// Piece 6. SwiftUI has one entry for all spaces of a kind. When one of several is taken out it says `removed`, and at the next update that goes for the others too. Taking one of those out and putting it straight back makes it say `added`, which does no harm to something that is declared.
    ///
    /// `always`: the toolbar was just put in order, and there is no telling what the entry says after that.
    private func settleSpaces(in toolbar: NSToolbar, always: Bool) {
        for kind in [NSToolbarItem.Identifier.space, .flexibleSpace] {
            let count = toolbar.itemIdentifiers.count { $0 == kind }
            if always || count < spaces[kind.rawValue, default: 0], let index = toolbar.itemIdentifiers.lastIndex(of: kind) {
                toolbar.removeItem(at: index)
                toolbar.insertItem(withItemIdentifier: kind, at: index)
            }
            spaces[kind.rawValue] = count
        }
    }

    // MARK: The Customize Toolbar sheet (piece 7)

    /// The default set, whatever is in the toolbar now. Natively this is the declared order, and SwiftUI gives the right answer without any help.
    fileprivate func defaultSet(declared: [String]) -> [String] {
        identifiers(for: standard, declared: declared) ?? declared
    }

    /// What there is to drag into the toolbar: the tools, always in the same order, and one space of each kind. SwiftUI's own items have to be in the list, but the sheet doesn't show them. Natively it is every declared item, in the declared order.
    fileprivate func offer(declared: [String]) -> [String] {
        let own = declared.filter { !tools.contains($0) && $0 != Self.space && $0 != Self.flexibleSpace }
        return own.isEmpty ? [] : own + tools + [Self.space, Self.flexibleSpace]
    }
}

// MARK: - The buttons (piece 8)

extension View {
    /// Goes on the view that declares the arranged toolbar, outside everything that declares a part of it: follows the toolbar (piece 3) and gives it its buttons (piece 8).
    ///
    /// `button` makes the button for a tool's identifier. It is asked for all of them here, each time the view is updated. So what the buttons read counts as read by the view, and the view is updated when it changes, as it natively would be.
    func arrangedToolbar(_ arrangement: ToolbarArrangement, button: (String) -> some View) -> some View {
        modifier(ArrangedToolbar(arrangement: arrangement, current: arrangement.buttons(button)))
    }
}

/// The buttons of the arranged tools, as the view that declares the toolbar last made them. Each window has its own.
///
/// ⚠️ The buttons hold on to the view that made them, with everything it knows about the project. So this isn't kept in that view: the two would hold on to each other, and every project someone closes would stay in memory.
@Observable
final class ArrangedButtons {
    fileprivate var views: [String: AnyView]
    init(_ views: [String: AnyView]) { self.views = views }
}

private struct ArrangedToolbar: ViewModifier {
    let arrangement: ToolbarArrangement
    let current: [String: AnyView]
    /// The same object for as long as the view is there. Only the tools notice when there are new buttons in it. (The buttons themselves in the environment were a change for everything in the window: a page took half as long again to turn.)
    @State private var buttons: ArrangedButtons

    init(arrangement: ToolbarArrangement, current: [String: AnyView]) {
        self.arrangement = arrangement
        self.current = current
        _buttons = State(initialValue: ArrangedButtons(current))
    }

    func body(content: Content) -> some View {
        content
            .background { ToolbarArrangementReader(arrangement: arrangement, buttons: buttons, current: current) }
            .environment(buttons)
    }
}

/// What the `ToolbarItem` of an arranged tool holds: the tool's button, as the view that declares the toolbar last made it.
///
/// ⚠️ The button can't be written into the `ToolbarItem` itself, as it natively would be. SwiftUI asks a `ForEach` in a toolbar for an item's content once, when it first sees the item. It never asks again, however often the view that declares the toolbar is updated, and it doesn't watch what the button has read. Previous and Next stayed grayed out, because a project has no pages yet at that moment, and the tooltips and VoiceOver values of other tools were out of date. A view of its own around the button isn't enough: it watches, but the button in it is still the first one, with the actions and the environment values of that moment.
///
/// ⚠️ Two things keep the toolbar from being slow. Without either, SwiftUI takes every changed button for a changed toolbar: it puts the toolbar together again and makes a new `NSToolbarItem` for each tool in the palette, on every page turn. (A third more time for marking a page as reviewed. It is also the moment in which the bug above strikes.)
/// - The stack. The button's type isn't known here (`AnyView`), and what SwiftUI keeps for such an item is new each time. A stack is always one and the same view, whatever is in it.
/// - The tools are declared by a type that contains only their places (`ReviewView.ArrangedTools`). It doesn't change when the view that declares the toolbar does.
struct ArrangedTool: View {
    let item: String
    @Environment(ArrangedButtons.self) private var buttons: ArrangedButtons?

    var body: some View {
        ZStack { buttons?.views[item] }
    }
}

// MARK: - The window's toolbar

/// Invisible, behind the window's content: tells the arrangement what is in the window's toolbar (piece 3).
///
/// It is there to get hold of the window's `NSToolbar`, which SwiftUI doesn't hand out. A native app has no use for it.
struct ToolbarArrangementReader: NSViewRepresentable {
    let arrangement: ToolbarArrangement
    /// Where the toolbar finds its buttons, and the ones it is to find there now (piece 8).
    let buttons: ArrangedButtons
    let current: [String: AnyView]

    func makeNSView(context: Context) -> ReaderView { ReaderView(arrangement: arrangement) }
    func updateNSView(_ view: ReaderView, context: Context) { buttons.views = current }

    final class ReaderView: NSView {
        private let arrangement: ToolbarArrangement
        private var windowObservation: NSKeyValueObservation?
        private var toolbarObservation: NSKeyValueObservation?

        init(arrangement: ToolbarArrangement) {
            self.arrangement = arrangement
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            toolbarObservation = nil
            // SwiftUI gives the window another toolbar when it goes from Home to a project and back.
            // ⚠️ Only look at the toolbar here. This can be in the middle of a layout pass, and changing its items then makes AppKit throw ("min/max size is nan").
            windowObservation = window?.observe(\.toolbar, options: [.initial]) { [weak self] window, _ in
                MainActor.assumeIsolated { self?.read(window.toolbar) }
            }
        }

        private func read(_ toolbar: NSToolbar?) {
            toolbarObservation = nil
            guard arrangement.isOn, let toolbar, toolbar.identifier == arrangement.toolbarID else { return }
            SheetDelegate.install(in: toolbar, arrangement: arrangement)
            toolbarObservation = toolbar.observe(\.itemIdentifiers, options: [.initial]) { [arrangement] toolbar, _ in
                MainActor.assumeIsolated { arrangement.itemsChanged(in: toolbar) }
            }
        }
    }
}

/// Stands in front of SwiftUI's toolbar delegate (piece 7). Everything goes through to it, except what the Customize Toolbar sheet wants to know: the default set, and what there is to add.
///
/// Natively SwiftUI's delegate is the toolbar's delegate and answers both from the declaration. It would here too, but the declaration is the person's layout and not the default one.
///
/// ⚠️ If a macOS update makes toolbar buttons stop working or the sheet come up empty, look here first: it relies on SwiftUI not minding that it isn't the toolbar's delegate any more.
private final class SheetDelegate: NSObject, NSToolbarDelegate {
    /// Unsafe only on paper: it is never set again, and a toolbar asks its delegate on the main thread. The two overrides below can't be isolated, because `NSObject`'s aren't.
    nonisolated(unsafe) private weak var original: (any NSToolbarDelegate)?
    private let arrangement: ToolbarArrangement

    private init(original: any NSToolbarDelegate, arrangement: ToolbarArrangement) {
        self.original = original
        self.arrangement = arrangement
    }

    private static var key: UInt8 = 0

    static func install(in toolbar: NSToolbar, arrangement: ToolbarArrangement) {
        guard let original = toolbar.delegate, !(original is SheetDelegate) else { return }
        let delegate = SheetDelegate(original: original, arrangement: arrangement)
        // A toolbar doesn't keep its delegate alive, and this one has nobody else.
        objc_setAssociatedObject(toolbar, &key, delegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        toolbar.delegate = delegate
    }

    /// The default set as SwiftUI has it: the items in the order they are declared in.
    static func declared(in toolbar: NSToolbar) -> [String] {
        let delegate = toolbar.delegate
        // ⚠️ Not `original ?? delegate`: once SwiftUI's delegate is gone (a window that closes), that is this one, asking itself for ever.
        let original = if let standIn = delegate as? SheetDelegate { standIn.original } else { delegate }
        return original?.toolbarDefaultItemIdentifiers?(toolbar).map(\.rawValue) ?? []
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        arrangement.defaultSet(declared: Self.declared(in: toolbar)).map { NSToolbarItem.Identifier($0) }
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        let declared = original?.toolbarAllowedItemIdentifiers?(toolbar) ?? []
        return arrangement.offer(declared: declared.map(\.rawValue)).map { NSToolbarItem.Identifier($0) }
    }

    override nonisolated func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || (original?.responds(to: selector) ?? false)
    }

    override nonisolated func forwardingTarget(for selector: Selector!) -> Any? {
        original?.responds(to: selector) == true ? original : super.forwardingTarget(for: selector)
    }
}
#endif
