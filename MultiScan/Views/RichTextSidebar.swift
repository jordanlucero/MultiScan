//
//  RichTextSidebar.swift
//  MultiScan
//
//  The page text panel: a TextKit 2 editor (PageTextEditor) for the current page's `PageTextController`, with the page header, formatting toolbar (macOS), Statistics pane, and Smart Cleanup pane. `ReviewView` owns the controller and the Smart Cleanup model; this view only displays them, so it can be the split view's inspector or the iPhone's bottom sheet interchangeably.
//
//  ## What the middle of the panel shows
//  | The current page… | Middle of the panel | Header | Formatting toolbar (macOS) |
//  |---|---|---|---|
//  | has been read | the editor | page label + copy | yes |
//  | is waiting to be read (`.pending`), or is a scan that is about to be separated (`ImportActivity.holds`) | spinner + "Processing…" / "In queue" (`PageTextStatusView`) | page label | no |
//  | has no text (`.empty`) | "No Text", why, and Add… (`EmptyPageTextView`) | page label | no |
//  | — none: Import Status is showing | "Choose a page" | none | no |
//
//  The Statistics and Smart Cleanup panes stay at the bottom in the first three cases when the user has them on. Add… only flips the page to "has been read", which swaps the editor in; a page the user later empties by hand stays an (empty) editor.
//

import SwiftUI
import SwiftData
import Combine
import CoreData
import UniformTypeIdentifiers

struct RichTextSidebar: View {
    let document: Document
    let navigationState: NavigationState

    /// Holds the current page's editing controller (none when no page is selected).
    let editing: PageTextEditing

    /// Smart Cleanup analysis for this project.
    let cleanup: SmartCleanupModel

    /// Hides the Statistics and Smart Cleanup panes. Used by the compact (iPhone) layout, where this view is a bottom sheet and those features live in the toolbar's overflow menu.
    var hideBottomPanels = false

    /// The import running in this project, if one is — tells a waiting page whether it is being read, queued, or left over.
    var activity: ImportActivity?

    let onApplyCleanup: (SmartCleanupOption) -> Void

    /// Reads a page that is waiting with nothing working on it (an interrupted import, or another device's).
    var onRecognize: ((Page) -> Void)?

    @AppStorage(DefaultsKey.showStatisticsPane) private var showStatisticsPane = false
    @AppStorage(DefaultsKey.showSmartCleanup) private var showSmartCleanup = false

    /// Controls visibility of the find UI (find bar on macOS, find navigator on iOS)
    @State private var isFindNavigatorPresented = false

    /// Accessibility focus state for VoiceOver navigation
    @AccessibilityFocusState private var isHeaderFocused: Bool

    private var currentPage: Page? {
        navigationState.currentPage
    }

