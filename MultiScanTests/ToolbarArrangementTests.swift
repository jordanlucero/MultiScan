//
//  ToolbarArrangementTests.swift
//  MultiScanTests
//
//  **Goes with the workaround.** When ToolbarArrangement.swift is removed, this file is too: nothing in it tests native behavior.
//
//  The order the Mac's review toolbar is declared in (`ToolbarArrangement`): read from the layout AppKit saved, kept in step with the toolbar, and put right where SwiftUI couldn't declare it. And the buttons that get into it (`ArrangedTool`).
//
//  ⚠️ These tests passing doesn't mean the workaround is still needed, or that it still works: all but the ones about the buttons use a plain `NSToolbar` and a stand-in for SwiftUI's delegate. The bug itself can't be tested here, because it crashes the app that hosts the tests. "Is it still needed?" in ToolbarArrangement.swift says how to find out by hand.
//

#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import MultiScan

@Suite("Toolbar arrangement")
struct ToolbarArrangementTests {
    private static let sidebar = "com.apple.SwiftUI.navigationSplitView.toggleSidebar"
    private static let sidebarDivider = "com.apple.SwiftUI.splitViewSeparator-0d2"
    private static let divider = "com.apple.SwiftUI.splitViewSeparator-0i"
    private static let space = ToolbarArrangement.space
    private static let flexible = ToolbarArrangement.flexibleSpace

    private static let before = [flexible, sidebar, sidebarDivider, "back"]
    private static let standard = before + ["previous", "next", space, "status", divider, flexible, "panel"]

    /// An arrangement of a toolbar of its own, with `saved` as the layout AppKit left in the defaults. It is on, whatever launch arguments the tests run with.
    private func makeArrangement(saved: [String]? = nil, isOn: Bool = true) -> ToolbarArrangement {
        let id = "test-\(UUID().uuidString)"
        let defaults = Fixtures.defaults("toolbar")
        if let saved { defaults.set(["TB Item Identifiers": saved], forKey: "NSToolbar Configuration \(id)") }
        return ToolbarArrangement(
            toolbarID: id, first: "back", last: "panel",
            standard: .init(window: ["previous", "next", Self.space, "status"], panel: [Self.flexible]),
            tools: ["previous", "next", "status", "guide", "export"], defaults: defaults, isOn: isOn
        )
    }

    // MARK: Reading

    @Test func withoutASavedLayoutTheDefaultIsDeclared() {
        let arrangement = makeArrangement()
        #expect(arrangement.window.map(\.item) == ["previous", "next", Self.space, "status"])
        #expect(arrangement.panel.map(\.item) == [Self.flexible])
        #expect(arrangement.trailing.isEmpty)
        #expect(arrangement.palette.map(\.item) == ["guide", "export"])
    }

    /// Tools after the divider are over the text panel; what isn't in the toolbar is in the palette.
    @Test func aSavedLayoutIsDeclaredInItsOwnOrder() {
        let arrangement = makeArrangement(saved: Self.before + ["guide", "next", Self.divider, "status", Self.space, "previous", Self.flexible, "panel"])
        #expect(arrangement.window.map(\.item) == ["guide", "next"])
        #expect(arrangement.panel.map(\.item) == ["status", Self.space, "previous", Self.flexible])
        #expect(arrangement.palette.map(\.item) == ["export"])
    }

    /// Without the launch argument the toolbar is native: the default order is declared, whatever someone has made of it.
    @Test func switchedOffItDeclaresTheDefaultOrder() {
        let arrangement = makeArrangement(saved: Self.before + ["guide", "next", Self.divider, "status", Self.flexible, "panel"], isOn: false)
        #expect(arrangement.window.map(\.item) == ["previous", "next", Self.space, "status"])
        #expect(arrangement.panel.map(\.item) == [Self.flexible])
        #expect(arrangement.palette.map(\.item) == ["guide", "export"])
    }

    /// SwiftUI tells the places in the toolbar apart by their ids, and spaces are all called the same.
    @Test func everyPlaceHasAnIdOfItsOwn() {
        let arrangement = makeArrangement(saved: Self.before + [Self.space, "next", Self.space, Self.flexible, Self.divider, Self.space, Self.flexible, "panel", Self.flexible])
        let ids = (arrangement.window + arrangement.panel + arrangement.trailing + arrangement.palette).map(\.id)
        #expect(ids.count == 11)
        #expect(Set(ids).count == ids.count)
    }

