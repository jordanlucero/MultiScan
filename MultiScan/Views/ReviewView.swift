//
//  ReviewView.swift
//  MultiScan
//
//  The project review screen on every platform and size class.
//
//  One view owns the per-project session — `NavigationState`, the current page's `PageTextController`, the `SmartCleanupModel`, and every sheet/panel flag — and switches between two layouts by horizontal size class:
//  - **Regular** (macOS, iPad, wide iPhone): `NavigationSplitView` with the thumbnail sidebar, the image viewer as detail, and the text panel as an inspector.
//  - **Compact** (iPhone): `NavigationStack` around the image viewer, the text panel as a persistent bottom sheet, and a page-grid sheet in place of the sidebar.
//
//  The toolbar is declared once (`reviewToolbar`) and attached to the detail content in both layouts, and it is customizable — on the Mac in the window toolbar, on iPad in the center of the bar (see "Toolbar" below). Items whose presence depends on the size class use `.hidden(_:)`; page navigation carries `.visibilityPriority(.high)` so it outlasts the rest in a narrow window; only what genuinely differs per OS is split with `#if os`: where the tools go and which start out in the toolbar, the iOS overflow menu's own content, and the Mac inspector's section of the toolbar.
//
//  ## 2.0 sessions owned here
//  - **What is drawn on top of the page** (`overlay`, a `ReviewOverlay` — see `ReviewOverlay.swift`): a mode of the viewer rather than a sheet over it. The view dims slightly, the overlay draws on the page and takes the pointer there, and the status bar at the top says what it expects. This view owns the one that is up, hands it to `ImageViewer`, and takes it down when another page comes on screen, on Cancel / Escape, or when the overlay says it is done. **Artwork capture** is the first (`ArtworkCaptureOverlay.swift`): started from the viewer's context menu (a rectangle around that spot), the Scan menu or the toolbar's Capture Artwork tool (which also end it), or an illustration's "Recapture…". On completion the reference attachment goes into the live editor (`PageTextController.insertCapture`) when the captured page is the one in it, or into the page's stored text otherwise. On iPhone the text sheet steps aside for an overlay, as it does for a sheet.
//  - **The Line Guide** (`lineGuide`, `LineGuideOverlay.swift`) is an overlay too, but a way of looking at every page rather than something done to one, so it is kept beside `overlay`, not in it: it is on for as long as View ▸ Line Guide is (`showLineGuide`, a stored preference like the other View toggles), follows the page on screen and its editor (`followLineGuide`), is what the viewer shows whenever nothing else is up (`shownOverlay`), and leaves the iPhone's text sheet where it is — the sheet is what it follows. There the viewer is told where the sheet begins (`textSheet`), so that a line under it can be scrolled out.
//  - **Digest** (`showDigest`) — reachable from the menu bar through `FocusedValues`. **A chapter's title is typed in the page list**, not in a dialog here: Mark Chapter Start / Edit Chapter Title (toolbar, Edit menu, page menus) call `NavigationState.beginTitlingChapter`, and this view only makes sure the list is on screen — it shows the thumbnail sidebar if it was hidden, and on iPhone opens the page grid. Digest's entry points are View ▸ Read in Digest in the menu bar (macOS and iPadOS) and the toolbar's Digest tool (the menu command also opens it from Home, for the selected project): a button in the iPad's bar with low visibility priority (the first thing to fold into the overflow menu when space runs out), an item of the iPhone's overflow menu, and on the Mac an optional button that starts out in the customization palette.
//  - **A project that is still being imported** can be open here. `activity` is the import's live state (`ProjectImportPipeline.activity(for:)`); a new project opens on the **Import Status** view (`NavigationState.showsImportStatus`), which takes the viewer's place until a page is chosen. The import inserts pages and may separate scans while the project is on screen, so this view never assumes the page list is settled: it re-reads the page order whenever the activity's `structureVersion` moves, or the pages change for any other reason (`PageOrderFollower`; `NavigationState.pagesDidChange()` stays on the page that was showing), and a page that is waiting to be read has **no** text controller — one is made the moment the page has text.
//  - **Project Options** (`openProjectOptions`, ProjectOptionsView.swift): a window of its own on the Mac, a sheet of this view on iOS. Smart Separate for the whole project and the printed numbering are in there.
//  - **Separating one page by hand** (`originalScan`, `separate`): a line is drawn on its scan, and the pipeline does the rest, as it does for Smart Separate. While scans are being separated the project is as during an import (`activity`), and the pages concerned have no editor (`TakenPageFollower`).
//  - **The page operations that rewrite text behind the editor** — rejoining separated pages, reading a page again, restoring Apple Vision's text (`perform`; rejoining and restoring go through `pendingOperation` and a confirmation first). All of them are offered through one `PageActions` value (`pageActions`) handed to the sidebar, the page grid, the iOS overflow menu, and — via `FocusedValues.pageActions` — the menu bar.
//  - **Several pages at once.** The page lists can select several pages (`NavigationState.selection`, `PageSelection.swift`), and everything here that acts on "the page" acts on `NavigationState.actionPages` — the selection when there is one, else the page on screen. The operations that rewrite text take a list of pages (`PageOperation`), run through it one page after another while the spinner at the top says which pages and how far along (`OperationProgress`, with Stop), and register **one** undo action for the lot. Deleting pages and rejoining separated pages can be undone too (`NavigationState.deletePages`, `registerStructureChanges`). The export panel opens on the selected pages when asked to (`exportPages`) and can always be switched back to the whole project.
//  - **Recognize Text Again asks nothing about the text it replaces — it can be undone** (so can Restore Apple Vision Text): `perform` registers the replacement with the window's undo manager (`NavigationState.registerTextReplacement`) and gives the editor it rebuilds the same action as the start of its history (`PageTextController.historyOrigin`), so ⌘Z finds it wherever the focus is. What it *does* ask, with Settings ▸ OCR Engine ▸ Always ask which model to use on (or Option held, or once in a project from a bundle), is which model (`ProjectImportPipeline.chooseEngine`) — and closing that sheet calls it off.
//

import SwiftUI
import SwiftData
import Combine
import CoreData
import PhotosUI
import UniformTypeIdentifiers
import AppIntents

struct ReviewView: View {
    let document: Document
    var onDismiss: () -> Void

    @Environment(\.modelContext) private var modelContext
    @Environment(\.undoManager) private var undoManager
    @Environment(\.scenePhase) private var scenePhase
    @Environment(AppRouter.self) private var router
    @Environment(\.routerWindow) private var window
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #else
    @Environment(\.openWindow) private var openWindow
    /// Whether this view's window is the one in front — what decides which project the Progress window shows (`FrontProject`).
    @Environment(\.appearsActive) private var appearsActive
    #endif

    @State private var navigationState = NavigationState()

    /// Editing controller for the current page; rebuilt on every page switch (`loadTextController`). Owned here, not by the text panel, so the iPhone's overflow menu and Smart Cleanup can edit through it (with undo) whether or not the panel is on screen.
    ///
    /// ⚠️ In an object of its own and not in this view's state. A page turn sets it, right after the turn itself has updated this view, and all of it was updated once more: the split view, the page list, the toolbar. Now only what shows the editor is (the text panel; on iPhone a menu item). So nothing that runs in `body` may read `textController`.
    @State private var editing = PageTextEditing()
    private var textController: PageTextController? {
        get { editing.controller }
        nonmutating set { editing.controller = newValue }
    }

    /// Smart Cleanup analysis + edits for this project.
    @State private var cleanup: SmartCleanupModel
    /// A suggestion being applied (`applyCleanupOption`).
    @State private var cleanupTask: Task<Void, Never>?

    /// Shared import → OCR pipeline (also used by Home and the "Start New Project" intent).
    private let pipeline = ProjectImportPipeline.shared

    // Presentation state. Menu bar commands flip these through `FocusedValues`.
    #if os(iOS)
    /// The Progress tool's popover (a sheet on iPhone). Also what View ▸ Show Progress opens on iPad.
    @State private var showProgress = false
    /// Whether the Progress tool is somewhere it can present from — the bar, or the overflow menu. `false` once someone has taken it out of the iPad's bar; View ▸ Show Progress then presents over the viewer instead (`progressFallbackPresentation`).
    @State private var progressToolIsAvailable = false
    #else
    /// The Progress tool's popover on the Mac, which can be dragged off the toolbar to become the Progress window (`DetachablePopover.swift`).
    @State private var progressPopover = DetachablePopoverPresenter()
    #endif
    @State private var showExportPanel = false
    @State private var showDeletePageConfirmation = false
    @State private var showAddFromPhotos = false
    @State private var showAddFromFiles = false
    @State private var selectedPhotos: [PhotosPickerItem] = []
    /// Whether Option was held as pages were added: the user is then asked which model reads them, whatever is remembered or set.
    @State private var modelQuestionKey = ModelQuestionKey()
    /// Project bundles were picked for this project, and it hasn't been said yet what is to become of them.
    @State private var pickedBundles: PickedBundles?
    /// Where the photos being picked go (nil = append), taken from `insertion` when the picker opens.
    @State private var photosInsertion: PageInsertion?
    /// Additions of pages that have been asked for and aren't finished. See `enqueueAddition`; while there are any, the page list shows its "Adding pages…" spinner.
    @State private var pendingAdditions = 0

    // 2.0 sessions
    /// What is drawn on top of the page, if the viewer is in such a mode — capturing artwork, so far. See `ReviewOverlay.swift`.
    @State private var overlay: (any ReviewOverlay)?
    /// The Line Guide, while it is on (`showLineGuide`) and a page is on screen. Shown whenever `overlay` is not (`shownOverlay`).
    @State private var lineGuide: LineGuideSession?
    /// Where the iPhone's text sheet is, for the viewer under it. Its own object, so that the sheet being dragged re-evaluates the viewer and not this view.
    @State private var textSheet = TextSheetPlace()
    @State private var showArtworkCapture = false   // menu-bar trigger; starts (or ends) capturing artwork on the current page
    @State private var showDigest = false
    #if DEBUG
    @State private var showFootnotes = false        // View ▸ Footnotes on This Page
    #endif

    #if os(iOS)
    /// Project Options, while it is up.
    @State private var projectOptions: ProjectOptionsRequest?
    #endif
    /// A page operation waiting for the user's confirmation (rejoining, restoring Apple Vision's text).
    @State private var pendingOperation: PendingOperation?
    /// A page operation has been started and hasn't ended — from the moment it is chosen, which for Recognize Text Again can be a while before anything is read (the model question).
    @State private var isPerformingOperation = false
    /// The page whose original (whole) scan is being shown, to look at or to separate it.
    @State private var originalScan: OriginalScanRequest?
    /// Where that page is to be separated. Carried out when the sheet has gone: what there may be to say about it couldn't come up before.
    @State private var chosenCut: (page: Page, cut: ScanCut)?
    /// That sheet's zoom, which the menu bar's commands act on while it is up.
    @State private var originalScanZoom = ImageZoomController()
    /// Shown while a page operation runs: what is being done, to which pages, and how far along.
    @State private var operationProgress: OperationProgress?
    /// The running page operation, so that Stop can end it after the page it is on.
    @State private var operationTask: Task<Void, Never>?
    @State private var operationError: String?

    /// The pages the export panel may be limited to — the selection it was opened for, or the one there happened to be — and whether it opens on them or on the whole project.
    @State private var exportSelection: [PersistentIdentifier] = []
    @State private var exportStartsWithSelection = false

    /// Where the pages about to be picked go (nil = append to end). Set by the iOS insert menus.
    @State private var insertion: PageInsertion?

    /// Whether the project is still open here, for work that ends after it was closed.
    @State private var session = ReviewSession()

    /// What the page menus declared here (the iOS overflow menu) have asked for: the printed-number alert and the share sheet.
    @State private var menuRequests = PageMenuRequests()

    // Compact layout: the text panel is a persistent sheet that steps aside while another sheet is up.
    @State private var showTextSheet = true
    /// When it last came back up (`alertDelay`).
    @State private var textSheetReturned: ContinuousClock.Instant?
    @State private var showPageGrid = false

    // AppStorage-backed so the View menu toggles and the toolbar share one source of truth.
    @AppStorage(DefaultsKey.showThumbnails) private var showThumbnails = true
    @AppStorage(DefaultsKey.showTextPanel) private var showTextPanel = true
    @AppStorage(DefaultsKey.showSmartCleanup) private var showSmartCleanup = false
    @AppStorage(DefaultsKey.showLineGuide) private var showLineGuide = false

    init(document: Document, onDismiss: @escaping () -> Void) {
        self.document = document
        self.onDismiss = onDismiss
        _cleanup = State(initialValue: SmartCleanupModel(document: document))
    }

    /// A confirmation dialog or alert is up (or about to be): one of this view's, or one of the views around it (`RootView`, `ContentView`). Theirs take down whatever sheet is up here, and a text sheet raised over one takes that down in turn, unread (a small copy of these views in the simulator, iOS 27.3).
    private var isShowingDialog: Bool {
        pendingOperation != nil || operationError != nil || showDeletePageConfirmation
            || menuRequests.printedNumberPage != nil || menuRequests.isPrintedNumberRefused
            || navigationState.incompleteProjectQuestion != nil || pickedBundles != nil
            // The app's own: "which model?" and the alerts in `ContentView`.
            || (router.showsDialogs(in: window) && router.isDialogUp())
    }

    /// The import running in this project, if one is (a new project still being read, or pages being added).
    private var activity: ImportActivity? {
        pipeline.activity(for: document)
    }

    /// Pages have been asked for and aren't in the project yet (files being read, PDFs rendered, or waiting behind another import). Once they are in, they show their own spinners and the Import Status entry takes over.
    private var isAddingPages: Bool {
        pendingAdditions > 0 && activity == nil
    }

    /// Compact width selects the iPhone layout. Size classes don't exist on macOS.
    private var isCompact: Bool {
        #if os(iOS)
        horizontalSizeClass == .compact
        #else
        false
        #endif
    }

    #if os(macOS)
    private static let willTerminateNotification = NSApplication.willTerminateNotification
    #else
    private static let willTerminateNotification = UIApplication.willTerminateNotification
    #endif

    // MARK: - Body

    /// Built in steps — focused values, presentations, dialogs, lifecycle, following an import, and progress — because one modifier chain this long is more than the type checker will solve in one expression. Add a modifier to the function it belongs to.
    var body: some View {
        progressFollowing(importFollowing(lifecycle(dialogs(presentations(focusedValues(layout))))))
    }

    /// Menu bar commands (MultiScanCommands) act on the focused window through these.
    ///
    /// While a sheet or a dialog of this view is up, the commands that would put another one over it have nothing to act on, and are unavailable. The second can't come up over the first, and its flag, still set, could bring it up unasked once that has closed. Turning pages goes on.
    private func focusedValues(_ content: some View) -> some View {
        let mayPresent = !isPresentingBesidesPickers
        // (Written out in each line, the type checker gives up on the chain.)
        func available(_ isPresented: Binding<Bool>) -> Binding<Bool>? { mayPresent ? isPresented : nil }
        let availableActions = mayPresent ? pageActions : nil
        let availableSearch = mayPresent ? focusSearch : nil
        return content
            .focusedSceneValue(\.navigationState, navigationState)
            .focusedSceneValue(\.showExportPanel, available($showExportPanel))
            .focusedSceneValue(\.showAddFromPhotos, available($showAddFromPhotos))
            .focusedSceneValue(\.showAddFromFiles, available($showAddFromFiles))
            .focusedSceneValue(\.showDeletePageConfirmation, available($showDeletePageConfirmation))
            .focusedSceneValue(\.showArtworkCapture, available($showArtworkCapture))
            .focusedSceneValue(\.showDigest, available($showDigest))
            #if DEBUG
            .focusedSceneValue(\.showFootnotes, available($showFootnotes))
            #endif
            .focusedSceneValue(\.pageActions, availableActions)
            .focusedSceneValue(\.focusSearch, availableSearch)
            #if os(iOS)
            .focusedSceneValue(\.showProgress, available($showProgress))
            #endif
    }

