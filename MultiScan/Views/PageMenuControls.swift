//
//  PageMenuControls.swift
//  MultiScan
//
//  Menu building blocks shared by every place that offers page actions: the per-page context menu (thumbnail sidebar + iPhone page grid), the review toolbar and its iPad/iPhone overflow menu, and the menu bar.
//
//  These are deliberately *pieces* rather than one monolithic menu — each call site keeps its own grouping (Section vs Divider) and ordering, but the item bodies and their labels/symbols live in exactly one place.
//
//  ## The page context menu
//  Top to bottom: the **page-number submenu** (its label is what the page is called — "Page 7 of 180", or "Page vii" once the project has printed numbering; inside, the page's place in the import, the quick numbering edits, and the way into the numbering sheet), Share Page Text…, the chapter items, the **Scan** submenu (file name, what recognized the text, separate / rejoin / view the original, read again), the **Adjust** submenu (rotation, contrast, black point), move up/down, insert (iOS), delete.
//
//  ## Why the menu is a view, and where its dialogs live
//  `pageContextMenu` is attached to every thumbnail, so whatever it does per cell is paid for every cell that scrolls into view. Two rules follow:
//  - **The menu's content is a `View` type (`PageContextMenuItems`), not expressions written inside the `contextMenu { }` closure.** The closure runs whenever the cell's body does; a view's `body` runs when the menu is actually opened. The earlier inline version built a share payload — decoding and re-encoding the page's whole text — for each thumbnail as it appeared, which is what made long sidebars stutter.
//  - **Nothing a menu item leads to is declared per cell.** The delete confirmation, the chapter and printed-number alerts, and the share sheet are declared once per list (`pageMenuDialogs`) and driven by a `PageMenuRequests` the items write to.
//

import SwiftUI
import SwiftData

// MARK: - Actions the review view performs

/// What a page's menus can ask the review view to do. Each closure is optional: a menu shows an item only where its host can perform it. One value instead of a growing list of callback parameters on every list, cell, and menu — and the same value reaches the menu bar through `FocusedValues.pageActions`.
struct PageActions {
    /// Insert pages at a position; the Int is the page number to insert after (0 = at the beginning). The context menu offers these on iOS only — macOS appends through the File menu.
    var insertFromPhotos: ((Int) -> Void)?
    var insertFromFiles: ((Int) -> Void)?
    /// Opens the artwork capture overlay for a page.
    var captureArtwork: ((Page) -> Void)?
    /// Smart Separate after import: looks at one page / at the whole project.
    var separate: ((Page) -> Void)?
    var separateProject: (() -> Void)?
    /// Puts a separated scan back on one page.
    var rejoin: ((Page) -> Void)?
    /// Shows the whole scan a separated page was cut from.
    var viewOriginalScan: ((Page) -> Void)?
    /// Reads the page's text again with the configured engine / puts Apple Vision's text back.
    var recognizeAgain: ((Page) -> Void)?
    var restoreVisionText: ((Page) -> Void)?
    /// Opens the project's Page Numbering sheet.
    var openPageNumbering: (() -> Void)?
}

extension Page {
    /// Whether an import is working in this page's project. Scan actions (separate, rejoin, read again) wait for it: the import is reading pages and may be changing which pages there are.
    @MainActor var isInImportingProject: Bool {
        document.map { ProjectImportPipeline.shared.isImporting($0) } ?? false
    }
}

// MARK: - Image

/// Rotate Clockwise / Rotate Counterclockwise.
struct PageRotationButtons: View {
    let page: Page?
    /// Performs the rotation, so it can be undone (`NavigationState.rotatePage`).
    let navigationState: NavigationState?

    /// Adds ⌘R / ⌘⇧R. Only the macOS Image menu should set this — duplicating the shortcut on context menus would make it ambiguous.
    var showsKeyboardShortcuts = false

