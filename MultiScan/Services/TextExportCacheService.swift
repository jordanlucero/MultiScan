//
//  TextExportCacheService.swift
//  MultiScan
//
//  Manages a pre-computed cache of page text data for efficient document export and Smart Cleanup analysis.
//
//  ## Purpose
//  SwiftData's `@Attribute(.externalStorage)` stores each page's rich text in a separate external file. When exporting, loading N pages means N sequential disk reads on the main thread, which freezes the UI for large documents (500+ pages can take minutes).
//
//  This service maintains a single cached file containing all pages' text data. Export loads one file instead of N, dramatically improving performance.
//
//  ## Cache Format (version 3)
//  Each entry stores the page's text twice, for different consumers:
//  - `rtfData`: the RTF bytes (same format as `Page.richTextData`) — used by export, which needs formatting.
//  - `plainText`: pre-extracted plain text — used by Smart Cleanup analysis, which never needs to decode an attributed string at all.
//  Word/char counts are pre-computed for separator metadata.
//
//  The container is encoded as a binary property list (compact for Data blobs).
//  Caches of an earlier version don't decode and are rebuilt from the pages once. ⚠️ Version 1 (1.5 and 1.6) can hold the only copy of a page's text that is left, so nothing writes over it before `recoverText(of:)` has been there.
//
//  ## Sync Strategy
//  The cache must stay in sync with page data. Updates happen at these points:
//  - **Document creation (after OCR)**: Build initial cache from pages in memory
//  - **Page text save**: When the page is left, or before something needs the project's text (`catchUp`). ⚠️ Not at each save. See "Entries that are behind"
//  - **Page add**: Make room (`shiftEntries`), and add the entries when the pages have been read (`replaceEntries`, or `reconcile` when an import ends)
//  - **Page delete**: Remove entries and renumber subsequent pages
//  - **Page reorder**: Swap pageNumbers in affected entries
//
//  Entries know their page by its number. While two pages of a project have the same number (two devices each added one), no cache can say which is which, so none counts as fresh until the pages have been renumbered.
//
//  ## Entries that are behind
//  While a page is being typed on, its text is saved after every pause and the cache isn't (`PageTextController.savePage`). **Nothing is held back in memory**: the old entry stays where it is, with the date of the text it was made from. The page has a new date, so the entry is known to be behind wherever it ends up. Pages can be moved, deleted and put in between in the meantime: that renumbers the entry along with its page, date and all.
//  Two devices that edit different pages of one project leave a cache behind as well.
//  - `broughtUpToDate` makes the few entries that are behind anew, in memory, for whoever reads the cache. Reading is no reason to write: the cache goes to iCloud whole, and the device that is being typed on writes it anyway.
//  - `catchUp` does the same and stores it.
//
//  ## Changes from another device
//  Every text save elsewhere writes this property, too, and a cache of more than about 100 KB is a file of its own. The object held here goes on naming the file it knew, and reading one that has been replaced or deleted isn't an error but an exception that ends the app. So nothing reads `Document.textExportCache` without having had the project looked up in the same turn: here `storedData(of:)` sees to it, elsewhere `Document.refetchWithPages()` does. A store in memory has no such files, so a test about this needs one on disk.
//
//  ## A full disk
//  Writing such a file can end the app as well (`ModelContext.hasRoom`), and it is written with every save of typed text. Without room for it the cache is left as it was (`saveCache`). That loses nothing: it no longer matches the pages, which every reader checks, and is made again when there is room.
//
//  ## Thread Safety
//  The mutation helpers are main-actor isolated (the project default) since they write SwiftData models on the main context. The cache value types and the decode/freshness primitives are `nonisolated` so raw cache Data can be decoded and checked off the main actor (Smart Cleanup analysis, export building, `ProjectStore`).
//

import Foundation
import SwiftData

// MARK: - Cache Data Structures

