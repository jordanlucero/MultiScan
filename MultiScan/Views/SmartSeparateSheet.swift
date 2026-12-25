//
//  SmartSeparateSheet.swift
//  MultiScan
//
//  Smart Separate after import: the one sheet behind "Separate into Two Pages…" (a page) and "Smart Separate Pages…" (the whole project).
//
//  `SmartSeparateModel` runs the flow — look for two-page scans, show what was found, separate on confirmation — and `SmartSeparateSheet` displays whichever phase it is in. Nothing is changed before the user confirms: separating replaces the text of the pages involved with a fresh reading of each half (see `PageSeparationService`), and the sheet says so, counting the pages whose text was edited or reviewed. Scans that couldn't be looked at (their image hasn't arrived from iCloud, or can't be read) are counted and named as such, never as scans without two pages.
//
//  `ReviewView` owns the model, presents the sheet, and sets `onPageSeparated` to keep navigation on the page being viewed and rebuild its text editor when that page was one of those separated.
//

import SwiftUI
import SwiftData

@Observable
final class SmartSeparateModel {
    enum Scope: Equatable {
        case page(PersistentIdentifier)
        case project
    }

    enum Phase: Equatable {
        case idle
        /// Looking for two-page scans.
        case scanning(done: Int, total: Int)
        /// Found some; waiting for the user.
        case found
        /// Found none.
        case nothingFound
        case separating(done: Int, total: Int)
        case failed(String)
    }

    /// Drives the sheet.
    var isPresented = false
    private(set) var phase: Phase = .idle
    private(set) var scope: Scope = .project
    private(set) var candidates: [SeparationCandidate] = []
    /// How many scans couldn't be looked at, and how many could.
    private(set) var uncheckedCount = 0
    private(set) var checkedCount = 0
    /// Stop was pressed: the sheet closes as soon as the page being read is done.
    private(set) var isStopping = false

    /// Called on the main actor right after each page is separated — in the same turn as the model change, before SwiftUI draws — with the ID of the page that was split (it kept its identity as the first page of its pair). The review view uses it to keep navigation on the same page (every later page was just renumbered) and to rebuild the editor when the page on screen was the one split.
    @ObservationIgnored var onPageSeparated: ((PersistentIdentifier) -> Void)?

    @ObservationIgnored private var document: Document?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// What VoiceOver is told once the sheet is gone (`sheetDidClose`).
    @ObservationIgnored private var closingAnnouncement: String?

    var editedCandidateCount: Int {
        candidates.filter(\.wasEditedOrReviewed).count
    }

    /// Whether the flow is about one page (so the "nothing found" phase can offer a manual split).
    var singlePage: Page? {
        guard case .page(let id) = scope else { return nil }
        return page(withID: id)
    }

    /// The page a candidate is about, for its name: that can change while the sheet is up.
    func page(withID id: PersistentIdentifier) -> Page? {
        guard let document, document.isLive else { return nil }
        return document.unwrappedPages.first { $0.persistentModelID == id }
    }

    /// Pages are being separated, which is not to be interrupted by a new search or by the sheet going away, only by `stop()`.
    var isSeparating: Bool {
        if case .separating = phase { return true }
        return false
    }

    // MARK: Flow

    /// Starts looking — at one page, or at every whole-scan page of the project — and presents the sheet.
    func begin(_ scope: Scope, in document: Document) {
        guard !isSeparating else { return }
        task?.cancel()
        self.document = document
        self.scope = scope
        candidates = []
        uncheckedCount = 0
        checkedCount = 0
        closingAnnouncement = nil

        let pages: [Page]
        switch scope {
        case .page(let id):
            pages = document.unwrappedPages.filter { $0.persistentModelID == id }
        case .project:
            pages = document.sortedPages.filter(PageSeparationService.canSeparate)
        }
        phase = .scanning(done: 0, total: pages.count)
        isPresented = true

        task = Task {
            var found: [SeparationCandidate] = []
            var unchecked = 0
            for (index, page) in pages.enumerated() {
                if Task.isCancelled { return }
                // The project can be deleted from another window (or by Shortcuts) while this looks through it; a deleted model must not be read.
                guard document.isLive else { return }
                if page.isLive {
                    do {
                        if let candidate = try await PageSeparationService.candidate(for: page) { found.append(candidate) }
                    } catch {
                        unchecked += 1
                    }
                }
                // Called off while that page was being read, and maybe begun again since: the sheet belongs to the new search then.
                guard !Task.isCancelled else { return }
                phase = .scanning(done: index + 1, total: pages.count)
            }
            guard !Task.isCancelled else { return }
            candidates = found
            uncheckedCount = unchecked
            checkedCount = pages.count - unchecked
            phase = found.isEmpty ? .nothingFound : .found
        }
    }

