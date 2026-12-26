//
//  ThumbnailSidebar.swift
//  MultiScan
//
//  The page list beside the viewer (macOS, iPad, wide iPhone): thumbnails in chapter sections, with the filter bar and — while the project is being imported into — the Import Status entry.
//
//  ## How the list is put together
//  The scrolling list is a `LazyVStack` of chapter `Section`s inside one reorder container (`ThumbnailPageList`). Three rules keep it cheap and stable:
//  - **Only pages are rows.** Everything that isn't a page is pinned outside the scroll view with `safeAreaInset`: the Import Status entry and (on iOS) the filter bar at the top, the "Adding pages…" spinner and (on the Mac) the filter bar at the bottom. What is shown when a filter leaves no page (`NoMatchingPagesView`) comes after the stack, not in it. A non-page row inside the lazy, reorderable stack would have to be excluded from reordering, sectioning, and scroll-to-page one by one.
//  - **A cell does no work beyond showing its page.** Its inputs are values the list resolved once (label, selection, whether the page has draft illustrations, what assistive apps can do with it: `PageListActions`); its thumbnail is decoded off the main actor and cached (`PageThumbnailImage`); its context menu is a view whose body runs only when the menu opens, and the dialogs the menu leads to are declared once for the list (`pageMenuDialogs`).
//  - **What changes often is read where it is shown.** The spinner beside a page's label reads the import's activity itself (`PageReadingIndicator`), so a page being read re-evaluates a few indicators, not the list.
//
//  ## Selecting several pages
//  The selection is `NavigationState.selection` (`PageSelection.swift` says how it is made on each platform: ⌘- and ⇧-click on the Mac, a Select mode on iOS). The list only shows it and passes clicks on: selected pages are tinted, in Select mode every page carries a selection circle and the list pins a bar with what can be done (`PageSelectionBar`), and a selected page's context menu is the selection's menu.
//  **Dragging a selected page drags the selection** — as one stack with a count, drawn by the system. That is `dragContainer` + `dragContainerSelection` on the reorder container: the reorder container by itself moves the one page under the pointer (checked on macOS 27; with the two modifiers `ReorderDifference.sources` holds every selected page). On iOS a page that is being dragged also takes on others that are tapped meanwhile, which is the system's doing and needs nothing here.
//
//  ## The arrow keys
//  Up and Down go through the pages as they are listed (`NavigationState.stepThroughList`), with ⇧ they extend the selection. **The keyboard's focus stays on one element for the whole list** (`PageListKeys`), and the page on screen is the position in it, as the selected row is in a table. It is not moved from thumbnail to thumbnail: in a lazy stack the next one may not exist yet, and asked to focus it SwiftUI hands the keys to nobody.
//
//  ## Chapter headers
//  A chapter's header (`ChapterSectionHeader`, shared with the iPhone page grid) is its title with the platform's disclosure control and, at its trailing end, how the chapter's review stands (`ChapterReviewBadge`). **A chapter is named in place**: Mark Chapter Start — from a page's menu, the toolbar, or Edit ▸ Mark Chapter Start — marks the page as "Chapter N" at once and turns the header's title into a text field (`NavigationState.beginTitlingChapter`, `ChapterTitleField`); there is no alert. While the field is open the on-device model's names for the chapter arrive above it, one capsule each (`ChapterTitleSuggester`, drawn by `renameSuggestionsOverlay()` on the scroll view — the same capsules as beside a project's name on Home). On the Mac a Force click on a title starts editing it.
//

import SwiftUI
import SwiftData
#if os(iOS)
import GameController
#endif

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

    /// What the page context menu can ask the review view to do (insert pages, separate / rejoin, read the text again).
    var actions = PageActions()

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// What the page context menus of this list have asked for (delete confirmation, printed-number alert, share).
    @State private var menuRequests = PageMenuRequests()

    /// Asks for the keyboard when a page is clicked.
    @State private var keyboard = PageListKeyboard()

    private let pipeline = ProjectImportPipeline.shared

    var body: some View {
        // Sorted, named and filtered once per body evaluation, for the list, the visible-page count, and the scroll-to handler. What is handed to the list can't be out of date: whatever it is made from is read here, so a change to it comes back here.
        // ⚠️ Which page is on screen is not read here, nor in `ThumbnailPageList`: both go through the whole project, and a page turn changes nothing about the list. Who needs it reads it itself (`ListFollowsPage`, `ListedPage`).
        let sortedPages = document.sortedPages
        let labels = navigationState.pageLabels(of: document)
        let sections = navigationState.listedSections(of: document, sortedPages: sortedPages, labels: labels)
        let pages = sections.flatMap(\.pages)
        let activity = pipeline.activity(for: document)

        ScrollViewReader { proxy in
            ScrollView {
                ThumbnailPageList(
                    sections: sections,
                    sortedPages: sortedPages,
                    labels: labels,
                    document: document,
                    navigationState: navigationState,
                    // The import owns the page structure while it runs (see `NavigationState.isStructureLocked`).
                    isReorderEnabled: !navigationState.isFilterActive && activity == nil,
                    activity: activity,
                    actions: actions,
                    menuRequests: menuRequests,
                    onClick: { [keyboard] in keyboard.pageWasClicked() }
                )
                // Not among the rows, where everything is a page. Not in a project whose pages are still on their way in, either: nothing is being left out of it.
                if pages.isEmpty, navigationState.isFilterActive {
                    NoMatchingPagesView(navigationState: navigationState)
                        .padding(.top, 40)
                }
            }
            // Inside of everything that is pinned to the list: the search field keeps its arrow keys.
            .modifier(PageListKeys(navigationState: navigationState, sections: sections, keyboard: keyboard))
            // The names suggested for a chapter title being typed (`ChapterTitleField`), above the list so the next rows don't cover them.
            .renameSuggestionsOverlay()
            .pageMenuDialogs(menuRequests, navigationState: navigationState)
            // A selected page the list stops showing (a filter, a search, a deletion, its chapter folded) stops being selected.
            .onChange(of: navigationState.listedPageIDs(in: sections)) { _, visible in
                navigationState.pruneSelection(toVisible: Set(visible))
            }
            .onDisappear {
                // A selection nobody can see must not be what a command acts on.
                navigationState.selection.end()
            }
            #if os(iOS)
            // Select mode's own bar, for as long as the mode is on.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if navigationState.selection.isSelecting {
                    PageSelectionBar(document: document, navigationState: navigationState, actions: actions, requests: menuRequests)
                        .transition(.pinnedBar(from: .bottom, reduceMotion: reduceMotion))
                }
            }
            .animation(.default, value: navigationState.selection.isSelecting)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    PageSelectModeButton(navigationState: navigationState)
                }
            }
            #endif
            .onChange(of: navigationState.chapterBeingTitled, initial: true) { _, chapter in
                guard let chapter else { return }
                // The page isn't in this project any more. (One that a filter hides is listed while its chapter is being named, see `NavigationState.filteredPages`.)
                guard pages.contains(where: { $0.persistentModelID == chapter }) else {
                    navigationState.endTitlingChapter()
                    return
                }
                // The header sits right above the chapter's first page. (Not when the typing began on the header itself: it is in view.)
                if navigationState.revealsChapterBeingTitled {
                    withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(chapter, anchor: .center) }
                }
            }
            // A list that comes up with a page already on screen (the iPad's window was made wider, the sidebar is shown again): nothing changes then that the next modifier could see, and the list would stand at its beginning. A chapter being named, just above, comes first.
            .onAppear {
                guard navigationState.chapterBeingTitled == nil, let page = navigationState.currentPage?.persistentModelID else { return }
                navigationState.revealCurrentPage()
                // A moment later: the rows of a chapter that has just been unfolded aren't there yet.
                Task { proxy.scrollTo(page, anchor: .center) }
            }
            .modifier(ListFollowsPage(navigationState: navigationState, sections: sections, proxy: proxy))
            // Pages that come in front of a chapter being named push its header down. The list goes along, so that the field stays where it is (SwiftUI by itself leaves it at the very edge). Not animated: during an animated scroll the lazy stack dropped the header when two pages came together. More than two at a time (Insert Pages, iCloud) push it out before anything can scroll. `scrollPosition` and `defaultScrollAnchor` don't prevent that. The typing then ends, and the field keeps what was typed as it goes.
            .onChange(of: pages.first { $0.persistentModelID == navigationState.chapterBeingTitled }.map { PagePlace(page: $0.persistentModelID, number: $0.pageNumber) }) { old, place in
                if let page = place?.page, page == old?.page {
                    proxy.scrollTo(page, anchor: .center)
                }
            }
            // Declared before the filter bar's inset so that on the Mac, where both are at the bottom, the spinner sits above the bar rather than under it.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if isAddingPages {
                    AddingPagesIndicator()
                        .transition(.pinnedBar(from: .bottom, reduceMotion: reduceMotion))
                }
            }
            .animation(.default, value: isAddingPages)
            .safeAreaInset(edge: searchBarEdge, spacing: 0) {
                ThumbnailFilterBar(
                    filterOption: Bindable(navigationState).activeStatusFilter,
                    searchText: Bindable(navigationState).activeSearchText,
                    visiblePageCount: pages.count,
                    totalPageCount: sortedPages.count,
                    navigationState: navigationState
                )
            }
            // Import Status: pinned above the list for as long as the project is being imported into. Declared last, so it is the outermost inset — above the filter bar where that is at the top too (iOS).
            .safeAreaInset(edge: .top, spacing: 0) {
                if let activity {
                    ImportStatusRow(work: activity.work, isSelected: navigationState.showsImportStatus) {
                        navigationState.showImportStatus()
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    .padding(.bottom, 4)
                    .transition(.pinnedBar(from: .top, reduceMotion: reduceMotion))
                }
            }
            .animation(.default, value: activity == nil)
            // The filters and the search live in NavigationState; only the announcement is left to do.
            .announcesFilterChanges(of: document, navigationState: navigationState)
        }
    }
}