    /// Edit ▸ Search: the field is the page list's, so the list has to be on screen, as for a chapter's title (`lifecycle`). It takes the insertion point when it is there.
    private var focusSearch: () -> Void {
        // Only what it needs, and not this view: a closure that something keeps would keep the closed project with it.
        { [weak navigationState, isCompact, showPageGrid = $showPageGrid, showThumbnails = $showThumbnails] in
            if isCompact {
                showPageGrid.wrappedValue = true
            } else {
                showThumbnails.wrappedValue = true
            }
            navigationState?.isSearchFieldRequested = true
        }
    }

    /// Sheets, dialogs, alerts, and the progress badge.
    private func presentations(_ content: some View) -> some View {
        content
            #if os(macOS)
            // The status bar, at the top of the window under its toolbar. (On iOS it is attached to the detail content instead — `detailContent` — where "the top" is under the navigation bar's buttons: up here it sat on them, on iPhone and iPad alike.)
            .overlay(alignment: .top) { statusBar }
            #endif
            .animation(.default, value: operationProgress)
            // The bar comes up at the top of the window, away from whatever VoiceOver is on. (Not its second line, which changes with every page. The end is told by `completionAnnouncement`.)
            .onChange(of: operationProgress?.title) { _, title in
                if let title { AccessibilityNotification.Announcement(title).post() }
            }
            .sheet(item: $originalScan, onDismiss: {
                restoreTextSheet()
                if let chosenCut { separate(chosenCut.page, along: chosenCut.cut) }
                chosenCut = nil
            }) { request in
                OriginalScanView(page: request.page, zoomController: originalScanZoom, onSeparate: request.isToSeparate ? { chosenCut = (request.page, $0) } : nil)
            }
            #if os(iOS)
            .sheet(item: $projectOptions, onDismiss: restoreTextSheet) { request in
                ProjectOptionsSheetView(document: document, pane: request.pane)
            }
            #endif
            .confirmationDialog(
                pendingOperation?.title ?? "",
                isPresented: Binding(get: { pendingOperation != nil }, set: { if !$0 { pendingOperation = nil } }),
                titleVisibility: .visible,
                presenting: pendingOperation
            ) { pending in
                Button(pending.confirmLabel) { perform(pending.operation) }
                Button("Cancel", role: .cancel) {}
            } message: { pending in
                Text(pending.message)
            }
            .alert("Couldn’t Finish", isPresented: Binding(get: { operationError != nil }, set: { if !$0 { operationError = nil } })) {
                Button("OK") {}
            } message: {
                Text(operationError ?? "")
            }
            .sheet(isPresented: $showExportPanel, onDismiss: {
                exportSelection = []
                exportStartsWithSelection = false
                restoreTextSheet()
            }) {
                ExportPanelView(document: document, selectedPageIDs: exportSelection, startsWithSelection: exportStartsWithSelection)
            }
            // The system picker itself, straight from the command — no sheet of our own with a "Select Photos" button in front of it.
            .photoPagesPicker(isPresented: $showAddFromPhotos, selection: $selectedPhotos)
            .onChange(of: showAddFromPhotos) { _, showing in
                guard pickerMayOpen(showing, closing: $showAddFromPhotos) else { return }
                // Where these photos go is fixed when the picker opens, so a cancelled "Insert Pages Before/After" can't decide where the next addition goes (the picker reports no cancellation of its own).
                if showing {
                    photosInsertion = takeInsertion()
                    modelQuestionKey.commandChosen()
                }
            }
            .onChange(of: showAddFromFiles) { _, showing in
                guard pickerMayOpen(showing, closing: $showAddFromFiles) else { return }
                if showing { modelQuestionKey.commandChosen() }
            }
            .onChange(of: selectedPhotos) { _, items in
                // The picker has closed; the page list's spinner takes over from here.
                guard !items.isEmpty else { return }
                selectedPhotos = []
                addPages(photos: items, insertion: photosInsertion)
                photosInsertion = nil
            }
            .modifier(DigestPresentation(isPresented: $showDigest, isCompact: isCompact, onDismiss: restoreTextSheet) {
                DigestView(document: document)
            })
            #if DEBUG
            .sheet(isPresented: $showFootnotes, onDismiss: restoreTextSheet) {
                if let page = navigationState.currentPage { FootnotesDebugView(document: document, page: page) }
            }
            #endif
            .fileImporter(
                isPresented: $showAddFromFiles,
                allowedContentTypes: ProjectImportPipeline.fileTypes,
                allowsMultipleSelection: true
            ) { result in
                handleFileImport(result)
            } onCancellation: {
                // An "Insert Pages Before/After" that was cancelled must not decide where the next addition goes.
                insertion = nil
            }
    }

    /// Confirmations and alerts for the current page, the share sheet, and the "which model?" question. Every one of them must also be counted in `isShowingDialog` (the iPhone text sheet steps aside for them).
    private func dialogs(_ content: some View) -> some View {
        content
            // Edit ▸ Delete Page… and the toolbar's Delete tool: the page on screen, or the selected pages.
            .modifier(DeleteActionPagesDialog(isPresented: $showDeletePageConfirmation, navigationState: navigationState))
            .printedPageNumberEditor(menuRequests)
            .exportShareSheet(item: Bindable(menuRequests).shareItem)
            .modifier(BundleQuestion(picked: $pickedBundles, projectName: document.isLive ? document.name : "", addToProject: addToProject, addAsNewProjects: addAsNewProjects))
            // "Which model?" for pages added here. The page grid asks for itself while it is up, and so does the question after it. (The grid is only there in the compact layout.) So does Project Options.
            .engineChoicePrompt(isActive: !(isCompact && showPageGrid) && !isShowingProjectOptions)
            // Before the pages of a project that hasn't arrived completely are changed.
            .incompleteProjectQuestion(for: navigationState, isActive: !(isCompact && showPageGrid))
    }