    private var textController: PageTextController? {
        editing.controller
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let page = currentPage {
                let isTaken = activity?.holds(page.persistentModelID) == true
                let state = isTaken ? .pending : page.recognitionState
                // The editor (and with it the formatting toolbar and copying) is for pages that have been read.
                let showsEditor = state == .recognized && textController != nil

                // Header with page info and formatting "toolbar"
                VStack(alignment: .leading, spacing: 6) {
                    PageTextHeader(
                        page: page,
                        navigationState: navigationState,
                        activity: activity,
                        canCopy: showsEditor,
                        isHeaderFocused: $isHeaderFocused,
                        onCopy: { copyCurrentPageText(page) }
                    )

                    // Formatting "toolbar" (macOS only — on iOS/iPadOS the system provides formatting controls in UITextView's edit menu / keyboard)
                    #if os(macOS)
                    if showsEditor, let textController {
                        TextFormattingToolbar(controller: textController)
                            .padding(.top, 4)
                    }
                    #endif
                }
                .padding(.horizontal)
                .padding(.top, headerTopPadding)
                .padding(.bottom, 8)

                Divider()

                // Content area
                switch state {
                case .pending:
                    PageTextStatusView(page: page, activity: activity, onRecognize: onRecognize.map { recognize in { recognize(page) } })
                case .empty:
                    EmptyPageTextView(page: page, onRecognize: onRecognize.map { recognize in { recognize(page) } }, isImporting: activity != nil) {
                        // The page keeps an (empty) editor from here on, whatever the user does with it.
                        page.refetch()
                        page.recognitionState = .recognized
                    }
                case .recognized:
                    if let textController {
                        editor(for: textController)
                            .background { OutsideChangeFollower(controller: textController) }
                    } else {
                        Color.clear
                    }
                }

                // Statistics pane
                if !hideBottomPanels, showStatisticsPane {
                    Divider()

                    TextStatisticsPane(controller: showsEditor ? textController : nil)
                }

                // Smart Cleanup pane
                if !hideBottomPanels, showSmartCleanup {
                    Divider()

                    SmartCleanupPane(
                        cleanup: cleanup,
                        textController: showsEditor ? textController : nil,
                        onApply: onApplyCleanup
                    )
                }
            } else {
                // No page on screen — the Import Status view is showing, or the project has no pages yet. No header: there is no page to name.
                Text("Choose a page", comment: "Text panel placeholder when no page is selected")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // Focus-scoped (not scene-scoped) so the Format menu and Find… act on the editor only while this panel has focus.
        .focusedValue(\.pageTextController, currentPage?.recognitionState == .recognized ? textController : nil)
        .focusedValue(\.showFindNavigator, $isFindNavigatorPresented)
        .onChange(of: isFindNavigatorPresented) { _, presented in
            // The Find menu command flips this binding; forward it to the text view.
            if presented {
                textController?.presentFindNavigator()
                isFindNavigatorPresented = false
            }
        }
        .onAppear {
            // Set VoiceOver focus to the header when view appears
            Task {
                try? await Task.sleep(for: .milliseconds(500))
                isHeaderFocused = true
            }
        }
    }

    private func editor(for controller: PageTextController) -> PageTextEditor {
        #if os(macOS)
        PageTextEditor(controller: controller, actions: editorActions, textScale: PageTextZoom.shared.scale)
        #else
        PageTextEditor(controller: controller, actions: editorActions)
        #endif
    }

    /// What VoiceOver can do in the editor besides editing. ⚠️ The text view keeps these (see `PageTextEditorActions`): they get the binding and, weakly, the navigation, not this view.
    private var editorActions: PageTextEditorActions {
        let headerFocus = $isHeaderFocused
        return PageTextEditorActions(
            exit: { headerFocus.wrappedValue = true },
            nextPage: { [weak navigationState] in Self.turnPage(in: navigationState, isForwards: true) },
            previousPage: { [weak navigationState] in Self.turnPage(in: navigationState, isForwards: false) }
        )
    }

    /// Turns the page, or says that there is none to turn to. The menu commands are disabled then; an action that did nothing would be silent.
    private static func turnPage(in navigationState: NavigationState?, isForwards: Bool) {
        guard let navigationState else { return }
        guard isForwards ? navigationState.hasNext : navigationState.hasPrevious else {
            // Going back in shuffled order follows the pages that were visited, whatever the filter says.
            let isFiltered = navigationState.navigationSettings.usesFilteredNavigation && navigationState.isFilterActive && (isForwards || !navigationState.isRandomized)
            let message = if !isFiltered {
                String(localized: "No more pages", comment: "VoiceOver announcement: Go to next page or Go to previous page was chosen in the text editor on the last or first page")
            } else if isForwards {
                String(localized: "No more matching pages ahead")
            } else {
                String(localized: "No more matching pages behind")
            }
            AccessibilityNotification.Announcement(message).post()
            return
        }
        if isForwards { navigationState.nextPage() } else { navigationState.previousPage() }
    }

    /// Copies the current page's text (RTFD/RTF + plain text) to the pasteboard.
    /// Uses the live editor content so unsaved edits are included. Capture references are swapped for real images first so a paste into Notes/Pages shows the illustration.
    private func copyCurrentPageText(_ page: Page) {
        let resolved = TextExporter.exportableText(for: page, liveText: textController?.attributedTextForExport)
        RichText(resolved, suggestedName: "\(document.name) — \(navigationState.displayLabel(of: page).short)").copyToPasteboard()
    }

    /// Padding above the header. The compact layout presents this view as a sheet, so extra clearance is needed for the drag indicator.
    private var headerTopPadding: CGFloat {
        hideBottomPanels ? 30 : 12
    }
}

/// Has the editor show what was written to its page elsewhere, as soon as it arrives. A view of its own: both signals also come after each of the editor's saves, which is no reason to run the panel's body again.
///
/// Another window writes to the same page object, which says so. What iCloud brings in from another device goes into the store only, and the page object isn't told; the store's notification is the sign of that (it is Core Data's; SwiftData has none).
///
/// It looks once when it appears, too. The controller stays while the panel is hidden or the iPhone's text sheet is away, and nobody follows for it then.
private struct OutsideChangeFollower: View {
    let controller: PageTextController

