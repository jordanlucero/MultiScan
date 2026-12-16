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
//  - **Artwork capture** (`captureSession`): opened from the viewer's context menu (seeded at the pointer), the Edit menu, the toolbar's Capture Artwork tool (on iOS: the overflow menu), or an existing capture's "Recapture…". Presented as a sheet (regular) or full-screen cover (compact). On completion the reference attachment goes into the live editor (`PageTextController.insertCapture`) when the captured page is the current one, or into the page's stored text otherwise.
//  - **Digest** (`showDigest`), **Page Numbering** (`showPageNumbering`), and the current page's **chapter editor** (`showChapterEditor`) — all reachable from the menu bar through `FocusedValues`. Digest's entry points are View ▸ Read in Digest in the menu bar (macOS and iPadOS) and the toolbar's Digest tool: a button in the iPad's bar with low visibility priority (the first thing to fold into the overflow menu when space runs out), an item of the iPhone's overflow menu, and on the Mac an optional button that starts out in the customization palette.
//  - **A project that is still being imported** can be open here. `activity` is the import's live state (`ProjectImportPipeline.activity(for:)`); a new project opens on the **Import Status** view (`NavigationState.showsImportStatus`), which takes the viewer's place until a page is chosen. The import inserts pages and may separate scans while the project is on screen, so this view never assumes the page list is settled: it re-reads the page order whenever the activity's `structureVersion` moves (`NavigationState.pagesDidChange()`, which stays on the page that was showing), and a page that is waiting to be read has **no** text controller — one is made the moment the page has text.
//  - **Smart Separate after import** (`smartSeparate`) and the page operations that rewrite text behind the editor — rejoining separated pages, reading a page again, restoring Apple Vision's text (`perform`; rejoining and restoring go through `pendingOperation` and a confirmation first). All of them are offered through one `PageActions` value (`pageActions`) handed to the sidebar, the page grid, the iOS overflow menu, and — via `FocusedValues.pageActions` — the menu bar.
//  - **Recognize Text Again asks nothing about the text it replaces — it can be undone** (so can Restore Apple Vision Text): `perform` registers the replacement with the window's undo manager (`NavigationState.registerTextReplacement`) and gives the editor it rebuilds the same action as the start of its history (`PageTextController.historyOrigin`), so ⌘Z finds it wherever the focus is. What it *does* ask, with Settings ▸ OCR Engine ▸ Always ask which model to use on (or Option held), is which model (`ProjectImportPipeline.chooseEngine`) — and closing that sheet calls it off.
//

