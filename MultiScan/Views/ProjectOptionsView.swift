//
//  ProjectOptionsView.swift
//  MultiScan
//
//  Project Options: what belongs to one project as a whole, in panes with a sidebar like Settings (SettingsView.swift). File ▸ Project Options… (in a project, and on Home while one project is selected), a project's card on Home, the iOS overflow menu, and "Page Numbering…" in a page's menu, which opens it on that pane.
//
//  Panes: Project Details (`ProjectDetailsView`), Page Numbering (`PageNumberingSettingsView`) and Smart Separate (`SmartSeparateSettingsView`).
//
//  ## A window on the Mac, a sheet on iPhone and iPad
//  As with Settings. The Mac's is a window for each project (`ProjectOptionsWindow`), beside the project's own: the project goes on being used and edited while it is open, and it stays open when the project is closed. So nothing in a pane may take the pages for settled, and the window lets go of a project that is about to be deleted (`AppRouter.closeWindows`), or that another device has deleted. The iOS sheet goes with the review view it belongs to, or is Home's.
//
//  ## Leaving
//  Nothing is lost by closing it, and nothing is asked: the panes save what is changed in them, and Smart Separate goes on without it.
//

import SwiftData
import SwiftUI

enum ProjectOptionsPane: String, CaseIterable, Identifiable {
    case details
    case pageNumbering
    case smartSeparate

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .details: String(localized: "Project Details")
        case .pageNumbering: String(localized: "Page Numbering")
        case .smartSeparate: String(localized: "Smart Separate")
        }
    }

    var icon: String {
        switch self {
        case .details: "info.circle"
        case .pageNumbering: "list.number"
        case .smartSeparate: "rectangle.split.2x1"
        }
    }
}

/// What the panes of one project have between them, kept for as long as Project Options is open.
@Observable
final class ProjectOptionsModel {
    let document: Document
    let numbering: PageNumberingEditor
    let smartSeparate = SmartSeparateModel()

    init(document: Document) {
        self.document = document
        numbering = PageNumberingEditor(document: document)
    }
}

private struct ProjectOptionsPaneView: View {
    let pane: ProjectOptionsPane
    let model: ProjectOptionsModel

    var body: some View {
        switch pane {
        case .details:
            ProjectDetailsView(document: model.document)
        case .pageNumbering:
            PageNumberingSettingsView(document: model.document, editor: model.numbering)
        case .smartSeparate:
            SmartSeparateSettingsView(document: model.document, model: model.smartSeparate)
        }
    }
}

/// In the toolbar while Page Numbering is on screen.
private struct ResetNumberingButton: View {
    let editor: PageNumberingEditor

    var body: some View {
        Button("Reset") { editor.reset() }
            .disabled(!editor.canReset)
            .help("Go back to the numbering from when Project Options was opened")
    }
}

#if os(macOS)
// MARK: - macOS window

/// The scene is in `MultiScanApp`: a window for each project, by its `uuid`.
@Observable
final class ProjectOptionsWindow {
    static let id = "projectOptions"
    static let shared = ProjectOptionsWindow()

    /// The pane someone asked for, by project, until the project's window has taken it. (`openWindow` hands over the project and nothing else, and for a window that is open already it only brings that forward.)
    fileprivate var requestedPanes: [UUID: ProjectOptionsPane] = [:]

    /// Opens a project's options, or brings them forward.
    /// - Parameter pane: `nil` is the pane that is there, or that was chosen last.
    static func open(_ document: Document, pane: ProjectOptionsPane?, with openWindow: OpenWindowAction) {
        guard let uuid = document.uuid else { return }
        if let pane { shared.requestedPanes[uuid] = pane }
        openWindow(id: id, value: uuid)
    }
}

/// The window's content: finds the project, and closes the window when there is none (any more).
struct ProjectOptionsWindowView: View {
    let projectID: UUID?

    @Environment(\.dismiss) private var dismiss
    @ProjectsInStore private var projects
    /// This window, to the router (`AppRouter.optionsWindow(_:isAbout:)`).
    @State private var windowID = UUID()

    private let router = AppRouter.shared
    private let library = LibraryStatus.shared

    private var document: Document? {
        guard let projectID, !router.closingProjects.contains(projectID),
              // "Update Required" is all there is to see then.
              library.newerVersion == nil else { return nil }
        return projects.projects.first { $0.isLive && $0.uuid == projectID }
    }

    var body: some View {
        let document = document
        ZStack {
            if let document {
                ProjectOptionsView(document: document)
                    .id(document.persistentModelID)
            } else {
                Color.clear
            }
        }
        // "Which model?", for Smart Separate, when no other window is there to ask (`AppRouter.dialogWindow`).
        .engineChoicePrompt()
        .environment(\.routerWindow, windowID)
        .environment(router)
        .onChange(of: document?.uuid, initial: true) { _, uuid in
            router.optionsWindow(windowID, isAbout: uuid)
            if uuid == nil { dismiss() }
        }
        .onDisappear { router.optionsWindow(windowID, isAbout: nil) }
    }
}

struct ProjectOptionsView: View {
    @State private var model: ProjectOptionsModel
    @State private var pane: ProjectOptionsPane
    /// Where the next window begins.
    @AppStorage(DefaultsKey.projectOptionsPane) private var lastPane = ProjectOptionsPane.details.rawValue

    private let requests = ProjectOptionsWindow.shared

    init(document: Document) {
        _model = State(initialValue: ProjectOptionsModel(document: document))
        let last = UserDefaults.standard.string(forKey: DefaultsKey.projectOptionsPane).flatMap(ProjectOptionsPane.init)
        _pane = State(initialValue: last ?? .details)
    }

