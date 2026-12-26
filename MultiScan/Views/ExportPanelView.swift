//
//  ExportPanelView.swift
//  MultiScan
//
//  Print-panel-style export view with preview and options.
//
//  Cache-based export of the text, and **one way out for it: Share…**. The share sheet gives each destination what suits it — text to Messages and Notes, a file named after the project to Files, AirDrop, and Mail — and carries Copy and saving to a file itself (see `ExportShareSheet.swift`). There are no separate Copy and Save As… buttons.
//  The panel also surfaces draft-capture reminders so the user sees what still needs a better scan before the text leaves the app, and says so when pages that haven't been read yet go along without text.
//
//  Beside Share… is an ellipsis with what isn't about text: the project as a file for another copy of MultiScan (`BundleExportMenu`). It goes by the Pages and Projects controls, and by none of the options.
//
//  **Several projects at once.** Opened for a selection of projects on Home (`init(projects:)`), the panel has a **Projects** control at the top of the options: a file for each project, or all of them in one file — in an order that is set right there, each under its name as a heading. Either way every project is exported with the same options. With a file each, the preview shows one of them at a time (the menu in its header says which); Share… hands over all of them.
//
//  **Some pages or all of them.** Opened for a selection of pages ("Export Selected Pages…") the panel exports those — and says so, in a **Pages** control at the top of the options that switches between the selected pages and the whole project. That control is the way back for whoever didn't mean to leave the rest out: nothing has left the app yet, and the preview shows exactly what will. It is also there, set to the whole project, when Export Project… is chosen while pages happen to be selected. With no selection it isn't shown.
//