/// Has the list go to the page that comes on screen. A type of its own, so that a page turn runs this and not the whole list again.
private struct ListFollowsPage: ViewModifier {
    let navigationState: NavigationState
    let sections: [ChapterSection]
    let proxy: ScrollViewProxy

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// When the list last went to another page, for pages turned in quick succession. Not read in `body`.
    @State private var lastTurn = ContinuousClock.now

    /// The farthest the list glides, in pages. About what is on screen in a tall window.
    private static let glide = 6

    func body(content: Content) -> some View {
        content.onChange(of: PagePlace(page: navigationState.currentPage?.persistentModelID, number: navigationState.currentPageNumber)) { old, place in
            // While a chapter's title is typed the list stays where the field is, unless someone went to another page: a header scrolled out of the lazy stack takes its field, and the typing, with it. A new number (an import separated a scan in front) and Import Status giving way to the page are nobody going anywhere. Unfolding a chapter pushes the field away just as scrolling does.
            let wentElsewhere = old.page != nil && place.page != nil && old.page != place.page
            guard wentElsewhere || navigationState.chapterBeingTitled == nil else { return }
            // The page on screen must never sit inside a folded chapter.
            navigationState.revealCurrentPage()
            // An arrow key (or ⌘]) that is held down turns pages faster than the list can glide after them: animated, the page on screen was out of view until the key was let go.
            let isTurningQuickly = lastTurn.duration(to: .now) < .milliseconds(250)
            lastTurn = .now
            if let page = place.page {
                withAnimation(reduceMotion || isTurningQuickly || !isNear(page, old.page) ? nil : .default) { proxy.scrollTo(page, anchor: .center) }
            }
        }
    }

    /// Whether the two are close enough in the list to glide from one to the other. Far apart, in shuffled order or after a search, the list jumps: gliding, it made and decoded every thumbnail it flew past, which took three times as long as turning the page and stuttered.
    private func isNear(_ page: PersistentIdentifier, _ other: PersistentIdentifier?) -> Bool {
        let listed = navigationState.listedPageIDs(in: sections)
        guard let other, let from = listed.firstIndex(of: other), let to = listed.firstIndex(of: page) else { return false }
        return abs(from - to) <= Self.glide
    }
}

extension AnyTransition {
    /// How a bar pinned to a page list comes and goes: it slides in from the edge it is pinned to, or, with Reduce Motion, only fades.
    static func pinnedBar(from edge: Edge, reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : .move(edge: edge).combined(with: .opacity)
    }
}

// MARK: - What a filter leaves

/// Tells VoiceOver what a search or a filter left of the pages. On both page lists, of which only one is ever on screen: the sidebar, and the iPhone's page grid.
private struct FilterChangeAnnouncer: ViewModifier {
    let document: Document
    let navigationState: NavigationState

    @State private var announceTask: Task<Void, Never>?

    /// All three in one value, so that View ▸ Clear Filters, which ends them together, is announced once.
    private struct Filters: Equatable {
        var status: PageFilterOption
        var chapters: Set<ChapterFilterKey>
        var text: String
    }

    func body(content: Content) -> some View {
        let filters = Filters(status: navigationState.activeStatusFilter, chapters: navigationState.chapterFilter, text: navigationState.activeSearchText)
        content
            .onChange(of: filters) { old, new in
                announceTask?.cancel()
                guard old.status == new.status, old.chapters == new.chapters else {
                    announceFilterChange()
                    return
                }
                // Debounce text filter announcements to avoid announcing on every keystroke
                announceTask = Task {
                    do {
                        // Wait for typing to stop (0.8 seconds)
                        try await Task.sleep(for: .milliseconds(800))
                        guard document.isLive else { return }
                        announceFilterChange()
                    } catch {
                        // Task was cancelled, no announcement needed
                    }
                }
            }
            .onDisappear { announceTask?.cancel() }
    }

    /// Builds a descriptive string for the current filter state
    private var filterDescription: String {
        var parts: [String] = []

        if navigationState.activeStatusFilter != .all {
            parts.append(String(localized: "status: \(String(localized: navigationState.activeStatusFilter.label))", comment: "Part of a VoiceOver filter announcement"))
        }

        if let chapters = navigationState.chapterFilterSummary.description {
            parts.append(String(localized: "chapter: \(chapters)", comment: "Part of a VoiceOver filter announcement; the argument is a chapter's title, or \"3 chapters\""))
        }

        if !navigationState.activeSearchText.isEmpty {
            parts.append(String(localized: "text: \"\(navigationState.activeSearchText)\"", comment: "Part of a VoiceOver filter announcement"))
        }

        if parts.isEmpty {
            return String(localized: "No filter active")
        }

        return String(localized: "Filtered by \(parts.formatted(.list(type: .and)))")
    }

