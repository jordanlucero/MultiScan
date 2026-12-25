//
//  ChapterFilterPanel.swift
//  MultiScan
//
//  The project's chapters with a checkbox each: which chapters the page lists show. Opened by "Filter by Chapter…" in the filter menu (`PageStatusFilterMenu`), as a popover hanging from that control — on iPhone, where a popover has no room, the system makes it a sheet. ⚠️ On the Mac this has only been looked at in its preview, not clicked through.
//
//  Modeled on a spreadsheet's quick filter: every value with its count, a search field for a long list, Select All / Deselect All for what the search lists, and Show Selected to see only what is checked. **Changes apply as they are made** — the list behind the panel follows every click — so there is nothing to confirm and nothing to cancel.
//
//  ## Nothing checked means every chapter
//  Checking a chapter narrows the page list to it; checking more adds them. That makes "just this chapter" one click, where a list that starts all-checked needs Deselect All first. The filter itself is `NavigationState.chapterFilter` (see `PageFilter.swift`); this view only shows it and asks for changes (`setChapters(_:shown:)`).
//
//  The pages in front of the first chapter are a row too ("Before First Chapter"), when the project has any: without it they couldn't be asked for.
//

import SwiftUI
import SwiftData

struct ChapterFilterPanel: View {
    let navigationState: NavigationState

    @State private var search = ""
    /// "Show Selected": only the checked chapters are listed.
    @State private var selectedOnly = false
    @FocusState private var isSearchFocused: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        // Read once per update: the rows come from a walk over the project's pages.
        let options = navigationState.selectedDocument.map { ChapterFilter.options(for: $0.sortedPages) } ?? []
        let selected = navigationState.chapterFilter.intersection(options.map(\.id))
        // With nothing checked there is nothing "selected" to narrow the list to; the switch waits for the next check.
        let showsSelectedOnly = selectedOnly && !selected.isEmpty
        let listed = options.filter { option in
            (search.isEmpty || option.displayTitle.localizedStandardContains(search))
                && (!showsSelectedOnly || selected.contains(option.id))
        }

        #if os(macOS)
        VStack(spacing: 10) {
            Text("Filter by Chapter")
                .font(.headline)
                .lineLimit(1)
            searchField
            controls(options: options, listed: listed, selected: selected, showsSelectedOnly: showsSelectedOnly)
            Divider()
            list(options: options, listed: listed, selected: selected)
        }
        .padding(12)
        .frame(width: 320)
        .onAppear { isSearchFocused = true }
        #else
        NavigationStack {
            List {
                Section {
                    controls(options: options, listed: listed, selected: selected, showsSelectedOnly: showsSelectedOnly)
                }
                Section {
                    ForEach(listed) { option in
                        row(option, isShown: selected.contains(option.id))
                    }
                }
            }
            .overlay {
                if listed.isEmpty { ContentUnavailableView.search(text: search) }
            }
            .searchable(text: $search, prompt: "Search chapters")
            .navigationTitle("Filter by Chapter")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        // As a popover (iPad, a wide iPhone); a sheet takes its size from the detents.
        .frame(idealWidth: 380, idealHeight: 560)
        .presentationDetents([.medium, .large])
        #endif
    }

    /// Select All / Deselect All and Show Selected / Show All. Like the spreadsheet filter this is modeled on, the first acts on whatever the search currently lists.
    private func controls(
        options: [ChapterFilterOption],
        listed: [ChapterFilterOption],
        selected: Set<ChapterFilterKey>,
        showsSelectedOnly: Bool
    ) -> some View {
        let everyListedIsSelected = !listed.isEmpty && listed.allSatisfy { selected.contains($0.id) }
        // Showing the selected ones only says something while some chapters are and some aren't.
        let canShowSelected = showsSelectedOnly || (!selected.isEmpty && selected.count < options.count)
        return HStack {
            textButton(everyListedIsSelected ? "Deselect All" : "Select All", isEnabled: !listed.isEmpty) {
                navigationState.setChapters(listed.map(\.id), shown: !everyListedIsSelected)
            }
            Spacer()
            textButton(showsSelectedOnly ? "Show All" : "Show Selected", isEnabled: canShowSelected) {
                selectedOnly = !showsSelectedOnly
            }
        }
        .font(.callout)
    }