    var body: some View {
        PageRotationButton(page: page, navigationState: navigationState, direction: .clockwise, showsKeyboardShortcut: showsKeyboardShortcuts)
        PageRotationButton(page: page, navigationState: navigationState, direction: .counterclockwise, showsKeyboardShortcut: showsKeyboardShortcuts)
    }
}

/// One of the two rotation commands, on its own — the review toolbar offers each as a separate item.
struct PageRotationButton: View {
    enum Direction {
        case clockwise, counterclockwise
    }

    let page: Page?
    /// Performs the rotation, so it can be undone (`NavigationState.rotatePage`).
    let navigationState: NavigationState?
    let direction: Direction

    /// Adds ⌘R (clockwise) / ⌘⇧R (counterclockwise). See `PageRotationButtons.showsKeyboardShortcuts`.
    var showsKeyboardShortcut = false

    var body: some View {
        Button {
            // `rotatePage` goes through `rotateDisplay`, which also turns the page's capture rectangles; never assign `rotation` directly.
            if let page, let navigationState {
                navigationState.rotatePage(page, by: direction == .clockwise ? 90 : 270)
            }
        } label: {
            switch direction {
            case .clockwise: Label("Rotate Clockwise", systemImage: "rotate.right")
            case .counterclockwise: Label("Rotate Counterclockwise", systemImage: "rotate.left")
            }
        }
        .keyboardShortcut(showsKeyboardShortcut
            ? KeyboardShortcut("R", modifiers: direction == .clockwise ? [.command] : [.command, .shift])
            : nil)
        .disabled(page == nil || navigationState == nil)
    }
}

/// Increase Contrast / Increase Black Point toggles (non-destructive display adjustments).
struct PageAdjustmentToggles: View {
    let page: Page?

    var body: some View {
        Toggle(isOn: Binding(
            get: { page?.increaseContrast ?? false },
            set: { page?.increaseContrast = $0 }
        )) {
            Label("Increase Contrast", systemImage: "circle.lefthalf.filled")
        }
        .disabled(page == nil)

        Toggle(isOn: Binding(
            get: { page?.increaseBlackPoint ?? false },
            set: { page?.increaseBlackPoint = $0 }
        )) {
            Label("Increase Black Point", systemImage: "character.magnify")
        }
        .disabled(page == nil)
    }
}

/// "Capture Artwork…" — opens the crop overlay for a page. Shown wherever a page is in context (viewer context menu, Edit menu, the review toolbar — on iOS its overflow menu).
struct CaptureArtworkButton: View {
    let page: Page?
    let action: () -> Void
    var showsKeyboardShortcut = false
    /// `false` for a Mac toolbar item — see `ReviewView`'s `toolTitlesShowEllipsis`.
    var showsEllipsis = true

    var body: some View {
        Button(action: action) {
            Label(showsEllipsis ? "Capture Artwork…" : "Capture Artwork", systemImage: "crop")
        }
        .keyboardShortcut(showsKeyboardShortcut ? KeyboardShortcut("A", modifiers: [.command, .shift]) : nil)
        .disabled(page == nil)
    }
}

/// Smart Separate for one page: Separate into Two Pages… (a whole scan) or Rejoin Separated Pages… (a page that was separated), and View Original Scan… — the whole image a separated page was cut from. The menu bar shows these as Edit ▸ Smart Separate; the page context menu and the iOS overflow menu list them inline.
struct SmartSeparateMenuItems: View {
    let page: Page?
    let actions: PageActions

    var body: some View {
        let isImporting = page?.isInImportingProject ?? false

        if let page, page.isSeparated {
            if let rejoin = actions.rejoin {
                Button { rejoin(page) } label: {
                    Label("Rejoin Separated Pages…", systemImage: "rectangle.portrait.on.rectangle.portrait")
                }
                .disabled(isImporting)
            }
        } else if let separate = actions.separate {
            Button { if let page { separate(page) } } label: {
                Label("Separate into Two Pages…", systemImage: "rectangle.split.2x1")
            }
            .disabled(isImporting || (page.map { !PageSeparationService.canSeparate($0) } ?? true))
        }

        if let viewOriginalScan = actions.viewOriginalScan {
            // Only a separated page has an original that differs from what the viewer already shows.
            Button { if let page { viewOriginalScan(page) } } label: {
                Label("View Original Scan…", systemImage: "photo")
            }
            .disabled(page?.isSeparated != true)
        }
    }
}