    /// Announces filter changes to VoiceOver users
    private func announceFilterChange() {
        let visible = navigationState.filteredPages(of: document).count
        let total = document.unwrappedPages.count

        if !navigationState.isFilterActive {
            AccessibilityNotification.Announcement(String(localized: "Filter cleared. Showing all \(total) pages.")).post()
        } else {
            let description = filterDescription
            AccessibilityNotification.Announcement(String(localized: "\(description). Showing \(visible) of \(total) pages.")).post()
        }
    }
}

extension View {
    /// Announces changes of the project's filters and search for as long as this page list is on screen.
    func announcesFilterChanges(of document: Document, navigationState: NavigationState) -> some View {
        modifier(FilterChangeAnnouncer(document: document, navigationState: navigationState))
    }
}

/// In a page list, in place of the pages, when the search or a filter leaves none: an empty list looks as if the pages were gone.
struct NoMatchingPagesView: View {
    let navigationState: NavigationState

    var body: some View {
        if navigationState.activeSearchText.isEmpty {
            // The system's own view for this is about searching, and nothing was searched for.
            ContentUnavailableView {
                Label {
                    Text("No Matches", comment: "Shown in place of a list when a search or a filter leaves nothing of it: no chapter in the chapter filter panel, no page in the page lists")
                } icon: {
                    Image(systemName: "line.3.horizontal.decrease")
                }
            } actions: {
                Button("Clear Filters") { navigationState.clearFilters() }
            }
        } else {
            ContentUnavailableView.search(text: navigationState.activeSearchText)
        }
    }
}

/// A page the list follows (the one on screen, the one whose chapter is being named) and where it is. By both: the page that takes a deleted one's place has the number of that one, and a page dragged into another chapter is still the same page.
private struct PagePlace: Equatable {
    var page: PersistentIdentifier?
    var number: Int?
}

// MARK: - Chapter header

/// A chapter's header in the sidebar and the page grid: the title with a disclosure control that folds the chapter's pages away, and how its review stands.
///
/// It is a `DisclosureGroup` used for its *label only* — the pages are not its content. They stay direct children of the enclosing lazy stack/grid `Section`, where they are created lazily and take part in drag reordering; putting them inside the disclosure group would make the whole chapter one eagerly-built child. What the group contributes is the platform's own disclosure control, its expand/collapse accessibility, and keyboard behavior.
///
/// **While the title is being typed** (`isEditing`) the title's text is kept for its place and hidden, and `field` is laid over exactly that place — from *outside* the group's label (`ChapterTitleBoundsKey`). On iOS the label is one button that folds the chapter; a text field inside it would never get its own taps.
///
/// Scrolls with the list (not pinned): a header that floats over the thumbnails is what this replaced.
struct ChapterDisclosureHeader<Field: View>: View {
    let title: String
    let progress: ChapterReviewProgress
    @Binding var isExpanded: Bool
    var isEditing = false
    /// Starts typing the title. On the Mac a Force click on the title does it; `nil` where the title can't be edited.
    var onBeginEditing: (() -> Void)?
    @ViewBuilder var field: Field

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            EmptyView()
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(ChapterHeaderMetrics.titleFont)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    // The whole width up to the badge: where the field goes while the title is typed, and what a Force click may land on.
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(isEditing ? 0 : 1)
                    .accessibilityHidden(isEditing)
                    .anchorPreference(key: ChapterTitleBoundsKey.self, value: .bounds) { isEditing ? $0 : nil }
                #if os(macOS)
                    .background {
                        if !isEditing, let onBeginEditing {
                            ForceClickDetector(action: onBeginEditing)
                        }
                    }
                #endif
                ChapterReviewBadge(progress: progress)
            }
            .contentShape(Rectangle())
        }
        // On iOS a disclosure group's label takes the accent tint, which makes a chapter title read like a link.
        .tint(.primary)
        .accessibilityAddTraits(.isHeader)
        .overlayPreferenceValue(ChapterTitleBoundsKey.self) { bounds in
            GeometryReader { proxy in
                if let bounds {
                    let frame = proxy[bounds]
                    field
                        .frame(width: frame.width, height: frame.height, alignment: .leading)
                        .offset(x: frame.minX, y: frame.minY)
                }
            }
        }
        .padding(.top, 6)
    }
}

extension ChapterDisclosureHeader where Field == EmptyView {
    /// A header whose title can't be edited.
    init(title: String, progress: ChapterReviewProgress, isExpanded: Binding<Bool>) {
        self.init(title: title, progress: progress, isExpanded: isExpanded, field: { EmptyView() })
    }
}

/// Where a chapter header's title is, while it is being typed: the text field is laid over it.
private nonisolated struct ChapterTitleBoundsKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

nonisolated enum ChapterHeaderMetrics {
    /// The title, and the field it turns into.
    static let titleFont = Font.subheadline.weight(.semibold)

    /// The badge's symbols. A size up from the title: the count has to be read inside its circle.
    static var badgeFont: Font {
        #if os(macOS)
        .title3
        #else
        .body
        #endif
    }
}

/// A chapter's header as both page lists show it (thumbnail sidebar, iPhone page grid): the disclosure header, wired to the fold state and to the typing of its title, both of which `NavigationState` keeps for the two lists alike.
struct ChapterSectionHeader: View {
    let section: ChapterSection
    /// The chapter's review progress over all of its pages (`ChapterSections.reviewProgress`), not over what a filter shows of them.
    let progress: ChapterReviewProgress
    let navigationState: NavigationState

    var body: some View {
        if let title = section.title {
            ChapterDisclosureHeader(
                title: title,
                progress: progress,
                isExpanded: Binding(
                    get: { !navigationState.isChapterCollapsed(section.id) },
                    set: { navigationState.setChapter(section.id, collapsed: !$0) }
                ),
                // Read here, so a title being typed re-evaluates the headers on screen and not the list.
                isEditing: navigationState.chapterBeingTitled == section.id,
                onBeginEditing: { navigationState.beginTitlingChapter(at: section.openingPage, reveal: false) }
            ) {
                ChapterTitleField(page: section.openingPage, navigationState: navigationState)
            }
        }
    }
}

// MARK: - Chapter review badge

/// How a chapter's review stands, at the trailing end of its header: a checkmark in a circle when every page has been reviewed, otherwise the number of pages still to review in a filled circle of the same size, in the same place — a badge, but in the header's own secondary color rather than red.
///
/// Both are SF Symbols (`checkmark.circle`, `7.circle.fill`), which is what makes the circles identical. The symbols stop at 50; a larger count is drawn here as a capsule of the circle's height with the number knocked out of it, the way the symbols' numbers are.
struct ChapterReviewBadge: View {
    let progress: ChapterReviewProgress

