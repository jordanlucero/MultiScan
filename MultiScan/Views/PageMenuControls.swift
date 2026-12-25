//
//  PageMenuControls.swift
//  MultiScan
//
//  Menu building blocks shared by every place that offers page actions: the per-page context menu (thumbnail sidebar + iPhone page grid), the review toolbar and its iPad/iPhone overflow menu, and the menu bar.
//
//  These are deliberately *pieces* rather than one monolithic menu — each call site keeps its own grouping (Section vs Divider) and ordering, but the item bodies and their labels/symbols live in exactly one place.
//
//  ## The page context menu
//  Top to bottom: the **page-number submenu** (its label is what the page is called — "Page 7 of 180", or "Page vii" once the project has printed numbering; inside, the page's place in the import, the quick numbering edits, and the way into the numbering sheet), Share Page Text…, Select (iOS) or Add to Selection (Mac), the chapter items, the **Scan** submenu (file name, what recognized the text, separate / rejoin / view the original, read again), the **Adjust** submenu (rotation, contrast, black point), move up/down, insert (iOS), delete.
//
//  ## One page or several
//  Every piece here takes the **pages** it acts on: one page from a page's own menu, the selection when several pages are selected (`NavigationState.actionPages` is what the toolbar and the menu bar pass). A page's context menu becomes the selection's menu (`PageSelectionMenuItems`) when the page it was opened on is one of several selected pages — as in the Finder, a menu opened on an unselected page is about that page alone.
//
//  ## Why the menu is a view, and where its dialogs live
//  `pageContextMenu` is attached to every thumbnail, so whatever it does per cell is paid for every cell that scrolls into view. Two rules follow:
//  - **The menu's content is a `View` type (`PageContextMenuItems`), not expressions written inside the `contextMenu { }` closure.** The closure runs whenever the cell's body does; a view's `body` runs when the menu is actually opened. The earlier inline version built a share payload — decoding and re-encoding the page's whole text — for each thumbnail as it appeared, which is what made long sidebars stutter.
//  - **Nothing a menu item leads to is declared per cell.** The delete confirmation, the printed-number alert, and the share sheet are declared once per list (`pageMenuDialogs`) and driven by a `PageMenuRequests` the items write to.
//

import SwiftUI
import SwiftData

// MARK: - Actions the review view performs

/// Something a page's menus can ask the review view to do.
///
/// An enumeration, and not a closure for each, because the iPhone's page grid passes the actions on after dismissing itself. It does that for whatever comes, and `ReviewView.carryOut` doesn't compile without a new one. (With closures the grid had a list of its own, and an action missing from it was missing from the menu, without a word.)
enum PageAction {
    /// Insert pages before or after a page. The context menu offers these on iOS only — macOS appends through the File menu.
    case insertFromPhotos(PageInsertion)
    case insertFromFiles(PageInsertion)
    /// Smart Separate after import: looks at one page / at the whole project.
    case separate(Page)
    case separateProject
    /// Puts separated scans back on one page each: every scan that one of these pages shows part of.
    case rejoin([Page])
    /// Shows the whole scan a separated page was cut from.
    case viewOriginalScan(Page)
    /// Reads the pages' text again with the configured engine / puts Apple Vision's text back.
    case recognizeAgain([Page])
    case restoreVisionText([Page])
    /// Opens the export panel on these pages only (the panel can still be switched to the whole project).
    case exportPages([Page])
    /// Opens the project's Page Numbering sheet.
    case openPageNumbering
}

/// Who carries those out. One value instead of a growing list of callback parameters on every list, cell, and menu — and the same value reaches the menu bar through `FocusedValues.pageActions`.
struct PageActions: Equatable {
    /// Whose actions these are. Two values are the same if they come from the same review view in the same state, whatever closure they carry: a view that is handed them again then needn't run again. `nil`, for actions made in passing, is never the same as anything.
    var owner: ObjectIdentifier?
    /// What else `perform` depends on that isn't kept in the review view's state: the layout it is in.
    var isCompact = false
    /// Reading pages again, restoring their text or rejoining them is under way, and there is only one of these at a time: the items that start another wait for it.
    var isPerformingOperation = false
    /// Does nothing in previews, and in the menu bar while no project is in front.
    var perform: (PageAction) -> Void = { _ in }

