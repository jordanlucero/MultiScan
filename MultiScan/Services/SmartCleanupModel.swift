//
//  SmartCleanupModel.swift
//  MultiScan
//
//  Owns Smart Cleanup for one project: the analysis of its pages (`DocumentStructure`), the suggestions for the page on screen, and the edits that apply them. `ReviewView` owns one per project and surfaces it in the Smart Cleanup pane (macOS/iPad) or the toolbar's overflow menu (iPhone).
//
//  ## When it is analyzed
//  The analysis is of the whole project, so turning a page needs no new one: its suggestions are there at once. It is made when the first page has been looked at for a moment, and again when the pages' text or order have changed. That is told by the pages' fingerprints (`TextExportCacheService.fingerprints(of:)`), checked once the page turning has settled. There is no hurry: a suggestion made from an older text can be on screen for a while, but it can't be applied. What another device has written is in the store only, so the store is asked, off the main actor (`storedFingerprints()`). The pages themselves are only looked up again (`Document.refetchWithPages()`) when something has changed: that takes the main actor 60 ms in a project of 3,000 pages, just when someone who turned the page begins to scroll or type.
//
//  **An option is only ever applied from an analysis of the pages as they are now.** That each piece is looked up again in the text (`TextManipulationService.remove(_:from:)`) isn't enough. A page number deleted by hand is still "found" in a list that has a line with the same number, and once a page was inserted in front, "THE SIEGE" at the top of page 6 is the chapter's title and no longer its running head. So `apply` checks the fingerprints, takes the pieces from the current analysis, and does nothing when the option isn't among its suggestions any more. Even a new analysis can take the figure in the list for the page's number, once the real one is gone. So a page that was edited since the option was offered only loses what was offered: what is still as far from its end of the page as it was then, on a page with as many lines that say the same (`SmartCleanupOption.asOffered(by:)`). Whoever calls it awaits `structure()` first, which makes that analysis if there is none.
//
//  Anything else on screen that needs the analysis of the open project can have the same one (`structure()`).
//
//  ## Where edits land
//  The current page may be open in a live `PageTextController`. When it is, its edits go through the controller so they join the editor's undo stack. Every other page is edited model-side. Such an edit loads the cache once, changes every entry in memory, and saves it once. It can take something from every page of the project, so it comes back as a `SmartCleanupChange`, which the caller registers for undo.
//
//  The text that is edited is the page's own, never the copy in the cache. The two are the same, except where an entry has no date to tell by (`PageCacheEntry.pageLastModified`): the old text would then be written over a newer one. The page is read anyway, for the undo.
//

import Accessibility
import Foundation
import Observation
import SwiftData

// MARK: - Suggestions

