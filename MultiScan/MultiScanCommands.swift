//
//  MultiScanCommands.swift
//  MultiScan
//
//  The menu bar (macOS + iPadOS) and hardware-keyboard commands. Everything that acts on a project reads the focused review view's state through `FocusedValues` (see `MultiScanApp.swift`), so a command is enabled exactly when a window that can perform it has focus. One that opens a sheet is unavailable while the window has another sheet or a dialog up.
//

import SwiftUI

extension FocusedValues {
    /// Puts the insertion point in the search field of what is in front: the page list's in a project, Home's on Home (Edit ▸ Search). `nil` where there is none to go to, and while a sheet or a dialog is over it. An action and not a binding: a field that lost the focus since is asked for again in the same way.
    ///
    /// The other values are in `MultiScanApp.swift`, declared with `@Entry`. That warns about a closure, because SwiftUI can't tell that it is still the same one and takes every update of the view that sets it for a change. Here that costs nothing new: `pageActions` holds a closure too, and the commands are redone with every page turned anyway.
    var focusSearch: (() -> Void)? {
        get { self[FocusSearchKey.self] }
        set { self[FocusSearchKey.self] = newValue }
    }

    private struct FocusSearchKey: FocusedValueKey {
        typealias Value = () -> Void
    }
}

struct MultiScanCommands: Commands {
    @AppStorage(DefaultsKey.showStatisticsPane) private var showStatisticsPane = false
    @AppStorage(DefaultsKey.showSmartCleanup) private var showSmartCleanup = false
    @AppStorage(DefaultsKey.showLineGuide) private var showLineGuide = false
    @AppStorage(DefaultsKey.showThumbnails) private var showThumbnails = true
    @AppStorage(DefaultsKey.showTextPanel) private var showTextPanel = true
    @AppStorage(DefaultsKey.viewerShowsHDR) private var viewerShowsHDR = true

    @FocusedValue(\.navigationState) private var navigationState
    @FocusedValue(\.pageTextController) private var textController
    @FocusedValue(\.imageZoomController) private var zoomController
    @FocusedBinding(\.showExportPanel) private var showExportPanel
    @FocusedBinding(\.showAddFromPhotos) private var showAddFromPhotos
    @FocusedBinding(\.showAddFromFiles) private var showAddFromFiles
    @FocusedBinding(\.showFindNavigator) private var showFindNavigator
    @FocusedBinding(\.showDeletePageConfirmation) private var showDeletePageConfirmation
    @FocusedBinding(\.showArtworkCapture) private var showArtworkCapture
    @FocusedBinding(\.showDigest) private var showDigest
    @FocusedBinding(\.showPageNumbering) private var showPageNumbering
    #if DEBUG
    @FocusedBinding(\.showFootnotes) private var showFootnotes
    #endif
    @FocusedBinding(\.showProgress) private var showProgress
    @FocusedValue(\.pageActions) private var pageActions
    @FocusedValue(\.focusSearch) private var focusSearch
    /// Home's selection of projects, while Home is the window in front (`HomeSelectionCommands`).
    @FocusedValue(\.homeSelection) private var home

    /// ⌘⌫ for Delete Page… and Delete Project…, except while a text is being edited (`TextEditingFocus`). The commands themselves stay available then.
    private var deleteShortcut: KeyboardShortcut? {
        #if os(macOS)
        if TextEditingFocus.shared.isEditingText { return nil }
        #endif
        return KeyboardShortcut(.delete, modifiers: [.command])
    }

    private var document: Document? { navigationState?.selectedDocument }
    private var currentPage: Page? { navigationState?.currentPage }
    /// What a page command acts on: the pages selected in the page list, or the page on screen (`NavigationState.actionPages`).
    private var actionPages: [Page] { navigationState?.actionPages ?? [] }

