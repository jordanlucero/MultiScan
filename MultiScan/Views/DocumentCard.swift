//
//  DocumentCard.swift
//  MultiScan
//
//  A project on the Home screen: thumbnail, emoji, name (renamed in place), dates and review progress, and the project menu.
//
//  While the project is being imported (`activity` is set) the thumbnail area shows the import instead: a fill that rises with the share of pages read, under the spinner and the percentage. The project can be **opened** in that state — its finished pages are there to review — and renamed, and it can be deleted (which is how an import is stopped); exporting and optimizing wait for the import.
//
//  While the name is being edited, the on-device model's suggestions for it appear beside the field, one after another (`DocumentCardName`, `RenameSuggestions.swift`); choosing one renames the project.
//
//  **Selecting.** Home hands every card the selection (`HomeSelectionContext`, see `ProjectSelection.swift`): on the Mac a click selects the card — ⌘ and ⇧ build a selection, a double-click still opens; from the keyboard the arrow keys go from card to card (`ProjectGridFocus`), Space selects and Return opens — and on iOS a tap selects while Select mode is on. A selected card is tinted and its thumbnail outlined; in Select mode every card carries a selection circle. The context menu of a card that is part of a selection is the selection's menu.
//
//  **For VoiceOver** a card is one element: the name and the figures as its label, what is happening to the project as its value, the menu's commands as its actions. While the name is being edited it is a group instead, because a text field merged into one element can't be moved to or read.
//
//  The card is split into small views on purpose: each owns the state that changes it (hover, the rename field, import progress, the iCloud spinner), so a progress tick or a keystroke re-evaluates one small body rather than the card.
//

import SwiftUI
import SwiftData
import AppIntents

struct DocumentCard: View {
    @Bindable var document: Document
    /// The import running in this project, if one is.
    let activity: ImportActivity?
    let onOpen: () -> Void
    /// Called once the user has confirmed; the card owns the confirmation so it anchors to the card.
    let onDelete: () -> Void
    /// Called once the user has confirmed, like `onDelete`.
    let onOptimize: () -> Void
    /// Home's selection, where the card can be selected; `nil` where it stands alone (previews).
    var home: HomeSelectionContext? = nil
    /// Which card has the keyboard and which is to have it, for the arrow keys; `nil` where the card stands alone.
    var gridFocus: ProjectGridFocus? = nil
    /// One of the selected projects.
    var isSelected = false
    /// Select mode (iOS): the card carries a selection circle and a tap selects it.
    var isSelecting = false

    // Inline rename state. `editedName` lives in DocumentCardName
    @State private var isEditingName = false
    @FocusState private var isNameFieldFocused: Bool

    // Emoji picker state. `emojiInput` lives in DocumentCardEmojiButton.
    @FocusState private var isEmojiFieldFocused: Bool
    @FocusState private var isMenuButtonFocused: Bool

    // Hover state for menu button visibility
    @State private var isHovered = false

    // Keyboard focus state
    @FocusState private var isCardFocused: Bool
    /// The card got the keyboard from a click or a tap and no key has been pressed on it since (see `focusEffectDisabled` in `body`).
    @State private var focusCameFromClick = false

    // Export panel state
    @State private var showingExportPanel = false

    #if os(iOS)
    /// Home's record of the rename in progress (see `HomeRenameTracker`). Optional because the card is also shown where nobody provides one (previews); without it a tap simply opens, as before.
    @Environment(HomeRenameTracker.self) private var renameTracker: HomeRenameTracker?
    #endif

    // Delete confirmation state
    @State private var showingDeleteConfirmation = false
    @State private var showingOptimizeConfirmation = false

    /// The ellipsis menu shows while the card is hovered or keyboard-focused (or the menu itself has focus).
    private var menuButtonVisible: Bool {
        isHovered || isCardFocused || isMenuButtonFocused
    }

    /// Pages are still being read. Exporting and optimizing wait; opening, renaming, and deleting (which stops the import) don't.
    private var isProcessing: Bool {
        activity != nil
    }