import SwiftUI
import SwiftData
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
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #else
    @Environment(\.openWindow) private var openWindow
    /// Whether this view's window is the one in front — what decides which project the Progress window shows (`FrontProject`).
    @Environment(\.appearsActive) private var appearsActive
    #endif

    @State private var navigationState = NavigationState()

    /// Editing controller for the current page; rebuilt on every page switch (`loadTextController`). Owned here, not by the text panel, so the iPhone's overflow menu and Smart Cleanup can edit through it (with undo) whether or not the panel is on screen.
    @State private var textController: PageTextController?

    /// Smart Cleanup analysis + edits for this project.
    @State private var cleanup: SmartCleanupModel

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
    /// Where the photos being picked go (nil = append), taken from `insertAfterPageNumber` when the picker opens.
    @State private var photosInsertAfter: Int?
    /// Additions of pages that have been asked for and aren't finished. They run one after another (`enqueueAddition`); while there are any, the page list shows its "Adding pages…" spinner.
    @State private var pendingAdditions = 0
    @State private var additionsTail: Task<Void, Never>?

    // 2.0 sessions
    @State private var captureSession: ArtworkCaptureSession?
    @State private var showArtworkCapture = false   // menu-bar trigger; opens `captureSession` centered on the current page
    @State private var showDigest = false
    @State private var showPageNumbering = false
    @State private var showChapterEditor = false
    @State private var chapterTitleDraft = ""

    /// Smart Separate after import (one page or the whole project).
    @State private var smartSeparate = SmartSeparateModel()
    /// The page on screen when a separation started; navigation is pinned to it while later pages are renumbered.
    @State private var pageBeforeSeparation: PersistentIdentifier?
    /// A page operation waiting for the user's confirmation (rejoining, restoring Apple Vision's text).
    @State private var pendingOperation: PageOperation?
    /// A page operation has been started and hasn't ended — from the moment it is chosen, which for Recognize Text Again can be a while before anything is read (the model question).
    @State private var isPerformingOperation = false
    /// The separated page whose original (whole) scan is being shown.
    @State private var originalScanPage: Page?
    /// Shown while a page operation runs.
    @State private var busyMessage: String?
    @State private var operationError: String?

    /// Page number to insert new pages after (nil = append to end). Set by the iOS insert menus.
    @State private var insertAfterPageNumber: Int?

    /// What the page menus declared here (the iOS overflow menu) have asked for: the printed-number alert and the share sheet.
    @State private var menuRequests = PageMenuRequests()

    // Compact layout: the text panel is a persistent sheet that steps aside while another sheet is up.
    @State private var showTextSheet = true
    @State private var showPageGrid = false

    // AppStorage-backed so the View menu toggles and the toolbar share one source of truth.
    @AppStorage(DefaultsKey.showThumbnails) private var showThumbnails = true
    @AppStorage(DefaultsKey.showTextPanel) private var showTextPanel = true
    @AppStorage(DefaultsKey.showSmartCleanup) private var showSmartCleanup = false

    init(document: Document, onDismiss: @escaping () -> Void) {
        self.document = document
        self.onDismiss = onDismiss
        _cleanup = State(initialValue: SmartCleanupModel(document: document))
    }

    /// A confirmation dialog or alert declared on this view is up (or about to be).
    private var isShowingDialog: Bool {
        pendingOperation != nil || operationError != nil || showChapterEditor || showDeletePageConfirmation
            || menuRequests.printedNumberPage != nil || pipeline.engineRequest != nil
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
    private func focusedValues(_ content: some View) -> some View {
        content
            .focusedSceneValue(\.navigationState, navigationState)
            .focusedSceneValue(\.showExportPanel, $showExportPanel)
            .focusedSceneValue(\.showAddFromPhotos, $showAddFromPhotos)
            .focusedSceneValue(\.showAddFromFiles, $showAddFromFiles)
            .focusedSceneValue(\.showDeletePageConfirmation, $showDeletePageConfirmation)
            .focusedSceneValue(\.showArtworkCapture, $showArtworkCapture)
            .focusedSceneValue(\.showDigest, $showDigest)
            .focusedSceneValue(\.showChapterEditor, $showChapterEditor)
            .focusedSceneValue(\.showPageNumbering, $showPageNumbering)
            .focusedSceneValue(\.pageActions, pageActions)
            #if os(iOS)
            .focusedSceneValue(\.showProgress, $showProgress)
            #endif
    }

    /// Sheets, dialogs, alerts, and the progress badge.
    private func presentations(_ content: some View) -> some View {
        content
            .overlay(alignment: .top) {
                if let busyMessage {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(busyMessage)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect()
                    .padding(.top, 12)
                    .transition(.opacity)
                    .accessibilityElement(children: .combine)
                }
            }
            .animation(.default, value: busyMessage)
            .sheet(isPresented: Bindable(smartSeparate).isPresented, onDismiss: restoreTextSheet) {
                SmartSeparateSheet(model: smartSeparate)
            }
            .sheet(item: $originalScanPage, onDismiss: restoreTextSheet) { page in
                OriginalScanView(page: page)
            }
            .confirmationDialog(
                pendingOperation?.confirmation?.title ?? "",
                isPresented: Binding(get: { pendingOperation != nil }, set: { if !$0 { pendingOperation = nil } }),
                titleVisibility: .visible,
                presenting: pendingOperation
            ) { operation in
                Button(operation.confirmation?.confirmLabel ?? "") { perform(operation) }
                Button("Cancel", role: .cancel) {}
            } message: { operation in
                Text(operation.confirmation?.message ?? "")
            }
            .alert("Couldn't Finish", isPresented: Binding(get: { operationError != nil }, set: { if !$0 { operationError = nil } })) {
                Button("OK") {}
            } message: {
                Text(operationError ?? "")
            }
            .sheet(isPresented: $showExportPanel, onDismiss: restoreTextSheet) {
                ExportPanelView(document: document)
            }
            // The system picker itself, straight from the command — no sheet of our own with a "Select Photos" button in front of it.
            .photoPagesPicker(isPresented: $showAddFromPhotos, selection: $selectedPhotos)
            .onChange(of: showAddFromPhotos) { _, showing in
                // Where these photos go is fixed when the picker opens, so a cancelled "Insert Pages Before/After" can't decide where the next addition goes (the picker reports no cancellation of its own).
                if showing {
                    photosInsertAfter = takeInsertPosition()
                    modelQuestionKey.commandChosen()
                }
            }
            .onChange(of: showAddFromFiles) { _, showing in
                if showing { modelQuestionKey.commandChosen() }
            }
            .onChange(of: selectedPhotos) { _, items in
                // The picker has closed; the page list's spinner takes over from here.
                guard !items.isEmpty else { return }
                selectedPhotos = []
                addPages(photos: items, insertAfter: photosInsertAfter)
                photosInsertAfter = nil
            }
            .sheet(isPresented: $showPageNumbering, onDismiss: restoreTextSheet) {
                PageNumberingSettingsView(document: document)
            }
            .modifier(DigestPresentation(isPresented: $showDigest, isCompact: isCompact, onDismiss: restoreTextSheet) {
                DigestView(document: document)
            })
            .modifier(CapturePresentation(session: $captureSession, isCompact: isCompact, onDismiss: restoreTextSheet) { session in
                ArtworkCaptureView(
                    session: session,
                    onCancel: { captureSession = nil },
                    onCapture: { capture, isNew in
                        finishCapture(capture, isNew: isNew, session: session)
                        captureSession = nil
                    }
                )
            })
            .fileImporter(
                isPresented: $showAddFromFiles,
                allowedContentTypes: [.image, .pdf, .folder],
                allowsMultipleSelection: true
            ) { result in
                handleFileImport(result)
            } onCancellation: {
                // An "Insert Pages Before/After" that was cancelled must not decide where the next addition goes.
                insertAfterPageNumber = nil
            }
    }

    /// Confirmations and alerts for the current page, the share sheet, and the "which model?" question. Every one of them must also be counted in `isShowingDialog` (the iPhone text sheet steps aside for them).
    private func dialogs(_ content: some View) -> some View {
        content
            .deletePageConfirmation(isPresented: $showDeletePageConfirmation, pageNumber: navigationState.currentPageNumber ?? 0) {
                navigationState.deleteCurrentPage(modelContext: modelContext)
            }
            .chapterTitleEditor(isPresented: $showChapterEditor, page: navigationState.currentPage, draft: $chapterTitleDraft)
            .printedPageNumberEditor(page: Bindable(menuRequests).printedNumberPage, draft: Bindable(menuRequests).printedNumberDraft)
            .exportShareSheet(item: Bindable(menuRequests).shareItem)
            // "Which model?" for pages added here. The page grid asks for itself while it is up.
            .engineChoicePrompt(isActive: !showPageGrid)
    }

    /// Session start/stop, the compact text sheet's choreography, and save protection.
    private func lifecycle(_ content: some View) -> some View {
        content
            .onChange(of: showChapterEditor) { _, presenting in
                if presenting { chapterTitleDraft = navigationState.currentPage?.sectionTitle ?? "" }
            }
            .onChange(of: showArtworkCapture) { _, requested in
                // Menu bar / keyboard: open the overlay centered on the current page.
                guard requested else { return }
                showArtworkCapture = false
                if let page = navigationState.currentPage { beginCapture(on: page, at: nil) }
            }
            .onAppear(perform: start)
            .onDisappear {
                // Save any pending edits when the project closes
                textController?.detach()
                // The window's undo manager outlives this view and only holds its targets unowned: "Undo Move Page Up" chosen from Home would otherwise reach a navigation state that is gone.
                navigationState.forgetUndo()
                navigationState.pageTextWillBeSwapped = nil
                navigationState.pageTextWasSwapped = nil
            }
            .onChange(of: navigationState.currentPage) { _, page in
                loadTextController(for: page)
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
                if showing { showTextSheet = false }
            }
            .onChange(of: showDigest) { _, showing in
                if showing { textController?.saveNow(); showTextSheet = false }
            }
            .onChange(of: showPageNumbering) { _, showing in
                if showing { showTextSheet = false }
            }
            .onChange(of: smartSeparate.isPresented) { _, showing in
                if showing { showTextSheet = false }
            }
            .onChange(of: originalScanPage == nil) { _, isNil in
                if !isNil { showTextSheet = false }
            }
            .onChange(of: isShowingDialog) { _, showing in
                // iPhone: the persistent text sheet holds this view's one presentation slot, so a dialog or alert declared here cannot appear while it is up (verified in the simulator — the confirmation simply never showed). It steps aside and comes back, like it does for the progress popover.
                // Not while the page grid is up, though: the grid asks "which model?" itself, and the text sheet coming back when that is answered took the grid's place — the grid closed after every addition's question. The grid's own dismissal brings the text sheet back.
                if isCompact { showTextSheet = !showing && !showPageGrid }
            }
            .onChange(of: captureSession == nil) { _, isNil in
                if !isNil { showTextSheet = false }
            }
            #if os(iOS)
            .onChange(of: showProgress) { _, showing in
                // The popover presents as a sheet on iPhone, where the text sheet must step aside.
                if isCompact { showTextSheet = !showing }
            }
            #endif
            // Save protection beyond the controller's debounce: backgrounding (iOS apps are rarely quit explicitly) and termination (catches a quit mid-debounce).
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { saveNow() }
            }
            .onReceive(NotificationCenter.default.publisher(for: Self.willTerminateNotification)) { _ in
                saveNow()
            }
    }

    /// Keeping up with an import that is changing the project while it is on screen.
    private func importFollowing(_ content: some View) -> some View {
        content
            .onChange(of: navigationState.currentPage?.recognitionState) { _, _ in
                // The page on screen was just read: it gets its editor. (A waiting page has none — see `makeTextController`.)
                if textController == nil { loadTextController(for: navigationState.currentPage) }
            }
            .onChange(of: activity?.structureVersion) { _, _ in
                // The import put pages into the project or separated a scan: page numbers may have moved under the one on screen.
                navigationState.pagesDidChange()
            }
            .onChange(of: navigationState.pageOrderVersion) {
                // Smart Cleanup's suggestions name pages by number ("remove from pages 10–25"). A reorder, a deletion, or an insertion that leaves the page on screen where it is doesn't come through `loadTextController`, and applying a suggestion made for the old numbering would edit whichever pages hold those numbers now. Dropped and worked out again.
                scheduleCleanupAnalysis()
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
            .onAppear {
                progressPopover.onDetach = { [progressPopover, openWindow] contentFrame in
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

    /// The split view's column visibility, derived from `showThumbnails` so the setting persists without a second copy of the state. (On the Mac the sidebar's animation is attached to that value — see `regularLayout`.)
    private var columnVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { showThumbnails ? .all : .detailOnly },
            set: { showThumbnails = $0 != .detailOnly }
        )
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
                .toolbar(id: ReviewToolbarID.toolbar) { textPanelToolbar }
                #endif
        }
    }

    #if os(iOS)
    private var compactLayout: some View {
        NavigationStack {
            detailContent
                .sheet(isPresented: $showTextSheet) {
                    textPanel(hideBottomPanels: true)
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
                        onAddPhotos: { insertAfter, items in
                            addPages(photos: items, insertAfter: insertAfter)
                        },
                        onAddFiles: { insertAfter, urls in
                            addPages(fileURLs: urls, insertAfter: insertAfter)
                        },
                        // The grid dismisses itself first; whatever these present waits until it is gone.
                        actions: pageActions.deferred(by: .milliseconds(350))
                    )
                }
                .onChange(of: showPageGrid) { _, showing in
                    if showing { showTextSheet = false }
                }
        }
    }
    #endif

    /// The image viewer — or, while "Import Status" is selected, the status view in its place — with the title, toolbar, and rotors: the detail column of the split view and the root of the compact stack.
    @ViewBuilder
    private var detailContent: some View {
        let viewer = Group {
            if navigationState.showsImportStatus, let activity {
                ImportStatusView(document: document, activity: activity)
            } else {
                ImageViewer(navigationState: navigationState, onCaptureArtwork: { point in
                    if let page = navigationState.currentPage { beginCapture(on: page, at: point) }
                })
            }
        }
            // Onscreen awareness: lets Siri/Apple Intelligence refer to "this page".
            .appEntityIdentifier(currentPageEntityIdentifier)
            .toolbarRole(.editor)
            .toolbar(id: ReviewToolbarID.toolbar) { reviewToolbar }
            .modifier(PageRotors(pages: sortedPages) { pageNumber in
                navigationState.goToPage(pageNumber: pageNumber)
            })

        #if os(iOS)
        // No title on iPhone or iPad: the bar is toolbar items only, and the image gets the space.
        viewer
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
        #else
        viewer
            .navigationTitle(navigationTitle)
            .navigationSubtitle(Text(document.totalPages == 1 ? "1 page" : "\(document.totalPages) pages"))
        #endif
    }

    private func textPanel(hideBottomPanels: Bool) -> some View {
        RichTextSidebar(
            document: document,
            navigationState: navigationState,
            textController: textController,
            cleanup: cleanup,
            hideBottomPanels: hideBottomPanels,
            activity: activity,
            onApplyCleanup: applyCleanupOption,
            // A page that was never read: the same reading, with no text to replace (and so nothing to undo).
            onRecognize: { page in perform(.recognizeAgain(page)) }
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

    /// Sorted pages for rotor navigation
    private var sortedPages: [Page] {
        document.unwrappedPages.sorted(by: { $0.pageNumber < $1.pageNumber })
    }

    // MARK: - Toolbar

    // The toolbar is declared once, for every platform and size class, and it is customizable (`toolbar(id:)`). What it holds comes in three kinds:
    // - **Fixed items**: Back everywhere; on iOS also Previous / Next and the page grid, because iPadOS only lets people customize secondary actions.
    // - **Tools** (`toolPlacement`, `reviewTool`): the buttons a person may add, remove and rearrange — on the Mac in the window toolbar (View ▸ Customize Toolbar…, or Control-click the toolbar), on iPad in the center of the bar (View ▸ Customize Toolbar… in the menu bar). Some start out in the toolbar, the rest in the customization palette. On iOS the bar's overflow menu lists the tools that start out in the palette, and any other tool the bar has no room for; on iPhone, whose bar has no place for secondary actions at all, it lists every tool.
    // - **The overflow menu's own content** (iOS only, `ToolbarOverflowMenu`): what is never a button — the page's submenus, Smart Cleanup on iPhone, the project commands, the page's statistics.
    // The overflow menu must not list a command twice. So an action is a tool *or* overflow content, not both — and where it is both (rotation: a tool, and part of the Adjust submenu), the tool is not always available (`isInOverflowContent`).
    //
    // On the Mac the text panel's toggle is declared by the inspector itself, in the inspector's own section of the same toolbar (`textPanelToolbar`).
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

    @ToolbarContentBuilder
    private var reviewToolbar: some CustomizableToolbarContent {
        navigationToolbarItems
        standardTools
        optionalTools
        #if os(iOS)
        ToolbarOverflowMenu { overflowMenuContent }
        #endif
    }

    /// Back and page navigation. They outlast everything else when the window narrows. (The [ and ] shortcuts live on the View menu commands.)
    @ToolbarContentBuilder
    private var navigationToolbarItems: some CustomizableToolbarContent {
        ToolbarItem(id: ReviewToolbarID.back, placement: backButtonPlacement) {
            Button(action: onDismiss) {
                Label("Back", systemImage: "chevron.left")
            }
            .accessibilityLabel("Back to Projects")
            .help("Back to Projects")
        }
        // The only way back to the projects: it can't be taken out or moved.
        .customizationBehavior(.disabled)
        .visibilityPriority(.high)

        ToolbarItem(id: ReviewToolbarID.previousPage, placement: .primaryAction) {
            Button { navigationState.previousPage() } label: {
                Label("Previous Page", systemImage: "chevron.left")
            }
            .disabled(!navigationState.hasPrevious)
            .help("Previous Page")
        }
        .visibilityPriority(.high)

        ToolbarItem(id: ReviewToolbarID.nextPage, placement: .primaryAction) {
            Button { navigationState.nextPage() } label: {
                Label("Next Page", systemImage: "chevron.right")
            }
            .disabled(!navigationState.hasNext)
            .help("Next Page")
        }
        .visibilityPriority(.high)

        #if os(iOS)
        // Compact width has no thumbnail sidebar; the page grid sheet stands in for it.
        ToolbarItem(id: ReviewToolbarID.pageGrid, placement: .primaryAction) {
            Button { showPageGrid = true } label: {
                Label("Pages", systemImage: "square.grid.3x3")
            }
        }
        .hidden(!isCompact)
        #endif
    }

    /// The tools that are in the toolbar until someone takes them out: page order, review status and progress — and on iOS, Digest and the text panel's toggle.
    @ToolbarContentBuilder
    private var standardTools: some CustomizableToolbarContent {
        #if os(macOS)
        // The Mac's arrangement: page order beside Previous / Next, then review status and progress as a group of their own.
        ToolbarItem(id: ReviewToolbarID.pageOrder, placement: toolPlacement) { pageOrderButton }
            .reviewTool()

        ToolbarSpacer(.fixed, placement: toolPlacement)

        ToolbarItem(id: ReviewToolbarID.reviewStatus, placement: toolPlacement) { reviewStatusButton }
            .reviewTool()

        ToolbarItem(id: ReviewToolbarID.progress, placement: toolPlacement) { progressButton }
            .reviewTool()
        #else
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
        #endif
    }

    /// The tools that start out in the customization palette. On iOS they are in the overflow menu as well, whether or not someone has put them in the bar — except the two rotation tools, which the menu's Adjust submenu already covers.
    @ToolbarContentBuilder
    private var optionalTools: some CustomizableToolbarContent {
        #if os(macOS)
        ToolbarItem(id: ReviewToolbarID.digest, placement: toolPlacement) { digestButton }
            .reviewTool(showsByDefault: false)
        #endif

        ToolbarItem(id: ReviewToolbarID.export, placement: toolPlacement) {
            ExportProjectTextButton(showsEllipsis: toolTitlesShowEllipsis) {
                textController?.saveNow()
                showExportPanel = true
            }
            .help("Export Project Text")
        }
        .reviewTool(showsByDefault: false)

        // iPhone adds pages from the page grid, rotates from the Adjust submenu and deletes from the grid's page menu: Add Pages, the two rotations and Delete Page would only make its overflow menu longer.
        ToolbarItem(id: ReviewToolbarID.addPages, placement: toolPlacement) { addPagesMenu }
            .reviewTool(showsByDefault: false)
            .hidden(isCompact)

        // The overflow menu already has rotation, under Adjust: these two are buttons only, never menu items of their own.
        ToolbarItem(id: ReviewToolbarID.rotateCounterclockwise, placement: toolPlacement) {
            PageRotationButton(page: navigationState.currentPage, navigationState: navigationState, direction: .counterclockwise)
                .help("Rotate Counterclockwise")
        }
        .reviewTool(showsByDefault: false, isInOverflowContent: true)
        .hidden(isCompact)

        ToolbarItem(id: ReviewToolbarID.rotateClockwise, placement: toolPlacement) {
            PageRotationButton(page: navigationState.currentPage, navigationState: navigationState, direction: .clockwise)
                .help("Rotate Clockwise")
        }
        .reviewTool(showsByDefault: false, isInOverflowContent: true)
        .hidden(isCompact)

        ToolbarItem(id: ReviewToolbarID.captureArtwork, placement: toolPlacement) {
            CaptureArtworkButton(
                page: navigationState.currentPage,
                action: { if let page = navigationState.currentPage { beginCapture(on: page, at: nil) } },
                showsEllipsis: toolTitlesShowEllipsis
            )
            .help("Capture Artwork")
        }
        .reviewTool(showsByDefault: false)

        ToolbarItem(id: ReviewToolbarID.chapter, placement: toolPlacement) {
            ChapterTitleButton(page: navigationState.currentPage, onEdit: { showChapterEditor = true }, showsEllipsis: toolTitlesShowEllipsis)
                .help(navigationState.currentPage?.sectionTitle != nil ? "Edit Chapter Title" : "Mark Chapter Start")
        }
        .reviewTool(showsByDefault: false)

        ToolbarItem(id: ReviewToolbarID.deletePage, placement: toolPlacement) { deletePageButton }
            .reviewTool(showsByDefault: false)
            .hidden(isCompact)
    }

    // MARK: Toolbar buttons

    private var pageOrderButton: some View {
        PageOrderButton(navigationState: navigationState)
            .accessibilityLabel("Page Order")
            .accessibilityValue(navigationState.isRandomized ? "Shuffled" : "Sequential")
            .help(navigationState.isRandomized ? "Switch to Sequential Order" : "Switch to Shuffled Order")
    }

    private var reviewStatusButton: some View {
        PageReviewStatusButton(navigationState: navigationState)
            .accessibilityLabel("Review Status")
            .accessibilityValue(navigationState.currentPage?.isDone == true ? "Reviewed" : "Not reviewed")
            .help(navigationState.currentPage?.isDone == true ? "Mark Page as Not Reviewed" : "Mark Page as Reviewed")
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
        .accessibilityValue("\(navigationState.donePageCount) of \(navigationState.totalPageCount) reviewed")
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
        .accessibilityValue("\(navigationState.donePageCount) of \(navigationState.totalPageCount) reviewed")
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

    private var deletePageButton: some View {
        Button(role: .destructive) { showDeletePageConfirmation = true } label: {
            Label(toolTitlesShowEllipsis ? "Delete Page…" : "Delete Page", systemImage: "trash")
        }
        // The same conditions as Edit ▸ Delete Page…: the last page stays, and the import owns the page structure while it runs.
        .disabled(navigationState.currentPage == nil || document.totalPages <= 1 || navigationState.isStructureLocked)
        .help("Delete Page")
    }

    #if os(macOS)
    /// The text panel's own section of the window toolbar. Toolbar content declared *inside* the inspector is what makes the Mac treat the panel as a full-height column: the window toolbar is divided at the panel's edge, the panel's background runs up behind its section, and the toggle sits at its trailing end whether the panel is showing or not.
    ///
    /// ⚠️ It is declared with the same toolbar id as the rest, and its item has an identifier. One item without an identifier anywhere in the window — a plain `.toolbar { }` here is enough — and the whole toolbar silently stops being customizable (checked on macOS 27: `NSToolbar.allowsUserCustomization` comes out `false` and Customize Toolbar… disappears). The toggle itself is fixed: it belongs to the panel and stays above it.
    @ToolbarContentBuilder
    private var textPanelToolbar: some CustomizableToolbarContent {
        ToolbarSpacer(.flexible)
        ToolbarItem(id: ReviewToolbarID.textPanel) { textPanelToggle }
            .customizationBehavior(.disabled)
    }
    #endif

    #if os(iOS)
    /// What the bar's overflow menu always holds, below the tools that aren't in the bar: everything about the page and the project that is a menu rather than a button. Size-class differences stay inside — Smart Cleanup lives here on iPhone (the inspector pane shows it on iPad).
    @ViewBuilder
    private var overflowMenuContent: some View {
        if isCompact {
            Section("Smart Cleanup") {
                Button { textController?.removeLineBreaks() } label: {
                    Label("Remove Line Breaks", systemImage: "line.3.horizontal")
                }
                .disabled(textController == nil)

                smartCleanupMenuItems
            }
        }

        // The current page: the same submenus as a page's context menu (page number, Scan, Adjust). Capturing artwork and the chapter title are tools.
        if let page = navigationState.currentPage {
            Section("Page") {
                // No "Page Numbering…" inside the submenu here: this menu has it in its Project section, a few rows down. (A page's context menu, which has no Project section, keeps it.)
                PageNumberMenu(
                    page: page,
                    document: document,
                    onSetPrintedNumber: { menuRequests.setPrintedNumber(of: page) }
                )
                Button { menuRequests.share(page, in: document) } label: {
                    Label("Share Page Text…", systemImage: "square.and.arrow.up")
                }
                .disabled(page.recognitionState == .pending)
                PageScanMenu(page: page, actions: pageActions)
                PageAdjustMenu(page: page, navigationState: navigationState)
                RemoveChapterMarkButton(page: page)
            }
        }

        Section("Project") {
            Button { showPageNumbering = true } label: {
                Label("Page Numbering…", systemImage: "number")
            }
            Button { pageActions.separateProject?() } label: {
                Label("Smart Separate Pages…", systemImage: "rectangle.split.2x1")
            }
            .disabled(navigationState.isStructureLocked)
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
        // Appearing again with the session already set up (the layout was swapped for the other size class, which tears down one branch and shows the other): keep the page, the visit history and Import Status where they are, and only put back what `onDisappear` took away.
        followTextReplacements()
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
            AccessibilityNotification.Announcement(announcement).post()
        }
    }

    /// Saves the outgoing page and severs its view link (so a late debounce can never read another page's storage), then builds the controller for the new page.
    private func loadTextController(for page: Page?) {
        guard textController?.page !== page || textController == nil else { return }
        textController?.detach()
        textController = page.flatMap { makeTextController(for: $0) }
        scheduleCleanupAnalysis()
    }

    /// Rebuilds the controller on the page's stored text after it was rewritten behind the editor's back (batch Smart Cleanup, a capture appended to stored text).
    /// - Parameters:
    ///   - discardingEdits: `true` when the stored text was *replaced* (read again, separated, rejoined): whatever the editor still holds is the old text and must not be saved back over the new one.
    ///   - replacement: the undoable replacement that put the text there, when it was one (Recognize Text Again, Restore Apple Vision Text, or the redo of either). The new editor's history starts with it.
    private func reloadTextController(discardingEdits: Bool = false, after replacement: PageTextReplacement? = nil) {
        if discardingEdits {
            textController?.detachDiscardingEdits()
        } else {
            textController?.detach()
        }
        textController = navigationState.currentPage.flatMap { makeTextController(for: $0, after: replacement) }
        scheduleCleanupAnalysis()
    }

    /// The editing controller for `page` — or none while the page is waiting to be read: its text is about to be written by the import, and a controller holding the old (empty) text could save it back over the new.
    private func makeTextController(for page: Page, after replacement: PageTextReplacement? = nil) -> PageTextController? {
        guard page.recognitionState != .pending else { return nil }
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
        }
        return controller
    }

    /// Undo and redo of a replaced page text (`NavigationState.registerTextReplacement`) chosen with the window in focus swap the stored text behind the editor: it saves first, so what it holds is kept for the way back, and starts over on the page's text afterwards.
    private func followTextReplacements() {
        navigationState.pageTextWillBeSwapped = { page in
            if textController?.page === page { textController?.saveNow() }
        }
        navigationState.pageTextWasSwapped = { page, replacement in
            guard textController?.page === page else { return }
            reloadTextController(discardingEdits: true, after: replacement)
        }
    }

    private func saveNow() {
        textController?.saveNow()
        // Force the disk write now rather than at the next autosave
        try? modelContext.save()
    }

    private func restoreTextSheet() {
        showTextSheet = true
    }

    // MARK: - Page actions (menus, sidebar, grid, menu bar)

    /// Everything the page menus can ask this view to do. Rejoining and restoring Apple Vision's text go through `pendingOperation` so the user confirms first; reading a page again starts at once — it can be undone.
    private var pageActions: PageActions {
        PageActions(
            insertFromPhotos: { insertAfter in
                insertAfterPageNumber = insertAfter
                showAddFromPhotos = true
            },
            insertFromFiles: { insertAfter in
                insertAfterPageNumber = insertAfter
                showAddFromFiles = true
            },
            captureArtwork: { page in beginCapture(on: page, at: nil) },
            separate: { page in beginSeparation(.page(page.persistentModelID)) },
            separateProject: { beginSeparation(.project) },
            rejoin: { page in pendingOperation = .rejoin(page) },
            viewOriginalScan: { page in originalScanPage = page },
            recognizeAgain: { page in perform(.recognizeAgain(page)) },
            restoreVisionText: { page in pendingOperation = .restoreVisionText(page) },
            openPageNumbering: { showPageNumbering = true }
        )
    }

    /// Opens the Smart Separate sheet for one page or the whole project. Nothing changes until the user confirms there.
    private func beginSeparation(_ scope: SmartSeparateModel.Scope) {
        // Not while the project is importing: the import owns the page structure (the per-page menu items are disabled then; this is the one place every entry point passes through).
        guard !navigationState.isStructureLocked else {
            operationError = PageSeparationError.projectImporting.localizedDescription
            return
        }
        // The stored text is what gets replaced; make sure it is current first.
        textController?.saveNow()
        pageBeforeSeparation = navigationState.currentPage?.persistentModelID
        smartSeparate.onPageSeparated = { separatedID in
            // A page was inserted: every later page has a new number. Stay on the page that was on screen.
            navigationState.refreshPageOrder()
            navigationState.reselectPage(withID: pageBeforeSeparation)
            if separatedID == pageBeforeSeparation {
                reloadTextController(discardingEdits: true)
            }
        }
        smartSeparate.begin(scope, in: document)
    }

    /// Runs a page operation, showing progress and keeping the editor in step with the rewritten text.
    private func perform(_ operation: PageOperation) {
        // One at a time: a second reading of the same page started while the first is still out would write over it.
        guard !isPerformingOperation else { return }
        isPerformingOperation = true
        // Option held as the command was chosen asks which model reads the page, whatever is remembered or set.
        let asksForModel = ModelQuestionKey.isHeldNow
        textController?.saveNow()
        let page = operation.page
        // The pages whose stored text this replaces: the page itself, and for a rejoin every page of its scan.
        var rewritten: Set<PersistentIdentifier> = [page.persistentModelID]
        if operation.isRejoin, let scan = page.sharedScan {
            rewritten.formUnion(scan.unwrappedPages.map(\.persistentModelID))
        }
        Task {
            defer {
                busyMessage = nil
                isPerformingOperation = false
            }
            do {
                // What the page held, where the operation replaces its text with a reading — which is then something to undo.
                var replaced: PageReading?
                switch operation {
                case .rejoin:
                    busyMessage = operation.progressMessage
                    try await PageSeparationService.rejoin(page, navigationState: navigationState, context: modelContext)
                case .recognizeAgain:
                    // Which model — asked for when Settings says to ask, or the user did. Closing the sheet calls the whole thing off; nothing has been read yet.
                    guard let configuration = await pipeline.chooseEngine(asksForModel: asksForModel) else { return }
                    // The page may have been deleted while the question was up.
                    guard page.modelContext != nil, !page.isDeleted else { return }
                    busyMessage = operation.progressMessage
                    replaced = try await PageRecognitionService.recognizeAgain(page, configuration: configuration) {
                        // What was typed while the page was being read belongs to the text an undo brings back.
                        if textController?.page === page { textController?.saveNow() }
                    }
                case .restoreVisionText:
                    busyMessage = operation.progressMessage
                    replaced = try await PageRecognitionService.restoreVisionText(page)
                }
                // A page that had never been read had no text to bring back.
                var replacement: PageTextReplacement?
                if let replaced, replaced.recognitionState != .pending, let actionName = operation.undoActionName {
                    replacement = navigationState.registerTextReplacement(of: page, replacing: replaced, actionName: actionName)
                }
                // Rejoining can change which page is current; either way the page on screen may be the one rewritten. The editor's own text is thrown away only when it is the old text of a rewritten page — a page that wasn't touched keeps what was typed meanwhile.
                let editorPageID = textController?.page.persistentModelID
                if let editorPageID, rewritten.contains(editorPageID) {
                    reloadTextController(discardingEdits: true, after: replacement)
                } else if textController?.page !== navigationState.currentPage {
                    reloadTextController()
                }
                AccessibilityNotification.Announcement(operation.completionAnnouncement).post()
            } catch {
                operationError = error.localizedDescription
            }
        }
    }

    // MARK: - Artwork capture

    /// Opens the capture overlay for `page`, seeded at `point` (normalized, upper-left) or the page's center.
    private func beginCapture(on page: Page, at point: CGPoint?, recapturing capture: PageCapture? = nil) {
        textController?.saveNow()
        captureSession = ArtworkCaptureSession(page: page, seedPoint: point, existingCapture: capture)
    }

    /// Puts the finished capture into the page text — through the live editor when it is the current page (undoable), or by appending to the stored text otherwise.
    private func finishCapture(_ capture: PageCapture, isNew: Bool, session: ArtworkCaptureSession) {
        let page = session.page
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
            CaptureImageStore.shared.register(capture)
        }
        AccessibilityNotification.Announcement(
            isNew
                ? String(localized: "Illustration captured and placed in the page text.")
                : String(localized: "Illustration recaptured.")
        ).post()
    }

    // MARK: - Smart Cleanup

    /// Analysis only runs where its results are shown: the Smart Cleanup pane when enabled (macOS/iPad), or always on iPhone, where the overflow menu shows them.
    private func scheduleCleanupAnalysis() {
        cleanup.scheduleAnalysis(
            forPage: navigationState.currentPage?.pageNumber,
            enabled: isCompact || showSmartCleanup
        )
    }

    /// Applies a cleanup option through the live editor where possible, so current-page edits land on its undo stack. Batch edits that rewrite the current page behind the editor's back report back, and the controller is rebuilt on the fresh text.
    private func applyCleanupOption(_ option: TextManipulationService.CleanupOption) {
        let needsReload = cleanup.apply(
            option,
            currentPageNumber: navigationState.currentPageNumber,
            liveController: textController
        )
        if needsReload {
            reloadTextController()
        }
    }

    // MARK: - Adding Pages

    // Pages are added in the background: the pickers close at once and the page list (sidebar or grid) shows a spinner until the new pages are in the project. From then on they are ordinary pages that haven't been read yet — each shows its image and a spinner beside its label, and the Import Status entry appears — and the view stays on the page it was on. New pages arrive in filename order — `ProjectImportPipeline.prepare` sorts images and PDFs as one list.

    private func handleFileImport(_ result: Result<[URL], Error>) {
        let insertAfter = takeInsertPosition()
        switch result {
        case .success(let urls):
            addPages(fileURLs: urls, insertAfter: insertAfter)
        case .failure(let error):
            print("File import error: \(error)")
        }
    }

    /// The position the iOS insert menus asked for (nil = append), cleared so it can't leak into a later, unrelated addition.
    private func takeInsertPosition() -> Int? {
        defer { insertAfterPageNumber = nil }
        return insertAfterPageNumber
    }

    /// Runs `work` after any addition already under way, so additions to this project go in the order they were asked for, and counts it for the "Adding pages…" indicator. (The files themselves are read inside the pipeline's queue — see `ProjectImportPipeline.addPages(to:…input:)`.)
    private func enqueueAddition(_ work: @escaping () async -> Void) {
        pendingAdditions += 1
        let previous = additionsTail
        additionsTail = Task {
            await previous?.value
            await work()
            pendingAdditions -= 1
        }
    }

    /// The page an insertion goes after, fixed the moment the files are chosen. The page *number* the menu handed over is only where that page was then: the addition waits for its files to be read (a long PDF takes a while to render) and for imports ahead of it, and pages can be deleted, moved or separated in that time — the new pages then landed after whatever page held the number by then.
    private func insertionAnchor(forPageNumber number: Int?) -> PersistentIdentifier? {
        guard let number, number > 0 else { return nil }
        return document.unwrappedPages.first { $0.pageNumber == number }?.persistentModelID
    }

    private func addPages(fileURLs urls: [URL], insertAfter: Int?) {
        guard !urls.isEmpty else { return }
        let anchor = insertionAnchor(forPageNumber: insertAfter)
        // Claimed now, while the picker's grant is fresh — this addition may wait behind another.
        let accessed = urls.filter { $0.startAccessingSecurityScopedResource() }
        // "Which model?" is asked once per addition, and now — not when the addition's turn comes: several additions queued in a row each ask as they are queued.
        let engine = pipeline.makeEngineChoice(asksForModel: modelQuestionKey.take())
        enqueueAddition {
            defer { for url in accessed { url.stopAccessingSecurityScopedResource() } }
            await addPages(insertAfter: insertAfter, anchor: anchor, engine: engine) {
                // A PDF that can't be opened is reported; the rest of the selection is still added.
                let prepared = try await pipeline.prepare(urls: urls, toleratingFailures: true)
                await reportImportFailures(prepared.failures)
                return prepared.images
            }
        }
    }

    private func addPages(photos items: [PhotosPickerItem], insertAfter: Int?) {
        guard !items.isEmpty else { return }
        let anchor = insertionAnchor(forPageNumber: insertAfter)
        let engine = pipeline.makeEngineChoice(asksForModel: modelQuestionKey.take())
        enqueueAddition {
            await addPages(insertAfter: insertAfter, anchor: anchor, engine: engine) {
                await pipeline.loadPhotos(items)
            }
        }
    }

    /// Reads the files when the addition's turn in the import queue comes (`input`), puts the pages into the project and has them read. `insertAfter` nil appends; 0 inserts at the beginning (iOS insert menus). Returns when the last page has been read; the view follows along through the import's activity in the meantime.
    private func addPages(insertAfter: Int?, anchor: PersistentIdentifier?, engine: EngineChoice, input: @escaping @MainActor () async throws -> [(data: Data, fileName: String)]) async {
        do {
            try await pipeline.addPages(
                to: document,
                insertAfter: insertAfter,
                insertAfterPage: anchor,
                in: modelContext,
                engine: engine,
                input: input
            )
        } catch is CancellationError {
            // The project went away while the addition waited.
        } catch {
            print("Failed to add pages: \(error)")
            operationError = error.localizedDescription
        }
    }

    /// Tells the user which of the files they picked couldn't be added, through this view's error alert. Doesn't wait for the alert: the caller goes on to add the files that could be read.
    private func reportImportFailures(_ failures: [ProjectImportPipeline.ImportFailure]) async {
        guard !failures.isEmpty else { return }
        if showPageGrid {
            // iPhone: the alert can't appear over the page grid sheet, so the grid goes first — the same wait the grid's forwarded page actions use.
            showPageGrid = false
            try? await Task.sleep(for: .milliseconds(350))
        }
        operationError = failures
            .map { failure in
                // A PDF that was added without some of its pages says so itself; "couldn't be added" would be wrong for it.
                failure.isPartial
                    ? "\(failure.fileName)\n\(failure.message)"
                    : String(localized: "“\(failure.fileName)” couldn’t be added. \(failure.message)", comment: "Alert message; placeholders are a filename and the reason it couldn't be read")
            }
            .joined(separator: "\n\n")
    }
}