    /// Session start/stop, the compact text sheet's choreography, and save protection.
    private func lifecycle(_ content: some View) -> some View {
        content
            .onChange(of: navigationState.chapterBeingTitled) { _, chapter in
                // A chapter's title is typed in the page list, so the list has to be on screen: the thumbnail sidebar, or on iPhone the page grid (for which the text sheet steps aside, as for any sheet).
                guard chapter != nil else { return }
                if isCompact {
                    showPageGrid = true
                } else if !showThumbnails {
                    showThumbnails = true
                }
            }
            .onChange(of: showArtworkCapture) { _, requested in
                // Menu bar / keyboard.
                guard requested else { return }
                showArtworkCapture = false
                toggleCapture()
            }
            .onChange(of: showLineGuide) {
                // View ▸ Line Guide, the toolbar's tool — in this window or another.
                followLineGuide()
            }
            .onAppear(perform: start)
            .onDisappear {
                session.isClosed = true
                overlay = nil
                lineGuide?.end()
                lineGuide = nil
                // Save any pending edits when the project closes
                textController?.detach()
                // The window's undo manager outlives this view and only holds its targets unowned: "Undo Move Page Up" chosen from Home would otherwise reach a navigation state that is gone.
                navigationState.forgetUndo()
                stopFollowingTextReplacements()
                operationTask?.cancel()
                cleanupTask?.cancel()
            }
            .onChange(of: navigationState.currentPage) { previous, page in
                // An overlay is about one page: it goes when another comes on screen.
                if let overlay, overlay.page !== page { endOverlay() }
                loadTextController(for: page)
                // With no page before it, the project has just been opened, which has an announcement of its own, or the page was picked while Import Status was up. (⚠️ Nothing may be read from `previous`: it may just have been deleted.)
                if previous != nil, let page { announce(page) }
            }

            .onChange(of: showSmartCleanup) {
                scheduleCleanupAnalysis()
            }
            .onChange(of: router.openRequest) {
                // Deep link (Spotlight page result, Open Page intent, search hit)
                router.fulfillOpenRequest(for: document, navigationState: navigationState)
            }
            .onChange(of: undoManager) { _, newValue in
                // What was registered with the old manager stays behind in it.
                navigationState.forgetUndo()
                navigationState.undoManager = newValue
            }
            .onChange(of: showExportPanel) { _, showing in
                // The menu command saves too, but only knows the editor while the text panel has the focus. The panel reads the pages once, when it appears: what was typed in the last second would be missing from the file, with nothing to show for it.
                if showing { textController?.saveNow() }
                // Opened from the menu bar, which only flips the flag: with pages selected, the panel offers them too.
                if showing, !exportStartsWithSelection, exportSelection.isEmpty {
                    exportSelection = navigationState.selectedPages.map(\.persistentModelID)
                }
            }
            .onChange(of: showThumbnails) { _, showing in
                // The selection is the page list's: hidden with it, it ends.
                if !showing { navigationState.selection.end() }
            }
            .onChange(of: showDigest) { _, showing in
                if showing { textController?.saveNow() }
            }
            #if DEBUG
            .onChange(of: showFootnotes) { _, showing in
                if showing { textController?.saveNow() }
            }
            #endif
            // iPhone: the persistent text sheet holds this view's one presentation slot, so another sheet, a dialog or an alert declared here cannot appear while it is up (verified in the simulator — the confirmation simply never showed). And it covers the lower part of the page, which an overlay is drawn on. It steps aside for all of them, here, and comes back when nothing is left that needs its place (`restoreTextSheet`): after a sheet that is once the sheet has gone, in its `onDismiss`; what has none follows.
            .onChange(of: isTextSheetAway) { _, isAway in
                if isAway { showTextSheet = false }
            }
            .onChange(of: isShowingDialog) { _, showing in
                #if os(iOS)
                // An alert takes a picker down like any sheet, but the file picker's flag stays set, and the text sheet would stay away for it (in the simulator, iOS 27.3).
                if showing {
                    showAddFromPhotos = false
                    showAddFromFiles = false
                    // Nor does it count as cancelled: the place the file picker was opened for would be where the next addition goes.
                    insertion = nil
                }
                #endif
                if !showing { restoreTextSheet() }
            }
            .onChange(of: overlay == nil) { _, isNil in
                if isNil { restoreTextSheet() }
            }
            #if os(iOS)
            .onChange(of: showProgress) { _, showing in
                if !showing { restoreTextSheet() }
            }
            #endif
            .onChange(of: isCompact) { _, isCompact in
                // The layout was swapped for the other size class. This view stays, and neither `onAppear` nor `onDisappear` runs. The page grid goes with the compact layout without being dismissed: its flag would bring it back later, and keep "which model?" away until then.
                if !isCompact { showPageGrid = false }
                restoreTextSheet()
                // Only the compact layout always shows the suggestions.
                scheduleCleanupAnalysis()
            }
            // Save protection beyond the controller's debounce: backgrounding (iOS apps are rarely quit explicitly) and termination (catches a quit mid-debounce).
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { saveNow() }
            }
            #if os(macOS)
            // Before the app quits, while the user can still be told that it didn't work (`QuitGuard`).
            .onReceive(NotificationCenter.default.publisher(for: QuitGuard.saveEverything)) { _ in
                saveNow()
            }
            #endif
            .onReceive(NotificationCenter.default.publisher(for: Self.willTerminateNotification)) { _ in
                saveNow()
            }
    }

    /// Keeping up with an import that is changing the project while it is on screen.
    private func importFollowing(_ content: some View) -> some View {
        content
            .modifier(PageOrderFollower(document: document, navigationState: navigationState))
            .onChange(of: navigationState.currentPage?.recognitionState) { _, _ in
                // The page on screen was just read: it gets its editor. (A waiting page has none — see `makeTextController`.)
                if textController == nil { loadTextController(for: navigationState.currentPage) }
            }
            .onChange(of: activity?.structureVersion) { _, _ in
                // The import put pages into the project or separated a scan: page numbers may have moved under the one on screen.
                navigationState.pagesDidChange()
            }
            .onChange(of: activity?.separatedPageIDs ?? []) { before, separated in
                // They can't be put together again with an undo, and what would write to one of them as the whole page it was has to go.
                for id in separated where !before.contains(id) { navigationState.forgetUndo(aboutSeparatedPage: id) }
            }
            .modifier(TakenPageFollower(navigationState: navigationState, activity: activity) {
                // Taken: what was typed is saved, and the editor goes. Let go of, or read: it gets one again.
                reloadTextController()
            })
            .onChange(of: navigationState.pageOrderVersion) {
                // Smart Cleanup's suggestions name pages by number ("remove from pages 10–25"). A reorder, a deletion, or an insertion that leaves the page on screen where it is doesn't come through `loadTextController`, and applying a suggestion made for the old numbering would edit whichever pages hold those numbers now. Dropped and worked out again.
                cleanup.forgetAnalysis()
                scheduleCleanupAnalysis()
                // The page whose original scan is open may be the one that went. (Not `isLive`: that stays true for a page deleted on another device.)
                if let originalScan, !originalScan.page.existsInStore { self.originalScan = nil }
            }
            .onChange(of: activity == nil) { _, isFinished in
                guard isFinished else { return }
                // Nothing left to report: Import Status gives way to the page it was standing in for.
                navigationState.hideImportStatus()
                navigationState.pagesDidChange()
                scheduleCleanupAnalysis()
            }
    }

    /// Progress outside the toolbar. On the Mac: telling the Progress window which project is in front, and turning a dragged-off popover into that window. On iOS: somewhere for View ▸ Show Progress to present when the Progress tool has been taken out of the bar.
    private func progressFollowing(_ content: some View) -> some View {
        #if os(macOS)
        content
            .onChange(of: appearsActive, initial: true) { _, isActive in
                // `initial`: also what puts this view on the list when it comes on screen, in front or not.
                FrontProject.shared.begin(navigationState, isActive: isActive)
            }
            .onAppear { [progressPopover] in
                // `weak`: the popover holds this closure, and would hold itself through it.
                progressPopover.onDetach = { [weak progressPopover, openWindow] contentFrame in
                    guard let progressPopover else { return }
                    ProgressWindow.takeOver(from: progressPopover, contentFrame: contentFrame, openWindow: openWindow)
                }
            }
            .onDisappear {
                FrontProject.shared.end(navigationState)
                progressPopover.close()
            }
        #else
        content
            .popover(isPresented: progressFallbackPresentation, attachmentAnchor: .point(.top), arrowEdge: .top) {
                progressPopover
            }
        #endif
    }

    // MARK: - Layouts

    @ViewBuilder
    private var layout: some View {
        #if os(iOS)
        if isCompact {
            compactLayout
        } else {
            regularLayout
        }
        #else
        regularLayout
        #endif
    }

    /// The split view's column visibility, derived from `showThumbnails` so the setting persists without a second copy of the state. (On the Mac the sidebar's animation is attached to that value — see `regularLayout`.) By key path: a binding made of two closures is a new one each time, and the split view was updated with every update of this view.
    private var columnVisibility: Binding<NavigationSplitViewVisibility> {
        $showThumbnails.columnVisibility
    }

    private var regularLayout: some View {
        NavigationSplitView(columnVisibility: columnVisibility) {
            ThumbnailSidebar(document: document, navigationState: navigationState, isAddingPages: isAddingPages, actions: pageActions)
                .navigationSplitViewColumnWidth(min: 150, ideal: 200, max: 400)
        } detail: {
            detailContent
        }
        #if os(macOS)
        // ⚠️ What makes the Mac's sidebar slide in and out. `@AppStorage` drops the transaction a change is made in, so on its own the column snapped open and shut — from View ▸ Show Thumbnails, which only writes the default, and from the toolbar's own sidebar button too, whose animation is lost on the way through the binding (measured on macOS 27). iPadOS animates by itself, and so does the inspector, which is why this is on the split view and not around it.
        .animation(.default, value: showThumbnails)
        #endif
        .inspector(isPresented: $showTextPanel) {
            textPanel(hideBottomPanels: false)
                .inspectorColumnWidth(min: 250, ideal: 350, max: 500)
                #if os(macOS)
                // Native, and it stays: this second part of the toolbar is what makes the panel a full-height column. It is also what brings out the bug that the workaround is for; a toolbar declared in one place only isn't scrambled. (This comment goes with 1 of 4.)
                .toolbar(id: ReviewToolbarID.toolbar) { textPanelToolbar }
                #endif
        }
        #if os(macOS)
        // TOOLBAR ARRANGEMENT 1 of 4 (workaround, consider removing: see ToolbarArrangement.swift). Tells the arrangement what is in the window's toolbar, so that `reviewToolbar` can be declared in that order, and hands the toolbar its buttons.
        // ⚠️ Outside the inspector: the tools over the text panel need their buttons too.
        // NATIVE: nothing. These lines just go; SwiftUI follows the toolbar by itself, and the buttons are written into the toolbar.
        .arrangedToolbar(ReviewToolbarID.arrangement, button: toolButton)
        #endif
    }

    /// The status bar: a page operation's progress, and under it what the overlay on the page expects next.
    private var statusBar: some View {
        VStack(spacing: 8) {
            SaveFailureBar()
            if let operationProgress {
                ReviewStatusBar(status: operationProgress.status) { operationTask?.cancel() }
                    .transition(.opacity)
            }
            if let shownOverlay {
                OverlayStatusBar(overlay: shownOverlay) { cancelOverlay() }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        // With the padding above it.
                        (overlay as? ArtworkCaptureSession)?.statusBarHeight = height + 12
                    }
                    .transition(.opacity)
            }
        }
        .padding(.top, 12)
    }

    /// What the viewer has on top of the page: the overlay that is up, or else the Line Guide while it is on.
    private var shownOverlay: (any ReviewOverlay)? {
        if let overlay { return overlay }
        return lineGuide
    }

    #if os(iOS)
    private var compactLayout: some View {
        NavigationStack {
            detailContent
                .sheet(isPresented: $showTextSheet) {
                    textPanel(hideBottomPanels: true)
                        // Where the sheet's top edge is in the window, for the viewer under it (the Line Guide scrolls a line out from under the sheet).
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { textSheet.top = $0 }
                        .onDisappear { textSheet.top = nil }
                        .presentationDetents([.height(120), .fraction(0.3), .medium, .large])
                        .presentationDragIndicator(.visible)
                        .presentationBackgroundInteraction(.enabled(upThrough: .large))
                        .interactiveDismissDisabled()
                }
                .sheet(isPresented: $showPageGrid, onDismiss: restoreTextSheet) {
                    SlideGridView(
                        document: document,
                        navigationState: navigationState,
                        isAddingPages: isAddingPages,
                        onAddPhotos: { insertion, items in
                            addPages(photos: items, insertion: insertion)
                        },
                        onAddFiles: { insertion, urls in
                            addFiles(urls, insertion: insertion)
                        },
                        onAddFailed: { error in
                            Task { await showAdditionError(error.localizedDescription, session: session, projectName: document.name) }
                        },
                        actions: pageActions
                    )
                }
        }
    }
    #endif

    /// The image viewer — or, while "Import Status" is selected, the status view in its place — with the title, toolbar, and rotors: the detail column of the split view and the root of the compact stack.
    @ViewBuilder
    private var detailContent: some View {
        let viewer = Group {
            if navigationState.showsImportStatus, let activity {
                ImportStatusView(activity: activity)
            } else {
                ImageViewer(navigationState: navigationState, overlay: shownOverlay, onCaptureArtwork: { point in
                    if let page = navigationState.currentPage { beginCapture(on: page, at: point) }
                }, textSheet: isCompact && lineGuide != nil ? textSheet : nil, zoomCommandTarget: originalScan == nil ? nil : originalScanZoom, onMissingPicture: {
                    // There is nothing to draw on, and the overlay's status bar would say "Looking for artwork…" for good.
                    cancelOverlay()
                    operationError = PageSeparationError.imageUnavailable.localizedDescription
                })
            }
        }
            // Onscreen awareness: lets Siri/Apple Intelligence refer to "this page".
            .appEntityIdentifier(currentPageEntityIdentifier)
            .toolbarRole(.editor)
            .toolbar(id: ReviewToolbarID.toolbar) { reviewToolbar }
            .modifier(PageRotors(document: document, navigationState: navigationState))

        #if os(iOS)
        // No title on iPhone or iPad: the bar is toolbar items only, and the image gets the space.
        viewer
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            // The status bar, over the viewer and under the navigation bar's buttons.
            .overlay(alignment: .top) { statusBar }
        #else
        viewer
            .navigationTitle(navigationTitle)
            .modifier(PageCountSubtitle(document: document, navigationState: navigationState))
        #endif
    }

    /// Tells VoiceOver which page has come on screen: the picture and the text are replaced where they are, under controls that are called the same on every page.
    ///
    /// **The one announcement for it**, whichever way the page was turned — a button, a command, the editor's actions, a rotor, a page marked as reviewed or deleted. A second one would cut this one off. It has the default priority, so that the next page cuts it off when pages are turned quickly.
    private func announce(_ page: Page) {
        guard page.existsInStore else { return }
        let label = navigationState.displayLabel(of: page)
        // As the text panel's header has it: an import may not know the page's number yet.
        let name = ImportActivity.name(of: page, otherwise: label, in: activity)?.full ?? label.importOrder
        let state = page.spokenState(hasDraftCaptures: false, reading: ImportActivity.status(of: page, in: activity))
        AccessibilityNotification.Announcement([name, state].formatted(.list(type: .and, width: .narrow))).post()
    }

    private func textPanel(hideBottomPanels: Bool) -> some View {
        RichTextSidebar(
            document: document,
            navigationState: navigationState,
            editing: editing,
            cleanup: cleanup,
            hideBottomPanels: hideBottomPanels,
            activity: activity,
            onApplyCleanup: applyCleanupOption,
            // A page that was never read: the same reading, with no text to replace (and so nothing to undo).
            onRecognize: { page in perform(.recognizeAgain([page])) }
        )
    }

    #if os(iOS)
    private var progressPopover: some View {
        ProgressPopover(
            donePageCount: navigationState.donePageCount,
            totalPageCount: navigationState.totalPageCount
        )
    }

    /// `showProgress`, for the viewer — in force only while the Progress tool isn't there to present it.
    private var progressFallbackPresentation: Binding<Bool> {
        Binding(
            get: { showProgress && !progressToolIsAvailable },
            set: { showProgress = $0 }
        )
    }
    #endif

    private var currentPageEntityIdentifier: EntityIdentifier? {
        navigationState.currentPage?.uuid.map { EntityIdentifier(for: PageEntity.self, identifier: $0) }
    }

    private var navigationTitle: String {
        let name = document.name
        if name.count > 30 {
            return String(name.prefix(30)) + "…"
        }
        return name
    }

    // MARK: - Toolbar

    // The toolbar is customizable (`toolbar(id:)`), and its controls are the same on every platform and in every size class. What it holds comes in three kinds:
    // - **Fixed items**: Back everywhere; on iOS also Previous / Next and the page grid, because iPadOS only lets people customize secondary actions.
    // - **Tools** (`toolPlacement`, `reviewTool`): the buttons a person may add, remove and rearrange — on the Mac in the window toolbar (View ▸ Customize Toolbar…, or Control-click the toolbar), on iPad in the center of the bar (View ▸ Customize Toolbar… in the menu bar). Some start out in the toolbar, the rest in the customization palette. On iOS the bar's overflow menu lists the tools that start out in the palette, and any other tool the bar has no room for; on iPhone, whose bar has no place for secondary actions at all, it lists every tool.
    // - **The overflow menu's own content** (iOS only, `ToolbarOverflowMenu`): what is never a button — the page's submenus, Smart Cleanup on iPhone, the project commands, the page's statistics.
    // The overflow menu must not list a command twice. So an action is a tool *or* overflow content, not both — and where it is both (rotation: a tool, and part of the Image submenu), the tool is not always available (`isInOverflowContent`).
    //
    // On the Mac the text panel's toggle is declared by the inspector itself, in the inspector's own section of the same toolbar (`textPanelToolbar`).
    // ⚠️ WORKAROUND, for now: the Mac's tools are declared in the order the person has them in, because SwiftUI scrambles any other. It is off without its launch argument. ToolbarArrangement.swift says why, how to tell whether it is still needed, and how to remove it. The places it has here are marked "TOOLBAR ARRANGEMENT", 1 to 4. (This paragraph goes with it.)
    // ⚠️ Every item needs an identifier. A single item without one — anywhere in the window — turns customization off for the whole toolbar.

    /// `.navigation` is swallowed by the sidebar toggle in an iPadOS split-view detail column (the long-standing missing Back button on iPad and wide iPhones); the explicit leading placement sits beside the toggle instead.
    private var backButtonPlacement: ToolbarItemPlacement {
        #if os(iOS)
        .topBarLeading
        #else
        .navigation
        #endif
    }

    /// Where the tools go. On the Mac they are the window toolbar's actions, as they always were. On iOS they are secondary actions — the only placement iPadOS lets people customize: the center of the bar on iPad (the editor role makes room for them), the overflow menu on iPhone.
    private var toolPlacement: ToolbarItemPlacement {
        #if os(iOS)
        .secondaryAction
        #else
        .primaryAction
        #endif
    }

    /// The only way back to the projects: it can't be taken out or moved.
    @ToolbarContentBuilder
    private var backItem: some CustomizableToolbarContent {
        ToolbarItem(id: ReviewToolbarID.back, placement: backButtonPlacement) {
            Button(action: onDismiss) {
                Label("Back", systemImage: "chevron.left")
            }
            .accessibilityLabel("Back to Projects")
            .help("Back to Projects")
        }
        .customizationBehavior(.disabled)
        .visibilityPriority(.high)
    }

    #if os(macOS)
    // TOOLBAR ARRANGEMENT 2 of 4 (workaround, consider removing: see ToolbarArrangement.swift). The Mac's `reviewToolbar`, `ArrangedTools` and `toolButton`, from here to `#else`.
    //
    // The tools are declared in the order the person has them in (`ReviewToolbarID.arrangement`), which is only known at runtime. That is why they come out of a `ForEach` and are looked up by identifier, and it is the only reason for `ArrangedTools` and `toolButton`.
    //
    // NATIVE: a fixed order, written down tool by tool. SwiftUI keeps track of what a person changes. To go back, put this in place of everything from here to `#else`, which is iOS's own declaration and stays:
    //
    //     /// Put together from groups because `@ToolbarContentBuilder` takes at most ten items per block.
    //     @ToolbarContentBuilder
    //     private var reviewToolbar: some CustomizableToolbarContent {
    //         backItem
    //         standardTools
    //         optionalTools
    //     }
    //
    //     /// In the toolbar until someone takes them out: page order beside Previous / Next, then review status and progress as a group of their own.
    //     @ToolbarContentBuilder
    //     private var standardTools: some CustomizableToolbarContent {
    //         // Page navigation outlasts everything else when the window narrows. (The [ and ] shortcuts live on the View menu commands.)
    //         ToolbarItem(id: ReviewToolbarID.previousPage, placement: toolPlacement) { previousPageButton }
    //             .visibilityPriority(.high)
    //         ToolbarItem(id: ReviewToolbarID.nextPage, placement: toolPlacement) { nextPageButton }
    //             .visibilityPriority(.high)
    //         ToolbarItem(id: ReviewToolbarID.pageOrder, placement: toolPlacement) { pageOrderButton }
    //             .reviewTool()
    //
    //         ToolbarSpacer(.fixed, placement: toolPlacement)
    //
    //         ToolbarItem(id: ReviewToolbarID.reviewStatus, placement: toolPlacement) { reviewStatusButton }
    //             .reviewTool()
    //         ToolbarItem(id: ReviewToolbarID.progress, placement: toolPlacement) { progressButton }
    //             .reviewTool()
    //     }
    //
    //     /// In the customization palette from the start.
    //     @ToolbarContentBuilder
    //     private var optionalTools: some CustomizableToolbarContent {
    //         ToolbarItem(id: ReviewToolbarID.digest, placement: toolPlacement) { digestButton }
    //             .reviewTool(showsByDefault: false)
    //         ToolbarItem(id: ReviewToolbarID.export, placement: toolPlacement) { exportButton }
    //             .reviewTool(showsByDefault: false)
    //         ToolbarItem(id: ReviewToolbarID.addPages, placement: toolPlacement) { addPagesMenu }
    //             .reviewTool(showsByDefault: false)
    //         ToolbarItem(id: ReviewToolbarID.rotateCounterclockwise, placement: toolPlacement) { rotateCounterclockwiseButton }
    //             .reviewTool(showsByDefault: false)
    //         ToolbarItem(id: ReviewToolbarID.rotateClockwise, placement: toolPlacement) { rotateClockwiseButton }
    //             .reviewTool(showsByDefault: false)
    //         ToolbarItem(id: ReviewToolbarID.captureArtwork, placement: toolPlacement) { captureArtworkButton }
    //             .reviewTool(showsByDefault: false)
    //         ToolbarItem(id: ReviewToolbarID.lineGuide, placement: toolPlacement) { lineGuideToggle }
    //             .reviewTool(showsByDefault: false)
    //         ToolbarItem(id: ReviewToolbarID.chapter, placement: toolPlacement) { chapterButton }
    //             .reviewTool(showsByDefault: false)
    //         ToolbarItem(id: ReviewToolbarID.deletePage, placement: toolPlacement) { deletePageButton }
    //             .reviewTool(showsByDefault: false)
    //     }
    //
    // ⚠️ A tool that is added while the workaround is in belongs in that code too, or it is gone from the Mac's toolbar afterwards.

    /// Back, then the tools in the order the person has them in, up to the text panel's divider. Those over the panel are in `textPanelToolbar`. The tools that aren't in the toolbar are declared last, as hidden, for the customization palette.
    @ToolbarContentBuilder
    private var reviewToolbar: some CustomizableToolbarContent {
        backItem
        ArrangedTools(slots: ReviewToolbarID.arrangement.window)
        ArrangedTools(slots: ReviewToolbarID.arrangement.palette, isInToolbar: false)
    }

    /// The tools for some places in the toolbar, one after the other. Out of the toolbar, a tool is in the customization palette. (Goes with the workaround.)
    ///
    /// ⚠️ A type of its own, with nothing in it but the places. Written straight into `reviewToolbar`, SwiftUI would put the whole toolbar together again each time this view is updated: see `ArrangedTool`, which also says why the button isn't made here.
    private struct ArrangedTools: CustomizableToolbarContent {
        let slots: [ToolbarArrangement.Slot]
        var isInToolbar = true

        var body: some CustomizableToolbarContent {
            ForEach(slots) { slot in
                if slot.item == ToolbarArrangement.space {
                    ToolbarSpacer(.fixed, placement: .primaryAction)
                } else if slot.item == ToolbarArrangement.flexibleSpace {
                    ToolbarSpacer(.flexible, placement: .primaryAction)
                } else {
                    ToolbarItem(id: slot.item, placement: .primaryAction) { ArrangedTool(item: slot.item) }
                        .reviewTool(showsByDefault: isInToolbar)
                        // Page navigation outlasts everything else when the window narrows.
                        .visibilityPriority(slot.item == ReviewToolbarID.previousPage || slot.item == ReviewToolbarID.nextPage ? .high : .automatic)
                }
            }
        }
    }

    /// The button that belongs to an identifier. `arrangedToolbar` makes them all and hands them to the toolbar. (Goes with the workaround. The buttons themselves stay: the native code and iOS use them by name.)
    @ViewBuilder
    private func toolButton(_ item: String) -> some View {
        switch item {
        case ReviewToolbarID.previousPage: previousPageButton
        case ReviewToolbarID.nextPage: nextPageButton
        case ReviewToolbarID.pageOrder: pageOrderButton
        case ReviewToolbarID.reviewStatus: reviewStatusButton
        case ReviewToolbarID.progress: progressButton
        case ReviewToolbarID.digest: digestButton
        case ReviewToolbarID.export: exportButton
        case ReviewToolbarID.addPages: addPagesMenu
        case ReviewToolbarID.rotateCounterclockwise: rotateCounterclockwiseButton
        case ReviewToolbarID.rotateClockwise: rotateClockwiseButton
        case ReviewToolbarID.captureArtwork: captureArtworkButton
        case ReviewToolbarID.lineGuide: lineGuideToggle
        case ReviewToolbarID.chapter: chapterButton
        case ReviewToolbarID.deletePage: deletePageButton
        default:
            // Every one of `ReviewToolbarID.arrangement`'s tools needs a case here.
            let _ = assertionFailure("There is no button for the tool “\(item)”.")
            EmptyView()
        }
    }
    #else
    /// Put together from groups partly because `@ToolbarContentBuilder` takes at most ten items per block.
    @ToolbarContentBuilder
    private var reviewToolbar: some CustomizableToolbarContent {
        navigationToolbarItems
        standardTools
        optionalTools
        ToolbarOverflowMenu { overflowMenuContent }
    }

    /// Back and page navigation. They outlast everything else when the window narrows. (The [ and ] shortcuts live on the View menu commands.)
    @ToolbarContentBuilder
    private var navigationToolbarItems: some CustomizableToolbarContent {
        backItem

        ToolbarItem(id: ReviewToolbarID.previousPage, placement: .primaryAction) { previousPageButton }
            .visibilityPriority(.high)

        ToolbarItem(id: ReviewToolbarID.nextPage, placement: .primaryAction) { nextPageButton }
            .visibilityPriority(.high)

        // Compact width has no thumbnail sidebar; the page grid sheet stands in for it.
        ToolbarItem(id: ReviewToolbarID.pageGrid, placement: .primaryAction) {
            PageGridButton(navigationState: navigationState) { showPageGrid = true }
        }
        .hidden(!isCompact)
    }

    /// The tools that are in the toolbar until someone takes them out: review status, page order, progress, Digest and the text panel's toggle.
    @ToolbarContentBuilder
    private var standardTools: some CustomizableToolbarContent {
        ToolbarItem(id: ReviewToolbarID.reviewStatus, placement: toolPlacement) { reviewStatusButton }
            .reviewTool(isCompact: isCompact)

        ToolbarItem(id: ReviewToolbarID.pageOrder, placement: toolPlacement) { pageOrderButton }
            .reviewTool(isCompact: isCompact)

        ToolbarItem(id: ReviewToolbarID.progress, placement: toolPlacement) { progressButton }
            .reviewTool(isCompact: isCompact)

        // Low priority: the first to give its place up when the bar runs out of room.
        ToolbarItem(id: ReviewToolbarID.digest, placement: toolPlacement) { digestButton }
            .reviewTool(isCompact: isCompact)
            .visibilityPriority(.low)

        // Only where there is an inspector to show and hide. (On the Mac the inspector declares its own toggle.)
        ToolbarItem(id: ReviewToolbarID.textPanel, placement: toolPlacement) { textPanelToggle }
            .reviewTool()
            .hidden(isCompact)
    }

    /// The tools that start out in the customization palette. They are in the overflow menu as well, whether or not someone has put them in the bar — except the two rotation tools, which the menu's Image submenu already covers.
    @ToolbarContentBuilder
    private var optionalTools: some CustomizableToolbarContent {
        ToolbarItem(id: ReviewToolbarID.export, placement: toolPlacement) { exportButton }
            .reviewTool(showsByDefault: false)

        // iPhone adds pages from the page grid, rotates from the Image submenu and deletes from the grid's page menu: Add Pages, the two rotations and Delete Page would only make its overflow menu longer.
        ToolbarItem(id: ReviewToolbarID.addPages, placement: toolPlacement) { addPagesMenu }
            .reviewTool(showsByDefault: false)
            .hidden(isCompact)

        // The overflow menu already has rotation, under Image: these two are buttons only, never menu items of their own.
        ToolbarItem(id: ReviewToolbarID.rotateCounterclockwise, placement: toolPlacement) { rotateCounterclockwiseButton }
            .reviewTool(showsByDefault: false, isInOverflowContent: true)
            .hidden(isCompact)

        ToolbarItem(id: ReviewToolbarID.rotateClockwise, placement: toolPlacement) { rotateClockwiseButton }
            .reviewTool(showsByDefault: false, isInOverflowContent: true)
            .hidden(isCompact)

        ToolbarItem(id: ReviewToolbarID.captureArtwork, placement: toolPlacement) { captureArtworkButton }
            .reviewTool(showsByDefault: false)

        ToolbarItem(id: ReviewToolbarID.lineGuide, placement: toolPlacement) { lineGuideToggle }
            .reviewTool(showsByDefault: false)

        ToolbarItem(id: ReviewToolbarID.chapter, placement: toolPlacement) { chapterButton }
            .reviewTool(showsByDefault: false)

        ToolbarItem(id: ReviewToolbarID.deletePage, placement: toolPlacement) { deletePageButton }
            .reviewTool(showsByDefault: false)
            .hidden(isCompact)
    }
    #endif

    // MARK: Toolbar buttons

    private var previousPageButton: some View {
        PreviousPageButton(navigationState: navigationState)
    }

    private var nextPageButton: some View {
        NextPageButton(navigationState: navigationState)
    }

    private var pageOrderButton: some View {
        PageOrderButton(navigationState: navigationState)
            .accessibilityLabel("Page Order")
            .accessibilityValue(navigationState.isRandomized ? "Shuffled" : "Sequential")
            .help(navigationState.isRandomized ? "Switch to Sequential Order" : "Switch to Shuffled Order")
    }

    private var reviewStatusButton: some View {
        ActionPagesReviewButton(navigationState: navigationState)
    }

    /// The popover hangs from the button itself, so it follows the button wherever customization puts it.
    ///
    /// On the Mac the popover can be dragged off the toolbar: it becomes the Progress window, where it is let go. SwiftUI's own `popover` can't be detached, so there it is shown by `progressPopover` (an `NSPopover`), hanging from an anchor view behind the button. Where the button has no place on screen to hang it from — the window is too narrow and the tool is in the toolbar's » menu — the Progress window opens instead.
    private var progressButton: some View {
        #if os(macOS)
        Button {
            let navigationState = navigationState
            if !progressPopover.toggle(content: { ProjectProgressPopover(navigationState: navigationState) }) {
                openWindow(id: ProgressWindow.id)
            }
        } label: {
            Label("View Progress", systemImage: "flag.pattern.checkered")
        }
        .background(DetachablePopoverAnchor(presenter: progressPopover))
        .modifier(ReviewedCountValue(navigationState: navigationState))
        .help("View Progress")
        #else
        Button { showProgress.toggle() } label: {
            Label("View Progress", systemImage: "flag.pattern.checkered")
        }
        .popover(isPresented: Binding(get: { showProgress && progressToolIsAvailable }, set: { showProgress = $0 }), arrowEdge: .bottom) {
            progressPopover
        }
        .onAppear { progressToolIsAvailable = true }
        .onDisappear { progressToolIsAvailable = false }
        .modifier(ReviewedCountValue(navigationState: navigationState))
        .help("View Progress")
        #endif
    }

    private var digestButton: some View {
        Button { showDigest = true } label: {
            Label("Read in Digest", systemImage: "book.pages")
        }
        .help("Read the whole project as one continuous text")
    }

    /// Shows or hides the text panel. On the Mac this is the inspector's own toolbar item; on iPad it is one of the tools.
    private var textPanelToggle: some View {
        Button { showTextPanel.toggle() } label: {
            Label(showTextPanel ? "Hide Text Panel" : "Show Text Panel", systemImage: "sidebar.right")
        }
        .accessibilityLabel("Text Panel")
        .accessibilityValue(showTextPanel ? "Showing" : "Hidden")
        .help(showTextPanel ? "Hide Text Panel" : "Show Text Panel")
        .keyboardShortcut("i", modifiers: [.command, .option])
    }

    /// New pages go at the end of the project; they are read in the background while the project stays open.
    private var addPagesMenu: some View {
        Menu {
            Button("From Photos…", systemImage: "photo.on.rectangle") { showAddFromPhotos = true }
            Button("From Files…", systemImage: "folder") { showAddFromFiles = true }
        } label: {
            Label("Add Pages", systemImage: "plus")
        }
        .help("Add Pages")
    }

    private var exportButton: some View {
        ExportProjectTextButton(showsEllipsis: toolTitlesShowEllipsis) {
            openExportPanel()
        }
        .help("Export Project")
    }

    private var rotateCounterclockwiseButton: some View {
        ActionPagesRotationButton(navigationState: navigationState, direction: .counterclockwise)
            .help("Rotate Counterclockwise")
    }

    private var rotateClockwiseButton: some View {
        ActionPagesRotationButton(navigationState: navigationState, direction: .clockwise)
            .help("Rotate Clockwise")
    }

    private var captureArtworkButton: some View {
        CaptureArtworkButton(
            page: navigationState.currentPage,
            action: toggleCapture,
            showsEllipsis: toolTitlesShowEllipsis
        )
        .help("Capture Artwork")
    }

    private var lineGuideToggle: some View {
        LineGuideToggle(isOn: $showLineGuide)
            .help("Line Guide")
    }

    private var chapterButton: some View {
        ChapterTitleButton(page: navigationState.currentPage, onEdit: {
            if let page = navigationState.currentPage { navigationState.beginTitlingChapter(at: page) }
        })
            .help(navigationState.currentPage?.sectionTitle != nil ? "Edit Chapter Title" : "Mark Chapter Start")
    }

    private var deletePageButton: some View {
        ActionPagesDeleteButton(navigationState: navigationState, showsEllipsis: toolTitlesShowEllipsis) {
            showDeletePageConfirmation = true
        }
    }

    #if os(macOS)
    /// The text panel's own section of the window toolbar. Toolbar content declared *inside* the inspector is what makes the Mac treat the panel as a full-height column: the window toolbar is divided at the panel's edge, the panel's background runs up behind its section, and the toggle sits at its trailing end whether the panel is showing or not.
    ///
    /// ⚠️ It is declared with the same toolbar id as the rest, and its item has an identifier. One item without an identifier anywhere in the window — a plain `.toolbar { }` here is enough — and the whole toolbar silently stops being customizable (checked on macOS 27: `NSToolbar.allowsUserCustomization` comes out `false` and Customize Toolbar… disappears). The toggle itself is fixed: it belongs to the panel and stays above it.
    @ToolbarContentBuilder
    private var textPanelToolbar: some CustomizableToolbarContent {
        // TOOLBAR ARRANGEMENT 3 of 4 (workaround, consider removing: see ToolbarArrangement.swift). Whatever someone has put over the panel is declared here, on either side of the toggle. Until they do, that is the flexible space.
        // NATIVE: only the space and the toggle, whatever someone puts beside them. To go back, this is the whole content:
        //
        //     ToolbarSpacer(.flexible)
        //     ToolbarItem(id: ReviewToolbarID.textPanel) { textPanelToggle }
        //         .customizationBehavior(.disabled)
        ArrangedTools(slots: ReviewToolbarID.arrangement.panel)
        ToolbarItem(id: ReviewToolbarID.textPanel) { textPanelToggle }
            .customizationBehavior(.disabled)
        ArrangedTools(slots: ReviewToolbarID.arrangement.trailing)
    }
    #endif

    #if os(iOS)
    /// What the bar's overflow menu always holds, below the tools that aren't in the bar: everything about the page and the project that is a menu rather than a button. Size-class differences stay inside — Smart Cleanup lives here on iPhone (the inspector pane shows it on iPad).
    @ViewBuilder
    private var overflowMenuContent: some View {
        if isCompact {
            Section("Smart Cleanup") {
                RemoveLineBreaksButton(editing: editing)

                smartCleanupMenuItems
            }
        }

        // The current page: the same submenus as a page's context menu (page number, Scan, Image). Capturing artwork and the chapter title are tools.
        if let page = navigationState.currentPage {
            Section("Page") {
                PageNumberMenu(
                    page: page,
                    document: document,
                    onSetPrintedNumber: { menuRequests.setPrintedNumber(of: page) },
                    onOpenNumbering: { openProjectOptions(.pageNumbering) }
                )
                Button { menuRequests.share(page, in: document) } label: {
                    Label("Share Page Text…", systemImage: "square.and.arrow.up")
                }
                .disabled(page.recognitionState == .pending)
                PageScanMenu(pages: [page], actions: pageActions)
                PageImageMenu(pages: [page], navigationState: navigationState)
                RemoveChapterMarkButton(page: page)
            }
        }

        Section("Project") {
            Button { openProjectOptions(nil) } label: {
                Label("Project Options…", systemImage: "document.badge.gearshape")
            }
        }

        if let page = navigationState.currentPage {
            Section {
                PageStatisticsLabel(page: page)
            }
        }
    }

    @ViewBuilder
    private var smartCleanupMenuItems: some View {
        if cleanup.isAnalyzing {
            Label("Checking…", systemImage: "sparkle.magnifyingglass")
        } else if !cleanup.options.isEmpty {
            Menu {
                ForEach(cleanup.options) { option in
                    Button(option.label) {
                        applyCleanupOption(option)
                    }
                }
            } label: {
                Label("\(cleanup.options.count) suggestions", systemImage: "sparkles")
            }
        } else {
            Label("No suggestions", systemImage: "sparkles")
        }
    }
    #endif

    // MARK: - Session

    private func start() {
        session.isClosed = false
        followTextReplacements()
        // Once per project, that is: another project is another view, and a swap of the layout for the other size class doesn't come through here (what it needs is in `onChange(of: isCompact)`). Should this view ever appear a second time, the page, the visit history and Import Status stay where they are, and what `onDisappear` took away is put back.
        guard navigationState.selectedDocument !== document else {
            navigationState.undoManager = undoManager
            reloadTextController()
            return
        }
        navigationState.setupNavigation(for: document)
        navigationState.undoManager = undoManager
        // A project that is still being read opens on what the import is doing. (A deep link to a page, just below, goes to the page instead.)
        if activity?.isNewProject == true {
            navigationState.showImportStatus()
        }
        router.fulfillOpenRequest(for: document, navigationState: navigationState)
        loadTextController(for: navigationState.currentPage)

        // Announce document opening for VoiceOver users. (Read now: the project may be gone by the time the announcement is made.)
        let announcement = String(localized: "\(document.name) opened. \(document.totalPages) pages.")
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !session.isClosed else { return }
            announceUninterrupted(announcement)
        }
    }

    /// Saves the outgoing page and severs its view link (so a late debounce can never read another page's storage), then builds the controller for the new page.
    private func loadTextController(for page: Page?) {
        guard !session.isClosed, textController?.page !== page || textController == nil else { return }
        textController?.detach()
        textController = page.flatMap { makeTextController(for: $0) }
        scheduleCleanupAnalysis()
        followLineGuide()
    }

    /// Rebuilds the controller on the page's stored text after it was rewritten behind the editor's back (batch Smart Cleanup, a capture appended to stored text).
    /// - Parameters:
    ///   - discardingEdits: `true` when the stored text was *replaced* (read again, separated, rejoined): whatever the editor still holds is the old text and must not be saved back over the new one.
    ///   - replacement: the undoable replacement that put the text there, when it was one (Recognize Text Again, Restore Apple Vision Text, or the redo of either). The new editor's history starts with it.
    ///   - cleanup: the same for a cleanup of several pages, when the page is one of them.
    private func reloadTextController(discardingEdits: Bool = false, after replacement: PageTextReplacement? = nil, orAfter cleanup: SmartCleanupChange? = nil) {
        // An operation that ends after the project was closed: its editor would keep the project in memory.
        guard !session.isClosed else { return }
        if discardingEdits {
            textController?.detachDiscardingEdits()
        } else {
            textController?.detach()
        }
        textController = navigationState.currentPage.flatMap { makeTextController(for: $0, after: replacement, orAfter: cleanup) }
        scheduleCleanupAnalysis()
        followLineGuide()
    }

    /// The editing controller for `page` — or none while the page is waiting to be read, or a scan that is about to be separated: its text is about to be written by the import, and a controller holding the old (empty) text could save it back over the new.
    private func makeTextController(for page: Page, after replacement: PageTextReplacement? = nil, orAfter cleanup: SmartCleanupChange? = nil) -> PageTextController? {
        // As it is in the store now: another device may have written to the page since the project was opened. What this object remembers would be shown, and reading it can crash (PageImageLoading.swift).
        guard page.existsInStore else { return nil }
        page.refetch()
        guard page.recognitionState != .pending, activity?.holds(page.persistentModelID) != true else { return nil }
        let controller = PageTextController(page: page)
        controller.onRecaptureRequested = { capture in
            beginCapture(on: capture.page ?? page, at: nil, recapturing: capture)
        }
        // The text was just put there by a reading of the page: undo in the editor, too, takes that back (it would otherwise find an empty history — the editor has its own on the Mac, and so does the text view on iOS).
        if let replacement, replacement.isInEffect, replacement.pageID == page.persistentModelID {
            let navigationState = navigationState
            controller.historyOrigin = PageTextController.HistoryOrigin(actionName: replacement.actionName) {
                navigationState.toggleFromEditor(replacement)
            }
        } else if let cleanup, cleanup.isInEffect, cleanup.covers(page) {
            controller.historyOrigin = navigationState.historyOrigin(for: cleanup)
        }
        return controller
    }

    /// Undo and redo of a replaced page text (`NavigationState.registerTextReplacement`) chosen with the window in focus swap the stored text behind the editor: it saves first, so what it holds is kept for the way back, and starts over on the page's text afterwards. `stopFollowingTextReplacements` takes all of it back.
    private func followTextReplacements() {
        navigationState.pageTextWillBeSwapped = { page in
            if textController?.page === page { textController?.saveNow() }
        }
        navigationState.pageTextWasSwapped = { page, replacement in
            guard textController?.page === page else { return }
            reloadTextController(discardingEdits: true, after: replacement)
        }
        // An undone rejoin (or its redo) rewrote pages wholesale: the editor showing one of them holds what the page no longer says.
        navigationState.pagesWereRewritten = { pages in
            guard let editing = textController?.page, pages.contains(where: { $0 === editing }) else { return }
            reloadTextController(discardingEdits: true)
        }
        // A cleanup of several pages was undone, or done again: what is suggested now is another matter, too.
        navigationState.cleanupWasToggled = { change, pages, fromEditor in
            cleanup.forgetAnalysis()
            if !fromEditor, let editing = textController?.page, pages.contains(where: { $0 === editing }) {
                reloadTextController(discardingEdits: true, orAfter: change)
            } else {
                scheduleCleanupAnalysis()
            }
        }
        navigationState.structureChangeFailed = { operationError = $0 }
    }

    /// Undoes `followTextReplacements` when the project closes.
    ///
    /// ⚠️ Such a closure holds this whole view, and this view the object the closure is stored in. Every closure that `followTextReplacements` hands out has to be taken back here, or the project stays in memory for good.
    private func stopFollowingTextReplacements() {
        navigationState.pageTextWillBeSwapped = nil
        navigationState.pageTextWasSwapped = nil
        navigationState.pagesWereRewritten = nil
        navigationState.structureChangeFailed = nil
        navigationState.cleanupWasToggled = nil
    }

    /// Opens the export panel on the whole project. With pages selected, the panel offers them as well.
    private func openExportPanel() {
        textController?.saveNow()
        exportSelection = navigationState.selectedPages.map(\.persistentModelID)
        exportStartsWithSelection = false
        showExportPanel = true
    }

    /// Opens the export panel on `pages` only — "Export Selected Pages…". The panel can be switched to the whole project, for whoever didn't mean to leave the rest out.
    private func exportPages(_ pages: [Page]) {
        guard !pages.isEmpty else { return }
        textController?.saveNow()
        exportSelection = pages.map(\.persistentModelID)
        exportStartsWithSelection = true
        showExportPanel = true
    }

    private func saveNow() {
        textController?.saveNow()
        // Force the disk write now rather than at the next autosave
        modelContext.saveOrReport()
    }

    /// iPhone: what took the text sheet's place has gone. The sheet stays away while something else needs it: an overlay on the page, or an alert that was waiting for the sheet that has just closed.
    private func restoreTextSheet() {
        if isCompact, !showTextSheet, !isTextSheetAway { textSheetReturned = .now }
        showTextSheet = !isTextSheetAway
    }

    /// iPhone: how long an alert that can come at any moment has to wait, because the text sheet is on its way up. One asked for by then is never shown, and the text sheet stays away for it. The sheet was up 1.2 seconds after it was asked for at the latest, and quicker after the file picker than after the photo picker (a small copy of these views in the simulator, iOS 27.3).
    private var alertDelay: Duration? {
        guard let textSheetReturned else { return nil }
        let remaining = .milliseconds(1500) - textSheetReturned.duration(to: .now)
        return remaining > .zero ? remaining : nil
    }

    /// iPhone: whether something needs the text sheet out of the way. **The one rule for it.** A new sheet or dialog of this view, or an alert of a view around it, goes into `isPresentingInPlaceOfTextSheet`, and has to end in `restoreTextSheet`.
    private var isTextSheetAway: Bool {
        overlay != nil || isPresentingInPlaceOfTextSheet
    }

    /// iPhone: something that takes the text sheet's place is up — another sheet, a dialog, the progress popover, a picker.
    private var isPresentingInPlaceOfTextSheet: Bool {
        isPresentingBesidesPickers || showAddFromPhotos || showAddFromFiles
    }

    private var isPresentingBesidesPickers: Bool {
        #if os(iOS)
        let isShowingProgress = showProgress
        #else
        let isShowingProgress = false
        #endif
        #if DEBUG
        if showFootnotes { return true }
        #endif
        return showPageGrid || showExportPanel || showDigest || isShowingProjectOptions
            || originalScan != nil || isShowingDialog || isShowingProgress
    }

    /// Project Options is up over this view: a sheet, on iOS. The Mac's is a window of its own.
    private var isShowingProjectOptions: Bool {
        #if os(iOS)
        projectOptions != nil
        #else
        false
        #endif
    }

    /// Compact layout: what goes with a picker for adding pages (File ▸ Add Pages from…, in a narrow iPad window) opening and closing. Over a sheet or the other picker it can't appear, and would come up unasked once that has closed, or never; its flag, still set, would keep the text sheet away. So the command does nothing then. (The page grid has pickers of its own.)
    /// - Returns: `false` when it doesn't open.
    private func pickerMayOpen(_ isOpening: Bool, closing isPresented: Binding<Bool>) -> Bool {
        guard isCompact else { return true }
        if isOpening {
            guard isPresentingBesidesPickers || (showAddFromPhotos && showAddFromFiles) else { return true }
            isPresented.wrappedValue = false
            insertion = nil
            return false
        }
        // A picker has no `onDismiss`. A question about the pages just picked can follow at once, and an alert asked for while the text sheet is on its way up is never shown (in the simulator, iOS 27.3). So that gets a moment to come first.
        Task {
            try? await Task.sleep(for: .milliseconds(350))
            restoreTextSheet()
        }
        return true
    }

    // MARK: - Page actions (menus, sidebar, grid, menu bar)

    private var pageActions: PageActions {
        PageActions(owner: ObjectIdentifier(navigationState), isCompact: isCompact, isPerformingOperation: isPerformingOperation, perform: carryOut)
    }

    /// Everything the page menus can ask this view to do. Rejoining and restoring Apple Vision's text go through `pendingOperation` so the user confirms first; reading a page again starts at once — it can be undone.
    private func carryOut(_ action: PageAction) {
        switch action {
        case .insertFromPhotos(let place):
            insertion = place
            showAddFromPhotos = true
        case .insertFromFiles(let place):
            insertion = place
            showAddFromFiles = true
        case .separate(let page): beginSeparation(of: page)
        case .rejoin(let pages): confirm(.rejoin(existing(pages).filter(\.isSeparated)))
        case .viewOriginalScan(let page): originalScan = OriginalScanRequest(page: page, isToSeparate: false)
        case .recognizeAgain(let pages): perform(.recognizeAgain(pages))
        case .restoreVisionText(let pages): confirm(.restoreVisionText(existing(pages)))
        case .exportPages(let pages): exportPages(pages)
        case .openProjectOptions(let pane): openProjectOptions(pane)
        }
    }

    /// - Parameter pane: `nil` for none in particular.
    private func openProjectOptions(_ pane: ProjectOptionsPane?) {
        // What was typed last changes the project's figures, and which pages count as edited.
        textController?.saveNow()
        #if os(macOS)
        ProjectOptionsWindow.open(document, pane: pane, with: openWindow)
        #else
        projectOptions = ProjectOptionsRequest(pane: pane)
        #endif
    }

    /// Asks before `operation`, which is carried out when the user says so. Asks nothing about no pages.
    private func confirm(_ operation: PageOperation) {
        guard !operation.pages.isEmpty else { return }
        pendingOperation = PendingOperation(operation)
    }

    /// Those of `pages` that are still in the project, as they are in the store now. A menu can have been open while another device deleted some, and what the question says is read from the pages (ModelLiveness.swift).
    private func existing(_ pages: [Page]) -> [Page] {
        guard document.existsInStore else { return [] }
        let ids = Set(document.pagesInStore().map(\.persistentModelID))
        return pages.filter { ids.contains($0.persistentModelID) }
    }

    /// Shows a page's scan with a line on it that says where it is separated. Nothing changes until Separate is pressed there.
    private func beginSeparation(of page: Page) {
        // Not while the project is importing: the import owns the page structure (the per-page menu items are disabled then; this is the one place every entry point passes through).
        guard !navigationState.isStructureLocked else {
            operationError = PageSeparationError.projectImporting.localizedDescription
            return
        }
        // Nor while pages are being read again: the page to separate may be one of them.
        guard !isPerformingOperation else { return sayOperationIsRunning() }
        guard navigationState.mayChangePages(orElse: { _ in beginSeparation(of: page) }) else { return }
        // Whether the page was edited is said there.
        textController?.saveNow()
        originalScan = OriginalScanRequest(page: page, isToSeparate: true)
    }

    /// Separates a page along the line someone has drawn on its scan. The pipeline does it, like Smart Separate for the whole project, and goes on should the project be closed.
    private func separate(_ page: Page, along cut: ScanCut) {
        guard page.existsInStore, let candidate = PageSeparationService.candidate(for: page, cut: cut) else {
            operationError = PageSeparationError.pageUnavailable.localizedDescription
            return
        }
        guard !isPerformingOperation else { return sayOperationIsRunning() }
        guard let separation = pipeline.startSeparating([candidate], in: document) else {
            operationError = PageSeparationError.projectImporting.localizedDescription
            return
        }
        let (session, name) = (session, document.name)
        Task {
            let result = await separation.value
            guard let problem = result.problem else { return }
            await waitUntilAlertCanShow(session)
            if session.isClosed { pipeline.report(result, projectName: name) } else { operationError = problem }
        }
    }

    private func sayOperationIsRunning() {
        operationError = String(localized: "Pages are being read or rejoined right now. Please try again when finished.", comment: "Why pages can't be separated, read again or rejoined at the moment")
    }

    /// Runs a page operation on its pages, one after another, showing which pages and how far along, and keeping the editor in step with the rewritten text. Whatever it replaced can be undone as one action.
    private func perform(_ operation: PageOperation) {
        guard !operation.pages.isEmpty else { return }
        // One at a time: a second reading of the same page started while the first is still out would write over it. The menu items wait for it, but this one can have been confirmed after the other began.
        guard !isPerformingOperation else { return sayOperationIsRunning() }
        // Nor pages that are about to be separated: on the Mac that can be started from Project Options while a question about these is up.
        guard activity?.work != .separating else {
            operationError = PageSeparationError.projectImporting.localizedDescription
            return
        }
        // (While the project is importing, rejoining says so itself.)
        if case .rejoin = operation, !navigationState.isStructureLocked {
            guard navigationState.mayChangePages(orElse: { _ in perform(operation) }) else { return }
        }
        isPerformingOperation = true
        // On the Mac their scans could be separated from Project Options meanwhile, and an undo of this would then write the text of a whole scan to one half.
        let documentID = document.persistentModelID
        pipeline.pageOperationBegan(inProject: documentID)
        // Option held as the command was chosen asks which model reads the pages, whatever is remembered or set.
        let asksForModel = ModelQuestionKey.isHeldNow
        textController?.saveNow()
        operationTask = Task {
            defer {
                operationProgress = nil
                isPerformingOperation = false
                pipeline.pageOperationEnded(inProject: documentID)
                operationTask = nil
            }
            switch operation {
            case .rejoin(let pages):
                await rejoin(pages, operation: operation)
            case .recognizeAgain(let pages):
                // Which model — asked for when Settings says to ask, or the user did. Closing the sheet calls the whole thing off; nothing has been read yet.
                guard let configuration = await pipeline.chooseEngine(asksForModel: asksForModel, for: document) else { return }
                // One client for all the pages: its circuit breaker is what stops a model that has gone away from costing a timeout per page.
                let transcriber = ModelTranscriber.make(for: configuration)
                await replaceText(of: pages, operation: operation) { page, isBatch in
                    try await PageRecognitionService.recognizeAgain(page, configuration: configuration, transcriber: transcriber, isPartOfBatch: isBatch) {
                        // What was typed while the page was being read belongs to the text an undo brings back.
                        if textController?.page === page { textController?.saveNow() }
                    }
                }
            case .restoreVisionText(let pages):
                await replaceText(of: pages, operation: operation) { page, isBatch in
                    try await PageRecognitionService.restoreVisionText(page, isPartOfBatch: isBatch) {
                        if textController?.page === page { textController?.saveNow() }
                    }
                }
            }
        }
    }

    /// Replaces the text of `pages` with a reading of each (`read` returns what the page held, and is told whether the page is one of several), page by page. Stopping — or a page that fails — leaves the pages already done as they are; all of them come back with one Undo.
    ///
    /// The export cache is written once, after the last page, however it came to be the last (`NavigationState.finishBatch`). Until then it is out of date, which everyone who reads it notices.
    private func replaceText(of pages: [Page], operation: PageOperation, read: (Page, Bool) async throws -> PageReading) async {
        // The pages may have been deleted while the model question was up.
        let pages = pages.filter(\.isLive)
        guard !pages.isEmpty else { return }
        let title = operation.progressTitle(forPages: pages.map(\.pageNumber), labels: document.pageLabels())
        let isBatch = pages.count > 1
        // Smart Cleanup would rebuild the cache after every page to have something to analyze.
        cleanup.isCacheBehind = isBatch

        var replaced: [(page: Page, previous: PageReading)] = []
        var readCount = 0
        var cacheEntries: [PersistentIdentifier: PageCacheEntry] = [:]
        var failures: [String] = []
        // Pages the model couldn't read: those that kept their text, and those without any, which have Apple Vision's now.
        var kept: [RecognitionProblem] = []
        var fallbacks: [RecognitionProblem] = []
        for (index, page) in pages.enumerated() {
            guard !Task.isCancelled else { break }
            // Deleted while an earlier page was being read, on another device perhaps.
            guard page.existsInStore else { continue }
            operationProgress = OperationProgress(
                title: title,
                detail: isBatch ? String(localized: "\(page.displayLabel.short) — \(index + 1) of \(pages.count)", comment: "Progress under “Processing pages 3–7…”: the page being read now, and its place among the pages to read") : nil,
                canStop: isBatch
            )
            // Putting back a transcript waits for nothing: without this the whole run was one turn of the main actor, in which neither the progress was drawn nor Stop heard.
            if isBatch {
                await Task.yield()
                guard !Task.isCancelled else { break }
                guard page.isLive else { continue }
            }
            do {
                let previous = try await read(page, isBatch)
                readCount += 1
                if isBatch {
                    cacheEntries[page.persistentModelID] = PageCacheEntry(from: page)
                    modelContext.saveOrReport()
                }
                if let problem = page.ocrEngine.flatMap(RecognitionProblem.init(fallbackProvenance:)) { fallbacks.append(problem) }
                // A page that had never been read had no text to bring back.
                if previous.recognitionState != .pending { replaced.append((page, previous)) }
                // The editor showing this page holds its old text. For one page it starts over below, with the undo entry in its history; among several it can't wait for the last page — a keystroke would save the old text over the new.
                if isBatch, textController?.page === page {
                    reloadTextController(discardingEdits: true)
                }
            } catch {
                // Stopped while this page was out.
                if error is CancellationError || Task.isCancelled { break }
                if let error = error as? TextKeptError {
                    kept.append(error.problem)
                } else {
                    failures.append(error.localizedDescription)
                }
            }
        }
        navigationState.finishBatch(cacheEntries)
        // A new reading can show the number of a page that had none. (Nothing happens in a project that doesn't go by detected numbers.)
        if readCount > 0 { Task { await PageNumberDetector.refresh(document) } }
        // The project was closed meanwhile: there is no editor and no undo any more, and nobody to tell.
        guard !session.isClosed else { return }
        if isBatch {
            cleanup.isCacheBehind = false
            scheduleCleanupAnalysis()
        }

        let replacements = navigationState.registerTextReplacements(replaced, actionName: operation.undoActionName)
        // The editor's history starts with the replacement of its page, so that undo finds it there too.
        if let editing = textController?.page, replaced.contains(where: { $0.page === editing }) {
            let replacement = replacements.first { $0.pageID == editing.persistentModelID }
            // One page: the editor still holds the old text. Several: it was rebuilt when its page was read, and what was typed since is kept.
            reloadTextController(discardingEdits: !isBatch, after: replacement)
        } else if textController?.page !== navigationState.currentPage {
            reloadTextController()
        }

        if readCount > 0, isBatch || fallbacks.isEmpty {
            AccessibilityNotification.Announcement(operation.completionAnnouncement(count: readCount, isFirstReading: replaced.count < readCount)).post()
        }
        var messages: [String] = []
        if let first = failures.first {
            messages.append(isBatch
                ? String(localized: "\(failures.count) of \(pages.count) pages couldn’t be read. \(first)", comment: "Alert after reading several pages again; the last placeholder is the first error's description")
                : first)
        }
        if let first = kept.first {
            messages.append(isBatch
                ? String(localized: "\(kept.count) of \(pages.count) pages kept the text they had: \(first.text).", comment: "Alert after reading several pages again with a model that couldn't read some of them; the last placeholder is a reason such as “the model took too long”")
                : TextKeptError(problem: first).localizedDescription)
        }
        if let first = fallbacks.first {
            messages.append(isBatch
                ? String(localized: "\(fallbacks.count) of \(pages.count) pages were read by Apple Vision instead: \(first.text).", comment: "Alert after reading several pages again with a model that couldn't read some of them, which had no text before; the last placeholder is a reason such as “the model took too long”")
                : String(localized: "The page was read by Apple Vision instead: \(first.text).", comment: "Alert after reading a page that had no text with a model that couldn't read it; the placeholder is a reason such as “the model took too long”"))
        }
        if !messages.isEmpty { operationError = messages.joined(separator: "\n\n") }
    }

    /// Rejoins every separated scan one of `pages` shows part of. Undone as one action.
    private func rejoin(_ pages: [Page], operation: PageOperation) async {
        // One page per scan: rejoining takes the scan's other pages along.
        var seenScans = Set<PersistentIdentifier>()
        let representatives = existing(pages).filter { page in
            guard let scan = page.sharedScan else { return false }
            return seenScans.insert(scan.persistentModelID).inserted
        }
        guard !representatives.isEmpty else { return }
        operationProgress = OperationProgress(title: operation.progressTitle(forPages: representatives.map(\.pageNumber), labels: document.pageLabels()), detail: nil, canStop: false)

        var changes: [PageStructureChange] = []
        var failure: String?
        for page in representatives {
            guard !Task.isCancelled else { break }
            guard page.existsInStore, let scan = page.sharedScan else { continue }
            // The pages whose stored text this replaces: every page of the scan.
            let rewritten = Set(scan.unwrappedPages.map(\.persistentModelID))
            do {
                let rejoined = try await PageSeparationService.rejoin(page, navigationState: navigationState, context: modelContext)
                changes.append(rejoined.change)
                // Rejoining can change which page is current; either way the page on screen may be the one rewritten. The editor's own text is thrown away only when it is the old text of a rewritten page — a page that wasn't touched keeps what was typed meanwhile.
                if let editorPageID = textController?.page.persistentModelID, rewritten.contains(editorPageID) {
                    reloadTextController(discardingEdits: true)
                } else if textController?.page !== navigationState.currentPage {
                    reloadTextController()
                }
            } catch {
                if !(error is CancellationError) { failure = error.localizedDescription }
                break
            }
        }
        // Closed meanwhile, as in `replaceText`.
        guard !session.isClosed else { return }
        navigationState.registerStructureChanges(changes, actionName: operation.undoActionName)
        if !changes.isEmpty {
            // To the end: when the page on screen was the half that went, the name of the page in its place is announced right after this (`announce(_:)`), and would cut it off.
            announceUninterrupted(operation.completionAnnouncement(count: changes.count))
        }
        // Done, but not on disk yet: the next save that works takes care of it.
        if failure == nil, !changes.isEmpty, let reason = StoreSaveStatus.shared.failure {
            failure = PageSeparationError.notSaved(reason).localizedDescription
        }
        if let failure { operationError = failure }
    }

    // MARK: - Overlays on the page

    /// Puts `overlay` on the page — in place of the one that was there, if one was.
    private func present(_ overlay: any ReviewOverlay) {
        withAnimation(.smooth(duration: 0.3)) { self.overlay = overlay }
    }

    /// Takes the overlay down. Given one, only if it is still the one that is up.
    private func endOverlay(_ ended: (any ReviewOverlay)? = nil) {
        guard let overlay, ended == nil || ended === overlay else { return }
        withAnimation(.smooth(duration: 0.3)) { self.overlay = nil }
    }

    /// Cancel, Escape, or the overlay's own tool again: takes it down, and stops what it has under way.
    private func cancelOverlay() {
        overlay?.cancel()
        endOverlay()
    }

    // MARK: - Line Guide

    /// Keeps the Line Guide on the page that is on screen, with the editor it follows — starting it when it has been switched on, ending it when it has been switched off or there is no page (Import Status). Called whenever the page's editor is made anew, which is every time another page comes on screen.
    private func followLineGuide() {
        guard showLineGuide, let page = navigationState.currentPage else {
            if let lineGuide {
                lineGuide.end()
                withAnimation(.smooth(duration: 0.3)) { self.lineGuide = nil }
            }
            return
        }
        if let lineGuide {
            lineGuide.follow(page, controller: textController)
        } else {
            let session = LineGuideSession(page: page, controller: textController)
            withAnimation(.smooth(duration: 0.3)) { lineGuide = session }
        }
    }

    // MARK: - Artwork capture

    /// Starts capturing artwork on `page`: the overlay on the page (`ArtworkCaptureOverlay.swift`), with nothing selected — or with a rectangle around `point` (normalized, upper-left), or on the illustration being recaptured.
    private func beginCapture(on page: Page, at point: CGPoint?, recapturing capture: PageCapture? = nil) {
        textController?.saveNow()
        // The overlay is drawn on the page in the viewer, so that page has to be the one on screen.
        if navigationState.currentPage !== page {
            navigationState.goToPage(pageNumber: page.pageNumber)
        }
        let session = ArtworkCaptureSession(page: page, seedPoint: point, existingCapture: capture)
        session.onCapture = { [weak session] capture, isNew in
            guard let session else { return }
            finishCapture(capture, isNew: isNew, on: session.page)
            endOverlay(session)
        }
        session.onFailure = { operationError = $0 }
        present(session)
    }

    /// Scan ▸ Capture Artwork…, ⌘⇧A and the toolbar's tool: starts capturing on the page on screen — or, when that is what the viewer is doing already, stops.
    private func toggleCapture() {
        if let session = overlay as? ArtworkCaptureSession, session.existingCapture == nil {
            cancelOverlay()
        } else if let page = navigationState.currentPage {
            beginCapture(on: page, at: nil)
        }
    }

    /// Puts the finished capture into the page text — through the live editor when it is the current page (undoable), or by appending to the stored text otherwise.
    private func finishCapture(_ capture: PageCapture, isNew: Bool, on page: Page) {
        if let textController, textController.page === page {
            if isNew {
                textController.insertCapture(capture)
            } else {
                textController.captureDidChange(capture)
            }
        } else if isNew {
            CaptureService.appendAttachmentToStoredText(for: capture, on: page)
            if navigationState.currentPage === page { reloadTextController() }
        } else {
            CaptureImageStore.shared.refresh(capture)
        }
        announceUninterrupted(
            isNew
                ? String(localized: "Illustration captured and placed in the page text.")
                : String(localized: "Illustration recaptured.")
        )
    }

    // MARK: - Smart Cleanup

    /// Analysis only runs where its results are shown: the Smart Cleanup pane when enabled (macOS/iPad), or always on iPhone, where the overflow menu shows them.
    private func scheduleCleanupAnalysis() {
        cleanup.scheduleAnalysis(
            forPage: navigationState.currentPage?.pageNumber,
            enabled: isCompact || showSmartCleanup
        )
    }

    /// Applies a cleanup option through the live editor where possible, so current-page edits land on its undo stack. An edit of several pages asks nothing either, however many they are: it is one action of the window's undo manager, and the start of the history of the editor that is rebuilt on the fresh text.
    ///
    /// The option may have been worked out before the last edit. `structure()` makes a new analysis then, which `apply` needs, and otherwise returns at once.
    private func applyCleanupOption(_ option: SmartCleanupOption) {
        guard cleanupTask == nil, let page = navigationState.currentPage else { return }
        textController?.saveNow()
        cleanupTask = Task {
            defer { cleanupTask = nil }
            _ = await cleanup.structure()
            // The project was closed (nothing may be registered for undo any more), or another page is on screen: "this page" was the other one.
            guard !Task.isCancelled, page.isLive, navigationState.currentPage === page else { return }
            let lengthBefore = textController?.attributedTextForExport.length
            guard let change = cleanup.apply(option, currentPageNumber: page.pageNumber, liveController: textController) else {
                // Either this page alone was edited, in the editor, or nothing was: the suggestion was out of date. The text tells which.
                if textController?.attributedTextForExport.length != lengthBefore { announceCleanup(ofPages: 1) }
                return
            }
            navigationState.registerCleanup(change)
            if change.covers(page) { reloadTextController(orAfter: change) }
            announceCleanup(ofPages: change.pages.count)
        }
    }

    private func announceCleanup(ofPages count: Int) {
        AccessibilityNotification.Announcement(
            count == 1
                ? String(localized: "Page text cleaned up.", comment: "VoiceOver announcement when a Smart Cleanup suggestion has been applied to one page")
                : String(localized: "Text of \(count) pages cleaned up.", comment: "VoiceOver announcement when a Smart Cleanup suggestion has been applied to several pages; the count is two or more")
        ).post()
    }

    // MARK: - Adding Pages

    // Pages are added in the background: the pickers close at once and the page list (sidebar or grid) shows a spinner until the new pages are in the project. From then on they are ordinary pages that haven't been read yet — each shows its image and a spinner beside its label, and the Import Status entry appears — and the view stays on the page it was on. New pages arrive in filename order — `ProjectImportPipeline.prepare` sorts images and PDFs as one list.

    private func handleFileImport(_ result: Result<[URL], Error>) {
        let insertion = takeInsertion()
        switch result {
        case .success(let urls):
            addFiles(urls, insertion: insertion)
        case .failure(let error):
            operationError = error.localizedDescription
        }
    }

    /// Adds what was picked. A project bundle can be meant either way, as more pages for this project or as a project of its own, so that is asked, once for everything that was picked.
    private func addFiles(_ urls: [URL], insertion: PageInsertion?) {
        let bundles = urls.filter(ProjectImportPipeline.isBundle)
        guard !bundles.isEmpty else { return addPages(fileURLs: urls, insertion: insertion) }
        let picked = PickedBundles(bundles: bundles, others: urls.filter { !bundles.contains($0) }, insertion: insertion, access: FileAccess(urls))
        let session = session
        Task {
            await waitUntilAlertCanShow(session)
            if !session.isClosed { pickedBundles = picked }
        }
    }

    private func addToProject(_ picked: PickedBundles) {
        pickedBundles = nil
        // Asks about an incomplete project first, like any addition.
        guard mayAddPages(orElse: { addToProject(picked) }) else { return }
        // The files first, then the bundles. Each addition goes in when its turn comes, and one that goes in behind a certain page pushes those before it back: there the last has to be first.
        let isReversed = picked.insertion?.side == .after
        if !isReversed { addPages(fileURLs: picked.others, insertion: picked.insertion) }
        for url in isReversed ? picked.bundles.reversed() : picked.bundles { addBundle(url, insertion: picked.insertion) }
        if isReversed { addPages(fileURLs: picked.others, insertion: picked.insertion) }
        picked.access.end()
    }

    private func addAsNewProjects(_ picked: PickedBundles) {
        pickedBundles = nil
        addPages(fileURLs: picked.others, insertion: picked.insertion)
        // From here on it is an import like one begun on Home, which also hears about it if something goes wrong.
        Task {
            await pipeline.importProjects(from: picked.bundles)
            picked.access.end()
        }
    }

    private func addBundle(_ url: URL, insertion: PageInsertion?) {
        let (session, projectName) = (session, document.name)
        let isAccessed = url.startAccessingSecurityScopedResource()
        let files = QueuedFiles([url])
        let evenIfIncomplete = navigationState.changesIncompleteProject
        enqueueAddition {
            defer {
                files.release()
                if isAccessed { url.stopAccessingSecurityScopedResource() }
            }
            do {
                try await pipeline.addBundle(files, to: document, insertion: insertion, evenIfIncomplete: evenIfIncomplete)
            } catch is CancellationError {
                // The project went away while the addition waited.
            } catch {
                await showAdditionError(String(localized: "“\(url.lastPathComponent)” couldn’t be added. \(error.localizedDescription)", comment: "Alert message; placeholders are a filename and the reason it couldn't be read"), session: session, projectName: projectName)
            }
        }
    }

    /// The place the iOS insert menus asked for (nil = append), cleared so it can't leak into a later, unrelated addition.
    private func takeInsertion() -> PageInsertion? {
        defer { insertion = nil }
        return insertion
    }

    /// Runs `work` and counts it for the "Adding pages…" indicator. It goes straight to its place in the pipeline's queue, which keeps additions in the order they were asked for, reads the files of each when its turn comes, and knows what is waiting (`ProjectImportPipeline.hasImportWork`). An addition held back here, until the one before it is done, would be one the pipeline doesn't know about.
    private func enqueueAddition(_ work: @escaping () async -> Void) {
        pendingAdditions += 1
        Task {
            await work()
            pendingAdditions -= 1
        }
    }

    /// Whether pages may be added now. (An import running in the project is no obstacle: the addition waits for it.)
    private func mayAddPages(orElse again: @escaping () -> Void) -> Bool {
        navigationState.isStructureLocked || navigationState.mayChangePages(orElse: { _ in again() })
    }

    private func addPages(fileURLs urls: [URL], insertion: PageInsertion?) {
        guard !urls.isEmpty, mayAddPages(orElse: { addPages(fileURLs: urls, insertion: insertion) }) else { return }
        let (session, projectName) = (session, document.name)
        // Claimed now, while the picker's grant is fresh — this addition may wait behind another.
        let accessed = urls.filter { $0.startAccessingSecurityScopedResource() }
        let files = QueuedFiles(urls)
        // "Which model?" is asked once per addition, and now — not when the addition's turn comes: several additions queued in a row each ask as they are queued.
        let engine = pipeline.makeEngineChoice(asksForModel: modelQuestionKey.take())
        enqueueAddition {
            defer {
                // When the project went away first, nothing has read them.
                files.release()
                for url in accessed { url.stopAccessingSecurityScopedResource() }
            }
            await addPages(at: insertion, engine: engine, session: session, projectName: projectName) {
                // A PDF that can't be opened is reported; the rest of the selection is still added.
                guard let prepared = try await pipeline.prepare(files, toleratingFailures: true, onEstimate: ProjectImportPipeline.announceEstimate) else {
                    return ProjectImportPipeline.PreparedImport(images: [], suggestedName: nil)
                }
                await reportImportFailures(prepared.failures, session: session, projectName: projectName)
                // A folder without a scan in it, say. Nothing would be added and nothing said.
                if prepared.images.isEmpty, prepared.failures.isEmpty { throw ProjectImportPipeline.ImportError.noImages }
                return prepared
            }
        }
    }

    private func addPages(photos items: [PhotosPickerItem], insertion: PageInsertion?) {
        guard !items.isEmpty, mayAddPages(orElse: { addPages(photos: items, insertion: insertion) }) else { return }
        let (session, projectName) = (session, document.name)
        let engine = pipeline.makeEngineChoice(asksForModel: modelQuestionKey.take())
        enqueueAddition {
            await addPages(at: insertion, engine: engine, session: session, projectName: projectName) {
                let prepared = await pipeline.loadPhotos(items)
                ProjectImportPipeline.announceEstimate(prepared.images.count)
                await reportImportFailures(prepared.failures, session: session, projectName: projectName)
                if prepared.images.isEmpty, prepared.failures.isEmpty { throw ProjectImportPipeline.ImportError.noImages }
                return prepared
            }
        }
    }

    /// Reads the files when the addition's turn in the import queue comes (`input`), puts the pages into the project and has them read. No `insertion` appends. Returns when the last page has been read; the view follows along through the import's activity in the meantime.
    private func addPages(at insertion: PageInsertion?, engine: EngineChoice, session: ReviewSession, projectName: String, input: @escaping @MainActor () async throws -> ProjectImportPipeline.PreparedImport) async {
        do {
            try await pipeline.addPages(
                to: document,
                insertion: insertion,
                evenIfIncomplete: navigationState.changesIncompleteProject,
                engine: engine,
                input: input
            )
        } catch is CancellationError {
            // The project went away while the addition waited.
        } catch {
            print("Failed to add pages: \(error)")
            await showAdditionError(error.localizedDescription, session: session, projectName: projectName)
        }
    }

    /// Tells the user which of the files they picked couldn't be added. Doesn't wait for the alert: the caller goes on to add the files that could be read.
    private func reportImportFailures(_ failures: [ProjectImportPipeline.ImportFailure], session: ReviewSession, projectName: String) async {
        guard !failures.isEmpty else { return }
        // Many files that couldn't be read are told about in one paragraph.
        let unreadable = ProjectImportPipeline.unreadableFilesNotice(for: failures)
        let messages = failures
            .filter { unreadable == nil || !$0.isUnreadable }
            .map { failure in
                // A PDF that was added without some of its pages says so itself; "couldn't be added" would be wrong for it.
                failure.isPartial
                    ? "\(failure.fileName)\n\(failure.message)"
                    : String(localized: "“\(failure.fileName)” couldn’t be added. \(failure.message)", comment: "Alert message; placeholders are a filename and the reason it couldn't be read")
            }
        await showAdditionError((messages + [unreadable?.message].compactMap { $0 }).joined(separator: "\n\n"), session: session, projectName: projectName)
    }

    /// Shows an error in this view's alert, or, once the project has been closed, among Home's notices. An addition goes on without this view, and its files can be read long after it was asked for.
    /// - Parameters: `session` and `projectName` as they were when the addition was asked for: the project may be gone by now.
    private func showAdditionError(_ message: String, session: ReviewSession, projectName: String) async {
        await waitUntilAlertCanShow(session)
        guard !session.isClosed else {
            pipeline.report(AdditionError(projectName: projectName, reason: message))
            return
        }
        operationError = message
    }

    /// Returns when an alert of this view would come up, or the project has been closed.
    private func waitUntilAlertCanShow(_ session: ReviewSession) async {
        while !session.isClosed, !Task.isCancelled {
            if showPageGrid {
                // iPhone: the alert can't appear over the page grid sheet, so the grid goes first — the same wait as before the page actions the grid hands over (`SlideGridView.cellActions`).
                showPageGrid = false
                try? await Task.sleep(for: .milliseconds(350))
            } else if let alertDelay {
                try? await Task.sleep(for: alertDelay)
            } else {
                break
            }
        }
    }
}

