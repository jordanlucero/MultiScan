//
//  ImportStatusView.swift
//  MultiScan
//
//  What a project shows about an import that is still running in it. All of it reads an `ImportActivity` (see `ImportActivity.swift`); none of it changes anything.
//
//  - `ImportStatusView` — fills the viewer while "Import Status" is selected: a spinner, which page is being read, and with what.
//  - `ImportStatusRow` — the "Import Status" entry pinned above the page list in the thumbnail sidebar. Deliberately *not* a row of the list: the list is a lazy, reorderable, sectioned stack, and this is neither a page nor reorderable.
//  - `ImportStatusButton` — the same entry as a toolbar button, for the iPhone page grid.
//  - `PageReadingIndicator` — the spinner that sits to the left of a page's label while the page is waiting to be read.
//  - `PageTextStatusView` / `EmptyPageTextView` — what the text panel shows in place of the editor for a page that hasn't been read yet, and for one that was read and had no text.
//  - `engineChoicePrompt()` — the "which model?" question, for whichever view is in front: an alert, or `EngineChoiceSheet` (its own file) when there is more to choose from than the two standard engines.
//

import SwiftUI
import SwiftData

// MARK: - Viewer

/// The Import Status view: what the import is doing right now.
struct ImportStatusView: View {
    let document: Document
    let activity: ImportActivity

    /// "Processing Page 2 of 10…", or what is happening before any page is being read.
    private var headline: String {
        if activity.phase == .adding {
            return String(localized: "Adding pages…")
        }
        if let id = activity.currentPageID,
           let page = document.unwrappedPages.first(where: { $0.persistentModelID == id }) {
            return String(localized: "Processing Page \(page.pageNumber) of \(document.totalPages)…", comment: "Import status: the page being read and the number of pages in the project")
        }
        return String(localized: "Preparing…", comment: "Import status before the first page is being read")
    }

    var body: some View {
        VStack(spacing: 14) {
            ProgressView()
                .controlSize(.large)

            Text(headline)
                .font(.title2)
                .multilineTextAlignment(.center)
                .contentTransition(.numericText())

            Text("Using \(activity.engineName)", comment: "Import status: the OCR engine or model reading the pages")
                .font(.body)
                .foregroundStyle(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.default, value: headline)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Sidebar entry

/// "Import Status", pinned above the page list while the project is being imported into.
struct ImportStatusRow: View {
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Import Status")
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        // Glass, like the filter bar and the "Adding pages…" spinner: it floats over the page list, so thumbnails scrolling underneath must not show through as if it were one of them.
        .glassEffect(isSelected ? .regular.tint(Color.accentColor.opacity(0.3)) : .regular, in: .rect(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 2)
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint("Shows which page is being read")
    }
}

/// "Import Status" as a toolbar button — the iPhone page grid's way back to the status view.
struct ImportStatusButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Import Status")
            }
        }
        .accessibilityHint("Shows which page is being read")
    }
}

// MARK: - Page label indicator

/// The mark beside a page's label while the page hasn't been read: a spinner when an import has it (reading it, or in its queue), an hourglass when nothing is working on it. Nothing at all for a page that has been read.
struct PageReadingIndicator: View {
    let page: Page
    let activity: ImportActivity?

    var body: some View {
        switch ImportActivity.status(of: page, in: activity) {
        case .reading, .queued:
            ProgressView()
                .controlSize(.mini)
                .accessibilityLabel("Being processed")
        case .waiting:
            Image(systemName: "hourglass")
                .imageScale(.small)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Not recognized yet")
        case nil:
            EmptyView()
        }
    }
}

// MARK: - Text panel placeholders

/// In place of the editor for a page that hasn't been read: "Processing…" or "In queue" with a spinner while an import has it, and an offer to read it when nothing does.
struct PageTextStatusView: View {
    let page: Page
    let activity: ImportActivity?
    /// Reads the page now. Offered only when no import is working on it.
    var onRecognize: (() -> Void)?

