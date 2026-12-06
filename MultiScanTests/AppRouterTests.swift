//
//  AppRouterTests.swift
//  MultiScanTests
//

import Foundation
import Testing
import SwiftData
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
        #expect(router.searchText == "receipts")
        #expect(router.isSearchPresented)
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

    // MARK: Closing a project before it is deleted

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
        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("router-\(UUID().uuidString)")))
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