// MARK: - Toolbar identity

/// The identifiers of the review toolbar and of its items. The system files a person's arrangement of the toolbar under them — on the Mac in the app's defaults (`NSToolbar Configuration review`), on iPad likewise — so they are a storage format: **never rename one, and never give one to a different control.** A new item gets a new identifier.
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
    static let chapter = "chapter"
    static let deletePage = "deletePage"
}

private extension CustomizableToolbarContent {
    /// Marks an item as one of the review toolbar's tools: in the toolbar from the start, or (`showsByDefault: false`) waiting in the customization palette.
    ///
    /// On iOS this also decides whether the tool is `alwaysAvailable` — listed in the bar's overflow menu at all times:
    /// - A tool that starts out in the palette always is. The menu is where a person finds Export or Capture Artwork without customizing anything.
    /// - Unless the overflow menu's own content already offers the same command (`isInOverflowContent`: rotation, which the Adjust submenu has). Always available, it was in the menu twice — once at the top, once under Adjust. Such a tool is a button for whoever puts it in the bar, and nothing more.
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

/// Whether a tool's title ends in an ellipsis when its command opens something to fill in (Export Project Text…, Delete Page…). As a menu item it does, and a menu item is what a tool is on iOS — in the overflow menu. A Mac toolbar label never does; it is what the customization palette and "Icon and Text" show.
#if os(macOS)
private let toolTitlesShowEllipsis = false
#else
private let toolTitlesShowEllipsis = true
#endif

// MARK: - Page operations

/// A page operation that replaces or merges page text.
private enum PageOperation {
    case rejoin(Page)
    case recognizeAgain(Page)
    case restoreVisionText(Page)

