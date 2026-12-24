//
//  FootnotesDebugView.swift
//  MultiScan
//
//  The footnotes found on the page on screen, one row each: what the note is called, its text, and where the page's text refers to it. **Debug builds only** — View ▸ Footnotes on This Page, in the menu bar of the Mac and the iPad. It is there to check `FootnoteFinder` against real pages; the notes themselves stay where they are.
//
//  The whole project is analyzed for it, not the page alone: which marker is a footnote's is settled by the notes of the pages around it. This page is looked at more closely than the analysis for Smart Cleanup does, with the size of its type (`SmallPrint`), which is what shows the rest of a note from the page before.
//
//  Its words are `verbatim`, so they don't end up in the string catalog for translation.
//

#if DEBUG
import SwiftUI

struct FootnotesDebugView: View {
    let document: Document
    let page: Page

    @Environment(\.dismiss) private var dismiss
    @State private var findings: Findings?
    @State private var isLoading = true
    /// The page as the rest of the app calls it, by its printed number if the project has those. (The sheet is up for one page, so once is enough.)
    private let label: String

    init(document: Document, page: Page) {
        self.document = document
        self.page = page
        label = document.pageLabels()[page.pageNumber].full
    }

    var body: some View {
        NavigationStack {
            Group {
                if let findings, !findings.notes.isEmpty {
                    List {
                        Section {
                            ForEach(findings.notes) { FootnoteRow(note: $0) }
                        } footer: {
                            Text(verbatim: findings.summary)
                        }
                    }
                } else if isLoading {
                    ProgressView()
                } else {
                    ContentUnavailableView {
                        Label { Text(verbatim: findings == nil ? "Couldn't Analyze" : "No Footnotes") } icon: { Image(systemName: "textformat.superscript") }
                    } description: {
                        Text(verbatim: findings?.summary ?? "The project's text cache is missing or out of date, or pages are still being read.")
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(Text(verbatim: "Footnotes: \(label)"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Label { Text(verbatim: "Done") } icon: { Image(systemName: "xmark") } }
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .task { await load() }
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 560, minHeight: 320, idealHeight: 520)
        #endif
    }

    private func load() async {
        defer { isLoading = false }
        guard document.existsInStore, page.existsInStore else { return }
        document.refetchWithPages()
        guard let cacheData = document.textExportCache else { return }
        findings = await Findings.make(
            cacheData: cacheData, fingerprints: TextExportCacheService.fingerprints(of: document),
            pageNumber: page.pageNumber, layoutData: page.visionLayoutData
        )
    }
}

// MARK: - Rows

private struct FootnoteRow: View {
    let note: FootnotesDebugView.Findings.Note

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(verbatim: note.label)
                .font(.headline.monospacedDigit())
                .frame(minWidth: 32, alignment: .trailing)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: note.text)
                    .textSelection(.enabled)
                ForEach(note.remarks, id: \.self) { remark in
                    Text(verbatim: remark)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - What was found

extension FootnotesDebugView {
    /// The page's notes with their text cut out, ready to show.
    nonisolated struct Findings: Sendable {
        struct Note: Identifiable, Sendable {
            let id: Int
            let label: String
            let text: String
            let remarks: [String]
        }

        var notes: [Note]
        var summary: String

        /// `nil` when the cache can't be used.
        @concurrent
        static func make(cacheData: Data, fingerprints: [Int: Date], pageNumber: Int, layoutData: Data?) async -> Findings? {
            guard let cache = TextExportCacheService.decodeCache(from: cacheData),
                  TextExportCacheService.isFresh(cache, against: fingerprints),
                  let entry = cache.pages.first(where: { $0.pageNumber == pageNumber }) else { return nil }

            var smallPrint: [Int: Int] = [:]
            if let layout = VisionDocumentLayout.decode(layoutData), let start = SmallPrint.start(in: layout, text: entry.plainText) { smallPrint[pageNumber] = start }
            let sources = cache.pages.sorted { $0.pageNumber < $1.pageNumber }.map { DocumentStructure.Source(pageNumber: $0.pageNumber, text: $0.plainText) }
            let clock = ContinuousClock()
            let started = clock.now
            let structure = DocumentStructure.analyze(sources, smallPrint: smallPrint)
            let milliseconds = (clock.now - started) / .milliseconds(1)

            let text = entry.plainText as NSString
            let notes = (structure[page: pageNumber]?.footnotes ?? []).enumerated().map { index, note in
                Note(id: index, label: note.label, text: body(of: note, in: text), remarks: remarks(on: note, in: text))
            }
            let count = structure.pages.reduce(0) { $0 + $1.footnotes.count }
            let pages = structure.pages.count { !$0.footnotes.isEmpty }
            return Findings(
                notes: notes,
                summary: "In the whole project: \(count) on \(pages) of \(structure.pages.count) pages. Analyzed in \(milliseconds.formatted(.number.precision(.fractionLength(1)))) ms."
            )
        }

        /// The note without its marker.
        private static func body(of note: Footnote, in text: NSString) -> String {
            let start = max(NSMaxRange(note.marker), note.range.location)
            return text.substring(with: NSRange(location: start, length: max(0, NSMaxRange(note.range) - start))).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private static func remarks(on note: Footnote, in text: NSString) -> [String] {
            var remarks: [String] = []
            if note.isContinuation { return ["The rest of a note from the page before"] }
            if note.isMisread { remarks.append("The marker reads “\(text.substring(with: note.marker))”") }
            if let reference = note.reference {
                let start = max(0, reference.location - 40)
                let end = min(text.length, NSMaxRange(reference) + 20)
                let around = text.substring(with: NSRange(location: start, length: end - start)).replacingOccurrences(of: "\n", with: " ")
                remarks.append("Referred to at “…\(around)…”")
            } else {
                remarks.append("Not found in the text above")
            }
            return remarks
        }
    }
}

// MARK: - Preview

#Preview {
    FootnotesDebugView.Findings.preview
}

private extension FootnotesDebugView.Findings {
    /// The rows with each kind of remark, without a project behind them.
    static var preview: some View {
        let page = "The citizens were delivered, with exquisite cruelty, to the Moors of the desert.¹ A venerable train of bishops 2 accompanied them.\n¹ See Procopius de Bell. Vandal. l. i. c. 7, p. 197.\n& See this story in Victor, ii. 8-12, p. 30-34."
        let structure = DocumentStructure.analyze([DocumentStructure.Source(pageNumber: 1, text: page)])
        let text = page as NSString
        return List((structure[page: 1]?.footnotes ?? []).enumerated().map { Note(id: $0.offset, label: $0.element.label, text: body(of: $0.element, in: text), remarks: remarks(on: $0.element, in: text)) }) { FootnoteRow(note: $0) }
            .frame(width: 480, height: 240)
    }
}
#endif