    static func == (a: Self, b: Self) -> Bool {
        a.owner != nil && a.owner == b.owner && a.isCompact == b.isCompact && a.isPerformingOperation == b.isPerformingOperation
    }
}

extension Page {
    /// Whether an import is working in this page's project. Scan actions (separate, rejoin, read again) wait for it: the import is reading pages and may be changing which pages there are.
    @MainActor var isInImportingProject: Bool {
        document.map { ProjectImportPipeline.shared.isImporting($0) } ?? false
    }
}

// MARK: - Image

/// Rotate Clockwise / Rotate Counterclockwise, for one page or several.
struct PageRotationButtons: View {
    let pages: [Page]
    /// Performs the rotation, so it can be undone (`NavigationState.rotatePages`).
    let navigationState: NavigationState?

    /// Adds ⌘R / ⌘⇧R. Only the macOS Image menu should set this — duplicating the shortcut on context menus would make it ambiguous.
    var showsKeyboardShortcuts = false

    var body: some View {
        PageRotationButton(pages: pages, navigationState: navigationState, direction: .clockwise, showsKeyboardShortcut: showsKeyboardShortcuts)
        PageRotationButton(pages: pages, navigationState: navigationState, direction: .counterclockwise, showsKeyboardShortcut: showsKeyboardShortcuts)
    }
}

/// One of the two rotation commands, on its own — the review toolbar offers each as a separate item.
struct PageRotationButton: View {
    enum Direction {
        case clockwise, counterclockwise
    }

    let pages: [Page]
    /// Performs the rotation, so it can be undone (`NavigationState.rotatePages`).
    let navigationState: NavigationState?
    let direction: Direction

    /// Adds ⌘R (clockwise) / ⌘⇧R (counterclockwise). See `PageRotationButtons.showsKeyboardShortcuts`.
    var showsKeyboardShortcut = false

    var body: some View {
        Button {
            // `rotatePages` goes through `rotateDisplay`, which also turns the pages' capture rectangles; never assign `rotation` directly.
            navigationState?.rotatePages(pages, by: direction == .clockwise ? 90 : 270)
        } label: {
            switch direction {
            case .clockwise: Label("Rotate Clockwise", systemImage: "rotate.right")
            case .counterclockwise: Label("Rotate Counterclockwise", systemImage: "rotate.left")
            }
        }
        .keyboardShortcut(showsKeyboardShortcut
            ? KeyboardShortcut("R", modifiers: direction == .clockwise ? [.command] : [.command, .shift])
            : nil)
        .disabled(pages.isEmpty || navigationState == nil)
    }
}

/// Increase Contrast / Increase Black Point toggles (non-destructive display adjustments), for one page or several. A toggle is on when every one of the pages has the adjustment; choosing it turns the adjustment on for all of them, or — when it is on — off. Undoable (`NavigationState.setFlag`).
struct PageAdjustmentToggles: View {
    let pages: [Page]
    let navigationState: NavigationState?

    var body: some View {
        toggle(.increaseContrast) {
            Label("Increase Contrast", systemImage: "circle.lefthalf.filled")
        }
        toggle(.increaseBlackPoint) {
            Label("Increase Black Point", systemImage: "character.magnify")
        }
    }

    private func toggle(_ flag: PageFlag, @ViewBuilder label: () -> some View) -> some View {
        Toggle(isOn: Binding(
            get: { !pages.isEmpty && pages.allSatisfy(flag.value(of:)) },
            set: { navigationState?.setFlag(flag, to: $0, for: pages) }
        ), label: label)
        .disabled(pages.isEmpty || navigationState == nil)
    }
}

