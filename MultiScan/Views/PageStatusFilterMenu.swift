//
//  PageStatusFilterMenu.swift
//  MultiScan
//
//  The one status-filter control (All / Reviewed / Not Reviewed), used beside the search field in the thumbnail sidebar (macOS, iPad) and in the compact page grid's bottom bar (iPhone).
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

struct PageStatusFilterMenu: View {
    enum Style {
        /// An item of a toolbar or bottom bar.
        case toolbarItem
        /// The leading accessory of a search field the caller draws; see the header for what the caller leaves to this view.
        case searchField
    }

    /// Raw `PageFilterOption` value — `@AppStorage(DefaultsKey.filterOption)` at the call site, so every surface shows the same filter.
    @Binding var filterOptionString: String
    let visiblePageCount: Int
    let totalPageCount: Int
    var style: Style = .toolbarItem
    /// Whether the search-field capsule spells its state out (ON / OFF). `nil` — what every caller but a preview passes — follows the Differentiate Without Color setting.
    var showsStateLabel: Bool?

    @FocusState private var isFocused: Bool
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    private var filterOption: PageFilterOption {
        PageFilterOption(rawValue: filterOptionString) ?? .all
    }

    private var isFilterActive: Bool {
        filterOption != .all
    }

    var body: some View {
        Group {
            switch style {
            case .toolbarItem: toolbarItemMenu
            case .searchField: searchFieldMenu
            }
        }
        .accessibilityLabel("Filter by status")
        .accessibilityValue(isFilterActive
            ? "\(String(localized: filterOption.label)), \(visiblePageCount) of \(totalPageCount) pages visible"
            : "All \(totalPageCount) pages")
        .help(isFilterActive ? "Filtering: \(String(localized: filterOption.label))" : "Filter pages")
    }

    /// The choices: a radio group in the menu.
    private var options: some View {
        Picker(selection: $filterOptionString) {
            ForEach(PageFilterOption.allCases, id: \.self) { option in
                Text(option.label).tag(option.rawValue)
            }
        } label: {
            Text("Filter by status")
        }
        .pickerStyle(.inline)
    }

    // MARK: Toolbar item

    private var toolbarItemMenu: some View {
        Menu {
            options
        } label: {
            Label("Filter by status", systemImage: "line.3.horizontal.decrease.circle")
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

    private var searchFieldMenu: some View {
        Menu {
            options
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
            Label("Filter by status", systemImage: "line.3.horizontal.decrease")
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

    private typealias Metrics = PageStatusFilterMenu.SearchFieldMetrics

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
    @Previewable @State var filter = PageFilterOption.all.rawValue
    PageStatusFilterMenu(filterOptionString: $filter, visiblePageCount: 12, totalPageCount: 12)
        .padding()
}

#Preview("Active") {
    @Previewable @State var filter = PageFilterOption.notDone.rawValue
    PageStatusFilterMenu(filterOptionString: $filter, visiblePageCount: 4, totalPageCount: 12)
        .padding()
}

#Preview("Search field") {
    @Previewable @State var filter = PageFilterOption.all.rawValue
    @Previewable @State var activeFilter = PageFilterOption.notDone.rawValue
    @Previewable @State var searchText = ""
    VStack(spacing: 0) {
        ThumbnailFilterBar(filterOptionString: $filter, searchText: $searchText, visiblePageCount: 12, totalPageCount: 12)
        ThumbnailFilterBar(filterOptionString: $activeFilter, searchText: $searchText, visiblePageCount: 4, totalPageCount: 12)
        // As with Differentiate Without Color on.
        ThumbnailFilterBar(filterOptionString: $filter, searchText: $searchText, visiblePageCount: 12, totalPageCount: 12, showsFilterStateLabel: true)
        ThumbnailFilterBar(filterOptionString: $activeFilter, searchText: $searchText, visiblePageCount: 4, totalPageCount: 12, showsFilterStateLabel: true)
    }
    .frame(width: 220)
    .padding(.vertical)
}
