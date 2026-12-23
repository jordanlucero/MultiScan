//
//  SmartCleanupModel.swift
//  MultiScan
//
//  Owns Smart Cleanup for one project: the analysis of its pages (`DocumentStructure`), the suggestions for the page on screen, and the edits that apply them. `ReviewView` owns one per project and surfaces it in the Smart Cleanup pane (macOS/iPad) or the toolbar's overflow menu (iPhone).
//
//  ## When it is analyzed
//  The analysis is of the whole project, so turning a page needs no new one: its suggestions are there at once. It is made when the first page has been looked at for a moment, and again when the pages' text or order have changed. That is told by the pages' fingerprints (`TextExportCacheService.fingerprints(of:)`), checked once the page turning has settled — it is a query, and there is no hurry: a suggestion made from an older text does no harm, because an edit only touches what is still there exactly as it was found (`TextManipulationService.remove(_:from:)`).
//
//  Anything else on screen that needs the analysis of the open project can have the same one (`structure()`).
//
//  ## Where edits land
//  The current page may be open in a live `PageTextController`. When it is, its edits go through the controller so they join the editor's undo stack. Every other page is edited model-side, reading from the export cache entry rather than the page's external storage. Batch edits load the cache once, mutate every entry in memory, and save it once.
//

import Foundation
import Observation

// MARK: - Suggestions

/// Something Smart Cleanup can take out: a page number or a header, from one page or from all that have it.
nonisolated struct SmartCleanupOption: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    /// What undoing it is called.
    let actionName: String
    /// What goes, by page number.
    let pieces: [Int: [PageFurniture]]

    static func == (a: Self, b: Self) -> Bool { a.id == b.id && a.label == b.label && a.pieces == b.pieces }

    /// The suggestions for a page: its page numbers, then its headers — each from this page and from every page that has it — and last the page numbers of the whole project.
    ///
    /// A page number is called what the page says, not what it should say: "Remove page number (108)" has to be recognizable on a page 103 that was misread.
    static func options(from structure: DocumentStructure, forPage pageNumber: Int) -> [SmartCleanupOption] {
        guard let page = structure[page: pageNumber] else { return [] }
        var options: [SmartCleanupOption] = []

        // The same number at the top and at the bottom is one suggestion; the two numbers of a two-page scan are two.
        var numbers: [(value: Int, pieces: [PageFurniture])] = []
        for piece in page.furniture {
            guard case .pageNumber(let value) = piece.kind else { continue }
            if let index = numbers.firstIndex(where: { $0.value == value }) { numbers[index].pieces.append(piece) } else { numbers.append((value, [piece])) }
        }
        for number in numbers {
            let text = number.pieces[0].text
            options.append(SmartCleanupOption(
                id: "number-\(pageNumber)-\(number.value)",
                label: String(localized: "Remove page number (\(numberText(text))) from this page"),
                actionName: String(localized: "Remove Page Number"),
                pieces: [pageNumber: number.pieces]
            ))
        }

        // The parts of a header that came out in several lines are one header.
        var headers: [(text: Int?, pieces: [PageFurniture])] = []
        for piece in page.furniture {
            guard case .runningText(let text) = piece.kind else { continue }
            if let text, let index = headers.firstIndex(where: { $0.text == text }) { headers[index].pieces.append(piece) } else { headers.append((text, [piece])) }
        }
        for (index, header) in headers.enumerated() {
            let shown = header.pieces.map(\.text).joined(separator: " ")
            options.append(SmartCleanupOption(
                id: "header-\(pageNumber)-\(index)-\(shown)",
                label: String(localized: "Remove \"\(shown)\" from this page"),
                actionName: String(localized: "Remove Header"),
                pieces: [pageNumber: header.pieces]
            ))
            guard let text = header.text, let first = structure.runningTexts[text].pages.first, let last = structure.runningTexts[text].pages.last, first < last else { continue }
            var pieces: [Int: [PageFurniture]] = [:]
            for number in structure.runningTexts[text].pages {
                pieces[number] = structure[page: number]?.furniture.filter { $0.kind == .runningText(text) }
            }
            options.append(SmartCleanupOption(
                id: "headers-\(text)-\(first)-\(last)",
                label: String(localized: "Remove \"\(structure.runningTexts[text].text)\" from pages \(first)–\(last)"),
                actionName: String(localized: "Remove Header"),
                pieces: pieces
            ))
        }

        // Of the whole project only what is certain: nobody looks at each of these.
        var all: [Int: [PageFurniture]] = [:]
        for page in structure.pages {
            let pieces = page.furniture.filter { $0.isPageNumber && $0.isCertain }
            if !pieces.isEmpty { all[page.pageNumber] = pieces }
        }
        if all.count >= 2 {
            options.append(SmartCleanupOption(
                id: "numbers",
                label: String(localized: "Remove detected page numbers from the entire document"),
                actionName: String(localized: "Remove Page Number"),
                pieces: all
            ))
        }
        return options
    }

    /// A page number without its dashes, brackets and the word "Page".
    private static func numberText(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces).union(.symbols))
        return trimmed.isEmpty ? text : trimmed
    }
}