    var body: some View {
        // Encompassing container
        VStack(spacing: 12) {
            DocumentCardThumbnail(document: document, activity: activity, isSelected: isSelected, showsSelectionMark: isSelecting)

            HStack(alignment: .top, spacing: 8) {
                DocumentCardEmojiButton(
                    document: document,
                    isFieldFocused: $isEmojiFieldFocused
                )

                VStack(alignment: .leading, spacing: 4) {
                    DocumentCardName(
                        document: document,
                        isImporting: isProcessing,
                        isEditing: $isEditingName,
                        isFieldFocused: $isNameFieldFocused,
                        onBeginEditing: startEditing
                    )
                    DocumentCardMetadata(document: document, isImporting: isProcessing)
                }

                DocumentCardMenuButton(
                    document: document,
                    isProcessing: isProcessing,
                    isVisible: menuButtonVisible,
                    isFocused: $isMenuButtonFocused,
                    onOptions: home.map { home in { home.actions.options(document) } },
                    onRename: startEditing,
                    onExport: { showingExportPanel = true },
                    onOptimize: { showingOptimizeConfirmation = true },
                    onDelete: { showingDeleteConfirmation = true }
                )
                .padding(.vertical, 2)
            }
            // In Select mode the whole card is one thing to tap: the emoji button, the name and the menu button stand back.
            .allowsHitTesting(!isSelecting)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .contentShape(Rectangle())
        // A selected card is tinted as a whole, a little past its edges (the grid's spacing leaves the room).
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.accentColor.opacity(0.14))
                    .padding(-6)
            }
        }
        .onHover { hovering in
            isHovered = hovering
        }
        #if os(iOS)
        // Touch: single tap opens the project — unless a project is being renamed (this one or any other), in which case the tap only ends that rename, the way a tap outside a text field puts the keyboard away. Otherwise a tap meant to dismiss the keyboard opened whatever card happened to be under the finger, and the name being typed was lost.
        //
        // ⚠️ RENAME TAP-AWAY (iOS only — see `HomeRenameTracker`). The tracker is read here, inside the action, and deliberately not in `body`: starting or ending a rename then doesn't re-evaluate every card on Home.
        // Taps inside the name field itself don't arrive here: the field's own text interaction takes them (checked in the simulator), so placing the cursor doesn't end the rename. If a future SwiftUI changes that, this is the line that would start ending renames on every tap in the field.
        // In Select mode the tap selects the card or deselects it. So does a tap with ⌘ or ⇧ held on a hardware keyboard, which turns the mode on (the keys are noted as the touch goes down — `ProjectGridTouchInteractions`).
        .onTapGesture {
            focusCameFromClick = true
            if let renameTracker, renameTracker.renamingProject != nil {
                renameTracker.endRename()
            } else if let home, isSelecting || !home.geometry.touchModifiers.isEmpty {
                withAnimation(.snappy(duration: 0.2)) {
                    home.choose(document, modifiers: home.geometry.touchModifiers)
                }
            } else {
                openProject()
            }
        }
        #else
        // Mac: a click selects, a double-click opens. The click is recognized alongside the double-click, not after it has been ruled out — waiting for that would make every selection lag by the double-click interval.
        .onTapGesture(count: 2) {
            openProject()
        }
        .simultaneousGesture(TapGesture().onEnded {
            focusCameFromClick = true
            home?.choose(document, modifiers: .current)
        })
        #endif
        .contextMenu {
            DocumentCardContextMenu(
                document: document,
                isProcessing: isProcessing,
                home: home,
                onRename: startEditing,
                onExport: { showingExportPanel = true },
                onOptimize: { showingOptimizeConfirmation = true },
                onDelete: { showingDeleteConfirmation = true }
            )
        }
        .focusable()
        .focused($isCardFocused)
        // A click gives the card the keyboard as well as selecting it; the selected look says both, and a focus ring around a tinted, outlined card was a third outline. Only after a click, though: someone going through the cards with Tab or the arrow keys, several of them selected, has nothing but the ring to say which one the next key is for.
        .focusEffectDisabled(isSelected && focusCameFromClick)
        .onChange(of: isCardFocused) { _, isFocused in
            if !isFocused { focusCameFromClick = false }
        }
        .modifier(ProjectGridFocusLanding(
            id: document.persistentModelID,
            focus: gridFocus,
            isFocused: $isCardFocused,
            isFocusInside: isNameFieldFocused || isMenuButtonFocused || isEmojiFieldFocused
        ))
        .onKeyPress(keys: [.return, .space], phases: .down) { press in
            // Let focused child elements handle their own activation
            guard !isMenuButtonFocused && !isNameFieldFocused && !isEmojiFieldFocused else { return .ignored }
            focusCameFromClick = false
            #if os(macOS)
            // Space adds the project to the selection or takes it out, as a ⌘-click does; without it several projects could be chosen only with a pointer. Return opens.
            if press.key == .space, let home {
                home.choose(document, modifiers: .command)
                return .handled
            }
            #endif
            // In Select mode (iOS) a key does what a tap does.
            if isSelecting, let home {
                home.choose(document, modifiers: [])
            } else {
                openProject()
            }
            return .handled
        }
        .sheet(isPresented: $showingExportPanel) {
            ExportPanelView(document: document)
        }
        // Attached to the card, not the grid, so the iPad popover points at the project being deleted.
        .confirmationDialog("Delete \"\(document.name)\"?", isPresented: $showingDeleteConfirmation) {
            Button("Delete", role: .destructive, action: onDelete)
            Button("Cancel", role: .cancel) {}
        } message: {
            if AppModelContainer.isSyncing {
                Text("Are you sure you want to delete this project? It will also be removed from your other iCloud devices. This can’t be undone.")
            } else {
                Text("Are you sure you want to delete this project? This can’t be undone.")
            }
        }
        .optimizeImagesConfirmation(isPresented: $showingOptimizeConfirmation, optimize: onOptimize)
        // Onscreen awareness: lets Siri/Apple Intelligence refer to a visible project.
        .appEntityIdentifier(document.uuid.map { EntityIdentifier(for: ProjectEntity.self, identifier: $0) })
        // One element — except while the name is being edited: merged into the card, the text field was no element of its own, and activating the card opened the project in the middle of the rename. One modifier with another value, and `isEnabled:` for the rest, because an `if` around the card would make a new text field, which ends the rename.
        .accessibilityElement(children: isEditingName ? .contain : .combine)
        .modifier(DocumentCardAccessibilityLabel(document: document, isEnabled: !isEditingName))
        .modifier(DocumentCardAccessibilityValue(document: document, activity: activity, isEnabled: !isEditingName))
        .accessibilityHint(accessibilityHint, isEnabled: !isEditingName)
        .accessibilityAddTraits(isEditingName ? [] : isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default) {
            guard !isEditingName else { return }
            if isSelecting, let home {
                home.choose(document, modifiers: [])
            } else {
                openProject()
            }
        }
        .accessibilityActions {
            if !isEditingName {
                DocumentCardAccessibilityActions(
                    document: document,
                    isProcessing: isProcessing,
                    home: home,
                    onRename: startEditing,
                    onExport: { showingExportPanel = true },
                    onOptimize: { showingOptimizeConfirmation = true },
                    onDelete: { showingDeleteConfirmation = true }
                )
            }
        }
    }

    private var accessibilityHint: Text {
        if isSelecting { return Text("Selects this project") }
        // (A project whose scans are being separated has had its pages for long.)
        return activity?.work == .importing ? Text("Importing. Activate to open the pages that are ready.") : Text("Activate to open project")
    }

    private func startEditing() {
        isEditingName = true
    }

    /// Opens the project and donates the matching intent, which is how Siri Suggestions and Spotlight learn the habit: the system donates only the intents it ran itself, never what is done in the app's own interface.
    ///
    /// Creating a project is not donated. A `CreateProjectIntent` carries the files it was given, and an import from the file picker has none to put there that could be used again.
    private func openProject() {
        onOpen()
        guard let uuid = document.uuid else { return }
        Task {
            guard let entity = await ProjectStore.shared.projectEntity(uuid: uuid) else { return }
            let intent = OpenProjectIntent()
            intent.target = entity
            _ = try? await IntentDonationManager.shared.donate(intent: intent)
        }
    }
}