import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct ExportPanelView: View {
    /// Document to export (enables cache-based export for performance). With several projects, the first of them.
    let document: Document
    /// The pages selected in the page list, when the export can be limited to them. Empty: the panel is about the whole project and offers no choice.
    var selectedPageIDs: [PersistentIdentifier] = []

    @Environment(\.dismiss) private var dismiss

    /// Which pages are exported. Session state of this panel — never a stored preference: leaving pages out of an export is something to choose each time.
    @State private var scope: ExportScope

    /// The projects exported, in the order they go into one file. One project: the ordinary panel. More: a selection on Home.
    @State private var projects: [Document]
    /// Several projects: all in one file, or a file each. Remembered, like the export options.
    @AppStorage(DefaultsKey.exportCombinesProjects) private var combinesProjects = false

    @State private var settings = ExportSettings()
    /// What Share… hands over: one text, or — several projects, a file each — one per project.
    @State private var results: [TextExportResult] = []
    /// Which of several files the preview shows.
    @State private var previewedFile = 0
    /// Pages in `results` that hadn't been read when the text was put together, and so have none in it.
    @State private var unreadPageCount = 0
    /// The text for the current choices is still on its way: from the moment something is changed (not only once the export starts, a little later) until its text is here. `results` still holds the previous text then, and Share… waits, or a page or a reminder just left out would be sent after all.
    @State private var isLoading = false
    /// Since when `isLoading` has been on.
    @State private var loadingSince = ContinuousClock.now
    @State private var exportTask: Task<Void, Never>?
    @State private var debounceTask: Task<Void, Never>?
    /// The pages as they were read last. In an object, because nothing is drawn from it.
    @State private var source = ExportSource()

    init(document: Document, selectedPageIDs: [PersistentIdentifier] = [], startsWithSelection: Bool = false) {
        self.document = document
        self.selectedPageIDs = selectedPageIDs
        _scope = State(initialValue: startsWithSelection && !selectedPageIDs.isEmpty ? .selection : .project)
        _projects = State(initialValue: [document])
    }

    /// An export of several projects together. `projects` must not be empty; the panel opens with them oldest first, the order a document scanned in parts was scanned in.
    ///
    /// Home builds the panel anew whenever its projects change, so one of these can be deleted by now. Such a project goes to the end, unread.
    init(projects: [Document]) {
        let gone = projects.filter { !$0.existsInStore }
        let ordered = ProjectCombiner.defaultOrder(projects.filter { project in !gone.contains { $0 === project } }) + gone
        document = ordered[0]
        _scope = State(initialValue: .project)
        _projects = State(initialValue: ordered)
    }

    private var isSeveralProjects: Bool { projects.count > 1 }

    /// The text in the preview.
    private var exportResult: TextExportResult {
        results.indices.contains(previewedFile) ? results[previewedFile] : results.first ?? .empty
    }

    /// The selected pages that are still in the project.
    private var selectedPageCount: Int {
        guard document.existsInStore else { return 0 }
        let ids = Set(selectedPageIDs)
        return document.unwrappedPages.count { ids.contains($0.persistentModelID) }
    }

    /// What the export is limited to, if anything.
    private var exportedPageIDs: Set<PersistentIdentifier>? {
        scope == .selection && selectedPageCount > 0 ? Set(selectedPageIDs) : nil
    }

    /// How many pages the previewed text holds.
    private var pageCount: Int {
        if isSeveralProjects || !document.existsInStore { return exportResult.pageCount }
        return exportedPageIDs == nil ? document.unwrappedPages.count : selectedPageCount
    }

    /// The Pages control, where there is a choice to make.
    private var scopeChoice: ExportScopeChoice? {
        guard !isSeveralProjects else { return nil }
        let selected = selectedPageCount
        guard selected > 0 else { return nil }
        return ExportScopeChoice(scope: $scope, selectedPageCount: selected, totalPageCount: document.unwrappedPages.count)
    }

    /// The Projects control, for an export of several.
    private var projectChoice: ProjectExportChoice? {
        isSeveralProjects ? ProjectExportChoice(combines: $combinesProjects, projects: $projects) : nil
    }

    /// The names of the files, when there is more than one to look at.
    private var previewFileNames: [String] {
        results.count > 1 ? results.map(\.documentName) : []
    }

    /// Draft illustrations in everything that is exported. With a file per project a reminder says whose page it means (one file of several projects already does).
    private var draftReminders: [String] {
        guard results.count > 1 else { return exportResult.draftReminders }
        return results.flatMap { result in result.draftReminders.map { "\(result.documentName) — \($0)" } }
    }

    private var richTexts: [RichText] {
        results.map(\.richText)
    }

    private var bundleMenu: BundleExportMenu {
        BundleExportMenu(projects: projects.filter(\.isLive), pageIDs: isSeveralProjects ? nil : exportedPageIDs, isPanelLoading: isLoading)
    }

    var body: some View {
        panelContent
            .onAppear { schedulePreviewUpdate(immediate: true) }
            .onChange(of: scope) { schedulePreviewUpdate(immediate: true) }
            .onChange(of: combinesProjects) { schedulePreviewUpdate(immediate: true) }
            .onChange(of: projects.map(\.persistentModelID)) { schedulePreviewUpdate(immediate: true) }
            // The settings reads live in a modifier: reading them here would make every toggle invalidate the (expensive) preview pane as well.
            .modifier(ExportSettingsObserver(settings: settings) { schedulePreviewUpdate() })
            // Core Data's; SwiftData has none. An import that goes on behind the panel, another window or another device has changed something, perhaps these pages.
            .onReceive(NotificationCenter.default.publisher(for: .NSPersistentStoreRemoteChange).receive(on: DispatchQueue.main)) { [source] _ in
                source.forget()
            }
            .onDisappear {
                exportTask?.cancel()
                debounceTask?.cancel()
                source.forget()
            }
    }

    @ViewBuilder
    private var panelContent: some View {
        #if os(iOS)
        // Vertical sheet layout: preview on top, options below, actions in the toolbar
        NavigationStack {
            VStack(spacing: 0) {
                ExportPreviewPane(
                    attributedText: exportResult.attributedText,
                    hasContent: !exportResult.plainText.isEmpty,
                    isLoading: isLoading,
                    pageCount: pageCount,
                    fileNames: previewFileNames,
                    previewedFile: $previewedFile
                )

                Divider()

                ExportOptionsPane(settings: settings, draftReminders: draftReminders, unreadPageCount: unreadPageCount, scopeChoice: scopeChoice, projectChoice: projectChoice)
            }
            .navigationTitle("Export")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("Cancel")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    bundleMenu
                }
                // Share… keeps a shape, and its color, of its own.
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
                ToolbarItem(placement: .primaryAction) {
                    ExportShareButton(richTexts: richTexts) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .disabled(isLoading)
                    .buttonStyle(.glassProminent)
                    .accessibilityLabel("Share exported text")
                }
            }
        }
        #else
        // Print-panel-style layout: preview on the left, options on the right
        HStack(spacing: 0) {
            ExportPreviewPane(
                attributedText: exportResult.attributedText,
                hasContent: !exportResult.plainText.isEmpty,
                isLoading: isLoading,
                pageCount: pageCount,
                fileNames: previewFileNames,
                previewedFile: $previewedFile
            )
            .frame(minWidth: 350, idealWidth: 450)

            Divider()

            ExportOptionsPane(
                settings: settings,
                draftReminders: draftReminders,
                unreadPageCount: unreadPageCount,
                scopeChoice: scopeChoice,
                projectChoice: projectChoice,
                richTexts: richTexts,
                isLoading: isLoading,
                bundleMenu: bundleMenu
            )
            .frame(width: 300)
        }
        #endif
    }

    // MARK: - Logic

    /// Schedule a debounced preview update
    private func schedulePreviewUpdate(immediate: Bool = false) {
        debounceTask?.cancel()
        // An export that is still running is one of the choices before this one, and must not report itself finished.
        exportTask?.cancel()
        if !isLoading { loadingSince = .now }
        isLoading = true

        if immediate {
            runExport()
            return
        }

        // Debounce by 300ms to avoid rapid rebuilds
        debounceTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            runExport()
        }
    }

    /// Run the async export using cache-based TextExporter
    private func runExport() {
        exportTask = Task {
            guard !Task.isCancelled else { return }
            // A project deleted since the panel opened (a change from iCloud) is left out; a deleted model must not be read. The store is asked, because the context may not know yet.
            let existing = projects.filter(\.existsInStore)
            guard !existing.isEmpty else {
                dismiss()
                return
            }

            let pageIDs = isSeveralProjects ? nil : exportedPageIDs
            let options = settings.options
            let pages = source.pages(of: existing, only: pageIDs, options: options)
            let unread = pages.unreadCount
            let exported: [TextExportResult]
            if isSeveralProjects {
                exported = await TextExporter.buildResults(from: pages.inputs, options: options, combined: combinesProjects)
            } else if let input = pages.inputs.first, !input.snapshots.isEmpty {
                exported = [await TextExporter.buildResult(from: input.snapshots, options: options, documentName: input.name)]
            } else {
                exported = [.empty]
            }

            // Cancelled: something has been changed since, and another export is on its way.
            guard !Task.isCancelled else { return }
            isLoading = false
            results = exported
            unreadPageCount = unread
            if !exported.indices.contains(previewedFile) { previewedFile = 0 }
            // Share… was dimmed meanwhile. Only said after a wait: spoken after every switch, it would talk over the one just changed.
            if loadingSince.duration(to: .now) > .seconds(1), exported.contains(where: { !$0.plainText.isEmpty }) {
                AccessibilityNotification.Announcement(String(localized: "Export ready", comment: "VoiceOver announcement in the export panel when the text to share is ready after a wait")).post()
            }
        }
    }

    /// The pages an export of `projects` holds that are still waiting to be read: during an import, or left over from one that was interrupted.
    static func unreadPageCount(in projects: [Document], only pageIDs: Set<PersistentIdentifier>?) -> Int {
        projects.reduce(0) { count, project in
            guard let context = project.modelContext else { return count }
            let id = project.persistentModelID
            let pending = PageRecognitionState.pending.rawValue
            // Written like `Page.isPage(ofProject:)`. Asked of the store: there usually are none, and the pages needn't be looked at for that.
            let unread = FetchDescriptor<Page>(predicate: #Predicate { $0.document != nil && $0.document!.persistentModelID == id && $0.recognitionStateRaw == pending })
            let found = (try? context.fetchIdentifiers(unread)) ?? []
            return count + (pageIDs.map { ids in found.count(where: ids.contains) } ?? found.count)
        }
    }
}

