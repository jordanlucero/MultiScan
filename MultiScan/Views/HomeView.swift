import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import PhotosUI

struct HomeView: View {
    /// App-wide search, as this window has it (`HomeSearch`).
    @Binding var search: HomeSearch
    var onDocumentSelected: (Document) -> Void

    @Environment(\.modelContext) private var modelContext
    @Environment(AppRouter.self) private var router
    @Environment(\.routerWindow) private var window
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #endif
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    @Environment(\.scenePhase) private var scenePhase
    /// Sorted by the store, not per body evaluation. Changes to the list (create, delete, sync) arrive animated, so the grid's cards slide into place.
    @ProjectsInStore private var library

    /// Without what was deleted a moment ago: a deleted model can't be read.
    private var documents: [Document] {
        library.projects.filter(\.isLive)
    }

    /// Shared import → OCR → project pipeline (also driven by the "Start New Project" intent).
    private let pipeline = ProjectImportPipeline.shared

    /// The search field has the keyboard.
    @FocusState private var isSearchFieldFocused: Bool

    // Import state
    @State private var showingFilePicker = false
    @State private var showingPhotosPicker = false
    @State private var selectedPhotos: [PhotosPickerItem] = []
    /// Whether Option was held as this import was started: the user is then asked which model reads it, whatever is remembered or set.
    @State private var modelQuestionKey = ModelQuestionKey()

    // UI state
    /// The import notice on screen. Taken out of the pipeline's queue, so that a second window on Home doesn't show it too, and held here: an alert bound straight to "the first waiting notice" showed the first and silently dropped the next (seen in the simulator with two unreadable PDFs) — the next one must not be presented until the previous alert has left the screen.
    @State private var presentedNotice: ProjectImportPipeline.ImportNotice?
    /// An alert was just dismissed and is still animating away.
    @State private var isDismissingNotice = false
    @State private var isDragOver = false