/// Delay before focusing text fields to ensure they're in the view hierarchy
private let focusDelay: TimeInterval = 0.1

// MARK: - Actions (shared by the context menu and the ellipsis menu)

struct DocumentCardActions: View {
    let document: Document
    let isProcessing: Bool
    /// Opens Project Options. `nil` where the card stands alone.
    let onOptions: (() -> Void)?
    let onRename: () -> Void
    let onExport: () -> Void
    let onOptimize: () -> Void
    let onDelete: () -> Void

    var body: some View {
        if let onOptions {
            Button("Project Options…", systemImage: "document.badge.gearshape", action: onOptions)

            Divider()
        }

        Button("Rename…", systemImage: "pencil") {
            onRename()
        }

        Button("Export Project…", systemImage: "square.and.arrow.up") {
            onExport()
        }
        .disabled(isProcessing)

        Divider()

        Text("Using \(document.formattedStorageSize)")

        Button("Optimize Images…", systemImage: "arrow.down.circle") {
            onOptimize()
        }
        .disabled(isProcessing || ImageOptimizer.shared.isOptimizing(document))

        Divider()

        // Not disabled while the project imports: deleting it is how an import is stopped.
        Button("Delete…", systemImage: "trash", role: .destructive) {
            onDelete()
        }
    }
}

extension View {
    /// The question before Optimize Images, for one project's card and for a selection.
    func optimizeImagesConfirmation(isPresented: Binding<Bool>, optimize: @escaping () -> Void) -> some View {
        confirmationDialog("Optimize Images?", isPresented: isPresented, titleVisibility: .visible) {
            Button("Optimize", role: .destructive, action: optimize)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The original images will be replaced with smaller, compressed versions and can’t be restored.")
        }
    }
}

/// A card's context menu: the project's own actions — or, when the card is part of a selection, what can be done with the selected projects together.
///
/// A view of its own so that the selection is read when the menu opens, not for every card as it is drawn.
struct DocumentCardContextMenu: View {
    let document: Document
    let isProcessing: Bool
    let home: HomeSelectionContext?
    let onRename: () -> Void
    let onExport: () -> Void
    let onOptimize: () -> Void
    let onDelete: () -> Void

    var body: some View {
        if let home, home.showsSelectionMenu(for: document) {
            ProjectSelectionMenuItems(documents: home.selectedDocuments, actions: home.actions)
        } else {
            DocumentCardActions(
                document: document,
                isProcessing: isProcessing,
                onOptions: home.map { home in { home.actions.options(document) } },
                onRename: onRename,
                onExport: onExport,
                onOptimize: onOptimize,
                onDelete: onDelete
            )
            #if os(iOS)
            // The way into Select mode from a project, as in Files.
            if let home, !home.selection.isSelecting {
                Section {
                    Button {
                        withAnimation { home.selection.begin(with: document.persistentModelID) }
                    } label: {
                        Label("Select", systemImage: "checkmark.circle")
                    }
                }
            }
            #endif
        }
    }
}

/// "Select" or "Deselect" among the card's accessibility actions: adds the project to the selection or takes it out. (On iOS that turns Select mode on.)
struct DocumentCardSelectButton: View {
    let document: Document
    let home: HomeSelectionContext

    var body: some View {
        let isSelected = home.selection.contains(document.persistentModelID)
        Button {
            withAnimation { home.choose(document, modifiers: .command) }
        } label: {
            if isSelected {
                Label("Deselect", systemImage: "circle")
            } else {
                Label("Select", systemImage: "checkmark.circle")
            }
        }
    }
}

// MARK: - Accessibility

/// The card's commands as VoiceOver and Switch Control list them: what the context menu offers, without what isn't a command (a menu's dividers and "Using 3 MB"), and Select, which on the Mac otherwise takes a click or a key. What can't be done now is left out.
///
/// A view of its own for the same reason as `DocumentCardContextMenu`: the card doesn't read the selection.
struct DocumentCardAccessibilityActions: View {
    let document: Document
    let isProcessing: Bool
    let home: HomeSelectionContext?
    let onRename: () -> Void
    let onExport: () -> Void
    let onOptimize: () -> Void
    let onDelete: () -> Void

    var body: some View {
        if let home, home.showsSelectionMenu(for: document) {
            ProjectSelectionAccessibilityActions(documents: home.selectedDocuments, actions: home.actions)
        } else {
            if let home {
                Button("Project Options…") { home.actions.options(document) }
            }
            Button("Rename…", action: onRename)
            if !isProcessing {
                Button("Export Project…", action: onExport)
                if !ImageOptimizer.shared.isOptimizing(document) {
                    Button("Optimize Images…", action: onOptimize)
                }
            }
            Button("Delete…", action: onDelete)
        }
        // In Select mode (iOS) activating the card does this.
        if let home, !home.selection.isSelecting {
            DocumentCardSelectButton(document: document, home: home)
        }
    }
}

/// What VoiceOver says for a project card. Apart from `DocumentCard`, and given nothing but the project and whether to say it: the card is evaluated each time the selection changes, and has no reason to put this together again.
private struct DocumentCardAccessibilityLabel: ViewModifier {
    let document: Document
    let isEnabled: Bool

