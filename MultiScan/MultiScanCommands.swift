//
//  MultiScanCommands.swift
//  MultiScan
//
//  The menu bar (macOS + iPadOS) and hardware-keyboard commands. Everything that acts on a project reads the focused review view's state through `FocusedValues` (see `MultiScanApp.swift`), so a command is enabled exactly when a window that can perform it has focus.
//

import SwiftUI

struct MultiScanCommands: Commands {
    @AppStorage(DefaultsKey.showStatisticsPane) private var showStatisticsPane = false
    @AppStorage(DefaultsKey.showSmartCleanup) private var showSmartCleanup = false
    @AppStorage(DefaultsKey.showThumbnails) private var showThumbnails = true
    @AppStorage(DefaultsKey.showTextPanel) private var showTextPanel = true
    @AppStorage(DefaultsKey.filterOption) private var filterOption = PageFilterOption.all.rawValue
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
    @FocusedBinding(\.showChapterEditor) private var showChapterEditor
    @FocusedBinding(\.showPageNumbering) private var showPageNumbering
    @FocusedBinding(\.showProgress) private var showProgress
    @FocusedValue(\.pageActions) private var pageActions

    private var document: Document? { navigationState?.selectedDocument }
    private var currentPage: Page? { navigationState?.currentPage }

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
            Link("MultiScan Documentation", destination: URL(string: "https://multiscan.jservices.co/help")!)
            Link("Open MultiScan Repository on GitHub", destination: URL(string: "https://github.com/jordanlucero/MultiScan")!)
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

            Button("Export Project Text…", systemImage: "square.and.arrow.up") {
                textController?.saveNow()
                showExportPanel = true
            }
            .keyboardShortcut("C", modifiers: [.command, .option])
            .disabled(document == nil)

            Divider()

            Button("Page Numbering…", systemImage: "number") {
                showPageNumbering = true
            }
            .disabled(showPageNumbering == nil)

            // Looks through the whole project for scans that show two facing pages; nothing changes until the sheet is confirmed.
            Button("Smart Separate Pages…", systemImage: "rectangle.split.2x1") {
                pageActions?.separateProject?()
            }
            // Not while the project is importing: the import owns the page structure until it finishes.
            .disabled(pageActions?.separateProject == nil || navigationState?.isStructureLocked == true)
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

            Divider()

            Button(currentPage?.isDone == true ? "Mark Page as Not Reviewed" : "Mark Page as Reviewed",
                   systemImage: currentPage?.isDone == true ? "x.circle" : "checkmark.circle") {
                navigationState?.toggleCurrentPageDone()
            }
            .keyboardShortcut("D", modifiers: [.command])
            .disabled(currentPage == nil)

            Button(currentPage?.sectionTitle == nil ? "Mark Chapter Start…" : "Edit Chapter Title…", systemImage: "bookmark") {
                showChapterEditor = true
            }
            .keyboardShortcut("B", modifiers: [.command, .option])
            .disabled(currentPage == nil || showChapterEditor == nil)

            Divider()

            // Things done *to the page's content* live here rather than under Image, which is display options for the picture only.
            // Opens the capture overlay centered on the page; right-click on the viewer seeds it at the pointer instead.
            CaptureArtworkButton(page: showArtworkCapture == nil ? nil : currentPage, action: { showArtworkCapture = true }, showsKeyboardShortcut: true)

            // Smart Separate for the current page, as its own submenu: separate / rejoin, and look at the original scan. (The project-wide command is File ▸ Smart Separate Pages….)
            // With no project in front, the items stay in the menus, disabled (placeholder actions, no page).
            let scanPage = pageActions == nil ? nil : currentPage
            let scanActions = pageActions ?? PageActions(separate: { _ in }, viewOriginalScan: { _ in }, recognizeAgain: { _ in })
            Menu("Smart Separate", systemImage: "rectangle.split.2x1") {
                SmartSeparateMenuItems(page: scanPage, actions: scanActions)
            }

            PageRecognitionMenuItems(page: scanPage, actions: scanActions)

            Divider()

            Button("Move Page Up", systemImage: "arrow.up") {
                navigationState?.moveCurrentPageUp()
            }
            .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            .disabled(navigationState?.canMoveCurrentPageUp != true)

            Button("Move Page Down") {
                navigationState?.moveCurrentPageDown()
            }
            .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            .disabled(navigationState?.canMoveCurrentPageDown != true)

            Divider()

            Button("Delete Page…", systemImage: "trash", role: .destructive) {
                showDeletePageConfirmation = true
            }
            .keyboardShortcut(.delete, modifiers: [.command])
            .disabled(currentPage == nil || (document?.totalPages ?? 0) <= 1 || showDeletePageConfirmation == nil || navigationState?.isStructureLocked == true)
        }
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
        }
    }

    // MARK: - Image

    /// Display options for the page image only: rotation, the two adjustments, HDR. Anything that changes the page's content or structure (capturing artwork, separating / rejoining a scan, reading the text again) is under Edit.
    private var imageCommands: some Commands {
        CommandMenu("Image") {
            PageRotationButtons(page: currentPage, navigationState: navigationState, showsKeyboardShortcuts: true)

            Divider()

            PageAdjustmentToggles(page: currentPage)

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

            Button("Read in Digest", systemImage: "book.pages") {
                textController?.saveNow()
                showDigest = true
            }
            .keyboardShortcut("D", modifiers: [.command, .shift])
            .disabled(showDigest == nil)

            Divider()

            Menu("Filter By Status", systemImage: "line.3.horizontal.decrease.circle") {
                // Labels are menu-specific; the stored values come from PageFilterOption
                Toggle("All Pages", isOn: filterBinding(for: .all))
                Toggle("Reviewed Only", isOn: filterBinding(for: .done))
                Toggle("Not Reviewed Only", isOn: filterBinding(for: .notDone))
            }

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

    /// Radio-style binding for the View ▸ Filter By Status menu: selecting an option stores it, deselecting is a no-op (one option is always active).
    private func filterBinding(for option: PageFilterOption) -> Binding<Bool> {
        Binding(
            get: { filterOption == option.rawValue },
            set: { if $0 { filterOption = option.rawValue } }
        )
    }
}