/// Reading a page's text again: Recognize Text Again and, when a model wrote the current text, Restore Apple Vision Text….
///
/// Recognize Text Again acts at once (the replaced text comes back with Undo), so its title has no ellipsis — except while choosing it leads to the "which model?" question (Settings ▸ OCR Engine ▸ Always ask which model to use, and no answer being remembered).
struct PageRecognitionMenuItems: View {
    let page: Page?
    let actions: PageActions

    var body: some View {
        let isImporting = page?.isInImportingProject ?? false

        if let recognizeAgain = actions.recognizeAgain {
            Button { if let page { recognizeAgain(page) } } label: {
                Label(OCREngineSettings.shared.asksForModelNow ? "Recognize Text Again…" : "Recognize Text Again", systemImage: "text.viewfinder")
            }
            .disabled(page == nil || isImporting)
        }

        if let page, let restore = actions.restoreVisionText, PageRecognitionService.textCameFromModel(page) {
            Button { restore(page) } label: {
                Label("Restore Apple Vision Text…", systemImage: "arrow.uturn.backward")
            }
            .disabled(isImporting)
        }
    }
}

/// The **Scan** submenu of a page's menus (context menu, iOS overflow menu): where the page came from — its file name, and what recognized its text when that wasn't Apple Vision — then Smart Separate's items and reading the text again. What replaces or merges page text here is confirmed by the host before it acts — except Recognize Text Again, which can be undone instead.
struct PageScanMenu: View {
    let page: Page
    let actions: PageActions

    var body: some View {
        Menu {
            Section {
                if let fileName = page.originalFileName {
                    Text(fileName)
                }
                if let engine = page.ocrEngine, engine != "vision" {
                    Text("Recognized by \(OCREngineKind.displayName(forProvenance: engine))", comment: "Scan submenu: OCR engine that produced the page text")
                }
            }

            Section {
                SmartSeparateMenuItems(page: page, actions: actions)
                PageRecognitionMenuItems(page: page, actions: actions)
            }
        } label: {
            Label("Scan", systemImage: "document.viewfinder")
        }
    }
}

/// The **Adjust** submenu: how the page's picture is shown — rotation, contrast, black point. Display only; nothing here changes the stored image.
struct PageAdjustMenu: View {
    let page: Page
    let navigationState: NavigationState

    var body: some View {
        Menu {
            Section {
                PageRotationButtons(page: page, navigationState: navigationState)
            }
            Section {
                PageAdjustmentToggles(page: page)
            }
        } label: {
            Label("Adjust", systemImage: "slider.horizontal.3")
        }
    }
}

// MARK: - Page number

/// The page-number submenu. Its label is what the page is called — "Page 7 of 180" in a project without printed numbering, the printed number once there is one ("Page vii"), "Import Page 7 of 180" for a page the numbering leaves out.
///
/// Inside: the page's place in the import (when the label shows something else), the quick edits — start counting here in digits or Roman numerals, say what is printed on this page, mark the page as having no number — and the way into the full Page Numbering sheet.
struct PageNumberMenu: View {
    let page: Page
    let document: Document
    /// Asks for the number printed on this page (an alert with a text field, owned by the host).
    let onSetPrintedNumber: () -> Void
    /// Opens the Page Numbering sheet. The item is left out where the host can't — or where the host's menu already has Page Numbering… elsewhere (the iOS overflow menu's Project section).
    var onOpenNumbering: (() -> Void)?