    /// The layout the bug left on the developer's Mac: the divider behind the panel's toggle, so nothing was drawn over the panel, not even the toggle.
    @Test func aDividerPushedBehindTheToggleGoesBackInFrontOfTheSpaceBeforeIt() throws {
        let arrangement = makeArrangement()
        let scrambled = Self.before + ["guide", "previous", Self.space, "status", "next", Self.flexible, "panel", Self.divider]
        let layout = try #require(arrangement.layout(of: scrambled))
        #expect(layout == .init(window: ["guide", "previous", Self.space, "status", "next"], panel: [Self.flexible]))
        #expect(arrangement.identifiers(for: layout, declared: Self.standard) == Self.before + ["guide", "previous", Self.space, "status", "next", Self.divider, Self.flexible, "panel"])
    }

    /// Nothing is declared over the sidebar. And a tool this version doesn't have isn't declared at all.
    @Test func whatHasNoPlaceIsPutWhereItCanBeDeclared() throws {
        let arrangement = makeArrangement()
        let layout = try #require(arrangement.layout(of: ["export", Self.sidebar, Self.sidebarDivider, "back", "next", "somethingNew", Self.divider, "panel", "guide"]))
        #expect(layout == .init(window: ["export", "next"], panel: [], trailing: ["guide"]))
        #expect(arrangement.identifiers(for: layout, declared: Self.standard) == Self.before + ["export", "next", Self.divider, "panel", "guide"])
    }

    @Test(arguments: [[], ["back"], ["panel"], ["panel", "back"], ["com.apple.SwiftUI.search"]])
    func whatIsNotTheWholeToolbarIsNotALayout(identifiers: [String]) {
        #expect(makeArrangement().layout(of: identifiers) == nil)
        // In the defaults, neither: then it is the default that is declared.
        #expect(makeArrangement(saved: identifiers).window.count == 4)
    }

