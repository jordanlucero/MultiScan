import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import PhotosUI

struct HomeView: View {
    var onDocumentSelected: (Document) -> Void

    @Environment(\.modelContext) private var modelContext
    @Environment(AppRouter.self) private var router
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif
    /// Sorted by the store, not per body evaluation. Result changes (create, delete, sync) arrive animated, so the grid's cards slide into place.
    @Query(sort: \Document.createdAt, order: .reverse, animation: .default) private var documents: [Document]

    /// Shared import → OCR → project pipeline (also driven by the "Start New Project" intent).
    private let pipeline = ProjectImportPipeline.shared

    // Import state
    @State private var showingFilePicker = false
    @State private var showingPhotosPicker = false
    @State private var selectedPhotos: [PhotosPickerItem] = []
    /// Whether Option was held as this import was started: the user is then asked which model reads it, whatever is remembered or set.
    @State private var modelQuestionKey = ModelQuestionKey()

    // UI state
    /// The import notice on screen. Held here rather than read off the pipeline's queue: an alert bound straight to "the first waiting notice" showed the first and silently dropped the next (seen in the simulator with two unreadable PDFs) — the next one must not be presented until the previous alert has left the screen.
    @State private var presentedNotice: ProjectImportPipeline.ImportNotice?
    /// An alert was just dismissed and is still animating away.
    @State private var isDismissingNotice = false
    @State private var isDragOver = false
    @State private var isOptimizing = false

    // Selecting several projects (see ProjectSelection.swift)
    /// The projects selected for a command to act on together. Session state: gone when a project is opened.
    @State private var selection = ProjectSelection()
    /// Where the grid's cards are, for selection rectangles and drags.
    @State private var gridGeometry = ProjectGridGeometry()
    /// The projects the Combine sheet is up for.
    @State private var combineRequest: ProjectGroup?
    /// The projects the export panel is up for (several; one project's panel is its card's).
    @State private var exportRequest: ProjectGroup?
    /// The projects the delete confirmation asks about.
    @State private var projectsToDelete: [Document] = []
    @State private var combineError: String?
    @AppStorage(SchemaVersioning.iCloudSyncEnabledKey) private var iCloudSyncEnabled = false

    /// Share-sheet imports are prepared outside this view; they show the same placeholder card.
    private let sharedImports = SharedImportCoordinator.shared

    /// One placeholder card per project that is on its way but has no `Document` yet: everything in the pipeline's queue, share-sheet batches included.
    private var placeholders: [ProjectImportPipeline.PendingProject] {
        pipeline.pendingProjects
    }

    // Settings

    // Settings sheet (iOS only — macOS uses the Settings window)
    #if os(iOS)
    @State private var showingSettings = false
    #endif

    var body: some View {
        #if os(iOS)
        // iOS needs a NavigationStack for the toolbar; macOS uses the window toolbar
        NavigationStack {
            homeContent
                .navigationTitle(navigationTitle)
        }
        .sheet(isPresented: $showingSettings) {
            SettingsSheetView()
        }
        #else
        homeContent
        #endif
    }

