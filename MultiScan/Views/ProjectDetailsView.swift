//
//  ProjectDetailsView.swift
//  MultiScan
//
//  Project Options ▸ Project Details: the project's name, which can be changed here, its dates and figures (`ProjectDetails`), and what can be done with the project as a whole: saving it as a bundle file, and making its images smaller.
//

import Combine
import CoreData
import SwiftData
import SwiftUI

struct ProjectDetailsView: View {
    let document: Document

    @State private var details: ProjectDetails?
    @State private var asksToOptimize = false

    /// Core Data's; SwiftData has none. Posted for every change to the store, this device's own saves included, and an import makes many.
    private static let storeChanges = NotificationCenter.default.publisher(for: .NSPersistentStoreRemoteChange)
        .throttle(for: .seconds(1), scheduler: DispatchQueue.main, latest: true)

    var body: some View {
        Form {
            // Another device can delete the project while this is up.
            if document.isLive {
                Section {
                    ProjectNameField(document: document)
                    LabeledContent("Created") { date(document.createdAt) }
                    LabeledContent("Last Edited") { date(lastEdited) }
                    LabeledContent("Size", value: document.formattedStorageSize)
                }
                Section { figures }
                actions
            }
        }
        .formStyle(.grouped)
        .task { await look() }
        .onReceive(Self.storeChanges) { _ in Task { await look() } }
        .optimizeImagesConfirmation(isPresented: $asksToOptimize) { ImageOptimizer.shared.optimize([document]) }
    }

    private func look() async {
        guard document.isLive, let container = document.modelContext?.container,
              let found = await ProjectDetails.load(ofProject: document.persistentModelID, in: container), found != details else { return }
        details = found
    }

    private func date(_ date: Date) -> Text {
        Text(date, format: .dateTime.month(.wide).day().year().hour().minute())
    }

    /// The same as `Document.lastModifiedDate`, which would look for the newest page each time this is drawn.
    private var lastEdited: Date {
        [details?.newestPageDate, document.lastModified, document.createdAt].compactMap(\.self).max() ?? document.createdAt
    }

    // MARK: Figures

    @ViewBuilder
    private var figures: some View {
        // The size of the project, which can be ahead of the pages that are here (an import, a download).
        let total = document.totalPages
        let details = details ?? ProjectDetails()
        LabeledContent("Pages", value: total, format: .number)
        LabeledContent("Reviewed") {
            Text("\(details.reviewedCount) of \(total) (\(Document.percentReviewed(details.reviewedCount, of: total), format: .percent))", comment: "Project Details: how many of a project's pages are reviewed, e.g. 12 of 40 (30%)")
                .monospacedDigit()
        }
        LabeledContent("Chapters", value: details.chapterCount, format: .number)
        LabeledContent("Illustrations", value: details.illustrationCount, format: .number)
        LabeledContent("Separated Scans", value: details.separatedScanCount, format: .number)
        // Only where there are any: nearly always there are none.
        if details.unreadCount > 0 {
            LabeledContent("Not Recognized Yet", value: details.unreadCount, format: .number)
        }
        if details.emptyCount > 0 {
            LabeledContent("Without Text", value: details.emptyCount, format: .number)
        }
        LabeledContent("Page Numbers") {
            if document.usesDetectedPageNumbers {
                Text("Detected", comment: "Project Details: the project's pages are called by the numbers found on them")
            } else if document.printedNumberingData != nil {
                Text("Set by hand", comment: "Project Details: someone has said how the project's pages are numbered")
            } else {
                Text("Project order", comment: "Project Details: the project's pages are called by their place in it")
            }
        }
    }

    // MARK: Actions

    @ViewBuilder
    private var actions: some View {
        let isBusy = ProjectImportPipeline.shared.hasImportWork(document)
        let isOptimizing = ImageOptimizer.shared.isOptimizing(document)
        Section {
            BundleExportButton(document: document)
                .disabled(isBusy)
        }
        Section {
            HStack {
                Button("Optimize Images…") { asksToOptimize = true }
                    .disabled(isBusy || isOptimizing)
                if isOptimizing {
                    Spacer()
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Optimizing images")
                }
            }
        }
    }
}

/// What is in the name field. A project can be renamed on Home, by a suggestion or on another device while the field has the insertion point, as it has from the moment a Mac window opens: only what someone has typed here is the project's name afterwards, and not the old one.
nonisolated struct ProjectNameDraft {
    var text = ""
    /// The project's name as the field knows it.
    private(set) var known = ""

    var isTyped: Bool { text != known }

    /// The project is called `name` now. What is being typed stays.
    mutating func follow(_ name: String) {
        if !isTyped { text = name }
        known = name
    }

    /// The typing has ended.
    @MainActor
    mutating func commit(to document: Document) {
        guard document.isLive else { return }
        if isTyped { document.rename(to: text) }
        // Emptied, or with spaces around it: the field shows what the project is called.
        (text, known) = (document.name, document.name)
    }
}

/// The project's name, to be typed over. It is the project's when the typing ends: with Return, by going somewhere else, when the pane goes away, or when the app quits.
///
/// A Mac window gives the keyboard to its first text field, so the name is selected when the window opens on this pane. That is fine, by decision: it stays a field, and not a name with a Rename… button.
private struct ProjectNameField: View {
    let document: Document

    @State private var draft = ProjectNameDraft()
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField("Name", text: $draft.text)
            .focused($isFocused)
            .onSubmit(commit)
            .onChange(of: isFocused) { _, isFocused in
                if !isFocused { commit() }
            }
            .onChange(of: document.name, initial: true) { _, newName in draft.follow(newName) }
            .onDisappear(perform: commit)
            #if os(macOS)
            .onReceive(NotificationCenter.default.publisher(for: QuitGuard.saveEverything)) { _ in commit() }
            #endif
    }

    private func commit() {
        draft.commit(to: document)
    }
}
