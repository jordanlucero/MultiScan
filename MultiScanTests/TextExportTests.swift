//
//  TextExportTests.swift
//  MultiScanTests
//
//  The export cache (structure, freshness, mutation helpers) and the exporter that consumes it.
//

import Foundation
import SwiftData
import Testing
@testable import MultiScan

@Suite("Export cache")
struct TextExportCacheTests {
    let container = Fixtures.container()

    @Test func entryPrecomputesStatistics() {
        let page = Page(pageNumber: 1, text: "one two three", imageData: nil, originalFileName: "a.jpg")
        let entry = PageCacheEntry(from: page)
        #expect(entry.pageNumber == 1)
        #expect(entry.fileName == "a.jpg")
        #expect(entry.plainText == "one two three")
        #expect(entry.wordCount == 3)
        #expect(entry.charCount == 13)
        #expect(!entry.rtfData.isEmpty)
        #expect(entry.pageLastModified == page.lastModified)
        #expect(entry.decodedText()?.string == "one two three")

        let renumbered = entry.renumbered(to: 7)
        #expect(renumbered.pageNumber == 7)
        #expect(renumbered.rtfData == entry.rtfData)
        #expect(renumbered.pageLastModified == entry.pageLastModified)
    }

    @Test func decodeRejectsOtherVersionsAndGarbage() throws {
        var cache = TextExportCache(pages: [
            PageCacheEntry(pageNumber: 1, fileName: nil, attributedText: NSAttributedString(string: "x"), pageLastModified: nil)
        ])
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary

        let current = try encoder.encode(cache)
        #expect(TextExportCacheService.decodeCache(from: current)?.pages.count == 1)

        cache.version = 1
        let outdated = try encoder.encode(cache)
        #expect(TextExportCacheService.decodeCache(from: outdated) == nil)
        #expect(TextExportCacheService.decodeCache(from: Data("nope".utf8)) == nil)
    }

    @Test func freshnessTracksPageModificationDates() throws {
        let document = Fixtures.makeProject(texts: ["A", "B"], in: container.mainContext)
        let cache = try #require(TextExportCacheService.loadCache(from: document))
        #expect(TextExportCacheService.isFresh(cache, against: TextExportCacheService.fingerprints(of: document)))

        // Nothing can be told without fingerprints, which is what two pages with one number come to.
        #expect(!TextExportCacheService.isFresh(TextExportCache(pages: []), against: [:]))

        // A write that bypassed the cache (another device, via CloudKit) leaves the entry's fingerprint behind
        Fixtures.sortedPages(of: document)[1].lastModified = Date().addingTimeInterval(5)
        #expect(!TextExportCacheService.isFresh(cache, against: TextExportCacheService.fingerprints(of: document)))
        #expect(TextExportCacheService.loadFreshCache(from: document) == nil)

        TextExportCacheService.rebuildCache(for: document)
        #expect(TextExportCacheService.loadFreshCache(from: document)?.pages.count == 2)
    }

    @Test func unverifiableEntriesAreAcceptedAndCountMismatchIsNot() {
        let entry = PageCacheEntry(pageNumber: 1, fileName: nil, attributedText: NSAttributedString(string: "x"), pageLastModified: nil)
        let cache = TextExportCache(pages: [entry])
        #expect(TextExportCacheService.isFresh(cache, against: [1: Date()]))
        #expect(!TextExportCacheService.isFresh(cache, against: [1: Date(), 2: Date()]))
        #expect(!TextExportCacheService.isFresh(cache, against: [2: Date()]))
    }

