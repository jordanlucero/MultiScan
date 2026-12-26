//
//  SmartSeparateSettingsView.swift
//  MultiScan
//
//  Project Options ▸ Smart Separate: finds the scans of a finished project that show two facing pages, and separates them.
//
//  `SmartSeparateModel` looks for them as soon as the pane is there, which changes nothing, and starts over when the project's scans have changed. Nothing is separated before the user says so: the text of these pages is replaced with a reading of each half (`PageSeparationService`), and the pane says that, counting the pages whose text was edited or reviewed. Scans that couldn't be looked at (their image hasn't arrived from iCloud, or can't be read) are counted and named as such, never as scans without two pages.
//
//  The separating is the pipeline's (`ProjectImportPipeline.startSeparating`) and needs neither the pane nor the project to be open. Whoever comes back to the pane finds it at work, or finds what is left to separate.
//
//  One page whose scan isn't found here is separated from its own menu, along a line drawn by hand (`OriginalScanView`).
//

import SwiftUI
import SwiftData

@Observable
final class SmartSeparateModel {
    enum Phase: Equatable {
        case idle
        /// Looking for two-page scans.
        case scanning(done: Int, total: Int)
        /// Found some; waiting for the user.
        case found
        /// Found none.
        case nothingFound
    }

    private(set) var phase: Phase = .idle
    private(set) var candidates: [SeparationCandidate] = []
    /// How many scans couldn't be looked at, and how many could.
    private(set) var uncheckedCount = 0
    private(set) var checkedCount = 0
    /// What came of the last separation started here. Shown until the next one.
    private(set) var lastResult: ProjectImportPipeline.SeparationResult?

    /// Whether somebody is looking at the pane. Who isn't is told on Home about what went wrong.
    @ObservationIgnored var isOnScreen = false

    @ObservationIgnored private let pipeline: ProjectImportPipeline
    /// Looks at one page. Tests have their own answer.
    @ObservationIgnored private let look: (Page) async throws -> SeparationCandidate?

    init(pipeline: ProjectImportPipeline = .shared, look: @escaping (Page) async throws -> SeparationCandidate? = { try await PageSeparationService.candidate(for: $0) }) {
        self.pipeline = pipeline
        self.look = look
    }

    /// Looks at every whole scan of the project. Ends early when the task it runs in is cancelled, and leaves the result to the search that has taken its place.
    func search(in document: Document) async {
        candidates = []
        uncheckedCount = 0
        checkedCount = 0
        guard document.existsInStore else {
            phase = .idle
            return
        }
        let pages = document.sortedPages.filter(PageSeparationService.canSeparate)
        phase = .scanning(done: 0, total: pages.count)

        var found: [SeparationCandidate] = []
        var unchecked = 0
        for (index, page) in pages.enumerated() {
            // The project can be deleted from another window (or by Shortcuts) while this looks through it; a deleted model must not be read.
            guard !Task.isCancelled, document.isLive else { return }
            if page.isLive {
                do {
                    if let candidate = try await look(page) { found.append(candidate) }
                } catch {
                    unchecked += 1
                }
            }
            guard !Task.isCancelled else { return }
            phase = .scanning(done: index + 1, total: pages.count)
        }
        candidates = found
        uncheckedCount = unchecked
        checkedCount = pages.count - unchecked
        phase = found.isEmpty ? .nothingFound : .found
    }

    /// Nobody is looking any more: what was found may not be so by the next time.
    func forget() {
        phase = .idle
        candidates = []
    }

    /// The candidates whose text someone has worked on. Asked now, and not when they were found: the project can be edited meanwhile.
    func editedCount(in document: Document) -> Int {
        guard document.isLive else { return 0 }
        let ids = Set(candidates.map(\.pageID))
        return document.unwrappedPages.count { ids.contains($0.persistentModelID) && $0.hasBeenEditedOrReviewed }
    }

