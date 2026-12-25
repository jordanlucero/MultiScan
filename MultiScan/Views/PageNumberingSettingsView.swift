//
//  PageNumberingSettingsView.swift
//  MultiScan
//
//  Where the physical book starts counting: a small sheet editing the document's printed numbering, with a live preview of the resulting labels so the user can check "project page 9 → printed 1, page 8 → viii" before saving.
//
//  The sheet talks in project page numbers, so it edits the plan's *resolved* form (`ResolvedPrintedNumbering`, ranges placed at their current positions) and anchors it back to the pages on Save. After that the numbering follows those pages wherever they move.
//
//  **The project can change while the sheet is open**: pages arrive from iCloud, or move there. So the page numbers in the sheet are those of the moment it opened, and `PageNumberingDraft` keeps which page each of them was: Save anchors to those pages. It also keeps what the sheet can't show, a range or a mark whose page isn't in the project yet, and writes nothing at all when nothing was changed. (While the project imports, the sheet can't be opened: its pages are only just being put in.)
//
//  **Numbers that are detected** (`PageNumberDetector`) are the other half of the sheet: with "Detect page numbers" on there is nothing to set, only what was found to look at. Turning it on looks through the project at once, so that the preview shows what Save will do. The ranges stay stored meanwhile and are back when it is turned off.
//
//  The common case is two ranges — Roman (or unnumbered) front matter, then Arabic numbering from one page — and that is all the sheet shows by default. Documents with more structure (an appendix that restarts at 1, plates without numbers) can add ranges under **Additional numbering ranges**, a collapsed disclosure: real, but deliberately out of the way, because for most physical documents it is a confusing concept.
//

import SwiftUI
import SwiftData

/// What the Page Numbering sheet has in its controls, what that comes to as a plan, and what of it Save stores. Apart from the view so that it can be tested: a mistake here renumbers a book.
nonisolated struct PageNumberingDraft {
    var isEnabled: Bool
    var startPage: Int
    var startValue: Int
    var frontMatterStyle: PrintedNumberingStyle
    var additionalRanges: [ResolvedPrintedNumbering.Range]
    /// Pages marked "Unnumbered Page" from a page's menu (project page numbers). The sheet doesn't edit them one by one, but it must carry them through Save — and can clear them.
    var unnumberedPages: Set<Int>

    /// The project goes by the numbers on its pages, and the range controls stand aside.
    var usesDetection: Bool
    /// What was found since the sheet opened. `nil` until someone turns detection on: a project that uses it already has its numbers.
    var found: [UUID: String]?

    /// The number of pages the project had when the sheet opened, and which page each of the numbers was. See the file comment.
    let totalPages: Int
    private let pageIDs: [Int: UUID]

    /// The plan as it was when the sheet opened, and the ranges these controls made of it. The controls can only say "front matter from page 1, then Arabic from page N, then more ranges": a plan made from the page menus can be something else (Roman numerals starting on page 3 after a cover and a blank; front matter that begins at "iii"; Roman numerals only). While the range controls are as they opened, the stored ranges stand, in the preview and on Save — the sheet used to write its own approximation back, renumbering pages the user hadn't touched.
    private let opened: ResolvedPrintedNumbering?
    private var openedRanges: [String] = []

    init(document: Document) {
        let pages = document.sortedPages
        let plan = PageNumbering.resolvedPlan(for: document)
        opened = plan
        pageIDs = PageNumbering.pageIDs(of: pages)
        totalPages = max(document.totalPages, pages.last?.pageNumber ?? 1, 1)

        usesDetection = document.usesDetectedPageNumbers
        isEnabled = plan != nil || document.usesDetectedPageNumbers
        startPage = plan?.mainRange?.startPage ?? 1
        startValue = plan?.mainRange?.startValue ?? 1
        frontMatterStyle = plan?.frontMatterStyle ?? .roman
        additionalRanges = plan?.additionalRanges ?? []
        unnumberedPages = plan?.unnumberedPages ?? []
        openedRanges = Self.describes(rangesOfControls)
    }

    /// Whether an additional range takes part: it has to begin after the page where counting starts. One that doesn't is kept in the sheet, marked, in case the start moves back.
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

    /// The plan as it stands in the sheet: what the preview shows, and what Save anchors to the pages.
    var plan: ResolvedPrintedNumbering {
        ResolvedPrintedNumbering(
            ranges: hasOpenedRanges ? opened?.ranges ?? [] : rangesOfControls,
            unnumberedPages: unnumberedPages
        )
    }

    /// Whether Save has anything to store.
    var isChanged: Bool {
        guard isEnabled else { return opened != nil }
        return !hasOpenedRanges || unnumberedPages != opened?.unnumberedPages
    }

    /// Save: detected numbers, or the ranges, or neither. Turning detection off leaves the pages' numbers where they are, for when it is turned on again.
    @MainActor
    func store(in document: Document) {
        guard document.existsInStore else { return }
        if isEnabled, usesDetection {
            // As it was when the sheet opened: nothing to save.
            guard let found else { return }
            PageNumberDetector.apply(found, to: document)
        } else if isChanged || document.usesDetectedPageNumbers {
            document.usesDetectedPageNumbers = false
            if isChanged { document.printedNumbering = planToStore(replacing: document.printedNumbering) }
            document.lastModified = Date()
        } else {
            return
        }
        document.modelContext?.saveOrReport()
    }

    // MARK: Typed numbers

    /// The numbers of the sheet, each of which can be typed as well as stepped.
    enum Number: Hashable {
        case startPage, startValue
        /// Those of an additional range, by its `id`.
        case rangeStartPage(UUID), rangeStartValue(UUID)
    }

    /// The numbers that were typed and not checked yet, each with what it was before, which it is again when the field is left empty. See `enter(_:for:)`.
    private(set) var typed: [Number: Int] = [:]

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

    /// What Save stores in place of `stored`, the project's plan as it is by then; `nil` turns the numbering off.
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
            // What belongs to pages that weren't here when the sheet opened, and so wasn't in it.
            let known = Set(pageIDs.values)
            plan.ranges += stored.ranges.filter { $0.startPageID.map { !known.contains($0) } ?? false }
            plan.unnumberedPageIDs.formUnion(stored.unnumberedPageIDs.subtracting(known))
        }
        return plan.ranges.isEmpty ? nil : plan
    }
}