/// "Capture Artwork…" — starts capturing artwork on the page (`ArtworkCaptureOverlay.swift`). Shown wherever a page is in context (Edit menu, the review toolbar — on iOS its overflow menu).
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

/// View ▸ Line Guide and the review toolbar's Line Guide tool: the guide on or off. The same control in both places, so that the name and the symbol can't drift apart.
struct LineGuideToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            Label("Line Guide", systemImage: "text.line.magnify")
        }
    }
}

/// Smart Separate for the pages a menu is about. For one page: Separate into Two Pages… (a whole scan) or Rejoin Separated Pages… (a page that was separated), and View Original Scan… — the whole image a separated page was cut from. For several: Rejoin Separated Pages…, when any of them is separated (separating many scans at once is File ▸ Smart Separate Pages…, which looks at each first). The menu bar shows these as Edit ▸ Smart Separate; the page context menu and the iOS overflow menu list them inline.
struct SmartSeparateMenuItems: View {
    let pages: [Page]
    let actions: PageActions

    var body: some View {
        let isImporting = pages.first?.isInImportingProject ?? false

        if pages.count > 1 {
            if pages.contains(where: \.isSeparated) {
                Button { actions.perform(.rejoin(pages.filter(\.isSeparated))) } label: {
                    Label("Rejoin Separated Pages…", systemImage: "rectangle.portrait.on.rectangle.portrait")
                }
                .disabled(isImporting || actions.isPerformingOperation)
            }
        } else {
            let page = pages.first
            if let page, page.isSeparated {
                Button { actions.perform(.rejoin([page])) } label: {
                    Label("Rejoin Separated Pages…", systemImage: "rectangle.portrait.on.rectangle.portrait")
                }
                .disabled(isImporting || actions.isPerformingOperation)
            } else {
                Button { if let page { actions.perform(.separate(page)) } } label: {
                    Label("Separate into Two Pages…", systemImage: "rectangle.split.2x1")
                }
                .disabled(isImporting || (page.map { !PageSeparationService.canSeparate($0) } ?? true))
            }

            // Only a separated page has an original that differs from what the viewer already shows.
            Button { if let page { actions.perform(.viewOriginalScan(page)) } } label: {
                Label("View Original Scan…", systemImage: "photo")
            }
            .disabled(page?.isSeparated != true)
        }
    }
}

/// Reading pages' text again: Recognize Text Again and, when a model wrote the current text (of any of the pages), Restore Apple Vision Text….
///
/// Recognize Text Again acts at once (the replaced text comes back with Undo), so its title has no ellipsis — except while choosing it leads to the "which model?" question (Settings ▸ OCR Engine ▸ Always ask which model to use, and no answer being remembered).
struct PageRecognitionMenuItems: View {
    let pages: [Page]
    let actions: PageActions

    var body: some View {
        let isImporting = pages.first?.isInImportingProject ?? false

        Button { actions.perform(.recognizeAgain(pages)) } label: {
            Label(OCREngineSettings.shared.asksForModelNow ? "Recognize Text Again…" : "Recognize Text Again", systemImage: "text.viewfinder")
        }
        .disabled(pages.isEmpty || isImporting || actions.isPerformingOperation)

        let fromModel = pages.filter(PageRecognitionService.textCameFromModel)
        if !fromModel.isEmpty {
            Button { actions.perform(.restoreVisionText(fromModel)) } label: {
                Label("Restore Apple Vision Text…", systemImage: "arrow.uturn.backward")
            }
            .disabled(isImporting || actions.isPerformingOperation)
        }
    }
}

/// The **Scan** submenu of a page's menus (context menu, iOS overflow menu, a selection's menu): where the page came from — its file name, and what recognized its text when that wasn't Apple Vision — then Smart Separate's items and reading the text again. For several pages it is the items alone. What replaces or merges page text here is confirmed by the host before it acts — except Recognize Text Again, which can be undone instead.
struct PageScanMenu: View {
    let pages: [Page]
    let actions: PageActions