/// Says `text` to the end. For what is announced just before the text panel appears, which moves VoiceOver to its header half a second later (`RichTextSidebar`): the header's name would be read over it.
///
/// ⚠️ Not for anything that happens again and again, like turning pages. Nothing cuts such an announcement off, not even the next one.
private func announceUninterrupted(_ text: String) {
    var announcement = AttributedString(text)
    announcement.accessibilitySpeechAnnouncementPriority = .high
    AccessibilityNotification.Announcement(announcement).post()
}

/// What was picked in Add Pages when a project bundle was among it.
private struct PickedBundles {
    let bundles: [URL]
    /// The images, PDFs and folders. They are added to the project either way.
    let others: [URL]
    let insertion: PageInsertion?
    let access: FileAccess
}

/// Holds on to picked files while the question about them is up: from the moment they were picked, which is when access to them can be had.
private final class FileAccess {
    private var urls: [URL]

    init(_ urls: [URL]) {
        self.urls = urls.filter { $0.startAccessingSecurityScopedResource() }
    }

    /// Whoever goes on with the files has access of their own by now.
    func end() {
        for url in urls { url.stopAccessingSecurityScopedResource() }
        urls = []
    }

    /// Nobody went on with them.
    deinit {
        for url in urls { url.stopAccessingSecurityScopedResource() }
    }
}

