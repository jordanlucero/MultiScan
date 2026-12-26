//
//  SlideGridView.swift
//  MultiScan
//
//  Searchable page grid presented as a sheet in the compact (iPhone) layout.
//
//  While the project is being imported into, the bottom bar carries an **Import Status** button (spinner + label) that goes back to the status view — a toolbar item, not a cell of the grid, for the same reason the sidebar pins its entry outside the list. Pages waiting to be read show a spinner beside their label.
//
//  **Selecting several pages**: "Select" in the top bar turns on Select mode (`NavigationState.selection`, see `PageSelection.swift`). A tap then selects a page instead of going to it, the title counts the selection, and `PageSelectionBar` is pinned under the grid with what can be done — the same bar the thumbnail sidebar shows on iPad. Dragging a selected page moves the whole selection. The mode ends with Done, and with the sheet.
//
//  2.0: feature parity with the thumbnail sidebar — the grid filters by review status and by chapter (`NavigationState.activeStatusFilter` and `chapterFilter` — the project's own, so the sidebar and the grid always agree) as well as by text (`activeSearchText`, also the project's: Previous/Next go on honoring the search when the sheet is gone, and the field shows it when the sheet is back), and shows pages in the same collapsible chapter sections (`ChapterSectionHeader` — the same header, with its review badge and its title typed in place — fold state shared through `NavigationState.collapsedChapters`) with the same collection-aware drag reordering (see `ThumbnailPageList`). The search field sits in the bottom bar with the status filter next to it (`DefaultToolbarItem(kind: .search, placement: .bottomBar)` + a `ToolbarItem` — the iOS 26 Mail/Messages arrangement), so the sheet's top bar keeps just the title and the add/done actions.
//

#if os(iOS)
import SwiftUI
import SwiftData
import PhotosUI
import UniformTypeIdentifiers

struct SlideGridView: View {
    let document: Document
    let navigationState: NavigationState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Pages are being added to the project: a spinner is pinned to the bottom of the grid.
    var isAddingPages = false

    /// Callbacks for adding pages, at a place in the project (nil = at the end).
    let onAddPhotos: (_ insertion: PageInsertion?, _ items: [PhotosPickerItem]) -> Void
    let onAddFiles: (_ insertion: PageInsertion?, _ urls: [URL]) -> Void
    /// The file browser failed. The review view says so, once this sheet is gone.
    let onAddFailed: (any Error) -> Void
    /// What the page menus can ask the review view to do. See `menuActions`.
    var actions = PageActions()

    /// What the cells' context menus have asked for (delete confirmation, printed-number alert, share).
    @State private var menuRequests = PageMenuRequests()
    private let pipeline = ProjectImportPipeline.shared
    @State private var selectedPhotos: [PhotosPickerItem] = []
    @State private var showPhotoPicker = false
    @State private var showFileImporter = false

    @FocusState private var isSearchFieldFocused: Bool

    /// Tracks where new pages should be inserted (nil = append to end)
    @State private var insertion: PageInsertion?