    /// Whether the app-wide search results replace the project grid.
    private var isShowingSearchResults: Bool {
        router.isSearchPresented && !router.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    #if os(iOS)
    /// The app's name — or, in Select mode, how many projects are selected (as in Photos and Files).
    private var navigationTitle: Text {
        guard selection.isSelecting else { return Text(verbatim: "MultiScan") }
        switch selection.count {
        case 0: return Text("Select Projects", comment: "Home's title in Select mode while no project is selected yet")
        case 1: return Text("1 Project Selected")
        default: return Text("\(selection.count) Projects Selected")
        }
    }
    #endif

    /// The selection, with what Home does for it, as the grid, the cards and the menus get it.
    private var selectionContext: HomeSelectionContext {
        HomeSelectionContext(
            selection: selection,
            documents: documents,
            geometry: gridGeometry,
            actions: ProjectSelectionActions(
                export: { projects in
                    guard !projects.isEmpty else { return }
                    exportRequest = ProjectGroup(projects)
                },
                combine: { projects in
                    guard projects.count > 1 else { return }
                    combineRequest = ProjectGroup(projects)
                },
                optimize: { projects in optimizeImages(for: projects) },
                delete: { projects in projectsToDelete = projects }
            )
        )
    }

    /// What the menu bar does on Home (`MultiScanCommands`).
    private var selectionCommands: HomeSelectionCommands {
        let context = selectionContext
        return HomeSelectionCommands(
            selectedCount: isShowingSearchResults ? 0 : selection.count,
            projectCount: isShowingSearchResults ? 0 : documents.count,
            selectAll: { withAnimation { context.selectAll() } },
            deselectAll: { context.selection.clear() },
            export: { context.actions.export(context.selectedDocuments) },
            combine: { context.actions.combine(context.selectedDocuments) },
            delete: { context.actions.delete(context.selectedDocuments) }
        )
    }

    private var homeContent: some View {
        @Bindable var router = router

        return Group {
            if isShowingSearchResults {
                SearchResultsView(term: router.searchText.trimmingCharacters(in: .whitespacesAndNewlines))
            } else if documents.isEmpty && placeholders.isEmpty {
                HomeEmptyState()
            } else {
                DocumentsGrid(
                    documents: documents,
                    columns: gridColumns,
                    placeholders: placeholders,
                    home: selectionContext,
                    onSelect: onDocumentSelected,
                    onDelete: { document in deleteDocuments([document]) },
                    onOptimize: { document in optimizeImages(for: [document]) }
                )
            }
        }
        // A selection names projects that are there to be seen: one that is deleted (here, or on another device) leaves it, and the search results replacing the grid end it.
        .onChange(of: documents.map(\.persistentModelID)) { _, ids in
            selection.prune(to: Set(ids))
            if documents.isEmpty { selection.end() }
        }
        .onChange(of: isShowingSearchResults) { _, searching in
            if searching { selection.end() }
        }
        .focusedSceneValue(\.homeSelection, selectionCommands)
        .sheet(item: $combineRequest) { group in
            CombineProjectsSheet(projects: group.projects) { ordered, name in
                combine(ordered, named: name)
            }
        }
        .sheet(item: $exportRequest) { group in
            ExportPanelView(projects: group.projects)
        }
        .alert("Couldn’t Combine Projects", isPresented: Binding(get: { combineError != nil }, set: { if !$0 { combineError = nil } })) {
            Button("OK") { }
        } message: {
            Text(combineError ?? "")
        }
        .onDrop(of: DroppedFiles.acceptedTypes, isTargeted: $isDragOver) { providers in
            handleDrop(providers: providers)
            return true
        }
        .photoPagesPicker(isPresented: $showingPhotosPicker, selection: $selectedPhotos)
        .fileImporter(
            isPresented: $showingFilePicker,
            allowedContentTypes: [.image, .pdf, .folder],
            allowsMultipleSelection: true
        ) { result in
            handleFileImport(result)
        }
        // Import notices (a file type MultiScan can't read, a PDF that wouldn't open), one at a time. The pipeline posts them and keeps importing; a notice posted while a project was open waits here until Home is back.
        .alert(
            presentedNotice?.title ?? "",
            isPresented: Binding(get: { presentedNotice != nil }, set: { if !$0 { dismissPresentedNotice() } }),
            presenting: presentedNotice
        ) { _ in
            Button("OK") { }
        } message: { notice in
            Text(notice.message)
        }
        .onChange(of: pipeline.notices.count, initial: true) { old, new in
            // Arrivals only (and whatever was already waiting when Home appeared). After a dismissal the next notice is presented by `dismissPresentedNotice`, once the old alert is gone.
            if new >= old { presentNextNotice() }
        }
        .onChange(of: showingFilePicker) { _, showing in
            if showing { modelQuestionKey.commandChosen() }
        }
        .onChange(of: showingPhotosPicker) { _, showing in
            if showing { modelQuestionKey.commandChosen() }
        }
        .onChange(of: selectedPhotos) { _, items in
            // Clearing the selection below comes back through here with an empty array.
            guard !items.isEmpty else { return }
            selectedPhotos = []
            let asksForModel = modelQuestionKey.take()
            Task { await pipeline.importProject(fromPhotos: items, asksForModel: asksForModel) }
        }
        // `pipeline.progress` is read only for the announcement, so it lives in a modifier
        .modifier(OCRProgressAnnouncer())
        // "Which model should read this?" — when Settings says to ask.
        .engineChoicePrompt()
        // App-wide search: projects by name, pages by recognized text. The system `searchInApp` intent lands here with the field presented and populated.
        .searchable(
            text: $router.searchText,
            isPresented: $router.isSearchPresented,
            prompt: Text("Search")
        )
        .toolbar { toolbarContent }
    }

    /// Grid columns: fixed 2 on portrait compact size classes, adaptive everywhere else
    private var gridColumns: [GridItem] {
        #if os(iOS)
        if horizontalSizeClass == .compact && verticalSizeClass == .regular {
            return Array(repeating: GridItem(.flexible(), spacing: 24, alignment: .top), count: 2)
        }
        #endif
        return [GridItem(.adaptive(minimum: 200, maximum: 260), spacing: 24, alignment: .top)]
    }

    // MARK: - Toolbar Content

    /// The system search field is positioned explicitly: left of the "+" button in the trailing toolbar on macOS and iPad, and in the bottom bar on a compact size class.
    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        #if os(iOS)
        // Settings live in a sheet on iOS (macOS has a Settings window via the app menu)
        ToolbarItem(placement: .topBarLeading) {
            Button {
                showingSettings = true
            } label: {
                Label("Settings", systemImage: "gear")
            }
            .accessibilityLabel("Settings")
        }

        if horizontalSizeClass == .compact {
            DefaultToolbarItem(kind: .search, placement: .bottomBar)
        } else {
            DefaultToolbarItem(kind: .search)
        }

        // Select mode: "Select" turns it on; while it is on, the "…" menu with what can be done and "Done" take the place of "Select" and the + button.
        if selection.isSelecting {
            ToolbarItem(placement: .topBarTrailing) {
                // The title already says how many are selected.
                confirmingDeletion(ProjectSelectionToolbarMenu(context: selectionContext, showsCount: false))
            }
            ToolbarItem(placement: .confirmationAction) {
                ProjectSelectModeButton(selection: selection)
            }
        } else {
            if !documents.isEmpty, !isShowingSearchResults {
                ToolbarItem(placement: .topBarTrailing) {
                    ProjectSelectModeButton(selection: selection)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                addProjectMenu
            }
        }
        #else
        DefaultToolbarItem(kind: .search)

        // What can be done with the selected projects — there only while some are selected.
        if !selection.isEmpty, !isShowingSearchResults {
            ToolbarItem(placement: .primaryAction) {
                confirmingDeletion(ProjectSelectionToolbarMenu(context: selectionContext))
            }
        }

        ToolbarItem(placement: .primaryAction) {
            addProjectMenu
        }
        #endif
    }

    /// Imports started here queue up behind one another, so the menu stays available while they run; only a share-sheet batch still being read holds it back.
    private var addProjectMenu: some View {
        AddProjectMenu(
            isPreparingImport: sharedImports.isPreparing,
            onImportFromPhotos: { showingPhotosPicker = true },
            onImportFromFiles: { showingFilePicker = true }
        )
    }

    // MARK: - Document Actions

    /// Deletes projects — one from its card, or the selection. Everything after the wait happens in one main-actor turn, as stopping an import requires.
    private func deleteDocuments(_ projects: [Document]) {
        let uuids = projects.compactMap(\.uuid)
        Task {
            // Another window may have one of these projects open: it goes back to Home first. (No wait at all when none does.)
            await router.closeWindows(showing: uuids)
            let live = projects.filter(Self.isLive)
            guard !live.isEmpty else { return }

            for document in live {
                // A project that is still importing: stop the reading first (this is how an import is cancelled), then delete it in the same turn.
                pipeline.cancelImport(of: document)
                modelContext.delete(document)
            }
            // Select mode has done what it was entered for (as in Photos).
            if projects.count > 1 || selection.isSelecting { selection.end() }
            do {
                try modelContext.save()
                MultiScanShortcuts.updateAppShortcutParameters()
                // Donations outlive the data they point at unless we prune them.
                ProjectMaintenance.deleteDonations(forProjects: uuids)
            } catch {
                print("Failed to delete projects: \(error)")
            }
        }
    }

    /// "Delete 3 Projects?" — attached to the toolbar's "…" button, which is on screen whenever there is a selection to delete, so that on iPad and iPhone the dialog points at the control the deletion was chosen from (attached to the grid it pointed into the middle of the cards).
    private func confirmingDeletion(_ content: some View) -> some View {
        content
        .confirmationDialog(
            deleteConfirmationTitle,
            isPresented: Binding(get: { !projectsToDelete.isEmpty }, set: { if !$0 { projectsToDelete = [] } }),
            titleVisibility: .visible
        ) {
            // Captured for the action: the request is cleared as the dialog goes away, and which happens first isn't promised (see `PageMenuDialogs`).
            let projects = projectsToDelete
            Button(role: .destructive) {
                projectsToDelete = []
                deleteDocuments(projects)
            } label: {
                if projects.count == 1 {
                    Text("Delete")
                } else {
                    Text("Delete \(projects.count) Projects")
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            deleteConfirmationMessage
        }
    }

    private var deleteConfirmationTitle: Text {
        if projectsToDelete.count == 1, let project = projectsToDelete.first, Self.isLive(project) {
            return Text("Delete \"\(project.name)\"?")
        }
        return Text("Delete \(projectsToDelete.count) Projects?")
    }

    private var deleteConfirmationMessage: Text {
        switch (projectsToDelete.count == 1, iCloudSyncEnabled) {
        case (true, true): Text("Are you sure you want to delete this project? It will also be removed from your other iCloud devices. This cannot be undone.")
        case (true, false): Text("Are you sure you want to delete this project? This cannot be undone.")
        case (false, true): Text("Are you sure you want to delete these projects? They will also be removed from your other iCloud devices. This cannot be undone.")
        case (false, false): Text("Are you sure you want to delete these projects? This cannot be undone.")
        }
    }

    /// Combines the projects, in this order, into the first of them (`ProjectCombiner`).
    private func combine(_ ordered: [Document], named name: String) {
        let uuids = ordered.compactMap(\.uuid)
        Task {
            // A window showing one of them goes back to Home first: a review view holds the page order of the project it shows.
            await router.closeWindows(showing: uuids)
            let live = ordered.filter(Self.isLive)
            do {
                let outcome = try withAnimation { try ProjectCombiner.combine(live, named: name, context: modelContext) }
                selection.end()
                MultiScanShortcuts.updateAppShortcutParameters()
                ProjectMaintenance.deleteDonations(forProjects: outcome.removedProjects)
            } catch {
                combineError = error.localizedDescription
            }
        }
    }

    /// Still in the store. A model that was deleted — and saved — must not be read again: SwiftData traps.
    private static func isLive(_ model: any PersistentModel) -> Bool {
        model.modelContext != nil && !model.isDeleted
    }

    /// Re-encodes every page image of `projects` as HEIC, keeping the smaller of the two — one project after another. Encoding runs on the cooperative pool; the model writes stay here on the main actor.
    private func optimizeImages(for projects: [Document]) {
        guard !isOptimizing else { return }
        isOptimizing = true

        Task {
            defer { isOptimizing = false }
            for document in projects where Self.isLive(document) && !pipeline.isImporting(document) {
                await optimizeImages(of: document)
            }
        }
    }

    private func optimizeImages(of document: Document) async {
        // ⚠️ Each re-encode is a wait, and the project stays usable meanwhile: it can be deleted (Delete… is enabled on its card), a page of it can be deleted, a scan separated or rejoined. So after every wait the model is checked before it is touched — a deleted one traps — and the image is only replaced if it is still the one that was re-encoded.
        var unsaved = 0
        for page in document.unwrappedPages {
            guard Self.isLive(document) else { return }
            guard Self.isLive(page), let imageData = page.imageData else { continue }
            guard let compressed = await PlatformImage.heicReencodingInBackground(imageData),
                  compressed.count < imageData.count else { continue }
            guard Self.isLive(page), page.imageData?.count == imageData.count else { continue }
            page.imageData = compressed
            // Saved as it goes: a long project's re-encoded images otherwise sit in memory as unsaved changes until the last page, and quitting before then throws the work away.
            unsaved += 1
            if unsaved >= 16 {
                try? modelContext.save()
                unsaved = 0
            }
        }
        guard Self.isLive(document) else { return }
        // Scans shared by separated pages are stored once, on their own records.
        for scan in document.unwrappedSharedScans {
            guard Self.isLive(document) else { return }
            guard Self.isLive(scan), let imageData = scan.imageData else { continue }
            guard let compressed = await PlatformImage.heicReencodingInBackground(imageData),
                  compressed.count < imageData.count else { continue }
            guard Self.isLive(scan), scan.imageData?.count == imageData.count else { continue }
            scan.imageData = compressed
        }
        guard Self.isLive(document) else { return }
        document.recalculateStorageSize()
        try? modelContext.save()
    }

    // MARK: - Import Handling

    // The pipeline decides how many projects the input makes (each PDF picked or dropped directly is its own; images and folders share one), creates them one at a time, and reports what it couldn't read — see `ProjectImportPipeline.importProjects(from:)`. Nothing here waits for it.

    private func handleFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            let asksForModel = modelQuestionKey.take()
            Task { await pipeline.importProjects(from: urls, asksForModel: asksForModel) }
        case .failure(let error):
            print("File import error: \(error)")
            pipeline.report(error)
        }
    }

    /// Shows the oldest waiting notice, if the alert is free.
    private func presentNextNotice() {
        guard presentedNotice == nil, !isDismissingNotice else { return }
        presentedNotice = pipeline.notices.first
    }

    private func dismissPresentedNotice() {
        guard let notice = presentedNotice else { return }
        presentedNotice = nil
        pipeline.acknowledge(notice)
        isDismissingNotice = true
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            isDismissingNotice = false
            presentNextNotice()
        }
    }