/// "Add to this project, or import as a new one?"
private struct BundleQuestion: ViewModifier {
    @Binding var picked: PickedBundles?
    let projectName: String
    let addToProject: (PickedBundles) -> Void
    let addAsNewProjects: (PickedBundles) -> Void

    func body(content: Content) -> some View {
        content.alert(
            // Without anything picked, the alert is on its way out.
            (picked?.bundles.count ?? 1) == 1 ? "Import MultiScan Project" : "Import MultiScan Projects",
            isPresented: Binding(get: { picked != nil }, set: { if !$0 { picked = nil } }),
            presenting: picked
        ) { picked in
            Button("Add to This Project") { addToProject(picked) }
            Button(picked.bundles.count == 1 ? "Import as New Project" : "Import as New Projects") { addAsNewProjects(picked) }
            Button("Cancel", role: .cancel) { picked.access.end() }
        } message: { picked in
            if picked.bundles.count == 1 {
                Text("You can add the images and text of “\(picked.bundles[0].deletingPathExtension().lastPathComponent)” to “\(projectName)”, or import it into your library as a project of its own.", comment: "Alert message when a project file was picked in Add Pages; placeholders are the name of the file and of the open project")
            } else {
                Text("You can add the images and text of \(picked.bundles.count) projects to “\(projectName)”, or import them into your library as projects of their own.", comment: "Alert message when several project files were picked in Add Pages; placeholders are their number and the name of the open project")
            }
        }
    }
}

