import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import PhotosUI

struct HomeView: View {
    var onDocumentSelected: (Document) -> Void

    @Environment(\.modelContext) private var modelContext
    @Environment(AppRouter.self) private var router
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif
    /// Sorted by the store, not per body evaluation. Result changes (create, delete, sync) arrive animated, so the grid's cards slide into place.
    @Query(sort: \Document.createdAt, order: .reverse, animation: .default) private var documents: [Document]

    /// Shared import → OCR → project pipeline (also driven by the "Start New Project" intent).
    private let pipeline = ProjectImportPipeline.shared

    // Import state
    @State private var showingFilePicker = false
    @State private var showingPhotosPicker = false
    @State private var selectedPhotos: [PhotosPickerItem] = []
    /// Whether Option was held as this import was started: the user is then asked which model reads it, whatever is remembered or set.
    @State private var modelQuestionKey = ModelQuestionKey()

    // UI state
    /// The import notice on screen. Held here rather than read off the pipeline's queue: an alert bound straight to "the first waiting notice" showed the first and silently dropped the next (seen in the simulator with two unreadable PDFs) — the next one must not be presented until the previous alert has left the screen.
    @State private var presentedNotice: ProjectImportPipeline.ImportNotice?
    /// An alert was just dismissed and is still animating away.
    @State private var isDismissingNotice = false
    @State private var isDragOver = false
    @State private var isOptimizing = false

    /// Share-sheet imports are prepared outside this view; they show the same placeholder card.
    private let sharedImports = SharedImportCoordinator.shared

    /// One placeholder card per project that is on its way but has no `Document` yet: everything in the pipeline's queue, share-sheet batches included.
    private var placeholders: [ProjectImportPipeline.PendingProject] {
        pipeline.pendingProjects
    }

    // Settings

    // Settings sheet (iOS only — macOS uses the Settings window)
    #if os(iOS)
    @State private var showingSettings = false
    #endif

    var body: some View {
        #if os(iOS)
        // iOS needs a NavigationStack for the toolbar; macOS uses the window toolbar
        NavigationStack {
            homeContent
                .navigationTitle("MultiScan")
        }
        .sheet(isPresented: $showingSettings) {
            SettingsSheetView()
        }
        #else
        homeContent
        #endif
    }