    @Test func updateEntryReplacesTextAndKeepsFileName() throws {
        let document = Fixtures.makeProject(texts: ["A", "B", "C"], in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[1]
        let newText = NSAttributedString(string: "B changed", attributes: [.font: PageTextStyle.storageFont])
        page.attributedText = newText

        TextExportCacheService.updateEntry(pageNumber: 2, attributedText: newText, pageLastModified: page.lastModified, in: document)

        let cache = try #require(TextExportCacheService.loadFreshCache(from: document))
        let entry = try #require(cache.pages.first { $0.pageNumber == 2 })
        #expect(entry.plainText == "B changed")
        #expect(entry.fileName == "page-2.jpg")
        #expect(entry.wordCount == 2)
    }

    @Test func removeEntriesRenumbersTheRest() throws {
        let document = Fixtures.makeProject(texts: ["A", "B", "C", "D", "E"], in: container.mainContext)
        TextExportCacheService.removeEntries(pageNumbers: [2, 4], from: document)

        let cache = try #require(TextExportCacheService.loadCache(from: document))
        #expect(cache.pages.map(\.pageNumber) == [1, 2, 3])
        #expect(cache.pages.map(\.plainText) == ["A", "C", "E"])
    }

    // MARK: Two pages with one number

    /// Two devices each added a page while offline: both are number 3, and the cache that survived the merge is the one of the device whose page is newer.
    private func projectWithTwoThirdPages() -> Document {
        let document = Fixtures.makeProject(texts: ["A", "B", "newer"], in: container.mainContext)
        let older = Page(pageNumber: 3, text: "older", imageData: nil, originalFileName: "older.jpg")
        older.lastModified = Date(timeIntervalSinceNow: -60)
        older.plainTextUpdatedAt = older.lastModified
        older.sectionTitle = "Its own chapter"
        older.document = document
        document.pages?.append(older)
        document.totalPages = 4
        return document
    }

    @Test func aCacheIsNeverFreshWhileTwoPagesHaveTheSameNumber() {
        let document = projectWithTwoThirdPages()
        #expect(TextExportCacheService.fingerprints(of: document).isEmpty)
        #expect(TextExportCacheService.loadFreshCache(from: document) == nil)
        // Nor after building it anew: its two entries for page 3 can't be told apart, and a cleanup would write one page's text into the other.
        TextExportCacheService.rebuildCache(for: document)
        #expect(TextExportCacheService.loadFreshCache(from: document) == nil)
    }

    @Test func bothPagesWithTheSameNumberAreExported() {
        let document = projectWithTwoThirdPages()
        let snapshots = TextExporter.snapshots(for: document)
        #expect(snapshots.map(\.pageNumber) == [1, 2, 3, 3])
        #expect(Set(snapshots.map(\.fileName)) == ["page-1.jpg", "page-2.jpg", "page-3.jpg", "older.jpg"])
        // Each with what belongs to it, not with what belongs to the other.
        #expect(snapshots.filter { $0.sectionTitle != nil }.map(\.fileName) == ["older.jpg"])
        // And one of them alone, when it is the one selected.
        let older = document.unwrappedPages.filter { $0.originalFileName == "older.jpg" }
        #expect(TextExporter.snapshots(for: document, only: Set(older.map(\.persistentModelID))).map(\.fileName) == ["older.jpg"])
    }

    @Test func aCacheWithOneNumberTwiceIsNotFresh() {
        let date = Date()
        func entry(_ number: Int) -> PageCacheEntry {
            PageCacheEntry(pageNumber: number, fileName: nil, attributedText: NSAttributedString(string: "x"), pageLastModified: date)
        }
        #expect(TextExportCacheService.isFresh(TextExportCache(pages: [entry(1), entry(2)]), against: [1: date, 2: date]))
        #expect(!TextExportCacheService.isFresh(TextExportCache(pages: [entry(1), entry(1)]), against: [1: date, 2: date]))
    }

    // MARK: Tables

    @Test func tablesCountInTheStatisticsAndNotInTheAnalyzedText() throws {
        let text = NSMutableAttributedString(string: "Two words", attributes: [.font: PageTextStyle.storageFont])
        let table = try #require(InlineAttachments.makeTableAttachment(TextTableModel(rows: [["Bolts", "twelve"], ["Nuts", "nine"]])))
        text.append(InlineAttachments.attributedString(for: table, font: PageTextStyle.storageFont))
        let page = Page(pageNumber: 1, text: "", imageData: nil)
        page.attributedText = text

        let entry = PageCacheEntry(from: page)
        #expect(entry.wordCount == 6)
        // What the text panel and the page menu say about the page.
        #expect(entry.wordCount == TextStatistics.wordCount(of: page.plainText))
        #expect(entry.charCount == TextStatistics.characterCount(of: page.plainText))
        #expect(entry.plainText == "Two words")
    }

    @Test func renumberEntriesAppliesMapping() throws {
        let document = Fixtures.makeProject(texts: ["A", "B", "C"], in: container.mainContext)
        TextExportCacheService.renumberEntries([1: 3, 3: 1], in: document)
        let cache = try #require(TextExportCacheService.loadCache(from: document))
        #expect(cache.pages.map(\.pageNumber) == [1, 2, 3])
        #expect(cache.pages.map(\.plainText) == ["C", "B", "A"])
    }
}

@Suite("Text exporter")
struct TextExporterTests {
    let container = Fixtures.container()