    var body: some Commands {
        fileCommands
        editCommands
        formatCommands
        imageCommands
        viewCommands
        // View ▸ Customize Toolbar… (and Show / Hide Toolbar on the Mac) for the review toolbar. It is unavailable where the toolbar in front isn't customizable (Home).
        ToolbarCommands()

        #if os(macOS)
        // ⚠️ WORKAROUND: goes away with the custom Settings window (see SettingsView.swift).
        CommandGroup(replacing: .appSettings) {
            OpenSettingsCommand()
        }
        #endif

        CommandGroup(replacing: .help) {
            Link("MultiScan Help", destination: URL(string: "https://multiscan.jservices.co/help")!)
        }
    }

    // MARK: - File

    private var fileCommands: some Commands {
        CommandGroup(after: .newItem) {
            Divider()

            Button("Add Pages from Photos…", systemImage: "plus") {
                showAddFromPhotos = true
            }
            .disabled(showAddFromPhotos == nil)

            Button("Add Pages from Files…") {
                showAddFromFiles = true
            }
            .disabled(showAddFromFiles == nil)

            Divider()

            // In a project: its text. On Home: the text of the selected projects (one file each, or one for all — the panel asks).
            Button {
                if let home, document == nil {
                    home.export()
                } else {
                    textController?.saveNow()
                    showExportPanel = true
                }
            } label: {
                if document == nil, let count = home?.selectedCount, count > 1 {
                    Label("Export Text of \(count) Projects…", systemImage: "square.and.arrow.up")
                } else {
                    Label("Export Project Text…", systemImage: "square.and.arrow.up")
                }
            }
            .keyboardShortcut("C", modifiers: [.command, .option])
            // In a project: not while something else is up over it (`ReviewView.focusedValues`).
            .disabled(document == nil ? (home?.selectedCount ?? 0) == 0 : showExportPanel == nil)

            // Only the pages selected in the page list. (The panel can be switched back to the whole project.)
            Button("Export Selected Pages…") {
                textController?.saveNow()
                pageActions?.perform(.exportPages(navigationState?.selectedPages ?? []))
            }
            .disabled(pageActions == nil || (navigationState?.selection.count ?? 0) < 2)

            // Home: the selected projects become one (the sheet sets the order).
            Button("Combine Projects…", systemImage: "arrow.triangle.merge") {
                home?.combine()
            }
            .disabled((home?.selectedCount ?? 0) < 2)

            Divider()

            Button("Page Numbering…", systemImage: "number") {
                showPageNumbering = true
            }
            // Nor while the project is importing, like Smart Separate below: the sheet works on the project's pages as they are.
            .disabled(showPageNumbering == nil || navigationState?.isStructureLocked == true)

            // Looks through the whole project for scans that show two facing pages; nothing changes until the sheet is confirmed.
            Button("Smart Separate Pages…", systemImage: "rectangle.split.2x1") {
                pageActions?.perform(.separateProject)
            }
            // Not while the project is importing: the import owns the page structure until it finishes.
            .disabled(pageActions == nil || navigationState?.isStructureLocked == true)
        }
    }

    // MARK: - Edit