    /// Whether the app-wide search results replace the project grid.
    private var isShowingSearchResults: Bool {
        router.isSearchPresented && !router.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var homeContent: some View {
        @Bindable var router = router

        return Group {
            if isShowingSearchResults {
                SearchResultsView(term: router.searchText.trimmingCharacters(in: .whitespacesAndNewlines))
            } else if documents.isEmpty && placeholders.isEmpty {
                HomeEmptyState()
            } else {
                DocumentsGrid(
                    documents: documents,
                    columns: gridColumns,
                    placeholders: placeholders,
                    onSelect: onDocumentSelected,
                    onDelete: deleteDocument,
                    onOptimize: { document in optimizeImages(for: document) }
                )
            }
        }
        .onDrop(of: DroppedFiles.acceptedTypes, isTargeted: $isDragOver) { providers in
            handleDrop(providers: providers)
            return true
        }
        .photoPagesPicker(isPresented: $showingPhotosPicker, selection: $selectedPhotos)
        .fileImporter(
            isPresented: $showingFilePicker,
            allowedContentTypes: [.image, .pdf, .folder],
            allowsMultipleSelection: true
        ) { result in
            handleFileImport(result)
        }
        // Import notices (a file type MultiScan can't read, a PDF that wouldn't open), one at a time. The pipeline posts them and keeps importing; a notice posted while a project was open waits here until Home is back.
        .alert(
            presentedNotice?.title ?? "",
            isPresented: Binding(get: { presentedNotice != nil }, set: { if !$0 { dismissPresentedNotice() } }),
            presenting: presentedNotice
        ) { _ in
            Button("OK") { }
        } message: { notice in
            Text(notice.message)
        }
        .onChange(of: pipeline.notices.count, initial: true) { old, new in
            // Arrivals only (and whatever was already waiting when Home appeared). After a dismissal the next notice is presented by `dismissPresentedNotice`, once the old alert is gone.
            if new >= old { presentNextNotice() }
        }
        .onChange(of: showingFilePicker) { _, showing in
            if showing { modelQuestionKey.commandChosen() }
        }
        .onChange(of: showingPhotosPicker) { _, showing in
            if showing { modelQuestionKey.commandChosen() }
        }
        .onChange(of: selectedPhotos) { _, items in
            // Clearing the selection below comes back through here with an empty array.
            guard !items.isEmpty else { return }
            selectedPhotos = []
            let asksForModel = modelQuestionKey.take()
            Task { await pipeline.importProject(fromPhotos: items, asksForModel: asksForModel) }
        }
        // `pipeline.progress` is read only for the announcement, so it lives in a modifier
        .modifier(OCRProgressAnnouncer())
        // "Which model should read this?" — when Settings says to ask.
        .engineChoicePrompt()
        // App-wide search: projects by name, pages by recognized text. The system `searchInApp` intent lands here with the field presented and populated.
        .searchable(
            text: $router.searchText,
            isPresented: $router.isSearchPresented,
            prompt: Text("Search")
        )
        .toolbar { toolbarContent }
    }

    /// Grid columns: fixed 2 on portrait compact size classes, adaptive everywhere else
    private var gridColumns: [GridItem] {
        #if os(iOS)
        if horizontalSizeClass == .compact && verticalSizeClass == .regular {
            return Array(repeating: GridItem(.flexible(), spacing: 24, alignment: .top), count: 2)
        }
        #endif
        return [GridItem(.adaptive(minimum: 200, maximum: 260), spacing: 24, alignment: .top)]
    }

    // MARK: - Toolbar Content

    /// The system search field is positioned explicitly: left of the "+" button in the trailing toolbar on macOS and iPad, and in the bottom bar on a compact size class.
    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        #if os(iOS)
        // Settings live in a sheet on iOS (macOS has a Settings window via the app menu)
        ToolbarItem(placement: .topBarLeading) {
            Button {
                showingSettings = true
            } label: {
                Label("Settings", systemImage: "gear")
            }
            .accessibilityLabel("Settings")
        }

        if horizontalSizeClass == .compact {
            DefaultToolbarItem(kind: .search, placement: .bottomBar)
        } else {
            DefaultToolbarItem(kind: .search)
        }
        #else
        DefaultToolbarItem(kind: .search)
        #endif

        ToolbarItem(placement: .primaryAction) {
            // Imports started here queue up behind one another, so the menu stays available while they run; only a share-sheet batch still being read holds it back.
            AddProjectMenu(
                isPreparingImport: sharedImports.isPreparing,
                onImportFromPhotos: { showingPhotosPicker = true },
                onImportFromFiles: { showingFilePicker = true }
            )
        }
    }

    // MARK: - Document Actions

    private func deleteDocument(_ document: Document) {
        let uuid = document.uuid
        Task {
            // Another window may have this project open: it goes back to Home first. (No wait at all when none does.)
            if let uuid { await router.closeWindows(showing: [uuid]) }
            guard Self.isLive(document) else { return }

            // A project that is still importing: stop the reading first (this is how an import is cancelled), then delete it in the same turn.
            pipeline.cancelImport(of: document)
            modelContext.delete(document)
            do {
                try modelContext.save()
                MultiScanShortcuts.updateAppShortcutParameters()
                // Donations outlive the data they point at unless we prune them.
                ProjectMaintenance.deleteDonations(forProjects: [uuid].compactMap { $0 })
            } catch {
                print("Failed to delete document: \(error)")
            }
        }
    }

