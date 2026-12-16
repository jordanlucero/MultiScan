//
//  ThumbnailSidebar.swift
//  MultiScan
//
//  The page list beside the viewer (macOS, iPad, wide iPhone): thumbnails in chapter sections, with the filter bar and — while the project is being imported into — the Import Status entry.
//
//  ## How the list is put together
//  The scrolling list is a `LazyVStack` of chapter `Section`s inside one reorder container (`ThumbnailPageList`). Three rules keep it cheap and stable:
//  - **Only pages are rows.** Everything that isn't a page is pinned outside the scroll view with `safeAreaInset`: the Import Status entry and (on iOS) the filter bar at the top, the "Adding pages…" spinner and (on the Mac) the filter bar at the bottom. A non-page row inside the lazy, reorderable stack would have to be excluded from reordering, sectioning, and scroll-to-page one by one.
//  - **A cell does no work beyond showing its page.** Its inputs are values the list resolved once (label, selection, whether the page has draft illustrations); its thumbnail is decoded off the main actor and cached (`PageThumbnailImage`); its context menu is a view whose body runs only when the menu opens, and the dialogs the menu leads to are declared once for the list (`pageMenuDialogs`).
//  - **What changes often is read where it is shown.** The spinner beside a page's label reads the import's activity itself (`PageReadingIndicator`), so a page being read re-evaluates a few indicators, not the list.
//

import SwiftUI
import SwiftData

#if os(macOS)
private let searchBarEdge: VerticalEdge = .bottom
#else
private let searchBarEdge: VerticalEdge = .top
#endif

struct ThumbnailSidebar: View {
    let document: Document
    let navigationState: NavigationState

    /// Pages are being added to the project (read, recognized, not yet in the list): a spinner is pinned to the bottom of the column.
    var isAddingPages = false

    /// What the page context menu can ask the review view to do (insert pages, capture artwork, separate / rejoin, read the text again).
    var actions = PageActions()

    @AppStorage(DefaultsKey.filterOption) private var filterOptionString = "all"
    @State private var searchText = ""
    @State private var textFilterAnnounceTask: Task<Void, Never>?

    /// What the page context menus of this list have asked for (delete confirmation, chapter and printed-number alerts, share).
    @State private var menuRequests = PageMenuRequests()

    private let pipeline = ProjectImportPipeline.shared

    private var filterOption: PageFilterOption {
        PageFilterOption(rawValue: filterOptionString) ?? .all
    }

    private var isFilterActive: Bool {
        filterOption != .all
    }

    private var isAnyFilterActive: Bool {
        isFilterActive || !searchText.isEmpty
    }

    /// Total number of pages in the document
    private var totalPageCount: Int {
        document.unwrappedPages.count
    }

    /// Builds a descriptive string for the current filter state
    private var filterDescription: String {
        var parts: [String] = []

        if isFilterActive {
            parts.append(String(localized: "status: \(String(localized: filterOption.label))", comment: "Part of a VoiceOver filter announcement"))
        }

        if !searchText.isEmpty {
            parts.append(String(localized: "text: \"\(searchText)\"", comment: "Part of a VoiceOver filter announcement"))
        }

        if parts.isEmpty {
            return String(localized: "No filter active")
        }

        let separator = String(localized: " and ", comment: "Separator joining parts of the filter announcement")
        return String(localized: "Filtered by \(parts.joined(separator: separator))")
    }

    /// Announces filter changes to VoiceOver users
    private func announceFilterChange() {
        let visible = filteredPages.count
        let total = totalPageCount

        if !isAnyFilterActive {
            AccessibilityNotification.Announcement(String(localized: "Filter cleared. Showing all \(total) pages.")).post()
        } else {
            let description = filterDescription
            AccessibilityNotification.Announcement(String(localized: "\(description). Showing \(visible) of \(total) pages.")).post()
        }
    }