    @ProjectsInStore private var library

    func body(content: Content) -> some View {
        content.accessibilityLabel(label, isEnabled: isEnabled)
    }

    private var label: String {
        let emoji = document.emoji ?? ""
        let emojiPrefix = emoji.isEmpty ? "" : "\(emoji), "
        let pageCount = document.totalPages == 1
            ? String(localized: "1 page")
            : String(localized: "\(document.totalPages) pages")
        let figures = library.figures(of: document)
        let dateString = figures.lastModifiedDate(of: document).formatted(date: .abbreviated, time: .shortened)
        let percentage = Document.percentReviewed(figures.values.reviewedPageCount, of: document.totalPages)

        return String(localized: "\(emojiPrefix)\(document.name), \(pageCount), \(percentage.formatted(.percent)) reviewed, last modified \(dateString)", comment: "VoiceOver label for a project card: emoji, name, page count, percent reviewed, last-modified date")
    }
}

/// What is happening to the project — an import, a download, its images being optimized — as the card's value: what the fill and the spinner show. Apart from the label, which has no reason to be put together again at each step of an import.
///
/// Set also when there is nothing to say. Merged into one element, the card otherwise takes the value of a button inside it, and every card's was "Default document icon".
private struct DocumentCardAccessibilityValue: ViewModifier {
    let document: Document
    let activity: ImportActivity?
    let isEnabled: Bool

    func body(content: Content) -> some View {
        content.accessibilityValue(value, isEnabled: isEnabled)
    }

    private var value: Text {
        if let activity {
            let progress = Int(activity.fraction * 100).formatted(.percent)
            guard activity.work == .importing else {
                return Text("Separating scans, \(progress)", comment: "VoiceOver value of a project card while Smart Separate is at work in the project; the placeholder is the share of pages read, e.g. 45%")
            }
            return Text("Importing, \(progress)", comment: "VoiceOver value of a project card while the project is being imported; the placeholder is the share of pages read, e.g. 45%")
        }
        return DocumentCardWork.current(for: document, isImporting: false)?.label ?? Text(verbatim: "")
    }
}

// MARK: - Thumbnail Section

struct DocumentCardThumbnail: View {
    let document: Document
    let activity: ImportActivity?
    /// Outlined in the accent color, like a selected page in the page lists.
    var isSelected = false
    /// Select mode (iOS): a selection circle in the corner.
    var showsSelectionMark = false

    var body: some View {
        // Main thumbnail with 8.5:11 aspect ratio (US Letter)
        ZStack {
            // Background
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.gray.opacity(0.1))

            // The import while there is one, the project's thumbnail once there isn't. Each fades, so the fill fades out as the thumbnail comes in.
            if let activity {
                DocumentCardImportProgress(activity: activity)
                    .transition(.opacity)
            } else {
                DocumentCardPreviewImage(document: document)
                    .transition(.opacity)
            }
        }
        .aspectRatio(8.5/11, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: 3)
        }
        .overlay(alignment: .bottomTrailing) {
            if showsSelectionMark {
                PageSelectionMark(isSelected: isSelected)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.6), value: activity == nil)
    }
}

/// Reads the activity itself, so a page being read re-evaluates this view and nothing else on the card.
struct DocumentCardImportProgress: View {
    let activity: ImportActivity

    var body: some View {
        ImportProgressFill(fraction: activity.fraction)
    }
}

/// The import indicator in a card's thumbnail area: a fill that rises from the bottom as pages are read, with the spinner and the percentage over it.
///
/// The fill is the label color at low opacity, so it is a mid-gray against the thumbnail area's pale background in light mode and against its dark one in dark mode. It eases to each new level rather than jumping.
struct ImportProgressFill: View {
    /// Share of pages read, 0…1.
    let fraction: Double