    /// Every draft illustration, in one query, as in `ThumbnailPageList`.
    @Query(filter: #Predicate<PageCapture> { $0.isDraft }) private var draftCaptures: [PageCapture]

    /// One less at the accessibility text sizes: in a third of an iPhone's width the pages' names were cut off.
    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 12), count: dynamicTypeSize.isAccessibilitySize ? 2 : 3)
    }

    /// The context-menu actions for a cell. The pickers are presented from inside this sheet, so inserting stays local and hands the result up. Everything else is for the review view, which can't present anything while this sheet is up (iOS presents one sheet per host): the grid dismisses itself and hands the action over when it is gone.
    private var menuActions: PageActions {
        PageActions(isPerformingOperation: actions.isPerformingOperation) { action in
            switch action {
            case .insertFromPhotos(let place):
                insertion = place
                showPhotoPicker = true
            case .insertFromFiles(let place):
                insertion = place
                showFileImporter = true
            default:
                dismiss()
                Task {
                    try? await Task.sleep(for: .milliseconds(350))
                    actions.perform(action)
                }
            }
        }
    }

    var body: some View {
        // Sorted and named once per body evaluation, as in `ThumbnailSidebar`.
        let sortedPages = document.sortedPages
        let labels = navigationState.pageLabels(of: document)
        let sections = navigationState.listedSections(of: document, sortedPages: sortedPages, labels: labels)
        let pages = sections.flatMap(\.pages)
        let pagesWithDrafts = Set(draftCaptures.compactMap { $0.page?.persistentModelID })
        let collapsed = navigationState.collapsedChapters
        let cellActions = PageListActions(navigationState: navigationState, sortedPages: sortedPages)
        let activity = pipeline.activity(for: document)
        // Counted over the whole project: a filter must not make a chapter look reviewed.
        let reviewProgress = ChapterSections.reviewProgress(for: sortedPages)
        let selectedIDs = navigationState.selection.ids
        let isSelecting = navigationState.selection.isSelecting
        let isReorderEnabled = !navigationState.isFilterActive && activity == nil

        NavigationStack {
            ScrollViewReader { proxy in
            ScrollView {
                let currentPageNumber = navigationState.currentPageNumber

                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(sections) { section in
                        Section {
                            if !section.isFolded(in: collapsed) {
                                ForEach(section.pages) { page in
                                    Button {
                                        // In Select mode a tap selects; otherwise it goes to the page, and the grid has done its job.
                                        navigationState.choosePage(page)
                                        if !isSelecting { dismiss() }
                                    } label: {
                                        SlideGridCell(
                                            page: page,
                                            isSelected: currentPageNumber == page.pageNumber,
                                            label: labels[page.pageNumber],
                                            hasDraftCaptures: pagesWithDrafts.contains(page.persistentModelID),
                                            activity: activity,
                                            isInSelection: selectedIDs.contains(page.persistentModelID),
                                            showsSelectionMark: isSelecting
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .modifier(cellActions.actions(for: page, isOnScreen: currentPageNumber == page.pageNumber))
                                    .pageContextMenu(for: page, in: document, navigationState: navigationState, actions: menuActions, requests: menuRequests)
                                }
                                .reorderable(collectionID: section.id)
                            }
                        } header: {
                            if section.title != nil {
                                ChapterSectionHeader(
                                    section: section,
                                    progress: reviewProgress[section.id] ?? ChapterReviewProgress(),
                                    navigationState: navigationState
                                )
                            }
                        }
                    }
                }
                .padding()
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: navigationState.pageOrderVersion)
                .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: collapsed)
                .reorderContainer(for: Page.self, in: PersistentIdentifier.self, isEnabled: isReorderEnabled) { difference in
                    let targetID: PersistentIdentifier?
                    switch difference.destination.position {
                    case .before(let id): targetID = id
                    case .end: targetID = nil
                    }
                    navigationState.applyReorder(of: difference.sources, toChapter: difference.destination.collectionID, before: targetID)
                }
                // A drag that starts on a selected page takes the selection along.
                .pageSelectionDrag(navigationState: navigationState, isEnabled: isReorderEnabled)

                if pages.isEmpty {
                    if navigationState.isFilterActive {
                        NoMatchingPagesView(navigationState: navigationState)
                            .padding(.top, 40)
                    } else if activity != nil {
                        // A project opened in the first moments of its import: the pages are on their way in. (Not "No Results" — nothing was searched for.)
                        AddingPagesIndicator()
                            .padding(.top, 40)
                    }
                }
            }
            // The names suggested for a chapter title being typed (`ChapterTitleField`).
            .renameSuggestionsOverlay()
            // A chapter being named: from a cell's menu here, or from the review view's Chapter tool, which opens this sheet for it (there is no other place on iPhone to type a chapter's title in).
            .onChange(of: navigationState.chapterBeingTitled, initial: true) { _, chapter in
                guard let chapter else { return }
                // The page isn't in this project any more.
                guard pages.contains(where: { $0.persistentModelID == chapter }) else {
                    navigationState.endTitlingChapter()
                    return
                }
                if navigationState.revealsChapterBeingTitled {
                    withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(chapter, anchor: .center) }
                }
            }
            .onAppear {
                // Open at the current page, even if its chapter was folded earlier — or at the chapter being named, just above.
                navigationState.revealCurrentPage()
                guard navigationState.chapterBeingTitled == nil, let page = navigationState.currentPage else { return }
                // A moment later: the cells of a chapter that has just been unfolded aren't there yet. To the top, because the sheet hasn't got its height yet either: centered, the page came out behind the search field (iOS 27.3).
                Task { proxy.scrollTo(page.persistentModelID, anchor: .top) }
            }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if isAddingPages {
                    AddingPagesIndicator()
                        .transition(.pinnedBar(from: .bottom, reduceMotion: reduceMotion))
                }
            }
            .animation(.default, value: isAddingPages)
            // Select mode's bar: what can be done with the selected pages.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if isSelecting {
                    PageSelectionBar(document: document, navigationState: navigationState, actions: menuActions, requests: menuRequests)
                        .transition(.pinnedBar(from: .bottom, reduceMotion: reduceMotion))
                }
            }
            .animation(.default, value: isSelecting)
            // A selected page the grid stops showing (a filter, a search, a deletion, its chapter folded) stops being selected.
            .onChange(of: navigationState.listedPageIDs(in: sections)) { _, visible in
                navigationState.pruneSelection(toVisible: Set(visible))
            }
            // The selection doesn't outlive the grid: nothing else on iPhone shows it.
            .onDisappear { navigationState.selection.end() }
            .announcesFilterChanges(of: document, navigationState: navigationState)
            .pageMenuDialogs(menuRequests, navigationState: navigationState)
            // The "which model?" question for pages added from this sheet: it is the frontmost presenter while it is up.
            .engineChoicePrompt()
            // And the question before the pages of a project that hasn't arrived completely are changed.
            .incompleteProjectQuestion(for: navigationState)
            .searchable(text: Bindable(navigationState).activeSearchText, prompt: "Search")
            .searchFocused($isSearchFieldFocused)
            // Edit ▸ Search opens the grid for its field (a narrow iPad window).
            .modifier(SearchFieldRequest(navigationState: navigationState, isFocused: $isSearchFieldFocused))
            .navigationTitle(isSelecting ? selectionTitle(count: selectedIDs.count) : Text("Pages"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // While pages are being selected the top bar is about the selection: Done ends it, and adding pages and closing the grid wait.
                if !isSelecting {
                    ToolbarItem(placement: .navigation) {
                        Menu {
                            Button {
                                insertion = nil
                                showPhotoPicker = true
                            } label: {
                                Label("From Photos…", systemImage: "photo.on.rectangle")
                            }
                            Button {
                                insertion = nil
                                showFileImporter = true
                            } label: {
                                Label("From Files…", systemImage: "folder")
                            }
                        } label: {
                            // A label, so that VoiceOver and Voice Control have a name for it. The bar shows the symbol alone.
                            Label("Add Pages", systemImage: "plus")
                        }
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    PageSelectModeButton(navigationState: navigationState)
                }

                if !isSelecting {
                    ToolbarItem(placement: .confirmationAction) {
                        Button { dismiss() } label: {
                            Label("Done", systemImage: "checkmark")
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.glassProminent)
                    }
                }

                // Back to the Import Status view, for as long as there is an import to look at.
                if let activity {
                    ToolbarItem(placement: .bottomBar) {
                        ImportStatusButton(work: activity.work) {
                            navigationState.showImportStatus()
                            dismiss()
                        }
                    }
                    ToolbarSpacer(.fixed, placement: .bottomBar)
                }

                // Search + status filter share the bottom bar, like Mail.
                DefaultToolbarItem(kind: .search, placement: .bottomBar)
                ToolbarSpacer(.fixed, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    PageStatusFilterMenu(
                        filterOption: Bindable(navigationState).activeStatusFilter,
                        visiblePageCount: pages.count,
                        totalPageCount: sortedPages.count,
                        navigationState: navigationState
                    )
                }
            }
            .presentationDetents([.medium, .large])
            .photoPagesPicker(isPresented: $showPhotoPicker, selection: $selectedPhotos)
            .onChange(of: selectedPhotos) { _, items in
                guard !items.isEmpty else { return }
                onAddPhotos(insertion, items)
                selectedPhotos = []
                insertion = nil
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: ProjectImportPipeline.fileTypes,
                allowsMultipleSelection: true
            ) { result in
                switch result {
                case .success(let urls): onAddFiles(insertion, urls)
                case .failure(let error): onAddFailed(error)
                }
                insertion = nil
            }
        }
    }
}