    var filteredPages: [Page] {
        // Reference pageOrderVersion to trigger re-computation when page order changes
        _ = navigationState.pageOrderVersion
        return PageFilter.apply(to: document.unwrappedPages, option: filterOption, searchText: searchText)
    }

    var body: some View {
        // Filter once per body evaluation. Reading `filteredPages` from the ForEach, the visible-page count, and the scroll-to handler ran the whole filter three times on every keystroke and page change.
        let pages = filteredPages
        let activity = pipeline.activity(for: document)

        ScrollViewReader { proxy in
            ScrollView {
                ThumbnailPageList(
                    pages: pages,
                    document: document,
                    navigationState: navigationState,
                    // The import owns the page structure while it runs (see `NavigationState.isStructureLocked`).
                    isReorderEnabled: !isAnyFilterActive && activity == nil,
                    activity: activity,
                    actions: actions,
                    menuRequests: menuRequests
                )
            }
            .pageMenuDialogs(menuRequests, navigationState: navigationState)
            .onChange(of: navigationState.currentPageNumber) { _, newValue in
                // The selection must never sit inside a folded chapter.
                navigationState.revealCurrentPage()
                // Scroll to page by finding its stable ID
                if let pageNumber = newValue,
                   let page = pages.first(where: { $0.pageNumber == pageNumber }) {
                    withAnimation {
                        proxy.scrollTo(page.persistentModelID, anchor: .center)
                    }
                }
            }
            // Declared before the filter bar's inset so that on the Mac, where both are at the bottom, the spinner sits above the bar rather than under it.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if isAddingPages {
                    AddingPagesIndicator()
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.default, value: isAddingPages)
            .safeAreaInset(edge: searchBarEdge, spacing: 0) {
                ThumbnailFilterBar(
                    filterOptionString: $filterOptionString,
                    searchText: $searchText,
                    visiblePageCount: pages.count,
                    totalPageCount: totalPageCount
                )
            }
            // Import Status: pinned above the list for as long as the project is being imported into. Declared last, so it is the outermost inset — above the filter bar where that is at the top too (iOS).
            .safeAreaInset(edge: .top, spacing: 0) {
                if activity != nil {
                    ImportStatusRow(isSelected: navigationState.showsImportStatus) {
                        navigationState.showImportStatus()
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    .padding(.bottom, 4)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.default, value: activity == nil)
            .onChange(of: filterOptionString) { _, _ in
                // Announce immediately when status filter changes
                announceFilterChange()
                // Sync to NavigationState for filtered navigation
                navigationState.activeStatusFilter = filterOption
            }
            .onChange(of: searchText) { _, newValue in
                // Sync to NavigationState immediately for filtered navigation
                navigationState.activeSearchText = newValue
                // Debounce text filter announcements to avoid announcing on every keystroke
                textFilterAnnounceTask?.cancel()
                textFilterAnnounceTask = Task {
                    do {
                        // Wait for typing to stop (0.8 seconds)
                        try await Task.sleep(for: .milliseconds(800))
                        announceFilterChange()
                    } catch {
                        // Task was cancelled, no announcement needed
                    }
                }
            }
            .onAppear {
                // Initial sync of filter state to NavigationState
                navigationState.activeStatusFilter = filterOption
                navigationState.activeSearchText = searchText
            }
        }
    }
}

// MARK: - Chapter header

/// A chapter's header in the sidebar and the page grid: the title with a disclosure control that folds the chapter's pages away.
///
/// It is a `DisclosureGroup` used for its *label only* — the pages are not its content. They stay direct children of the enclosing lazy stack/grid `Section`, where they are created lazily and take part in drag reordering; putting them inside the disclosure group would make the whole chapter one eagerly-built child. What the group contributes is the platform's own disclosure control, its expand/collapse accessibility, and keyboard behavior.
///
/// Scrolls with the list (not pinned): a header that floats over the thumbnails is what this replaced.
struct ChapterDisclosureHeader: View {
    let title: String
    let pageCount: Int
    @Binding var isExpanded: Bool

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            EmptyView()
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                if !isExpanded {
                    // What is folded away, so a collapsed chapter still says how big it is.
                    Text("\(pageCount)", comment: "Number of pages in a collapsed chapter")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(pageCount == 1 ? "1 page" : "\(pageCount) pages")
                }
            }
            .contentShape(Rectangle())
        }
        // On iOS a disclosure group's label takes the accent tint, which makes a chapter title read like a link.
        .tint(.primary)
        .accessibilityAddTraits(.isHeader)
        .padding(.top, 6)
    }
}