    /// The height of a circle symbol's frame, measured from one that isn't shown.
    @State private var symbolHeight: CGFloat = 18

    /// How much of a circle symbol's frame the circle itself takes (measured: a 15 pt circle in an 18 pt frame, centered).
    nonisolated static let circleShare: CGFloat = 5.0 / 6.0

    /// The largest count SF Symbols has a numbered circle for.
    nonisolated static let largestSymbolCount = 50

    var body: some View {
        ZStack(alignment: .trailing) {
            // Always there, so every badge takes the same room and the larger counts know how tall a circle is.
            Image(systemName: "circle.fill")
                .hidden()
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { symbolHeight = $0 }

            if progress.isFullyReviewed {
                Image(systemName: "checkmark.circle")
            } else if progress.unreviewedCount <= Self.largestSymbolCount {
                Image(systemName: "\(progress.unreviewedCount).circle.fill")
            } else {
                let diameter = symbolHeight * Self.circleShare
                Text(verbatim: "\(progress.unreviewedCount)")
                    .font(.system(size: diameter * 0.6, weight: .bold, design: .rounded))
                    // Opaque, so that it takes all of the capsule away where it is drawn.
                    .foregroundStyle(.black)
                    .blendMode(.destinationOut)
                    .padding(.horizontal, diameter * 0.3)
                    .frame(minWidth: diameter)
                    .frame(height: diameter)
                    .background(.foreground, in: Capsule())
                    .compositingGroup()
                    // Its trailing edge where a circle's is: the symbols sit inside their frames.
                    .padding(.trailing, (symbolHeight - diameter) / 2)
            }
        }
        .font(ChapterHeaderMetrics.badgeFont)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.description(of: progress))
        .accessibilityValue(progress.pageCount == 1 ? "1 page" : "\(progress.pageCount) pages")
        #if os(macOS)
        .help(Self.description(of: progress))
        #endif
    }

    static func description(of progress: ChapterReviewProgress) -> String {
        if progress.isFullyReviewed {
            String(localized: "All pages reviewed", comment: "Chapter header badge: every page of the chapter is marked as reviewed")
        } else if progress.unreviewedCount == 1 {
            String(localized: "1 page not reviewed", comment: "Chapter header badge")
        } else {
            String(localized: "\(progress.unreviewedCount) pages not reviewed", comment: "Chapter header badge")
        }
    }
}

// MARK: - Chapter title field

/// A stand-in for the model's chapter names, so a preview can show them arriving without asking the model. A value with an identity rather than a bare closure in the environment: closures can't be compared, and SwiftUI would take every update for a change.
struct ChapterSuggestionSource: Equatable {
    private let id = UUID()
    let names: @MainActor () -> AsyncStream<String>

    init(names: @escaping @MainActor () -> AsyncStream<String>) {
        self.names = names
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}

extension EnvironmentValues {
    /// Where a chapter's suggested names come from instead of the model. Nothing in the app sets it; previews do.
    @Entry var chapterSuggestionSource: ChapterSuggestionSource?
}

/// A chapter's title while it is being typed, in the header's place (`NavigationState.chapterBeingTitled` names this chapter for as long as the field exists).
///
/// Return, focus leaving the field, going to another page, and the field going away (scrolled out of the lazy list, the list closed) all keep what was typed; Escape doesn't. An empty field keeps the title the chapter had — for a new chapter, the "Chapter N" it was marked with.
///
/// While the field is open the on-device model is asked for names (`ChapterTitleSuggester`), each offered above the field as it arrives. The field only gathers them and says where it is; the capsules are drawn by the list's `renameSuggestionsOverlay()`.
struct ChapterTitleField: View {
    /// The page that opens the chapter.
    let page: Page
    let navigationState: NavigationState

    /// Where the names come from, for previews; `nil` — everywhere else — asks the model.
    @Environment(\.chapterSuggestionSource) private var suggestionSource

    @State private var draft = ""
    #if os(iOS)
    /// iOS only: the whole title has been selected for the start of the typing (see `body`).
    @State private var hasSelectedTitle = false
    #endif
    /// The model's names for this chapter, in the order they arrived.
    @State private var suggestions: [String] = []
    /// Escape: what was typed is not kept.
    @State private var isCancelled = false
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField("Chapter title", text: $draft)
            .textFieldStyle(.plain)
            .font(ChapterHeaderMetrics.titleFont)
            .focused($isFocused)
            .onSubmit { finish() }
            // Focus leaving the field ends the typing and keeps the title, as for a project's name on Home.
            .onChange(of: isFocused) { _, focused in
                if !focused { finish() }
            }
            // On iOS a tap on a page doesn't move focus (only with a keyboard attached: `PageListKeyboard`); going to another page ends the typing there too. The page itself is watched and not its number, which an import changes when it separates a scan in front of it. Nor does Import Status giving way to the page end it: nobody went anywhere.
            .onChange(of: navigationState.currentPage) { old, new in
                if let old, let new, old !== new { finish() }
            }
        #if os(macOS)
            .onExitCommand { cancel() }
        #else
            // A hardware keyboard on iPad/iPhone.
            .onKeyPress(.escape) {
                cancel()
                return .handled
            }
        #endif
            .onAppear {
                draft = page.sectionTitle ?? ""
                // Delay to ensure the field is mounted before focusing
                Task {
                    try? await Task.sleep(for: .milliseconds(100))
                    isFocused = true
                }
            }
        #if os(iOS)
            // The whole title is selected when the typing begins, so that typing replaces "Chapter 3" (the Mac's field does that by itself; an iOS field starts with the insertion point at the end). Done on the text field, once it is really editing: a `TextSelection` binding set when the focus is asked for was replaced by that insertion point whenever the field took a moment to become first responder — every time the page grid was still on its way up (seen in the simulator).
            .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)) { notification in
                guard !hasSelectedTitle, let textField = notification.object as? UITextField, textField.text == draft else { return }
                hasSelectedTitle = true
                Task {
                    textField.selectedTextRange = textField.textRange(from: textField.beginningOfDocument, to: textField.endOfDocument)
                }
            }
        #endif
            .onDisappear {
                // However the field went: scrolled out of the lazy list, its list closed, the typing ended from elsewhere.
                if !isCancelled { commit() }
                if navigationState.chapterBeingTitled == page.persistentModelID {
                    navigationState.endTitlingChapter()
                }
            }
            // Lives as long as the field does: ending the typing, by any route, stops the model.
            .task { await gatherSuggestions() }
            .anchorPreference(key: RenameSuggestionsKey.self, value: .bounds) { field in
                guard isFocused, !suggestions.isEmpty else { return nil }
                return RenameSuggestions(field: field, titles: suggestions, prefersAbove: true, style: .pageList, choose: choose)
            }
            .accessibilityLabel("Chapter title")
            // The names above the field are gone as soon as the keyboard's focus leaves it, so they are also chosen from here.
            // Without a pointer: the arrow keys and VoiceOver's actions (RenameSuggestions.swift).
            .renameSuggestionKeys(suggestions, text: $draft, choose: choose)
    }

    /// Asks for names when the typing begins. Where there is nobody to ask — the setting is off, Apple Intelligence isn't available, the page hasn't been read yet — this simply does nothing.
    private func gatherSuggestions() async {
        suggestions = []
        let names: AsyncStream<String>
        if let suggestionSource {
            names = suggestionSource.names()
        } else {
            guard ChapterTitleSuggester.isEnabled(), ProjectTitleSuggester.isModelAvailable,
                  let evidence = ChapterTitleSuggester.evidence(forChapterStartingAt: page) else { return }
            names = ChapterTitleSuggester.titleSuggestions(from: evidence)
        }
        for await title in names {
            suggestions.append(title)
            // The model tends to hand over its names in one burst; a beat between them lets each arrive on its own.
            try? await Task.sleep(for: .milliseconds(140))
        }
        RenameSuggestions.announce(suggestions)
    }

    /// A suggestion was chosen: it is the title, as if it had been typed and confirmed.
    private func choose(_ title: String) {
        draft = title
        finish()
    }

    private func finish() {
        commit()
        navigationState.endTitlingChapter()
    }

    private func cancel() {
        isCancelled = true
        navigationState.endTitlingChapter()
    }

    /// Writes the title if there is one to write. Safe to call twice (the second finds nothing changed), and after the page stopped opening a chapter or left the project (nothing is written — and a deleted page is never read).
    private func commit() {
        guard navigationState.selectedDocument?.unwrappedPages.contains(where: { $0.persistentModelID == page.persistentModelID }) == true,
              page.sectionTitle?.isEmpty == false else { return }
        navigationState.setChapterTitle(draft, for: page)
    }
}