/// Something Smart Cleanup can take out: a page number or a header, from one page or from all that have it.
nonisolated struct SmartCleanupOption: Identifiable, Equatable, Sendable {
    /// What is removed and from which pages, by their place in the project. Two analyses that give an option the same `id` mean the same by it.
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
    /// - Parameter labels: what the project's pages are called on screen, for the options that name some.
    static func options(from structure: DocumentStructure, forPage pageNumber: Int, labels: PageLabels) -> [SmartCleanupOption] {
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
            let running = structure.runningTexts[text].text
            // From the first to the last, as one stretch: a header of the left pages is on every other one, and all of them listed would say less.
            let pages = labels.rangeDescription(ofPages: Array(first...last))
            options.append(SmartCleanupOption(
                id: "headers-\(text)-\(first)-\(last)-\(running)",
                label: String(localized: "Remove \"\(running)\" from pages \(pages)", comment: "A Smart Cleanup suggestion. The placeholders are the header and the pages it runs on, e.g. Remove \"The Siege\" from pages 6–312"),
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

    /// This option, as the current analysis has it, without what `earlier` — the same option as it was offered — didn't have: on a page edited since, another line with the same words. `nil` when nothing is left.
    ///
    /// Typing in the body of a page leaves its header where it was, and its foot as far from the end as it was. That tells them from everything in between, but not from a line that has moved up into the place of a deleted one: the chapter's title under a header with the same words, the last figure in a list above the page's number. The page then has one such line fewer than it had.
    func asOffered(by earlier: SmartCleanupOption) -> SmartCleanupOption? {
        var kept: [Int: [PageFurniture]] = [:]
        for (page, current) in pieces {
            let offered = earlier.pieces[page] ?? []
            let same = current.filter { piece in
                offered.contains { $0.text == piece.text && $0.copies == piece.copies && ($0.isAtTop ? $0.range.location == piece.range.location : $0.lengthAfter == piece.lengthAfter) }
            }
            if !same.isEmpty { kept[page] = same }
        }
        return kept.isEmpty ? nil : SmartCleanupOption(id: id, label: label, actionName: actionName, pieces: kept)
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
    /// Counts `forgetAnalysis()`, so that an analysis that was under way then isn't kept.
    @ObservationIgnored private var analysisGeneration = 0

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
        options = analysis.map { options(from: $0.structure, forPage: pageNumber) } ?? []
        isAnalyzing = analysis == nil
        // Weakly: an analysis nobody waits for ends with the project it is of.
        analysisTask = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.settlingDelay)
            } catch {
                return // Cancelled — the user navigated away
            }
            await self?.showOptions(forPage: pageNumber)
        }
    }

    /// Lets go of the analysis and what was suggested from it, because the pages have been moved or rewritten. Without this, every page turn would bring the old suggestions back until the new analysis is done. Follow it with `scheduleAnalysis`.
    func forgetAnalysis() {
        analysisGeneration += 1
        analysis = nil
        options = []
    }

    /// Analyzes again with no delay. Used after a cleanup action, so what was applied disappears.
    private func reanalyzeImmediately(forPage pageNumber: Int?) {
        analysisTask?.cancel()
        forgetAnalysis()

        guard let pageNumber else {
            isAnalyzing = false
            return
        }

        isAnalyzing = true
        analysisTask = Task { [weak self] in
            await self?.showOptions(forPage: pageNumber)
        }
    }

    private func options(from structure: DocumentStructure, forPage pageNumber: Int) -> [SmartCleanupOption] {
        guard document.isLive else { return [] }
        return SmartCleanupOption.options(from: structure, forPage: pageNumber, labels: document.pageLabels())
    }

    private func showOptions(forPage pageNumber: Int) async {
        guard !Task.isCancelled else { return }
        let structure = await structure()
        guard !Task.isCancelled else { return }
        // Nothing can be suggested yet; `ReviewView` asks again when the last page has been read.
        guard structure != nil || !isCacheBehind else {
            options = []
            isAnalyzing = true
            return
        }
        let current = structure.map { options(from: $0, forPage: pageNumber) } ?? []
        // The usual case is that nothing has changed. Left alone then, so the list doesn't blink.
        if options != current { options = current }
        isAnalyzing = false
    }

    /// The analysis of the project as it is now — the one there is, if nothing has changed since. `nil` when the pages' text can't be had from the export cache, or the project is gone.
    func structure() async -> DocumentStructure? {
        if let structure = await currentStructure() { return structure }

        // No cache that can be used: none yet (a project from before the cache existed), an older version of it, or one that no longer matches the pages (two devices edited the project; one cache blob survived the merge). Nothing else puts that right — the options that write the cache can't be offered without one — so the pane said "No suggestions" for that project for good. Rebuilt here, as often as it happens: another device can bring it about again at any time. Not while an import is still writing pages or several are being read again, and not while two pages have the same number (no fingerprints), when no cache can match.
        guard !Task.isCancelled, document.existsInStore, !isCacheBehind, !ProjectImportPipeline.shared.isImporting(document) else { return nil }
        // Again, after the wait: rebuilding reads the text of every page.
        document.refetchWithPages()
        let fingerprints = TextExportCacheService.fingerprints(of: document)
        guard !fingerprints.isEmpty, fingerprints != unmatchedPages else { return nil }
        TextExportCacheService.rebuildCache(for: document)
        let structure = await currentStructure()
        unmatchedPages = structure == nil ? fingerprints : nil
        return structure
    }

    /// Set while several pages are being read again. The cache is behind on purpose then, and written once after the last of them (`NavigationState.finishBatch`). Rebuilding it reads every page of the project, on the main actor, and would be wasted with the next page that is read.
    @ObservationIgnored var isCacheBehind = false

    /// The pages for which a rebuilt cache didn't match either. It won't by being rebuilt again until something about them has changed, and rebuilding reads every page.
    @ObservationIgnored private var unmatchedPages: [Int: Date]?

    /// The pages' fingerprints as the store has them, which can be ahead of what the page objects here say. `nil` when they can't be told: the project isn't saved yet, or two pages have the same number.
    private func storedFingerprints() async -> [Int: Date]? {
        guard document.isLive, let container = document.modelContext?.container, !document.persistentModelID.isTemporary,
              let pages = await PageRow.loadRows(ofProject: document.persistentModelID, uuid: document.uuid, in: container) else { return nil }
        var result: [Int: Date] = [:]
        for page in pages {
            guard result.updateValue(page.lastModified, forKey: page.pageNumber) == nil else { return nil }
        }
        return result
    }

    private func currentStructure() async -> DocumentStructure? {
        // Nothing has changed, neither in the store nor here, where a change may not be saved yet. In this order: once the store has the pages that were analyzed, none of them was deleted elsewhere, and they can be read.
        if let analysis, case let generation = analysisGeneration, await storedFingerprints() == analysis.fingerprints,
           generation == analysisGeneration, document.existsInStore,
           TextExportCacheService.fingerprints(of: document) == analysis.fingerprints {
            return analysis.structure
        }
        guard document.existsInStore else { return nil }
        document.refetchWithPages()
        // Collected here (cheap — stored columns only) so the freshness check can run alongside the decode off the main actor. Suggesting removals from a cache that diverged from the pages would delete text the user never sees.
        var fingerprints = TextExportCacheService.fingerprints(of: document)
        if let analysis, analysis.fingerprints == fingerprints { return analysis.structure }
        let generation = analysisGeneration
        guard let cacheData = document.textExportCache else { return nil }
        var analyzed = await DocumentStructure.analysis(ofCache: cacheData, fingerprints: fingerprints)
        // A page was typed on, here or on another device, since the cache was written. That is no reason to write it: only the device that is typed on does. (See "Entries that are behind" in TextExportCacheService.swift.)
        // While several pages are read again (`isCacheBehind`) there is nothing to suggest until the last of them.
        if analyzed == nil, !isCacheBehind, !Task.isCancelled, generation == analysisGeneration, document.existsInStore, let current = currentCache() {
            fingerprints = current.fingerprints
            analyzed = await DocumentStructure.analysis(ofCache: current.data, fingerprints: fingerprints)
        }
        guard let structure = analyzed else { return nil }
        if generation == analysisGeneration {
            analysis = Analysis(structure: structure, fingerprints: fingerprints)
        }
        return structure
    }

    /// The export cache as it would be written now, with the dates of the pages it is of. `nil` when it can't be brought up to date.
    private func currentCache() -> (data: Data, fingerprints: [Int: Date])? {
        guard let stored = TextExportCacheService.loadCache(from: document),
              let cache = TextExportCacheService.broughtUpToDate(stored, for: document)?.cache else { return nil }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return (try? encoder.encode(cache)).map { ($0, TextExportCacheService.fingerprints(of: document)) }
    }

    // MARK: Applying options

    /// Applies a cleanup option and re-analyzes. **Await `structure()` first**: without an analysis of the pages as they are now, or when that one doesn't suggest `option` any more, nothing is edited and the suggestions are only worked out again (see the top of the file).
    ///
    /// VoiceOver is told here when nothing was edited. What was cleaned up is announced by `ReviewView`.
    ///
    /// - Parameters:
    ///   - currentPageNumber: the page the option was offered for, which is the one shown in the editor.
    ///   - liveController: the editor for that page. Edits to the current page alone go through it so they join its undo stack; pass `nil` to edit model-side.
    /// - Returns: what was rewritten *behind* the editor's back: to be registered for undo, and when it covers the current page, the host must reload the editor. `nil` when the edit went through the editor, or there was none.
    @discardableResult
    func apply(
        _ option: SmartCleanupOption,
        currentPageNumber: Int,
        liveController: PageTextController?
    ) -> SmartCleanupChange? {
        // What was typed and not saved yet is part of the pages as they are now.
        liveController?.saveNow()
        var change: SmartCleanupChange?
        var hasEdited = false
        if let option = upToDate(option, forPage: currentPageNumber) {
            if let liveController, option.pieces.count == 1, let pieces = option.pieces[currentPageNumber] {
                hasEdited = liveController.removeFurniture(pieces, actionName: option.actionName)
            } else {
                change = removeFromPages(option)
                hasEdited = change != nil
            }
        }
        if !hasEdited, document.existsInStore {
            AccessibilityNotification.Announcement(String(localized: "Nothing was removed.", comment: "VoiceOver announcement after a Smart Cleanup suggestion was chosen that didn’t fit the text any more")).post()
        }
        reanalyzeImmediately(forPage: currentPageNumber)
        return change
    }

    /// `option` as an analysis of the pages as they are now has it. `nil` when there is no such analysis, the option isn't in it, or nothing is left of what it offered.
    private func upToDate(_ option: SmartCleanupOption, forPage pageNumber: Int) -> SmartCleanupOption? {
        guard let analysis, document.existsInStore else { return nil }
        document.refetchWithPages()
        let fingerprints = TextExportCacheService.fingerprints(of: document)
        // None when two pages have the same number: a piece's page number then doesn't say which page it is on.
        guard !fingerprints.isEmpty, fingerprints == analysis.fingerprints else { return nil }
        return options(from: analysis.structure, forPage: pageNumber).first { $0.id == option.id }?.asOffered(by: option)
    }

    /// Edits pages model-side: changes each page's text and its cache entry in memory, and writes the cache and the store once.
    /// - Returns: the pages' texts before and after, or `nil` when nothing was changed.
    private func removeFromPages(_ option: SmartCleanupOption) -> SmartCleanupChange? {
        // Only with a cache that matches: it is what the pages were analyzed from, and it knows a page by its number, as `option` does. One that doesn't match (another device's came in just now) is rebuilt by the analysis that follows.
        guard let stored = TextExportCacheService.loadCache(from: document), var cache = TextExportCacheService.broughtUpToDate(stored, for: document)?.cache else { return nil }
        let pages = Dictionary(document.unwrappedPages.map { ($0.pageNumber, $0) }, uniquingKeysWith: { first, _ in first })
        var changed: [(page: Page, before: SmartCleanupChange.StoredText, after: SmartCleanupChange.StoredText)] = []

        for index in cache.pages.indices {
            let entry = cache.pages[index]
            guard let furniture = option.pieces[entry.pageNumber], let page = pages[entry.pageNumber] else { continue }

            let text = page.attributedText
            let working = NSMutableAttributedString(attributedString: text)
            TextManipulationService.remove(furniture, from: working)
            guard working.length != text.length else { continue }

            let before = SmartCleanupChange.StoredText(of: page)
            let cleaned = NSAttributedString(attributedString: working)
            page.attributedText = cleaned
            changed.append((page, before, SmartCleanupChange.StoredText(of: page)))
            cache.pages[index] = PageCacheEntry(
                pageNumber: entry.pageNumber,
                fileName: entry.fileName,
                attributedText: cleaned,
                encoded: page.richTextData,
                pageLastModified: page.lastModified
            )
        }

        guard !changed.isEmpty else { return nil }
        TextExportCacheService.saveCache(cache, to: document)
        document.modelContext?.saveOrReport()
        // Identities last: a page that had never been saved has its lasting one only now.
        return SmartCleanupChange(actionName: option.actionName, pages: changed.map {
            SmartCleanupChange.PageChange(pageID: $0.page.persistentModelID, before: $0.before, after: $0.after)
        })
    }
}