    /// An import saves many times a second.
    private static let storeChanges = NotificationCenter.default.publisher(for: .NSPersistentStoreRemoteChange)
        .throttle(for: .milliseconds(500), scheduler: DispatchQueue.main, latest: true)

    var body: some View {
        Color.clear
            .onChange(of: controller.page.isLive ? controller.page.lastModified : nil, initial: true) {
                controller.takeOverOutsideChanges()
            }
            .onReceive(Self.storeChanges) { _ in
                controller.takeOverOutsideChanges()
            }
    }
}

// MARK: - Page Header

/// The page's name at the top of the panel — "Page 2 of 10", or its printed number ("Page vii") — which copies the page's text when clicked. While an import is still looking for the page's number, a spinner stands in its place, as in the page list.
/// Owns the hover / focus / copy-confirmation state, and looks up the name. Keeping both out of RichTextSidebar means that pointing at the header, or an import that goes on to the next page, doesn't re-run the editor.
struct PageTextHeader: View {
    let page: Page
    let navigationState: NavigationState
    var activity: ImportActivity?
    /// Whether there is text to copy. A page that is waiting to be read, or was found empty, shows its name only.
    var canCopy = true
    @AccessibilityFocusState.Binding var isHeaderFocused: Bool
    let onCopy: () -> Void

    @State private var isHovered = false
    @State private var showCopyConfirmation = false
    @FocusState private var isFocused: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// Whether the share button should be visible (hovered or focused)
    private var isShareButtonVisible: Bool {
        isHovered || isFocused
    }

    var body: some View {
        let label = navigationState.displayLabel(of: page)
        let name = ImportActivity.name(of: page, otherwise: label, in: activity)
        // Said in full, also where the number isn't known yet.
        let title = name?.full ?? label.importOrder
        if canCopy {
            Button {
                onCopy()
                showCopyConfirmation = true
                AccessibilityNotification.Announcement(String(localized: "Copied", comment: "VoiceOver announcement after the page's text was copied")).post()
                Task {
                    try? await Task.sleep(for: .seconds(3))
                    showCopyConfirmation = false
                }
            } label: {
                HStack(spacing: 6) {
                    titleText(name)

                    Image(systemName: showCopyConfirmation ? "checkmark" : "doc.on.doc")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .contentTransition(.symbolEffect(.replace))
                        .opacity(showCopyConfirmation || isShareButtonVisible ? 1 : 0)
                        .animation(.easeInOut(duration: 0.15), value: isShareButtonVisible)
                }
            }
            .buttonStyle(.plain)
            .focusable()
            .focused($isFocused)
            .onHover { hovering in
                isHovered = hovering
            }
            .accessibilityAddTraits(.isHeader)
            .accessibilityLabel(title)
            .accessibilityFocused($isHeaderFocused)
            // VoiceOver's hint, too.
            .help("Copy the Current Page’s Text")
        } else {
            titleText(name)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(title)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($isHeaderFocused)
        }
    }