private extension Bool {
    /// Whether the page list is shown, as the split view puts it.
    var columnVisibility: NavigationSplitViewVisibility {
        get { self ? .all : .detailOnly }
        set { self = newValue != .detailOnly }
    }
}

#if os(iOS)
/// The overflow menu's Remove Line Breaks. A view of its own because it follows the editor, which the review view doesn't (`ReviewView.editing`).
private struct RemoveLineBreaksButton: View {
    let editing: PageTextEditing

    var body: some View {
        Button { editing.controller?.removeLineBreaks() } label: {
            Label("Remove Line Breaks", systemImage: "line.3.horizontal")
        }
        .disabled(editing.controller == nil)
    }
}
#endif

/// Whether the project a `ReviewView` was made for is still open in it. An object, so that work which outlives the view can ask.
private final class ReviewSession {
    var isClosed = false
}

/// Pages that couldn't be added to a project that has been closed since. Home doesn't know which project it is about.
private struct AdditionError: LocalizedError {
    let projectName: String
    let reason: String

    var errorDescription: String? {
        String(localized: "Additions to “\(projectName)” were not completed in full.\n\n\(reason)", comment: "Alert message; placeholders are a project's name and what went wrong, in one or more sentences")
    }
}

// MARK: - The project's pages change elsewhere