    var body: some View {
        ZStack {
            Rectangle()
                .fill(Color.primary.opacity(0.26))
                // Scaled from the bottom edge: animatable, and no layout pass per step.
                .scaleEffect(x: 1, y: min(max(fraction, 0), 1), anchor: .bottom)
                .animation(.easeInOut(duration: 0.9), value: fraction)
                .accessibilityHidden(true)

            VStack(spacing: 8) {
                ProgressView()
                    .controlSize(.regular)
                Text(Int(fraction * 100), format: .percent)
                    .font(.body)
                    .monospacedDigit()
                    .foregroundStyle(Color.primary)
                    .contentTransition(.numericText(value: fraction))
                    .animation(.easeInOut(duration: 0.4), value: fraction)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Importing")
        .accessibilityValue(Text(Int(fraction * 100), format: .percent))
    }
}

/// The page the project was last worked on, as the page lists show it (`PageThumbnailImage`): turned and adjusted like the page itself. Nothing where that page has no thumbnail.
///
/// A view of its own so that the page isn't looked up when the card invalidates for hover, focus, or rename.
struct DocumentCardPreviewImage: View {
    let document: Document

    @Environment(\.modelContext) private var modelContext
    @ProjectsInStore private var library

    var body: some View {
        if let page = page(library.figures(of: document).values.newestPage), page.thumbnailData != nil {
            PageThumbnailImage(page: page)
        } else {
            Color.clear
        }
    }

    /// From the store and not from what is registered here: another device may have deleted the page, and a deleted model can't be read.
    private func page(_ id: PersistentIdentifier?) -> Page? {
        guard let id else { return nil }
        var descriptor = FetchDescriptor<Page>(predicate: #Predicate { $0.persistentModelID == id })
        descriptor.fetchLimit = 1
        return (try? modelContext.fetch(descriptor))?.first
    }
}

// MARK: - Menu Button

struct DocumentCardMenuButton: View {
    let document: Document
    let isProcessing: Bool
    let isVisible: Bool
    @FocusState.Binding var isFocused: Bool
    let onOptions: (() -> Void)?
    let onRename: () -> Void
    let onExport: () -> Void
    let onOptimize: () -> Void
    let onDelete: () -> Void

    var body: some View {
        Menu {
            DocumentCardActions(
                document: document,
                isProcessing: isProcessing,
                onOptions: onOptions,
                onRename: onRename,
                onExport: onExport,
                onOptimize: onOptimize,
                onDelete: onDelete
            )
        } label: {
            Image(systemName: "ellipsis.circle.fill")
                .font(.title3)
                // As large as the symbol where that is larger, or it lies over the name beside it.
                .frame(minWidth: 28, minHeight: 28)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .focused($isFocused)
        .opacity(isVisible ? 1 : 0)
        .animation(.easeInOut(duration: 0.15), value: isVisible)
        .accessibilityLabel("Project options")
        .accessibilityHint("Opens menu with rename, optimize, and delete options")
    }
}

// MARK: - Title (inline editable)

/// The project's name. Renaming starts from a double-click, the Rename… menu item, or — on a Mac with a Force Touch trackpad — a Force click on the name, as in the Finder.
///
/// While the field is open the on-device model is asked for names (`ProjectTitleSuggester.titleSuggestions`), and each is offered beside the field the moment it arrives. This view only gathers them and says where the field is; the capsules are drawn by Home's `renameSuggestionsOverlay()`, above the grid, so they are never clipped by the card or hidden behind the next one.
struct DocumentCardName: View {
    let document: Document
    /// The project's pages are still being read: its text isn't all there, so no names are suggested.
    var isImporting = false
    @Binding var isEditing: Bool
    @FocusState.Binding var isFieldFocused: Bool
    let onBeginEditing: () -> Void

    #if os(iOS)
    /// See `HomeRenameTracker`. `nil` where nobody provides one (previews) — the field then behaves as it always did.
    @Environment(HomeRenameTracker.self) private var renameTracker: HomeRenameTracker?
    #endif

    /// Local to this view so each keystroke invalidates only the name field.
    @State private var editedName: String = ""

    /// The model's names for this project, in the order they arrived. Only while the field is open.
    @State private var suggestions: [String] = []

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if isEditing {
            TextField("Project Name", text: $editedName)
                .textFieldStyle(.plain)
                .font(.headline)
                .focused($isFieldFocused)
                .accessibilityLabel("Project Name")
                // Without a pointer: the arrow keys and VoiceOver's actions. (Tab ends the rename, below.)
                .renameSuggestionKeys(suggestions, text: $editedName, choose: rename(to:))
                .onSubmit { commitRename() }
                // Focus leaving the field ends the rename and keeps what was typed, as in Finder and Files: clicking another card or the search field, Tab, the iPad keyboard's dismiss key, scrolling the grid on iOS. Escape (which ends editing first) is the one way out that discards the name — hence the `isEditing` check.
                .onChange(of: isFieldFocused) { _, isFocused in
                    if !isFocused, isEditing { commitRename() }
                }
            #if os(macOS)
                .onExitCommand { isEditing = false }
            #endif
            #if os(iOS)
                // A hardware keyboard on iPad/iPhone.
                .onKeyPress(.escape) {
                    isEditing = false
                    return .handled
                }
                // ⚠️ RENAME TAP-AWAY (iOS only). This card tells Home it is the one being renamed, so a tap on another card or on the grid's empty space ends this rename instead of opening a project — and Home ends it by clearing `renamingProject`, which this sees here. The value is read only while the field exists, i.e. only by the card being renamed.
                // Ending goes through `commitRename()` — the same as Return or focus leaving the field: what was typed is kept. `commitRename` sets `isEditing` to false first thing it can, so the focus handler above (which runs when the field goes away) finds `isEditing` false and doesn't commit a second time.
                .onChange(of: renameTracker?.renamingProject) { _, renaming in
                    if isEditing, renaming != document.persistentModelID { commitRename() }
                }
                .onAppear { renameTracker?.renamingProject = document.persistentModelID }
                // Released by whatever ended the rename (Return, Escape, focus, a tap elsewhere, the project being opened). Only if it is still ours: when another card's rename started this one's end, the tracker already names that card and must keep doing so.
                // (In a lazy grid `onDisappear` also fires when a card scrolls out of view — but scrolling dismisses the keyboard first, which has already ended the rename.)
                .onDisappear {
                    if renameTracker?.renamingProject == document.persistentModelID {
                        renameTracker?.renamingProject = nil
                    }
                }
            #endif
                .onAppear {
                    editedName = document.name
                    // Delay to ensure the TextField is mounted before focusing
                    Task {
                        try? await Task.sleep(for: .seconds(focusDelay))
                        isFieldFocused = true
                    }
                }
                // Lives as long as the field does: ending the rename, by any route, stops the model.
                .task { await gatherSuggestions() }
                .anchorPreference(key: RenameSuggestionsKey.self, value: .bounds) { field in
                    // Offered for the field being typed in, and only once there is something to offer.
                    guard isFieldFocused, !suggestions.isEmpty else { return nil }
                    return RenameSuggestions(field: field, titles: suggestions, choose: rename(to:))
                }
        } else {
            Text(document.name)
                .font(.headline)
                // At the accessibility sizes two lines hold a few letters, and projects couldn't be told apart.
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    onBeginEditing()
                }
            #if os(macOS)
                .background(ForceClickDetector(action: onBeginEditing))
            #endif
        }
    }

    /// Asks for names when a rename begins. Where there is nobody to ask — the setting is off, Apple Intelligence isn't available, the project is still importing — this simply does nothing.
    private func gatherSuggestions() async {
        suggestions = []
        guard !isImporting, ProjectTitleSuggester.isEnabled(), ProjectTitleSuggester.isModelAvailable else { return }
        // Read by a store of the project's own container, off the main actor: gathering the evidence looks at every page of the project, and on Home those aren't loaded.
        let name = document.name
        guard let uuid = document.uuid, let container = document.modelContext?.container else { return }
        // The evidence is asked for by the suggester itself, after it has told the model to load: the gathering is the model's head start.
        let names = ProjectTitleSuggester.titleSuggestions(excluding: name) {
            await ProjectStore(modelContainer: container).titleEvidence(uuid: uuid)
        }
        for await title in names {
            suggestions.append(title)
            // The model tends to hand over its names in one burst (measured on a Mac: all within 50 ms); a beat between them lets each arrive on its own.
            try? await Task.sleep(for: .milliseconds(140))
        }
        RenameSuggestions.announce(suggestions)
    }

    /// A suggestion was chosen: it is the name, as if it had been typed and confirmed.
    private func rename(to title: String) {
        editedName = title
        commitRename()
    }

    private func commitRename() {
        document.rename(to: editedName)
        isEditing = false
    }
}

extension Document {
    /// Gives the project another name, and saves. Without the spaces around it; an empty one is none.
    ///
    /// An unchanged name is not a rename: ending the field by tapping away (or Return) without typing anything must not bump `lastModified`, which moves the project up Home's order and sends a change through iCloud.
    @MainActor func rename(to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isLive, !trimmed.isEmpty, trimmed != name else { return }
        // The save writes the whole row: an emoji given on another device a moment ago would be taken back.
        refetch()
        name = trimmed
        lastModified = Date()
        modelContext?.saveOrReport()
        MultiScanShortcuts.updateAppShortcutParameters()
    }
}

// MARK: - Rename tap-away (iOS)

#if os(iOS)
/// ⚠️ RENAME TAP-AWAY — iOS and iPadOS only; the Mac doesn't have it (a click there moves focus, which ends the rename by itself, and a single click never opened a project anyway).
///
/// SwiftUI has no "a tap outside this field ends editing" behavior, and on iOS a tap doesn't move focus — so while a project's name was being edited on Home, a tap meant to put the keyboard away opened whichever project was under the finger (losing the name being typed), and a tap on empty space did nothing. This is the app's own answer, in three parts:
/// 1. `DocumentCardName` records here which project is being renamed while its field exists, and ends its rename (keeping what was typed) when `renamingProject` stops naming it.
/// 2. `DocumentCard`'s tap ends a rename in progress *instead of* opening its project.
/// 3. `DocumentsGrid` ends the rename on a tap anywhere else in the grid — the empty space around and below the cards, under the bars, past the last row.
///
/// What is deliberately *not* covered: the buttons in the navigation bar and the toolbar (they keep working — and focusing the search field moves focus, which ends the rename on its own), and the suggestion capsules (choosing one is how a rename *ends* with that name). VoiceOver's activate action on another card still opens it.
///
/// Only the card being renamed observes `renamingProject` in a view body; the cards' and the grid's tap actions read it when they run. Keep it that way: every card on Home re-evaluating whenever a rename starts or ends would be wasted work.
///
/// If this ever misbehaves, it comes out cleanly: delete this type, the two `#if os(iOS)` blocks marked RENAME TAP-AWAY in `DocumentCard.swift` (going back to a plain `.onTapGesture { openProject() }`), and the marked lines in `DocumentsGrid`.
@Observable
final class HomeRenameTracker {
    /// The project whose name is being edited on Home, if one is.
    var renamingProject: PersistentIdentifier?

    /// Ends the rename in progress. The card being renamed sees `renamingProject` change and commits what was typed.
    /// Writes only when there is a rename to end: the grid calls this on *every* tap on its empty space, and an `@Observable` property notifies its observers on every assignment, even of the same value.
    func endRename() {
        if renamingProject != nil { renamingProject = nil }
    }
}
#endif

// MARK: - Emoji/Icon Button

struct DocumentCardEmojiButton: View {
    let document: Document
    @FocusState.Binding var isFieldFocused: Bool

    @State private var showingPopover = false
    /// Grows with the text size, so that the emoji doesn't run into the name; never smaller than the 28 points it has at the usual sizes.
    @ScaledMetric(relativeTo: .title2) private var scaledSide: CGFloat = 28

    private var emoji: String? {
        document.emoji.flatMap { $0.isEmpty ? nil : $0 }
    }

    var body: some View {
        Button(action: { showingPopover = true }) {
            Group {
                if let emoji {
                    Text(emoji)
                        .font(.title2)
                } else {
                    Image(systemName: "doc.text.fill")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                }
            }
            .frame(width: max(28, scaledSide), height: max(28, scaledSide))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Project icon")
        .accessibilityValue(emoji ?? String(localized: "Default document icon", comment: "VoiceOver: what the Project icon button shows for a project without an emoji"))
        .accessibilityHint("Activate to change the project emoji")
        .popover(isPresented: $showingPopover) {
            DocumentCardEmojiPicker(
                document: document,
                isPresented: $showingPopover,
                isFieldFocused: $isFieldFocused
            )
        }
    }
}

// MARK: - Emoji Picker Popover (Temporary Solution)
// Replace with system emoji picker when SwiftUI provides native API

struct DocumentCardEmojiPicker: View {
    let document: Document
    @Binding var isPresented: Bool
    @FocusState.Binding var isFieldFocused: Bool

    @Environment(\.modelContext) private var modelContext

    /// Local to this view so typing doesn't invalidate the card.
    @State private var emojiInput: String = ""

    var body: some View {
        VStack(spacing: 12) {
            Text("Add an emoji")
                .font(.headline)

            TextField("Emoji", text: $emojiInput)
                .textFieldStyle(.roundedBorder)
                .frame(width: 60)
                .multilineTextAlignment(.center)
                .focused($isFieldFocused)
                .accessibilityLabel("Enter emoji")
                .onChange(of: emojiInput) { _, newValue in
                    // Auto-accept when user types an emoji
                    if let firstChar = newValue.first, firstChar.isEmoji {
                        setEmoji(String(firstChar))
                    }
                }
                .onSubmit {
                    commitEmoji()
                }

            HStack(spacing: 8) {
                Button("Clear") {
                    setEmoji(nil)
                }
                .buttonStyle(.bordered)

                Button("Done") {
                    commitEmoji()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .frame(minWidth: 150)
        .onAppear {
            emojiInput = ""
            // Small delay to ensure popover is ready
            Task {
                try? await Task.sleep(for: .seconds(focusDelay))
                isFieldFocused = true
            }
        }
    }

    private func commitEmoji() {
        if let firstChar = emojiInput.first, firstChar.isEmoji {
            setEmoji(String(firstChar))
        } else {
            emojiInput = ""
            isPresented = false
        }
    }

    private func setEmoji(_ emoji: String?) {
        // Clear on a project without an emoji, or the emoji it has already, is no change: like an unchanged name (`commitRename`), it must not bump `lastModified`.
        if (document.emoji ?? "") != (emoji ?? "") {
            // As in `commitRename`.
            document.refetch()
            document.emoji = emoji
            document.lastModified = Date()
            modelContext.saveOrReport()
        }
        emojiInput = ""
        isPresented = false
    }
}

// MARK: - Metadata Section

struct DocumentCardMetadata: View {
    let document: Document
    /// The project is being imported on this device (so pages that aren't here yet are not an iCloud download).
    var isImporting = false

    @ProjectsInStore private var library

    var body: some View {
        let figures = library.figures(of: document)
        let reviewed = figures.values.reviewedPageCount
        let total = document.totalPages
        let percentage = Document.percentReviewed(reviewed, of: total)
        let lastModified = figures.lastModifiedDate(of: document)

        VStack(alignment: .leading, spacing: 4) {
            // Last edited date (absolute format with timezone support)
            Text(lastModified, format: .dateTime.month(.wide).day().year().hour().minute())
                .font(.caption)
                .foregroundStyle(Color.secondary)

            // Completion status, and — in line, after the percentage — a spinner while the project is coming down from iCloud or its images are being optimized.
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text("\(reviewed) of \(total) pages reviewed (\(percentage, format: .percent))")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)

                DocumentCardSpinner(document: document, isImporting: isImporting)
            }
        }
    }
}

/// What is being done to a project's pages besides an import. The spinner shows it and VoiceOver says it (`DocumentCardAccessibilityValue`).
enum DocumentCardWork {
    case optimizing
    case downloading

    static func current(for document: Document, isImporting: Bool) -> Self? {
        if ImageOptimizer.shared.isOptimizing(document) { return .optimizing }
        // iCloud is downloading *and* this project's own records show it isn't all here yet — see `CloudSyncMonitor`. Either alone says nothing: iCloud is contacted all the time, and a project can sit incomplete with nothing on its way.
        if !isImporting, CloudSyncMonitor.shared.isDownloading, document.isAwaitingCloudData { return .downloading }
        return nil
    }

    var label: Text {
        switch self {
        case .optimizing: Text("Optimizing images")
        case .downloading: Text("Downloading from iCloud")
        }
    }
}

/// Spins while the project is coming down from iCloud or its images are being optimized. A view of its own, so that a change in either doesn't make every card count its pages again.
struct DocumentCardSpinner: View {
    let document: Document
    var isImporting = false

    var body: some View {
        let work = DocumentCardWork.current(for: document, isImporting: isImporting)

        Group {
            if let work {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityLabel(work.label)
                    .help(work.label)
                    .transition(.opacity)
            }
        }
        .animation(.default, value: work != nil)
    }
}

// MARK: - Character Extension for Emoji Detection

extension Character {
    var isEmoji: Bool {
        guard let scalar = unicodeScalars.first else { return false }
        return scalar.properties.isEmoji && (scalar.value > 0x238C || unicodeScalars.count > 1)
    }
}

// MARK: - Force click (macOS)

#if os(macOS)
/// Calls `action` when the user Force clicks the view it sits behind (the second, deeper stage of a press on a Force Touch trackpad).
///
/// The one AppKit bridge in this file. SwiftUI has no pressure gesture, and an `NSView` placed *over* the name to receive `pressureChange(with:)` would also swallow the clicks the card needs. So the view stays out of hit-testing altogether and watches the app's pressure events with a local monitor instead, acting only on the ones that land inside its own bounds. Pressure events are a separate stream from mouse events, so clicks, double-clicks, and drags are untouched.
///
/// Also what starts the typing of a chapter's title in the page list (`ChapterDisclosureHeader`).
struct ForceClickDetector: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> ForceClickView {
        let view = ForceClickView()
        view.action = action
        return view
    }

    func updateNSView(_ view: ForceClickView, context: Context) {
        view.action = action
    }
}

final class ForceClickView: NSView {
    var action: (() -> Void)?

    private var monitor: Any?
    /// A press reports stage 2 many times while it is held; act on the first.
    private var isDeepPressed = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .pressure) { [weak self] event in
                MainActor.assumeIsolated { self?.pressureChanged(event) }
                return event
            }
        } else if window == nil {
            removeMonitor()
        }
    }