// MARK: - Page List

/// The scrolling thumbnail column, in chapter sections. Takes an already-filtered page array so the filter doesn't re-run here, and keeps the reorder plumbing out of the sidebar's own body.
///
/// ## Reordering
/// The documented shape for a sectioned reorderable list: every section's `ForEach` is `.reorderable(collectionID:)` with the section's identity, inside one `.reorderContainer(for:in:isEnabled:move:)`. A drop therefore says which *chapter* it landed in as well as which page it landed before, and `NavigationState.applyReorder` moves the pages into that chapter (see `ChapterSections` for why chapters are containers). A folded chapter contributes no rows, so dragging past it is a short trip; drop on either side of its header to put a page before or after the chapter.
struct ThumbnailPageList: View {
    let pages: [Page]
    let document: Document
    let navigationState: NavigationState
    let isReorderEnabled: Bool
    /// The import running in this project, for the indicators beside page labels.
    var activity: ImportActivity?
    var actions = PageActions()
    let menuRequests: PageMenuRequests

    /// Every draft illustration, in one query, instead of each cell faulting in its page's captures to look for one.
    @Query(filter: #Predicate<PageCapture> { $0.isDraft }) private var draftCaptures: [PageCapture]

    var body: some View {
        let currentPageNumber = navigationState.currentPageNumber
        let sections = ChapterSections.sections(for: pages)
        let collapsed = navigationState.collapsedChapters
        // One resolution of the numbering plan for the whole list (see `Document.pageLabels`).
        let labels = document.pageLabels()
        let pagesWithDrafts = Set(draftCaptures.compactMap { $0.page?.persistentModelID })

        LazyVStack(spacing: 10) {
            ForEach(sections) { section in
                Section {
                    if !section.isFolded(in: collapsed) {
                        ForEach(section.pages) { page in
                            ThumbnailView(
                                page: page,
                                isSelected: currentPageNumber == page.pageNumber,
                                label: labels[page.pageNumber],
                                hasDraftCaptures: pagesWithDrafts.contains(page.persistentModelID),
                                activity: activity
                            ) {
                                navigationState.goToPage(pageNumber: page.pageNumber)
                            }
                            .pageContextMenu(for: page, in: document, navigationState: navigationState, actions: actions, requests: menuRequests)
                            .id(page.persistentModelID)  // Use stable model ID for animation
                        }
                        .reorderable(collectionID: section.id)
                    }
                } header: {
                    if let title = section.title {
                        ChapterDisclosureHeader(
                            title: title,
                            pageCount: section.pages.count,
                            isExpanded: Binding(
                                get: { !navigationState.isChapterCollapsed(section.id) },
                                set: { navigationState.setChapter(section.id, collapsed: !$0) }
                            )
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
    }
}

// MARK: - Filter Bar

/// Status filter + text search. Its inputs are just the filter state and the two counts, so page navigation and reordering don't rebuild its localized strings.
struct ThumbnailFilterBar: View {
    @Binding var filterOptionString: String
    @Binding var searchText: String
    let visiblePageCount: Int
    let totalPageCount: Int
    /// See `PageStatusFilterMenu.showsStateLabel`: `nil` follows the accessibility setting; previews say.
    var showsFilterStateLabel: Bool?

    @FocusState private var isSearchFieldFocused: Bool

    var body: some View {
        // The menu's label carries the field's leading and vertical insets (they are part of its hit target), so the stack adds no spacing or padding there.
        HStack(spacing: 0) {
            PageStatusFilterMenu(
                filterOptionString: $filterOptionString,
                visiblePageCount: visiblePageCount,
                totalPageCount: totalPageCount,
                style: .searchField,
                showsStateLabel: showsFilterStateLabel
            )

            TextField("Search project", text: $searchText)
                .textFieldStyle(.plain)
                .focused($isSearchFieldFocused)
                // Escape ends the search: the term goes and the field lets go of focus, so the whole list is back.
            #if os(macOS)
                .onExitCommand { endSearch() }
            #else
                // A hardware keyboard on iPad/iPhone.
                .onKeyPress(.escape) {
                    endSearch()
                    return .handled
                }
            #endif
                .accessibilityLabel("Search project")
                .accessibilityHint("Search by page number, filename, or content")

            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .padding(.leading, 8)
                .accessibilityLabel("Clear text filter")
                .help("Clear search filter")
            }
        }
        .padding(.trailing, 8)
        // The field is as tall as its tallest part wants to be; the menu's capsule fills that height.
        .fixedSize(horizontal: false, vertical: true)
        .glassEffect()
        .padding(8)
    }

    private func endSearch() {
        searchText = ""
        isSearchFieldFocused = false
    }
}

// MARK: - Adding pages

/// Pinned to the bottom of the page list (thumbnail sidebar, iPhone page grid) while pages are being added to the open project. Deliberately indeterminate — no bar, no percentage: the pages show up in the list when they are ready.
struct AddingPagesIndicator: View {
    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text("Adding pages…")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .glassEffect()
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Adding pages")
    }
}

// MARK: - Page label

/// What a page is called, under its thumbnail: "Page 5", the printed number once the project has numbering ("Page iv"), or "Import Page 5 of 180" for a page the numbering leaves out — with a spinner to its left while the page is waiting to be read. Shared by the sidebar and the compact grid.
struct PageLabelText: View {
    let page: Page
    let isSelected: Bool
    /// Resolved once for the whole list by the caller (`Document.pageLabels()`), not per cell.
    let label: PageDisplayLabel
    var activity: ImportActivity?
    var font: Font = .caption

    var body: some View {
        HStack(spacing: 4) {
            PageReadingIndicator(page: page, activity: activity)
            Text(label.short)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityHidden(true)
        }
        .font(font)
        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
    }
}

// MARK: - Thumbnail image

/// A page's thumbnail, decoded off the main actor and kept in `ThumbnailCache`, with the page's rotation and display adjustments applied. Shows nothing while the first decode is under way (a few milliseconds), and the "no image" symbol for a page that has no thumbnail at all.
struct PageThumbnailImage: View {
    let page: Page

    @State private var decoded: CGImage?

    var body: some View {
        let data = page.thumbnailData
        let key = ThumbnailCache.Key(page: page.persistentModelID, byteCount: data?.count ?? 0)

        Group {
            if let image = ThumbnailCache.shared.image(for: key) ?? decoded {
                Image(decorative: image, scale: 1, orientation: PlatformImage.combinedOrientation(exif: .up, userRotation: page.rotation))
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .contrast(page.increaseContrast ? 1.3 : 1.0)
                    .brightness(page.increaseBlackPoint ? -0.1 : 0.0)
            } else if data == nil {
                // Placeholder for pages without thumbnails
                Image("custom.document.badge.questionmark")
                    .font(.largeTitle)
                    .foregroundStyle(Color.secondary)
            } else {
                // Something must be here while the first decode runs: a task attached to no view at all never starts.
                Color.clear
            }
        }
        .task(id: key) {
            guard let data else {
                decoded = nil
                return
            }
            if let cached = ThumbnailCache.shared.image(for: key) {
                decoded = cached
                return
            }
            let image = await ThumbnailCache.decode(data)
            guard !Task.isCancelled else { return }
            if let image { ThumbnailCache.shared.store(image, for: key) }
            decoded = image
        }
    }
}

// MARK: - Thumbnail

/// One page thumbnail with its label. The context menu is attached by the list (`pageContextMenu`).
struct ThumbnailView: View {
    let page: Page
    let isSelected: Bool
    let label: PageDisplayLabel
    /// Whether the page has illustrations still flagged as drafts — resolved by the list in one query.
    var hasDraftCaptures = false
    var activity: ImportActivity?
    let action: () -> Void

    var body: some View {
        VStack(spacing: 4) {
            Button(action: action) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.gray.opacity(0.1))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 3)
                        )

                    PageThumbnailImage(page: page)
                        .padding(4)

                    if page.isDone {
                        VStack {
                            HStack {
                                Spacer()
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.title2)
                                    .foregroundStyle(Color.green)
                                    .background(Circle().fill(Color.white).padding(-2))
                                    .padding(8)
                            }
                            Spacer()
                        }
                    }

                    // Draft illustrations on this page: the reviewer's cue that a rescan is pending.
                    if hasDraftCaptures {
                        VStack {
                            Spacer()
                            HStack {
                                Image(systemName: "flag.fill")
                                    .font(.caption)
                                    .foregroundStyle(.white)
                                    .padding(4)
                                    .background(.orange, in: Circle())
                                    .padding(8)
                                Spacer()
                            }
                        }
                        .accessibilityLabel("Has draft illustrations")
                    }
                }
                .aspectRatio(8.5/11, contentMode: .fit)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label.short)
            .accessibilityValue(page.isDone
                ? String(localized: "Reviewed", comment: "Accessibility value for reviewed page")
                : String(localized: "Not reviewed", comment: "Accessibility value for unreviewed page"))
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityHint(String(localized: "Opens this page", comment: "Accessibility hint for page thumbnail button"))