    /// For a single page the layout didn't flag: offer a plain split down the middle instead.
    func useMiddleSplit() {
        guard let page = singlePage, let candidate = PageSeparationService.middleSplit(for: page) else { return }
        candidates = [candidate]
        phase = .found
    }

    /// Separates every candidate, last page first (so earlier candidates' page numbers don't move under the loop).
    func confirm() {
        guard let document, let context = document.modelContext, !candidates.isEmpty else { return }
        let work = candidates.sorted { $0.pageNumber > $1.pageNumber }
        phase = .separating(done: 0, total: work.count)
        isStopping = false

        // One engine and one model client for the whole run: the circuit breaker that stops asking a server that has gone quiet counts failures across pages, so it has to be the same one for all of them.
        let configuration = OCREngineSettings.shared.configuration
        let transcriber = ModelTranscriber.make(for: configuration)

        task = Task {
            var separated: Set<PersistentIdentifier> = []
            var lastError: String?
            for (index, candidate) in work.enumerated() {
                if Task.isCancelled { break }
                guard document.isLive else { return finish() }
                do {
                    try await PageSeparationService.separate(candidate, in: document, context: context, configuration: configuration, transcriber: transcriber)
                    separated.insert(candidate.pageID)
                    onPageSeparated?(candidate.pageID)
                } catch is CancellationError {
                    break
                } catch {
                    lastError = error.localizedDescription
                    // The next one would only be read for nothing.
                    if (error as? PageSeparationError)?.concernsTheStore == true { break }
                }
                // Stopped just as that scan was done, or called off: `cancel()` has set the phase already, and it must not say "separating" again with nothing left to end it.
                guard !Task.isCancelled else { break }
                phase = .separating(done: index + 1, total: work.count)
            }
            // Each half was read by itself, and can show the number of its page now. (Nothing happens in a project that doesn't go by detected numbers.)
            if !separated.isEmpty { await PageNumberDetector.refresh(document) }
            // Called off by `cancel()`: the sheet is gone, or belongs to another search by now.
            guard isSeparating else { return }
            guard document.isLive else { return finish() }
            if !Task.isCancelled, let lastError, separated.count < work.count {
                phase = .failed(lastError)
            } else {
                // After Stop, this is how many there were until then.
                if !separated.isEmpty { closingAnnouncement = String(localized: "Separated \(separated.count) scans into two pages each.") }
                finish()
            }
        }
    }

    /// The user's Stop, while pages are being separated. The page being read is finished first (its scan is separated if that was its second page, and otherwise left as it was), and the sheet stays up until then: closing it at once would show a project that can still change.
    func stop() {
        guard isSeparating else { return }
        isStopping = true
        task?.cancel()
    }

    /// Dismisses the sheet. Stops looking; a separation already under way for one page finishes that page (it can't be left half-applied) and then stops.
    func cancel() {
        task?.cancel()
        finish()
    }

    /// The sheet has gone, however that came about: a swipe on iPhone and iPad only takes it off the screen, and the search went on through every page of the project with nothing left to stop it. (Nothing to do if the sheet is up again already, for another search.)
    func sheetDidClose() {
        guard !isPresented, !isSeparating else { return }
        // Only now, and not to be interrupted: said while the sheet is closing, it could be cut off by VoiceOver reading what comes up from under it.
        if let closingAnnouncement {
            var announcement = AttributedString(closingAnnouncement)
            announcement.accessibilitySpeechAnnouncementPriority = .high
            AccessibilityNotification.Announcement(announcement).post()
        }
        closingAnnouncement = nil
        cancel()
    }

    private func finish() {
        isPresented = false
        phase = .idle
        candidates = []
        isStopping = false
    }
}

struct SmartSeparateSheet: View {
    let model: SmartSeparateModel

    /// The phases that end a wait with something to read.
    private enum Outcome: Hashable { case found, nothingFound, failed }
    @AccessibilityFocusState private var focusedOutcome: Outcome?
    #if os(iOS)
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #endif

    private var outcome: Outcome? {
        switch model.phase {
        case .found: .found
        case .nothingFound: .nothingFound
        case .failed: .failed
        case .idle, .scanning, .separating: nil
        }
    }

    var body: some View {
        layout
            .interactiveDismissDisabled(model.isSeparating)
            // VoiceOver was on a button that is gone now, or waiting for the search to end: it goes to what there is to read, and so says it. A moment later, because the text is only being put in.
            .onChange(of: outcome) { _, outcome in
                guard let outcome else { return }
                Task {
                    try? await Task.sleep(for: .milliseconds(100))
                    if self.outcome == outcome { focusedOutcome = outcome }
                }
            }
    }

