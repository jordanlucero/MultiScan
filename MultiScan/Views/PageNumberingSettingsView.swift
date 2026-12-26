//
//  PageNumberingSettingsView.swift
//  MultiScan
//
//  Project Options ▸ Page Numbering. Where the physical book starts counting: the project's printed numbering, with a live preview of the resulting labels so the user can check "project page 9 → printed 1, page 8 → viii".
//
//  The pane talks in project page numbers, so it edits the plan's *resolved* form (`ResolvedPrintedNumbering`, ranges placed at their current positions) and anchors it back to the pages when it is saved. After that the numbering follows those pages wherever they move.
//
//  **Every change is saved as it is made**, as in Settings (`PageNumberingEditor.draft`). A number that is typed is saved when the typing ends: the 4 that 412 begins with would renumber the book. A mistake is taken back with **Reset**, which brings back the numbering the project had when Project Options was opened (`PageNumberingEditor.original`).
//
//  **Saving doesn't start the pane over.** The controls hold more than is stored: a range that isn't in effect at the moment, the choice for "Pages before that" while there are none, the ranges while numbering is turned off. So `PageNumberingDraft` stays, and only takes note of what it has saved.
//
//  **The project can change while the pane is open**: on the Mac it goes on being edited in its own window, and pages arrive from iCloud. The pane follows (`PageNumberingEditor.follow`), except while something in it isn't saved yet. The page numbers in it are those of the moment the draft was made, and the draft keeps which page each of them was: what it saves is anchored to those pages. It also keeps what the pane can't show, a range or a mark whose page isn't in the project yet, and writes nothing at all when nothing was changed. (While the project imports, or scans of it are separated, there is no form: its pages are only just being put in.)
//
//  **Numbers that are detected** (`PageNumberDetector`) are the other half of the pane: with "Detect page numbers" on there is nothing to set, only what was found to look at. Turning it on looks through the project, and is saved when numbers were found. The ranges stay stored meanwhile and are back when it is turned off.
//
//  The common case is two ranges — Roman (or unnumbered) front matter, then Arabic numbering from one page — and that is all the pane shows by default. Documents with more structure (an appendix that restarts at 1, plates without numbers) can add ranges under **Additional numbering ranges**, a collapsed disclosure: real, but deliberately out of the way, because for most physical documents it is a confusing concept.
//

import SwiftUI
import SwiftData