    private func textButton(_ title: LocalizedStringKey, isEnabled: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            #if os(macOS)
            .buttonStyle(.plain)
            .foregroundStyle(isEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            #else
            // Two buttons in one list row: borderless is what lets each take its own taps.
            .buttonStyle(.borderless)
            #endif
            .disabled(!isEnabled)
    }

    private func row(_ option: ChapterFilterOption, isShown: Bool) -> some View {
        Button {
            navigationState.setChapters([option.id], shown: !isShown)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isShown ? Self.checkedSymbol : Self.uncheckedSymbol)
                    .font(.title3)
                    .foregroundStyle(isShown ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                Text(verbatim: option.displayTitle)
                    .lineLimit(1)
                    // The group without a chapter isn't a title of the project's: set apart, as a blank value is.
                    .foregroundStyle(option.title == nil ? .secondary : .primary)
                Spacer(minLength: 8)
                Text(verbatim: option.pageCount.formatted())
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        // Plain on iOS too: a list row's button would draw the title and the count in the accent color.
        .buttonStyle(.plain)
        #if os(macOS)
        .help(option.displayTitle)
        #endif
        // ⚠️ Not `accessibilityElement(children: .ignore)`: that makes a new element, which doesn't have the button's action.
        .accessibilityLabel(option.displayTitle)
        .accessibilityValue(option.pageCount == 1 ? "1 page" : "\(option.pageCount) pages")
        .accessibilityAddTraits(isShown ? .isSelected : [])
    }

    #if os(macOS)
    private static let checkedSymbol = "checkmark.square.fill"
    private static let uncheckedSymbol = "square"
    private static let rowHeight: CGFloat = 28

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search chapters", text: $search)
                .textFieldStyle(.plain)
                .focused($isSearchFocused)
            if !search.isEmpty {
                Button {
                    search = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Clear text filter")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.tint, lineWidth: isSearchFocused ? 2 : 0))
    }

    /// The Mac's list. Its height follows the number of chapters, not the search, so the popover doesn't jump around while a name is typed.
    private func list(options: [ChapterFilterOption], listed: [ChapterFilterOption], selected: Set<ChapterFilterKey>) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(listed) { option in
                    row(option, isShown: selected.contains(option.id))
                        .frame(height: Self.rowHeight)
                    Divider()
                }
            }
        }
        .overlay {
            if listed.isEmpty {
                Text("No Matches", comment: "Shown in place of a list when a search or a filter leaves nothing of it: no chapter in the chapter filter panel, no page in the page lists")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(height: CGFloat(min(max(options.count, 3), 12)) * (Self.rowHeight + 1))
    }
    #else
    private static let checkedSymbol = "checkmark.circle.fill"
    private static let uncheckedSymbol = "circle"
    #endif
}

// MARK: - Previews

/// A project with front matter and four chapters; the second and third are checked.
private func chapterFilterPreviewState(in container: ModelContainer) -> NavigationState {
    let document = Document(name: "The Wind in the Willows", totalPages: 14)
    container.mainContext.insert(document)
    let pages = (1...14).map { Page(pageNumber: $0, text: "Page \($0)", imageData: nil, originalFileName: "page\($0).jpg") }
    for page in pages { page.document = document }
    document.pages = pages
    pages[2].sectionTitle = "The River Bank"
    pages[5].sectionTitle = "The Open Road"
    pages[8].sectionTitle = "The Wild Wood"
    pages[12].sectionTitle = "Mr. Badger, and a Rather Long Title That Doesn't Fit"
    try? container.mainContext.save()

    let navigationState = NavigationState()
    navigationState.setupNavigation(for: document)
    navigationState.setChapters([.chapter(pages[5].persistentModelID), .chapter(pages[8].persistentModelID)], shown: true)
    return navigationState
}

#Preview("Chapter filter") {
    let container = previewContainer()
    ChapterFilterPanel(navigationState: chapterFilterPreviewState(in: container))
        .modelContainer(container)
}

/// The control it hangs from, in the sidebar's filter bar: narrowed to two chapters, so it shows itself active.
#Preview("Filter bar, chapters chosen") {
    @Previewable @State var filter = PageFilterOption.all
    @Previewable @State var searchText = ""
    let container = previewContainer()
    let navigationState = chapterFilterPreviewState(in: container)
    ThumbnailFilterBar(
        filterOption: $filter,
        searchText: $searchText,
        visiblePageCount: 7,
        totalPageCount: 14,
        navigationState: navigationState
    )
    .frame(width: 220)
    .modelContainer(container)
}
