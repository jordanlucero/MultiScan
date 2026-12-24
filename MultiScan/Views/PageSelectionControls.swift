//
//  PageSelectionControls.swift
//  MultiScan
//
//  What the page lists (thumbnail sidebar, iPhone page grid) show for a selection of several pages. The selection itself, and how it is made on each platform, is `PageSelection.swift`.
//
//  - `PageSelectionMark`: the circle in a page's corner while Select mode is on (iOS) — empty, or checked when the page is selected.
//  - `PageSelectModeButton`: "Select" / "Done", in the bar above the list (iOS).
//  - `PageSelectionBar`: pinned under the list while Select mode is on (iOS): how many pages are selected, and one menu with everything that can be done with them — the same items a selected page's context menu has (`PageSelectionMenuItems`).
//
//  The Mac has none of the three: a selection is made with ⌘ and ⇧ and shown as highlighted pages, and what can be done with it is in the context menu and the menu bar.
//

import SwiftUI
import SwiftData

/// The selection circle of a page cell in Select mode: an empty ring, or a checkmark on the accent color when the page is selected — the mark Photos and Files use.
struct PageSelectionMark: View {
    let isSelected: Bool

    var body: some View {
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
            .font(.title3)
            .symbolRenderingMode(.palette)
            // The ring, or the checkmark, in white; the disc behind the checkmark in the accent color.
            .foregroundStyle(.white, .tint)
            // Readable on a light scan and on a dark one.
            .shadow(color: .black.opacity(0.35), radius: 1.5)
            .padding(6)
            .accessibilityHidden(true)
    }
}

#if os(iOS)
/// "Select" — and "Done" while Select mode is on.
struct PageSelectModeButton: View {
    let navigationState: NavigationState

    var body: some View {
        let isSelecting = navigationState.selection.isSelecting
        Button {
            withAnimation {
                if isSelecting {
                    navigationState.selection.end()
                } else {
                    navigationState.selection.begin()
                }
            }
        } label: {
            if isSelecting {
                Text("Done").fontWeight(.semibold)
            } else {
                Text("Select", comment: "Button that turns on the page list's selection mode")
            }
        }
        .accessibilityHint(isSelecting ? "Ends selecting pages" : "Select several pages to act on them together")
    }
}

/// Pinned under a page list while Select mode is on: how many pages are selected, and what can be done with them.
struct PageSelectionBar: View {
    let document: Document
    let navigationState: NavigationState
    let actions: PageActions
    let requests: PageMenuRequests

    var body: some View {
        let pages = navigationState.selectedPages
        let listed = navigationState.listedPageIDs
        let allSelected = !listed.isEmpty && navigationState.selection.ids.isSuperset(of: listed)

        HStack(spacing: 8) {
            Group {
                if pages.isEmpty {
                    Text("Select Pages", comment: "Shown in the selection bar while no page is selected yet")
                } else if pages.count == 1 {
                    Text("1 Page Selected")
                } else {
                    Text("\(pages.count) Pages Selected")
                }
            }
            .font(.callout.weight(.medium))
            .lineLimit(1)
            .minimumScaleFactor(0.8)

            Spacer(minLength: 4)

            Menu {
                Section {
                    if allSelected {
                        Button { navigationState.deselectAllPages() } label: {
                            Label("Deselect All", systemImage: "circle")
                        }
                    } else {
                        Button { navigationState.selectAllPages() } label: {
                            Label("Select All", systemImage: "checkmark.circle")
                        }
                        .disabled(listed.isEmpty)
                    }
                }
                if !pages.isEmpty {
                    PageSelectionMenuItems(
                        pages: pages,
                        document: document,
                        navigationState: navigationState,
                        actions: actions,
                        requests: requests,
                        showsCount: false
                    )
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    // A finger's worth of target in a slim bar.
                    .frame(minWidth: 36, minHeight: 36)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Selection Actions")
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .glassEffect()
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }
}
#endif

// MARK: - Previews

#Preview("Selection marks") {
    HStack(spacing: 24) {
        ForEach([false, true], id: \.self) { isSelected in
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.gray.opacity(0.25))
                .frame(width: 90, height: 116)
                .overlay(alignment: .bottomTrailing) {
                    PageSelectionMark(isSelected: isSelected)
                }
        }
    }
    .padding(30)
}
