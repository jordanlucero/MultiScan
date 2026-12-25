//
//  PageStatusFilterMenu.swift
//  MultiScan
//
//  The one page-filter control, used beside the search field in the thumbnail sidebar (macOS, iPad) and in the compact page grid's bottom bar (iPhone). (The name is from when review status was all it filtered by.)
//
//  ## What it filters by
//  - **Review status** (All / Reviewed / Not Reviewed): a radio group in the menu.
//  - **Chapters**: "Filter by Chapter…" opens `ChapterFilterPanel` — a popover hanging from this control (a sheet on iPhone) that lists the project's chapters with checkboxes. A menu closes with every choice, which is no way to check five chapters. The item is there for a project that has chapters and a `navigationState` to keep the choice in (`NavigationState.chapterFilter`); while the list is narrowed to chapters the item says which, and "Show All Chapters" takes the narrowing away.
//  The two combine, with each other and with the search field: "not reviewed, in chapters 2 and 3, mentioning 'harbor'". The control shows itself active when either is. Both are the open project's (`NavigationState.activeStatusFilter`, `chapterFilter`); neither is stored.
//
//  ## Two looks, one menu
//  - **`.toolbarItem`** (the page grid's bottom bar): a bar button like any other. "A filter is applied" is the platform's convention there (Mail, Files, Photos) — the filled symbol variant in the accent color. No background of its own; the bar supplies the chrome.
//  - **`.searchField`** (the thumbnail sidebar): a capsule at the leading end of the glass search field holding the filter glyph — outlined when every page is showing, filled with the accent color while a filter is applied. No dropdown arrow. The capsule fills the field's height with the same gap at its top, bottom and leading end, so its outline is concentric with the field's, and it has the same proportions on the Mac (28 pt field) and on iOS (44 pt field — the touch target).
//
//  ## Differentiate Without Color
//  Outline against fill is a difference of color as much as of shape, so with that accessibility setting on the capsule also says **ON** or **OFF** beside the glyph. Legibility comes first there: the capsule simply gets wider and the field's prompt gets less room.
//
//  ## The capsule is drawn in the label, with `.buttonStyle(.plain)`
//  That is what lets the label be ours on every platform: the glyph turns white on the fill, the fill is `.tint` (the system accent color — the app's AccentColor asset is deliberately empty), and the label reacts to a press as a whole. The 2.0 sidebar drew a capsule *behind* a `.borderlessButton` menu instead; AppKit then drew the glyph itself, in its own gray, also on the accent fill, and only the glyph took clicks.
//
//  ## Keyboard focus
//  The capsule draws its own focus ring (`@FocusState` + `focusEffectDisabled`). The system's ring is the label's rectangle — the hit target — which pokes out of the field's rounded end, and `contentShape(.focusEffect, …)` doesn't reshape it for a menu, on the menu or in its label (tried on macOS 27).
//
//  ## Hit target
//  The label is larger than the capsule it shows: its padding is the search field's own leading and vertical inset (`ThumbnailFilterBar` adds none there), so the whole leading end of the field opens the menu, and on iOS it is never smaller than 44 × 44 pt.
//

import SwiftUI

/// The filter control, with what the chapter filter shows of the project.
///
/// Two views, because that takes a look through all of the project's pages: it is done here, when something about them or the filters has changed. The control itself runs far more often. It has a `@FocusState`, and SwiftUI updates whatever has one each time the window's list of focusable things changes, which every thumbnail that scrolls into view does.
struct PageStatusFilterMenu: View {
    /// The open project's status filter — `NavigationState.activeStatusFilter` at the call site, so every surface shows the same one.
    @Binding var filterOption: PageFilterOption
    let visiblePageCount: Int
    let totalPageCount: Int
    var style = PageStatusFilterControl.Style.toolbarItem
    /// See `PageStatusFilterControl.showsStateLabel`.
    var showsStateLabel: Bool?
    /// The open project's navigation state, which holds the chapter filter. `nil` (previews of the control alone): the menu filters by status only.
    var navigationState: NavigationState?

    var body: some View {
        PageStatusFilterControl(
            filterOption: $filterOption,
            chapters: navigationState?.chapterFilterSummary ?? ChapterFilterSummary(),
            visiblePageCount: visiblePageCount,
            totalPageCount: totalPageCount,
            style: style,
            showsStateLabel: showsStateLabel,
            navigationState: navigationState
        )
    }
}

struct PageStatusFilterControl: View {
    enum Style {
        /// An item of a toolbar or bottom bar.
        case toolbarItem
        /// The leading accessory of a search field the caller draws; see the header for what the caller leaves to this view.
        case searchField
    }