    // Selecting several projects (see ProjectSelection.swift)
    /// The projects selected for a command to act on together. Session state: gone when a project is opened.
    @State private var selection = ProjectSelection()
    /// Where the grid's cards are, for selection rectangles and drags.
    @State private var gridGeometry = ProjectGridGeometry()
    /// The projects the Combine sheet is up for.
    @State private var combineRequest: ProjectGroup?
    /// What Combine was chosen for in that sheet, until the sheet has gone. Started while it was still closing, a combination that failed at once asked for its alert too early to be sure it would be shown.
    @State private var confirmedCombination: (projects: [Document], name: String)?
    /// The projects the export panel is up for (several; one project's panel is its card's).
    @State private var exportRequest: ProjectGroup?
    #if os(iOS)
    /// The project whose options are up. (The Mac has a window for them.)
    @State private var optionsRequest: ProjectGroup?
    /// That sheet, to the router: it has to let go of a project that is about to be deleted, in another window perhaps (`AppRouter.closeWindows`).
    @State private var optionsSheetID = UUID()
    #endif
    /// The project Digest was opened for (View ▸ Read in Digest). Kept until the sheet has gone, so that it doesn't go blank while it closes.
    @State private var digestProject: Document?
    @State private var showDigest = false
    /// The projects the delete confirmation asks about.
    @State private var projectsToDelete: [Document] = []
    /// The projects the Optimize Images confirmation asks about.
    @State private var projectsToOptimize: [Document] = []
    @State private var combineError: String?
    @State private var deleteError: String?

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
        search.isPresented && !search.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
                options: openOptions,
                export: { projects in
                    guard !projects.isEmpty else { return }
                    exportRequest = ProjectGroup(projects)
                },
                combine: { projects in
                    guard projects.count > 1 else { return }
                    combineRequest = ProjectGroup(projects)
                },
                optimize: { projects in projectsToOptimize = projects },
                delete: { projects in projectsToDelete = projects }
            )
        )
    }

    /// What the menu bar does on Home (`MultiScanCommands`).
    private var selectionCommands: HomeSelectionCommands {
        let context = selectionContext
        // Project Options and Digest are about one project.
        let onlyProject = isShowingSearchResults || selection.count != 1 || isPresenting ? nil : context.selectedDocuments.first
        return HomeSelectionCommands(
            selectedCount: isShowingSearchResults ? 0 : selection.count,
            projectCount: isShowingSearchResults ? 0 : documents.count,
            selectAll: { withAnimation { context.selectAll() } },
            deselectAll: { context.selection.clear() },
            openOptions: onlyProject.map { project in { context.actions.options(project) } },
            export: { context.actions.export(context.selectedDocuments) },
            readInDigest: onlyProject.map { project in
                {
                    digestProject = project
                    showDigest = true
                }
            },
            combine: { context.actions.combine(context.selectedDocuments) },
            delete: { context.actions.delete(context.selectedDocuments) }
        )
    }

    private func openOptions(of project: Document) {
        guard project.isLive else { return }
        #if os(macOS)
        ProjectOptionsWindow.open(project, pane: nil, with: openWindow)
        #else
        optionsRequest = ProjectGroup([project])
        router.optionsWindow(optionsSheetID, isAbout: project.uuid)
        #endif
    }

    private var isShowingProjectOptions: Bool {
        #if os(iOS)
        optionsRequest != nil
        #else
        false
        #endif
    }

    /// Home has a sheet, a picker or a dialog up. (A card's own export panel and delete question are the card's, and not known here.)
    private var isPresenting: Bool {
        #if os(iOS)
        if showingSettings || isShowingProjectOptions { return true }
        #endif
        if !projectsToDelete.isEmpty || !projectsToOptimize.isEmpty { return true }
        return combineRequest != nil || exportRequest != nil || showDigest || showingFilePicker || showingPhotosPicker
            || presentedNotice != nil || combineError != nil || deleteError != nil || pipeline.engineRequest != nil
    }

    /// Whether Digest covers the whole screen, as it does over a project (`DigestPresentation`).
    private var isCompact: Bool {
        #if os(iOS)
        horizontalSizeClass == .compact
        #else
        false
        #endif
    }

    /// Edit ▸ Search. Presenting the search gives its field the keyboard only the first time; one that is presented already, with the keyboard somewhere in the results, has to be asked for it (macOS 27.4).
    ///
    /// `nil` while something Home has put up covers the field.
    private var focusSearch: (() -> Void)? {
        guard !isPresenting else { return nil }
        // Only what it needs, and not this view: the menu bar keeps it.
        return { [search = $search, isSearchFieldFocused = $isSearchFieldFocused] in
            search.wrappedValue.isPresented = true
            isSearchFieldFocused.wrappedValue = true
        }
    }

    private var homeContent: some View {
        Group {
            if isShowingSearchResults {
                SearchResultsView(term: search.text.trimmingCharacters(in: .whitespacesAndNewlines))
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
                    onOptimize: { document in ImageOptimizer.shared.optimize([document]) },
                    onCancel: cancel
                )
            }
        }
        // A selection names projects that are there to be seen: one that is deleted (here, or on another device) leaves it, and the search results replacing the grid end it.
        .onChange(of: documents.map(\.persistentModelID)) { _, ids in
            selection.prune(to: Set(ids))
            if documents.isEmpty { selection.end() }
            // A sheet about projects that are all gone has nothing left to be about.
            for request in [$combineRequest, $exportRequest] {
                if let group = request.wrappedValue, !group.projects.contains(where: { ids.contains($0.persistentModelID) }) { request.wrappedValue = nil }
            }
            #if os(iOS)
            if let optionsRequest, !optionsRequest.projects.contains(where: { ids.contains($0.persistentModelID) }) { self.optionsRequest = nil }
            #endif
            if let digestProject, !ids.contains(digestProject.persistentModelID) { showDigest = false }
        }
        .onChange(of: isShowingSearchResults) { _, searching in
            if searching { selection.end() }
        }
        .focusedSceneValue(\.homeSelection, selectionCommands)
        .focusedSceneValue(\.focusSearch, focusSearch)
        .sheet(item: $combineRequest, onDismiss: combineAsConfirmed) { group in
            CombineProjectsSheet(projects: group.projects) { ordered, name in
                confirmedCombination = (ordered, name)
            }
        }
        .sheet(item: $exportRequest) { group in
            ExportPanelView(projects: group.projects)
        }
        #if os(iOS)
        .onChange(of: router.closingProjects) { _, closing in
            guard let project = optionsRequest?.projects.first, !project.isLive || project.uuid.map(closing.contains) == true else { return }
            optionsRequest = nil
        }
        .onDisappear { router.optionsWindow(optionsSheetID, isAbout: nil) }
        .sheet(item: $optionsRequest, onDismiss: { router.optionsWindow(optionsSheetID, isAbout: nil) }) { group in
            // Another device can have deleted it: the sheet is empty then while it closes.
            if let project = group.projects.first, project.isLive {
                ProjectOptionsSheetView(document: project, pane: nil)
            }
        }
        #endif
        .modifier(DigestPresentation(isPresented: $showDigest, isCompact: isCompact, onDismiss: { digestProject = nil }) { [digestProject] in
            if let digestProject { DigestView(document: digestProject) }
        })
        .alert("Couldn’t Combine Projects", isPresented: Binding(get: { combineError != nil }, set: { if !$0 { combineError = nil } })) {
            Button("OK") { }
        } message: {
            Text(combineError ?? "")
        }
        .alert("Couldn’t Delete", isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })) {
            Button("OK") { }
        } message: {
            Text(deleteError ?? "")
        }
        .onDrop(of: DroppedFiles.acceptedTypes, isTargeted: $isDragOver) { providers in
            handleDrop(providers: providers)
            return true
        }
        .photoPagesPicker(isPresented: $showingPhotosPicker, selection: $selectedPhotos)
        .fileImporter(
            isPresented: $showingFilePicker,
            allowedContentTypes: ProjectImportPipeline.fileTypes,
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
        .onChange(of: scenePhase) {
            // One that came while this window was in the background.
            presentNextNotice()
        }
        .onChange(of: router.dialogWindow) {
            // The user has come to this window, or left another that was to show it.
            presentNextNotice()
        }
        // Ends with the view: a Home that is gone must not take a notice out of the queue.
        .task(id: isDismissingNotice) {
            guard isDismissingNotice else { return }
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            isDismissingNotice = false
            presentNextNotice()
        }
        // The cards' figures are kept up to date while someone sees them.
        .onAppear { library.homeAppeared() }
        .onDisappear { library.homeDisappeared() }
        .onDisappear {
            // Home was replaced while the notice was up, or before it could come up.
            guard let notice = presentedNotice else { return }
            presentedNotice = nil
            pipeline.putBack(notice)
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
        // "Which model should read this?" — when Settings says to ask. (Project Options asks by itself.)
        .engineChoicePrompt(isActive: !isShowingProjectOptions)
        // App-wide search: projects by name, pages by recognized text. The system `searchInApp` intent lands here with the field presented and populated.
        .searchable(
            text: $search.text,
            isPresented: $search.isPresented,
            prompt: Text("Search")
        )
        .searchFocused($isSearchFieldFocused)
        .toolbar { toolbarContent }
    }

    /// Grid columns: fixed 2 on portrait compact size classes, adaptive everywhere else. Half as many at the accessibility text sizes, where a card needs the width for its name.
    private var gridColumns: [GridItem] {
        #if os(iOS)
        let isLargeText = dynamicTypeSize.isAccessibilitySize
        if horizontalSizeClass == .compact && verticalSizeClass == .regular {
            return Array(repeating: GridItem(.flexible(), spacing: 24, alignment: .top), count: isLargeText ? 1 : 2)
        }
        if isLargeText {
            return [GridItem(.adaptive(minimum: 320, maximum: 420), spacing: 24, alignment: .top)]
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
                confirmingCommands(ProjectSelectionToolbarMenu(context: selectionContext, showsCount: false))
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
                confirmingCommands(ProjectSelectionToolbarMenu(context: selectionContext))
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

    /// Deletes projects — one from its card, or the selection (`ProjectMaintenance.delete`).
    private func deleteDocuments(_ projects: [Document]) {
        Task {
            do {
                _ = try await ProjectMaintenance.delete(projects, context: modelContext)
                // Select mode has done what it was entered for (as in Photos).
                if projects.count > 1 || selection.isSelecting { selection.end() }
                MultiScanShortcuts.updateAppShortcutParameters()
            } catch {
                deleteError = error.localizedDescription
            }
        }
    }

    /// The questions asked before the selected projects are deleted ("Delete 3 Projects?") or their images optimized — attached to the toolbar's "…" button, which is on screen whenever there is a selection to delete, so that on iPad and iPhone the dialog points at the control the command was chosen from (attached to the grid it pointed into the middle of the cards).
    private func confirmingCommands(_ content: some View) -> some View {
        // Captured for the action, like the projects below.
        let toOptimize = projectsToOptimize
        return content
        .optimizeImagesConfirmation(isPresented: Binding(get: { !projectsToOptimize.isEmpty }, set: { if !$0 { projectsToOptimize = [] } })) {
            ImageOptimizer.shared.optimize(toOptimize)
        }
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
        if projectsToDelete.count == 1, let project = projectsToDelete.first, project.existsInStore {
            return Text("Delete \"\(project.name)\"?")
        }
        return Text("Delete \(projectsToDelete.count) Projects?")
    }

    private var deleteConfirmationMessage: Text {
        switch (projectsToDelete.count == 1, AppModelContainer.isSyncing) {
        case (true, true): Text("Are you sure you want to delete this project? It will also be removed from your other iCloud devices. This can’t be undone.")
        case (true, false): Text("Are you sure you want to delete this project? This can’t be undone.")
        case (false, true): Text("Are you sure you want to delete these projects? They will also be removed from your other iCloud devices. This can’t be undone.")
        case (false, false): Text("Are you sure you want to delete these projects? This can’t be undone.")
        }
    }

    /// The Combine sheet has gone: does what was chosen in it, if anything was.
    private func combineAsConfirmed() {
        guard let confirmed = confirmedCombination else { return }
        confirmedCombination = nil
        combine(confirmed.projects, named: confirmed.name)
    }

    /// Combines the projects, in this order, into the first of them (`ProjectCombiner`).
    private func combine(_ ordered: [Document], named name: String) {
        Task {
            // A window showing one of them goes back to Home first: a review view holds the page order of the project it shows.
            await router.closeWindows(showing: ordered.filter(\.existsInStore).compactMap(\.uuid))
            do {
                // All of them, one that has just been deleted elsewhere included: the combiner then says so and combines nothing.
                let outcome = try withAnimation { try ProjectCombiner.combine(ordered, named: name, context: modelContext) }
                selection.end()
                MultiScanShortcuts.updateAppShortcutParameters()
                ProjectMaintenance.deleteDonations(forProjects: outcome.removedProjects)
            } catch {
                combineError = error.localizedDescription
            }
        }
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

    /// Cancel on a placeholder card. Without a question: nothing has been made yet, and the files are where they were, unless the user has moved or deleted them since.
    private func cancel(_ pending: ProjectImportPipeline.PendingProject) {
        guard pipeline.cancelPending(pending.id) else { return }
        // The card is gone, and VoiceOver with it is somewhere else.
        AccessibilityNotification.Announcement(String(localized: "Import canceled", comment: "VoiceOver announcement after Cancel on a project that was waiting to be imported")).post()
    }

    /// Shows the oldest waiting notice, if the alert is free, and takes it out of the queue: with two windows on Home, one of them shows it. Not a window in the background, where nobody would see it.
    private func presentNextNotice() {
        guard presentedNotice == nil, !isDismissingNotice, scenePhase != .background, router.showsNotices(in: window), let notice = pipeline.notices.first else { return }
        pipeline.acknowledge(notice)
        presentedNotice = notice
    }

    private func dismissPresentedNotice() {
        guard presentedNotice != nil else { return }
        presentedNotice = nil
        // The next one is shown by the task in `homeContent`, once this alert has left the screen.
        isDismissingNotice = true
    }

    /// Every dropped item, not just the first: several PDFs become several projects.
    private func handleDrop(providers: [NSItemProvider]) {
        // Option held as the files were dropped: read now, before the files are loaded.
        let asksForModel = ModelQuestionKey.isHeldNow
        // Asked for now: once the drop's closure has returned, the system no longer gives out what was dropped.
        let delivery = DroppedFiles.begin(loading: providers)
        Task {
            let dropped = await delivery.finished()
            pipeline.report(dropped.failures)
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
    let onCancel: (ProjectImportPipeline.PendingProject) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The card that has the keyboard, for the arrow keys.
    @State private var gridFocus = ProjectGridFocus()

    #if os(iOS)
    /// ⚠️ RENAME TAP-AWAY (iOS only) — which card is being renamed, shared with every card through the environment. See `HomeRenameTracker` in DocumentCard.swift.
    @State private var renameTracker = HomeRenameTracker()
    #else
    /// The selection rectangle being dragged, if one is.
    @State private var marquee = ProjectMarquee()
    /// The height of the grid's visible area: the grid fills at least that, so the empty space under a short list of projects takes clicks and drags too.
    @State private var visibleHeight: CGFloat = 0
    #endif

    /// How a card comes and goes. With Reduce Motion it only fades.
    private var cardTransition: AnyTransition {
        reduceMotion ? .opacity : .scale(scale: 0.9).combined(with: .opacity)
    }

    var body: some View {
        ScrollViewReader { proxy in
            grid
                .modifier(ProjectGridArrowKeys(focus: gridFocus, home: home, placeholders: placeholders.count, spacing: columns.first?.spacing ?? 0, scroll: proxy))
        }
        // The names suggested while a card is being renamed, drawn above the grid — see RenameSuggestions.swift.
        .renameSuggestionsOverlay()
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                // Newest first, like the projects themselves: the next project to be created sits right before the existing cards, so its real card appears where its placeholder was.
                ForEach(placeholders.reversed()) { placeholder in
                    NewProjectPlaceholderCard(name: placeholder.name, onCancel: placeholder.canBeCancelled ? { onCancel(placeholder) } : nil)
                        .transition(cardTransition)
                }
                ForEach(documents) { document in
                    DocumentGridItem(
                        document: document,
                        home: home,
                        gridFocus: gridFocus,
                        onSelect: onSelect,
                        onDelete: onDelete,
                        onOptimize: onOptimize
                    )
                    .transition(cardTransition)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { home.geometry.gridWidth = $0 }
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
    }
}

struct DocumentGridItem: View {
    let document: Document
    let home: HomeSelectionContext
    let gridFocus: ProjectGridFocus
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
            gridFocus: gridFocus,
            isSelected: isSelected,
            isSelecting: isSelecting
        )
        // Where the card is, for selection rectangles and drags across the cards.
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(ProjectGridGeometry.space))
        } action: { frame in
            geometry.setFrame(frame, for: id)
        }
        .onAppear { geometry.cardAppeared(id) }
        .onDisappear { geometry.cardDisappeared(id) }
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
    /// `nil` unless exactly one project is selected, and while Home has something else up.
    let openOptions: (() -> Void)?
    let export: () -> Void
    /// `nil` in the same cases as `openOptions`.
    let readInDigest: (() -> Void)?
    let combine: () -> Void
    let delete: () -> Void
}

/// A project that is on its way: waiting for its turn, or having its files read.
struct NewProjectPlaceholderCard: View {
    /// The project's name when it is already known (a PDF waiting for its turn); otherwise "New Project".
    var name: String?
    /// Calls the import off. `nil` where that can't be done here (`PendingProject.canBeCancelled`).
    var onCancel: (() -> Void)?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.gray.opacity(0.1))
                    .accessibilityHidden(true)

                VStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.large)
                        .accessibilityHidden(true)

                    if let onCancel {
                        Button(action: onCancel) {
                            Text("Cancel")
                                .font(.callout)
                            #if os(iOS)
                                // Large enough for a finger; it looks no larger.
                                .frame(minWidth: 64, minHeight: 44)
                                .contentShape(Rectangle())
                            #endif
                        }
                        .buttonStyle(.borderless)
                    }
                }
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
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            .accessibilityLabel(name.map { Text("Preparing \($0)", comment: "VoiceOver label for a project that is waiting to be imported; placeholder is the project name") } ?? Text("Preparing new project"))
            .accessibilityActions {
                if let onCancel { Button("Cancel", action: onCancel) }
            }
            // Before the button, which is above it.
            .accessibilitySortPriority(1)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .contextMenu {
            if let onCancel {
                Button("Cancel", systemImage: "xmark", action: onCancel)
            }
        }
        // Not merged into one element: the button would become what activating the card does.
        .accessibilityElement(children: .contain)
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

#Preview("English") {
    HomeView(search: .constant(HomeSearch()), onDocumentSelected: { _ in })
        .modelContainer(previewContainer())
        .environment(AppRouter.shared)
        .environment(\.locale, Locale(identifier: "en"))
}

#Preview("es-419") {
    HomeView(search: .constant(HomeSearch()), onDocumentSelected: { _ in })
        .modelContainer(previewContainer())
        .environment(AppRouter.shared)
        .environment(\.locale, Locale(identifier: "es-419"))
}
