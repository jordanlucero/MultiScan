//
//  ProgressWindow.swift
//  MultiScan
//
//  Review progress outside the toolbar's popover.
//
//  On the Mac, progress has a window of its own: a `UtilityWindow` scene (`MultiScanApp`) that floats over the project windows and shows the progress of whichever project is in front. It opens two ways — View ▸ Show Progress, and by dragging the Progress tool's popover off the toolbar (`DetachablePopover.swift`), which puts the window where the popover was let go.
//  On iPadOS there is no such window; View ▸ Show Progress opens the popover (`ReviewView`).
//
//  ## What is SwiftUI and what isn't
//  The window, its content, its menu command and "which project is in front" are SwiftUI. AppKit is used for exactly two things, both in `DetachablePopover.swift`: a popover that can be dragged off, and moving the window to where it was dropped.
//
//  ⚠️ Two things `UtilityWindow` is documented to do did not work when this was written (macOS 27.3, checked in the running app), which is why they are done by hand here:
//  - *"They receive FocusedValues from the focused main scene"* — `@FocusedValue(\.navigationState)` in the window stayed `nil` with a project in front. → `FrontProject`.
//  - *The automatic View ▸ Show/Hide item, and `WindowVisibilityToggle`* — both came out as a disabled "Show Window". → `ProgressWindowCommand` (and `.commandsRemoved()` on the scene).
//  If a later system fixes them, both can be replaced by the framework's own.
//

import SwiftUI
import SwiftData

// MARK: - Which project is in front

/// The review sessions on screen, most recently active last — so the Progress window can show "whatever project is in front".
///
/// Each `ReviewView` on the Mac registers its `NavigationState` while it is on screen and moves it to the front when its window becomes the active one. A session that goes away (back to Home, window closed, project deleted) hands over to the one that was in front before it, so a project showing in another window takes its place.
@Observable
final class FrontProject {
    static let shared = FrontProject()

    private var sessions: [NavigationState] = []

    /// The project in front: the last one whose window was active, among those still on screen.
    var navigationState: NavigationState? {
        sessions.last
    }

    /// A review view came on screen. It goes to the front only if its window is the active one — a project opened in a background window doesn't take over.
    func begin(_ session: NavigationState, isActive: Bool) {
        if isActive {
            activate(session)
        } else if !sessions.contains(where: { $0 === session }) {
            sessions.insert(session, at: 0)
        }
    }

    /// The session's window became the active one.
    func activate(_ session: NavigationState) {
        guard sessions.last !== session else { return }
        sessions.removeAll { $0 === session }
        sessions.append(session)
    }

    /// The review view went away.
    func end(_ session: NavigationState) {
        sessions.removeAll { $0 === session }
    }
}

// MARK: - What is shown

/// A project's review progress, read off its navigation state.
struct ProjectProgress: Equatable {
    var name: String
    var donePageCount: Int
    var totalPageCount: Int

    /// `nil` when there is no project to speak of — none in front, or one that is gone from the store. (A window or popover can outlive its project by a moment when it is deleted; reading a deleted model traps.)
    init?(_ navigationState: NavigationState?) {
        guard let navigationState, let document = navigationState.selectedDocument,
              document.modelContext != nil, !document.isDeleted else { return nil }
        name = document.name
        donePageCount = navigationState.donePageCount
        totalPageCount = navigationState.totalPageCount
    }
}

#if os(macOS)

/// The Progress tool's popover on the Mac. It is shown in a hosting controller (`DetachablePopoverPresenter`), outside the review view's own updates, so it reads the navigation state itself to stay current while pages are marked.
struct ProjectProgressPopover: View {
    let navigationState: NavigationState

    var body: some View {
        let progress = ProjectProgress(navigationState)
        ProgressPopover(donePageCount: progress?.donePageCount ?? 0, totalPageCount: progress?.totalPageCount ?? 0)
    }
}

// MARK: - The window

enum ProgressWindow {
    /// The scene's identifier. The system remembers the window's frame under it.
    static let id = "progress"

    static let placement = WindowPlacement()

    /// How far below the top of the window's content the bar and counts begin (the project's name is above them). Measured by the window; used to put them exactly where a dropped popover had them.
    fileprivate(set) static var headerHeight: CGFloat = 0

    /// A Progress popover was dragged off and let go: the window comes up in its place, and the popover closes once it is there.
    /// - Parameter contentFrame: The popover's content on screen.
    static func takeOver(from popover: DetachablePopoverPresenter, contentFrame: CGRect, openWindow: OpenWindowAction) {
        // Evaluated when the window is placed, by which time a window that is new has measured its header.
        placement.place(contentAt: { CGPoint(x: contentFrame.minX, y: contentFrame.maxY + headerHeight) }) {
            popover.close()
        }
        openWindow(id: id)
    }
}

/// Whether the Progress window is open, for the menu command's title.
@Observable
final class ProgressWindowState {
    static let shared = ProgressWindowState()
    fileprivate(set) var isOpen = false
}

/// The Progress window's content: the project in front, by name, and the same bar and counts as the popover.
struct ProgressWindowView: View {
    private let front = FrontProject.shared

    var body: some View {
        let progress = ProjectProgress(front.navigationState)

        VStack(alignment: .leading, spacing: 0) {
            Text(progress?.name ?? String(localized: "No Project Open", comment: "Progress window: shown in place of a project's name when no project is open in any window"))
                .font(.headline)
                .foregroundStyle(progress == nil ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding([.horizontal, .top])
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { ProgressWindow.headerHeight = $0 }

            ProgressPopover(donePageCount: progress?.donePageCount ?? 0, totalPageCount: progress?.totalPageCount ?? 0)
                .opacity(progress == nil ? 0.5 : 1)
        }
        .frame(minWidth: 220, idealWidth: 280, maxWidth: 520)
        .accessibilityElement(children: .combine)
        .background(WindowPlacementReader(placement: ProgressWindow.placement))
        .onAppear { ProgressWindowState.shared.isOpen = true }
        .onDisappear { ProgressWindowState.shared.isOpen = false }
    }
}

/// View ▸ Show Progress / Hide Progress.
struct ProgressWindowCommand: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    private let state = ProgressWindowState.shared

    var body: some View {
        Button(state.isOpen ? "Hide Progress" : "Show Progress", systemImage: "flag.pattern.checkered") {
            if state.isOpen {
                dismissWindow(id: ProgressWindow.id)
            } else {
                openWindow(id: ProgressWindow.id)
            }
        }
    }
}

#Preview("Progress window") {
    ProgressWindowView()
}

#endif