/// Container for all cached page text data.
/// Serialized to `Document.textExportCache` as binary-plist-encoded `Data`.
nonisolated struct TextExportCache: Codable, Sendable {
    /// Version number for cache format migrations.
    /// Increment this when changing the structure to trigger automatic rebuild.
    /// - v1: JSON container, entries held Codable AttributedString (pre-TextKit 2)
    /// - v2: binary plist container, entries hold RTF data + plain text
    /// - v3: same shape as v2. Development builds wrote v2 entries without text for pages of a 1.6 library they couldn't read, and marked them as current; the counts left tables out.
    static let currentVersion = 3

    var version: Int = currentVersion
    var pages: [PageCacheEntry]

    init(pages: [PageCacheEntry] = []) {
        self.pages = pages
    }
}

/// Cached data for a single page, containing everything needed for export and analysis.
nonisolated struct PageCacheEntry: Codable, Sendable {
    let pageNumber: Int
    let fileName: String?

    /// The page's rich text content as RTF bytes — or flattened RTFD when the page has inline attachments (decode with `RichTextArchiver.attributedString(from:)`, which sniffs both). Attachments are tiny references, so RTFD entries stay small.
    let rtfData: Data

    /// Pre-extracted plain text for the analysis of the project's pages (`DocumentStructure`). **Without tables**, unlike `Page.plainText`: what the analysis finds is looked up again in the page's text, where a table is a single placeholder.
    let plainText: String

    /// Pre-computed word count for separator metadata. Tables count, as they do everywhere else.
    let wordCount: Int

    /// Pre-computed character count for separator metadata.
    let charCount: Int

    /// The source page's `lastModified` at the moment this entry was written — the freshness
    /// fingerprint checked by `TextExportCacheService.isFresh(_:against:)`.
    ///
    /// Optional because caches written before fingerprinting exist on disk (and sync). A `nil` fingerprint means "unverifiable", not "stale": rejecting those would force a full N-external-read rebuild of every document on upgrade. Entries gain fingerprints as pages are written, so the unverifiable window closes on its own.
    let pageLastModified: Date?

    /// Creates an entry from a Page's current data.
    /// Call this when the page's text is already loaded in memory.
    init(from page: Page) {
        self.init(
            pageNumber: page.pageNumber,
            fileName: page.originalFileName,
            attributedText: page.attributedText,
            pageLastModified: page.lastModified
        )
    }

    /// Creates an entry from an attributed string that's already in memory.
    ///
    /// - Parameter pageLastModified: the source page's `lastModified` *after* the write that
    ///   produced `attributedText`. Pass `nil` only when no page backs this entry.
    /// - Parameter encoded: `attributedText` as RTF/RTFD, when the caller has just encoded it anyway.
    init(pageNumber: Int, fileName: String?, attributedText: NSAttributedString, encoded: Data? = nil, pageLastModified: Date?) {
        self.pageNumber = pageNumber
        self.fileName = fileName
        self.rtfData = encoded ?? RichTextArchiver.richTextData(from: attributedText) ?? Data()
        self.plainText = attributedText.string.strippingAttachmentCharacters()
        let counted = InlineAttachments.searchablePlainText(of: attributedText)
        self.wordCount = TextStatistics.wordCount(of: counted)
        self.charCount = TextStatistics.characterCount(of: counted)
        self.pageLastModified = pageLastModified
    }

    /// Creates an entry with raw fields (renumbering operations — no decode/encode).
    init(pageNumber: Int, fileName: String?, rtfData: Data, plainText: String, wordCount: Int, charCount: Int, pageLastModified: Date?) {
        self.pageNumber = pageNumber
        self.fileName = fileName
        self.rtfData = rtfData
        self.plainText = plainText
        self.wordCount = wordCount
        self.charCount = charCount
        self.pageLastModified = pageLastModified
    }

    /// Returns a copy of this entry with a different page number (no decode/encode).
    /// Reordering doesn't touch page text, so the fingerprint carries over unchanged.
    func renumbered(to newPageNumber: Int) -> PageCacheEntry {
        PageCacheEntry(
            pageNumber: newPageNumber,
            fileName: fileName,
            rtfData: rtfData,
            plainText: plainText,
            wordCount: wordCount,
            charCount: charCount,
            pageLastModified: pageLastModified
        )
    }

    /// Decodes the entry's rich text for editing/removal operations (RTF or RTFD).
    func decodedText() -> NSAttributedString? {
        guard !rtfData.isEmpty else { return nil }
        let decoded = RichTextArchiver.attributedString(from: rtfData)
        return decoded.length == 0 && !plainText.isEmpty ? nil : decoded
    }
}

