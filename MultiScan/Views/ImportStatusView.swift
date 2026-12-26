//
//  ImportStatusView.swift
//  MultiScan
//
//  What a project shows about an import that is still running in it. All of it reads an `ImportActivity` (see `ImportActivity.swift`); none of it changes anything.
//
//  All of it is there for a separation of scans as well (`ImportActivity.Work.separating`), under the name of Smart Separate.
//
//  - `ImportStatusView` — fills the viewer while "Import Status" is selected: a spinner, which page is being read, and with what.
//  - `ImportStatusRow` — the "Import Status" entry pinned above the page list in the thumbnail sidebar. Deliberately *not* a row of the list: the list is a lazy, reorderable, sectioned stack, and this is neither a page nor reorderable.
//  - `ImportStatusButton` — the same entry as a toolbar button, for the iPhone page grid.
//  - `PageReadingIndicator` — the spinner that sits to the left of a page's label while the page is waiting to be read.
//  - `PageTextStatusView` / `EmptyPageTextView` — what the text panel shows in place of the editor for a page that hasn't been read yet, and for one without text.
//  - `engineChoicePrompt()` — the "which model?" question, for whichever view is in front: `EngineChoiceSheet` (its own file).
//

import SwiftUI
import SwiftData

// MARK: - Viewer

/// The Import Status view: what the import is doing right now.
struct ImportStatusView: View {
    let activity: ImportActivity

    /// Which page is being read, or what is happening before any is.
    private var headline: String {
        switch activity.phase {
        case .adding:
            return String(localized: "Adding pages…")
        case .waiting:
            return String(localized: "Waiting for another import to finish…", comment: "Import status: scans are to be separated, and something else is being imported first")
        case .separating:
            // Before the first there is no scan to count.
            guard activity.currentPlace > 0 else { break }
            return String(localized: "Separating Scan \(PageDisplayLabel.numeral(activity.currentPlace)) of \(PageDisplayLabel.numeral(activity.scanCount))…", comment: "Import status: the scan of two pages that is being cut in two, and how many there are")
        case .reading:
            break
        }
        guard activity.currentPageID != nil else {
            return String(localized: "Preparing…", comment: "Import status before the first page is being read")
        }
        return Self.headline(forReading: activity.currentPlace, of: activity.totalCount)
    }

    /// Counts what is being imported, whatever the pages are called: how far the import has got is what one looks here for.
    static func headline(forReading place: Int, of total: Int) -> String {
        String(localized: "Processing Page \(PageDisplayLabel.numeral(place)) of \(PageDisplayLabel.numeral(total))…", comment: "Import status: the page being read and the number of pages in the import")
    }

    var body: some View {
        VStack(spacing: 14) {
            ProgressView()
                .controlSize(.large)

            Text(headline)
                .font(.title2)
                .multilineTextAlignment(.center)
                .contentTransition(.numericText())

            // Nothing is read while scans are cut.
            if let engineName = activity.engineName, activity.phase != .separating, activity.phase != .waiting {
                Text("Using \(engineName)", comment: "Import status: the OCR engine or model reading the pages")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.default, value: headline)
        .accessibilityElement(children: .combine)
        // It changes with every page.
        .accessibilityAddTraits(.updatesFrequently)
    }
}

// MARK: - Sidebar entry

/// "Import Status", pinned above the page list while the project is being imported into.
struct ImportStatusRow: View {
    var work = ImportActivity.Work.importing
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(work.statusTitle)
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
    var work = ImportActivity.Work.importing
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text(work.statusTitle)
            }
        }
        .accessibilityHint("Shows which page is being read")
    }
}

private extension ImportActivity.Work {
    /// What the entry is called.
    var statusTitle: LocalizedStringKey {
        switch self {
        case .importing: "Import Status"
        case .separating: "Smart Separate"
        }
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
                .accessibilityLabel("Not Recognized Yet")
        case nil:
            EmptyView()
        }
    }
}

extension View {
    /// What VoiceOver calls a page in a list: its name, or its place in the import as long as the import is still looking for its number (`ImportActivity.name(of:otherwise:in:)`).
    func spokenPageName(of page: Page, label: PageDisplayLabel, activity: ImportActivity?) -> some View {
        modifier(SpokenPageName(page: page, label: label, activity: activity))
    }
}

/// A type of its own, so that it, and not the cell, is what an import that goes on to the next page re-evaluates.
private struct SpokenPageName: ViewModifier {
    let page: Page
    let label: PageDisplayLabel
    let activity: ImportActivity?