            PageLabelText(page: page, isSelected: isSelected, label: label, activity: activity)
        }
    }
}

#Preview("English") {
    let container = previewContainer()
    let document = Document(name: "Sample Document", totalPages: 5)
    let page1 = Page(pageNumber: 1, text: "Here's to the crazy ones.", imageData: nil, originalFileName: "page1.jpg")
    let page2 = Page(pageNumber: 2, text: "The misfits. The rebels. The troublemakers. The round pegs in the square holes.", imageData: nil, originalFileName: "page2.jpg")
    page2.isDone = true
    page2.sectionTitle = "Chapter One"
    let page3 = Page(pageNumber: 3, text: "The ones who see things differently.", imageData: nil, originalFileName: "page3.jpg")
    let page4 = Page(pageNumber: 4, text: "They're not fond of rules.", imageData: nil, originalFileName: "page4.jpg")
    page4.sectionTitle = "Chapter Two: A Longer Title That Wraps"
    let page5 = Page(pageNumber: 5, text: "And they have no respect for the status quo.", imageData: nil, originalFileName: "page5.jpg")
    document.pages = [page1, page2, page3, page4, page5]

    let navigationState = NavigationState()
    navigationState.setupNavigation(for: document)
    // The first chapter is folded, to show both states of the header.
    navigationState.setChapter(page2.persistentModelID, collapsed: true)

    return ThumbnailSidebar(document: document, navigationState: navigationState)
    .modelContainer(container)
    .environment(\.locale, Locale(identifier: "en"))
    .frame(width: 200, height: 760)
}