    /// Every dropped item, not just the first: several PDFs become several projects.
    private func handleDrop(providers: [NSItemProvider]) {
        // Option held as the files were dropped: read now, before the files are loaded.
        let asksForModel = ModelQuestionKey.isHeldNow
        Task {
            let dropped = await DroppedFiles.load(from: providers)
            await pipeline.importProjects(from: dropped.urls, asksForModel: asksForModel)
            dropped.cleanUp()
        }
    }
}

// MARK: - Empty State

struct HomeEmptyState: View {
    var body: some View {
        ContentUnavailableView {
            Label("No Projects", systemImage: "document.viewfinder")
        } description: {
            Text("Choose the + button in the toolbar to start a project from your photos or files.")
        }
    }
}

// MARK: - Projects Grid

struct DocumentsGrid: View {
    let documents: [Document]
    let columns: [GridItem]
    /// Projects on their way, in the order they will be created.
    let placeholders: [ProjectImportPipeline.PendingProject]
    /// The selection and what can be done with it (see `ProjectSelection.swift`).
    let home: HomeSelectionContext
    let onSelect: (Document) -> Void
    let onDelete: (Document) -> Void
    let onOptimize: (Document) -> Void

    #if os(iOS)
    /// ⚠️ RENAME TAP-AWAY (iOS only) — which card is being renamed, shared with every card through the environment. See `HomeRenameTracker` in DocumentCard.swift.
    @State private var renameTracker = HomeRenameTracker()
    #else
    /// The selection rectangle being dragged, if one is.
    @State private var marquee = ProjectMarquee()
    /// The height of the grid's visible area: the grid fills at least that, so the empty space under a short list of projects takes clicks and drags too.
    @State private var visibleHeight: CGFloat = 0
    #endif

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                // Newest first, like the projects themselves: the next project to be created sits right before the existing cards, so its real card appears where its placeholder was.
                ForEach(placeholders.reversed()) { placeholder in
                    NewProjectPlaceholderCard(name: placeholder.name)
                        .transition(.scale(scale: 0.9).combined(with: .opacity))
                }
                ForEach(documents) { document in
                    DocumentGridItem(
                        document: document,
                        home: home,
                        onSelect: onSelect,
                        onDelete: onDelete,
                        onOptimize: onOptimize
                    )
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
                }
            }
            .padding()
            // The placeholders are view state, not a query result, so they need their own animation.
            .animation(.default, value: placeholders)
            #if os(macOS)
            .frame(maxWidth: .infinity, minHeight: visibleHeight, alignment: .top)
            // Behind the cards: a click on empty space ends the selection, a drag from it draws the selection rectangle.
            .background { ProjectMarqueeCatcher(context: home, marquee: marquee) }
            .overlay(alignment: .topLeading) { ProjectMarqueeOverlay(marquee: marquee) }
            #else
            .frame(maxWidth: .infinity, alignment: .top)
            // ⌘-/⇧-tap, dragging across the cards in Select mode, and the pointer's selection rectangle: see `ProjectGridTouchInteractions`.
            .background { ProjectGridTouchInteractions(home: home, isSelecting: home.selection.isSelecting) }
            #endif
            // The cards report their frames in this space (`ProjectGridGeometry`); it scrolls with them.
            .coordinateSpace(.named(ProjectGridGeometry.space))
        }
        #if os(macOS)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height - proxy.safeAreaInsets.top - proxy.safeAreaInsets.bottom
        } action: { height in
            visibleHeight = max(0, height)
        }
        // Escape ends the selection, while something in the grid has the keyboard.
        .onExitCommand { home.selection.clear() }
        #endif
        // Scrolling the projects puts the keyboard away, which ends a rename (DocumentCardName follows its field's focus).
        .scrollDismissesKeyboard(.immediately)
        #if os(iOS)
        // ⚠️ RENAME TAP-AWAY (iOS only): while a project is being renamed, a tap anywhere in the scroll view that no card claims — between and below the cards, in the margins, past the last row, and the empty part of the navigation bar (its large title passes taps through; checked in the simulator) — ends the rename. Taps on a card are handled by the card's own tap gesture (a child's gesture wins over this one), which ends the rename too instead of opening. The bar's buttons and the search field keep working; focusing the search field moves focus, which ends the rename by itself.
        // Attached to the scroll view, not drawn as a layer on top: a covering layer would swallow the drags that scroll the grid and the taps that place the cursor in the name field. A tap gesture leaves scrolling alone. The scroll view already spans the whole window, under the bars and the home indicator (checked in the simulator: its frame is the full screen), so no extra view is needed to reach past the safe area.
        // Always attached, and the tracker is read only inside the action — not in `body`, not as `isEnabled:` — so starting or ending a rename doesn't re-evaluate the grid.
        // ⚠️ Known, and NOT caused by this: choosing "Rename…" within a second or so of a card's context menu opening can leave the menu frozen on screen above the keyboard (a tap elsewhere clears it). Seen in the iOS 27.2 simulator on a second rename after an earlier one had ended — with this feature removed too (the code as committed before it), so don't go looking for it here.
        // When nothing is being renamed the action does nothing (`endRename` only writes when there is a rename to end).
        // Must stay *before* `renameSuggestionsOverlay()`: the suggestion capsules are drawn by that overlay, and a tap on one has to choose the name, not end the rename.
        .onTapGesture { renameTracker.endRename() }
        .environment(renameTracker)
        #endif
        // The names suggested while a card is being renamed, drawn above the grid — see RenameSuggestions.swift.
        .renameSuggestionsOverlay()
    }
}