// MARK: - Cache Service

/// Service for managing the text export cache on a Document.
///
/// ## Usage
/// ```swift
/// // After OCR completes and pages are added: TextExportCacheService.buildInitialCache(for: document, from: pages)
///
/// // After page text is saved: TextExportCacheService.updateEntry(pageNumber: 3, attributedText: text, in: document)
///
/// // After pages are deleted: TextExportCacheService.removeEntries(pageNumbers: [5], from: document)
///
/// // For export: if let cache = TextExportCacheService.loadFreshCache(from: document) {
///     // Use cache.pages for export
/// }
/// ```
enum TextExportCacheService {

    // MARK: - Cache Building

    /// Builds the initial cache from pages that are already in memory.
    ///
    /// Call this immediately after OCR completes, while page data is still loaded.
    /// This avoids triggering external storage loads since the data is already available.
    ///
    /// - Parameters:
    ///   - document: The document to store the cache on
    ///   - pages: Array of pages with their text already loaded
    static func buildInitialCache(for document: Document, from pages: [Page]) {
        let entries = pages.inPageOrder().map { PageCacheEntry(from: $0) }

        let cache = TextExportCache(pages: entries)
        saveCache(cache, to: document)
    }

    /// Rebuilds the cache from scratch by loading all page data.
    ///
    /// **Warning**: This triggers external storage loads for all pages.
    /// Only use as a fallback for cache recovery or migration (e.g., a v1 cache).
    ///
    /// - Parameter document: The document to rebuild the cache for
    static func rebuildCache(for document: Document) {
        // The stored text of every page is read, and that of a page another device has changed or deleted is only found (or known to be gone) after a look at the store.
        guard document.existsInStore else { return }
        let pages = document.pagesInStore()
        recoverText(of: document)
        // This intentionally loads all pages - it's a recovery operation
        buildInitialCache(for: document, from: pages)
    }

    // MARK: - Catching Up

    /// `cache` as it would be if it had been written now: the entries that are behind their pages are made from them again. In memory; see "Entries that are behind" at the top of the file.
    ///
    /// `nil` when more is wrong with it than that: pages without an entry or entries without a page, two pages with one number, or so many entries behind (`limit`) that reading them from the pages would hold up the caller. `nonisolated`, for the actor that owns `document`, which has been looked up in this turn (`Document.refetchWithPages()` or `loadCache`).
    /// - Returns: the cache, and how many entries were made anew.
    nonisolated static func broughtUpToDate(_ cache: TextExportCache, for document: Document, limit: Int = 40) -> (cache: TextExportCache, updated: Int)? {
        let dates = fingerprints(of: document)
        if isFresh(cache, against: dates) { return (cache, 0) }
        guard !dates.isEmpty, cache.pages.count == dates.count, Set(cache.pages.map(\.pageNumber)) == Set(dates.keys) else { return nil }

        let behind = cache.pages.indices.filter { !matches(cache.pages[$0], dates[cache.pages[$0].pageNumber]) }
        guard behind.count <= limit else { return nil }
        let pages = Dictionary(document.unwrappedPages.map { ($0.pageNumber, $0) }, uniquingKeysWith: { first, _ in first })
        var result = cache
        for index in behind {
            // The page's stored text is read: only with the page looked up, and known to be there (ModelLiveness.swift).
            guard let page = pages[cache.pages[index].pageNumber], page.existsInStore else { return nil }
            page.refetch()
            guard page.recognitionState != .pending else { return nil }
            result.pages[index] = PageCacheEntry(from: page)
        }
        // Looking a page up can have brought another number along.
        return isFresh(result, against: fingerprints(of: document)) ? (result, behind.count) : nil
    }

    /// Stores the cache with every entry up to date. Without a cache that can be read, one is made, which reads all of the pages (once for a project: from before the cache, or with one of an earlier version).
    ///
    /// Leaves a project alone that is being imported into: the import writes the cache when it ends.
    static func catchUp(_ document: Document) {
        guard !ProjectImportPipeline.shared.isImporting(document) else { return }
        guard let cache = loadCache(from: document) else { return rebuildCache(for: document) }
        // What is wrong with one that can't be brought up to date isn't a page that was typed on. Smart Cleanup puts it right when it needs to.
        guard let current = broughtUpToDate(cache, for: document), current.updated > 0 else { return }
        saveCache(current.cache, to: document)
    }