// MARK: - Model

@Observable
final class SmartCleanupModel {

    // MARK: State

    /// Suggestions for the page that was last asked about.
    private(set) var options: [SmartCleanupOption] = []

    /// True until there is a first analysis to take suggestions from.
    private(set) var isAnalyzing = false

    @ObservationIgnored private let document: Document
    @ObservationIgnored private var analysisTask: Task<Void, Never>?

    /// The last analysis, and the pages as they were when it was made.
    private struct Analysis {
        var structure: DocumentStructure
        var fingerprints: [Int: Date]
    }
    @ObservationIgnored private var analysis: Analysis?

    /// How long a page has to stay on screen before anything is computed for it.
    private static let settlingDelay: Duration = .milliseconds(600)

    init(document: Document) {
        self.document = document
    }

    // MARK: Analysis

    /// Shows the suggestions for `pageNumber`: at once from the analysis there is, and again if that turns out to be out of date.
    /// Pass `enabled: false` when the UI that shows the results is hidden.
    func scheduleAnalysis(forPage pageNumber: Int?, enabled: Bool = true) {
        analysisTask?.cancel()
        guard enabled, let pageNumber else {
            options = []
            isAnalyzing = false
            return
        }
        options = analysis.map { SmartCleanupOption.options(from: $0.structure, forPage: pageNumber) } ?? []
        isAnalyzing = analysis == nil
        analysisTask = Task {
            do {
                try await Task.sleep(for: Self.settlingDelay)
            } catch {
                return // Cancelled — the user navigated away
            }
            await showOptions(forPage: pageNumber)
        }
    }

    /// Analyzes again with no delay. Used after a cleanup action, so what was applied disappears.
    func reanalyzeImmediately(forPage pageNumber: Int?, liveController: PageTextController? = nil) {
        analysisTask?.cancel()
        options = []

        guard let pageNumber else {
            isAnalyzing = false
            return
        }

        isAnalyzing = true
        analysisTask = Task {
            // Flush pending editor edits so the cache reflects the latest text
            liveController?.saveNow()
            await showOptions(forPage: pageNumber)
        }
    }

    private func showOptions(forPage pageNumber: Int) async {
        let structure = await structure()
        guard !Task.isCancelled else { return }
        let current = structure.map { SmartCleanupOption.options(from: $0, forPage: pageNumber) } ?? []
        // The usual case is that nothing has changed. Left alone then, so the list doesn't blink.
        if options != current { options = current }
        isAnalyzing = false
    }

    /// The analysis of the project as it is now — the one there is, if nothing has changed since. `nil` when the pages' text can't be had from the export cache, or the project is gone.
    func structure() async -> DocumentStructure? {
        if let structure = await currentStructure() { return structure }

        // No cache that can be used: none yet (a project from before the cache existed), an older version of it, or one that no longer matches the pages (two devices edited the project; one cache blob survived the merge). Nothing else ever puts that right — the options that rebuild the cache can't be offered without one — so the pane said "No suggestions" for that project for good. Rebuilt here, once per open project, and not while an import is still writing pages.
        guard !hasRebuiltCache, !Task.isCancelled, isLive, !ProjectImportPipeline.shared.isImporting(document) else { return nil }
        hasRebuiltCache = true
        TextExportCacheService.rebuildCache(for: document)
        return await currentStructure()
    }