// MARK: - Arrow keys

/// How a click on a page gives its list the keyboard. The focus itself is kept in `PageListKeys`: a `@FocusState` of the list would run the whole list each time the focus comes or goes.
@Observable
final class PageListKeyboard {
    fileprivate var requests = 0

    /// What the list shows, for the arrow keys: see `PageListKeys` for why they don't hold it themselves.
    @ObservationIgnored fileprivate var sections: [ChapterSection] = []

    /// A page was chosen in the list. Asks for the keyboard if that was a click.
    ///
    /// Mac: not when VoiceOver or Voice Control pressed the thumbnail, or Space did. Whatever they are on would lose the focus. The last event is then an old one, or a key.
    ///
    /// iPad: only with a keyboard attached. Without one a tap would do nothing but put away the software keyboard of someone writing in the text beside the list.
    func pageWasClicked() {
        #if os(macOS)
        guard let event = NSApp.currentEvent, event.type == .leftMouseUp, ProcessInfo.processInfo.systemUptime - event.timestamp < 1 else { return }
        #else
        guard GCKeyboard.coalesced != nil else { return }
        #endif
        requests += 1
    }
}

/// Gives a page list the keyboard: Up and Down go to the previous and the next page as listed, with ⇧ they extend the selection, Space and Return do what a click on the page on screen does. `sections` is what the list shows.
///
/// ## What has the focus
/// An empty element behind the list, from when a page is clicked, or Tab gets there, until something else takes the keyboard. Not the scroll view itself: around it, "focused" also means that a thumbnail inside has the focus, so there would be no way to take the keys over from one that Tab went to and that is scrolled away by the first arrow key. And its focus ring could not be turned off without that of the thumbnails.
///
/// With Keyboard Navigation on (System Settings), Tab goes on from here to the thumbnails. An arrow key pressed on one of those takes the keyboard back to the list: a key goes up from whatever has the focus, and the handler is around them all. Space and Return are left to the thumbnail there.
///
/// Tried outside the app: 500 pages in a lazy stack with sections, a folded chapter between, 250 steps down and back at 30 a second (macOS 27.4), 30 on an iPad (27.3). No key was lost.
///
/// ## What the handlers hold
/// Nothing but weak references. SwiftUI keeps the closures of `onKeyPress` after the view has gone (macOS 27.4), and with them went the closed project: `ClosedProjectTests` found it. So they aren't methods of this modifier, and the sections, which are the project's pages, are kept by `keyboard`.
///
/// ## iPad
/// Tab goes from one text to the next there and passes over the list, so it is a tap that gives it the keyboard. (Full Keyboard Access has its own way of going through the thumbnails.) The page grid has none of this: a tap on a page closes it.
struct PageListKeys: ViewModifier {
    let navigationState: NavigationState
    let sections: [ChapterSection]
    let keyboard: PageListKeyboard

    @FocusState private var isFocused: Bool

    #if os(macOS)
    /// The keyboard came by the keyboard. After a click the outlined page is enough, as in any sidebar.
    @State private var showsFocusRing = false
    #endif

    func body(content: Content) -> some View {
        // Not observed, so setting it here has nothing run again. It is what the list shows from this update on.
        keyboard.sections = sections
        return content
            .background {
                Color.clear
                    .focusable()
                    #if os(macOS)
                    .focusEffectDisabled(!showsFocusRing)
                    #endif
                    .focused($isFocused)
                    .onKeyPress(keys: [.space, .return], phases: .down) { [weak navigationState] press in
                        guard press.modifiers.isDisjoint(with: Self.commandModifiers), let navigationState, let page = navigationState.currentPage else { return .ignored }
                        navigationState.choosePage(page)
                        return .handled
                    }
                    #if os(macOS)
                    // VoiceOver goes where the keyboard goes, and says this. What the arrows lead to is announced by the review view, as for any page that is turned.
                    .accessibilityElement()
                    .accessibilityLabel("Pages")
                    .accessibilityHint(Text("Use the Up Arrow and Down Arrow keys to go to another page", comment: "VoiceOver hint of the page list while it has the keyboard focus"))
                    #else
                    .accessibilityHidden(true)
                    #endif
            }
            .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { [weak navigationState, weak keyboard, isFocused = $isFocused] press in
                guard let navigationState, let keyboard, Self.step(press, in: keyboard.sections, of: navigationState) else { return .ignored }
                isFocused.wrappedValue = true
                return .handled
            }
            .onChange(of: keyboard.requests) { isFocused = true }
            #if os(macOS)
            .onChange(of: isFocused) { _, isFocused in
                if isFocused { showsFocusRing = NSApp.currentEvent?.type == .keyDown }
            }
            #else
            // From a text that is being edited the focus doesn't come over at the first try: the text lets go of it, and nobody has it (iPadOS 27.3).
            .task(id: keyboard.requests) {
                guard keyboard.requests > 0 else { return }
                for _ in 0..<5 {
                    guard (try? await Task.sleep(for: .milliseconds(60))) != nil, !isFocused else { return }
                    isFocused = true
                }
            }
            // The first time anybody asks, the answer is that there is no keyboard: GameController begins looking then.
            .onAppear { _ = GCKeyboard.coalesced }
            #endif
    }