    private var editCommands: some Commands {
        CommandGroup(after: .pasteboard) {
            Button("Find…") {
                showFindNavigator = true
            }
            .keyboardShortcut("F", modifiers: [.command])
            .disabled(showFindNavigator == nil)

            // Find… looks through the text of the page on screen; this goes to the field that looks through the project's pages, or through the projects on Home. ⌥⌘F is Apple's shortcut for the search field.
            Button {
                focusSearch?()
            } label: {
                // A string of its own. The word is a search field's prompt elsewhere, which in Spanish is what Find… is called as well.
                Text(LocalizedStringResource("Menu.search", defaultValue: "Search", comment: "Edit menu command, right below Find…: puts the insertion point in the search field"))
            }
            .keyboardShortcut("F", modifiers: [.command, .option])
            .disabled(focusSearch == nil)

            Divider()

            let pages = actionPages
            let isSeveral = pages.count > 1
            let allReviewed = !pages.isEmpty && pages.allSatisfy(\.isDone)

            Button(reviewTitle(allReviewed: allReviewed, isSeveral: isSeveral),
                   systemImage: allReviewed ? "x.circle" : "checkmark.circle") {
                navigationState?.toggleReviewed(pages)
            }
            .keyboardShortcut("D", modifiers: [.command])
            .disabled(pages.isEmpty)

            // No ellipsis: the chapter is marked at once and its title is typed in the page list, which the review view brings on screen (`NavigationState.beginTitlingChapter`).
            Button(currentPage?.sectionTitle == nil ? "Mark Chapter Start" : "Edit Chapter Title", systemImage: "bookmark") {
                if let currentPage { navigationState?.beginTitlingChapter(at: currentPage) }
            }
            .keyboardShortcut("B", modifiers: [.command, .option])
            .disabled(currentPage == nil)

            Divider()

            // Things done *to the page's content* live here rather than under Image, which is display options for the picture only.
            // Starts capturing artwork on the page (or, while that is what the viewer is doing, stops); right-click on the viewer starts it with a rectangle at the pointer instead.
            CaptureArtworkButton(page: showArtworkCapture == nil ? nil : currentPage, action: { showArtworkCapture = true }, showsKeyboardShortcut: true)

            // Smart Separate for the page — or, with several pages selected, rejoining the separated ones among them — as its own submenu: separate / rejoin, and look at the original scan. (The project-wide command is File ▸ Smart Separate Pages….)
            // With no project in front, or with a sheet over it, the items stay in the menus, disabled (placeholder actions, no page).
            let scanPages = pageActions == nil ? [] : pages
            let scanActions = pageActions ?? PageActions()
            Menu("Smart Separate", systemImage: "rectangle.split.2x1") {
                SmartSeparateMenuItems(pages: scanPages, actions: scanActions)
            }

            PageRecognitionMenuItems(pages: scanPages, actions: scanActions)

            Divider()

            Button(isSeveral ? "Move Pages Up" : "Move Page Up", systemImage: "arrow.up") {
                navigationState?.movePages(pages, by: -1)
            }
            .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            .disabled(navigationState?.canMovePages(pages, by: -1) != true)

            Button(isSeveral ? "Move Pages Down" : "Move Page Down") {
                navigationState?.movePages(pages, by: 1)
            }
            .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            .disabled(navigationState?.canMovePages(pages, by: 1) != true)

            Divider()

            // The page list's selection (⌘A is the text editor's). On the Mac pages are also selected with ⌘- and ⇧-click; on iPad, Select All turns Select mode on.
            // On Home the same two commands are about its projects.
            if let home, document == nil {
                Button("Select All Projects") {
                    endTextEditing()
                    home.selectAll()
                }
                .keyboardShortcut("A", modifiers: [.command, .option])
                .disabled(home.projectCount == 0)

                if home.selectedCount > 0 {
                    Button("Deselect All Projects") {
                        home.deselectAll()
                    }
                }

                Divider()

                Button(home.selectedCount > 1 ? "Delete Projects…" : "Delete Project…", systemImage: "trash", role: .destructive) {
                    home.delete()
                }
                .keyboardShortcut(deleteShortcut)
                .disabled(home.selectedCount == 0)
            } else {
                Button("Select All Pages") {
                    selectAllPages()
                }
                .keyboardShortcut("A", modifiers: [.command, .option])
                .disabled(document == nil)

                if navigationState?.selection.isEmpty == false {
                    Button("Deselect All Pages") {
                        navigationState?.deselectAllPages()
                    }
                }

                Divider()

                Button(isSeveral ? "Delete Pages…" : "Delete Page…", systemImage: "trash", role: .destructive) {
                    showDeletePageConfirmation = true
                }
                .keyboardShortcut(deleteShortcut)
                .disabled(pages.isEmpty || pages.count >= (document?.unwrappedPages.count ?? 0) || showDeletePageConfirmation == nil || navigationState?.isStructureLocked == true)
            }
        }
    }

