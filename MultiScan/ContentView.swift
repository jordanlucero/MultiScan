//
//  ContentView.swift
//  MultiScan
//
//  Created by Jordan Lucero on 5/23/25.
//

import SwiftUI
import SwiftData

struct ContentView: View {
    @Environment(AppRouter.self) private var router
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    /// Whether this is the window the user is in, on the Mac and among the windows on an iPad. (SwiftUI's documentation says it is always `true` away from the Mac. It isn't: it follows UIKit's `activeAppearance`. Side by side in full screen both windows have it.) It says nothing about the background: that is `scenePhase`.
    @Environment(\.appearsActive) private var appearsActive
    @State private var selectedDocument: Document?
    /// Every project in the store. Only watched: when one goes away without this window being asked first — deleted on another device with iCloud sync on — the window must not go on showing it (see `releaseDeletedProject`). ⚠️ Not a `@Query`: that drew the open project again with every save (ProjectLibrary.swift).
    @ProjectsInStore private var projectLibrary
    /// This window, to the router (`AppRouter.window(_:isShowing:)`).
    @State private var windowID = UUID()
    /// This window's search on Home. Kept here so that it is still there after a project was opened from its results.
    @State private var search = HomeSearch()

    /// Imports handed over by the share extension.
    private let sharedImports = SharedImportCoordinator.shared
    private let library = LibraryStatus.shared

    /// The project on screen, unless it has just been deleted.
    private var shownDocument: Document? {
        selectedDocument.flatMap { $0.isLive ? $0 : nil }
    }

    var body: some View {
        Group {
            if let document = shownDocument {
                // ReviewView adapts to the size class itself (split view vs. compact stack).
                ReviewView(document: document, onDismiss: dismissDocument)
                    // A deep link can switch straight from one project to another; new identity gives the review view fresh `@State` (navigation, controllers) for the new document.
                    .id(document.persistentModelID)
                    // ⚠️ Opacity only — no `.scale`. A scale transition lays the AppKit-hosted views (the TextKit 2 editor's scroll view) out at fractional, per-frame sizes; the text view re-fits its content size on every pass, each re-fit invalidates SwiftUI's host layout mid-layout, and when it fails to settle within one display cycle AppKit throws "more Update Constraints in Window passes than there are views in the window".
                    .transition(.opacity)
            } else {
                HomeView(search: $search, onDocumentSelected: open)
                    // The review view has this in its status bar. Above the search field, which is at the bottom on iPhone.
                    .overlay(alignment: .bottom) {
                        SaveFailureBar()
                        #if os(iOS)
                            .padding(.bottom, 64)
                        #else
                            .padding(.bottom, 16)
                        #endif
                    }
                    .transition(.opacity)
            }
        }
        .background { WindowRaiser(window: windowID, title: shownDocument?.name) }
        .background { CloudChangeFollower() }
        .environment(\.routerWindow, windowID)
        // Which window a request goes to. Before the requests themselves are looked at, and they are looked at again then: one may have been waiting for this window, or for any window to leave the background.
        .onChange(of: appearsActive && scenePhase == .active, initial: true) { _, isInFront in
            guard isInFront else {
                router.windowLeftFront(windowID)
                return
            }
            router.windowCameForward(windowID)
            handleOpenRequest(router.openRequest)
            handleHomeRequest()
        }
        // Deep links from Spotlight / App Intents / app-wide search results.
        .onChange(of: router.openRequest, initial: true) { _, request in
            handleOpenRequest(request)
        }
        // `initial`: the flag may have been set while no window existed to see it change (a share-sheet import with every Mac window closed, a search started from Siri before the first window is up). Left set, every later request for Home was "true again" — no change, nothing happened.
        .onChange(of: router.wantsHome, initial: true) {
            handleHomeRequest()
        }
        .onChange(of: projectLibrary.projects.map(\.persistentModelID)) {
            releaseDeletedProject()
        }
        .onChange(of: router.closingProjects) { _, closing in
            // No animation: the project is deleted a moment from now.
            if let uuid = selectedDocument?.uuid, closing.contains(uuid) { selectedDocument = nil }
        }
        // The router knows which projects are on screen, so a deletion can ask the windows showing one to let go of it first.
        .onChange(of: selectedDocument?.uuid, initial: true) { _, uuid in
            router.window(windowID, isShowing: uuid)
        }
        .onDisappear {
            router.window(windowID, isShowing: nil)
            router.window(windowID, comesForwardBy: nil)
            router.windowWentBack(windowID)
        }
        // Share sheet: pick up files the share extension staged. This view only exists when the store is usable, so the recovery screen never imports.
        .task {
            sharedImports.start()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { sharedImports.drain() }
            if phase == .background { router.windowWentBack(windowID) }
        }
        // The share extension opens `jservicesmultiscan://shared-import` to bring the app forward. A project bundle opened in the Finder or in Files, or received with AirDrop, comes this way too: it is imported as if it had been picked on Home.
        .onOpenURL { url in
            if url.isFileURL {
                ProjectImportPipeline.shared.importOpenedFiles([url])
            } else if url.scheme == SharedImportInbox.openAppURL.scheme {
                sharedImports.drain()
            }
        }
        // Route that URL to an existing window instead of letting WindowGroup open a new one, which it does on iPad as well.
        .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        // ⚠️ An alert here, or further out, has to be counted in `ReviewView.isShowingDialog`: on iPhone it takes the text sheet down with it. And it is shown by one window (`AppRouter.dialogWindow`).
        .alert("Error", isPresented: isShown(sharedImports.errorMessage != nil) { sharedImports.errorMessage = nil }) {
            Button("OK") { }
        } message: {
            Text(sharedImports.errorMessage ?? "")
        }
        .alert("Update MultiScan on Your Other Devices", isPresented: isShown(!library.devicesToUpdate.isEmpty) { library.dismissDevicesToUpdate() }) {
            Button("OK") { }
        } message: {
            Text("Another device that syncs with iCloud may still be running an earlier version of MultiScan. It shows pages edited here as blank, and typing there replaces their text. Close MultiScan on that device and update it before editing your projects.")
        }
        // Answered: the next one belongs to the window the user is in by then.
        .onChange(of: router.isDialogUp()) { _, isUp in
            if !isUp { router.placeDialogs() }
        }
    }