/// What the Page Numbering pane has in its controls, what that comes to as a plan, and what of it is stored. Apart from the view so that it can be tested: a mistake here renumbers a book.
nonisolated struct PageNumberingDraft {
    var isEnabled: Bool
    var startPage: Int
    var startValue: Int
    var frontMatterStyle: PrintedNumberingStyle
    var additionalRanges: [ResolvedPrintedNumbering.Range]
    /// Pages marked "Unnumbered Page" from a page's menu (project page numbers). The pane doesn't edit them one by one, but it must carry them through saving — and can clear them.
    var unnumberedPages: Set<Int>

    /// The project goes by the numbers on its pages, and the range controls stand aside.
    var usesDetection: Bool
    /// What was found since the draft was made. `nil` until someone turns detection on: a project that uses it already has its numbers.
    var found: [UUID: String]?

    /// The number of pages the project had when the draft was made, and which page each of the numbers was. See the file comment.
    let totalPages: Int
    private let pageIDs: [Int: UUID]

    /// The plan as it was when the draft was made, and the ranges these controls made of it. The controls can only say "front matter from page 1, then Arabic from page N, then more ranges": a plan made from the page menus can be something else (Roman numerals starting on page 3 after a cover and a blank; front matter that begins at "iii"; Roman numerals only). While the range controls are as they opened, the stored ranges stand, in the preview and when saving — this used to write its own approximation back, renumbering pages the user hadn't touched.
    private let opened: ResolvedPrintedNumbering?
    /// The same, as it was stored. The project may have something else by now, saved from here.
    private let openedPlan: PrintedNumberingPlan?
    private let openedData: Data?
    private var openedRanges: [String] = []
    /// Whether the project went by detected numbers when the draft was made. They are still on its pages, and need not be looked for to go back to them.
    let usedDetection: Bool

    /// The ranges that went when numbering was turned off here. Where numbers are detected the pane doesn't show them, and they have to be there again when it is turned back on.
    private var clearedData: Data?

    /// What the project has of this: as it was when the draft was made, or as the draft has saved it since.
    private var saved = State()
    private var savedData: Data?

    init(document: Document) {
        let pages = document.sortedPages
        let plan = PageNumbering.resolvedPlan(for: document)
        opened = plan
        openedPlan = document.printedNumbering
        openedData = document.printedNumberingData
        savedData = openedData
        pageIDs = PageNumbering.pageIDs(of: pages)
        totalPages = max(document.totalPages, pages.last?.pageNumber ?? 1, 1)

        usedDetection = document.usesDetectedPageNumbers
        usesDetection = usedDetection
        isEnabled = plan != nil || usedDetection
        startPage = plan?.mainRange?.startPage ?? 1
        startValue = plan?.mainRange?.startValue ?? 1
        // Counting that starts on page 1 has no pages before it, and so nothing about them is stored: that is not "unnumbered".
        frontMatterStyle = plan?.mainRange?.startPage == 1 ? .roman : plan?.frontMatterStyle ?? .roman
        additionalRanges = plan?.additionalRanges ?? []
        unnumberedPages = plan?.unnumberedPages ?? []
        openedRanges = Self.describes(rangesOfControls)
        saved = state
    }

    /// Whether an additional range takes part: it has to begin after the page where counting starts. One that doesn't is kept in the pane, marked, in case the start moves back.
    func isInEffect(_ range: ResolvedPrintedNumbering.Range) -> Bool {
        range.startPage > startPage
    }

    /// The ranges the controls describe.
    private var rangesOfControls: [ResolvedPrintedNumbering.Range] {
        let simple = ResolvedPrintedNumbering.simple(startPage: startPage, startValue: startValue, frontMatter: frontMatterStyle)
        return ResolvedPrintedNumbering(ranges: simple.ranges + additionalRanges.filter(isInEffect)).ranges
    }

    private var hasOpenedRanges: Bool {
        opened != nil && Self.describes(rangesOfControls) == openedRanges
    }

    /// What a list of ranges says, without the identities the ranges are given each time they are made.
    private static func describes(_ ranges: [ResolvedPrintedNumbering.Range]) -> [String] {
        ranges.map { "\($0.startPage)|\($0.style)|\($0.startValue)" }
    }

    /// The plan as it stands in the pane: what the preview shows, and what is anchored to the pages when it is saved.
    var plan: ResolvedPrintedNumbering {
        ResolvedPrintedNumbering(
            ranges: hasOpenedRanges ? opened?.ranges ?? [] : rangesOfControls,
            unnumberedPages: unnumberedPages
        )
    }

    /// What the controls say that is stored: nothing more when numbering is off, and no ranges where numbers are detected.
    private struct State: Equatable {
        var isEnabled = false
        var usesDetection = false
        var ranges: [String] = []
        var unnumberedPages: Set<Int> = []
    }

    private var state: State {
        guard isEnabled else { return State() }
        guard !usesDetection else { return State(isEnabled: true, usesDetection: true) }
        return State(isEnabled: true, ranges: Self.describes(plan.ranges), unnumberedPages: unnumberedPages)
    }

    /// Whether anything in the pane is different from what the project has.
    var hasUnsavedChanges: Bool { state != saved }

    /// Stores detected numbers, or the ranges, or neither. Turning detection off leaves the pages' numbers where they are, for when it is turned on again.
    @MainActor
    mutating func store(in document: Document) {
        guard hasUnsavedChanges, document.existsInStore else { return }
        if isEnabled, usesDetection {
            if let found {
                PageNumberDetector.apply(found, to: document)
            } else if usedDetection {
                document.usesDetectedPageNumbers = true
                document.lastModified = Date()
            } else {
                // They are still being looked for.
                return
            }
            if document.printedNumberingData == nil, let clearedData { document.printedNumberingData = clearedData }
            clearedData = nil
        } else {
            clearedData = isEnabled ? nil : document.printedNumberingData
            document.usesDetectedPageNumbers = false
            // What this replaces is the plan the draft was made from, not what was saved from here since: ranges put back the way they were are those again, to the letter. Unless the numbering was changed elsewhere in the meantime.
            let isUpToDate = document.printedNumberingData == savedData
            let plan = planToStore(replacing: isUpToDate ? openedPlan : document.printedNumbering)
            if plan == openedPlan {
                // Its own bytes: the same plan encoded again can have them in another order, and Reset would take that for a change.
                if document.printedNumberingData != openedData { document.printedNumberingData = openedData }
            } else if plan != document.printedNumbering {
                document.printedNumbering = plan
            }
            document.lastModified = Date()
        }
        saved = state
        savedData = document.printedNumberingData
        document.modelContext?.saveOrReport()
    }

    // MARK: Typed numbers

    /// The numbers of the pane, each of which can be typed as well as stepped.
    enum Number: Hashable {
        case startPage, startValue
        /// Those of an additional range, by its `id`.
        case rangeStartPage(UUID), rangeStartValue(UUID)
    }

    /// The numbers that were typed and not checked yet, each with what it was before, which it is again when the field is left empty. See `enter(_:for:)`.
    private(set) var typed: [Number: Int] = [:]

    var isTyping: Bool { !typed.isEmpty }

    subscript(number: Number) -> Int {
        get {
            switch number {
            case .startPage: startPage
            case .startValue: startValue
            // A row that is being removed may ask once more.
            case .rangeStartPage(let id): additionalRanges.first { $0.id == id }?.startPage ?? 1
            case .rangeStartValue(let id): additionalRanges.first { $0.id == id }?.startValue ?? 1
            }
        }
        set {
            switch number {
            case .startPage: startPage = newValue
            case .startValue: startValue = newValue
            case .rangeStartPage(let id):
                if let index = additionalRanges.firstIndex(where: { $0.id == id }) { additionalRanges[index].startPage = newValue }
            case .rangeStartValue(let id):
                if let index = additionalRanges.firstIndex(where: { $0.id == id }) { additionalRanges[index].startValue = newValue }
            }
        }
    }

    /// The smallest and the largest value of a number. An additional range has to begin after the page where counting starts; where that is the project's last page, no page is left for it and `lowest` is the larger one.
    func limits(of number: Number) -> (lowest: Int, highest: Int) {
        switch number {
        case .startPage: (1, totalPages)
        case .rangeStartPage: (startPage + 1, totalPages)
        case .startValue, .rangeStartValue: (1, PageNumbering.maximumStartValue)
        }
    }

    /// Takes a number as it is being typed. It is kept from being too large at once, because the preview counts up from it. That it isn't too small can only be told when the typing has ended (`endTyping`): the 4 that 412 begins with may be less than is allowed.
    mutating func enter(_ value: Int, for number: Number) {
        if typed[number] == nil { typed[number] = self[number] }
        self[number] = min(max(1, value), limits(of: number).highest)
    }

    /// The field was emptied. What was left of the number on the way there (the 4 of 412) isn't what anyone typed.
    mutating func clear(_ number: Number) {
        if let before = typed.removeValue(forKey: number) { self[number] = before }
    }

    /// Brings the typed numbers within their limits. Only those: a range that isn't in effect at the moment lies outside them as well, and is to stay where it is.
    mutating func endTyping() {
        for number in typed.keys {
            let (lowest, highest) = limits(of: number)
            self[number] = min(max(lowest, self[number]), highest)
        }
        typed = [:]
    }

    /// What is stored in place of `stored`; `nil` turns the numbering off.
    func planToStore(replacing stored: PrintedNumberingPlan?) -> PrintedNumberingPlan? {
        guard isEnabled else { return nil }
        if hasOpenedRanges, var plan = stored {
            // Only marks were cleared: nothing else of the plan is touched.
            let cleared = (opened?.unnumberedPages ?? []).subtracting(unnumberedPages)
            plan.unnumberedPageIDs.subtract(cleared.compactMap { pageIDs[$0] })
            return plan
        }
        var plan = plan.anchored(toPageIDs: pageIDs)
        if let stored {
            // What belongs to pages that weren't here when the draft was made, and so wasn't in it.
            let known = Set(pageIDs.values)
            plan.ranges += stored.ranges.filter { $0.startPageID.map { !known.contains($0) } ?? false }
            plan.unnumberedPageIDs.formUnion(stored.unnumberedPageIDs.subtracting(known))
        }
        return plan.ranges.isEmpty ? nil : plan
    }
}