    var page: Page {
        switch self {
        case .rejoin(let page), .recognizeAgain(let page), .restoreVisionText(let page): page
        }
    }

    var isRejoin: Bool {
        if case .rejoin = self { return true }
        return false
    }

    /// What the user is asked before the operation runs. Reading a page again asks nothing: the text it replaces comes back with an undo.
    var confirmation: (title: String, message: String, confirmLabel: String)? {
        switch self {
        case .rejoin(let page):
            let numbers = ([page] + page.facingPages).map(\.pageNumber).sorted().map(String.init).joined(separator: String(localized: " and ", comment: "Joins two page numbers"))
            return (
                String(localized: "Rejoin Separated Pages?"),
                String(localized: "Pages \(numbers) become one page again, showing the whole scan. Their text is kept and joined in order."),
                String(localized: "Rejoin")
            )
        case .recognizeAgain:
            return nil
        case .restoreVisionText(let page):
            return (
                String(localized: "Restore Apple Vision Text on Page \(page.pageNumber)?"),
                String(localized: "The page's current text will be replaced with Apple Vision's reading of it. Illustrations stay on the page."),
                String(localized: "Restore")
            )
        }
    }

    /// The command's name for Undo and Redo, where the operation can be undone (`NavigationState.registerTextReplacement`).
    var undoActionName: String? {
        switch self {
        case .rejoin: nil
        case .recognizeAgain: String(localized: "Recognize Text Again", comment: "Undo action name, as in “Undo Recognize Text Again”")
        case .restoreVisionText: String(localized: "Restore Apple Vision Text", comment: "Undo action name, as in “Undo Restore Apple Vision Text”")
        }
    }