/// The pages an export panel works from, read once and kept while its options are tried out. Reading them looks up every page of the project, on the main actor, and each switch did that twice: 80 ms at 489 pages.
///
/// They are as they were when they were read. So they are forgotten as soon as anything in the store changes, and when another choice of projects or pages is made; the next switch reads them again. The count of unread pages is from the same moment, so that the note about them fits the text.
private final class ExportSource {
    struct Pages {
        var inputs: [TextExporter.ProjectInput]
        var unreadCount: Int
    }

    /// What the kept pages were read for. The illustrations are only read when they are wanted.
    private struct Choice: Equatable {
        var projects: [PersistentIdentifier]
        var pageIDs: Set<PersistentIdentifier>?
        var includesCaptures: Bool
    }

    private var kept: (choice: Choice, pages: Pages)?

    func pages(of projects: [Document], only pageIDs: Set<PersistentIdentifier>?, options: ExportOptions) -> Pages {
        let choice = Choice(projects: projects.map(\.persistentModelID), pageIDs: pageIDs, includesCaptures: options.includeCaptures)
        if let kept, kept.choice == choice { return kept.pages }
        let pages = Pages(
            inputs: projects.map { TextExporter.input(for: $0, options: options, only: pageIDs) },
            unreadCount: ExportPanelView.unreadPageCount(in: projects, only: pageIDs)
        )
        kept = (choice, pages)
        return pages
    }