/// What is being edited in the pane, and saves it. Project Options owns it, so that it outlives the pane.
@Observable
final class PageNumberingEditor {
    /// Saved with every change.
    var draft: PageNumberingDraft {
        didSet {
            save()
            if isSearching, search == nil { search = Task { await lookForNumbers() } }
        }
    }
    var showsAdditionalRanges: Bool
    /// The last search found nothing.
    private(set) var foundNothing = false

    /// The project's numbering when Project Options was opened, or as it was last changed elsewhere since: what Reset brings back. Not what someone does in the project's own window, or on another device.
    private var original: Origin
    /// The project as the draft knows it.
    private var known: Origin

    /// Looking for the numbers on the pages. Here and not in the view, so that it goes on, and is saved, when Project Options is closed meanwhile.
    @ObservationIgnored private(set) var search: Task<Void, Never>?

    /// Waiting for the project's pages to be processed, with something to save. Here for the same reason.
    @ObservationIgnored private(set) var delayedSave: Task<Void, Never>?

    @ObservationIgnored let document: Document

    init(document: Document) {
        self.document = document
        let draft = PageNumberingDraft(document: document)
        self.draft = draft
        showsAdditionalRanges = !draft.additionalRanges.isEmpty
        let origin = Origin(document)
        original = origin
        known = origin
    }