    var body: some View {
        let label = page.displayLabel
        let isNumbered = document.printedNumberingData != nil

        Menu {
            if isNumbered {
                Section {
                    Text(label.importOrder)
                }
            }

            Section {
                Button {
                    PageNumbering.startNumbering(at: page, style: .arabic, in: document)
                } label: {
                    Label("Start Numbers Here (1, 2, 3)", systemImage: "number")
                }

                Button {
                    PageNumbering.startNumbering(at: page, style: .roman, in: document)
                } label: {
                    Label("Start Roman Numerals Here (i, ii, iii)", systemImage: "textformat")
                }

                Button(action: onSetPrintedNumber) {
                    Label("Set Printed Page Number…", systemImage: "character.cursor.ibeam")
                }

                Toggle(isOn: Binding(
                    get: { PageNumbering.isMarkedUnnumbered(page, in: document) },
                    set: { PageNumbering.setUnnumbered($0, page: page, in: document) }
                )) {
                    Label("Unnumbered Page", systemImage: "nosign")
                }
            }

            if let onOpenNumbering {
                Section {
                    Button(action: onOpenNumbering) {
                        Label("Page Numbering…", systemImage: "list.number")
                    }
                }
            }
        } label: {
            Text(label.full)
        }
    }
}

extension View {
    /// "What is printed on this page?" — digits ("41") continue in digits from here, a Roman numeral ("xii") in Roman numerals. For getting the count back on track when a scan skipped a page.
    func printedPageNumberEditor(page: Binding<Page?>, draft: Binding<String>) -> some View {
        alert(
            "Printed Page Number",
            isPresented: Binding(get: { page.wrappedValue != nil }, set: { if !$0 { page.wrappedValue = nil } }),
            presenting: page.wrappedValue
        ) { page in
            TextField("Number", text: draft)
            Button("Set") {
                if let document = page.document {
                    PageNumbering.setPrintedLabel(draft.wrappedValue, for: page, in: document)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { page in
            Text("Enter the number printed on \(page.displayLabel.importOrder). The pages after it count on from there. Use Roman numerals (xii) for front matter.")
        }
    }
}

// MARK: - Review

/// Marks the current page reviewed / not reviewed.
struct PageReviewStatusButton: View {
    let navigationState: NavigationState

    var body: some View {
        let isDone = navigationState.currentPage?.isDone == true
        Button {
            navigationState.toggleCurrentPageDone()
        } label: {
            Label(
                isDone ? "Mark as Not Reviewed" : "Mark as Reviewed",
                systemImage: isDone ? "checkmark.circle.fill" : "checkmark.circle"
            )
        }
    }
}

/// Switches between sequential and shuffled page order.
struct PageOrderButton: View {
    let navigationState: NavigationState

    var body: some View {
        let isRandomized = navigationState.isRandomized
        Button {
            navigationState.toggleRandomization()
        } label: {
            Label(
                isRandomized ? "Sequential Order" : "Shuffled Order",
                systemImage: isRandomized ? "shuffle.circle.fill" : "shuffle.circle"
            )
        }
    }
}

// MARK: - Chapters

/// "Mark Chapter Start…" / "Edit Chapter Title…" + "Remove Chapter Mark". The editing alert is owned by whoever presents these (`chapterTitleEditor`).
struct ChapterMenuItems: View {
    let page: Page?
    let onEdit: () -> Void

    var body: some View {
        ChapterTitleButton(page: page, onEdit: onEdit)
        RemoveChapterMarkButton(page: page)
    }
}

/// "Mark Chapter Start…", or "Edit Chapter Title…" on a page that starts a chapter. On its own it is the review toolbar's chapter item.
struct ChapterTitleButton: View {
    let page: Page?
    let onEdit: () -> Void
    /// `false` for a Mac toolbar item — see `ReviewView`'s `toolTitlesShowEllipsis`.
    var showsEllipsis = true

    var body: some View {
        Button(action: onEdit) {
            if page?.sectionTitle != nil {
                Label(showsEllipsis ? "Edit Chapter Title…" : "Edit Chapter Title", systemImage: "bookmark")
            } else {
                Label(showsEllipsis ? "Mark Chapter Start…" : "Mark Chapter Start", systemImage: "bookmark")
            }
        }
        .disabled(page == nil)
    }
}

/// "Remove Chapter Mark" — there only for a page that starts a chapter.
struct RemoveChapterMarkButton: View {
    let page: Page?

    var body: some View {
        if let page, page.sectionTitle != nil {
            Button {
                page.sectionTitle = nil
                page.sectionTitleIsAutomatic = false
                page.document?.lastModified = Date()
            } label: {
                Label("Remove Chapter Mark", systemImage: "bookmark.slash")
            }
        }
    }
}

extension View {
    /// The one chapter-title alert: a text field prefilled with the current title. Saving writes `sectionTitle` and marks it manual so automatic detection never overrides it.
    func chapterTitleEditor(isPresented: Binding<Bool>, page: Page?, draft: Binding<String>) -> some View {
        alert(
            page?.sectionTitle == nil ? "Mark Chapter Start" : "Edit Chapter Title",
            isPresented: isPresented
        ) {
            TextField("Chapter title", text: draft)
            Button("Save") {
                let trimmed = draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let page, !trimmed.isEmpty else { return }
                page.sectionTitle = trimmed
                page.sectionTitleIsAutomatic = false
                page.document?.lastModified = Date()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let page {
                Text("Page \(page.pageNumber) will begin this chapter in the sidebar, the Digest, and exports.")
            }
        }
    }
}

// MARK: - Delete

extension View {
    /// The one "Delete Page N?" confirmation, shared by the page context menu and the Edit ▸ Delete Page… command.
    func deletePageConfirmation(isPresented: Binding<Bool>, pageNumber: Int, onDelete: @escaping () -> Void) -> some View {
        confirmationDialog(
            "Delete Page \(pageNumber)?",
            isPresented: isPresented,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive, action: onDelete)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will permanently delete the page from your project. This cannot be undone.")
        }
    }
}

// MARK: - Page Context Menu

/// What a page menu has asked for that needs a dialog or a sheet. One per list (`pageMenuDialogs`), written by the menu items of whichever page was right-clicked — so the dialogs exist once, not once per thumbnail.
@Observable
final class PageMenuRequests {
    /// The page whose deletion is being confirmed.
    var pageToDelete: Page?

    /// The page whose chapter title is being edited, and the text field's contents.
    var chapterPage: Page?
    var chapterDraft = ""

    /// The page whose printed number is being entered, and the text field's contents.
    var printedNumberPage: Page?
    var printedNumberDraft = ""

    /// Text on its way to the share sheet.
    var shareItem: ExportShareItem?

    /// A confirmation or alert of this list's is up. (The iPhone review view's text sheet steps aside for these.)
    var isPresentingDialog: Bool {
        pageToDelete != nil || chapterPage != nil || printedNumberPage != nil
    }

    func editChapter(of page: Page) {
        chapterDraft = page.sectionTitle ?? ""
        chapterPage = page
    }

    func setPrintedNumber(of page: Page) {
        printedNumberDraft = page.printedPageLabel ?? ""
        printedNumberPage = page
    }

    /// Shares one page's text. The payload is built here, when the user asks — never while a menu is merely being attached to a cell.
    func share(_ page: Page, in document: Document) {
        let text = TextExporter.exportableText(for: page)
        shareItem = ExportShareItem(RichText(text, suggestedName: "\(document.name) — \(page.displayLabel.short)"))
    }
}

/// The contents of the per-page context menu. A view of its own so that its body — which resolves the page's label and looks through the project's pages — runs when the menu opens, not for every thumbnail that scrolls past.
struct PageContextMenuItems: View {
    let page: Page
    let document: Document
    let navigationState: NavigationState
    let actions: PageActions
    let requests: PageMenuRequests

    var body: some View {
        let isLocked = navigationState.isStructureLocked
        let hasPageBefore = document.unwrappedPages.contains { $0.pageNumber == page.pageNumber - 1 }
        let hasPageAfter = document.unwrappedPages.contains { $0.pageNumber == page.pageNumber + 1 }

        Section {
            PageNumberMenu(
                page: page,
                document: document,
                onSetPrintedNumber: { requests.setPrintedNumber(of: page) },
                onOpenNumbering: actions.openPageNumbering
            )
        }

        Section {
            // `exportableText` swaps capture references for real images and tables for native tables (macOS) before anything leaves the app.
            Button {
                requests.share(page, in: document)
            } label: {
                Label("Share Page Text…", systemImage: "square.and.arrow.up")
            }
            .disabled(page.recognitionState == .pending)
        }

        Section {
            ChapterMenuItems(page: page) { requests.editChapter(of: page) }
        }

        Section {
            PageScanMenu(page: page, actions: actions)
            PageAdjustMenu(page: page, navigationState: navigationState)
        }

        // Reordering (undoable, through NavigationState)
        Section {
            Button {
                navigationState.movePage(page, by: -1)
            } label: {
                Label("Move Page Up", systemImage: "arrow.up")
            }
            .disabled(!hasPageBefore || isLocked)

            Button {
                navigationState.movePage(page, by: 1)
            } label: {
                Label("Move Page Down", systemImage: "arrow.down")
            }
            .disabled(!hasPageAfter || isLocked)
        }

        #if os(iOS)
        if actions.insertFromPhotos != nil || actions.insertFromFiles != nil {
            Section {
                insertMenu("Insert Pages Before", insertAfter: page.pageNumber - 1)
                insertMenu("Insert Pages After", insertAfter: page.pageNumber)
            }
        }
        #endif

        Section {
            Button(role: .destructive) {
                requests.pageToDelete = page
            } label: {
                Label("Delete Page…", systemImage: "trash")
            }
            .disabled(document.totalPages <= 1 || isLocked)
        }
    }

    #if os(iOS)
    private func insertMenu(_ title: LocalizedStringKey, insertAfter: Int) -> some View {
        Menu {
            if let insertFromPhotos = actions.insertFromPhotos {
                Button("From Photos…", systemImage: "photo.on.rectangle") {
                    insertFromPhotos(insertAfter)
                }
            }
            if let insertFromFiles = actions.insertFromFiles {
                Button("From Files…", systemImage: "folder") {
                    insertFromFiles(insertAfter)
                }
            }
        } label: {
            Label(title, systemImage: "doc.badge.plus")
        }
    }
    #endif
}

/// Everything the page menus of one list can lead to, declared once: the delete confirmation, the chapter-title and printed-number alerts, and the share sheet.
private struct PageMenuDialogs: ViewModifier {
    @Bindable var requests: PageMenuRequests
    let navigationState: NavigationState

    @Environment(\.modelContext) private var modelContext

    func body(content: Content) -> some View {
        // Captured for the button's action: the request is cleared as the dialog goes away, and which happens first isn't promised.
        let pageToDelete = requests.pageToDelete

        content
            .deletePageConfirmation(
                isPresented: Binding(get: { requests.pageToDelete != nil }, set: { if !$0 { requests.pageToDelete = nil } }),
                pageNumber: pageToDelete?.pageNumber ?? 0
            ) {
                guard let page = pageToDelete else { return }
                // ⚠️ The request is over before the page goes — not when the dialog's binding is set afterwards. With the deletion's animated update still waiting, SwiftUI re-read this body *while* the binding was clearing the request (an `@Observable` tells its observers before the value changes), saw the page still asked for, and never looked again: the dialog came back, for a page that was gone (measured on macOS 27, deleting a page ahead of the one on screen).
                requests.pageToDelete = nil
                withAnimation {
                    navigationState.deletePage(page, modelContext: modelContext)
                }
            }
            .chapterTitleEditor(
                isPresented: Binding(get: { requests.chapterPage != nil }, set: { if !$0 { requests.chapterPage = nil } }),
                page: requests.chapterPage,
                draft: $requests.chapterDraft
            )
            .printedPageNumberEditor(page: $requests.printedNumberPage, draft: $requests.printedNumberDraft)
            .exportShareSheet(item: $requests.shareItem)
    }
}

extension View {
    /// Attaches the shared per-page context menu to a page cell. The dialogs it leads to belong to the list: see `pageMenuDialogs`.
    func pageContextMenu(
        for page: Page,
        in document: Document,
        navigationState: NavigationState,
        actions: PageActions = PageActions(),
        requests: PageMenuRequests
    ) -> some View {
        contextMenu {
            PageContextMenuItems(page: page, document: document, navigationState: navigationState, actions: actions, requests: requests)
        }
    }

    /// Declares, once for a whole list of pages, the dialogs and the share sheet its page menus lead to.
    func pageMenuDialogs(_ requests: PageMenuRequests, navigationState: NavigationState) -> some View {
        modifier(PageMenuDialogs(requests: requests, navigationState: navigationState))
    }
}

// MARK: - Export & Statistics

/// Opens the export panel.
struct ExportProjectTextButton: View {
    /// `false` for a Mac toolbar item — see `ReviewView`'s `toolTitlesShowEllipsis`.
    var showsEllipsis = true
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(showsEllipsis ? "Export Project Text…" : "Export Project Text", systemImage: "square.and.arrow.up.on.square")
        }
    }
}

/// Non-interactive word/character count for a page.
struct PageStatisticsLabel: View {
    let page: Page