    private func removeMonitor() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    private func pressureChanged(_ event: NSEvent) {
        guard let window, event.window === window,
              bounds.contains(convert(event.locationInWindow, from: nil)) else {
            isDeepPressed = false
            return
        }
        if event.stage >= 2 {
            if !isDeepPressed {
                isDeepPressed = true
                action?()
            }
        } else {
            isDeepPressed = false
        }
    }

    /// Never the target of a click: the SwiftUI views in front keep every mouse event.
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}
#endif

// MARK: - Previews

private struct DocumentCardPreviewHelper: View {
    let documentName: String
    let emoji: String
    /// Share of pages read while importing; `nil` shows a finished project.
    var importFraction: Double? = nil
    var isSelected = false
    var isSelecting = false
    let locale: String

    var body: some View {
        let container = previewContainer()

        let document = Document(name: documentName, totalPages: 5)
        document.emoji = emoji
        document.cachedStorageBytes = 1_234_567
        (1...5).forEach { i in
            let page = Page(pageNumber: i, text: "Sample text for page \(i)", imageData: nil)
            page.isDone = importFraction == nil && i <= 2
            document.pages?.append(page)
        }
        container.mainContext.insert(document)

        let activity = importFraction.map { fraction in
            ImportActivity(
                documentID: document.persistentModelID,
                isNewProject: true,
                phase: .reading,
                completedCount: Int((fraction * 100).rounded()),
                totalCount: 100
            )
        }

        return DocumentCard(
            document: document,
            activity: activity,
            onOpen: {},
            onDelete: {},
            onOptimize: {},
            isSelected: isSelected,
            isSelecting: isSelecting
        )
        .modelContainer(container)
        .environment(\.locale, Locale(identifier: locale))
        .padding()
        .frame(width: 250, height: 380)
    }
}