    private func snapshots(_ texts: [String]) -> [TextExporter.PageSnapshot] {
        texts.enumerated().map { index, text in
            TextExporter.PageSnapshot(
                pageNumber: index + 1,
                fileName: "page-\(index + 1).jpg",
                textData: RichTextArchiver.rtfData(from: NSAttributedString(string: text)),
                wordCount: nil,
                charCount: nil
            )
        }
    }

    @Test func inlineExportJoinsPagesWithASpace() async {
        let result = await TextExporter.buildResult(from: snapshots(["Alpha", "Beta"]), options: .simple(separatePages: false))
        #expect(result.plainText == "Alpha Beta")
        #expect(result.attributedText.string == "Alpha Beta")
        #expect(result.rtfData.map(RichTextArchiver.isRTF) == true)
    }

    @Test func lineBreakSeparatorCarriesPageNumbers() async {
        let result = await TextExporter.buildResult(from: snapshots(["Alpha", "Beta"]), options: .simple(separatePages: true))
        // "[Page 1 of 2]\nAlpha\n\n[Page 2 of 2]\nBeta" (the label is localized)
        #expect(result.plainText.hasPrefix("["))
        #expect(result.plainText.contains("]\nAlpha\n\n["))
        #expect(result.plainText.hasSuffix("]\nBeta"))
    }

    @Test func lineBreakWithoutMetadataLeavesTheFirstPageAlone() async {
        let options = ExportOptions(createVisualSeparation: true, separatorStyle: .lineBreak, includePageNumber: false, includeFilename: false, includeStatistics: false)
        let result = await TextExporter.buildResult(from: snapshots(["Alpha", "Beta"]), options: options)
        #expect(result.plainText == "Alpha\n\n\nBeta")
    }

    @Test func hyphenatedDividerIncludesFilenameAndStatistics() async {
        let options = ExportOptions(createVisualSeparation: true, separatorStyle: .hyphenatedDivider, includePageNumber: false, includeFilename: true, includeStatistics: true)
        let result = await TextExporter.buildResult(from: snapshots(["Alpha beta", "Gamma"]), options: options)
        let divider = String(repeating: "-", count: 40)
        #expect(result.plainText.hasPrefix(divider + "\npage-1.jpg | "))
        #expect(result.plainText.contains("Alpha beta\n\n" + divider + "\npage-2.jpg | "))
        #expect(result.plainText.hasSuffix("\nGamma"))
    }