    func body(content: Content) -> some View {
        content.accessibilityLabel(ImportActivity.name(of: page, otherwise: label, in: activity)?.short ?? label.importOrder)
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

/// In place of the editor for a page that has no text, with the reason. "Add…" swaps in an empty editor; a page the user empties by hand never comes back here.
struct EmptyPageTextView: View {
    let page: Page
    /// Reads the page now. Offered where there may be text on it after all.
    var onRecognize: (() -> Void)?
    /// An import is under way in the project, and reading a page has to wait for it.
    var isImporting = false
    let onAdd: () -> Void

    /// Why a page is `PageRecognitionState.empty`. The state doesn't say; what is noted about the reading (`Page.ocrEngine`) does.
    enum Cause: Equatable {
        /// Imported with "Don’t Recognize Text".
        case notAskedFor
        /// Nothing could read it. The reason stands after a colon.
        case unreadable(reason: String)
        /// It was read, and there was nothing on it.
        case blank

        init(provenance: String?) {
            if provenance == OCREngineKind.noTextProvenance {
                self = .notAskedFor
            } else if let reason = provenance.flatMap(RecognitionProblem.failureReason(inProvenance:)) {
                self = .unreadable(reason: reason)
            } else {
                self = .blank
            }
        }
    }

    var body: some View {
        let cause = Cause(provenance: page.ocrEngine)
        ContentUnavailableView {
            Label("No Text", systemImage: "text.page.slash")
        } description: {
            switch cause {
            case .notAskedFor:
                Text("This page was imported without its text.", comment: "Text panel: the page was imported with “Don’t Recognize Text”")
            case .unreadable(let reason):
                Text("This page couldn’t be read: \(reason).", comment: "Text panel: nothing could read the page's text; the placeholder is the reason, e.g. “its image wasn’t available”")
            case .blank:
                Text("No text was found on this page.")
            }
        } actions: {
            if cause != .blank, let onRecognize {
                Button("Recognize Text", action: onRecognize)
                    .disabled(isImporting)
            }
            Button("Add…", action: onAdd)
                .accessibilityLabel("Add text")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - "Which model?"

/// Presents the pipeline's pending engine question: `EngineChoiceSheet`.
private struct EngineChoicePrompt: ViewModifier {
    /// `false` while something else of this view's is in front (a sheet that asks for itself); the question then belongs to that.
    let isActive: Bool

    /// `nil` in previews.
    @Environment(AppRouter.self) private var router: AppRouter?
    @Environment(\.routerWindow) private var window

    private let pipeline = ProjectImportPipeline.shared

    /// One window asks (`AppRouter.dialogWindow`).
    private var asks: Bool { isActive && router?.showsDialogs(in: window) != false }

    func body(content: Content) -> some View {
        let request = pipeline.engineRequest

        content
            // Closing the sheet any way but with its button is no answer.
            .sheet(item: Binding(
                get: { asks ? request : nil },
                set: { newValue in
                    // Taken away because another window asks now, it hasn't been answered.
                    guard newValue == nil, asks, let id = request?.id else { return }
                    // The sheet's own buttons answer first; this only catches one that went away some other way (a swipe, Escape).
                    Task {
                        if pipeline.engineRequest?.id == id { pipeline.dismissEngineRequest() }
                    }
                }
            )) { request in
                EngineChoiceSheet(request: request)
            }
    }
}

extension View {
    /// Asks which model should read an import, when the pipeline wants to know (Settings ▸ OCR Engine ▸ Always ask which model to use, or Option held as the import was started): `EngineChoiceSheet`. Attach it to every view that can be frontmost while an import starts.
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

    let activity = ImportActivity(
        documentID: document.persistentModelID,
        isNewProject: true,
        phase: .reading,
        currentPageID: pages[1].persistentModelID,
        completedCount: 1,
        totalCount: 10
    )
    activity.currentPlace = 2
    return ImportStatusView(activity: activity)
    .frame(width: 520, height: 420)
    .modelContainer(container)
}

#Preview("Status — adding pages, with a model") {
    let container = previewContainer()
    let document = Document(name: "Sample", totalPages: 3)
    container.mainContext.insert(document)

    return ImportStatusView(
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
    let withoutText = Page(pageNumber: 4, text: "", imageData: nil)
    withoutText.ocrEngine = OCREngineKind.noTextProvenance
    let unreadable = Page(pageNumber: 5, text: "", imageData: nil)
    unreadable.ocrEngine = RecognitionProblem.imageUnavailable.failureProvenance
    let blank = Page(pageNumber: 6, text: "", imageData: nil)

    return VStack(spacing: 0) {
        PageTextStatusView(page: pages[0], activity: activity)
        Divider()
        PageTextStatusView(page: pages[1], activity: activity)
        Divider()
        // Not in any import's queue: an interrupted import, or another device's.
        PageTextStatusView(page: pages[2], activity: nil, onRecognize: {})
        Divider()
        EmptyPageTextView(page: withoutText, onRecognize: {}) {}
        Divider()
        EmptyPageTextView(page: unreadable, onRecognize: {}) {}
        Divider()
        EmptyPageTextView(page: blank, onRecognize: {}) {}
    }
    .frame(width: 320, height: 1300)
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