    /// The open project's status filter — `NavigationState.activeStatusFilter` at the call site, so every surface shows the same one.
    @Binding var filterOption: PageFilterOption
    /// What the chapter filter shows of the project.
    let chapters: ChapterFilterSummary
    let visiblePageCount: Int
    let totalPageCount: Int
    var style: Style = .toolbarItem
    /// Whether the search-field capsule spells its state out (ON / OFF). `nil` — what every caller but a preview passes — follows the Differentiate Without Color setting.
    var showsStateLabel: Bool?
    /// The open project's navigation state, which holds the chapter filter. `nil` (previews of the control alone): the menu filters by status only.
    var navigationState: NavigationState?

    @State private var showsChapterFilter = false
    @FocusState private var isFocused: Bool
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        let isFilterActive = filterOption != .all || chapters.isNarrowing
        let description = filterDescription(chapters: chapters)

        Group {
            switch style {
            case .toolbarItem: toolbarItemMenu(chapters: chapters, isFilterActive: isFilterActive)
            case .searchField: searchFieldMenu(chapters: chapters, isFilterActive: isFilterActive)
            }
        }
        .popover(isPresented: $showsChapterFilter) {
            if let navigationState {
                ChapterFilterPanel(navigationState: navigationState)
            }
        }
        .accessibilityLabel("Filter pages")
        .accessibilityValue(isFilterActive
            ? "\(description), \(visiblePageCount) of \(totalPageCount) pages visible"
            : "All \(totalPageCount) pages")
        .help(isFilterActive ? "Filtering: \(description)" : "Filter pages")
    }

    /// What the list is filtered by, for VoiceOver and the tooltip: "Not Reviewed", "The River Bank", "Not Reviewed, 3 chapters".
    private func filterDescription(chapters: ChapterFilterSummary) -> String {
        var parts: [String] = []
        if filterOption != .all { parts.append(String(localized: filterOption.label)) }
        if let chapters = chapters.description { parts.append(chapters) }
        return parts.formatted(.list(type: .and, width: .narrow))
    }

    /// The menu's items: the status radio group, then the way to the chapters.
    @ViewBuilder
    private func options(chapters: ChapterFilterSummary) -> some View {
        Picker(selection: $filterOption) {
            ForEach(PageFilterOption.allCases, id: \.self) { option in
                Text(option.label).tag(option)
            }
        } label: {
            Text("Filter by status")
        }
        .pickerStyle(.inline)

        if let navigationState {
            Section {
                Button {
                    showsChapterFilter = true
                } label: {
                    Text("Filter by Chapter…")
                    // While the list is narrowed, which chapters it is narrowed to.
                    if let shown = chapters.description {
                        Text(shown)
                    }
                }
                .disabled(!chapters.hasChapters)

                if chapters.isNarrowing {
                    Button("Show All Chapters") {
                        navigationState.clearChapterFilter()
                    }
                }
            }
        }
    }

    // MARK: Toolbar item

    private func toolbarItemMenu(chapters: ChapterFilterSummary, isFilterActive: Bool) -> some View {
        Menu {
            options(chapters: chapters)
        } label: {
            Label("Filter pages", systemImage: "line.3.horizontal.decrease.circle")
                .labelStyle(.iconOnly)
                .symbolVariant(isFilterActive ? .fill : .none)
                .symbolRenderingMode(.hierarchical)
        }
        .menuIndicator(.hidden)
        .tint(isFilterActive ? Color.accentColor : nil)
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .fixedSize()
        #endif
    }

    // MARK: Search field accessory

    private func searchFieldMenu(chapters: ChapterFilterSummary, isFilterActive: Bool) -> some View {
        Menu {
            options(chapters: chapters)
        } label: {
            FilterCapsule(
                isFilterActive: isFilterActive,
                showsStateLabel: showsStateLabel ?? differentiateWithoutColor,
                isFocused: isFocused
            )
            .padding(.leading, SearchFieldMetrics.inset)
            .padding(.vertical, SearchFieldMetrics.inset)
            .padding(.trailing, SearchFieldMetrics.spacing)
            .frame(minWidth: SearchFieldMetrics.minimumHitWidth, minHeight: SearchFieldMetrics.fieldHeight)
            .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        // The capsule draws keyboard focus itself — see "Keyboard focus" in the header.
        .focused($isFocused)
        .focusEffectDisabled()
        #if os(macOS)
        .fixedSize()
        #else
        // As wide as its label, as tall as the field: the capsule follows a field that a large text size makes taller.
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityShowsLargeContentViewer {
            Label("Filter pages", systemImage: "line.3.horizontal.decrease")
        }
        #endif
    }

    /// The geometry of the search field this menu sits in. The menu's label takes the field's leading and vertical insets, so they are part of what opens it; the field applies the rest.
    ///
    /// One shape, two sizes: the capsule is the field's height less the same gap all round, and about one and a half times as wide as it is tall.
    enum SearchFieldMetrics {
        #if os(macOS)
        /// The field's height (more when its text needs more). The Mac's is what a 13 pt text field with the usual 6 pt above and below comes to.
        static let fieldHeight: CGFloat = 28
        static let minimumHitWidth: CGFloat? = nil
        /// Between the capsule and the field's edge: top, bottom and leading.
        static let inset: CGFloat = 4
        /// Between the capsule's ends and what is in it.
        static let capsulePadding: CGFloat = 7
        static let stateFont: Font = .subheadline
        #else
        /// 44 pt: the touch target, and the height of the system's own search fields.
        static let fieldHeight: CGFloat = 44
        static let minimumHitWidth: CGFloat? = 44
        static let inset: CGFloat = 6
        static let capsulePadding: CGFloat = 11
        static let stateFont: Font = .footnote
        #endif
        /// Between the capsule and the field's text.
        static let spacing: CGFloat = 8
        /// The filter glyph is the size of the field's text.
        static let glyphFont: Font = .body
    }
}