    @Test func separatorsUseTheLabelThePageGoesByInTheApp() async throws {
        // A project with Roman front matter, an unnumbered page, and a body counting from 1.
        // Held for the whole test: a context doesn't keep its container alive.
        let container = Fixtures.container()
        let document = Fixtures.makeProject(texts: ["preface", "plate", "chapter"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        PageNumbering.startNumbering(at: pages[0], style: .roman, in: document)
        PageNumbering.setUnnumbered(true, page: pages[1], in: document)
        PageNumbering.startNumbering(at: pages[2], style: .arabic, in: document)

        let snapshots = TextExporter.snapshots(for: document)
        #expect(snapshots.map(\.displayLabel) == ["Page i", "Import Page 2 of 3", "Page 1"])

        var options = ExportOptions.simple(separatePages: true)
        options.includePageNumber = true
        let result = await TextExporter.buildResult(from: snapshots, options: options)
        #expect(result.plainText.contains("[Page i]"))
        #expect(result.plainText.contains("[Import Page 2 of 3]"))
        #expect(result.plainText.contains("[Page 1]"))
        #expect(!result.plainText.contains("Page 1 of 3"))

        // Without numbering, a separator is the page's place in the project, as before.
        document.printedNumbering = nil
        let plain = await TextExporter.buildResult(from: TextExporter.snapshots(for: document), options: options)
        #expect(plain.plainText.contains("[Page 1 of 3]"))
    }

    @Test func emptyInputProducesEmptyResult() async {
        let result = await TextExporter.buildResult(from: [], options: .simple(separatePages: true))
        #expect(result.plainText.isEmpty)
        #expect(result.attributedText.length == 0)
    }

    @Test func exportReadsTheCacheForADocument() async throws {
        let document = Fixtures.makeProject(texts: ["Alpha", "Beta"], in: container.mainContext)
        let fromCache = TextExporter.snapshots(for: document)
        #expect(fromCache.map(\.wordCount) == [1, 1]) // statistics only come from the cache path

        let result = await TextExporter.export(document, options: .simple(separatePages: false))
        #expect(result.plainText == "Alpha Beta")

        // An entry that is behind its page is made from it again
        Fixtures.sortedPages(of: document)[0].attributedText = NSAttributedString(string: "Alpha typed", attributes: [.font: PageTextStyle.storageFont])
        let mended = TextExporter.snapshots(for: document)
        #expect(mended.map(\.wordCount) == [2, 1])
        #expect(mended.map(\.plainText) == ["Alpha typed", "Beta"])
        Fixtures.sortedPages(of: document)[0].attributedText = NSAttributedString(string: "Alpha", attributes: [.font: PageTextStyle.storageFont])

        // A cache that lacks a page falls back to the pages themselves
        var short = try #require(TextExportCacheService.loadCache(from: document))
        short.pages.removeLast()
        TextExportCacheService.saveCache(short, to: document)
        let fallback = TextExporter.snapshots(for: document)
        #expect(fallback.map(\.wordCount) == [nil, nil])
        let fallbackResult = await TextExporter.export(document, options: .simple(separatePages: false))
        #expect(fallbackResult.plainText == "Alpha Beta")
    }

    @Test func statisticsAreTheSameWithAndWithoutAFreshCache() async throws {
        let document = Fixtures.makeProject(texts: ["Two words"], in: container.mainContext)
        let page = document.sortedPages[0]
        let capture = PageCapture(page: page, imageData: nil, thumbnailData: nil, normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.4), pixelSize: CGSize(width: 100, height: 80), isDraft: true)
        container.mainContext.insert(capture)
        page.captures?.append(capture)
        let text = NSMutableAttributedString(attributedString: page.attributedText)
        let table = try #require(InlineAttachments.makeTableAttachment(TextTableModel(rows: [["Bolts", "twelve"]])))
        for attachment in [table, InlineAttachments.makeCaptureAttachment(captureID: try #require(capture.uuid))] {
            text.append(InlineAttachments.attributedString(for: attachment, font: PageTextStyle.storageFont))
        }
        page.attributedText = text
        TextExportCacheService.rebuildCache(for: document)

        let options = ExportOptions(createVisualSeparation: true, separatorStyle: .hyphenatedDivider, includePageNumber: false, includeFilename: false, includeStatistics: true, includeCaptures: false, includeDraftReminders: true)
        #expect(TextExporter.snapshots(for: document).map(\.wordCount) == [4])
        let cached = await TextExporter.export(document, options: options)
        document.textExportCache = nil
        #expect(TextExporter.snapshots(for: document).map(\.wordCount) == [nil])
        let direct = await TextExporter.export(document, options: options)

        // The notes are in the text, and not in the counts.
        #expect(direct.draftReminders.count == 1)
        #expect(direct.plainText == cached.plainText)
    }

    @Test(arguments: [nil, Data("garbage".utf8)])
    func aPageWhoseFormattedTextIsGoneIsExportedAsPlainText(data: Data?) async throws {
        let document = Fixtures.makeProject(texts: ["Alpha", "The last copy", "Gamma"], in: container.mainContext)
        document.sortedPages[1].richTextData = data
        document.textExportCache = nil

        let snapshots = TextExporter.snapshots(for: document)
        let result = await TextExporter.buildResult(from: snapshots, options: .simple(separatePages: false))
        #expect(result.plainText == "Alpha The last copy Gamma")
        let digest = await DigestComposer.content(from: snapshots, showsChapterHeadings: false, showsPageMarkers: false)
        #expect(digest.attributedText.string == "Alpha The last copy Gamma")

        // As it is in the cache, once there is one.
        TextExportCacheService.rebuildCache(for: document)
        let cached = await TextExporter.export(document, options: .simple(separatePages: false))
        #expect(cached.plainText == result.plainText)
    }
}