#Preview("English") {
    DocumentCardPreviewHelper(
        documentName: "Sample Project",
        emoji: "📄",
        locale: "en"
    )
}

#Preview("es-419") {
    DocumentCardPreviewHelper(
        documentName: "Proyecto de ejemplo",
        emoji: "📄",
        locale: "es-419"
    )
}

/// A selected project beside one that isn't — as on the Mac, and with the selection circles of Select mode (iOS).
#Preview("Selected") {
    VStack(spacing: 0) {
        HStack(spacing: 0) {
            DocumentCardPreviewHelper(documentName: "Selected Project", emoji: "📄", isSelected: true, locale: "en")
            DocumentCardPreviewHelper(documentName: "Another Project", emoji: "", locale: "en")
        }
        HStack(spacing: 0) {
            DocumentCardPreviewHelper(documentName: "Selected Project", emoji: "📄", isSelected: true, isSelecting: true, locale: "en")
            DocumentCardPreviewHelper(documentName: "Another Project", emoji: "", isSelecting: true, locale: "en")
        }
    }
}

/// The name field open on a project with text, so the on-device model's suggestions arrive beside it (where Apple Intelligence is available; otherwise it is just the field).
private struct DocumentCardRenamingPreview: View {
    /// Made once: the view is evaluated again whenever the field's focus or the suggestions change.
    @State private var sample = Sample()
    @State private var isEditing = true
    @FocusState private var isFieldFocused: Bool