    #if os(iOS)
    /// Half the screen is enough for the usual text sizes. With larger ones the message scrolls, and the buttons stay in reach under it.
    private var layout: some View {
        ScrollView {
            message
                .padding(24)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center, for: .alignment)
        .safeAreaBar(edge: .bottom) {
            // Side by side where they fit, otherwise one above the other.
            ViewThatFits(in: .horizontal) {
                HStack { buttons }
                VStack { buttons }
                    .buttonSizing(.flexible)
            }
            .controlSize(.large)
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
        }
        .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.medium, .large])
    }
    #else
    // No scroll view here: it has no height of its own, and the sheet takes its size from what is in it.
    private var layout: some View {
        VStack(spacing: 16) {
            message
            HStack { buttons }
                .controlSize(.large)
        }
        .padding(24)
        .frame(minWidth: 320, idealWidth: 400)
    }
    #endif

    private var message: some View {
        VStack(spacing: 16) {
            Image(systemName: "rectangle.split.2x1")
                .font(.system(size: 34))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)

            Text("Smart Separate")
                .font(.headline)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)

            content
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
    }

    /// The first text of each `Outcome` is the one VoiceOver goes to.
    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .idle:
            EmptyView()
        case .scanning(let done, let total):
            ProgressView(value: Double(done), total: Double(max(total, 1))) {
                Text(total == 1 ? "Looking at this scan…" : "Looking for scans that show two pages…")
            }
        case .found:
            foundMessage
            uncheckedMessage
        case .nothingFound:
            if model.checkedCount == 0, model.uncheckedCount > 0 {
                uncheckedMessage
                    .accessibilityFocused($focusedOutcome, equals: .nothingFound)
            } else if model.singlePage != nil {
                Text("MultiScan didn’t find two facing pages in this scan.")
                    .accessibilityFocused($focusedOutcome, equals: .nothingFound)
                Text("If it does show two pages, you can split it down the middle instead.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Text(model.uncheckedCount == 0
                     ? "No scans in this project show two facing pages."
                     : "None of the other scans in this project show two facing pages.")
                    .accessibilityFocused($focusedOutcome, equals: .nothingFound)
                uncheckedMessage
            }
        case .separating(let done, let total):
            ProgressView(value: Double(done), total: Double(max(total, 1))) {
                Text("Separating and reading \(done + 1 > total ? total : done + 1) of \(total)…")
            }
        case .failed(let message):
            Text("Some scans couldn’t be separated.")
                .accessibilityFocused($focusedOutcome, equals: .failed)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    /// Says how many scans couldn't be looked at, if any.
    @ViewBuilder
    private var uncheckedMessage: some View {
        if model.uncheckedCount == 1 {
            Text("One scan couldn’t be checked. Its image isn’t available or can’t be read.")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else if model.uncheckedCount > 1 {
            Text("\(model.uncheckedCount) scans couldn’t be checked. Their images aren’t available or can’t be read.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var foundMessage: some View {
        let count = model.candidates.count
        if count == 1, let only = model.candidates.first {
            Text("\(model.page(withID: only.pageID)?.displayLabel.short ?? "") shows two facing pages.", comment: "Smart Separate; the placeholder is what the page is called, e.g. “Page 12”")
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
        if model.editedCandidateCount > 0 {
            Label {
                Text(count == 1
                     ? "This page has been edited or reviewed. Its current text will be replaced."
                     : "\(model.editedCandidateCount) of them have been edited or reviewed. Their current text will be replaced.")
            } icon: {
                // The symbol alone: orange text can hardly be read on a light sheet.
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            .font(.callout)
        }
    }

    @ViewBuilder
    private var buttons: some View {
        switch model.phase {
        case .found:
            Button("Cancel", role: .cancel) { model.cancel() }
                .keyboardShortcut(.cancelAction)
            Button(model.candidates.count == 1 ? "Separate" : "Separate \(model.candidates.count) Scans") { model.confirm() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
        case .nothingFound:
            if model.singlePage != nil, model.uncheckedCount == 0 {
                Button("Split Down the Middle") { model.useMiddleSplit() }
            }
            Button("Done") { model.cancel() }
                .keyboardShortcut(.defaultAction)
        case .failed:
            Button("Done") { model.cancel() }
                .keyboardShortcut(.defaultAction)
        case .scanning:
            Button("Cancel", role: .cancel) { model.cancel() }
                .keyboardShortcut(.cancelAction)
        case .separating:
            Button("Stop") { model.stop() }
                .keyboardShortcut(.cancelAction)
                .disabled(model.isStopping)
                .accessibilityHint("Stops after the page being read now. Scans already separated stay separated.")
        case .idle:
            EmptyView()
        }
    }
}