    func forget() {
        kept = nil
    }
}

// MARK: - Preview Pane

/// Takes the combined text as a class reference (cheap pointer comparison) plus three scalars, so flipping an export option doesn't re-run the TextKit preview.
struct ExportPreviewPane: View {
    let attributedText: NSAttributedString
    let hasContent: Bool
    let isLoading: Bool
    let pageCount: Int
    /// The files of an export of several projects, a file each; empty when there is one text to show.
    var fileNames: [String] = []
    /// Which of `fileNames` is shown.
    var previewedFile: Binding<Int> = .constant(0)

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// One file at a time: the menu says which, and changes it. A project's name can be longer than the panel is wide, and then it is cut in the middle: at its full length it pushed the whole preview past the edges.
    private var fileMenu: some View {
        ViewThatFits(in: .horizontal) {
            filePicker.fixedSize()
            filePicker
        }
    }

    private var filePicker: some View {
        Picker("Previewed file", selection: previewedFile) {
            ForEach(Array(fileNames.enumerated()), id: \.offset) { index, name in
                Text(verbatim: name).tag(index)
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .lineLimit(1)
        .truncationMode(.middle)
    }

    var body: some View {
        let showsFiles = fileNames.count > 1
        // Beside large text the menu would have no room left.
        let hasMenuBelow = dynamicTypeSize.isAccessibilitySize

        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading) {
                // The width goes to the two texts first, then to the menu.
                HStack {
                    Text("Preview")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                        .layoutPriority(2)
                    if showsFiles, !hasMenuBelow { fileMenu.layoutPriority(1) }
                    Spacer()
                    if isLoading {
                        ProgressView()
                            .scaleEffect(0.6)
                            .accessibilityLabel("Preparing export…")
                    }
                    Text(pageCount == 1 ? "1 page" : "\(pageCount) pages", comment: "Page count in export panel")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .layoutPriority(2)
                }
                if showsFiles, hasMenuBelow { fileMenu }
            }
            .padding()

            Divider()

            ZStack {
                RichTextPreview(text: attributedText)
                #if os(macOS)
                    .background(Color(nsColor: .textBackgroundColor))
                #else
                    .background(Color(.secondarySystemBackground))
                #endif

                if isLoading && !hasContent {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Preparing export…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    #if os(macOS)
                    .background(Color(nsColor: .textBackgroundColor))
                    #else
                    .background(Color(.secondarySystemBackground))
                    #endif
                }
            }
        }
    }
}

// MARK: - Options Pane

struct ExportOptionsPane: View {
    @Bindable var settings: ExportSettings
    let draftReminders: [String]
    let unreadPageCount: Int
    /// The choice between the selected pages and the whole project, when the panel has one to offer.
    var scopeChoice: ExportScopeChoice?
    /// A file each or one file for all, when several projects are exported.
    var projectChoice: ProjectExportChoice?
    #if os(macOS)
    let richTexts: [RichText]
    let isLoading: Bool
    let bundleMenu: BundleExportMenu
    #endif

    var body: some View {
        #if os(iOS)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                projectChoice
                scopeChoice
                UnreadPagesNotice(count: unreadPageCount)
                DraftReminderNotice(reminders: draftReminders)
                ExportOptionControls(settings: settings)
            }
            .padding()
        }
        .frame(maxHeight: 360)
        #else
        VStack(alignment: .leading, spacing: 20) {
            Text("Export Options")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    projectChoice
                    scopeChoice
                    UnreadPagesNotice(count: unreadPageCount)
                    DraftReminderNotice(reminders: draftReminders)
                    ExportOptionControls(settings: settings)
                }
            }

            Spacer(minLength: 0)

            ExportActionButtons(richTexts: richTexts, isLoading: isLoading, bundleMenu: bundleMenu)
        }
        .padding()
        #endif
    }
}

/// Which pages an export holds.
enum ExportScope: Hashable {
    /// Only the pages selected in the page list.
    case selection
    /// Every page of the project.
    case project
}