    var body: some View {
        let plain = page.plainText
        Label("\(TextStatistics.wordCount(of: plain)) words, \(plain.count) characters",
              systemImage: "textformat")
    }
}

// MARK: - Previews

// The submenus as they appear in a page's menu, opened from buttons so they can be tried in the canvas: a project without printed numbering, then one with Roman front matter, an unnumbered page, and a separated page a model read.
#Preview("Page menus") {
    let container = previewContainer()
    let context = container.mainContext

    let plain = Document(name: "No numbering", totalPages: 2)
    let numbered = Document(name: "Numbered", totalPages: 4)
    for document in [plain, numbered] {
        context.insert(document)
        let pages = (1...document.totalPages).map {
            Page(pageNumber: $0, text: "Sample text for page \($0).", imageData: nil, originalFileName: "IMG_\(7300 + $0).HEIC")
        }
        for page in pages { page.document = document }
        document.pages = pages
    }
    try? context.save()

    let numberedPages = numbered.sortedPages
    PageNumbering.startNumbering(at: numberedPages[0], style: .roman, in: numbered)
    PageNumbering.setUnnumbered(true, page: numberedPages[1], in: numbered)
    PageNumbering.startNumbering(at: numberedPages[2], style: .arabic, in: numbered)
    numberedPages[3].ocrEngine = "lmstudio:qwen3-vl-8b"
    numberedPages[3].splitPosition = 1

    let navigationState = NavigationState()
    navigationState.setupNavigation(for: numbered)
    let actions = PageActions(
        separate: { _ in }, rejoin: { _ in }, viewOriginalScan: { _ in },
        recognizeAgain: { _ in }, restoreVisionText: { _ in }, openPageNumbering: {}
    )

    return Form {
        ForEach([plain.sortedPages[0]] + numberedPages) { page in
            if let document = page.document {
                Section("\(document.name) — project page \(page.pageNumber)") {
                    PageNumberMenu(page: page, document: document, onSetPrintedNumber: {}, onOpenNumbering: {})
                    PageScanMenu(page: page, actions: actions)
                    PageAdjustMenu(page: page, navigationState: navigationState)
                    // The whole menu, as the sidebar and the page grid attach it.
                    Text("Right-click for the page’s whole menu")
                        .foregroundStyle(.secondary)
                        .contextMenu {
                            PageContextMenuItems(page: page, document: document, navigationState: navigationState, actions: actions, requests: PageMenuRequests())
                        }
                }
            }
        }
    }
    .formStyle(.grouped)
    .frame(width: 420, height: 760)
    .modelContainer(container)
}