struct PageNumberingSettingsView: View {
    let document: Document
    @Environment(\.dismiss) private var dismiss

    // Local draft so Cancel really cancels.
    @State private var draft: PageNumberingDraft
    @State private var showAdditionalRanges: Bool
    /// The last search found nothing.
    @State private var foundNothing = false

    init(document: Document) {
        self.document = document
        let draft = PageNumberingDraft(document: document)
        _draft = State(initialValue: draft)
        _showAdditionalRanges = State(initialValue: !draft.additionalRanges.isEmpty)
    }

    var body: some View {
        let totalPages = draft.totalPages
        let plan = draft.plan
        NavigationStack {
            Form {
                Section {
                    Toggle("Use printed page numbers", isOn: $draft.isEnabled)
                    if draft.isEnabled {
                        Toggle(isOn: $draft.usesDetection) {
                            HStack {
                                Text("Detect page numbers")
                                if isSearching {
                                    ProgressView()
                                        .controlSize(.small)
                                }
                            }
                        }
                    }
                } footer: {
                    if draft.isEnabled {
                        if foundNothing {
                            Text("No page numbers were found in this project.")
                        } else if draft.usesDetection {
                            Text("Pages without a visible number are numbered from the pages around them when the count adds up.")
                        }
                    }
                }

                if draft.isEnabled, draft.usesDetection {
                    if !isSearching { detectedSection }
                } else if draft.isEnabled {
                    Section("Where counting starts") {
                        NumberRow(title: "Project page", number: .startPage, draft: $draft)
                        NumberRow(title: "…is printed page", number: .startValue, draft: $draft)
                        Picker("Pages before that", selection: $draft.frontMatterStyle) {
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
                            Button("Number These Pages Again") { draft.unnumberedPages = [] }
                        } footer: {
                            Text("Pages you marked as unnumbered are left out of the count. Mark or unmark a page from its menu in the sidebar.")
                        }
                    }

                    // Buried on purpose: most physical documents are numbered once, front to back.
                    Section {
                        DisclosureGroup("Additional numbering ranges", isExpanded: $showAdditionalRanges) {
                            Text("For documents whose numbering restarts — an appendix counted from 1 again, or plates without numbers. Each range applies from its start page until the next range begins.")
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            ForEach($draft.additionalRanges) { $range in
                                AdditionalRangeRow(range: $range, draft: $draft) {
                                    draft.additionalRanges.removeAll { $0.id == range.id }
                                }
                            }

                            Button {
                                let nextStart = min(totalPages, max(draft.startPage + 1, (draft.additionalRanges.map(\.startPage).max() ?? draft.startPage) + 1))
                                draft.additionalRanges.append(ResolvedPrintedNumbering.Range(startPage: nextStart, style: .arabic, startValue: 1))
                            } label: {
                                Label("Add Range", systemImage: "plus")
                            }
                            .disabled(draft.startPage >= totalPages)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Page Numbering")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(isSearching)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 480)
        #endif
        .task(id: isSearching) { await search() }
    }

    // MARK: Detected numbers

    /// Detection was turned on in this sheet, and the project hasn't been looked through yet.
    private var isSearching: Bool {
        draft.isEnabled && draft.usesDetection && draft.found == nil && !document.usesDetectedPageNumbers
    }

    private func search() async {
        guard isSearching else { return }
        foundNothing = false
        let found = await PageNumberDetector.find(in: document)
        guard !Task.isCancelled, document.isLive, isSearching else { return }
        // VoiceOver is told how it ended: the switch may have gone back to off by itself, and Save works again.
        let announcement: String
        if let found, !found.labels.isEmpty {
            draft.found = found.labels
            announcement = "\(String(localized: "Numbered pages")): \(share(of: detectedLabels(with: found.labels)))"
        } else {
            draft.usesDetection = false
            foundNothing = true
            announcement = String(localized: "No page numbers were found in this project.")
        }
        AccessibilityNotification.Announcement(announcement).post()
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

    private func save() {
        // Save can be pressed with a number still being typed: the number pad has no Return, and on the Mac Return is Save.
        var draft = draft
        draft.endTyping()
        draft.store(in: document)
        dismiss()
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

/// A number of the sheet, to type or to step. Stepping alone took hundreds of presses to get to page 412, for whoever can't hold the button down.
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
        // `false` while the range begins at or before the page where counting starts: Save leaves it out then, and the row says so.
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
    return PageNumberingSettingsView(document: document)
        .modelContainer(container)
}