    /// Whatever someone makes of the toolbar, it is declared in exactly that order.
    @Test func anyLayoutSurvivesBeingDeclared() throws {
        let arrangement = makeArrangement()
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            var items = ["previous", "next", "status", "guide", "export", Self.space, Self.space, Self.flexible].filter { _ in Int.random(in: 0..<4, using: &generator) > 0 }
            items.shuffle(using: &generator)
            items.insert(Self.divider, at: Int.random(in: 0...items.count, using: &generator))
            let identifiers = Self.before + items + ["panel"]
            let layout = try #require(arrangement.layout(of: identifiers))
            #expect(arrangement.identifiers(for: layout, declared: Self.standard) == identifiers)
        }
    }

    // MARK: Following a toolbar

    /// Stands in for SwiftUI's delegate, and notes what SwiftUI would note: the last thing that happened to each kind of item.
    private final class Delegate: NSObject, NSToolbarDelegate {
        var notes: [String: String] = [:]
        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { ToolbarArrangementTests.standard.map { .init($0) } }
        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { (ToolbarArrangementTests.standard + ["guide", "export"]).map { .init($0) } }
        func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? { NSToolbarItem(itemIdentifier: id) }
        func toolbarWillAddItem(_ notification: Notification) { note(notification, "added") }
        func toolbarDidRemoveItem(_ notification: Notification) { note(notification, "removed") }
        private func note(_ notification: Notification, _ what: String) {
            if let item = notification.userInfo?["item"] as? NSToolbarItem { notes[item.itemIdentifier.rawValue] = what }
        }
    }

    /// A window that is never shown, with a toolbar the arrangement follows. It keeps the delegate, which a toolbar doesn't.
    private final class Bench {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        let toolbar: NSToolbar
        var delegate: Delegate? = Delegate()
        var items: [String] { toolbar.itemIdentifiers.map(\.rawValue) }

        init(_ arrangement: ToolbarArrangement) {
            toolbar = NSToolbar(identifier: arrangement.toolbarID)
            toolbar.allowsUserCustomization = true
            toolbar.delegate = delegate
            window.isReleasedWhenClosed = false
            window.contentView?.addSubview(ToolbarArrangementReader.ReaderView(arrangement: arrangement))
            window.toolbar = toolbar
        }
    }

    /// The arrangement reads the toolbar a moment after it has changed.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(50)) }

    @Test func theArrangementFollowsTheToolbar() async throws {
        let arrangement = makeArrangement()
        let bench = Bench(arrangement), toolbar = bench.toolbar
        try await settle()
        #expect(bench.items == Self.standard)
        toolbar.insertItem(withItemIdentifier: .init("guide"), at: 4)
        let status = try #require(toolbar.itemIdentifiers.firstIndex(of: .init("status")))
        toolbar.removeItem(at: status)
        toolbar.insertItem(withItemIdentifier: .init("status"), at: toolbar.items.count - 1)
        try await settle()
        #expect(arrangement.window.map(\.item) == ["guide", "previous", "next", Self.space])
        #expect(arrangement.panel.map(\.item) == [Self.flexible, "status"])
        #expect(arrangement.palette.map(\.item) == ["export"])
        bench.window.close()
    }

    /// What SwiftUI has no way to declare doesn't stay: from then on it would work from another order than the window's.
    @Test func whatCanNotBeDeclaredGoesBackToItsPlace() async throws {
        let arrangement = makeArrangement()
        let bench = Bench(arrangement), toolbar = bench.toolbar
        try await settle()
        #expect(bench.items == Self.standard)
        // The space before the sidebar's button taken out, the divider moved behind the toggle.
        toolbar.removeItem(at: 0)
        let divider = try #require(toolbar.itemIdentifiers.firstIndex(of: .init(Self.divider)))
        toolbar.removeItem(at: divider)
        toolbar.insertItem(withItemIdentifier: .init(Self.divider), at: toolbar.items.count)
        try await settle()
        #expect(toolbar.itemIdentifiers.map(\.rawValue) == Self.standard)
        bench.window.close()
    }

    /// SwiftUI has one note for all spaces of a kind. It must not say "removed" while there are some left, or SwiftUI takes those out too.
    @Test func oneOfSeveralSpacesCanBeTakenOut() async throws {
        let arrangement = makeArrangement()
        let bench = Bench(arrangement), toolbar = bench.toolbar
        let delegate = try #require(bench.delegate)
        try await settle()
        toolbar.insertItem(withItemIdentifier: .space, at: 4)
        try await settle()
        #expect(arrangement.window.map(\.item) == [Self.space, "previous", "next", Self.space, "status"])
        toolbar.removeItem(at: 4)
        #expect(delegate.notes[Self.space] == "removed")
        try await settle()
        #expect(delegate.notes[Self.space] == "added")
        #expect(toolbar.itemIdentifiers.map(\.rawValue) == Self.standard)

        // The last one is really gone.
        toolbar.removeItem(at: 6)
        try await settle()
        #expect(delegate.notes[Self.space] == "removed")
        #expect(arrangement.window.map(\.item) == ["previous", "next", "status"])
        bench.window.close()
    }

    /// The Customize Toolbar sheet asks the delegate for the default set. SwiftUI would answer with the order the toolbar is declared in, which is the one someone already has.
    @Test func theDefaultSetStaysTheDefault() async throws {
        let arrangement = makeArrangement()
        let bench = Bench(arrangement), toolbar = bench.toolbar
        let delegate = try #require(bench.delegate)
        try await settle()
        #expect(toolbar.delegate !== delegate)
        toolbar.insertItem(withItemIdentifier: .init("export"), at: 5)
        try await settle()
        #expect(toolbar.delegate?.toolbarDefaultItemIdentifiers?(toolbar).map(\.rawValue) == Self.standard)
        // Everything else still goes to the delegate it had.
        #expect(toolbar.delegate?.toolbar?(toolbar, itemForItemIdentifier: .init("guide"), willBeInsertedIntoToolbar: false) != nil)
        bench.window.close()
    }

    /// Also a space once there is none left in the toolbar: SwiftUI offers only what is declared, and as often as it is.
    @Test func theSheetOffersEveryToolAndOneSpaceOfEachKind() async throws {
        let arrangement = makeArrangement()
        let bench = Bench(arrangement), toolbar = bench.toolbar
        try await settle()
        func offer() -> [String] { toolbar.delegate?.toolbarAllowedItemIdentifiers?(toolbar).map(\.rawValue).filter { $0 != "back" && $0 != "panel" && !$0.hasPrefix("com.apple.") } ?? [] }
        let everything = ["previous", "next", "status", "guide", "export", Self.space, Self.flexible]
        #expect(offer() == everything)

        toolbar.insertItem(withItemIdentifier: .space, at: 4)
        toolbar.insertItem(withItemIdentifier: .init("export"), at: 4)
        try await settle()
        #expect(offer() == everything)

        while let index = toolbar.itemIdentifiers.firstIndex(of: .space) { toolbar.removeItem(at: index) }
        try await settle()
        #expect(offer() == everything)
        bench.window.close()
    }

    /// A window that closes: SwiftUI's delegate goes first, and AppKit may still ask.
    @Test func aToolbarWhoseDelegateIsGoneHasNoDefaultSet() async throws {
        let arrangement = makeArrangement()
        let bench = Bench(arrangement), toolbar = bench.toolbar
        try await settle()
        bench.delegate = nil
        #expect(toolbar.delegate?.toolbarDefaultItemIdentifiers?(toolbar) == [])
        toolbar.removeItem(at: 4)
        try await settle()
        #expect(arrangement.window.map(\.item) == ["next", Self.space, "status"])
        bench.window.close()
    }

    // MARK: The buttons

    @Observable fileprivate final class Pages {
        var current = 1
        var log: [String] = []
    }

    /// Declares its toolbar the way `ReviewView` does. `project` stands for what a view is given from outside: only an update of the view brings a new one.
    private struct Tools: View {
        let arrangement: ToolbarArrangement
        let pages: Pages
        let project: String

        var body: some View {
            Color.clear
                .toolbar(id: arrangement.toolbarID) {
                    ForEach(arrangement.window) { slot in
                        ToolbarItem(id: slot.item) { ArrangedTool(item: slot.item) }
                    }
                }
                .arrangedToolbar(arrangement) { item in
                    Button(item) { pages.log.append("\(item) in \(project) on page \(pages.current)") }
                        .disabled(pages.current == 1)
                        .help("Page \(pages.current) of \(project)")
                }
        }
    }

    /// A window that is never shown, with a toolbar from SwiftUI. "next" is in it.
    private final class Stage {
        let arrangement: ToolbarArrangement
        let view = NSHostingView(rootView: AnyView(EmptyView()))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        var next: NSToolbarItem? { window.toolbar?.items.first { $0.itemIdentifier.rawValue == "next" } }

        init(_ arrangement: ToolbarArrangement) {
            self.arrangement = arrangement
            view.sceneBridgingOptions = .toolbars
            window.isReleasedWhenClosed = false
            window.contentView = view
        }

        func show(_ pages: Pages, project: String) {
            view.rootView = AnyView(Tools(arrangement: arrangement, pages: pages, project: project))
        }

        /// SwiftUI takes a moment.
        func waitForTip(_ tip: String) async throws {
            for _ in 0..<100 where next?.toolTip != tip { try await Task.sleep(for: .milliseconds(20)) }
            #expect(next?.toolTip == tip)
        }

        func close() {
            window.close()
            UserDefaults.standard.removeObject(forKey: "NSToolbar Configuration \(arrangement.toolbarID)")
        }
    }

    private func makeStage() -> Stage { Stage(makeArrangement(saved: ["back", "next", Self.divider, "panel"])) }

    /// ⚠️ SwiftUI asks a `ForEach` in a toolbar for its content once. A button written straight into it stays as it was when the project opened: Previous and Next were grayed out for good.
    @Test func theButtonsKeepUpWithTheApp() async throws {
        let stage = makeStage(), pages = Pages()
        defer { stage.close() }
        /// Presses the entry the tool has in the overflow menu: the same button in another form.
        func press() throws -> Bool {
            let entry = try #require(stage.next?.menuFormRepresentation)
            if entry.isEnabled, let action = entry.action { NSApp.sendAction(action, to: entry.target, from: entry) }
            return entry.isEnabled
        }

        stage.show(pages, project: "Harbour")
        try await stage.waitForTip("Page 1 of Harbour")
        #expect(try press() == false)
        // Something the button reads has changed.
        pages.current = 2
        try await stage.waitForTip("Page 2 of Harbour")
        #expect(try press())
        // The view has been updated, and nothing the button reads has changed.
        stage.show(pages, project: "Tides")
        try await stage.waitForTip("Page 2 of Tides")
        #expect(try press())
        #expect(pages.log == ["next in Harbour on page 2", "next in Tides on page 2"])
    }

    /// The buttons know the whole project. Nothing may hold on to them once the window shows something else.
    @Test func aClosedProjectIsLetGoOf() async throws {
        let stage = makeStage()
        defer { stage.close() }
        weak var closed: Pages?
        do {
            let pages = Pages()
            closed = pages
            stage.show(pages, project: "Harbour")
            try await stage.waitForTip("Page 1 of Harbour")
            pages.current = 2
            try await stage.waitForTip("Page 2 of Harbour")
        }
        stage.view.rootView = AnyView(EmptyView())
        for _ in 0..<100 where closed != nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(closed == nil)
    }
}
#endif