    /// Whether an entry was made from the page's text of that date.
    private nonisolated static func matches(_ entry: PageCacheEntry, _ date: Date?) -> Bool {
        guard let date else { return false }
        // nil fingerprint = written before fingerprinting existed; unverifiable, so accept.
        guard let entryDate = entry.pageLastModified else { return true }
        // Dates round-trip through a binary plist at sub-millisecond precision.
        return abs(entryDate.timeIntervalSince(date)) < 0.001
    }

    // MARK: - Single Page Updates

    /// Updates a page's entry using an attributed string that's already in memory (so the page's external storage is never faulted in).
    ///
    /// - Parameters:
    ///   - pageNumber: The page number to update
    ///   - attributedText: The new rich text content
    ///   - encoded: `attributedText` as RTF/RTFD, when the caller has it: `page.richTextData`, read after the page's text was set. Encoding it again takes as long as the first time.
    ///   - pageLastModified: the page's `lastModified` *after* the write that produced
    ///     `attributedText` — the freshness fingerprint. Read it from the page (a plain stored
    ///     column; this doesn't fault in external storage).
    ///   - document: The document containing the cache
    ///
    /// The whole cache is decoded and written again for the one entry. For a change made once, like an illustration added to a page; typing leaves the cache behind (`catchUp`).
    static func updateEntry(pageNumber: Int, attributedText: NSAttributedString, encoded: Data? = nil, pageLastModified: Date?, in document: Document) {
        guard var cache = loadCache(from: document) else {
            // A project that is still being imported has no cache yet; the import builds it when the last page is read (`reconcile`). Rebuilding here would read every page for each edit made meanwhile.
            if !ProjectImportPipeline.shared.isImporting(document) {
                rebuildCache(for: document)
            }
            return
        }

        if let index = cache.pages.firstIndex(where: { $0.pageNumber == pageNumber }) {
            // Preserve fileName from existing entry
            let existingFileName = cache.pages[index].fileName
            cache.pages[index] = PageCacheEntry(
                pageNumber: pageNumber,
                fileName: existingFileName,
                attributedText: attributedText,
                encoded: encoded,
                pageLastModified: pageLastModified
            )
            saveCache(cache, to: document)
        }
        // If entry doesn't exist, we can't create it without more info - skip update
    }

    // MARK: - Page Add/Remove

    /// Replaces a page's entry wholesale — text, statistics, fingerprint *and* file name — after the page itself was rebuilt behind the editor (separated, rejoined, read again). `updateEntry` keeps the old file name, which is wrong once a page becomes "scan.jpg (1 of 2)".
    /// Reads `page.attributedText`, so call it right after the write, while the text is in memory.
    static func replaceEntry(for page: Page, in document: Document) {
        replaceEntries(for: [page], in: document)
    }

    /// `replaceEntry(for:in:)` for several pages, in one write (a cleanup of the whole project undone, deleted pages brought back).
    ///
    /// A page that hasn't been read is left out, as `reconcile` does: with an empty entry for it the cache would count as complete.
    /// - Parameter newNumbers: old → new page number, when other pages have moved as well (pages were put in between them); as for `renumberEntries`.
    static func replaceEntries(for pages: [Page], renumbering newNumbers: [Int: Int] = [:], in document: Document) {
        guard !pages.isEmpty || !newNumbers.isEmpty else { return }
        guard var cache = loadCache(from: document) else {
            // As in `updateEntry`: an importing project's cache is written once, when the import ends.
            if !ProjectImportPipeline.shared.isImporting(document) {
                rebuildCache(for: document)
            }
            return
        }
        if !newNumbers.isEmpty {
            cache.pages = cache.pages.map { entry in
                newNumbers[entry.pageNumber].map(entry.renumbered(to:)) ?? entry
            }
        }
        let numbers = Set(pages.map(\.pageNumber))
        cache.pages.removeAll { numbers.contains($0.pageNumber) }
        cache.pages.append(contentsOf: pages.filter { $0.recognitionState != .pending }.map { PageCacheEntry(from: $0) })
        cache.pages.sort { $0.pageNumber < $1.pageNumber }
        saveCache(cache, to: document)
    }