    private func reviewTitle(allReviewed: Bool, isSeveral: Bool) -> LocalizedStringKey {
        switch (allReviewed, isSeveral) {
        case (true, false): "Mark Page as Not Reviewed"
        case (false, false): "Mark Page as Reviewed"
        case (true, true): "Mark Pages as Not Reviewed"
        case (false, true): "Mark Pages as Reviewed"
        }
    }

    /// Selects every page the page list shows. On iOS a selection lives in Select mode, so that is turned on first; the list has to be showing either way.
    private func selectAllPages() {
        guard let navigationState else { return }
        endTextEditing()
        showThumbnails = true
        #if os(iOS)
        navigationState.selection.begin()
        #endif
        navigationState.selectAllPages()
    }

    /// What was just selected is what ⌘⌫ is about, not the text that had the keyboard until now.
    private func endTextEditing() {
        #if os(macOS)
        TextEditingFocus.endEditing()
        #endif
    }

    // MARK: - Format

    private var formatCommands: some Commands {
        CommandMenu("Format") {
            Button("Bold", systemImage: "bold") {
                textController?.toggleBold()
            }
            .keyboardShortcut("B", modifiers: [.command])
            .disabled(textController == nil)

            Button("Italic", systemImage: "italic") {
                textController?.toggleItalic()
            }
            .keyboardShortcut("I", modifiers: [.command])
            .disabled(textController == nil)

            Button("Underline", systemImage: "underline") {
                textController?.toggleUnderline()
            }
            .keyboardShortcut("U", modifiers: [.command])
            .disabled(textController == nil)

            Button("Strikethrough", systemImage: "strikethrough") {
                textController?.toggleStrikethrough()
            }
            .keyboardShortcut("X", modifiers: [.command, .shift])
            .disabled(textController == nil)

            #if os(macOS)
            Divider()

            // On screen only (`PageTextZoom`): what is stored and exported keeps its size. Zoom In and Zoom Out are the scan's. (iPad: the text follows the system's text size.) Wherever the focus is, unlike the commands above: whoever can't read the text has no reason to click into it first.
            Button("Make Text Larger", systemImage: "textformat.size.larger") {
                PageTextZoom.shared.enlarge()
            }
            .keyboardShortcut(".", modifiers: [.command, .shift])
            .disabled(navigationState == nil || !showTextPanel || !PageTextZoom.shared.canEnlarge)

            Button("Make Text Smaller", systemImage: "textformat.size.smaller") {
                PageTextZoom.shared.reduce()
            }
            .keyboardShortcut(",", modifiers: [.command, .shift])
            .disabled(navigationState == nil || !showTextPanel || !PageTextZoom.shared.canReduce)
            #endif
        }
    }

    // MARK: - Image

    /// Display options for the page image only: rotation, the two adjustments, HDR. Anything that changes the page's content or structure (capturing artwork, separating / rejoining a scan, reading the text again) is under Edit.
    private var imageCommands: some Commands {
        CommandMenu("Image") {
            PageRotationButtons(pages: actionPages, navigationState: navigationState, showsKeyboardShortcuts: true)

            Divider()

            PageAdjustmentToggles(pages: actionPages, navigationState: navigationState)

            Divider()

            // Viewer-wide display preference (not a page edit): when off, the system tone-maps HDR photos down to SDR. No effect on SDR images.
            Toggle(isOn: $viewerShowsHDR) {
                Label("Display HDR", systemImage: "sun.max")
            }
        }
    }

    // MARK: - View