/// What the search-field menu shows: the filter glyph in a capsule, and ON / OFF beside it when the state has to be readable without color. The menu carries the accessibility label and value.
private struct FilterCapsule: View {
    let isFilterActive: Bool
    let showsStateLabel: Bool
    /// The menu has keyboard focus.
    let isFocused: Bool

    private typealias Metrics = PageStatusFilterControl.SearchFieldMetrics

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "line.3.horizontal.decrease")
                .font(Metrics.glyphFont)
            if showsStateLabel {
                stateLabel
                    .font(Metrics.stateFont)
                    .fontWeight(.semibold)
                    .fixedSize()
            }
        }
        .foregroundStyle(foreground)
        // A control's glyph, not text to read: like a bar button it stops growing where it would crowd the field out of a narrow sidebar. The menu offers the large content viewer instead.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .padding(.horizontal, Metrics.capsulePadding)
        // Fills the height the field gives it — concentric with the field, however tall that is.
        .frame(maxHeight: .infinity)
        .background {
            if isFilterActive {
                Capsule().fill(.tint)
            } else {
                Capsule().strokeBorder(.tertiary)
            }
        }
        .overlay {
            if isFocused {
                // Around the capsule, in the weight and tint of the system's ring.
                Capsule()
                    .strokeBorder(.tint.opacity(0.5), lineWidth: 3)
                    .padding(-3)
            }
        }
        .animation(.default, value: isFilterActive)
    }

    private var stateLabel: Text {
        isFilterActive
            ? Text("ON", comment: "Shown in the page filter button when a filter is applied and the Differentiate Without Color accessibility setting is on. Two or three capital letters.")
            : Text("OFF", comment: "Shown in the page filter button when no filter is applied and the Differentiate Without Color accessibility setting is on. Two or three capital letters.")
    }

    private var foreground: AnyShapeStyle {
        if isFilterActive { return AnyShapeStyle(.white) }
        // With the state spelled out the capsule is something to read, so it gets the text's full contrast.
        return showsStateLabel ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary)
    }
}

#Preview("Inactive") {
    @Previewable @State var filter = PageFilterOption.all
    PageStatusFilterMenu(filterOption: $filter, visiblePageCount: 12, totalPageCount: 12)
        .padding()
}

#Preview("Active") {
    @Previewable @State var filter = PageFilterOption.notDone
    PageStatusFilterMenu(filterOption: $filter, visiblePageCount: 4, totalPageCount: 12)
        .padding()
}

#Preview("Search field") {
    @Previewable @State var filter = PageFilterOption.all
    @Previewable @State var activeFilter = PageFilterOption.notDone
    @Previewable @State var searchText = ""
    VStack(spacing: 0) {
        ThumbnailFilterBar(filterOption: $filter, searchText: $searchText, visiblePageCount: 12, totalPageCount: 12)
        ThumbnailFilterBar(filterOption: $activeFilter, searchText: $searchText, visiblePageCount: 4, totalPageCount: 12)
        // As with Differentiate Without Color on.
        ThumbnailFilterBar(filterOption: $filter, searchText: $searchText, visiblePageCount: 12, totalPageCount: 12, showsFilterStateLabel: true)
        ThumbnailFilterBar(filterOption: $activeFilter, searchText: $searchText, visiblePageCount: 4, totalPageCount: 12, showsFilterStateLabel: true)
    }
    .frame(width: 220)
    .padding(.vertical)
}