/// **Pages**: the selected pages, or all of them. Shown at the top of the export options whenever pages are selected, so an export that leaves pages out always says so — and can be turned back into an export of the whole project on the spot.
struct ExportScopeChoice: View {
    @Binding var scope: ExportScope
    let selectedPageCount: Int
    let totalPageCount: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Pages")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)

            Picker("Pages", selection: $scope) {
                Text("Selected (\(selectedPageCount))", comment: "Export panel: export only the selected pages; the number is how many").tag(ExportScope.selection)
                Text("All (\(totalPageCount))", comment: "Export panel: export every page of the project; the number is how many").tag(ExportScope.project)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }
}

/// **Projects**: a file for each project, or all of them in one — and, for one file, the order they go in. Shown at the top of the export options when several projects are exported together.
struct ProjectExportChoice: View {
    @Binding var combines: Bool
    @Binding var projects: [Document]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Projects")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)

            Picker("Projects", selection: $combines) {
                Text("\(projects.count) Files", comment: "Export panel: export each selected project as its own file; the number is how many").tag(false)
                Text("One File", comment: "Export panel: export all selected projects together in a single file").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if combines {
                // The order the projects' texts follow one another in.
                ProjectOrderList(projects: $projects)
                    .frame(height: ProjectOrderList.height(forRows: min(projects.count, 5)))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))

                Text("Enable chapter headings to show when projects start.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Says that pages without text are among those exported because they haven't been read yet. The export stays possible: the other pages may be all that is wanted.
struct UnreadPagesNotice: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Label {
                Text(count == 1 ? "1 page hasn’t been read yet and is exported without text." : "\(count) pages haven’t been read yet and are exported without text.", comment: "Export panel notice; the number is how many pages")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                // Only the icon is orange, here and in the notice below: orange text on this background is too pale to read.
                Image(systemName: "hourglass")
                    .foregroundStyle(.orange)
            }
            .font(.subheadline.weight(.semibold))
            .padding(10)
            .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

/// "You flagged N illustrations as drafts" — shown above the options whenever the project has draft captures.
struct DraftReminderNotice: View {
    let reminders: [String]

    var body: some View {
        if !reminders.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Label {
                    Text("\(reminders.count) illustrations are still drafts", comment: "Export panel notice")
                } icon: {
                    Image(systemName: "flag.fill")
                        .foregroundStyle(.orange)
                }
                .font(.subheadline.weight(.semibold))

                // By position: two drafts on one page read the same.
                ForEach(Array(reminders.prefix(6).enumerated()), id: \.offset) { _, reminder in
                    Text(reminder)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if reminders.count > 6 {
                    Text("and \(reminders.count - 6) more", comment: "Export panel: overflow count of draft reminders")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text("Revisit those pages for a higher-quality scan, then recapture the illustration. The exported text lists them at the end.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityElement(children: .combine)
        }
    }
}

/// The toggles and separator picker. Reads only `settings`, so it invalidates on option changes without dragging the preview or the share link along.
struct ExportOptionControls: View {
    @Bindable var settings: ExportSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            // Visual separation toggle
            Toggle("Add visual separation", isOn: $settings.createVisualSeparation)

            // Separator style picker (only shown when visual separation is enabled)
            VStack(alignment: .leading, spacing: 8) {
                Text("Separator Style")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)

                Picker("Separator Style", selection: $settings.separatorStyle) {
                    ForEach(SeparatorStyle.allCases, id: \.self) { style in
                        Text(style.label).tag(style)
                    }
                }
                #if os(iOS)
                .modifier(SegmentsOrMenu(title: "Separator Style", choice: settings.separatorStyle.label))
                #else
                .pickerStyle(.radioGroup)
                #endif
                .labelsHidden()
            }
            .disabled(!settings.createVisualSeparation)
            .opacity(settings.createVisualSeparation ? 1.0 : 0.5)

            // Separator mods (metadata options)
            VStack(alignment: .leading, spacing: 8) {
                Text("Separator Mods")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)

                Toggle("Page number", isOn: $settings.includePageNumber)
                Toggle("Filename", isOn: $settings.includeFilename)
                Toggle("Statistics", isOn: $settings.includeStatistics)
            }
            .disabled(!settings.createVisualSeparation)
            .opacity(settings.createVisualSeparation ? 1.0 : 0.5)

            // Content
            VStack(alignment: .leading, spacing: 8) {
                Text("Content")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)

                Toggle("Chapter headings", isOn: $settings.includeChapterHeadings)
                Toggle("Embed illustrations", isOn: $settings.includeCaptures)
                Toggle("Draft reminders", isOn: $settings.includeDraftReminders)
            }
        }
    }
}