    /// Still in the store. A model that was deleted — and saved — must not be read again: SwiftData traps.
    private static func isLive(_ model: any PersistentModel) -> Bool {
        model.modelContext != nil && !model.isDeleted
    }

    /// Re-encodes every page image as HEIC, keeping the smaller of the two. Encoding runs on the cooperative pool; the model writes stay here on the main actor.
    private func optimizeImages(for document: Document) {
        guard !isOptimizing else { return }
        isOptimizing = true

        Task {
            defer { isOptimizing = false }
            // ⚠️ Each re-encode is a wait, and the project stays usable meanwhile: it can be deleted (Delete… is enabled on its card), a page of it can be deleted, a scan separated or rejoined. So after every wait the model is checked before it is touched — a deleted one traps — and the image is only replaced if it is still the one that was re-encoded.
            var unsaved = 0
            for page in document.unwrappedPages {
                guard Self.isLive(document) else { return }
                guard Self.isLive(page), let imageData = page.imageData else { continue }
                guard let compressed = await PlatformImage.heicReencodingInBackground(imageData),
                      compressed.count < imageData.count else { continue }
                guard Self.isLive(page), page.imageData?.count == imageData.count else { continue }
                page.imageData = compressed
                // Saved as it goes: a long project's re-encoded images otherwise sit in memory as unsaved changes until the last page, and quitting before then throws the work away.
                unsaved += 1
                if unsaved >= 16 {
                    try? modelContext.save()
                    unsaved = 0
                }
            }
            guard Self.isLive(document) else { return }
            // Scans shared by separated pages are stored once, on their own records.
            for scan in document.unwrappedSharedScans {
                guard Self.isLive(document) else { return }
                guard Self.isLive(scan), let imageData = scan.imageData else { continue }
                guard let compressed = await PlatformImage.heicReencodingInBackground(imageData),
                      compressed.count < imageData.count else { continue }
                guard Self.isLive(scan), scan.imageData?.count == imageData.count else { continue }
                scan.imageData = compressed
            }
            guard Self.isLive(document) else { return }
            document.recalculateStorageSize()
            try? modelContext.save()
        }
    }

    // MARK: - Import Handling

    // The pipeline decides how many projects the input makes (each PDF picked or dropped directly is its own; images and folders share one), creates them one at a time, and reports what it couldn't read — see `ProjectImportPipeline.importProjects(from:)`. Nothing here waits for it.

    private func handleFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            let asksForModel = modelQuestionKey.take()
            Task { await pipeline.importProjects(from: urls, asksForModel: asksForModel) }
        case .failure(let error):
            print("File import error: \(error)")
            pipeline.report(error)
        }
    }

    /// Shows the oldest waiting notice, if the alert is free.
    private func presentNextNotice() {
        guard presentedNotice == nil, !isDismissingNotice else { return }
        presentedNotice = pipeline.notices.first
    }

    private func dismissPresentedNotice() {
        guard let notice = presentedNotice else { return }
        presentedNotice = nil
        pipeline.acknowledge(notice)
        isDismissingNotice = true
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            isDismissingNotice = false
            presentNextNotice()
        }
    }

    /// Every dropped item, not just the first: several PDFs become several projects.
    private func handleDrop(providers: [NSItemProvider]) {
        // Option held as the files were dropped: read now, before the files are loaded.
        let asksForModel = ModelQuestionKey.isHeldNow
        Task {
            let dropped = await DroppedFiles.load(from: providers)
            await pipeline.importProjects(from: dropped.urls, asksForModel: asksForModel)
            dropped.cleanUp()
        }
    }
}

// MARK: - Empty State

struct HomeEmptyState: View {
    var body: some View {
        ContentUnavailableView {
            Label("No Projects", systemImage: "document.viewfinder")
        } description: {
            Text("Choose the + button in the toolbar to start a project from your photos or files.")
        }
    }
}

// MARK: - Projects Grid