    /// A scan was separated into two pages: `first` kept its page number with new text, and `second` was inserted right after it. Call it once both pages carry their new text and numbers (later pages already moved up by one).
    ///
    /// One step on purpose. When there is no cache to decode (a project from before the cache, or one whose cache is an older version), it is rebuilt from the pages as they are — which is already the finished result.
    static func recordSeparation(of first: Page, into second: Page, in document: Document) {
        guard var cache = loadCache(from: document) else {
            rebuildCache(for: document)
            return
        }

        for index in cache.pages.indices where cache.pages[index].pageNumber >= second.pageNumber {
            cache.pages[index] = cache.pages[index].renumbered(to: cache.pages[index].pageNumber + 1)
        }
        cache.pages.removeAll { $0.pageNumber == first.pageNumber }
        cache.pages.append(PageCacheEntry(from: first))
        cache.pages.append(PageCacheEntry(from: second))
        cache.pages.sort { $0.pageNumber < $1.pageNumber }

        saveCache(cache, to: document)
    }

    /// Removes several pages' entries and closes the gaps they leave, in one write — deleting a selection of pages. `pageNumbers` are the pages' numbers *before* the deletion.
    static func removeEntries(pageNumbers: Set<Int>, from document: Document) {
        guard !pageNumbers.isEmpty, var cache = loadCache(from: document) else { return }
        var removedSoFar = 0
        var kept: [PageCacheEntry] = []
        kept.reserveCapacity(cache.pages.count)
        let removed = pageNumbers.sorted()
        for entry in cache.pages.sorted(by: { $0.pageNumber < $1.pageNumber }) {
            while removedSoFar < removed.count, removed[removedSoFar] < entry.pageNumber { removedSoFar += 1 }
            if pageNumbers.contains(entry.pageNumber) { continue }
            kept.append(removedSoFar == 0 ? entry : entry.renumbered(to: entry.pageNumber - removedSoFar))
        }
        cache.pages = kept
        saveCache(cache, to: document)
    }

    /// Moves entries at or after `start` up by `count` page numbers, without adding any — the first half of an insertion whose pages aren't read yet (the import pipeline adds their entries with `reconcile` when they are). Raw-field copies, one write. No-op without a cache.
    static func shiftEntries(from start: Int, by count: Int, in document: Document) {
        guard count != 0, var cache = loadCache(from: document) else { return }
        cache.pages = cache.pages.map { entry in
            entry.pageNumber >= start ? entry.renumbered(to: entry.pageNumber + count) : entry
        }
        saveCache(cache, to: document)
    }