    /// Switches to the requested project. The review view consumes the request (and page number) once it is showing that project.
    private func handleOpenRequest(_ request: AppRouter.OpenRequest?) {
        guard let request else { return }
        if let current = selectedDocument, current.uuid == request.projectUUID {
            // The page is shown here, so this is where the user should be. A search result in another window seemed to do nothing. That window is asked for by name: the tap on the result is also what brings it to the front, which this window may not have been told yet.
            let isFromElsewhere = request.window != nil && request.window != windowID
            if isFromElsewhere || !appearsActive || scenePhase != .active { router.bringForward(windowID) }
            return
        }
        // A window that already shows the project takes the request (its review view goes to the page). Otherwise one window opens it, the one the request is meant for, and not all of them.
        guard !router.isShowing(request.projectUUID), router.claim(request, by: windowID, isInBackground: scenePhase == .background) else { return }
        guard let document = ProjectMaintenance.document(uuid: request.projectUUID, context: modelContext) else {
            router.consumeOpenRequest()
            return
        }
        withAnimation(.easeInOut(duration: 0.25)) {
            selectedDocument = document
        }
    }

    /// Shows a project chosen on Home. One that another window shows already is not opened a second time: that window comes forward, and this one stays on Home. Where the system can't bring it forward, the project is opened here as well; the two editors then take over what is written in the other (`PageTextController`).
    private func open(_ document: Document) {
        if let uuid = document.uuid, router.bringForward(windowShowing: uuid, otherThan: windowID) { return }
        withAnimation(.easeInOut(duration: 0.25)) {
            selectedDocument = document
        }
    }

    private func handleHomeRequest() {
        guard router.claimHome(by: windowID, isInBackground: scenePhase == .background) else { return }
        if let term = router.takeSearchTerm() { search = HomeSearch(text: term, isPresented: true) }
        dismissDocument()
    }

    /// Whether this window shows a dialog of the app's. Taken away because it belongs to another window now, it hasn't been answered.
    private func isShown(_ isUp: Bool, dismiss: @escaping () -> Void) -> Binding<Bool> {
        Binding(
            get: { isUp && router.showsDialogs(in: windowID) },
            set: { if !$0, router.showsDialogs(in: windowID) { dismiss() } }
        )
    }

    /// Goes back to Home when the project on screen is no longer in the store. Local deletions ask the window first (`AppRouter.closeWindows`); one that arrives over iCloud asks nobody, and a review view left holding the deleted project traps the next time it reads it.
    private func releaseDeletedProject() {
        guard let document = selectedDocument, !document.existsInStore else { return }
        // No animation: there is nothing left to animate away from.
        selectedDocument = nil
    }

    private func dismissDocument() {
        withAnimation(.easeInOut(duration: 0.25)) {
            selectedDocument = nil
        }
    }
}

#Preview("English") {
    ContentView()
        .modelContainer(previewContainer())
        .environment(AppRouter.shared)
        .environment(\.locale, Locale(identifier: "en"))
}

#Preview("es-419") {
    ContentView()
        .modelContainer(previewContainer())
        .environment(AppRouter.shared)
        .environment(\.locale, Locale(identifier: "es-419"))
}