    /// The cache was rebuilt for this project during this session (see `structure()`). Once is enough: a cache that still doesn't match afterwards won't by being rebuilt again.
    @ObservationIgnored private var hasRebuiltCache = false

    private var isLive: Bool { document.modelContext != nil && !document.isDeleted }

    private func currentStructure() async -> DocumentStructure? {
        guard isLive else { return nil }
        // Collected here (cheap — stored columns only) so the freshness check can run alongside the decode off the main actor. Suggesting removals from a cache that diverged from the pages would delete text the user never sees.
        let fingerprints = TextExportCacheService.fingerprints(of: document)
        if let analysis, analysis.fingerprints == fingerprints { return analysis.structure }
        guard let cacheData = document.textExportCache,
              let structure = await DocumentStructure.analysis(ofCache: cacheData, fingerprints: fingerprints) else { return nil }
        analysis = Analysis(structure: structure, fingerprints: fingerprints)
        return structure
    }

    // MARK: Applying options

    /// Applies a cleanup option and re-analyzes.
    ///
    /// - Parameters:
    ///   - currentPageNumber: the page shown in the editor, if any.
    ///   - liveController: the editor for that page. Edits to the current page alone go through it so they join its undo stack; pass `nil` (the compact layout) to edit model-side.
    /// - Returns: `true` when the current page's stored text was rewritten *behind* the editor's back, meaning the host must reload it.
    @discardableResult
    func apply(
        _ option: SmartCleanupOption,
        currentPageNumber: Int?,
        liveController: PageTextController?
    ) -> Bool {
        var currentPageNeedsReload = false
        if let currentPageNumber, let liveController, option.pieces.count == 1, let pieces = option.pieces[currentPageNumber] {
            liveController.removeFurniture(pieces, actionName: option.actionName)
        } else {
            currentPageNeedsReload = removeFromPages(option.pieces, currentPageNumber: currentPageNumber, liveController: liveController)
        }

        // A reloaded editor has no pending edits to flush
        reanalyzeImmediately(
            forPage: currentPageNumber,
            liveController: currentPageNeedsReload ? nil : liveController
        )
        return currentPageNeedsReload
    }

    /// Edits pages model-side: loads the cache once (no page's external storage), changes every entry in memory, writes each page's text, and saves the cache once.
    /// - Returns: whether the page currently in the editor was among those modified.
    private func removeFromPages(
        _ pieces: [Int: [PageFurniture]],
        currentPageNumber: Int?,
        liveController: PageTextController?
    ) -> Bool {
        liveController?.saveNow()

        guard var cache = TextExportCacheService.loadFreshCache(from: document, rebuildIfStale: true) else { return false }
        let pages = Dictionary(document.unwrappedPages.map { ($0.pageNumber, $0) }, uniquingKeysWith: { first, _ in first })
        var modifiedPages: Set<Int> = []

        for index in cache.pages.indices {
            let pageNumber = cache.pages[index].pageNumber
            guard let furniture = pieces[pageNumber], let page = pages[pageNumber],
                  let decoded = cache.pages[index].decodedText() else { continue }

            let working = NSMutableAttributedString(attributedString: decoded)
            TextManipulationService.remove(furniture, from: working)
            guard working.length != decoded.length else { continue }

            let cleaned = NSAttributedString(attributedString: working)
            page.attributedText = cleaned
            cache.pages[index] = PageCacheEntry(
                pageNumber: pageNumber,
                fileName: cache.pages[index].fileName,
                attributedText: cleaned,
                pageLastModified: page.lastModified
            )
            modifiedPages.insert(pageNumber)
        }

        guard !modifiedPages.isEmpty else { return false }
        TextExportCacheService.saveCache(cache, to: document)
        return currentPageNumber.map(modifiedPages.contains) ?? false
    }
}