    /// Separates every scan that was found.
    func separate(in document: Document, engine: EngineChoice? = nil) {
        guard phase == .found, let task = pipeline.startSeparating(candidates, in: document, engine: engine) else { return }
        let name = document.name
        forget()
        lastResult = nil
        Task {
            let result = await task.value
            lastResult = result
            if !isOnScreen { pipeline.report(result, projectName: name) }
        }
    }
}

struct SmartSeparateSettingsView: View {
    let document: Document
    let model: SmartSeparateModel

    private let pipeline = ProjectImportPipeline.shared
    /// Pages of the project are still in iCloud, and the user is asked whether to go on.
    @State private var asksAboutIncompleteProject = false

    /// The phases that end a wait with something to read.
    private enum Outcome: Hashable { case found, nothingFound }
    @AccessibilityFocusState private var focusedOutcome: Outcome?

    private var outcome: Outcome? {
        switch model.phase {
        case .found: .found
        case .nothingFound: .nothingFound
        case .idle, .scanning: nil
        }
    }

    /// What a search is about. Another one begins when the project has other scans, or its pages are free again.
    private struct Search: Equatable {
        var isBusy: Bool
        var scans: Set<PersistentIdentifier>
    }

    private var search: Search {
        let isBusy = !document.isLive || pipeline.hasImportWork(document) || pipeline.isRunningPageOperation(in: document)
        return Search(isBusy: isBusy, scans: isBusy ? [] : Set(document.unwrappedPages.filter(PageSeparationService.canSeparate).map(\.persistentModelID)))
    }

    var body: some View {
        let activity = pipeline.activity(for: document)
        Form {
            Section {
                if let activity, activity.work == .separating {
                    SeparationProgress(activity: activity) { pipeline.stopSeparating(in: document) }
                } else if pipeline.hasImportWork(document) {
                    Text("Pages are being added to this project. Smart Separate is available when that has finished.")
                } else if pipeline.isRunningPageOperation(in: document) {
                    Text("Pages are being read or rejoined right now. Please try again when finished.", comment: "Why pages can't be separated, read again or rejoined at the moment")
                } else if document.isLive {
                    searchResult
                }
            }
        }
        .formStyle(.grouped)
        .task(id: search) {
            guard !search.isBusy else { return model.forget() }
            await model.search(in: document)
        }
        .onAppear { model.isOnScreen = true }
        .onDisappear {
            model.isOnScreen = false
            model.forget()
        }
        // VoiceOver was waiting for the search to end: it goes to what there is to read, and so says it. A moment later, because the text is only being put in.
        .onChange(of: outcome) { _, outcome in
            guard let outcome else { return }
            Task {
                try? await Task.sleep(for: .milliseconds(100))
                if self.outcome == outcome { focusedOutcome = outcome }
            }
        }
        .alert("Some Pages Haven’t Arrived Yet", isPresented: $asksAboutIncompleteProject) {
            Button("Change Anyway", role: .destructive) { model.separate(in: document) }
            Button("Cancel", role: .cancel) {}
        } message: {
            IncompleteProjectMessage(isSyncing: AppModelContainer.isSyncing)
        }
    }

    // MARK: What was found

    @ViewBuilder
    private var searchResult: some View {
        if let result = model.lastResult { lastResult(result) }
        switch model.phase {
        case .idle:
            // Until the search begins.
            Text("Looking for scans that show two pages…")
                .foregroundStyle(.secondary)
        case .scanning(let done, let total):
            ProgressView(value: Double(done), total: Double(max(total, 1))) {
                Text("Looking for scans that show two pages…")
            }
        case .found:
            foundMessage
            uncheckedMessage
            HStack {
                Spacer()
                Button(model.candidates.count == 1 ? "Separate" : "Separate \(model.candidates.count) Scans", action: separate)
                    .buttonStyle(.borderedProminent)
            }
        case .nothingFound:
            if model.checkedCount == 0, model.uncheckedCount > 0 {
                uncheckedMessage
                    .accessibilityFocused($focusedOutcome, equals: .nothingFound)
            } else {
                Text(model.uncheckedCount == 0
                     ? "No scans in this project show two facing pages."
                     : "None of the other scans in this project show two facing pages.")
                    .accessibilityFocused($focusedOutcome, equals: .nothingFound)
                uncheckedMessage
            }
        }
    }