/// Has navigation follow the project's pages when something else changes them: pages arriving from iCloud, pages moved or deleted on another device or in another window. The page lists show such pages by themselves, but Previous, Next and a click go by the order navigation has made.
///
/// A type of its own, so that it, and not the whole review view, is what every page's number is read for.
private struct PageOrderFollower: ViewModifier {
    let document: Document
    let navigationState: NavigationState

    private let syncMonitor = CloudSyncMonitor.shared

    /// The project's pages when the store was last asked during a download, and the asking.
    @State private var stored: Set<PageRow>?
    @State private var look: Task<Void, Never>?

    /// Core Data's; SwiftData has none. A download posts many.
    private static let storeChanges = NotificationCenter.default.publisher(for: .NSPersistentStoreRemoteChange)
        .throttle(for: .seconds(1), scheduler: DispatchQueue.main, latest: true)

    func body(content: Content) -> some View {
        content
            .onChange(of: document.isLive ? NavigationState.order(of: document) : [:]) {
                navigationState.pagesDidChange()
            }
            // Another window uses the same objects. What iCloud brings goes into the store only: the objects here have to be looked up again.
            .onReceive(Self.storeChanges) { _ in
                // This device's own saves post it as well.
                if syncMonitor.isDownloading { lookForChanges() }
            }
            .onChange(of: syncMonitor.isDownloading) { _, isDownloading in
                if !isDownloading { lookUpPages() }
            }
    }

    /// Looks the pages up again if the download has brought something for this project. Most of what comes down belongs to others, and looking up the 3,000 pages of a large one takes 60 to 85 ms of the main actor (M5 Pro): once a second for as long as a first download runs, that is several dropped frames each time. What changes while it is asking is found the next time, or when the download has ended.
    private func lookForChanges() {
        guard look == nil, document.isLive, let container = document.modelContext?.container else { return }
        let (id, uuid) = (document.persistentModelID, document.uuid)
        look = Task {
            defer { look = nil }
            guard let now = await PageRow.loadRows(ofProject: id, uuid: uuid, in: container).map(Set.init), now != stored else { return }
            stored = now
            lookUpPages()
        }
    }

    private func lookUpPages() {
        guard document.existsInStore else { return }
        document.refetchWithPages()
        navigationState.pagesDidChange()
    }
}

/// Notices when Smart Separate takes the page on screen, and when it lets go of it: a page that is taken has no editor.
///
/// A type of its own, so that it, and not the whole review view, is what every page that is read re-evaluates.
private struct TakenPageFollower: ViewModifier {
    let navigationState: NavigationState
    let activity: ImportActivity?
    let action: () -> Void

    func body(content: Content) -> some View {
        let isTaken = navigationState.currentPage.map { activity?.holds($0.persistentModelID) == true } ?? false
        content.onChange(of: isTaken) { action() }
    }
}

/// A page's whole scan, to be shown: to look at it, or to say where it is separated.
private struct OriginalScanRequest: Identifiable {
    let id = UUID()
    let page: Page
    let isToSeparate: Bool
}

// MARK: - Toolbar identity

/// The identifiers of the review toolbar and of its items. The system files a person's arrangement of the toolbar under them — on the Mac in the app's defaults (`NSToolbar Configuration review`), on iPad likewise — so they are a storage format: **never rename one, and never give one to a different control.** A new item gets a new identifier. On the Mac a new tool also goes into `arrangement` (which says where else).
private enum ReviewToolbarID {
    static let toolbar = "review"

    static let back = "back"
    static let previousPage = "previousPage"
    static let nextPage = "nextPage"
    static let pageGrid = "pageGrid"

    static let pageOrder = "pageOrder"
    static let reviewStatus = "reviewStatus"
    static let progress = "progress"
    static let digest = "digest"
    static let textPanel = "textPanel"

    static let export = "export"
    static let addPages = "addPages"
    static let rotateCounterclockwise = "rotateCounterclockwise"
    static let rotateClockwise = "rotateClockwise"
    static let captureArtwork = "captureArtwork"
    static let lineGuide = "lineGuide"
    static let chapter = "chapter"
    static let deletePage = "deletePage"

    #if os(macOS)
    // TOOLBAR ARRANGEMENT 4 of 4 (workaround, consider removing: see ToolbarArrangement.swift).
    // NATIVE: nothing. The default order is the order `ReviewView.standardTools` and `optionalTools` are written in (the native code at 2 of 4), and the order the person has is SwiftUI's business.
    //
    // ⚠️ A new tool goes into `tools`, into `ReviewView.toolButton`, and into the native code at 2 of 4.

    /// The Mac's tools. In the toolbar until someone changes it (`standard`) are page order beside Previous / Next, then review status and progress as a group of their own; the others start out in the palette.
    static let arrangement = ToolbarArrangement(
        toolbarID: toolbar, first: back, last: textPanel,
        standard: .init(
            window: [previousPage, nextPage, pageOrder, ToolbarArrangement.space, reviewStatus, progress],
            panel: [ToolbarArrangement.flexibleSpace]
        ),
        tools: [previousPage, nextPage, pageOrder, reviewStatus, progress, digest, export, addPages, rotateCounterclockwise, rotateClockwise, captureArtwork, lineGuide, chapter, deletePage]
    )
    #endif
}

private extension CustomizableToolbarContent {
    /// Marks an item as one of the review toolbar's tools: in the toolbar from the start, or (`showsByDefault: false`) waiting in the customization palette.
    ///
    /// On iOS this also decides whether the tool is `alwaysAvailable` — listed in the bar's overflow menu at all times:
    /// - A tool that starts out in the palette always is. The menu is where a person finds Export or Capture Artwork without customizing anything.
    /// - Unless the overflow menu's own content already offers the same command (`isInOverflowContent`: rotation, which the Image submenu has). Always available, it was in the menu twice — once at the top, once under Image. Such a tool is a button for whoever puts it in the bar, and nothing more.
    /// - A tool that starts out in the bar is not, on iPad: it would be listed in the menu right beside its own button. It moves into the menu by itself when the bar runs out of room.
    /// - On iPhone (`isCompact`) every tool is. Secondary actions never get a place in an iPhone's bar, and one that isn't always available isn't shown anywhere — not in the bar, not in the menu (seen in the simulator: Mark as Reviewed, Page Order, Progress and Digest were simply gone).
    func reviewTool(showsByDefault: Bool = true, isCompact: Bool = false, isInOverflowContent: Bool = false) -> some CustomizableToolbarContent {
        #if os(iOS)
        let isAlwaysInOverflowMenu = !isInOverflowContent && (isCompact || !showsByDefault)
        return defaultCustomization(
            showsByDefault ? .automatic : .hidden,
            options: isAlwaysInOverflowMenu ? .alwaysAvailable : []
        )
        #else
        return defaultCustomization(showsByDefault ? .automatic : .hidden)
        #endif
    }
}

/// Whether a tool's title ends in an ellipsis when its command opens something to fill in (Export Project…, Delete Page…). As a menu item it does, and a menu item is what a tool is on iOS — in the overflow menu. A Mac toolbar label never does; it is what the customization palette and "Icon and Text" show. For the same reason the tools are plain `Label`s and nothing sets `.labelStyle(.iconOnly)`: the toolbar shows only the icon by itself, and the palette, the overflow menu and "Icon and Text" need the title.
#if os(macOS)
private let toolTitlesShowEllipsis = false
#else
private let toolTitlesShowEllipsis = true
#endif

// MARK: - Page operations

/// A page operation that replaces or merges page text, and the pages it is for — one page, or the selection.
private enum PageOperation {
    case rejoin([Page])
    case recognizeAgain([Page])
    case restoreVisionText([Page])

    var pages: [Page] {
        switch self {
        case .rejoin(let pages), .recognizeAgain(let pages), .restoreVisionText(let pages): pages
        }
    }

    /// What the user is asked before the operation runs. Reading pages again asks nothing: the text it replaces comes back with an undo.
    var confirmation: (title: String, message: String, confirmLabel: String)? {
        switch self {
        case .rejoin(let pages):
            let scans = Set(pages.compactMap { $0.sharedScan?.persistentModelID }).count
            if scans <= 1, let page = pages.first {
                let pageNumbers = ([page] + page.facingPages).map(\.pageNumber)
                let numbers = page.document?.pageLabels().rangeDescription(ofPages: pageNumbers) ?? page.displayLabel.bare
                return (
                    String(localized: "Rejoin Separated Pages?"),
                    String(localized: "Pages \(numbers) become one page again, showing the whole scan. Their text is kept and joined in order."),
                    String(localized: "Rejoin")
                )
            }
            return (
                String(localized: "Rejoin Separated Pages?"),
                String(localized: "\(scans) separated scans become one page each again, showing the whole scan. Their text is kept and joined in order.", comment: "Confirmation for rejoining several separated scans; the count is two or more"),
                String(localized: "Rejoin")
            )
        case .recognizeAgain:
            return nil
        case .restoreVisionText(let pages):
            if pages.count == 1, let page = pages.first {
                return (
                    String(localized: "Restore Apple Vision Text on \(page.displayLabel.short)?", comment: "Confirmation title; the placeholder is what the page is called, e.g. “Page 12”"),
                    String(localized: "The page’s current text will be replaced with Apple Vision’s reading of it. Illustrations stay on the page."),
                    String(localized: "Restore")
                )
            }
            return (
                String(localized: "Restore Apple Vision Text on \(pages.count) Pages?", comment: "Confirmation title; the count is two or more"),
                String(localized: "The current text of these pages will be replaced with Apple Vision’s reading of them. Illustrations stay on their pages."),
                String(localized: "Restore")
            )
        }
    }

