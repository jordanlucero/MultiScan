//
//  AppRouterTests.swift
//  MultiScanTests
//

import Foundation
import Testing
import SwiftData
import SwiftUI
@testable import MultiScan

@Suite("App router")
struct AppRouterTests {
    let container = Fixtures.container()

    @Test func openRequestsAreDistinctEvenForTheSameTarget() {
        let router = AppRouter()
        let project = UUID()
        router.open(project: project, page: 3)
        let first = router.openRequest
        router.open(project: project, page: 3)
        #expect(first != router.openRequest)
        #expect(router.openRequest?.projectUUID == project)
        #expect(router.openRequest?.pageNumber == 3)

        router.consumeOpenRequest()
        #expect(router.openRequest == nil)
    }

    @Test func showSearchReturnsHomeWithTheTerm() {
        let router = AppRouter()
        router.open(project: UUID())
        router.showSearch("receipts")
        #expect(router.openRequest == nil)
        #expect(router.wantsHome)
        // For the one window that goes Home, once.
        #expect(router.takeSearchTerm() == "receipts")
        #expect(router.takeSearchTerm() == nil)
    }

    @Test func fulfillingARequestNavigatesAndConsumesOnlyMatchingProjects() throws {
        let document = Fixtures.makeProject(texts: ["A", "B", "C"], in: container.mainContext)
        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("router")))
        state.setupNavigation(for: document)
        let router = AppRouter()

        router.open(project: UUID(), page: 2)
        router.fulfillOpenRequest(for: document, navigationState: state)
        #expect(router.openRequest != nil) // someone else's project
        #expect(state.currentPageNumber == 1)

        router.open(project: try #require(document.uuid), page: 3)
        router.fulfillOpenRequest(for: document, navigationState: state)
        #expect(router.openRequest == nil)
        #expect(state.currentPageNumber == 3)
    }

    // MARK: Which window

    @Test func aRequestGoesToTheWindowItWasMadeIn() throws {
        let router = AppRouter()
        let (reading, searching) = (UUID(), UUID())
        router.windowCameForward(searching)
        router.windowCameForward(reading)

        // The other window asks first, and is even the one in front.
        router.open(project: UUID(), in: searching)
        let request = try #require(router.openRequest)
        #expect(!router.claim(request, by: reading, isInBackground: false))
        #expect(router.claim(request, by: searching, isInBackground: false))
        #expect(!router.claim(request, by: searching, isInBackground: false))
    }

    @Test func aRequestFromOutsideGoesToTheWindowInFront() throws {
        let router = AppRouter()
        let (front, other) = (UUID(), UUID())
        router.windowCameForward(other)
        router.windowCameForward(front)

        router.open(project: UUID())
        #expect(!router.claim(try #require(router.openRequest), by: other, isInBackground: false))
        #expect(router.claim(try #require(router.openRequest), by: front, isInBackground: false))

        router.wantsHome = true
        #expect(!router.claimHome(by: other, isInBackground: false))
        #expect(router.wantsHome)
        #expect(router.claimHome(by: front, isInBackground: false))
        #expect(!router.wantsHome)
        // Answered: nobody else goes Home.
        #expect(!router.claimHome(by: front, isInBackground: false))
    }

    @Test func aWindowThatIsGoneDoesNotHoldRequestsUp() throws {
        let router = AppRouter()
        let (closed, other) = (UUID(), UUID())
        router.windowCameForward(closed)
        // Not the one in front: changes nothing.
        router.windowWentBack(other)
        router.open(project: UUID())
        #expect(!router.claim(try #require(router.openRequest), by: other, isInBackground: false))

        router.windowWentBack(closed)
        #expect(router.claim(try #require(router.openRequest), by: other, isInBackground: false))
        router.showSearch("receipts")
        #expect(router.claimHome(by: other, isInBackground: false))
    }

    /// The user is in another app: no window is in front, and the one that will be hasn't come forward yet.
    @Test func aRequestWaitsForTheWindowThatComesForward() throws {
        let router = AppRouter()
        let (hidden, coming) = (UUID(), UUID())
        router.windowCameForward(coming)
        router.windowCameForward(hidden)
        router.windowWentBack(hidden)

        router.open(project: UUID())
        let request = try #require(router.openRequest)
        #expect(!router.claim(request, by: hidden, isInBackground: true))
        #expect(!router.claim(request, by: coming, isInBackground: true))
        router.wantsHome = true
        #expect(!router.claimHome(by: hidden, isInBackground: true))
        #expect(router.wantsHome)

        router.windowCameForward(coming)
        #expect(router.claim(request, by: coming, isInBackground: false))
        #expect(router.claimHome(by: coming, isInBackground: false))
        #expect(!router.wantsHome)
    }

    /// On iPad a window that returns from the background behind the one in front calls itself active for a moment.
    @Test func aWindowReturningBehindTheOneInFrontDoesNotStayInFront() throws {
        let router = AppRouter()
        let (front, behind) = (UUID(), UUID())
        router.windowCameForward(front)
        router.windowCameForward(behind)
        router.windowLeftFront(behind)
        router.open(project: UUID())
        #expect(!router.claim(try #require(router.openRequest), by: behind, isInBackground: false))
        #expect(router.claim(try #require(router.openRequest), by: front, isInBackground: false))

        // Another app comes to the front: the window the user was in last is still the one.
        router.windowLeftFront(front)
        router.open(project: UUID())
        #expect(!router.claim(try #require(router.openRequest), by: behind, isInBackground: false))
        #expect(router.claim(try #require(router.openRequest), by: front, isInBackground: false))
    }

    #if os(macOS)
    /// Smart Separate goes on in Project Options when the project's window is closed, and can have something to ask.
    @Test func dialogsAreInProjectOptionsWhileThereIsNoOtherWindow() {
        let router = AppRouter()
        var isDialogUp = false
        router.isDialogUp = { isDialogUp }
        let (main, first, second) = (UUID(), UUID(), UUID())
        router.windowCameForward(main)
        router.optionsWindow(first, isAbout: UUID())
        #expect(router.dialogWindow == main)
        router.windowWentBack(main)
        #expect(router.dialogWindow == first)

        // It stays where it is, until a window comes that is there for it.
        isDialogUp = true
        router.optionsWindow(second, isAbout: UUID())
        #expect(router.dialogWindow == first)
        router.optionsWindow(first, isAbout: nil)
        #expect(router.dialogWindow == second)
        router.windowCameForward(main)
        #expect(router.dialogWindow == main)
    }
    #endif

    /// A notice comes up once, so it has to be where the user is. A project's window shows none: then any window on Home does.
    @Test func anImportNoticeIsShownWhereTheUserIs() {
        let router = AppRouter()
        let (first, second) = (UUID(), UUID())
        #expect(router.showsNotices(in: nil))
        router.windowCameForward(first)
        router.windowCameForward(second)
        #expect(router.showsNotices(in: second))
        #expect(!router.showsNotices(in: first))
        router.window(second, isShowing: UUID())
        #expect(router.showsNotices(in: first))
    }

    @Test func theAppsDialogsAreShownInOneWindow() {
        let router = AppRouter()
        var isUp = false
        router.isDialogUp = { isUp }
        let (first, second) = (UUID(), UUID())
        // A preview isn't in any window.
        #expect(router.showsDialogs(in: nil))

        // They go where the user is.
        router.windowCameForward(first)
        router.windowCameForward(second)
        #expect(router.showsDialogs(in: second))
        #expect(!router.showsDialogs(in: first))

        // One that is up stays, wherever the user goes.
        isUp = true
        router.windowCameForward(first)
        #expect(router.showsDialogs(in: second))
        #expect(!router.showsDialogs(in: first))

        // Answered: the next is for the window the user is in by then.
        isUp = false
        router.placeDialogs()
        #expect(router.showsDialogs(in: first))
        #expect(!router.showsDialogs(in: second))
    }

    @Test func aDialogMovesWhenItsWindowIsGone() {
        let router = AppRouter()
        router.isDialogUp = { true }
        let (first, second) = (UUID(), UUID())
        router.windowCameForward(first)
        #expect(router.showsDialogs(in: first))

        // The whole app goes to the background and comes back: it is still where it was.
        router.windowWentBack(first)
        #expect(router.showsDialogs(in: first))
        router.windowCameForward(first)
        router.windowCameForward(second)
        #expect(router.showsDialogs(in: first))

        // Side by side on iPad: the other window is in front already and doesn't come forward again.
        router.windowWentBack(first)
        #expect(router.showsDialogs(in: second))
        #expect(!router.showsDialogs(in: first))
    }

    @Test func aProjectOpenElsewhereBringsItsWindowForward() {
        let router = AppRouter()
        let (home, showing, project) = (UUID(), UUID(), UUID())
        var raised: [UUID] = []
        var canRaise = true
        for window in [home, showing] {
            router.window(window, comesForwardBy: {
                if canRaise { raised.append(window) }
                return canRaise
            })
        }
        // Nobody shows it, or only the window that asks.
        #expect(!router.bringForward(windowShowing: project, otherThan: home))
        router.window(home, isShowing: project)
        #expect(!router.bringForward(windowShowing: project, otherThan: home))
        router.window(home, isShowing: nil)

        router.window(showing, isShowing: project)
        #expect(router.bringForward(windowShowing: project, otherThan: home))
        #expect(raised == [showing])
        #expect(!router.bringForward(windowShowing: UUID(), otherThan: home))

        // A window that can't be brought forward must not keep the project from being opened.
        canRaise = false
        #expect(!router.bringForward(windowShowing: project, otherThan: home))
        router.window(showing, comesForwardBy: nil)
        #expect(!router.bringForward(windowShowing: project, otherThan: home))
    }

    // MARK: Closing a project before it is deleted

    #if os(macOS)
    /// The real view, in a window that is never on screen. While it switches from Home to a project it has two `WindowRaiser`s for a moment. On iPad the old one took back what the new one had just told the router, and the project was opened a second time in another window. On the Mac that didn't happen, so this test doesn't show it: it only checks that a window can be brought forward at all once it shows a project.
    ///
    /// ⚠️ The window must not get the review toolbar (`aClosedProjectLeavesMemory` says why).
    @Test func aWindowCanBeBroughtForwardAfterItHasSwitchedToAProject() async throws {
        let document = Fixtures.makeProject(texts: ["One", "Two"], in: container.mainContext)
        let project = try #require(document.uuid)
        let router = AppRouter()
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1200, height: 700), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: AnyView(
            ContentView()
                .environment(router)
                .environment(\.scenePhase, .active)
                .modelContainer(container)
        ))
        view.sceneBridgingOptions = []
        window.contentView = view
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(300))

        router.open(project: project)
        for _ in 0..<100 where !router.isShowing(project) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(router.isShowing(project))
        // Home fades out for a quarter of a second.
        try await Task.sleep(for: .milliseconds(800))
        #expect(router.bringForward(windowShowing: project, otherThan: UUID()))
        view.rootView = AnyView(EmptyView())
        try await Task.sleep(for: .milliseconds(200))
        #expect(window.toolbar == nil)
    }
    #endif

    @Test func closingAProjectNobodyShowsDoesNotWait() async {
        let router = AppRouter()
        let clock = ContinuousClock()
        let elapsed = await clock.measure {
            await router.closeWindows(showing: [UUID(), UUID()])
        }
        #expect(elapsed < .milliseconds(50))
        #expect(router.closingProjects.isEmpty)
    }

    @Test func aWindowShowingAProjectIsAskedToLetGoOfIt() async {
        let router = AppRouter()
        let window = UUID()
        let project = UUID()
        router.window(window, isShowing: project)
        #expect(router.isShowing(project))

        let closing = Task { await router.closeWindows(showing: [project, UUID()]) }
        // The window sees the request while the deleter waits…
        try? await Task.sleep(for: .milliseconds(40))
        #expect(router.closingProjects == [project])
        router.window(window, isShowing: nil)

        // …and it is withdrawn once the wait is over.
        await closing.value
        #expect(router.closingProjects.isEmpty)
        #expect(!router.isShowing(project))
    }

    @Test func aRequestThatNamesThePageFindsItWhereItIsNow() throws {
        let document = Fixtures.makeProject(texts: ["A", "B", "C"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("router")))
        state.setupNavigation(for: document)
        let router = AppRouter()

        // "C" was page 3 when the request was put together; it has changed places with "B" since.
        let pageC = try #require(pages[2].uuid)
        pages[2].pageNumber = 2
        pages[1].pageNumber = 3
        state.refreshPageOrder()

        router.open(project: try #require(document.uuid), page: 3, pageID: pageC)
        router.fulfillOpenRequest(for: document, navigationState: state)
        #expect(state.currentPage?.plainText == "C")
        #expect(state.currentPageNumber == 2)
        #expect(router.openRequest == nil)

        // A page that is gone falls back to the number the request came with.
        router.open(project: try #require(document.uuid), page: 3, pageID: UUID())
        router.fulfillOpenRequest(for: document, navigationState: state)
        #expect(state.currentPage?.plainText == "B")
    }
}