#if os(macOS)
/// Cancel, the ellipsis and Share….
struct ExportActionButtons: View {
    let richTexts: [RichText]
    /// `richTexts` is the text from before the last change; the new one isn't there yet.
    let isLoading: Bool
    let bundleMenu: BundleExportMenu

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack {
            Button("Cancel") {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)

            Spacer()

            bundleMenu

            // The one way out for the text: the share sheet offers the apps, Save As…, and Copy.
            ExportShareButton(richTexts: richTexts) {
                Text("Share…")
            }
            .disabled(isLoading)
            .keyboardShortcut(.defaultAction)
            .help("Share, save, or copy the exported text")
        }
        .padding(.top, 8)
    }
}
#endif

// MARK: - Settings Side Effects

/// Owns the read of the export settings so the panel's body doesn't depend on them — otherwise each toggle invalidates the whole panel.
private struct ExportSettingsObserver: ViewModifier {
    let settings: ExportSettings
    let onChange: () -> Void

    func body(content: Content) -> some View {
        content.onChange(of: settings.options) { onChange() }
    }
}

// MARK: - Previews

private struct ExportPanelPreviewHelper: View {
    let documentName: String
    let locale: String
    let pageTextPrefix: String
    let boldText: String
    let italicText: String
    let regularText: String

    var body: some View {
        let container = previewContainer()

        let document = Document(name: documentName, totalPages: 3)

        (1...3).forEach { i in
            let baseFont = PageTextStyle.storageFont
            let richText = NSMutableAttributedString(
                string: "\(pageTextPrefix) \(i). It contains multiple sentences to demonstrate the export functionality. ",
                attributes: [.font: baseFont]
            )

            richText.append(NSAttributedString(
                string: boldText,
                attributes: [.font: baseFont.applyingTraits(bold: true, italic: false)]
            ))

            richText.append(NSAttributedString(
                string: italicText,
                attributes: [.font: baseFont.applyingTraits(bold: false, italic: true)]
            ))

            richText.append(NSAttributedString(string: regularText, attributes: [.font: baseFont]))

            let page = Page(pageNumber: i, text: "", imageData: nil)
            page.attributedText = richText
            page.originalFileName = locale == "en" ? "page-\(i).jpg" : "pagina-\(i).jpg"
            if i == 2 { page.sectionTitle = locale == "en" ? "Chapter Two" : "Capítulo dos" }
            document.pages?.append(page)
        }

        container.mainContext.insert(document)

        // The English preview is an export of two selected pages; the other one is of the whole project.
        let selected = locale == "en" ? document.unwrappedPages.filter { $0.pageNumber != 2 }.map(\.persistentModelID) : []
        return ExportPanelView(document: document, selectedPageIDs: selected, startsWithSelection: true)
            .modelContainer(container)
            .environment(\.locale, Locale(identifier: locale))
    }
}

#Preview("English") {
    ExportPanelPreviewHelper(
        documentName: "Sample Export Document",
        locale: "en",
        pageTextPrefix: "This is sample text for page",
        boldText: "This text is bold. ",
        italicText: "This text is italic. ",
        regularText: "And this is regular text again."
    )
}

#Preview("es-419") {
    ExportPanelPreviewHelper(
        documentName: "Documento de Exportación de Ejemplo",
        locale: "es-419",
        pageTextPrefix: "Este es el texto de ejemplo para la página",
        boldText: "Este texto es negrita. ",
        italicText: "Este texto es cursiva. ",
        regularText: "Y este es texto regular de nuevo."
    )
}

#if os(iOS)
/// Segments keep their small text at every text size. At the largest a menu takes their place, which grows with it.
///
/// With a label of its own: the one a menu picker makes is as high as one line, and cut a choice of two lines off above and below (iOS 27.3).
private struct SegmentsOrMenu: ViewModifier {
    let title: LocalizedStringKey
    let choice: LocalizedStringResource

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func body(content: Content) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            Menu {
                content.pickerStyle(.inline)
            } label: {
                HStack {
                    Text(choice)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Image(systemName: "chevron.up.chevron.down")
                        .imageScale(.small)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityLabel(title)
            .accessibilityValue(Text(choice))
        } else {
            content.pickerStyle(.segmented)
        }
    }
}
#endif