    private var viewCommands: some Commands {
        CommandGroup(after: .sidebar) {
            Toggle("Show Thumbnails", systemImage: "sidebar.squares.leading", isOn: $showThumbnails)
                .keyboardShortcut("S", modifiers: [.command])

            Toggle("Show Text Panel", isOn: $showTextPanel)
                .keyboardShortcut("P", modifiers: [.command, .option])

            Toggle("Show Statistics", isOn: $showStatisticsPane)
                .keyboardShortcut("T", modifiers: [.command, .shift])

            Toggle("Show Smart Cleanup", isOn: $showSmartCleanup)
                .keyboardShortcut("K", modifiers: [.command, .shift])

            // Review progress. The Mac has a window for it, which shows whichever project is in front; on iPad it is the Progress tool's popover.
            #if os(macOS)
            ProgressWindowCommand()
            #else
            Button("Show Progress", systemImage: "flag.pattern.checkered") {
                showProgress = true
            }
            .disabled(showProgress == nil)
            #endif

            Divider()

            // On the page itself: the line the editor is at, left bright on the dimmed scan.
            LineGuideToggle(isOn: $showLineGuide)
                .disabled(navigationState == nil)

            // In a project: its text. On Home: the text of the selected project.
            Button("Read in Digest", systemImage: "book.pages") {
                if let home, document == nil {
                    home.readInDigest?()
                } else {
                    textController?.saveNow()
                    showDigest = true
                }
            }
            .keyboardShortcut("D", modifiers: [.command, .shift])
            .disabled(document == nil ? home?.readInDigest == nil : showDigest == nil)

            #if DEBUG
            // What the analysis takes for footnotes on this page (`FootnotesDebugView`). Mac and iPad: an iPhone has no menu bar.
            Button { showFootnotes = true } label: {
                Label { Text(verbatim: "Footnotes on This Page") } icon: { Image(systemName: "textformat.superscript") }
            }
            .disabled(showFootnotes == nil || navigationState?.currentPage == nil)
            #endif

            Divider()

            Menu("Filter By Status", systemImage: "line.3.horizontal.decrease.circle") {
                // Labels are menu-specific. The filter is the focused project's (`NavigationState.activeStatusFilter`).
                Toggle("All Pages", isOn: filterBinding(for: .all))
                Toggle("Reviewed Only", isOn: filterBinding(for: .done))
                Toggle("Not Reviewed Only", isOn: filterBinding(for: .notDone))
            }
            .disabled(navigationState == nil)

            // Also ends the search and the chapter filter, which can be in force with the page list out of sight.
            Button("Clear Filters") {
                navigationState?.clearFilters()
            }
            .disabled(navigationState?.isFilterActive != true)

            Divider()

            Button(navigationState?.isRandomized == true ? "Use Sequential Order" : "Use Shuffled Order",
                   systemImage: navigationState?.isRandomized == true ? "arrow.left.and.line.vertical.and.arrow.right" : "shuffle") {
                navigationState?.toggleRandomization()
            }
            .disabled(document == nil)

            Button("Previous Page") {
                navigationState?.previousPage()
            }
            .keyboardShortcut("[", modifiers: [.command])
            .disabled(navigationState?.hasPrevious != true)

            Button("Next Page") {
                navigationState?.nextPage()
            }
            .keyboardShortcut("]", modifiers: [.command])
            .disabled(navigationState?.hasNext != true)

            Divider()

            Button("Fit to Window", systemImage: "magnifyingglass") {
                zoomController?.zoomToFit()
            }
            .keyboardShortcut("0", modifiers: [.command])
            .disabled(zoomController == nil)

            Button("Zoom In") {
                zoomController?.zoomIn()
            }
            .keyboardShortcut("+", modifiers: [.command])
            .disabled(zoomController == nil)

            Button("Zoom Out") {
                zoomController?.zoomOut()
            }
            .keyboardShortcut("-", modifiers: [.command])
            .disabled(zoomController == nil)
        }
    }

    /// Radio-style binding for the View ▸ Filter By Status menu: selecting an option sets the focused project's filter, deselecting is a no-op (one option is always active). With no project in front nothing is checked and the menu is disabled.
    private func filterBinding(for option: PageFilterOption) -> Binding<Bool> {
        Binding(
            get: { navigationState?.activeStatusFilter == option },
            set: { if $0 { navigationState?.activeStatusFilter = option } }
        )
    }
}