struct DocumentGridItem: View {
    let document: Document
    let home: HomeSelectionContext
    let onSelect: (Document) -> Void
    let onDelete: (Document) -> Void
    let onOptimize: (Document) -> Void

    private let pipeline = ProjectImportPipeline.shared

    var body: some View {
        // Only whether there is an import is read here; its progress is read inside the card's thumbnail, so a page being read doesn't re-evaluate the card.
        let activity = pipeline.activity(for: document)
        let id = document.persistentModelID
        let isSelected = home.selection.contains(id)
        let isSelecting = home.selection.isSelecting
        let geometry = home.geometry

        DocumentCard(
            document: document,
            activity: activity,
            onOpen: { onSelect(document) },
            onDelete: { onDelete(document) },
            onOptimize: { onOptimize(document) },
            home: home,
            isSelected: isSelected,
            isSelecting: isSelecting
        )
        // Where the card is, for selection rectangles and drags across the cards.
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(ProjectGridGeometry.space))
        } action: { frame in
            geometry.setFrame(frame, for: id)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(accessibilityHint(isImporting: activity != nil, isSelecting: isSelecting))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default) {
            if isSelecting {
                home.choose(document, modifiers: [])
            } else {
                onSelect(document)
            }
        }
    }

    private func accessibilityHint(isImporting: Bool, isSelecting: Bool) -> Text {
        if isSelecting { return Text("Selects this project") }
        return isImporting ? Text("Importing. Activate to open the pages that are ready.") : Text("Activate to open project")
    }

    private var accessibilityLabel: String {
        let emoji = document.emoji ?? ""
        let emojiPrefix = emoji.isEmpty ? "" : "\(emoji), "
        let pageCount = document.totalPages == 1
            ? String(localized: "1 page")
            : String(localized: "\(document.totalPages) pages")
        // One read of the pages' small columns for both figures (each of `lastModifiedDate` and `completionPercentage` reads the pages on its own).
        let pages = document.lightweightPages()
        let modified = [pages.lazy.map(\.lastModified).max(), document.lastModified, document.createdAt].compactMap { $0 }.max() ?? document.createdAt
        let dateString = modified.formatted(date: .abbreviated, time: .shortened)
        let percentage = document.totalPages > 0 ? Int(Double(pages.count(where: \.isDone)) / Double(document.totalPages) * 100) : 0

        return String(localized: "\(emojiPrefix)\(document.name), \(pageCount), \(percentage.formatted(.percent)) reviewed, last modified \(dateString)", comment: "VoiceOver label for a project card: emoji, name, page count, percent reviewed, last-modified date")
    }
}

