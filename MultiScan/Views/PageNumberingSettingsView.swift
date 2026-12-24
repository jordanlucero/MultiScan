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

        isEnabled = plan != nil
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
                }

                if draft.isEnabled {
                    Section("Where counting starts") {
                        Stepper(value: $draft.startPage, in: 1...totalPages) {
                            LabeledContent("Project page", value: PageDisplayLabel.numeral(draft.startPage))
                        }
                        Stepper(value: $draft.startValue, in: 1...9999) {
                            LabeledContent("…is printed page", value: PageDisplayLabel.numeral(draft.startValue))
                        }
                        Picker("Pages before that", selection: $draft.frontMatterStyle) {
                            Text(PrintedNumberingStyle.roman.label).tag(PrintedNumberingStyle.roman)
                            Text(PrintedNumberingStyle.none.label).tag(PrintedNumberingStyle.none)
                        }
                        .disabled(draft.startPage == 1)
                    }

                    Section("Preview") {
                        ForEach(previewPages(of: plan), id: \.self) { page in
                            LabeledContent(PageDisplayLabel.plain(number: page, total: totalPages).short) {
                                Text(plan.label(forProjectPage: page) ?? "—")
                                    .monospacedDigit()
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
                                AdditionalRangeRow(range: $range, isInEffect: draft.isInEffect(range), mainStartPage: draft.startPage, totalPages: totalPages) {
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
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 480)
        #endif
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
        if draft.isChanged {
            document.printedNumbering = draft.planToStore(replacing: document.printedNumbering)
            document.lastModified = Date()
            document.modelContext?.saveOrReport()
        }
        dismiss()
    }
}

/// One editable additional range: start page, style, start value, delete.
private struct AdditionalRangeRow: View {
    @Binding var range: ResolvedPrintedNumbering.Range
    /// `false` while the range begins at or before the page where counting starts: Save leaves it out then, and the row says so.
    let isInEffect: Bool
    let mainStartPage: Int
    let totalPages: Int
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Stepper(value: $range.startPage, in: (mainStartPage + 1)...max(mainStartPage + 1, totalPages)) {
                    LabeledContent("From project page", value: PageDisplayLabel.numeral(range.startPage))
                }
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove range")
            }
            Picker("Style", selection: $range.style) {
                ForEach(PrintedNumberingStyle.allCases, id: \.self) { style in
                    Text(style.label).tag(style)
                }
            }
            if range.style != .none {
                Stepper(value: $range.startValue, in: 1...9999) {
                    LabeledContent("Starting at", value: PageDisplayLabel.numeral(range.startValue))
                }
            }
            if !isInEffect {
                Text("Not in effect: counting starts on project page \(PageDisplayLabel.numeral(mainStartPage)), and this range begins before that or on the same page.")
                    .font(.caption)
            }
        }
        .foregroundStyle(isInEffect ? .primary : .secondary)
        .padding(.vertical, 4)
    }
}
