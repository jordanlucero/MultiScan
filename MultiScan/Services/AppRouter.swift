//
//  AppRouter.swift
//  MultiScan
//
//  App-level navigation requests that originate outside the view hierarchy: Spotlight results, App Intents, and the app-wide search UI.
//
//  `ContentView` observes `openRequest` / `wantsHome`; the review views consume the page number; a search from outside (`showSearch`) is handed to the window that goes Home for it, which keeps its own search from then on (`HomeSearch`).
//
//  There is one router per process (registered with `AppDependencyManager`), and every window observes it. **One window acts on a request**: the one that already shows the project; otherwise the one the request was made in (a search result that was clicked) or, for a request from outside, the window in front. A window in the background takes nothing: the request waits for the window that comes forward. Which window's `onChange` runs first is up to SwiftUI, and going by that alone replaced the project in a window that had nothing to do with it.
//
//  **A project is open in one window.** Chosen on Home while another window shows it, it brings that window forward (`bringForward(windowShowing:otherThan:)`). Different projects can be open side by side in as many windows as there are.
//
//  **iPad has several windows too** (`UIApplicationSupportsMultipleScenes` in Info.plist; people open one with Window ▸ New Window or from the app's open windows). What is different there: windows go to the background one by one, and the system may drop one that is there and put it back later, as a new window showing Home. Tried in the simulator (iPadOS 27.3) with two windows, side by side, overlapping and with one hidden: a project chosen on Home or in the search results that the other window shows, deleting a project that the other window shows, also while that window is in the background, something shared from another app, "which model?", and the URL. After changing anything about windows, try these again; unit tests see only the bookkeeping.
//

import Foundation
import Observation
import SwiftUI

extension EnvironmentValues {
    /// The window a view is in, by the token `ContentView` made up for it. For requests that are meant for that window (`AppRouter.OpenRequest.window`).
    @Entry var routerWindow: UUID?
}