    var body: some View {
        Group {
            switch ImportActivity.status(of: page, in: activity) {
            case .reading:
                progress(Text("Processing…", comment: "Text panel: this page is being read right now"))
            case .queued:
                progress(Text("In queue", comment: "Text panel: this page is waiting its turn to be read"))
            case .waiting, nil:
                ContentUnavailableView {
                    Label("Not Recognized Yet", systemImage: "hourglass")
                } description: {
                    Text("This page’s text hasn’t been read. If the project is still being imported on another device, it will arrive from there.")
                } actions: {
                    if let onRecognize {
                        Button("Recognize Text", action: onRecognize)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func progress(_ label: Text) -> some View {
        VStack(spacing: 10) {
            ProgressView()
            label
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// In place of the editor for a page that was read and had no text. "Add…" swaps in an empty editor; a page the user empties by hand never comes back here.
struct EmptyPageTextView: View {
    let onAdd: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("No Text", systemImage: "text.page.slash")
        } description: {
            Text("No text was found on this page.")
        } actions: {
            Button("Add…", action: onAdd)
                .accessibilityLabel("Add text")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - "Which model?"

/// Presents the pipeline's pending engine question as an alert: one button per engine, Apple Vision first.
private struct EngineChoicePrompt: ViewModifier {
    /// `false` while something else of this view's is in front (a sheet that asks for itself); the question then belongs to that.
    let isActive: Bool

    private let pipeline = ProjectImportPipeline.shared

    func body(content: Content) -> some View {
        let request = pipeline.engineRequest

        content
            // Apple Vision or Apple Intelligence: two buttons.
            .alert(
                "Choose a Model",
                isPresented: Binding(
                    get: { isActive && pipeline.engineRequest?.presentsSheet == false },
                    set: { presented in
                        guard !presented, let id = request?.id else { return }
                        // A button's action answers first; this only catches an alert that went away some other way.
                        Task {
                            if pipeline.engineRequest?.id == id { pipeline.answerEngineRequest(nil) }
                        }
                    }
                ),
                presenting: request
            ) { request in
                ForEach(request.options) { option in
                    Button(option.title) { pipeline.answerEngineRequest(option) }
                }
            } message: { request in
                // Only a share-sheet import says what it is about; everywhere else the alert follows the import the user just started, on the view they started it from.
                if let subject = request.subject {
                    Text(subject)
                }
            }
            // More than that (a Core AI model, a server's models): the sheet. Closing it any way but with its button keeps Apple Vision's text.
            .sheet(item: Binding(
                get: { isActive && request?.presentsSheet == true ? request : nil },
                set: { newValue in
                    guard newValue == nil, let id = request?.id else { return }
                    Task {
                        if pipeline.engineRequest?.id == id { pipeline.answerEngineRequest(nil) }
                    }
                }
            )) { request in
                EngineChoiceSheet(request: request)
            }
    }
}

extension View {
    /// Asks which model should read an import, when the pipeline wants to know (Settings ▸ OCR Engine ▸ Always ask which model to use): an alert for the two standard engines, `EngineChoiceSheet` when there are more. Attach it to every view that can be frontmost while an import starts.
    func engineChoicePrompt(isActive: Bool = true) -> some View {
        modifier(EngineChoicePrompt(isActive: isActive))
    }
}

// MARK: - Previews

#Preview("Status — reading") {
    let container = previewContainer()
    let document = Document(name: "Sample", totalPages: 10)
    container.mainContext.insert(document)
    let pages = (1...10).map { Page(pending: $0, imageData: nil, originalFileName: "page\($0).jpg") }
    for page in pages { page.document = document }
    document.pages = pages
    try? container.mainContext.save()

    return ImportStatusView(
        document: document,
        activity: ImportActivity(
            documentID: document.persistentModelID,
            isNewProject: true,
            phase: .reading,
            currentPageID: pages[1].persistentModelID,
            completedCount: 1,
            totalCount: 10
        )
    )
    .frame(width: 520, height: 420)
    .modelContainer(container)
}

#Preview("Status — adding pages, with a model") {
    let container = previewContainer()
    let document = Document(name: "Sample", totalPages: 3)
    container.mainContext.insert(document)

    return ImportStatusView(
        document: document,
        activity: ImportActivity(documentID: document.persistentModelID, isNewProject: true, phase: .adding, totalCount: 3, engineName: "qwen3-vl-8b")
    )
    .frame(width: 520, height: 420)
    .modelContainer(container)
}

#Preview("Sidebar entry and toolbar button") {
    VStack(spacing: 16) {
        ImportStatusRow(isSelected: true) {}
        ImportStatusRow(isSelected: false) {}
        ImportStatusButton {}
    }
    .padding()
    .frame(width: 220)
}

#Preview("Text panel — processing, queued, waiting, empty") {
    let container = previewContainer()
    let document = Document(name: "Sample", totalPages: 3)
    container.mainContext.insert(document)
    let pages = (1...3).map { Page(pending: $0, imageData: nil, originalFileName: "page\($0).jpg") }
    for page in pages { page.document = document }
    document.pages = pages
    try? container.mainContext.save()

    let activity = ImportActivity(
        documentID: document.persistentModelID,
        isNewProject: true,
        phase: .reading,
        queuedPageIDs: [pages[0].persistentModelID, pages[1].persistentModelID],
        currentPageID: pages[0].persistentModelID,
        totalCount: 3
    )

    return VStack(spacing: 0) {
        PageTextStatusView(page: pages[0], activity: activity)
        Divider()
        PageTextStatusView(page: pages[1], activity: activity)
        Divider()
        // Not in any import's queue: an interrupted import, or another device's.
        PageTextStatusView(page: pages[2], activity: nil, onRecognize: {})
        Divider()
        EmptyPageTextView {}
    }
    .frame(width: 320, height: 900)
    .modelContainer(container)
}

#Preview("Page label indicators") {
    let container = previewContainer()
    let document = Document(name: "Sample", totalPages: 3)
    container.mainContext.insert(document)
    let pages = (1...3).map { Page(pending: $0, imageData: nil, originalFileName: "page\($0).jpg") }
    for page in pages { page.document = document }
    document.pages = pages
    try? container.mainContext.save()

    let activity = ImportActivity(
        documentID: document.persistentModelID,
        isNewProject: true,
        phase: .reading,
        queuedPageIDs: [pages[0].persistentModelID, pages[1].persistentModelID],
        currentPageID: pages[0].persistentModelID,
        totalCount: 3
    )

    return VStack(alignment: .leading, spacing: 12) {
        ForEach(pages) { page in
            HStack(spacing: 4) {
                // The third page is in nobody's queue.
                PageReadingIndicator(page: page, activity: page.pageNumber == 3 ? nil : activity)
                Text(page.title).font(.caption)
            }
        }
    }
    .padding()
    .modelContainer(container)
}