    /// The command's name for Undo and Redo (`NavigationState.registerTextReplacements`, `registerStructureChanges`).
    var undoActionName: String {
        switch self {
        case .rejoin: String(localized: "Rejoin Separated Pages", comment: "Undo action name, as in “Undo Rejoin Separated Pages”")
        case .recognizeAgain: String(localized: "Recognize Text Again", comment: "Undo action name, as in “Undo Recognize Text Again”")
        case .restoreVisionText: String(localized: "Restore Apple Vision Text", comment: "Undo action name, as in “Undo Restore Apple Vision Text”")
        }
    }

    /// What the spinner says while the operation runs. Reading says which pages, by their numbers ("10", "3–7 and 12").
    func progressTitle(forPages pageNumbers: [Int], labels: PageLabels) -> String {
        let isSeveral = pageNumbers.count > 1
        let names = labels.rangeDescription(ofPages: pageNumbers)
        // A page the numbering leaves out goes by its place in the import. In a list that is "import 9"; by itself it takes another sentence.
        if !isSeveral, let number = pageNumbers.first, case .unnumbered = labels[number] {
            let place = PageDisplayLabel.numeral(number)
            switch self {
            case .rejoin: break
            case .recognizeAgain: return String(localized: "Processing page \(place) of the import…", comment: "Progress while the text of one page without a printed number is recognized again; the placeholder is the page's place in the import")
            case .restoreVisionText: return String(localized: "Restoring text on page \(place) of the import…", comment: "Progress while the Apple Vision text of one page without a printed number is put back; the placeholder is the page's place in the import")
            }
        }
        return switch self {
        case .rejoin:
            String(localized: "Rejoining pages…")
        case .recognizeAgain:
            isSeveral
                ? String(localized: "Processing pages \(names)…", comment: "Progress while several pages' text is recognized again; the placeholder lists their numbers, e.g. “Processing pages 3–7 and 12…”")
                : String(localized: "Processing page \(names)…", comment: "Progress while one page's text is recognized again; the placeholder is the page's number, e.g. “Processing page 10…”")
        case .restoreVisionText:
            isSeveral
                ? String(localized: "Restoring text on pages \(names)…", comment: "Progress while several pages' Apple Vision text is put back; the placeholder lists their numbers")
                : String(localized: "Restoring text on page \(names)…", comment: "Progress while one page's Apple Vision text is put back; the placeholder is the page's number")
        }
    }

    /// - Parameter isFirstReading: some of the pages had never been read, so that nothing was done to them "again".
    func completionAnnouncement(count: Int, isFirstReading: Bool = false) -> String {
        switch self {
        case .rejoin: String(localized: "Pages rejoined.")
        case .recognizeAgain where isFirstReading:
            count == 1
                ? String(localized: "Page text recognized.", comment: "VoiceOver announcement when a page that had no text yet has been read")
                : String(localized: "Text of \(count) pages recognized.", comment: "VoiceOver announcement when several pages have been read, some of them for the first time; the count is two or more")
        case .recognizeAgain: count == 1 ? String(localized: "Page text recognized again.") : String(localized: "Text of \(count) pages recognized again.")
        case .restoreVisionText: count == 1 ? String(localized: "Apple Vision text restored.") : String(localized: "Apple Vision text restored on \(count) pages.")
        }
    }
}

/// A page operation the user is being asked about. The wording is made once, as the question comes up: this view is drawn again while it is, and by then another device can have deleted the pages the wording was read from.
private struct PendingOperation {
    let operation: PageOperation
    let title: String
    let message: String
    let confirmLabel: String

    /// `nil` for an operation that asks nothing.
    init?(_ operation: PageOperation) {
        guard let confirmation = operation.confirmation else { return nil }
        self.operation = operation
        (title, message, confirmLabel) = confirmation
    }
}

/// What the status bar at the top of the review view shows while a page operation runs.
private struct OperationProgress: Equatable {
    /// What is being done, and to which pages: "Processing pages 3–7 and 12…".
    var title: String
    /// Where a run through several pages stands: "Page 5 — 3 of 6".
    var detail: String?
    /// Whether the run can be ended early (after the page it is on).
    var canStop = false
}

extension OperationProgress {
    /// The same, as the status bar shows it.
    var status: ReviewStatus {
        ReviewStatus(
            title: title,
            detail: detail,
            showsActivity: true,
            action: canStop
                ? ReviewStatus.Action(
                    title: String(localized: "Stop"),
                    hint: String(localized: "Stops after the page being read now. Pages already read keep their new text.")
                )
                : nil
        )
    }
}

/// The status bar's line for the overlay on the page. A view of its own so that it — and not the whole review view — is what follows the overlay as it changes (a selection being dragged changes it many times a second).
private struct OverlayStatusBar: View {
    let overlay: any ReviewOverlay
    let onCancel: () -> Void

    var body: some View {
        let status = overlay.status
        ZStack {
            // An overlay with nothing to say has no bar.
            if let status {
                ReviewStatusBar(status: status, onAction: onCancel)
                    .transition(.opacity)
            }
        }
        .animation(.default, value: status)
        // On the stack, which is there with and without a bar, and stays when one overlay takes another's place.
        .onChange(of: spokenStatus, initial: true) { _, spoken in
            if let spoken { AccessibilityNotification.Announcement(spoken).post() }
        }
    }

    /// What VoiceOver is told when it changes: that the viewer is in such a mode at all, and what came of the search for artwork (`ReviewStatus.spoken`). Nothing from an overlay that stays from page to page (the Line Guide). It looks for the page's lines after every turn, and would talk over the name of the page.
    private var spokenStatus: String? {
        overlay.staysAcrossPages ? nil : overlay.status?.spoken
    }
}

// MARK: - Controls for the pages a command acts on

// The toolbar's page tools and the Delete Page… confirmation act on `NavigationState.actionPages`: the selected pages, or the page on screen. Each is a view of its own so that it — and not the whole review view — is what a change of selection re-evaluates.

/// The review status of the pages the button changes, which with several selected needn't be that of the page on screen.
private struct ActionPagesReviewButton: View {
    let navigationState: NavigationState

    var body: some View {
        let pages = navigationState.actionPages
        let isDone = !pages.isEmpty && pages.allSatisfy(\.isDone)
        PageReviewStatusButton(navigationState: navigationState)
            .accessibilityLabel("Review Status")
            .accessibilityValue(isDone ? "Reviewed" : "Not reviewed")
            .help(help(isDone: isDone, isSeveral: pages.count > 1))
    }

    private func help(isDone: Bool, isSeveral: Bool) -> LocalizedStringKey {
        switch (isDone, isSeveral) {
        case (true, false): "Mark Page as Not Reviewed"
        case (false, false): "Mark Page as Reviewed"
        case (true, true): "Mark Pages as Not Reviewed"
        case (false, true): "Mark Pages as Reviewed"
        }
    }
}

private struct ActionPagesRotationButton: View {
    let navigationState: NavigationState
    let direction: PageRotationButton.Direction

    var body: some View {
        PageRotationButton(pages: navigationState.actionPages, navigationState: navigationState, direction: direction)
    }
}

private struct ActionPagesDeleteButton: View {
    let navigationState: NavigationState
    let showsEllipsis: Bool
    let action: () -> Void

    var body: some View {
        let pages = navigationState.actionPages
        let isSeveral = pages.count > 1
        Button(role: .destructive, action: action) {
            if isSeveral {
                Label(showsEllipsis ? "Delete Pages…" : "Delete Pages", systemImage: "trash")
            } else {
                Label(showsEllipsis ? "Delete Page…" : "Delete Page", systemImage: "trash")
            }
        }
        // The same conditions as Edit ▸ Delete Page…: a project keeps a page, and the import owns the page structure while it runs.
        .disabled(pages.isEmpty || pages.count >= navigationState.totalPageCount || navigationState.isStructureLocked)
        .help(isSeveral ? "Delete Pages" : "Delete Page")
    }
}

struct DeleteActionPagesDialog: ViewModifier {
    @Binding var isPresented: Bool
    let navigationState: NavigationState

    /// The pages the question is about: those the command was chosen for, however long it is up. Another device can delete the page on screen meanwhile, and `actionPages` is the next one then. On the Mac the alert went on naming the old one, and its button deleted the new.
    ///
    /// Not cleared when the dialog closes: that can come before the button's action.
    @State private var pages: [Page] = []
    /// The dialog is up. It follows `isPresented`, once `pages` is there: the Mac's alert keeps the first title it is given.
    @State private var isAsking = false

    @Environment(\.modelContext) private var modelContext

    func body(content: Content) -> some View {
        content
            .deletePagesConfirmation(
                isPresented: Binding(get: { isAsking }, set: { isAsking = $0; isPresented = $0 }),
                pages: pages
            ) {
                navigationState.deletePages(pages, modelContext: modelContext)
            }
            .onChange(of: isPresented) { _, isPresented in
                if isPresented { pages = navigationState.actionPages }
                isAsking = isPresented
            }
    }
}

// MARK: - Buttons that read every page

// Whether there is a page to go to is a matter of the filters and the search, and the progress is one of all pages. Read in the review view, each letter typed in the search field and each page marked as reviewed made the whole view anew, with its toolbar and the menu bar's values. So each of these reads for itself.

private struct PreviousPageButton: View {
    let navigationState: NavigationState

    var body: some View {
        Button { navigationState.previousPage() } label: {
            Label("Previous Page", systemImage: "chevron.left")
        }
        .disabled(!navigationState.hasPrevious)
        .help("Previous Page")
    }
}

private struct NextPageButton: View {
    let navigationState: NavigationState

    var body: some View {
        Button { navigationState.nextPage() } label: {
            Label("Next Page", systemImage: "chevron.right")
        }
        .disabled(!navigationState.hasNext)
        .help("Next Page")
    }
}

/// What VoiceOver says of the Progress tool. Only the value: the button's popover and its anchor belong to the review view.
private struct ReviewedCountValue: ViewModifier {
    let navigationState: NavigationState

    func body(content: Content) -> some View {
        content.accessibilityValue("\(navigationState.donePageCount) of \(navigationState.totalPageCount) reviewed")
    }
}

// MARK: - Filters while the page list is out of sight

// A search or a filter goes on deciding where Previous and Next go when the list it was made in isn't on screen. Each of these says so in that case, and is a view of its own so that typing in the search field doesn't re-evaluate the whole review view.

#if os(iOS)
/// iPhone: opens the page grid. While the grid is filtered it looks like the filter control itself: filled, in the accent color.
private struct PageGridButton: View {
    let navigationState: NavigationState
    let action: () -> Void

    var body: some View {
        let isFiltered = navigationState.isFilterActive
        Button(action: action) {
            Label("Pages", systemImage: isFiltered ? "square.grid.3x3.fill" : "square.grid.3x3")
        }
        .tint(isFiltered ? Color.accentColor : nil)
        .accessibilityValue(isFiltered ? Text("Filtered", comment: "Accessibility value of the Pages button while a search or a filter hides some pages") : Text(verbatim: ""))
    }
}
#else
/// The Mac: how many pages the project has, under its name in the title bar, and how many of them the page list shows.
private struct PageCountSubtitle: ViewModifier {
    let document: Document
    let navigationState: NavigationState

    func body(content: Content) -> some View {
        content.navigationSubtitle(subtitle)
    }

    private var subtitle: Text {
        if navigationState.isFilterActive {
            Text("Showing \(navigationState.filteredPages(of: document).count) of \(document.totalPages) pages", comment: "Under the project's name in the title bar while a search or a filter hides some pages")
        } else {
            Text(document.totalPages == 1 ? "1 page" : "\(document.totalPages) pages")
        }
    }
}
#endif

// MARK: - Accessibility Rotors

extension EnvironmentValues {
    /// Where the review view's rotors look for the page they went to (`PageRotors`, `PageRotorTarget`).
    @Entry fileprivate var pageRotorNamespace: Namespace.ID?
}

/// Goes on what stands for the page on screen in the viewer — its picture, or what is shown in place of one — and makes it the element that VoiceOver's cursor lands on when a page is chosen in a rotor.
///
/// The number is that of the page navigation is on. The picture may still be the one before it for a moment, but it is the same element and stays there.
struct PageRotorTarget: ViewModifier {
    let navigationState: NavigationState
    @Environment(\.pageRotorNamespace) private var namespace

    func body(content: Content) -> some View {
        // There are no rotors outside the review view.
        if let namespace {
            // No page has the number 0.
            content.accessibilityRotorEntry(id: navigationState.currentPageNumber ?? 0, in: namespace)
        } else {
            content
        }
    }
}

/// The rotors derive from one sorted array, and call a page what its thumbnail and the text panel do.
///
/// The viewer shows one page at a time, so there is no element for each entry. Choosing one turns to its page first, and the viewer's one element then has that page's number (`PageRotorTarget`).
///
/// It takes the navigation and no closure: SwiftUI can't tell that a closure is still the same, so the entries for every page of the project were made again at each page turn (7 ms with 489 pages). Nothing of `navigationState` may be read in `body`, for the same reason.
private struct PageRotors: ViewModifier {
    let document: Document
    let navigationState: NavigationState

    @Namespace private var namespace

    func body(content: Content) -> some View {
        let pages = document.sortedPages
        let labels = document.pageLabels(of: pages)

        content
            .environment(\.pageRotorNamespace, namespace)
            .accessibilityRotor("Pages") {
                ForEach(pages) { page in
                    AccessibilityRotorEntry(Text(verbatim: labels[page.pageNumber].short), id: page.pageNumber, in: namespace) {
                        navigationState.goToPage(pageNumber: page.pageNumber)
                    }
                }
            }
            .accessibilityRotor("Unreviewed") {
                // `pages` is already sorted, so filtering preserves page order.
                ForEach(pages.filter { !$0.isDone }) { page in
                    AccessibilityRotorEntry(Text(verbatim: labels[page.pageNumber].short), id: page.pageNumber, in: namespace) {
                        navigationState.goToPage(pageNumber: page.pageNumber)
                    }
                }
            }
            .accessibilityRotor("Chapters") {
                ForEach(pages.filter { $0.sectionTitle != nil }) { page in
                    AccessibilityRotorEntry(Text(verbatim: page.sectionTitle ?? labels[page.pageNumber].short), id: page.pageNumber, in: namespace) {
                        navigationState.goToPage(pageNumber: page.pageNumber)
                    }
                }
            }
    }
}

// MARK: - Previews

#if DEBUG
/// A small project with drawn page images, so a preview of the review screen has something in every column.
private enum ReviewPreviewProject {
    static func make(in container: ModelContainer, pageCount: Int = 6) -> Document {
        let document = Document(name: "Field Notes", totalPages: pageCount)
        container.mainContext.insert(document)
        let pages = (1...pageCount).map { number in
            let image = pageImage()
            let page = Page(
                pageNumber: number,
                text: "Here's to the crazy ones. The misfits. The rebels. The troublemakers. The round pegs in the square holes. The ones who see things differently.",
                imageData: image,
                originalFileName: "page\(number).jpg"
            )
            page.thumbnailData = PlatformImage.thumbnailData(from: image, maxPixelSize: 400, as: .jpeg, quality: 0.7)
            page.isDone = number == 2
            page.document = document
            return page
        }
        document.pages = pages
        try? container.mainContext.save()
        return document
    }

    /// A white page with gray lines standing in for text.
    private static func pageImage() -> Data? {
        let width = 850, height = 1100
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(gray: 0.78, alpha: 1))
        for line in 0..<28 {
            context.fill(CGRect(x: 90, y: 980 - line * 32, width: line % 7 == 6 ? 380 : 670, height: 12))
        }
        guard let image = context.makeImage() else { return nil }
        return PlatformImage.encode(image, as: .jpeg, quality: 0.8)
    }
}

#Preview("Review") {
    let container = previewContainer()
    let document = ReviewPreviewProject.make(in: container)

    return ReviewView(document: document, onDismiss: {})
        .modelContainer(container)
        .environment(AppRouter.shared)
        #if os(macOS)
        .frame(width: 1180, height: 720)
        #endif
}
#endif