    // MARK: Saving

    private var isProcessing: Bool { ProjectImportPipeline.shared.isImporting(document) }

    /// Saves what isn't saved yet, unless a number is still being typed. While the project's pages are being processed nothing is saved: that is done when they have been.
    private func save() {
        guard draft.hasUnsavedChanges, !draft.isTyping, !isSearching, document.existsInStore else { return }
        guard !isProcessing else { return saveWhenProcessed() }
        let before = Origin(document)
        let isBehind = before != known
        if !before.isNumbered(like: known) { original = before }
        var draft = draft
        draft.store(in: document)
        known = Origin(document)
        self.draft = isBehind ? PageNumberingDraft(document: document) : draft
    }

    private func saveWhenProcessed() {
        guard delayedSave == nil else { return }
        let id = document.persistentModelID
        delayedSave = Task {
            for await isProcessing in Observations({ ProjectImportPipeline.shared.activities[id] != nil }) where !isProcessing { break }
            delayedSave = nil
            if draft.found != nil {
                // Those were the numbers of other pages: some have been read since, or separated.
                draft.found = nil
            } else {
                save()
            }
        }
    }

    /// The pane is left, and with it a field that may still have the insertion point: the number pad has no Return.
    func endTyping() {
        if draft.isTyping { draft.endTyping() }
    }

    /// Whether there is anything for Reset to take back.
    var canReset: Bool {
        guard document.isLive, !isProcessing else { return false }
        return draft.hasUnsavedChanges || !Origin(document).isNumbered(like: original)
    }

    /// Goes back to `original`. (Numbers that were detected meanwhile stay on the pages, where nothing shows them: see `PageNumberingDraft.store`.)
    func reset() {
        guard canReset, document.existsInStore else { return }
        if !Origin(document).isNumbered(like: original) {
            document.printedNumberingData = original.numbering
            document.usesDetectedPageNumbers = original.usesDetection
            document.lastModified = Date()
            document.modelContext?.saveOrReport()
        }
        startOver()
    }

    /// The project's pages or its numbering may have changed, and not from here.
    func follow() {
        guard document.isLive, !draft.hasUnsavedChanges else { return }
        let now = Origin(document)
        guard now != known else { return }
        if !now.isNumbered(like: known) { original = now }
        startOver()
    }

    private func startOver() {
        known = Origin(document)
        foundNothing = false
        draft = PageNumberingDraft(document: document)
        showsAdditionalRanges = !draft.additionalRanges.isEmpty
    }