/// The search on Home. Each window has its own: two of them showing one search made typing in one change the other.
struct HomeSearch: Equatable {
    var text = ""
    var isPresented = false
}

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
        /// The window the request was made in. `nil` when it comes from outside (Spotlight, Siri, a shortcut).
        var window: UUID? = nil
    }

    /// Pending open request; cleared by the view that fulfilled it (`consumeOpenRequest`).
    var openRequest: OpenRequest?

    /// Set when a window should return to the Home screen: before a system search presents its results, or to show the project a shared file is becoming. Taken by one window (`claimHome(by:isInBackground:)`).
    var wantsHome = false

    /// Projects that are about to be removed — an import that came to nothing, a project deleted from another window or by the Delete Project intent. Every window showing one goes back to Home (`ContentView`), so no view is left holding a deleted model; reading one traps in SwiftData. Owned by `closeWindows(showing:)`.
    private(set) var closingProjects: Set<UUID> = []

    /// Which project each window is showing, by a token the window makes up (`ContentView`). Not observed: nothing draws from it.
    @ObservationIgnored private var shownProjects: [UUID: UUID] = [:]
    /// The same for Project Options: the Mac's windows, in the order they came, and the sheet over Home on iPhone and iPad. Apart from the others, because such a window has to let go of a project that is deleted and is otherwise none that shows it: it can't go to a page, and nobody who asked for the project wants to be sent there.
    @ObservationIgnored private var optionsWindows: [(window: UUID, project: UUID)] = []

    /// The open request a window has already taken on (`claim(_:by:isInBackground:)`).
    @ObservationIgnored private var claimedRequest: UUID?

    /// The window the user was in last. It stays that while another app is in front, or Settings. `nil` when that window has been closed or its scene is in the background: then any window that isn't in the background may take a request.
    @ObservationIgnored private var frontWindow: UUID?

    /// The windows that say the user is in them. One, but for a moment (`windowLeftFront`) and in full screen side by side on iPad, where both do.
    @ObservationIgnored private var activeWindows: [UUID] = []

    /// What to look for in the window that goes Home next (`takeSearchTerm`).
    @ObservationIgnored private var searchTerm: String?

    func open(project: UUID, page: Int? = nil, pageID: UUID? = nil, in window: UUID? = nil) {
        openRequest = OpenRequest(id: UUID(), projectUUID: project, pageNumber: page, pageID: pageID, window: window)
    }

    /// Shows Home with the search field presented and populated (system `searchInApp` schema).
    func showSearch(_ term: String) {
        openRequest = nil
        searchTerm = term
        wantsHome = true
    }

    /// For the window that was just told to go Home: the search it is to show there, if that is what it was for.
    func takeSearchTerm() -> String? {
        defer { searchTerm = nil }
        return searchTerm
    }

    func consumeOpenRequest() {
        openRequest = nil
    }

    /// Whether `window` is the one to switch to the request's project: `true` once per request, for the window it is meant for. Each window observes the router, and with two of them on other projects both used to switch — two editors on one page, saving over each other.
    ///
    /// `isInBackground`: the window's scene is. Such a window is refused, and asks again when it comes forward. With the user in another app every window is in the background (on iPad, and on the Mac when the app is hidden), and a request often arrives before the system has brought one of them forward; the first to ask then opened the project, or closed its own, out of sight.
    func claim(_ request: OpenRequest, by window: UUID, isInBackground: Bool) -> Bool {
        guard !isInBackground, claimedRequest != request.id, isMeant(for: window, from: request.window) else { return false }
        claimedRequest = request.id
        return true
    }

    /// Whether `window` is the one to go back to Home. The request is over when one has been told so. A window in the background is refused, as in `claim(_:by:isInBackground:)`.
    func claimHome(by window: UUID, isInBackground: Bool) -> Bool {
        guard !isInBackground, wantsHome, isMeant(for: window, from: nil) else { return false }
        wantsHome = false
        return true
    }

    private func isMeant(for window: UUID, from origin: UUID?) -> Bool {
        guard let addressee = origin ?? frontWindow else { return true }
        return addressee == window
    }

    // MARK: Windows

    /// The user is in this window now.
    func windowCameForward(_ window: UUID) {
        frontWindow = window
        activeWindows.removeAll { $0 == window }
        activeWindows.append(window)
        windowsOnScreen.removeAll { $0 == window }
        windowsOnScreen.append(window)
        placeDialogs()
    }

    /// The user isn't in this window any more: they are in another one, or in Settings, or in another app.
    ///
    /// Usually the other window has come forward by now. On iPad a window that returns from the background behind the one in front calls itself active for a moment, and the one in front, which was active all along, doesn't say so again.
    func windowLeftFront(_ window: UUID) {
        activeWindows.removeAll { $0 == window }
        if frontWindow == window, let other = activeWindows.last { windowCameForward(other) }
    }

    /// The window's scene went to the background, or the window is going away.
    func windowWentBack(_ window: UUID) {
        if frontWindow == window { frontWindow = nil }
        activeWindows.removeAll { $0 == window }
        windowsOnScreen.removeAll { $0 == window }
        placeDialogs()
    }

    // MARK: Dialogs that belong to the app

    /// The window that shows what the app has to ask or say and that no window asked for: "which model?", the warning about other devices, shared items whose import was cut off when the app last closed. All windows know of these, and each used to show them.
    ///
    /// It is the window the user is in. On the Mac it is a Project Options window while no other window is on screen: Smart Separate goes on there, and "which model?" had nobody to answer it. While a dialog is up it stays where it is, also when the user goes to another window, unless its own window is no longer on screen.
    private(set) var dialogWindow: UUID?

    /// The windows that have been in front and haven't gone to the background since, the last one in front at the end.
    @ObservationIgnored private var windowsOnScreen: [UUID] = []

    /// Whether one of those dialogs is up. Tests put their own answer here.
    @ObservationIgnored var isDialogUp: () -> Bool = {
        ProjectImportPipeline.shared.engineRequest != nil
            || SharedImportCoordinator.shared.errorMessage != nil
            || !LibraryStatus.shared.devicesToUpdate.isEmpty
    }

    /// `true` without a window: a view that isn't in one of the app's windows (a preview, a test) answers for itself.
    func showsDialogs(in window: UUID?) -> Bool {
        window == nil || window == dialogWindow
    }

    /// Whether Home in `window` may take the next import notice: in the window the user is in, or in any other while that one shows a project. (Not `showsDialogs`: a project's window shows no notices, and a Home beside it would then never show one.)
    func showsNotices(in window: UUID?) -> Bool {
        guard let window, let dialogWindow, window != dialogWindow else { return true }
        return shownProjects[dialogWindow] != nil
    }

    /// Chooses `dialogWindow` anew where it may change. Called when windows come and go, and when a dialog has been answered: the user may have gone to another window while it was up.
    func placeDialogs() {
        var candidates = windowsOnScreen
        #if os(macOS)
        if candidates.isEmpty { candidates = optionsWindows.map(\.window) }
        #endif
        if isDialogUp(), let dialogWindow, candidates.contains(dialogWindow) { return }
        // With every window in the background it stays, so that a dialog is still there when the user comes back.
        guard let window = candidates.last, window != dialogWindow else { return }
        dialogWindow = window
    }

    /// How each window is brought forward, by its token; `false` when it couldn't be (`WindowRaiser`).
    @ObservationIgnored private var raisers: [UUID: () -> Bool] = [:]

    /// `raise` is `nil` when the window is going away.
    func window(_ window: UUID, comesForwardBy raise: (() -> Bool)?) {
        raisers[window] = raise
    }

    @discardableResult
    func bringForward(_ window: UUID) -> Bool {
        raisers[window]?() ?? false
    }

    /// Brings forward the window that shows `project`, for a user who asked for it in `window`.
    /// - Returns: `false` when no other window shows it, or none could be brought forward.
    func bringForward(windowShowing project: UUID, otherThan window: UUID) -> Bool {
        shownProjects.contains { $0.value == project && $0.key != window && bringForward($0.key) }
    }

    // MARK: Closing a project that is about to be deleted

    /// A window reports the project it is showing now (`nil` = Home, or the window is going away).
    func window(_ window: UUID, isShowing project: UUID?) {
        shownProjects[window] = project
    }

    func isShowing(_ project: UUID) -> Bool {
        shownProjects.values.contains(project)
    }

    /// Project Options report whose they are (`nil` = they are going away).
    func optionsWindow(_ window: UUID, isAbout project: UUID?) {
        optionsWindows.removeAll { $0.window == window }
        if let project { optionsWindows.append((window, project)) }
        placeDialogs()
    }

    /// Whether any window has to let go of the project before it is deleted.
    private func isHeld(_ project: UUID) -> Bool {
        isShowing(project) || optionsWindows.contains { $0.project == project }
    }

    /// Sends every window showing one of `projects` back to Home and gives the views a moment to let go of the models. **Call this before deleting a project, then delete it** — returns at once when no window is showing any of them, which is the usual case.
    ///
    /// It waits for the windows to *say* they have let go (`window(_:isShowing:)`), not for a fixed time: a scene in the background, or a sheet still on its way out, can take longer than any fixed moment, and the caller deletes the project as soon as this returns.
    func closeWindows(showing projects: [UUID]) async {
        let shown = Set(projects.filter(isHeld))
        guard !shown.isEmpty else { return }
        closingProjects.formUnion(shown)

        var looks = 0
        while shown.contains(where: isHeld), looks < Self.maximumLooks {
            try? await Task.sleep(for: .milliseconds(25))
            looks += 1
        }
        // The window has switched to Home; its review view is torn down within the same update or the next.
        try? await Task.sleep(for: .milliseconds(150))
        closingProjects.subtract(shown)
    }

    /// How often `closeWindows` looks before it gives up on a window that doesn't answer (one whose scene the system has suspended): two seconds' worth.
    ///
    /// Counted in looks and not by the clock. Two seconds in which the main actor was busy with something else are two seconds in which no window could answer, and going by the clock the project was then deleted under a window still showing it.
    private static let maximumLooks = 80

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