    var body: some View {
        let requested = model.document.uuid.flatMap { requests.requestedPanes[$0] }
        NavigationSplitView {
            List(ProjectOptionsPane.allCases, selection: $pane) { pane in
                Label(pane.displayName, systemImage: pane.icon)
                    .tag(pane)
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 220)
        } detail: {
            ProjectOptionsPaneView(pane: pane, model: model)
                .toolbar {
                    if pane == .pageNumbering {
                        ToolbarItem(placement: .primaryAction) { ResetNumberingButton(editor: model.numbering) }
                    }
                }
        }
        .navigationTitle(pane.displayName)
        .navigationSubtitle(model.document.name)
        .onChange(of: requested, initial: true) { _, requested in
            guard let requested, let uuid = model.document.uuid else { return }
            pane = requested
            requests.requestedPanes[uuid] = nil
        }
        .onChange(of: pane) { _, pane in lastPane = pane.rawValue }
        // As the Settings window: see SettingsView.swift.
        .windowMinimizeBehavior(.disabled)
        .windowResizeBehavior(.disabled)
    }
}
#else
// MARK: - iOS / iPadOS sheet

/// What the review view presents: Project Options, on a pane or on the list of them.
struct ProjectOptionsRequest: Identifiable {
    let id = UUID()
    let pane: ProjectOptionsPane?
}

struct ProjectOptionsSheetView: View {
    @State private var model: ProjectOptionsModel
    @State private var path: [ProjectOptionsPane]
    @Environment(\.dismiss) private var dismiss

    init(document: Document, pane: ProjectOptionsPane?) {
        _model = State(initialValue: ProjectOptionsModel(document: document))
        _path = State(initialValue: pane.map { [$0] } ?? [])
    }

    var body: some View {
        NavigationStack(path: $path) {
            List(ProjectOptionsPane.allCases) { pane in
                NavigationLink(value: pane) {
                    Label(pane.displayName, systemImage: pane.icon)
                }
            }
            .navigationTitle("Project Options")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { doneItem }
            .navigationDestination(for: ProjectOptionsPane.self) { pane in
                ProjectOptionsPaneView(pane: pane, model: model)
                    .navigationTitle(pane.displayName)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        if pane == .pageNumbering {
                            ToolbarItem(placement: .topBarTrailing) { ResetNumberingButton(editor: model.numbering) }
                        }
                        doneItem
                    }
            }
        }
        // "Which model?", when the one that is to read the new pages doesn't answer. The review view can't ask while this is up.
        .engineChoicePrompt()
    }

    private var doneItem: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button {
                dismiss()
            } label: {
                Label("Done", systemImage: "checkmark")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.glassProminent)
        }
    }
}
#endif

// MARK: - Previews

#if DEBUG
/// A project with something in every pane: chapters, reviewed pages, printed numbers, and two scans of facing pages whose layout says so.
private enum ProjectOptionsPreview {
    static func document(in container: ModelContainer) -> Document {
        let document = Document(name: "Field Notes, Winter 1911", totalPages: 12)
        document.cachedStorageBytes = 148_300_000
        document.createdAt = Date(timeIntervalSinceNow: -40 * 86_400)
        container.mainContext.insert(document)
        let lines = [0.06, 0.56].flatMap { x in
            (0..<15).map { VisionDocumentLayout.Line(text: "line", box: NormalizedBox(x: x, y: 0.1 + Double($0) * 0.04, width: 0.38, height: 0.03)) }
        }
        let paragraph = VisionDocumentLayout.Paragraph(text: "text", box: NormalizedBox(x: 0.06, y: 0.1, width: 0.88, height: 0.6), lines: lines)
        let spread = VisionDocumentLayout(imageWidth: 2400, imageHeight: 1650, transcript: "", title: nil, paragraphs: [paragraph], tables: [], lists: [], languages: [])
        let single = VisionDocumentLayout(imageWidth: 1650, imageHeight: 2400, transcript: "", title: nil, paragraphs: [], tables: [], lists: [], languages: [])
        for number in 1...12 {
            let page = Page(pageNumber: number, text: "Page \(number)", imageData: nil, visionLayoutData: (number == 4 || number == 7 ? spread : single).encoded())
            page.isDone = number < 5 || number == 7
            if number == 3 || number == 9 { page.sectionTitle = "Chapter" }
            page.document = document
            document.pages?.append(page)
        }
        document.printedNumbering = ResolvedPrintedNumbering.simple(startPage: 3, startValue: 1, frontMatter: .roman).anchored(to: document.sortedPages)
        try? container.mainContext.save()
        return document
    }
}

private struct ProjectOptionsPanePreview: View {
    @State private var container = previewContainer()
    @State private var model: ProjectOptionsModel?
    let pane: ProjectOptionsPane

    var body: some View {
        ZStack {
            if let model { ProjectOptionsPaneView(pane: pane, model: model) }
        }
        .modelContainer(container)
        .onAppear { model = ProjectOptionsModel(document: ProjectOptionsPreview.document(in: container)) }
        #if os(macOS)
        .frame(width: 480, height: 600)
        #endif
    }
}

#Preview("Project Options") {
    let container = previewContainer()
    let document = ProjectOptionsPreview.document(in: container)
    #if os(macOS)
    ProjectOptionsView(document: document)
        .frame(width: 680, height: 480)
        .modelContainer(container)
    #else
    ProjectOptionsSheetView(document: document, pane: nil)
        .modelContainer(container)
        .environment(AppRouter.shared)
    #endif
}

#Preview("Project Details") { ProjectOptionsPanePreview(pane: .details) }
#Preview("Page Numbering") { ProjectOptionsPanePreview(pane: .pageNumbering) }
#Preview("Smart Separate") { ProjectOptionsPanePreview(pane: .smartSeparate) }
#endif