    var body: some View {
        Menu {
            if pages.count == 1, let page = pages.first {
                Section {
                    if let fileName = page.originalFileName {
                        Text(fileName)
                    }
                    if page.ocrEngine == OCREngineKind.noTextProvenance {
                        Text("Imported Without Text", comment: "Scan submenu: the page was imported with “Don’t Recognize Text”")
                    } else if let reason = page.ocrEngine.flatMap(RecognitionProblem.failureReason(inProvenance:)) {
                        Text("Couldn’t Be Read: \(reason)", comment: "Scan submenu: nothing could read the page's text; the placeholder is the reason, e.g. “its image wasn’t available”")
                    } else if let engine = page.ocrEngine, engine != "vision" {
                        Text("Recognized by \(OCREngineKind.displayName(forProvenance: engine))", comment: "Scan submenu: OCR engine that produced the page text")
                    }
                }
            }

            Section {
                SmartSeparateMenuItems(pages: pages, actions: actions)
                PageRecognitionMenuItems(pages: pages, actions: actions)
            }
        } label: {
            Label("Scan", systemImage: "document.viewfinder")
        }
    }
}

/// The **Adjust** submenu: how the pages' pictures are shown — rotation, contrast, black point. Display only; nothing here changes a stored image.
struct PageAdjustMenu: View {
    let pages: [Page]
    let navigationState: NavigationState

    var body: some View {
        Menu {
            Section {
                PageRotationButtons(pages: pages, navigationState: navigationState)
            }
            Section {
                PageAdjustmentToggles(pages: pages, navigationState: navigationState)
            }
        } label: {
            Label("Adjust", systemImage: "slider.horizontal.3")
        }
    }
}

// MARK: - Page number

/// The page-number submenu. Its label is what the page is called — "Page 7 of 180" in a project without printed numbering, the printed number once there is one ("Page vii"), "Import Page 7 of 180" for a page the numbering leaves out.
///
/// Inside: the page's place in the import (when the label shows something else), the quick edits — start counting here in digits or Roman numerals, say what is printed on this page, mark the page as having no number (the last two alone where numbers are detected) — and the way into the full Page Numbering sheet.
struct PageNumberMenu: View {
    let page: Page
    let document: Document
    /// Asks for the number printed on this page (an alert with a text field, owned by the host).
    let onSetPrintedNumber: () -> Void
    /// Opens the Page Numbering sheet. The item is left out where the host's menu already has Page Numbering… elsewhere (the iOS overflow menu's Project section).
    var onOpenNumbering: (() -> Void)?

    var body: some View {
        let label = page.displayLabel
        let isNumbered = document.hasPrintedNumbering

        Menu {
            if isNumbered {
                Section {
                    Text(label.importOrder)
                }
            }

            Section {
                // Counting on from a page is what ranges do. Where numbers are detected, each page has its own.
                if !document.usesDetectedPageNumbers {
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
                    // The sheet works on the project's pages as they are; an import is still putting them in.
                    .disabled(page.isInImportingProject)
                }
            }
        } label: {
            Text(label.full)
        }
    }
}

extension View {
    /// "What is printed on this page?" — digits ("41") continue in digits from here, a Roman numeral ("xii") in Roman numerals. For getting the count back on track when a scan skipped a page. Anything else can't be counted on from, and a second alert says so.
    func printedPageNumberEditor(_ requests: PageMenuRequests) -> some View {
        modifier(PrintedPageNumberEditor(requests: requests))
    }
}

private struct PrintedPageNumberEditor: ViewModifier {
    @Bindable var requests: PageMenuRequests