struct DocumentsGrid: View {
    let documents: [Document]
    let columns: [GridItem]
    /// Projects on their way, in the order they will be created.
    let placeholders: [ProjectImportPipeline.PendingProject]
    let onSelect: (Document) -> Void
    let onDelete: (Document) -> Void
    let onOptimize: (Document) -> Void

    #if os(iOS)
    /// ⚠️ RENAME TAP-AWAY (iOS only) — which card is being renamed, shared with every card through the environment. See `HomeRenameTracker` in DocumentCard.swift.
    @State private var renameTracker = HomeRenameTracker()
    #endif

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                // Newest first, like the projects themselves: the next project to be created sits right before the existing cards, so its real card appears where its placeholder was.
                ForEach(placeholders.reversed()) { placeholder in
                    NewProjectPlaceholderCard(name: placeholder.name)
                        .transition(.scale(scale: 0.9).combined(with: .opacity))
                }
                ForEach(documents) { document in
                    DocumentGridItem(
                        document: document,
                        onSelect: onSelect,
                        onDelete: onDelete,
                        onOptimize: onOptimize
                    )
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
                }
            }
            .padding()
            // The placeholders are view state, not a query result, so they need their own animation.
            .animation(.default, value: placeholders)
        }
        // Scrolling the projects puts the keyboard away, which ends a rename (DocumentCardName follows its field's focus).
        .scrollDismissesKeyboard(.immediately)
        #if os(iOS)
        // ⚠️ RENAME TAP-AWAY (iOS only): while a project is being renamed, a tap anywhere in the scroll view that no card claims — between and below the cards, in the margins, past the last row, and the empty part of the navigation bar (its large title passes taps through; checked in the simulator) — ends the rename. Taps on a card are handled by the card's own tap gesture (a child's gesture wins over this one), which ends the rename too instead of opening. The bar's buttons and the search field keep working; focusing the search field moves focus, which ends the rename by itself.
        // Attached to the scroll view, not drawn as a layer on top: a covering layer would swallow the drags that scroll the grid and the taps that place the cursor in the name field. A tap gesture leaves scrolling alone. The scroll view already spans the whole window, under the bars and the home indicator (checked in the simulator: its frame is the full screen), so no extra view is needed to reach past the safe area.
        // Always attached, and the tracker is read only inside the action — not in `body`, not as `isEnabled:` — so starting or ending a rename doesn't re-evaluate the grid.
        // ⚠️ Known, and NOT caused by this: choosing "Rename…" within a second or so of a card's context menu opening can leave the menu frozen on screen above the keyboard (a tap elsewhere clears it). Seen in the iOS 27.2 simulator on a second rename after an earlier one had ended — with this feature removed too (the code as committed before it), so don't go looking for it here.
        // When nothing is being renamed the action does nothing (`endRename` only writes when there is a rename to end).
        // Must stay *before* `renameSuggestionsOverlay()`: the suggestion capsules are drawn by that overlay, and a tap on one has to choose the name, not end the rename.
        .onTapGesture { renameTracker.endRename() }
        .environment(renameTracker)
        #endif
        // The names suggested while a card is being renamed, drawn above the grid — see RenameSuggestions.swift.
        .renameSuggestionsOverlay()
    }
}

struct DocumentGridItem: View {
    let document: Document
    let onSelect: (Document) -> Void
    let onDelete: (Document) -> Void
    let onOptimize: (Document) -> Void

    private let pipeline = ProjectImportPipeline.shared

    var body: some View {
        // Only whether there is an import is read here; its progress is read inside the card's thumbnail, so a page being read doesn't re-evaluate the card.
        let activity = pipeline.activity(for: document)

        DocumentCard(
            document: document,
            activity: activity,
            onOpen: { onSelect(document) },
            onDelete: { onDelete(document) },
            onOptimize: { onOptimize(document) }
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(activity != nil ? "Importing. Activate to open the pages that are ready." : "Activate to open project")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default) {
            onSelect(document)
        }
    }