extension SlideGridView {
    /// The grid's title in Select mode.
    fileprivate func selectionTitle(count: Int) -> Text {
        switch count {
        case 0: Text("Select Pages", comment: "Shown in the selection bar while no page is selected yet")
        case 1: Text("1 Page Selected")
        default: Text("\(count) Pages Selected")
        }
    }
}

// MARK: - Thumbnail Cell

/// Its own View type so a grid cell is re-evaluated only when that page or its selection changes — not on every search keystroke or reorder. The thumbnail is decoded off the main actor and cached (`PageThumbnailImage`).
struct SlideGridCell: View {
    let page: Page
    let isSelected: Bool
    let label: PageDisplayLabel
    /// Whether the page has illustrations still flagged as drafts (see `ThumbnailView`).
    var hasDraftCaptures = false
    var activity: ImportActivity?
    /// One of the pages selected in Select mode (see `ThumbnailView.isInSelection`).
    var isInSelection = false
    /// Select mode: the cell carries a selection circle.
    var showsSelectionMark = false

    var body: some View {
        VStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                // Thumbnail image
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isInSelection ? AnyShapeStyle(Color.accentColor.opacity(0.22)) : AnyShapeStyle(Color.gray.opacity(0.1)))

                    PageThumbnailImage(page: page)
                }
                .aspectRatio(8.5/11, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay {
                    if isSelected || isInSelection {
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.accentColor, lineWidth: 2)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if hasDraftCaptures {
                        DraftIllustrationsFlag()
                            .padding(4)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if showsSelectionMark {
                        PageSelectionMark(isSelected: isInSelection)
                            .transition(.opacity)
                    }
                }

                // Done indicator
                if page.isDone {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .green)
                        // Green alone is hard to see on white paper. The same shadow as the selection circle has.
                        .shadow(color: .black.opacity(0.35), radius: 1.5)
                        .padding(4)
                }
            }

            // "Page 5", the printed number when the project has one, and a spinner while the page is waiting to be read.
            PageLabelText(page: page, isSelected: isSelected || isInSelection, label: label, activity: activity, font: .caption2)
        }
        .accessibilityElement(children: .combine)
        .spokenPageName(of: page, label: label, activity: activity)
        .modifier(SpokenPageState(page: page, isReviewed: page.isDone, hasDraftCaptures: hasDraftCaptures, activity: activity))
        // As in `ThumbnailView`.
        .accessibilityAddTraits(isInSelection || (isSelected && !showsSelectionMark) ? .isSelected : [])
    }
}