    struct Sample {
        let container = previewContainer()
        let document = Document(name: "Import May 10, 2026", totalPages: 4)

        init() {
            let texts = [
                "THE WIND IN THE WILLOWS\nby Kenneth Grahame\n\nMethuen & Co.\nLondon",
                "The Wind in the Willows\nCHAPTER I\nTHE RIVER BANK\nThe Mole had been working very hard all the morning, spring-cleaning his little home.\n2",
                "The Wind in the Willows\nFirst with brooms, then with dusters; then on ladders and steps and chairs.\n3",
                "The Wind in the Willows\nSpring was moving in the air above and in the earth below and around him.\n4"
            ]
            container.mainContext.insert(document)
            for (index, text) in texts.enumerated() {
                let page = Page(pageNumber: index + 1, text: text, imageData: nil)
                page.document = document
                document.pages?.append(page)
            }
            TextExportCacheService.buildInitialCache(for: document, from: document.unwrappedPages)
            // Saved, because the suggestions read the project through a context of their own.
            try? container.mainContext.save()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            DocumentCardName(document: sample.document, isEditing: $isEditing, isFieldFocused: $isFieldFocused, onBeginEditing: { isEditing = true })
            DocumentCardMetadata(document: sample.document)
        }
        .frame(width: 200)
        .padding(24)
        .frame(width: 420, height: 260, alignment: .topLeading)
        .renameSuggestionsOverlay()
        .modelContainer(sample.container)
    }
}

#Preview("Renaming, with suggestions") {
    DocumentCardRenamingPreview()
}

#Preview("Importing — just started") {
    DocumentCardPreviewHelper(
        documentName: "Processing Document",
        emoji: "⏳",
        importFraction: 0,
        locale: "en"
    )
}

#Preview("Importing — 45%") {
    DocumentCardPreviewHelper(
        documentName: "Processing Document",
        emoji: "⏳",
        importFraction: 0.45,
        locale: "en"
    )
}

#Preview("Importing — 99%, es-419, dark") {
    DocumentCardPreviewHelper(
        documentName: "Procesando proyecto",
        emoji: "⏳",
        importFraction: 0.99,
        locale: "es-419"
    )
    .preferredColorScheme(.dark)
}

/// The fill at several levels side by side, in both appearances; tap a level to watch it ease from one to the next.
#Preview("Import fill levels") {
    @Previewable @State var fraction = 0.2

    VStack(spacing: 16) {
        HStack(spacing: 12) {
            ForEach([0.2, 0.5, 0.9], id: \.self) { level in
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(Color.gray.opacity(0.1))
                    ImportProgressFill(fraction: level)
                }
                .aspectRatio(8.5/11, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .onTapGesture { fraction = level }
            }
        }
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(Color.gray.opacity(0.1))
            ImportProgressFill(fraction: fraction)
        }
        .aspectRatio(8.5/11, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .frame(width: 160)
        .environment(\.colorScheme, .dark)
        .padding(12)
        .background(.black, in: RoundedRectangle(cornerRadius: 12))
    }
    .padding()
    .frame(width: 520)
}
