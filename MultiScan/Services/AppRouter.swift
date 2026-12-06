//
//  AppRouter.swift
//  MultiScan
//
//  App-level navigation requests that originate outside the view hierarchy: Spotlight results, App Intents, and the app-wide search UI.
//
//  `ContentView` observes `openRequest` / `wantsHome`; the review views consume the page number; `HomeView` binds its `.searchable` field to `searchText` / `isSearchPresented`.
//
//  There is one router per process (registered with `AppDependencyManager`). On macOS with several windows, every window observes it and the one showing the target project navigates an accepted limitation.
//

import Foundation
import Observation

@Observable
final class AppRouter {
    static let shared = AppRouter()

    /// A request to show a project (and optionally a specific page). `id` makes repeated requests for the same target distinguishable so `onChange` fires each time.
    struct OpenRequest: Equatable, Sendable {
        let id: UUID
        let projectUUID: UUID
        let pageNumber: Int?
        /// The page itself (`Page.uuid`), when the caller knows it. Preferred over `pageNumber`, which is only where the page *was* when the request was put together — a Spotlight result or a saved shortcut can be older than a reorder.
        var pageID: UUID? = nil
    }

    /// Pending open request; cleared by the view that fulfilled it (`consumeOpenRequest`).
    var openRequest: OpenRequest?

    /// Set when a system search should return to the Home screen before presenting results.
    var wantsHome = false

    /// Projects that are about to be removed — an import that came to nothing, a project deleted from another window or by the Delete Project intent. Every window showing one goes back to Home (`ContentView`), so no view is left holding a deleted model; reading one traps in SwiftData. Owned by `closeWindows(showing:)`.
    private(set) var closingProjects: Set<UUID> = []

    /// Which project each window is showing, by a token the window makes up (`ContentView`). Not observed: nothing draws from it.
    @ObservationIgnored private var shownProjects: [UUID: UUID] = [:]

    /// The open request a window has already taken on (`claim(_:)`).
    @ObservationIgnored private var claimedRequest: UUID?

    /// App-wide search state (bound to HomeView's search field).
    var searchText = ""
    var isSearchPresented = false

    func open(project: UUID, page: Int? = nil, pageID: UUID? = nil) {
        openRequest = OpenRequest(id: UUID(), projectUUID: project, pageNumber: page, pageID: pageID)
    }

    /// Shows Home with the search field presented and populated (system `searchInApp` schema).
    func showSearch(_ term: String) {
        openRequest = nil
        wantsHome = true
        searchText = term
        isSearchPresented = true
    }

    func consumeOpenRequest() {
        openRequest = nil
    }

    /// Whether the calling window is the one to switch to the request's project: `true` for the first window that asks about a request, `false` for every other. Each window observes the router, and with two of them on other projects both used to switch — two editors on one page, saving over each other.
    func claim(_ request: OpenRequest) -> Bool {
        guard claimedRequest != request.id else { return false }
        claimedRequest = request.id
        return true
    }

    // MARK: Closing a project that is about to be deleted

    /// A window reports the project it is showing now (`nil` = Home, or the window is going away).
    func window(_ window: UUID, isShowing project: UUID?) {
        shownProjects[window] = project
    }

    func isShowing(_ project: UUID) -> Bool {
        shownProjects.values.contains(project)
    }

    /// Sends every window showing one of `projects` back to Home and gives the views a moment to let go of the models. **Call this before deleting a project, then delete it** — returns at once when no window is showing any of them, which is the usual case.
    ///
    /// It waits for the windows to *say* they have let go (`window(_:isShowing:)`), not for a fixed time: a scene in the background, or a sheet still on its way out, can take longer than any fixed moment, and the caller deletes the project as soon as this returns.
    func closeWindows(showing projects: [UUID]) async {
        let shown = Set(projects.filter(isShowing))
        guard !shown.isEmpty else { return }
        closingProjects.formUnion(shown)

        let clock = ContinuousClock()
        let deadline = clock.now + Self.closeTimeout
        while shown.contains(where: isShowing), clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        // The window has switched to Home; its review view is torn down within the same update or the next.
        try? await Task.sleep(for: .milliseconds(150))
        closingProjects.subtract(shown)
    }

    /// The longest `closeWindows` waits for a window that doesn't answer (one whose scene the system has suspended).
    private static let closeTimeout: Duration = .seconds(2)

    /// Consumes a pending open request that targets `document`, navigating to the requested page. Requests for other projects are left alone for the view showing that project.
    func fulfillOpenRequest(for document: Document, navigationState: NavigationState) {
        guard let request = openRequest, request.projectUUID == document.uuid else { return }
        // Where the page is now, when the request names it; the number it came with otherwise.
        let pageNumber = request.pageID.flatMap { id in
            document.unwrappedPages.first { $0.uuid == id }?.pageNumber
        } ?? request.pageNumber
        if let pageNumber, navigationState.currentPageNumber != pageNumber {
            navigationState.goToPage(pageNumber: pageNumber)
        }
        consumeOpenRequest()
    }
}