    private func titleText(_ name: PageDisplayLabel?) -> some View {
        HStack(spacing: 6) {
            if let name {
                Text(name.full)
            } else {
                Text("Page")
                ProgressView()
                    .controlSize(.small)
            }
        }
        .font(.headline)
        .foregroundStyle(.secondary)
        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
    }
}

// MARK: - Formatting Toolbar

#if os(macOS)
struct TextFormattingToolbar: View {
    let controller: PageTextController

    var body: some View {
        HStack(spacing: 12) {
            Group {
                Button(action: { controller.toggleBold() }) {
                    Image(systemName: "bold")
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Bold")
                .help("Bold (⌘B)")

                Button(action: { controller.toggleItalic() }) {
                    Image(systemName: "italic")
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Italic")
                .help("Italic (⌘I)")

                Button(action: { controller.toggleUnderline() }) {
                    Image(systemName: "underline")
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Underline")
                .help("Underline (⌘U)")

                Button(action: { controller.toggleStrikethrough() }) {
                    Image(systemName: "strikethrough")
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Strikethrough")
                .help("Strikethrough (⌘⇧X)")
            }

            Spacer()

            Button(action: { controller.removeLineBreaks() }) {
                Image(systemName: "line.3.horizontal")
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Remove Line Breaks")
            .help("Replace line breaks with spaces")
        }
    }
}
#endif

// MARK: - Statistics Pane

/// `wordCount`/`charCount` update on every keystroke. Reading them here instead
/// of in RichTextSidebar's body keeps typing from re-running PageTextEditor's
/// representable update on each character.
struct TextStatisticsPane: View {
    /// `nil` for a page without an editor (waiting to be read, or found empty): the pane stays, at zero.
    let controller: PageTextController?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Statistics")
                .font(.caption)
                .fontWeight(.semibold)

            HStack {
                Label("\(controller?.wordCount ?? 0) words", systemImage: "textformat")
                    .font(.caption)
                Spacer()
                Label("\(controller?.charCount ?? 0) characters", systemImage: "character")
                    .font(.caption)
            }
            .foregroundStyle(.secondary)
        }
        .padding()
    }
}

// MARK: - Smart Cleanup Pane

/// Reads the analysis state, so a cleanup pass finishing doesn't re-run the editor.
struct SmartCleanupPane: View {
    let cleanup: SmartCleanupModel
    let textController: PageTextController?
    let onApply: (SmartCleanupOption) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Smart Cleanup")
                .font(.caption)
                .fontWeight(.semibold)

            #if os(iOS)
            // On iOS the header has no formatting toolbar, so Remove Line Breaks lives here
            if let textController {
                Button(action: { textController.removeLineBreaks() }) {
                    Label("Remove Line Breaks", systemImage: "line.3.horizontal")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
            }
            #endif

            let isAnalyzing = cleanup.isAnalyzing
            let options = cleanup.options

            Menu {
                if !isAnalyzing {
                    ForEach(options) { option in
                        Button(option.label) {
                            onApply(option)
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    if isAnalyzing {
                        ProgressView()
                            .controlSize(.small)
                        Text("Checking\u{2026}")
                            .font(.caption)
                    } else if options.isEmpty {
                        Text("No suggestions")
                            .font(.caption)
                    } else {
                        Text("\(options.count) suggestions")
                            .font(.caption)
                    }
                }
            }
            .disabled(isAnalyzing || options.isEmpty)
            .menuStyle(.borderlessButton)
            .accessibilityLabel("Smart Cleanup suggestions")
            // The label takes the place of what is shown, which is where this is said.
            .accessibilityValue(isAnalyzing ? Text("Checking\u{2026}") : options.isEmpty ? Text("No suggestions") : Text("\(options.count) suggestions"))
        }
        .padding()
    }
}

// MARK: - Previews

#Preview("RichTextSidebar (English)") {
    @Previewable @State var document = Document(name: "Sample Document", totalPages: 1)
    @Previewable @State var navigationState = NavigationState()
    @Previewable @State var editing = PageTextEditing()

    RichTextSidebar(
        document: document,
        navigationState: navigationState,
        editing: editing,
        cleanup: SmartCleanupModel(document: document),
        onApplyCleanup: { _ in }
    )
    .frame(width: 300, height: 500)
    .environment(\.locale, Locale(identifier: "en"))
    .onAppear {
        let page = Page(
            pageNumber: 1,
            text: "Here's to the crazy ones. The misfits. The rebels. The troublemakers. The round pegs in the square holes. The ones who see things differently.",
            imageData: nil,
            originalFileName: "page1.jpg"
        )
        document.pages = [page]
        navigationState.setupNavigation(for: document)
        editing.controller = PageTextController(page: page)
    }
}

#Preview("RichTextSidebar (es-419)") {
    @Previewable @State var document = Document(name: "Documento de Ejemplo", totalPages: 1)
    @Previewable @State var navigationState = NavigationState()
    @Previewable @State var editing = PageTextEditing()

    RichTextSidebar(
        document: document,
        navigationState: navigationState,
        editing: editing,
        cleanup: SmartCleanupModel(document: document),
        onApplyCleanup: { _ in }
    )
    .frame(width: 300, height: 500)
    .environment(\.locale, Locale(identifier: "es-419"))
    .onAppear {
        let page = Page(
            pageNumber: 1,
            text: "Este es un texto de ejemplo para vista previa.",
            imageData: nil,
            originalFileName: "pagina1.jpg"
        )
        document.pages = [page]
        navigationState.setupNavigation(for: document)
        editing.controller = PageTextController(page: page)
    }
}

/// The states of the panel that have no editor: a page being read, one waiting in the queue, one found empty, and no page at all (Import Status showing).
#Preview("Without an editor") {
    let container = previewContainer()
    let document = Document(name: "Sample Document", totalPages: 3)
    container.mainContext.insert(document)
    let reading = Page(pending: 1, imageData: nil, originalFileName: "page1.jpg")
    let queued = Page(pending: 2, imageData: nil, originalFileName: "page2.jpg")
    let empty = Page(pageNumber: 3, text: "", imageData: nil, originalFileName: "page3.jpg")
    empty.recognitionState = .empty
    let pages = [reading, queued, empty]
    for page in pages { page.document = document }
    document.pages = pages
    try? container.mainContext.save()

    let activity = ImportActivity(
        documentID: document.persistentModelID,
        isNewProject: true,
        phase: .reading,
        queuedPageIDs: [reading.persistentModelID, queued.persistentModelID],
        currentPageID: reading.persistentModelID,
        totalCount: 3
    )
    activity.seenPageNumbers = [:]

    // One panel per state: pages 1–3, then the Import Status selection.
    return HStack(spacing: 0) {
        ForEach(0..<4, id: \.self) { index in
            let navigationState = NavigationState()
            let _ = navigationState.setupNavigation(for: document)
            let _ = index < 3 ? navigationState.goToPage(pageNumber: index + 1) : navigationState.showImportStatus()

            RichTextSidebar(
                document: document,
                navigationState: navigationState,
                editing: PageTextEditing(index == 2 ? PageTextController(page: empty) : nil),
                cleanup: SmartCleanupModel(document: document),
                activity: activity,
                onApplyCleanup: { _ in }
            )
            .frame(width: 260)
            Divider()
        }
    }
    .frame(height: 420)
    .modelContainer(container)
}