    // MARK: Detected numbers

    /// Detection was turned on here, and the project hasn't been looked through yet. There is nothing to save until then.
    var isSearching: Bool {
        draft.isEnabled && draft.usesDetection && draft.found == nil && !draft.usedDetection && document.isLive
    }

    private func lookForNumbers() async {
        foundNothing = false
        let found = await PageNumberDetector.find(in: document)
        search = nil
        guard isSearching else { return }
        if let found, !found.labels.isEmpty {
            draft.found = found.labels
        } else {
            foundNothing = true
            draft.usesDetection = false
        }
    }

    /// What the pane shows of the project: its pages in their order, and how they are numbered.
    struct Origin: Equatable {
        var pages: [UUID?]
        var numbering: Data?
        var usesDetection: Bool

        init(_ document: Document) {
            pages = document.isLive ? document.sortedPages.map(\.uuid) : []
            numbering = document.isLive ? document.printedNumberingData : nil
            usesDetection = document.isLive && document.usesDetectedPageNumbers
        }

        func isNumbered(like other: Origin) -> Bool {
            numbering == other.numbering && usesDetection == other.usesDetection
        }
    }
}

struct PageNumberingSettingsView: View {
    let document: Document
    @Bindable var editor: PageNumberingEditor

    private var draft: PageNumberingDraft { editor.draft }