/// Projects a sheet is up for (Combine Projects, an export of several). Identifiable so each request presents once.
struct ProjectGroup: Identifiable {
    let id = UUID()
    let projects: [Document]

    init(_ projects: [Document]) {
        self.projects = projects
    }
}

/// What the menu bar can do with Home's selection (`FocusedValues.homeSelection`, read by `MultiScanCommands`). Present whenever Home is the window in front.
struct HomeSelectionCommands {
    let selectedCount: Int
    /// How many projects Home lists.
    let projectCount: Int
    let selectAll: () -> Void
    let deselectAll: () -> Void
    let export: () -> Void
    let combine: () -> Void
    let delete: () -> Void
}

struct NewProjectPlaceholderCard: View {
    /// The project's name when it is already known (a PDF waiting for its turn); otherwise "New Project".
    var name: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.gray.opacity(0.1))

                ProgressView()
                    .controlSize(.large)
            }
            .aspectRatio(8.5/11, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            Group {
                if let name {
                    Text(verbatim: name)
                } else {
                    Text("New Project")
                }
            }
            .font(.headline)
            .foregroundStyle(.primary)
            .lineLimit(1)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(name.map { Text("Preparing \($0)", comment: "VoiceOver label for a project that is waiting to be imported; placeholder is the project name") } ?? Text("Preparing new project"))
    }
}