    /// - Returns: `false` for a key that is somebody else's.
    private static func step(_ press: KeyPress, in sections: [ChapterSection], of navigationState: NavigationState) -> Bool {
        // In a chapter's title they are the text field's. With ⌘, ⌥ or ⌃ they are somebody else's: ⌥⌘ moves the page, also while the command isn't available.
        guard navigationState.chapterBeingTitled == nil, press.modifiers.isDisjoint(with: commandModifiers) else { return false }
        #if os(macOS)
        // The key is held down and the pages can't keep up. The presses that wait would go on turning pages after it was let go.
        if press.phase == .repeat, let event = NSApp.currentEvent, ProcessInfo.processInfo.systemUptime - event.timestamp > 0.1 { return true }
        #endif
        let isExtending = press.modifiers.contains(.shift)
        #if os(iOS)
        // A selection lives in Select mode here (`PageSelection.swift`).
        if isExtending { navigationState.selection.begin() }
        #endif
        navigationState.stepThroughList(by: press.key == .downArrow ? 1 : -1, extendingSelection: isExtending, in: sections)
        return true
    }

    private static let commandModifiers: EventModifiers = [.command, .option, .control]
}

// MARK: - Page List

/// The scrolling thumbnail column, in chapter sections. Takes the sections with their pages already filtered (`NavigationState.listedSections`) so the filter doesn't re-run here, and keeps the reorder plumbing out of the sidebar's own body.
///
/// ## Reordering
/// The documented shape for a sectioned reorderable list: every section's `ForEach` is `.reorderable(collectionID:)` with the section's identity, inside one `.reorderContainer(for:in:isEnabled:move:)`. (The plain `.reorderable()` for a single collection can't tell "the end of this chapter" from "the top of the next".) A drop therefore says which *chapter* it landed in as well as which page it landed before, and `NavigationState.applyReorder` moves the pages into that chapter (see `ChapterSections` for why chapters are containers). A folded chapter contributes no rows, so dragging past it is a short trip; drop on either side of its header to put a page before or after the chapter.
struct ThumbnailPageList: View {
    let sections: [ChapterSection]
    /// Every page of the project, in order, whatever `sections` shows of them.
    let sortedPages: [Page]
    /// What the pages are called (`Document.pageLabels`).
    let labels: PageLabels
    let document: Document
    let navigationState: NavigationState
    let isReorderEnabled: Bool
    /// The import running in this project, for the indicators beside page labels.
    var activity: ImportActivity?
    var actions = PageActions()
    let menuRequests: PageMenuRequests
    /// A page was clicked or tapped, whatever that did to it.
    var onClick: () -> Void = {}