#Preview("es-419") {
    let container = previewContainer()
    let document = Document(name: "Documento de Ejemplo", totalPages: 3)
    let page1 = Page(pageNumber: 1, text: "Texto de ejemplo para la página 1", imageData: nil, originalFileName: "pagina1.jpg")
    let page2 = Page(pageNumber: 2, text: "Texto de ejemplo para la página 2", imageData: nil, originalFileName: "pagina2.jpg")
    page2.isDone = true
    let page3 = Page(pageNumber: 3, text: "Texto de ejemplo para la página 3", imageData: nil, originalFileName: "pagina3.jpg")
    document.pages = [page1, page2, page3]

    let navigationState = NavigationState()
    navigationState.setupNavigation(for: document)

    return ThumbnailSidebar(document: document, navigationState: navigationState)
    .modelContainer(container)
    .environment(\.locale, Locale(identifier: "es-419"))
    .frame(width: 200, height: 600)
}

#Preview("Adding pages") {
    let container = previewContainer()
    let document = Document(name: "Sample Document", totalPages: 3)
    let pages = (1...3).map { Page(pageNumber: $0, text: "Page \($0)", imageData: nil, originalFileName: "page\($0).jpg") }
    document.pages = pages

    let navigationState = NavigationState()
    navigationState.setupNavigation(for: document)

    return ThumbnailSidebar(document: document, navigationState: navigationState, isAddingPages: true)
        .modelContainer(container)
        .frame(width: 220, height: 420)
}