#Preview("Page grid") {
    let container = previewContainer()
    let document = Document(name: "Sample Document", totalPages: 7)
    container.mainContext.insert(document)
    let pages = (1...7).map { Page(pageNumber: $0, text: "Page \($0)", imageData: nil, originalFileName: "page\($0).jpg") }
    pages[1].isDone = true
    pages[3].sectionTitle = "Chapter Two"
    for page in pages { page.document = document }
    document.pages = pages
    try? container.mainContext.save()
    PageNumbering.startNumbering(at: pages[0], style: .roman, in: document)
    PageNumbering.startNumbering(at: pages[3], style: .arabic, in: document)

    let navigationState = NavigationState()
    navigationState.setupNavigation(for: document)

    return SlideGridView(document: document, navigationState: navigationState, onAddPhotos: { _, _ in }, onAddFiles: { _, _ in }, onAddFailed: { _ in })
        .modelContainer(container)
}

/// Cells of a project that is still importing: read, being read, queued.
#Preview("Grid cells — importing") {
    let container = previewContainer()
    let document = Document(name: "Sample Document", totalPages: 3)
    container.mainContext.insert(document)
    let first = Page(pageNumber: 1, text: "Read", imageData: nil, originalFileName: "page1.jpg")
    let waiting = (2...3).map { Page(pending: $0, imageData: nil, originalFileName: "page\($0).jpg") }
    let pages = [first] + waiting
    for page in pages { page.document = document }
    document.pages = pages
    try? container.mainContext.save()

    let activity = ImportActivity(
        documentID: document.persistentModelID,
        isNewProject: true,
        phase: .reading,
        queuedPageIDs: Set(waiting.map(\.persistentModelID)),
        currentPageID: waiting[0].persistentModelID,
        completedCount: 1,
        totalCount: 3
    )
    let labels = document.pageLabels()

    return HStack(alignment: .top, spacing: 12) {
        ForEach(pages) { page in
            SlideGridCell(page: page, isSelected: page.pageNumber == 1, label: labels[page.pageNumber], activity: activity)
        }
    }
    .padding()
    .modelContainer(container)
}
#endif