// MARK: - Toolbar

struct AddProjectMenu: View {
    let isPreparingImport: Bool
    let onImportFromPhotos: () -> Void
    let onImportFromFiles: () -> Void

    var body: some View {
        Menu {
            Button("Import from Photos…", systemImage: "photo.on.rectangle") {
                onImportFromPhotos()
            }
            Button("Import from Files…", systemImage: "folder") {
                onImportFromFiles()
            }
        } label: {
            Label("Start Project", systemImage: "plus")
                .labelStyle(.iconOnly)
        }
        .menuIndicator(.hidden)
        .disabled(isPreparingImport)
        .help(isPreparingImport ? "Preparing import" : "Start a new project")
        .accessibilityLabel(isPreparingImport ? "Preparing import" : "Start Project")
        .accessibilityHint(isPreparingImport ? "Import in progress" : "Start a project using imported images from your photos or files")
    }
}

// MARK: - Accessibility Side Effects

/// Isolates the read of `pipeline.progress`
private struct OCRProgressAnnouncer: ViewModifier {
    private let pipeline = ProjectImportPipeline.shared
    @State private var hasAnnouncedHalfway = false

    func body(content: Content) -> some View {
        content
            .onChange(of: pipeline.progress) { oldValue, newValue in
                // Progress dropping means a new import started — re-arm.
                if newValue < oldValue {
                    hasAnnouncedHalfway = false
                }
                // Announce when progress crosses 50%
                if !hasAnnouncedHalfway && oldValue < 0.5 && newValue >= 0.5 {
                    hasAnnouncedHalfway = true
                    AccessibilityNotification.Announcement(String(localized: "Processing is \(50.formatted(.percent)) done.", comment: "VoiceOver announcement when OCR progress passes the halfway point")).post()
                }
            }
    }
}

#Preview("English") {
    HomeView(onDocumentSelected: { _ in })
        .modelContainer(previewContainer())
        .environment(AppRouter.shared)
        .environment(\.locale, Locale(identifier: "en"))
}

#Preview("es-419") {
    HomeView(onDocumentSelected: { _ in })
        .modelContainer(previewContainer())
        .environment(AppRouter.shared)
        .environment(\.locale, Locale(identifier: "es-419"))
}