    var progressMessage: String {
        switch self {
        case .rejoin: String(localized: "Rejoining pages…")
        case .recognizeAgain: String(localized: "Processing page…")
        case .restoreVisionText: String(localized: "Restoring text…")
        }
    }

    var completionAnnouncement: String {
        switch self {
        case .rejoin: String(localized: "Pages rejoined.")
        case .recognizeAgain: String(localized: "Page text recognized again.")
        case .restoreVisionText: String(localized: "Apple Vision text restored.")
        }
    }
}

extension PageActions {
    /// The same actions, each run after `delay` — for a sheet that has to dismiss itself before the review view can present what the action leads to. Insert actions are left out: the sheet presents its own pickers.
    func deferred(by delay: Duration) -> PageActions {
        func later(_ action: ((Page) -> Void)?) -> ((Page) -> Void)? {
            guard let action else { return nil }
            return { page in
                Task { @MainActor in
                    try? await Task.sleep(for: delay)
                    action(page)
                }
            }
        }
        var result = PageActions()
        result.captureArtwork = later(captureArtwork)
        result.separate = later(separate)
        result.rejoin = later(rejoin)
        result.viewOriginalScan = later(viewOriginalScan)
        result.recognizeAgain = later(recognizeAgain)
        result.restoreVisionText = later(restoreVisionText)
        if let openPageNumbering {
            result.openPageNumbering = {
                Task { @MainActor in
                    try? await Task.sleep(for: delay)
                    openPageNumbering()
                }
            }
        }
        return result
    }
}

// MARK: - Presentation helpers

/// Digest: full-screen on iPhone, a large sheet elsewhere.
private struct DigestPresentation<Digest: View>: ViewModifier {
    @Binding var isPresented: Bool
    let isCompact: Bool
    let onDismiss: () -> Void
    @ViewBuilder let digest: () -> Digest