    func body(content: Content) -> some View {
        content.alert(
            "Printed Page Number",
            isPresented: Binding(get: { requests.printedNumberPage != nil }, set: { if !$0 { requests.printedNumberPage = nil } }),
            presenting: requests.printedNumberPage
        ) { page in
            TextField("Number", text: $requests.printedNumberDraft)
            Button("Set") {
                if let document = page.document {
                    requests.isRefusedNumberDetected = document.usesDetectedPageNumbers
                    requests.isPrintedNumberRefused = !PageNumbering.setPrintedLabel(requests.printedNumberDraft, for: page, in: document)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { page in
            // By its place in the import, whatever it is called now: that may be the very number that is wrong.
            if page.document?.usesDetectedPageNumbers == true {
                Text("Enter the number printed on page \(PageDisplayLabel.numeral(page.pageNumber)) of the import. Numbers found on other pages don’t change.", comment: "Message of the Printed Page Number alert in a project whose page numbers were detected; the placeholder is the page's place in the import")
            } else {
                Text("Enter the number printed on page \(PageDisplayLabel.numeral(page.pageNumber)) of the import. The pages after it count on from there. Use Roman numerals (xii) for front matter.", comment: "Message of the Printed Page Number alert; the placeholder is the page's place in the import")
            }
        }
        .alert("Page Number Not Set", isPresented: $requests.isPrintedNumberRefused) {
            Button("OK") {}
        } message: {
            if requests.isRefusedNumberDetected {
                Text("Enter a page number, such as 41, xii, or A-3.")
            } else {
                Text("Enter a number (41) or a Roman numeral (xii). MultiScan can’t count on from other forms, such as A-3 or 12a.")
            }
        }
    }
}

// MARK: - Review

/// Marks the page on screen — or the selected pages — reviewed / not reviewed.
struct PageReviewStatusButton: View {
    let navigationState: NavigationState

    var body: some View {
        let pages = navigationState.actionPages
        let isDone = !pages.isEmpty && pages.allSatisfy(\.isDone)
        Button {
            navigationState.toggleReviewed(pages)
        } label: {
            Label(
                isDone ? "Mark as Not Reviewed" : "Mark as Reviewed",
                systemImage: isDone ? "checkmark.circle.fill" : "checkmark.circle"
            )
        }
        // No page is on screen while Import Status is.
        .disabled(pages.isEmpty)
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

/// "Mark Chapter Start" / "Edit Chapter Title" + "Remove Chapter Mark". `onEdit` starts the typing of the title in the page list (`NavigationState.beginTitlingChapter`) — there is no alert, hence no ellipsis.
struct ChapterMenuItems: View {
    let page: Page?
    let onEdit: () -> Void

    var body: some View {
        ChapterTitleButton(page: page, onEdit: onEdit)
        RemoveChapterMarkButton(page: page)
    }
}

/// "Mark Chapter Start", or "Edit Chapter Title" on a page that starts a chapter. On its own it is the review toolbar's chapter item. Both act at once — the chapter is marked as "Chapter N" and its title becomes a text field in the page list — so neither title ends in an ellipsis.
struct ChapterTitleButton: View {
    let page: Page?
    let onEdit: () -> Void

    var body: some View {
        Button(action: onEdit) {
            if page?.sectionTitle != nil {
                Label("Edit Chapter Title", systemImage: "bookmark")
            } else {
                Label("Mark Chapter Start", systemImage: "bookmark")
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
                page.refetch()
                page.chapterMark = nil
                page.document?.lastModified = Date()
            } label: {
                Label("Remove Chapter Mark", systemImage: "bookmark.slash")
            }
        }
    }
}

// MARK: - Delete

extension View {
    /// The one "Delete Page N?" / "Delete N Pages?" confirmation, shared by the page menus, the selection's menu, and the Edit ▸ Delete Page… command.
    ///
    /// Deleting can be undone (`NavigationState.deletePages`) — but only until the project is closed, and a scan is the one thing in a project that can't be made again. So it still asks.
    func deletePagesConfirmation(isPresented: Binding<Bool>, pages: [Page], onDelete: @escaping () -> Void) -> some View {
        confirmationDialog(
            pages.count == 1
                // By the name it has in the lists. In a project with printed numbering, its place in the import is some other page's name.
                ? Text("Delete \(pages[0].displayLabel.short)?", comment: "Confirmation title; the placeholder is what the page is called, e.g. “Page 12”")
                : Text("Delete \(pages.count) Pages?", comment: "Confirmation title; the count is two or more"),
            isPresented: isPresented,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive, action: onDelete)
            Button("Cancel", role: .cancel) {}
        } message: {
            if pages.count == 1 {
                Text("This page will be deleted from your project.")
            } else {
                Text("These pages will be deleted from your project.")
            }
        }
    }
}

// MARK: - Page Context Menu

/// What a page menu has asked for that needs a dialog or a sheet. One per list (`pageMenuDialogs`), written by the menu items of whichever page was right-clicked — so the dialogs exist once, not once per thumbnail.
@Observable
final class PageMenuRequests {
    /// The pages whose deletion is being confirmed (none: no confirmation is up).
    var pagesToDelete: [Page] = []

    /// The page whose printed number is being entered, and the text field's contents.
    var printedNumberPage: Page?
    var printedNumberDraft = ""

    /// What was entered can't be counted on from, and the alert that says so is up. Here and not inside the modifier that shows it, because on iPhone `ReviewView` has to keep its text sheet out of the way for this alert too (`isShowingDialog`). When it didn't, the sheet and the alert were asked for at once and neither came up (a small copy of these views in the simulator, iOS 27).
    var isPrintedNumberRefused = false
    /// …in a project whose numbers are detected, where more can be entered.
    var isRefusedNumberDetected = false

    /// Text on its way to the share sheet.
    var shareItem: ExportShareItem?

    func setPrintedNumber(of page: Page) {
        printedNumberDraft = page.printedPageLabel ?? ""
        printedNumberPage = page
    }

    /// Shares one page's text. The payload is built here, when the user asks — never while a menu is merely being attached to a cell.
    func share(_ page: Page, in document: Document) {
        guard page.existsInStore else { return }
        let text = TextExporter.exportableText(for: page)
        shareItem = ExportShareItem(RichText(text, suggestedName: "\(document.name) — \(page.displayLabel.short)"))
    }
}

/// The contents of the per-page context menu. A view of its own so that its body — which resolves the page's label and looks through the project's pages — runs when the menu opens, not for every thumbnail that scrolls past.
///
/// Opened on one of several selected pages it is the selection's menu instead (`PageSelectionMenuItems`).
struct PageContextMenuItems: View {
    let page: Page
    let document: Document
    let navigationState: NavigationState
    let actions: PageActions
    let requests: PageMenuRequests

    var body: some View {
        let selected = navigationState.selectedPages
        if selected.count > 1, selected.contains(where: { $0 === page }) {
            #if os(macOS)
            // Here, because only this menu knows which of the pages it was opened on.
            Section {
                PageSelectionStepButton(step: .remove, page: page, navigationState: navigationState)
            }
            #endif
            PageSelectionMenuItems(pages: selected, document: document, navigationState: navigationState, actions: actions, requests: requests)
        } else {
            pageItems
        }
    }

    @ViewBuilder
    private var pageItems: some View {
        let isLocked = navigationState.isStructureLocked
        let hasPageBefore = document.unwrappedPages.contains { $0.pageNumber == page.pageNumber - 1 }
        let hasPageAfter = document.unwrappedPages.contains { $0.pageNumber == page.pageNumber + 1 }

        Section {
            PageNumberMenu(
                page: page,
                document: document,
                onSetPrintedNumber: { requests.setPrintedNumber(of: page) },
                onOpenNumbering: { actions.perform(.openPageNumbering) }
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

            #if os(iOS)
            // Into Select mode, starting with this page — the way Files and Mail offer it on a long press.
            if !navigationState.selection.isSelecting {
                Button {
                    withAnimation { navigationState.selection.begin(with: page.persistentModelID) }
                } label: {
                    Label("Select", systemImage: "checkmark.circle")
                }
            }
            #else
            // The Mac has no such mode. This is a ⌘-click for whoever can't make one.
            if let step = PageSelectionStep(isSelected: false, isOnScreen: page === navigationState.currentPage) {
                PageSelectionStepButton(step: step, page: page, navigationState: navigationState)
            }
            #endif
        }

        Section {
            // Typed in the list this menu belongs to: the chapter's header turns into a text field.
            ChapterMenuItems(page: page) { navigationState.beginTitlingChapter(at: page) }
        }

        Section {
            PageScanMenu(pages: [page], actions: actions)
            PageAdjustMenu(pages: [page], navigationState: navigationState)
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
        Section {
            insertMenu("Insert Pages Before", at: PageInsertion(.before, page))
            insertMenu("Insert Pages After", at: PageInsertion(.after, page))
        }
        #endif

        Section {
            Button(role: .destructive) {
                requests.pagesToDelete = [page]
            } label: {
                Label("Delete Page…", systemImage: "trash")
            }
            .disabled(document.totalPages <= 1 || isLocked)
        }
    }

    #if os(iOS)
    private func insertMenu(_ title: LocalizedStringKey, at insertion: PageInsertion) -> some View {
        Menu {
            Button("From Photos…", systemImage: "photo.on.rectangle") {
                actions.perform(.insertFromPhotos(insertion))
            }
            Button("From Files…", systemImage: "folder") {
                actions.perform(.insertFromFiles(insertion))
            }
        } label: {
            Label(title, systemImage: "doc.badge.plus")
        }
    }
    #endif
}

/// What can be done with the selected pages together: the context menu of a selected page (the Mac, and iOS in Select mode) and the menu of the selection bar (`PageSelectionBar`, where one selected page is a selection too).
///
/// Top to bottom: export only these pages, the review mark, the **Scan** submenu (rejoin, read again, Apple Vision's text), the **Adjust** submenu, move up/down, delete. What is about one page — its printed number, a chapter starting on it, separating it, inserting pages beside it — isn't here.
struct PageSelectionMenuItems: View {
    /// The selected pages, in page order.
    let pages: [Page]
    let document: Document
    let navigationState: NavigationState
    let actions: PageActions
    let requests: PageMenuRequests
    /// Says how many pages the menu is about, as the first section's title. The selection bar leaves it out: it shows the count itself.
    var showsCount = true

    var body: some View {
        let isLocked = navigationState.isStructureLocked
        let allReviewed = !pages.isEmpty && pages.allSatisfy(\.isDone)

        Section {
            Button { actions.perform(.exportPages(pages)) } label: {
                Label(pages.count == 1 ? "Export Selected Page…" : "Export Selected Pages…", systemImage: "square.and.arrow.up")
            }
            // Pages that haven't been read have no text to export.
            .disabled(pages.allSatisfy { $0.recognitionState == .pending })

            Button { navigationState.toggleReviewed(pages) } label: {
                Label(
                    allReviewed ? "Mark as Not Reviewed" : "Mark as Reviewed",
                    systemImage: allReviewed ? "checkmark.circle.fill" : "checkmark.circle"
                )
            }
        } header: {
            if showsCount {
                Text("\(pages.count) Pages Selected", comment: "Title of the menu for several selected pages; the count is two or more")
            }
        }

        Section {
            PageScanMenu(pages: pages, actions: actions)
            PageAdjustMenu(pages: pages, navigationState: navigationState)
        }

        // Reordering (undoable, through NavigationState): each selected page moves one place.
        Section {
            Button { navigationState.movePages(pages, by: -1) } label: {
                Label(pages.count == 1 ? "Move Page Up" : "Move Pages Up", systemImage: "arrow.up")
            }
            .disabled(!navigationState.canMovePages(pages, by: -1))

            Button { navigationState.movePages(pages, by: 1) } label: {
                Label(pages.count == 1 ? "Move Page Down" : "Move Pages Down", systemImage: "arrow.down")
            }
            .disabled(!navigationState.canMovePages(pages, by: 1))
        }

        Section {
            Button(role: .destructive) {
                requests.pagesToDelete = pages
            } label: {
                if pages.count == 1 {
                    Label("Delete Page…", systemImage: "trash")
                } else {
                    Label("Delete \(pages.count) Pages…", systemImage: "trash")
                }
            }
            // A project keeps at least one page.
            .disabled(pages.count >= document.unwrappedPages.count || isLocked)
        }
    }
}

/// Everything the page menus of one list can lead to, declared once: the delete confirmation, the printed-number alert, and the share sheet. (A chapter's title is typed in the list itself.)
private struct PageMenuDialogs: ViewModifier {
    @Bindable var requests: PageMenuRequests
    let navigationState: NavigationState

    @Environment(\.modelContext) private var modelContext

    func body(content: Content) -> some View {
        // Captured for the button's action: the request is cleared as the dialog goes away, and which happens first isn't promised.
        let pagesToDelete = requests.pagesToDelete

        content
            .deletePagesConfirmation(
                isPresented: Binding(get: { !requests.pagesToDelete.isEmpty }, set: { if !$0 { requests.pagesToDelete = [] } }),
                pages: pagesToDelete
            ) {
                guard !pagesToDelete.isEmpty else { return }
                // ⚠️ The request is over before the pages go — not when the dialog's binding is set afterwards. With the deletion's animated update still waiting, SwiftUI re-read this body *while* the binding was clearing the request (an `@Observable` tells its observers before the value changes), saw the page still asked for, and never looked again: the dialog came back, for a page that was gone (measured on macOS 27, deleting a page ahead of the one on screen; found by tracing the real app, as a small copy of these views doesn't show it).
                requests.pagesToDelete = []
                withAnimation {
                    navigationState.deletePages(pagesToDelete, modelContext: modelContext)
                    // Select mode has done what it was entered for (as in Photos).
                    if navigationState.selection.isSelecting, navigationState.selection.isEmpty {
                        navigationState.selection.end()
                    }
                }
            }
            .printedPageNumberEditor(requests)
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
    let actions = PageActions()

    return Form {
        ForEach([plain.sortedPages[0]] + numberedPages) { page in
            if let document = page.document {
                Section("\(document.name) — project page \(page.pageNumber)") {
                    PageNumberMenu(page: page, document: document, onSetPrintedNumber: {}, onOpenNumbering: {})
                    PageScanMenu(pages: [page], actions: actions)
                    PageAdjustMenu(pages: [page], navigationState: navigationState)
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

// The menu for several selected pages: two separated halves (one read by a model) and an ordinary page.
#Preview("Selection menu") {
    let container = previewContainer()
    let document = Document(name: "Selection", totalPages: 4)
    container.mainContext.insert(document)
    let pages = (1...4).map {
        Page(pageNumber: $0, text: "Sample text for page \($0).", imageData: nil, originalFileName: "IMG_\(7300 + $0).HEIC")
    }
    for page in pages { page.document = document }
    document.pages = pages
    try? container.mainContext.save()
    pages[1].ocrEngine = "appleintelligence"
    pages[2].isDone = true

    let navigationState = NavigationState()
    navigationState.setupNavigation(for: document)
    navigationState.selectPages(pages.prefix(3).map(\.persistentModelID))
    let actions = PageActions()

    return Menu("Three pages selected") {
        PageSelectionMenuItems(pages: navigationState.selectedPages, document: document, navigationState: navigationState, actions: actions, requests: PageMenuRequests())
    }
    .padding(40)
    .frame(width: 320, height: 200)
    .modelContainer(container)
}