    /// Brings the cache in line with the project's pages in one write: entries that still match their page are kept as they are, `known` entries (text the caller still has in memory) go in for the pages they are about, and only what is left is read from the pages themselves.
    ///
    /// This is how an import finishes: its pages were read one at a time, some may have been edited by the user since, and Smart Separate may have added pages along the way. Pages that haven't been read yet are left out, so a cache built while pages are still pending is never mistaken for fresh.
    /// - Parameter known: entries by page identity, built when each page's text was written. Used only when the page hasn't changed since (same `lastModified`).
    static func reconcile(_ document: Document, known: [PersistentIdentifier: PageCacheEntry] = [:]) {
        recoverText(of: document)
        let existing = Dictionary(
            (loadCache(from: document)?.pages ?? []).map { ($0.pageNumber, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        func matches(_ entry: PageCacheEntry, _ page: Page) -> Bool {
            guard entry.fileName == page.originalFileName else { return false }
            // No fingerprint means "unverifiable", not "stale" (entries written before fingerprinting): kept, as everywhere else — rebuilding them would read every such page's text from external storage.
            guard let date = entry.pageLastModified else { return true }
            return abs(date.timeIntervalSince(page.lastModified)) < 0.001
        }

        var entries: [PageCacheEntry] = []
        for page in document.pagesInStore().inPageOrder() where page.recognitionState != .pending {
            // The caller's first: it was made from this very page, while the cache may still hold the text this one replaced a moment ago.
            if let entry = known[page.persistentModelID], matches(entry, page) {
                entries.append(entry.pageNumber == page.pageNumber ? entry : entry.renumbered(to: page.pageNumber))
            } else if let entry = existing[page.pageNumber], matches(entry, page) {
                entries.append(entry)
            } else {
                entries.append(PageCacheEntry(from: page))
            }
        }
        saveCache(TextExportCache(pages: entries), to: document)
    }

    // MARK: - Text From Before 1.6

    /// The cache as 1.5 and 1.6 wrote it (version 1): JSON, with each page's text as a SwiftUI `AttributedString`.
    private nonisolated struct Version1: Decodable {
        struct Entry: Decodable {
            let pageNumber: Int
            let fileName: String?
            let richText: AttributedString
        }
        let pages: [Entry]
    }

    /// Gives pages back the text that the step from 1.5 to a later version took away.
    ///
    /// Up to 1.5 a page's text was a property named `richText`. 1.6 replaced it with `richTextData` without a migration, so opening a 1.5 library with 1.6 or later drops the old column, and every page is left without text. The cache kept its name through it all, and holds the text of every page as it last was in 1.5. (1.4.2 and earlier have no cache. Their text is gone; `ProjectMaintenance` marks such pages as not read.)
    ///
    /// Only pages without any stored text are filled, and only if their plain-text mirror is empty too (a preview build stored the mirror alone when it couldn't encode a page's text; that is newer than what is here). So this can run again at any time. It runs at launch, and before anything here writes a new cache over the old one. A page is found by its number and file name. If those don't belong together any more (pages were added or removed meanwhile), a file name that occurs once is enough; a number alone is not.
    ///
    /// The dates stay as they are: they say whether the page was edited in 1.5, and that is still so.
    /// - Returns: how many pages got their text back.
    @discardableResult
    static func recoverText(of document: Document) -> Int {
        // JSON begins with a brace; every later version is a binary property list.
        guard let data = storedData(of: document), data.first == UInt8(ascii: "{") else { return 0 }
        let lost = document.pagesInStore().filter { $0.richTextData == nil && $0.plainText.isEmpty && $0.recognitionState == .recognized }
        guard !lost.isEmpty, let entries = try? JSONDecoder().decode(Version1.self, from: data).pages else { return 0 }

        let byNumber = Dictionary(entries.map { ($0.pageNumber, $0) }, uniquingKeysWith: { first, _ in first })
        let byName = Dictionary(grouping: entries.filter { $0.fileName != nil }, by: \.fileName)
        var recovered = 0
        for page in lost {
            var entry = byNumber[page.pageNumber]
            if entry?.fileName != page.originalFileName {
                let named = byName[page.originalFileName] ?? []
                entry = named.count == 1 ? named[0] : nil
            }
            guard let entry else { continue }
            let text = RichTextArchiver.storageText(from: entry.richText)
            guard text.length > 0, let encoded = RichTextArchiver.richTextData(from: text) else { continue }
            page.richTextData = encoded
            page.plainText = text.string
            page.plainTextUpdatedAt = page.lastModified
            recovered += 1
        }
        return recovered
    }

    // MARK: - Page Reordering

    /// Renumbers entries after a reorder using an old → new page number mapping.
    ///
    /// Call this after reassigning `pageNumber` on the Page models. Entries are renumbered with raw-field copies (no decode/encode) in a single cache write.
    ///
    /// - Parameters:
    ///   - newNumbers: Mapping of old page number to new page number
    ///   - document: The document containing the cache
    static func renumberEntries(_ newNumbers: [Int: Int], in document: Document) {
        guard var cache = loadCache(from: document) else { return }

        cache.pages = cache.pages.map { entry in
            guard let newNumber = newNumbers[entry.pageNumber], newNumber != entry.pageNumber else { return entry }
            return entry.renumbered(to: newNumber)
        }
        cache.pages.sort { $0.pageNumber < $1.pageNumber }

        saveCache(cache, to: document)
    }

    // MARK: - Cache Access

    /// Loads the cache from the document.
    ///
    /// Returns nil if no cache exists or if decoding fails.
    /// For export, prefer using this over accessing page text directly.
    ///
    /// - Parameter document: The document to load the cache from
    /// - Returns: The decoded cache, or nil if unavailable
    static func loadCache(from document: Document) -> TextExportCache? {
        storedData(of: document).flatMap(decodeCache(from:))
    }

    /// The encoded cache as it is in the store now, or as it was written here and not saved yet. `nil` for a project another device has deleted. The top of the file says why it is looked up each time; that takes about 0.2 ms, and decoding a cache takes far longer.
    private static func storedData(of document: Document) -> Data? {
        guard document.existsInStore else { return nil }
        document.refetch()
        return document.textExportCache
    }

    /// Decodes a cache from raw data without requiring MainActor isolation.
    /// Use this to pass cache data to background threads for analysis.
    nonisolated static func decodeCache(from data: Data) -> TextExportCache? {
        do {
            let cache = try PropertyListDecoder().decode(TextExportCache.self, from: data)

            // Check version - rebuild if outdated (v1 caches aren't property lists and fail to decode)
            if cache.version != TextExportCache.currentVersion {
                return nil
            }

            return cache
        } catch {
            return nil
        }
    }

    /// Loads the cache only if it still matches the document's pages.
    ///
    /// **Every consumer that reads page *content* out of the cache must use this**, not `loadCache(from:)`. The mutation helpers above are the exception: they run while the pages and the cache are deliberately out of step (pages renumbered, cache not yet), so a freshness check there would reject a cache that's about to be corrected and force a needless rebuild.
    static func loadFreshCache(from document: Document) -> TextExportCache? {
        // The cache first: looking the project up can change which pages it has.
        guard let cache = loadCache(from: document), isFresh(cache, against: fingerprints(of: document)) else { return nil }
        return cache
    }

    /// Fingerprints for a document's pages, keyed by page number. **Empty when two pages have the same number**, which `isFresh` takes to mean that nothing can be told: keyed by number, one of the two would vanish here, and a cache that lacks the same page would count as complete. Export then left that page out, and Smart Cleanup could write one page's text into the other.
    /// Build this on the actor that owns the models, then hand it to `isFresh(_:against:)`. `nonisolated` so `ProjectStore`'s `@ModelActor` can build them for its own documents.
    nonisolated static func fingerprints(of document: Document) -> [Int: Date] {
        var result: [Int: Date] = [:]
        for page in document.unwrappedPages {
            guard result.updateValue(page.lastModified, forKey: page.pageNumber) == nil else { return [:] }
        }
        return result
    }

    /// Whether every cache entry still corresponds to its page.
    ///
    /// The cache is a single blob on `Document`, while the text it mirrors lives on the `Page` records. Under CloudKit those are separate record types with independent last-writer-wins resolution: if two devices edit different pages of the same project, both page edits merge correctly but only one device's cache blob survives — leaving a cache that is internally well-formed, the right length, and wrong. Comparing each entry's fingerprint against its page's `lastModified` is what catches that.
    nonisolated static func isFresh(_ cache: TextExportCache, against fingerprints: [Int: Date]) -> Bool {
        guard !fingerprints.isEmpty, cache.pages.count == fingerprints.count else { return false }
        var numbers = Set<Int>()
        for entry in cache.pages {
            // Two entries with one number: the right count, and a page is missing.
            guard numbers.insert(entry.pageNumber).inserted, matches(entry, fingerprints[entry.pageNumber]) else { return false }
        }
        return true
    }

    // MARK: - Saving

    /// Encodes and saves the cache to the document.
    /// Internal access for batch operations (e.g., Smart Cleanup) that modify multiple entries.
    ///
    /// Without room on the disk the project keeps the cache it has; see the top of the file.
    /// - Parameter hasRoom: whether the disk has room for that many bytes more. Tests pass their own answer.
    static func saveCache(_ cache: TextExportCache, to document: Document, hasRoom: (ModelContext, Int) -> Bool = { $0.hasRoom(forBytes: $1) }) {
        do {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(cache)
            if let context = document.modelContext, !hasRoom(context, data.count) { return }
            document.textExportCache = data
        } catch {
            print("TextExportCacheService: Failed to encode cache: \(error)")
        }
    }
}
