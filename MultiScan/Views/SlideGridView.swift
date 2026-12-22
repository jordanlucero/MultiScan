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
//  2.0: feature parity with the thumbnail sidebar — the grid filters by review status and by chapter (`NavigationState.activeStatusFilter` and `chapterFilter` — the project's own, so the sidebar and the grid always agree) as well as by text, syncs the text into `NavigationState` so Previous/Next honor the filter, and shows pages in the same collapsible chapter sections (`ChapterSectionHeader` — the same header, with its review badge and its title typed in place — fold state shared through `NavigationState.collapsedChapters`) with the same collection-aware drag reordering (see `ThumbnailPageList`). The search field sits in the bottom bar with the status filter next to it (`DefaultToolbarItem(kind: .search, placement: .bottomBar)` + a `ToolbarItem` — the iOS 26 Mail/Messages arrangement), so the sheet's top bar keeps just the title and the add/done actions.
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

    /// Pages are being added to the project: a spinner is pinned to the bottom of the grid.
    var isAddingPages = false

    /// Position-aware callbacks for adding pages.
    /// `insertAfter` is the page number to insert after (0 = insert at beginning, nil = append to end).
    var onAddPhotos: ((_ insertAfter: Int?, _ items: [PhotosPickerItem]) -> Void)? = nil
    var onAddFiles: ((_ insertAfter: Int?, _ urls: [URL]) -> Void)? = nil
    /// Page actions that are presented by the review view, not by this sheet (artwork capture, separate / rejoin, read again). The grid dismisses itself before handing one over — iOS presents one sheet per host.
    var actions = PageActions()

    @State private var searchText = ""
    /// What the cells' context menus have asked for (delete confirmation, printed-number alert, share).
    @State private var menuRequests = PageMenuRequests()
    private let pipeline = ProjectImportPipeline.shared
    @State private var selectedPhotos: [PhotosPickerItem] = []
    @State private var showPhotoPicker = false
    @State private var showFileImporter = false

    /// Tracks where new pages should be inserted (nil = append to end)
    @State private var insertTargetPageNumber: Int?

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    private var filterOption: PageFilterOption {
        navigationState.activeStatusFilter
    }

    private var isAnyFilterActive: Bool {
        filterOption != .all || !searchText.isEmpty || navigationState.isChapterFilterActive
    }

    private var filteredPages: [Page] {
        _ = navigationState.pageOrderVersion
        return PageFilter.apply(to: document.unwrappedPages, option: filterOption, chapters: navigationState.chapterFilter, searchText: searchText)
    }

    private var hasAddCallbacks: Bool {
        onAddPhotos != nil || onAddFiles != nil
    }

    /// The context-menu actions for a cell. The pickers are presented from inside this sheet, so inserting stays local and hands the result up; everything the review view presents itself is forwarded after this sheet dismisses.
    private var cellActions: PageActions {
        var result = PageActions()
        if onAddPhotos != nil {
            result.insertFromPhotos = { insertAfter in
                insertTargetPageNumber = insertAfter
                showPhotoPicker = true
            }
        }
        if onAddFiles != nil {
            result.insertFromFiles = { insertAfter in
                insertTargetPageNumber = insertAfter
                showFileImporter = true
            }
        }
        func forwarding<Subject>(_ action: ((Subject) -> Void)?) -> ((Subject) -> Void)? {
            guard let action else { return nil }
            return { subject in
                dismiss()
                action(subject)
            }
        }
        result.captureArtwork = forwarding(actions.captureArtwork)
        result.separate = forwarding(actions.separate)
        result.rejoin = forwarding(actions.rejoin)
        result.viewOriginalScan = forwarding(actions.viewOriginalScan)
        result.recognizeAgain = forwarding(actions.recognizeAgain)
        result.restoreVisionText = forwarding(actions.restoreVisionText)
        result.exportPages = forwarding(actions.exportPages)
        if let openPageNumbering = actions.openPageNumbering {
            result.openPageNumbering = {
                dismiss()
                openPageNumbering()
            }
        }
        return result
    }

    var body: some View {
        let pages = filteredPages
        let sections = ChapterSections.sections(for: pages)
        let collapsed = navigationState.collapsedChapters
        let labels = document.pageLabels()
        let activity = pipeline.activity(for: document)
        // Counted over the whole project: a filter must not make a chapter look reviewed.
        let reviewProgress = ChapterSections.reviewProgress(for: document.sortedPages)
        let selectedIDs = navigationState.selection.ids
        let isSelecting = navigationState.selection.isSelecting
        let isReorderEnabled = !isAnyFilterActive && activity == nil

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
                                            activity: activity,
                                            isInSelection: selectedIDs.contains(page.persistentModelID),
                                            showsSelectionMark: isSelecting
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .pageContextMenu(for: page, in: document, navigationState: navigationState, actions: cellActions, requests: menuRequests)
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
                .animation(.easeInOut(duration: 0.3), value: navigationState.pageOrderVersion)
                .animation(.snappy(duration: 0.25), value: collapsed)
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
                    if isAnyFilterActive {
                        ContentUnavailableView.search(text: searchText)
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
                // A chapter whose first page the filter hides has no header here: it keeps the name it was marked with.
                guard pages.contains(where: { $0.persistentModelID == chapter }) else {
                    navigationState.endTitlingChapter()
                    return
                }
                if navigationState.revealsChapterBeingTitled {
                    withAnimation { proxy.scrollTo(chapter, anchor: .center) }
                }
            }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if isAddingPages {
                    AddingPagesIndicator()
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.default, value: isAddingPages)
            // Select mode's bar: what can be done with the selected pages.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if isSelecting {
                    PageSelectionBar(document: document, navigationState: navigationState, actions: cellActions, requests: menuRequests)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.default, value: isSelecting)
            // A selected page the grid stops showing (a filter, a search, a deletion) stops being selected.
            .onChange(of: pages.map(\.persistentModelID)) { _, visible in
                navigationState.pruneSelection(toVisible: Set(visible))
            }
            // The selection doesn't outlive the grid: nothing else on iPhone shows it.
            .onDisappear { navigationState.selection.end() }
            .pageMenuDialogs(menuRequests, navigationState: navigationState)
            // The "which model?" question for pages added from this sheet: it is the frontmost presenter while it is up.
            .engineChoicePrompt()
            .searchable(text: $searchText, prompt: "Search")
            .navigationTitle(isSelecting ? selectionTitle(count: selectedIDs.count) : Text("Pages"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // While pages are being selected the top bar is about the selection: Done ends it, and adding pages and closing the grid wait.
                if !isSelecting, hasAddCallbacks {
                    ToolbarItem(placement: .navigation) {
                        Menu {
                            if onAddPhotos != nil {
                                Button {
                                    insertTargetPageNumber = nil
                                    showPhotoPicker = true
                                } label: {
                                    Label("From Photos…", systemImage: "photo.on.rectangle")
                                }
                            }
                            if onAddFiles != nil {
                                Button {
                                    insertTargetPageNumber = nil
                                    showFileImporter = true
                                } label: {
                                    Label("From Files…", systemImage: "folder")
                                }
                            }
                        } label: {
                            Image(systemName: "plus")
                        }
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    PageSelectModeButton(navigationState: navigationState)
                }

                if !isSelecting {
                    ToolbarItem(placement: .confirmationAction) {
                        Button { dismiss() } label: {
                            Image(systemName: "checkmark")
                        }
                        .buttonStyle(.glassProminent)
                    }
                }

                // Back to the Import Status view, for as long as there is an import to look at.
                if activity != nil {
                    ToolbarItem(placement: .bottomBar) {
                        ImportStatusButton {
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
                        totalPageCount: document.unwrappedPages.count,
                        navigationState: navigationState
                    )
                }
            }
            .presentationDetents([.medium, .large])
            .photoPagesPicker(isPresented: $showPhotoPicker, selection: $selectedPhotos)
            .onChange(of: selectedPhotos) { _, items in
                guard !items.isEmpty else { return }
                onAddPhotos?(insertTargetPageNumber, items)
                selectedPhotos = []
                insertTargetPageNumber = nil
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.image, .pdf, .folder],
                allowsMultipleSelection: true
            ) { result in
                if case .success(let urls) = result {
                    onAddFiles?(insertTargetPageNumber, urls)
                }
                insertTargetPageNumber = nil
            }
            .onAppear {
                // Open on the current page's chapter, even if it was folded earlier.
                navigationState.revealCurrentPage()
            }
            // Filter-aware Previous/Next on iPhone too.
            .onChange(of: searchText, initial: true) { _, newValue in
                navigationState.activeSearchText = newValue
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
                .overlay(alignment: .bottomTrailing) {
                    if showsSelectionMark {
                        PageSelectionMark(isSelected: isInSelection)
                            .transition(.opacity)
                    }
                }

                // Done indicator
                if page.isDone {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                        .padding(4)
                }
            }

            // "Page 5", the printed number when the project has one, and a spinner while the page is waiting to be read.
            PageLabelText(page: page, isSelected: isSelected || isInSelection, label: label, activity: activity, font: .caption2)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label.short)
        .accessibilityAddTraits(isSelected || isInSelection ? .isSelected : [])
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

    return SlideGridView(document: document, navigationState: navigationState, onAddPhotos: { _, _ in }, onAddFiles: { _, _ in })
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
