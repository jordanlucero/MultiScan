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
//  The Mac has none of the three: a selection is made with ⌘ and ⇧, or with a page's menu and accessibility actions, and shown as highlighted pages, and what can be done with it is in the context menu and the menu bar.
//

import SwiftUI
import SwiftData

/// What an assistive app can do with a page in a page list, besides opening it: move it, which otherwise takes a drag or a long menu for every place, and on the Mac add it to the selection or take it out, which otherwise takes a click with ⌘ held. Goes on the page's button.
///
/// Everything it needs to know is worked out once by the list. It only looks at the project's pages when an action is chosen.
struct PageCellActions: ViewModifier {
    let page: Page
    let navigationState: NavigationState
    /// The page is one of several that are selected: they move together, as from its menu.
    let movesSelection: Bool
    let canMoveUp: Bool
    let canMoveDown: Bool
    #if os(macOS)
    let selectionStep: PageSelectionStep?
    #endif

    func body(content: Content) -> some View {
        content.accessibilityActions {
            if canMoveUp {
                Button(movesSelection ? "Move Pages Up" : "Move Page Up") { move(by: -1) }
            }
            if canMoveDown {
                Button(movesSelection ? "Move Pages Down" : "Move Page Down") { move(by: 1) }
            }
            #if os(macOS)
            if let selectionStep {
                PageSelectionStepButton(step: selectionStep, page: page, navigationState: navigationState)
            }
            #endif
        }
    }

    /// Whether the two say the same of the same page: then a cell needn't be drawn again.
    func isSame(as other: PageCellActions) -> Bool {
        #if os(macOS)
        guard selectionStep == other.selectionStep else { return false }
        #endif
        return page === other.page && navigationState === other.navigationState && movesSelection == other.movesSelection
            && canMoveUp == other.canMoveUp && canMoveDown == other.canMoveDown
    }

    private func move(by offset: Int) {
        let selected = navigationState.selectedPages
        let isAmongSelected = selected.count > 1 && selected.contains { $0 === page }
        navigationState.movePages(isAmongSelected ? selected : [page], by: offset)
    }
}

/// What `PageCellActions` needs to know about the project and its selection, for a whole list.
struct PageListActions {
    private let navigationState: NavigationState
    private let selectedIDs: Set<PersistentIdentifier>
    private let isLocked: Bool
    private let firstPageID: PersistentIdentifier?
    private let lastPageID: PersistentIdentifier?
    private let canMoveSelectionUp: Bool
    private let canMoveSelectionDown: Bool

    /// `sortedPages` are all of the project's, in order.
    init(navigationState: NavigationState, sortedPages: [Page]) {
        self.navigationState = navigationState
        selectedIDs = navigationState.selection.ids
        isLocked = navigationState.isStructureLocked
        firstPageID = sortedPages.first?.persistentModelID
        lastPageID = sortedPages.last?.persistentModelID
        let selected = selectedIDs.count > 1 ? navigationState.selectedPages : []
        canMoveSelectionUp = selected.count > 1 && navigationState.canMovePages(selected, by: -1)
        canMoveSelectionDown = selected.count > 1 && navigationState.canMovePages(selected, by: 1)
    }

    /// - Parameter isOnScreen: whether it is the page the viewer shows. From the cell, which follows that by itself: read here, it would have the list made again with every page turned.
    func actions(for page: Page, isOnScreen: Bool) -> PageCellActions {
        let id = page.persistentModelID
        let isSelected = selectedIDs.contains(id)
        let movesSelection = isSelected && selectedIDs.count > 1
        let canMoveUp = movesSelection ? canMoveSelectionUp : !isLocked && id != firstPageID
        let canMoveDown = movesSelection ? canMoveSelectionDown : !isLocked && id != lastPageID
        #if os(macOS)
        return PageCellActions(
            page: page, navigationState: navigationState, movesSelection: movesSelection, canMoveUp: canMoveUp, canMoveDown: canMoveDown,
            selectionStep: PageSelectionStep(isSelected: isSelected, isOnScreen: isOnScreen)
        )
        #else
        return PageCellActions(page: page, navigationState: navigationState, movesSelection: movesSelection, canMoveUp: canMoveUp, canMoveDown: canMoveDown)
        #endif
    }
}

#if os(macOS)
/// What a ⌘-click would do to the selection, for a page's menu and its accessibility actions.
enum PageSelectionStep {
    case add, remove

    /// `nil` for the page on screen while nothing is selected. It already is what commands act on, and becomes the first page of the selection with the next one that is added.
    init?(isSelected: Bool, isOnScreen: Bool) {
        if isSelected {
            self = .remove
        } else if isOnScreen {
            return nil
        } else {
            self = .add
        }
    }
}

struct PageSelectionStepButton: View {
    let step: PageSelectionStep
    let page: Page
    let navigationState: NavigationState

    var body: some View {
        Button {
            // The modifiers are given and not read from the keyboard: this is not a click.
            navigationState.choosePage(page, modifiers: .command)
        } label: {
            switch step {
            case .add: Label("Add to Selection", systemImage: "checkmark.circle")
            case .remove: Label("Remove from Selection", systemImage: "circle")
            }
        }
    }
}
#endif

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

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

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
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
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