    var body: some View {
        Group {
            if ProjectImportPipeline.shared.isImporting(document) {
                ContentUnavailableView(
                    "Pages Are Being Processed",
                    systemImage: "hourglass",
                    description: Text("The numbering can be changed when all pages of this project have been processed.")
                )
            } else {
                form
            }
        }
        // At once as well: the project may have changed while another pane was on screen.
        .onChange(of: PageNumberingEditor.Origin(document), initial: true) { editor.follow() }
        .onChange(of: editor.isSearching) { _, isSearching in
            if !isSearching { announceResult() }
        }
        .onDisappear { editor.endTyping() }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: QuitGuard.saveEverything)) { _ in editor.endTyping() }
        #endif
    }

    private var form: some View {
        let totalPages = draft.totalPages
        let plan = draft.plan
        return Form {
            Section {
                Toggle("Use printed page numbers", isOn: $editor.draft.isEnabled)
                if draft.isEnabled {
                    Toggle(isOn: $editor.draft.usesDetection) {
                        HStack {
                            Text("Detect page numbers")
                            if editor.isSearching {
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }
                    }
                }
            } footer: {
                if draft.isEnabled {
                    if editor.foundNothing {
                        Text("No page numbers were found in this project.")
                    } else if draft.usesDetection {
                        Text("Pages without a visible number are numbered from the pages around them when the count adds up.")
                    }
                }
            }

            if draft.isEnabled, draft.usesDetection {
                if !editor.isSearching { detectedSection }
            } else if draft.isEnabled {
                Section("Where counting starts") {
                    NumberRow(title: "Project page", number: .startPage, draft: $editor.draft)
                    NumberRow(title: "…is printed page", number: .startValue, draft: $editor.draft)
                    Picker("Pages before that", selection: $editor.draft.frontMatterStyle) {
                        Text(PrintedNumberingStyle.roman.label).tag(PrintedNumberingStyle.roman)
                        Text(PrintedNumberingStyle.none.label).tag(PrintedNumberingStyle.none)
                    }
                    .modifier(ChoicesInListAtLargeText())
                    .disabled(draft.startPage == 1)
                }

                Section("Preview") {
                    ForEach(previewPages(of: plan), id: \.self) { page in
                        LabeledContent(PageDisplayLabel.plain(number: page, total: totalPages).short) {
                            PreviewedNumber(label: plan.label(forProjectPage: page))
                        }
                    }
                }

                if !draft.unnumberedPages.isEmpty {
                    Section {
                        LabeledContent("Unnumbered pages", value: draft.unnumberedPages.sorted().map(PageDisplayLabel.numeral).formatted(.list(type: .and, width: .narrow)))
                        Button("Number Pages Again") { editor.draft.unnumberedPages = [] }
                    }
                }

                // Buried on purpose: most physical documents are numbered once, front to back.
                Section {
                    DisclosureGroup("Additional numbering ranges", isExpanded: $editor.showsAdditionalRanges) {
                        Text("If a document’s page range restarts, each range applies from its start page until the next range begins.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        ForEach($editor.draft.additionalRanges) { $range in
                            AdditionalRangeRow(range: $range, draft: $editor.draft) {
                                editor.draft.additionalRanges.removeAll { $0.id == range.id }
                            }
                        }

                        Button {
                            let nextStart = min(totalPages, max(draft.startPage + 1, (draft.additionalRanges.map(\.startPage).max() ?? draft.startPage) + 1))
                            editor.draft.additionalRanges.append(ResolvedPrintedNumbering.Range(startPage: nextStart, style: .arabic, startValue: 1))
                        } label: {
                            Label("Add Range", systemImage: "plus")
                        }
                        .disabled(draft.startPage >= totalPages)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Detected numbers

    /// VoiceOver is told how the search ended: the switch may have gone back to off by itself.
    private func announceResult() {
        if editor.foundNothing {
            AccessibilityNotification.Announcement(String(localized: "No page numbers were found in this project.")).post()
        } else if let found = draft.found, draft.usesDetection {
            AccessibilityNotification.Announcement("\(String(localized: "Numbered pages")): \(share(of: detectedLabels(with: found)))").post()
        }
    }

    /// What the pages are called by the numbers that were found, those included that get theirs from the pages around them.
    private func detectedLabels(with found: [UUID: String]) -> PageLabels {
        let pages = document.isLive ? document.sortedPages : []
        return PageLabels(
            total: draft.totalPages, isNumbered: true,
            printed: PageNumbering.detectedLabels(of: pages, with: PageNumberDetector.changes(from: found, to: pages))
        )
    }

    /// How many of the pages have a number.
    private func share(of labels: PageLabels) -> String {
        String(localized: "\(PageDisplayLabel.numeral(labels.printed.count)) of \(PageDisplayLabel.numeral(draft.totalPages))", comment: "How many of a project's pages have a printed number, e.g. 280 of 300")
    }

    private var detectedSection: some View {
        let labels = detectedLabels(with: draft.found ?? [:])
        return Section("Preview") {
            LabeledContent("Numbered pages", value: share(of: labels))
            ForEach(labels.turningPoints(), id: \.self) { page in
                LabeledContent(PageDisplayLabel.plain(number: page, total: draft.totalPages).short) {
                    PreviewedNumber(label: labels.printed[page])
                }
            }
        }
    }

    /// A handful of representative pages: the first, the ones around each range start, and the last.
    private func previewPages(of plan: ResolvedPrintedNumbering) -> [Int] {
        let totalPages = draft.totalPages
        var pages: Set<Int> = [1, totalPages]
        for start in plan.ranges.map(\.startPage) + plan.unnumberedPages.sorted().prefix(2) {
            for page in (start - 1)...(start + 1) where page >= 1 && page <= totalPages { pages.insert(page) }
        }
        return pages.sorted().prefix(10).map { $0 }
    }
}

/// What the preview shows as a page's printed number: a dash for none, which VoiceOver skips or reads as punctuation.
private struct PreviewedNumber: View {
    let label: String?

    var body: some View {
        Text(label ?? "—")
            .monospacedDigit()
            .accessibilityLabel(Text(PrintedNumberingStyle.none.label), isEnabled: label == nil)
    }
}

/// A menu shows its choice in one line beside its title, which cuts it short at the largest text sizes. There the choices are rows of the list.
private struct ChoicesInListAtLargeText: ViewModifier {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func body(content: Content) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            content.pickerStyle(.inline)
        } else {
            content
        }
    }
}

/// A number of the pane, to type or to step. Stepping alone took hundreds of presses to get to page 412, for whoever can't hold the button down.
private struct NumberRow: View {
    let title: LocalizedStringKey
    let number: PageNumberingDraft.Number
    @Binding var draft: PageNumberingDraft

    /// What is in the field while it is being typed in; `nil` while it shows the number. Kept apart from the number, which is not what was typed where that is empty, or too large.
    @State private var typedText: String?
    @FocusState private var isFocused: Bool
    /// Room for six digits, at any text size.
    @ScaledMetric(relativeTo: .body) private var fieldWidth: CGFloat = 90

    var body: some View {
        let numeral = PageDisplayLabel.numeral(draft[number])
        let (lowest, highest) = draft.limits(of: number)
        LabeledContent {
            HStack {
                TextField(title, text: Binding {
                    typedText ?? numeral
                } set: { text in
                    // Going through the field isn't typing.
                    guard text != typedText ?? numeral else { return }
                    typedText = text
                    if text.isEmpty { draft.clear(number) }
                    // In the digits of any script: `Int` only reads 0 to 9.
                    let digits = text.filter { !$0.isWhitespace }.map { character in
                        character.wholeNumberValue.flatMap { (0...9).contains($0) ? Character(String($0)) : nil } ?? character
                    }
                    if let value = Int(String(digits)) { draft.enter(value, for: number) }
                })
                .labelsHidden()
                // By itself its title is only a placeholder to VoiceOver on iOS, and gone once there is a number.
                .accessibilityLabel(title)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .frame(minWidth: 44, maxWidth: fieldWidth)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
                .focused($isFocused)
                .onSubmit(endTyping)
                .onChange(of: isFocused) { _, isFocused in
                    if !isFocused { endTyping() }
                }

                Stepper(title, value: Binding {
                    draft[number]
                } set: { value in
                    typedText = nil
                    draft[number] = value
                    draft.endTyping()
                }, in: lowest...max(lowest, highest))
                .labelsHidden()
                .accessibilityValue(numeral)
                .fixedSize()
            }
        } label: {
            // The field and the stepper are both called this.
            Text(title)
                .accessibilityHidden(true)
        }
    }

    private func endTyping() {
        typedText = nil
        draft.endTyping()
    }
}

/// One editable additional range: start page, style, start value, delete.
private struct AdditionalRangeRow: View {
    @Binding var range: ResolvedPrintedNumbering.Range
    @Binding var draft: PageNumberingDraft
    let onDelete: () -> Void

    var body: some View {
        // `false` while the range begins at or before the page where counting starts: it isn't saved then, and the row says so.
        let isInEffect = draft.isInEffect(range)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                NumberRow(title: "From project page", number: .rangeStartPage(range.id), draft: $draft)
                // Says which range: several of them have the same button.
                let removeLabel = Text("Remove range from project page \(PageDisplayLabel.numeral(range.startPage))", comment: "VoiceOver label of the button that removes an additional numbering range; the placeholder is the number of the page the range starts on")
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(removeLabel)
                .accessibilityInputLabels([removeLabel, Text("Remove range")])
            }
            Picker("Style", selection: $range.style) {
                ForEach(PrintedNumberingStyle.allCases, id: \.self) { style in
                    Text(style.label).tag(style)
                }
            }
            if range.style != .none {
                NumberRow(title: "Starting at", number: .rangeStartValue(range.id), draft: $draft)
            }
            if !isInEffect {
                Text("Not in effect: counting starts on project page \(PageDisplayLabel.numeral(draft.startPage)), and this range begins before that or on the same page.")
                    .font(.caption)
            }
        }
        .foregroundStyle(isInEffect ? .primary : .secondary)
        .padding(.vertical, 4)
    }
}

// MARK: - Previews

/// A book whose numbers were detected: Roman front matter after a cover, a chapter that opens without a number, and a gap that doesn't add up.
#Preview("Detected numbers") {
    let container = previewContainer()
    let printed: [String?] = [nil, "ii", "iii", nil, "2", "3", nil, "5", "6", nil, nil, "8", "9", nil]
    let document = Document(name: "Sample Document", totalPages: printed.count)
    container.mainContext.insert(document)
    for (index, number) in printed.enumerated() {
        let page = Page(pageNumber: index + 1, text: "Page \(index + 1)", imageData: nil)
        page.document = document
        page.printedNumber = number
        document.pages?.append(page)
    }
    document.usesDetectedPageNumbers = true
    try? container.mainContext.save()
    return PageNumberingSettingsView(document: document, editor: PageNumberingEditor(document: document))
        .modelContainer(container)
}