/// A project that is still importing: Import Status pinned on top (selected), the first page read, the second being read, the rest queued.
#Preview("Importing") {
    let container = previewContainer()
    let document = Document(name: "Sample Document", totalPages: 4)
    container.mainContext.insert(document)
    let first = Page(pageNumber: 1, text: "Here's to the crazy ones.", imageData: nil, originalFileName: "page1.jpg")
    let waiting = (2...4).map { Page(pending: $0, imageData: nil, originalFileName: "page\($0).jpg") }
    let pages = [first] + waiting
    for page in pages { page.document = document }
    document.pages = pages
    try? container.mainContext.save()

    let navigationState = NavigationState()
    navigationState.setupNavigation(for: document)
    navigationState.showImportStatus()

    // The sidebar asks the pipeline for the project's activity; in a preview there is none, so the list is shown directly with one.
    let activity = ImportActivity(
        documentID: document.persistentModelID,
        isNewProject: true,
        phase: .reading,
        queuedPageIDs: Set(waiting.map(\.persistentModelID)),
        currentPageID: waiting[0].persistentModelID,
        completedCount: 1,
        totalCount: 4
    )

    return ScrollView {
        ThumbnailPageList(
            pages: document.sortedPages,
            document: document,
            navigationState: navigationState,
            isReorderEnabled: false,
            activity: activity,
            menuRequests: PageMenuRequests()
        )
    }
    .safeAreaInset(edge: .top, spacing: 0) {
        ImportStatusRow(isSelected: navigationState.showsImportStatus) {}
            .padding(.horizontal, 12)
            .padding(.top, 8)
    }
    .modelContainer(container)
    .frame(width: 220, height: 620)
}

/// Printed numbering: Roman front matter, an unnumbered plate, then the body counting from 1.
#Preview("Printed page numbers") {
    let container = previewContainer()
    let document = Document(name: "Sample Document", totalPages: 5)
    container.mainContext.insert(document)
    let pages = (1...5).map { Page(pageNumber: $0, text: "Page \($0)", imageData: nil, originalFileName: "page\($0).jpg") }
    for page in pages { page.document = document }
    document.pages = pages
    try? container.mainContext.save()
    PageNumbering.startNumbering(at: pages[0], style: .roman, in: document)
    PageNumbering.startNumbering(at: pages[3], style: .arabic, in: document)
    PageNumbering.setUnnumbered(true, page: pages[2], in: document)

    let navigationState = NavigationState()
    navigationState.setupNavigation(for: document)

    return ThumbnailSidebar(document: document, navigationState: navigationState)
        .modelContainer(container)
        .frame(width: 220, height: 760)
}