    /// Every draft illustration, in one query, instead of each cell faulting in its page's captures to look for one.
    @Query(filter: #Predicate<PageCapture> { $0.isDraft }) private var draftCaptures: [PageCapture]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let collapsed = navigationState.collapsedChapters
        // Read once for the list: a cell is told whether it is selected.
        let selectedIDs = navigationState.selection.ids
        let isSelecting = navigationState.selection.isSelecting
        let cellActions = PageListActions(navigationState: navigationState, sortedPages: sortedPages)
        let pagesWithDrafts = Set(draftCaptures.compactMap { $0.page?.persistentModelID })
        // Counted over the whole project: a filter must not make a chapter look reviewed.
        let reviewProgress = ChapterSections.reviewProgress(for: sortedPages)

        LazyVStack(spacing: 10) {
            ForEach(sections) { section in
                Section {
                    if !section.isFolded(in: collapsed) {
                        ForEach(section.pages) { page in
                            ListedPage(
                                page: page,
                                isReviewed: page.isDone,
                                navigationState: navigationState,
                                label: labels[page.pageNumber],
                                hasDraftCaptures: pagesWithDrafts.contains(page.persistentModelID),
                                activity: activity,
                                isInSelection: selectedIDs.contains(page.persistentModelID),
                                showsSelectionMark: isSelecting,
                                cellActions: cellActions,
                                onClick: onClick
                            )
                            .pageContextMenu(for: page, in: document, navigationState: navigationState, actions: actions, requests: menuRequests)
                            .id(page.persistentModelID)  // Use stable model ID for animation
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
        // ⚠️ `weak`, and nothing else of this view in here. In a `NavigationSplitView`, SwiftUI never lets go of a reorder container (macOS and iOS 27; also in an app of twenty lines). On iPad it holds on to this closure too, and every project someone closed stayed in memory with it.
        .reorderContainer(for: Page.self, in: PersistentIdentifier.self, isEnabled: isReorderEnabled) { [weak navigationState] difference in
            let targetID: PersistentIdentifier?
            switch difference.destination.position {
            case .before(let id): targetID = id
            case .end: targetID = nil
            }
            navigationState?.applyReorder(of: difference.sources, toChapter: difference.destination.collectionID, before: targetID)
        }
        .pageSelectionDrag(navigationState: navigationState, isEnabled: isReorderEnabled)
    }
}

/// A page in the list, and whether it is the one on screen. This is what a page turn runs again, for the pages in view; of their thumbnails, only the two that change are drawn.
private struct ListedPage: View {
    let page: Page
    /// See `ThumbnailView.isReviewed`: read by the list, because this isn't run again when it is.
    let isReviewed: Bool
    let navigationState: NavigationState
    let label: PageDisplayLabel
    let hasDraftCaptures: Bool
    let activity: ImportActivity?
    let isInSelection: Bool
    let showsSelectionMark: Bool
    let cellActions: PageListActions
    let onClick: () -> Void

    var body: some View {
        let isOnScreen = navigationState.currentPageNumber == page.pageNumber

        ThumbnailView(
            page: page,
            isReviewed: isReviewed,
            isSelected: isOnScreen,
            label: label,
            hasDraftCaptures: hasDraftCaptures,
            activity: activity,
            isInSelection: isInSelection,
            showsSelectionMark: showsSelectionMark,
            cellActions: cellActions.actions(for: page, isOnScreen: isOnScreen)
        ) {
            #if os(macOS)
            // The click is about pages now, so ⌘⌫ is too: it must not go on editing the text (`TextEditingFocus`).
            TextEditingFocus.endEditing()
            #endif
            // Shows the page — or, with ⌘ or ⇧ held (the Mac) or in Select mode (iOS), selects it.
            navigationState.choosePage(page, modifiers: .current)
            onClick()
        }
        .equatable()
    }
}

extension View {
    /// Makes a drag that starts on a selected page carry every selected page — for a list whose pages are `reorderable` (apply it right after `reorderContainer`). The system then shows the pages as one stack with a count, and the reorder container's `move` is handed all of them.
    ///
    /// The payload (`PageDragItem`) is private to the list; with reordering off there is nothing to drag.
    func pageSelectionDrag(navigationState: NavigationState, isEnabled: Bool) -> some View {
        // ⚠️ `weak`, for the same reason as at `reorderContainer`: the selection below is a closure too (an autoclosure, asked when a drag begins).
        weak let state = navigationState
        return dragContainer(for: PageDragItem.self) { (ids: [PersistentIdentifier]) in
            isEnabled ? ids.map(PageDragItem.init(id:)) : []
        }
        // In page order: that is the order they arrive in, whichever was selected first.
        .dragContainerSelection(state?.selectedPages.map(\.persistentModelID) ?? [])
    }
}

// MARK: - Filter Bar

/// Status and chapter filter + text search. Its inputs are just the filter state and the two counts, so page navigation and reordering don't rebuild its localized strings. (The chapter filter is read from `navigationState` by the menu itself.)
struct ThumbnailFilterBar: View {
    @Binding var filterOption: PageFilterOption
    @Binding var searchText: String
    let visiblePageCount: Int
    let totalPageCount: Int
    /// See `PageStatusFilterMenu.showsStateLabel`: `nil` follows the accessibility setting; previews say.
    var showsFilterStateLabel: Bool?
    /// Where the chapter filter is kept; `nil` in previews of the bar alone.
    var navigationState: NavigationState?

    @FocusState private var isSearchFieldFocused: Bool

    var body: some View {
        // The menu's label carries the field's leading and vertical insets (they are part of its hit target), so the stack adds no spacing or padding there.
        HStack(spacing: 0) {
            PageStatusFilterMenu(
                filterOption: $filterOption,
                visiblePageCount: visiblePageCount,
                totalPageCount: totalPageCount,
                style: .searchField,
                showsStateLabel: showsFilterStateLabel,
                navigationState: navigationState
            )

            TextField("Search project", text: $searchText)
                .textFieldStyle(.plain)
                .focused($isSearchFieldFocused)
                .modifier(SearchFieldRequest(navigationState: navigationState, isFocused: $isSearchFieldFocused))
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
                    #if os(iOS)
                        // The end of the bar, all of it: beside the symbol a finger would land in the text field.
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(.rect)
                    #endif
                }
                .buttonStyle(.plain)
                #if os(macOS)
                .padding(.leading, 8)
                #endif
                .accessibilityLabel("Clear text filter")
                .help("Clear search filter")
            }
        }
        .padding(.trailing, trailingPadding)
        // The field is as tall as its tallest part wants to be; the menu's capsule fills that height.
        .fixedSize(horizontal: false, vertical: true)
        .glassEffect()
        .padding(8)
    }

    /// On iOS the button that ends the search brings its own space.
    private var trailingPadding: CGFloat {
        #if os(iOS)
        searchText.isEmpty ? 8 : 0
        #else
        8
        #endif
    }

    private func endSearch() {
        searchText = ""
        isSearchFieldFocused = false
    }
}

/// Puts the insertion point in a page list's search field when Edit ▸ Search asks for it (`NavigationState.isSearchFieldRequested`). On both page lists' fields.
///
/// The command may have to bring the list on screen first. The request waits for the field, which does what is asked from the moment it appears, and until it really has the focus: one that is still sliding in, or whose sheet is, doesn't always take it.
struct SearchFieldRequest: ViewModifier {
    /// `nil` in previews of the filter bar alone.
    let navigationState: NavigationState?
    @FocusState.Binding var isFocused: Bool

    func body(content: Content) -> some View {
        content.task(id: navigationState?.isSearchFieldRequested) {
            guard let navigationState, navigationState.isSearchFieldRequested else { return }
            for _ in 0..<40 {
                isFocused = true
                guard (try? await Task.sleep(for: .milliseconds(50))) != nil else { return }
                if isFocused { break }
            }
            navigationState.isSearchFieldRequested = false
        }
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

/// What a page is called, under its thumbnail: "Page 5", the printed number once the project has numbering ("Page iv"), or "Import Page 5 of 180" for a page the numbering leaves out — with a spinner to its left while the page is waiting to be read. During an import that looks for page numbers the number comes with the page's text, and "Page" has the spinner in its place until then. Shared by the sidebar and the compact grid.
struct PageLabelText: View {
    let page: Page
    let isSelected: Bool
    /// Resolved once for the whole list by the caller (`Document.pageLabels`), not per cell.
    let label: PageDisplayLabel
    var activity: ImportActivity?
    var font: Font = .caption

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: 4) {
            if let name = ImportActivity.name(of: page, otherwise: label, in: activity) {
                PageReadingIndicator(page: page, activity: activity)
                Text(name.short)
                    // At the accessibility sizes a thumbnail is narrower than "Page 123", and what is cut out of the middle is the number.
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    .truncationMode(.middle)
                    .multilineTextAlignment(.center)
            } else {
                Text("Page")
                ProgressView()
                    .controlSize(.mini)
            }
        }
        .font(font)
        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
        // The page above it says all of this, the spinner included (`spokenPageName`, `SpokenPageState`).
        .accessibilityHidden(true)
    }
}

// MARK: - Thumbnail image

/// A page's thumbnail, decoded off the main actor and kept in `ThumbnailCache`, with the page's rotation and display adjustments applied. Shows nothing while the first decode is under way (a few milliseconds), and the "no image" symbol for a page that has no thumbnail at all.
///
/// Also nothing for a page another device has deleted, for as long as the list or the card on Home still has it. The thumbnail is read from the store when it is asked for, and for such a page that ends the app (ModelLiveness.swift). Only the thumbnails on screen ask, so the query is no loop over the project.
struct PageThumbnailImage: View {
    let page: Page

    @State private var decoded: CGImage?

    var body: some View {
        if page.existsInStore {
            thumbnail
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private var thumbnail: some View {
        let data = page.thumbnailData
        let key = ThumbnailCache.Key(page: page.persistentModelID, byteCount: data?.count ?? 0)

        Group {
            if let image = ThumbnailCache.shared.image(for: key) ?? decoded {
                Image(decorative: image, scale: 1, orientation: PlatformImage.imageOrientation(rotation: page.rotation))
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

// MARK: - Page state

/// On a page with draft illustrations: the reviewer's cue that a rescan is pending. Shared by the sidebar and the compact grid; VoiceOver hears of it in the cell's value (`Page.spokenState`).
struct DraftIllustrationsFlag: View {
    var body: some View {
        Image(systemName: "flag.fill")
            .font(.caption)
            .foregroundStyle(.white)
            .padding(4)
            .background(.orange, in: Circle())
    }
}

extension Page {
    /// What VoiceOver says about a page in a list, after its name. A cell has a label of its own, which replaces whatever the marks drawn on it say, so everything they show has to be in here.
    /// - Parameter reading: where the page stands in an import (`ImportActivity.status(of:in:)`). A cell doesn't ask for it itself, see `SpokenPageState`.
    func spokenState(hasDraftCaptures: Bool, reading: ImportActivity.PageStatus? = nil) -> String {
        var parts = [isDone
            ? String(localized: "Reviewed", comment: "Accessibility value for reviewed page")
            : String(localized: "Not reviewed", comment: "Accessibility value for unreviewed page")]
        if hasDraftCaptures { parts.append(String(localized: "Has draft scans")) }
        switch reading {
        case .reading, .queued: parts.append(String(localized: "Being processed"))
        case .waiting: parts.append(String(localized: "Not Recognized Yet"))
        case nil: break
        }
        return parts.formatted(.list(type: .and, width: .narrow))
    }
}

/// What VoiceOver says about a page of a list after its name, wherever an import stands with it. A type of its own, so that it, and not the cell, is what an import that goes on to the next page re-evaluates.
struct SpokenPageState: ViewModifier {
    let page: Page
    /// `page.isDone`, so that this is run again when it changes, however it does.
    let isReviewed: Bool
    let hasDraftCaptures: Bool
    let activity: ImportActivity?

    func body(content: Content) -> some View {
        content.accessibilityValue(page.spokenState(hasDraftCaptures: hasDraftCaptures, reading: ImportActivity.status(of: page, in: activity)))
    }
}

// MARK: - Thumbnail

/// One page thumbnail with its label. The context menu is attached by the list (`pageContextMenu`).
struct ThumbnailView: View {
    let page: Page
    /// `page.isDone`. Handed in by the list: a mark made on another device reaches the page object without a word to anybody, and only the list is run again then (ProjectLibrary.swift).
    let isReviewed: Bool
    /// The page on screen.
    let isSelected: Bool
    let label: PageDisplayLabel
    /// Whether the page has illustrations still flagged as drafts — resolved by the list in one query.
    var hasDraftCaptures = false
    var activity: ImportActivity?
    /// One of the pages selected for a command to act on (`NavigationState.selection`): tinted, so it reads as selected beside the page on screen, which is only outlined.
    var isInSelection = false
    /// Select mode (iOS): every page carries a selection circle, and a tap selects.
    var showsSelectionMark = false
    let cellActions: PageCellActions
    let action: () -> Void

    var body: some View {
        VStack(spacing: 4) {
            Button(action: action) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(isInSelection ? AnyShapeStyle(Color.accentColor.opacity(0.22)) : AnyShapeStyle(Color.gray.opacity(0.1)))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(isSelected || isInSelection ? Color.accentColor : Color.clear, lineWidth: 3)
                        )

                    PageThumbnailImage(page: page)
                        .padding(4)

                    if isReviewed {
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

                }
                .aspectRatio(8.5/11, contentMode: .fit)
                .overlay(alignment: .bottomLeading) {
                    if hasDraftCaptures {
                        DraftIllustrationsFlag()
                            .padding(8)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if showsSelectionMark {
                        PageSelectionMark(isSelected: isInSelection)
                            .transition(.opacity)
                    }
                }
            }
            .buttonStyle(.plain)
            .spokenPageName(of: page, label: label, activity: activity)
            .modifier(SpokenPageState(page: page, isReviewed: isReviewed, hasDraftCaptures: hasDraftCaptures, activity: activity))
            // In Select mode only what the circle shows: the page on screen is outlined there too, but no command acts on it unless it is chosen.
            .accessibilityAddTraits(isInSelection || (isSelected && !showsSelectionMark) ? .isSelected : [])
            .modifier(cellActions)
            .accessibilityHint(showsSelectionMark
                ? String(localized: "Selects this page", comment: "Accessibility hint for a page thumbnail while selecting pages")
                : String(localized: "Opens this page", comment: "Accessibility hint for page thumbnail button"))

            PageLabelText(page: page, isSelected: isSelected || isInSelection, label: label, activity: activity)
        }
    }
}

/// By everything that is drawn. Not by `action`, which can't be compared: it always does the same for the same page.
///
/// ⚠️ A new property that changes how the thumbnail looks belongs in here, or the thumbnail goes on looking as before.
extension ThumbnailView: @MainActor Equatable {
    static func == (a: Self, b: Self) -> Bool {
        a.page === b.page && a.isReviewed == b.isReviewed && a.isSelected == b.isSelected && a.label == b.label && a.hasDraftCaptures == b.hasDraftCaptures
            && a.activity === b.activity && a.isInSelection == b.isInSelection && a.showsSelectionMark == b.showsSelectionMark
            && a.cellActions.isSame(as: b.cellActions)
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

/// A chapter being named in place: Mark Chapter Start on the third page made it "Chapter 2" and turned its header into a text field; names arrive above it one at a time (here from a stand-in for the model).
#Preview("Naming a chapter") {
    let container = previewContainer()
    let document = Document(name: "The Wind in the Willows", totalPages: 4)
    container.mainContext.insert(document)
    let pages = (1...4).map { Page(pageNumber: $0, text: "Page \($0)", imageData: nil, originalFileName: "page\($0).jpg") }
    for page in pages { page.document = document }
    document.pages = pages
    pages[0].sectionTitle = "The River Bank"
    pages[0].isDone = true
    pages[1].isDone = true
    try? container.mainContext.save()

    let navigationState = NavigationState()
    navigationState.setupNavigation(for: document)
    navigationState.beginTitlingChapter(at: pages[2])

    return ThumbnailSidebar(document: document, navigationState: navigationState)
        .environment(\.chapterSuggestionSource, ChapterSuggestionSource {
            AsyncStream { continuation in
                Task {
                    for name in ["The Open Road", "Chapter II: The Open Road", "A Journey by Caravan"] {
                        try? await Task.sleep(for: .milliseconds(600))
                        continuation.yield(name)
                    }
                    continuation.finish()
                }
            }
        })
        .modelContainer(container)
        .frame(width: 220, height: 760)
}

/// Several pages selected: tinted on the Mac (⌘- and ⇧-click); on iOS in Select mode, with the selection circles and the bar under the list.
#Preview("Selecting pages") {
    let container = previewContainer()
    let document = Document(name: "Sample Document", totalPages: 5)
    container.mainContext.insert(document)
    let pages = (1...5).map { Page(pageNumber: $0, text: "Page \($0)", imageData: nil, originalFileName: "page\($0).jpg") }
    for page in pages { page.document = document }
    document.pages = pages
    pages[3].isDone = true
    try? container.mainContext.save()

    let navigationState = NavigationState()
    navigationState.setupNavigation(for: document)
    #if os(iOS)
    navigationState.selection.begin()
    #endif
    navigationState.selectPages([pages[0], pages[1], pages[3]].map(\.persistentModelID))

    return NavigationStack {
        ThumbnailSidebar(document: document, navigationState: navigationState)
    }
    .modelContainer(container)
    .frame(width: 220, height: 760)
}

/// The badge at the end of a chapter's header: reviewed, counts the symbols have, and the counts drawn here.
#Preview("Chapter review badges") {
    VStack(alignment: .leading, spacing: 4) {
        ForEach([0, 1, 7, 12, 50, 51, 128, 1204], id: \.self) { count in
            ChapterDisclosureHeader(
                title: count == 0 ? "Reviewed" : "\(count) to review",
                progress: ChapterReviewProgress(pageCount: max(count, 3), unreviewedCount: count),
                isExpanded: .constant(count % 2 == 0)
            )
        }
    }
    .padding()
    .frame(width: 220)
}

/// A project that is still importing: Import Status pinned on top (selected), two pages read, the third being read, the rest queued. The first shows its page number; the second shows none, and may get it from the pages to come.
#Preview("Importing") {
    let container = previewContainer()
    let document = Document(name: "Sample Document", totalPages: 5)
    container.mainContext.insert(document)
    let read = (1...2).map { Page(pageNumber: $0, text: "Here's to the crazy ones.", imageData: nil, originalFileName: "page\($0).jpg") }
    let waiting = (3...5).map { Page(pending: $0, imageData: nil, originalFileName: "page\($0).jpg") }
    let pages = read + waiting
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
        completedCount: 2,
        totalCount: 5
    )
    activity.seenPageNumbers = [read[0].uuid!: "xii"]

    return ScrollView {
        ThumbnailPageList(
            sections: ChapterSections.sections(for: document.sortedPages),
            sortedPages: document.sortedPages,
            labels: document.pageLabels(),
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