    /// Asks first when pages of the project haven't arrived from iCloud, for the reason given at `NavigationState.mayChangePages`.
    private func separate() {
        if AppModelContainer.hasBeenMirrored {
            document.refetch()
            if document.isAwaitingCloudData {
                asksAboutIncompleteProject = true
                return
            }
        }
        model.separate(in: document)
    }

    @ViewBuilder
    private func lastResult(_ result: ProjectImportPipeline.SeparationResult) -> some View {
        if result.separatedCount > 0 {
            Label("Separated \(result.separatedCount) scans into two pages each.", systemImage: "checkmark.circle")
        }
        if let problem = result.problem {
            Label {
                VStack(alignment: .leading, spacing: 4) {
                    Text(result.separatedCount < result.scanCount ? "Some scans couldn’t be separated." : "The new pages couldn’t be saved.")
                    Text(problem)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                WarningSymbol()
            }
        }
    }

    /// Says how many scans couldn't be looked at, if any.
    @ViewBuilder
    private var uncheckedMessage: some View {
        if model.uncheckedCount == 1 {
            Text("One scan couldn’t be checked. Its image isn’t available or can’t be read.")
                .foregroundStyle(.secondary)
        } else if model.uncheckedCount > 1 {
            Text("\(model.uncheckedCount) scans couldn’t be checked. Their images aren’t available or can’t be read.")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var foundMessage: some View {
        let count = model.candidates.count
        let edited = model.editedCount(in: document)
        VStack(alignment: .leading, spacing: 4) {
            if count == 1, let only = model.candidates.first {
                let page = document.unwrappedPages.first { $0.persistentModelID == only.pageID }
                Text("\(page?.displayLabel.short ?? "") shows two facing pages.", comment: "Smart Separate; the placeholder is what the page is called, e.g. “Page 12”")
                    .accessibilityFocused($focusedOutcome, equals: .found)
            } else {
                Text("\(count) scans show two facing pages.")
                    .accessibilityFocused($focusedOutcome, equals: .found)
            }
            Text(count == 1
                 ? "It becomes two pages that share the original scan, and the text of each is read again."
                 : "Each becomes two pages that share the original scan, and the text of each new page is read again.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        if edited > 0 {
            Label {
                Text(count == 1
                     ? "This page has been edited or reviewed. Its current text will be replaced."
                     : "\(edited) of them have been edited or reviewed. Their current text will be replaced.")
            } icon: {
                WarningSymbol()
            }
        }
    }
}

/// The symbol alone: orange text can hardly be read on a light background.
struct WarningSymbol: View {
    var body: some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
    }
}

/// How far a separation has got. A view of its own, so that it, and not the pane, is what every page that is read re-evaluates.
private struct SeparationProgress: View {
    let activity: ImportActivity
    let stop: () -> Void

    @State private var isStopping = false

    var body: some View {
        switch activity.phase {
        case .waiting, .adding:
            ProgressView(value: 0) { Text("Waiting for another import to finish…") }
        case .separating:
            ProgressView(value: Double(activity.currentPlace), total: Double(max(activity.scanCount, 1))) {
                Text("Separating scans…")
            }
        case .reading:
            ProgressView(value: activity.fraction) {
                Text(ImportStatusView.headline(forReading: max(activity.currentPlace, 1), of: activity.totalCount))
                    .monospacedDigit()
            }
        }
        Text("You can close Project Options. MultiScan goes on by itself.")
            .font(.callout)
            .foregroundStyle(.secondary)
        HStack {
            Spacer()
            Button("Stop") {
                isStopping = true
                stop()
            }
            .disabled(isStopping)
            .help("Scans already separated stay separated. Pages that haven’t been read stay without text.")
            .accessibilityHint("Scans already separated stay separated. Pages that haven’t been read stay without text.")
        }
    }
}