    private var accessibilityLabel: String {
        let emoji = document.emoji ?? ""
        let emojiPrefix = emoji.isEmpty ? "" : "\(emoji), "
        let pageCount = document.totalPages == 1
            ? String(localized: "1 page")
            : String(localized: "\(document.totalPages) pages")
        // One read of the pages' small columns for both figures (each of `lastModifiedDate` and `completionPercentage` reads the pages on its own).
        let pages = document.lightweightPages()
        let modified = [pages.lazy.map(\.lastModified).max(), document.lastModified, document.createdAt].compactMap { $0 }.max() ?? document.createdAt
        let dateString = modified.formatted(date: .abbreviated, time: .shortened)
        let percentage = document.totalPages > 0 ? Int(Double(pages.count(where: \.isDone)) / Double(document.totalPages) * 100) : 0

        return String(localized: "\(emojiPrefix)\(document.name), \(pageCount), \(percentage.formatted(.percent)) reviewed, last modified \(dateString)", comment: "VoiceOver label for a project card: emoji, name, page count, percent reviewed, last-modified date")
    }
}

struct NewProjectPlaceholderCard: View {
    /// The project's name when it is already known (a PDF waiting for its turn); otherwise "New Project".
    var name: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.gray.opacity(0.1))

                ProgressView()
                    .controlSize(.large)
            }
            .aspectRatio(8.5/11, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            Group {
                if let name {
                    Text(verbatim: name)
                } else {
                    Text("New Project")
                }
            }
            .font(.headline)
            .foregroundStyle(.primary)
            .lineLimit(1)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(name.map { Text("Preparing \($0)", comment: "VoiceOver label for a project that is waiting to be imported; placeholder is the project name") } ?? Text("Preparing new project"))
    }
}

// MARK: - Toolbar

struct AddProjectMenu: View {
    let isPreparingImport: Bool
    let onImportFromPhotos: () -> Void
    let onImportFromFiles: () -> Void

    var body: some View {
        Menu {
            Button("Import from Photos…", systemImage: "photo.on.rectangle") {
                onImportFromPhotos()
            }
            Button("Import from Files…", systemImage: "folder") {
                onImportFromFiles()
            }
        } label: {
            Label("Start Project", systemImage: "plus")
                .labelStyle(.iconOnly)
        }
        .menuIndicator(.hidden)
        .disabled(isPreparingImport)
        .help(isPreparingImport ? "Preparing import" : "Start a new project")
        .accessibilityLabel(isPreparingImport ? "Preparing import" : "Start Project")
        .accessibilityHint(isPreparingImport ? "Import in progress" : "Start a project using imported images from your photos or files")
    }
}

// MARK: - Accessibility Side Effects

/// Isolates the read of `pipeline.progress`
private struct OCRProgressAnnouncer: ViewModifier {
    private let pipeline = ProjectImportPipeline.shared
    @State private var hasAnnouncedHalfway = false

    func body(content: Content) -> some View {
        content
            .onChange(of: pipeline.progress) { oldValue, newValue in
                // Progress dropping means a new import started — re-arm.
                if newValue < oldValue {
                    hasAnnouncedHalfway = false
                }
                // Announce when progress crosses 50%
                if !hasAnnouncedHalfway && oldValue < 0.5 && newValue >= 0.5 {
                    hasAnnouncedHalfway = true
                    AccessibilityNotification.Announcement(String(localized: "Processing is \(50.formatted(.percent)) done.", comment: "VoiceOver announcement when OCR progress passes the halfway point")).post()
                }
            }
    }
}

#Preview("English") {
    HomeView(onDocumentSelected: { _ in })
        .modelContainer(previewContainer())
        .environment(AppRouter.shared)
        .environment(\.locale, Locale(identifier: "en"))
}

#Preview("es-419") {
    HomeView(onDocumentSelected: { _ in })
        .modelContainer(previewContainer())
        .environment(AppRouter.shared)
        .environment(\.locale, Locale(identifier: "es-419"))
}