    func body(content: Content) -> some View {
        #if os(iOS)
        if isCompact {
            content.fullScreenCover(isPresented: $isPresented, onDismiss: onDismiss, content: digest)
        } else {
            content.sheet(isPresented: $isPresented, onDismiss: onDismiss) {
                digest().presentationSizing(.page)
            }
        }
        #else
        content.sheet(isPresented: $isPresented, onDismiss: onDismiss, content: digest)
        #endif
    }
}

/// Artwork capture: full-screen on iPhone (the crop gesture wants the whole screen), a sheet elsewhere.
private struct CapturePresentation<Overlay: View>: ViewModifier {
    @Binding var session: ArtworkCaptureSession?
    let isCompact: Bool
    let onDismiss: () -> Void
    @ViewBuilder let makeOverlay: (ArtworkCaptureSession) -> Overlay

    func body(content: Content) -> some View {
        #if os(iOS)
        if isCompact {
            content.fullScreenCover(item: $session, onDismiss: onDismiss, content: makeOverlay)
        } else {
            content.sheet(item: $session, onDismiss: onDismiss) { session in
                makeOverlay(session).presentationSizing(.page)
            }
        }
        #else
        content.sheet(item: $session, onDismiss: onDismiss, content: makeOverlay)
        #endif
    }
}

// MARK: - Accessibility Rotors

/// Both rotors derive from one sorted array
private struct PageRotors: ViewModifier {
    let pages: [Page]
    let onSelect: (Int) -> Void

    func body(content: Content) -> some View {
        content
            .accessibilityRotor("Pages") {
                ForEach(pages) { page in
                    AccessibilityRotorEntry(page.title, id: page.pageNumber) {
                        onSelect(page.pageNumber)
                    }
                }
            }
            .accessibilityRotor("Unreviewed") {
                // `pages` is already sorted, so filtering preserves page order.
                ForEach(pages.filter { !$0.isDone }) { page in
                    AccessibilityRotorEntry(page.title, id: page.pageNumber) {
                        onSelect(page.pageNumber)
                    }
                }
            }
            .accessibilityRotor("Chapters") {
                ForEach(pages.filter { $0.sectionTitle != nil }) { page in
                    AccessibilityRotorEntry(page.sectionTitle ?? page.title, id: page.pageNumber) {
                        onSelect(page.pageNumber)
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
