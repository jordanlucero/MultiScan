//
//  ClosedProjectTests.swift
//  MultiScanTests
//
//  A project that is closed has to leave memory, and so has the editor of a page that is no longer open.
//
//  What goes wrong is always the same: `ReviewView` hands a closure to an object it owns, the closure holds the view, and the view holds the object. Every project someone had opened stayed in memory that way, with the editor of every page they had looked at. Nothing in the app shows it, so it is checked here.
//

import Foundation
import SwiftData
import SwiftUI
import Testing
@testable import MultiScan
#if os(macOS)
import AppKit
#endif

@Suite("Closed projects")
struct ClosedProjectTests {
    private let container = Fixtures.container()

    /// Stands in for `ReviewView`: holds the editor, and is held by the closure it gave it.
    private final class Screen {
        var controller: PageTextController?
    }

    @Test(arguments: [false, true])
    func anEditorThatIsDoneLetsGoOfTheScreen(discardingEdits: Bool) throws {
        let document = Fixtures.makeProject(texts: ["The Harbour"], in: container.mainContext)
        let page = try #require(document.unwrappedPages.first)
        weak var screen: Screen?
        weak var editor: PageTextController?
        do {
            let review = Screen(), controller = PageTextController(page: page)
            controller.onRecaptureRequested = { _ in review.controller?.saveNow() }
            review.controller = controller
            (screen, editor) = (review, controller)
            if discardingEdits { controller.detachDiscardingEdits() } else { controller.detach() }
        }
        #expect(screen == nil)
        #expect(editor == nil)
    }

    #if os(macOS)
    /// The real view, in a window that is never shown.
    ///
    /// ⚠️ The window must not get the review toolbar. These tests run with the app's own settings, and AppKit saves a toolbar's layout there: it is the one this person has arranged for themselves.
    @Test func aClosedProjectLeavesMemory() async throws {
        let document = Fixtures.makeProject(texts: ["The Harbour", "The Tide", "The Clerk"], in: container.mainContext)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 700), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: AnyView(
            ReviewView(document: document, onDismiss: {})
                .environment(AppRouter())
                .modelContainer(container)
        ))
        view.sceneBridgingOptions = []
        window.contentView = view

        // The project's session, by the one way it can be had from outside.
        func session() -> NavigationState? {
            FrontProject.shared.navigationState.flatMap { $0.selectedDocument === document ? $0 : nil }
        }
        for _ in 0..<100 where session()?.currentPage == nil {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(window.toolbar == nil)
        weak var closed: NavigationState?
        do {
            let open = try #require(session())
            closed = open
            // A second page, and so a second editor.
            open.nextPage()
            try await Task.sleep(for: .milliseconds(200))
        }

        view.rootView = AnyView(EmptyView())
        for _ in 0..<150 where closed != nil {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(session() == nil)
        #expect(closed == nil)
        #expect(window.toolbar == nil)
    }
    #endif
}
