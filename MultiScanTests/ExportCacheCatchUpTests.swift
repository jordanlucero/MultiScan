//
//  ExportCacheCatchUpTests.swift
//  MultiScanTests
//
//  The export cache is left behind while a page is typed on, and brought up to date later. In between, anything can happen to the project's pages. Whatever it is, no page's text may end up under another page's number, and once it has caught up the cache is what it would be if it were made from the pages then.
//

import Foundation
import SwiftData
import Testing
@testable import MultiScan

// SwiftUI has a `Document` too.
private typealias Document = MultiScan.Document

@Suite("The export cache catches up")
struct ExportCacheCatchUpTests {
    private let container = Fixtures.container()
    private var context: ModelContext { container.mainContext }

    private func makeProject() -> Document {
        Fixtures.makeProject(texts: ["one", "two", "three", "four", "five", "six"], in: context)
    }

    /// Types on a page as the editor saves it after a pause.
    private func type(_ text: String, on page: Page) {
        let controller = PageTextController(page: page)
        #expect(controller.performEdit(actionName: "Typing") { $0.mutableString.setString(text) })
        controller.savePage()
    }

    private struct Entry: Equatable {
        var number: Int
        var text: String
        var formatted: String?
        var name: String?
        var words: Int
        var date: Date?

        init(_ entry: PageCacheEntry) {
            (number, text, name, words) = (entry.pageNumber, entry.plainText, entry.fileName, entry.wordCount)
            formatted = entry.decodedText()?.string
            // Whole milliseconds: what a property list keeps.
            date = entry.pageLastModified.map { Date(timeIntervalSinceReferenceDate: ($0.timeIntervalSinceReferenceDate * 1000).rounded() / 1000) }
        }
    }

    private func entries(_ cache: TextExportCache?) -> [Entry]? {
        cache?.pages.sorted { $0.pageNumber < $1.pageNumber }.map(Entry.init)
    }

    /// The cache as it would be made from the pages now.
    private func madeNew(_ document: Document) -> [Entry]? {
        entries(TextExportCache(pages: document.sortedPages.map { PageCacheEntry(from: $0) }))
    }

    // MARK: While typing

    @Test func aPauseInTypingLeavesTheCacheAlone() throws {
        let document = makeProject()
        let before = document.textExportCache
        let page = document.sortedPages[2]
        type("three, typed on", on: page)

        #expect(page.plainText == "three, typed on")
        #expect(!context.hasChanges, "the page itself is saved")
        #expect(document.textExportCache == before)
        #expect(TextExportCacheService.loadFreshCache(from: document) == nil, "and the cache doesn't pass for current")
    }

    @Test func leavingThePageWritesItOnce() throws {
        let document = makeProject()
        let controller = PageTextController(page: document.sortedPages[2])
        controller.performEdit(actionName: "Typing") { $0.mutableString.setString("three, typed on") }
        controller.savePage()
        // Nothing is unsaved any more, and the cache is behind all the same.
        controller.detach()
        #expect(entries(TextExportCacheService.loadFreshCache(from: document)) == madeNew(document))

        let written = document.textExportCache
        PageTextController(page: document.sortedPages[3]).detach()
        #expect(document.textExportCache == written)
    }

    // MARK: Pages change places meanwhile

    /// Each thing that renumbers the cache, with an entry in it that is behind.
    @Test(arguments: ["move", "delete another", "delete it", "make room", "separate", "put back", "renumber"])
    func anEntryThatIsBehindMovesWithItsPage(change: String) throws {
        let document = makeProject()
        let state = NavigationState()
        state.setupNavigation(for: document)
        let pages = document.sortedPages
        type("three, typed on", on: pages[2])
        type("five, typed on", on: pages[4])

        switch change {
        case "move":
            state.movePages([pages[2]], by: 1)
            state.movePages([pages[4]], by: -1)
        case "delete another":
            state.deletePages([pages[0], pages[3]], modelContext: context)
        case "delete it":
            state.deletePages([pages[2]], modelContext: context)
        case "make room":
            // Two pages go in before the third, as an import puts them there; then they have been read.
            for page in pages[2...] { page.pageNumber += 2 }
            TextExportCacheService.shiftEntries(from: 3, by: 2, in: document)
            for number in 3...4 {
                let page = Page(pageNumber: number, text: "new \(number)", imageData: nil)
                context.insert(page)
                page.document = document
            }
            document.totalPages = 8
            #expect(TextExportCacheService.loadCache(from: document)?.pages.contains { $0.pageNumber == 5 && $0.plainText == "three" } == true, "the old text, under the page's new number")
            TextExportCacheService.reconcile(document)
        case "separate":
            let halves = [0, 0.5].map { PreparedSeparation.Half(region: CGRect(x: $0, y: 0, width: 0.5, height: 1), picture: nil, thumbnailData: nil) }
            let scan = PreparedSeparation(pageID: pages[1].persistentModelID, scanData: Data([1]), halves: halves, cut: nil)
            let separated = try #require(PageSeparationService.separate([scan], in: document, context: context).first)
            document.totalPages = 7
            // Then they are read, and the job writes the cache.
            for (page, text) in [(separated.first, "two a"), (separated.second, "two b")] {
                page.attributedText = NSAttributedString(string: text, attributes: [.font: PageTextStyle.storageFont])
                page.recognitionState = .recognized
            }
            TextExportCacheService.reconcile(document)
        case "put back":
            for page in pages[1...] { page.pageNumber += 1 }
            let back = Page(pageNumber: 2, text: "was deleted", imageData: nil)
            context.insert(back)
            back.document = document
            document.totalPages = 7
            TextExportCacheService.replaceEntries(for: [back], renumbering: Dictionary(uniqueKeysWithValues: (2...6).map { ($0, $0 + 1) }), in: document)
        default:
            let numbers = [1: 6, 2: 5, 3: 4, 4: 3, 5: 2, 6: 1]
            for page in pages { page.pageNumber = try #require(numbers[page.pageNumber]) }
            TextExportCacheService.renumberEntries(numbers, in: document)
        }
        try context.save()

        // Whoever reads it before it is written gets the text that is on the pages.
        let stored = try #require(TextExportCacheService.loadCache(from: document))
        #expect(entries(TextExportCacheService.broughtUpToDate(stored, for: document)?.cache) == madeNew(document))
        #expect(TextExporter.snapshots(for: document).map(\.plainText) == document.sortedPages.map(\.plainText))

        TextExportCacheService.catchUp(document)
        #expect(entries(TextExportCacheService.loadFreshCache(from: document)) == madeNew(document))
    }

    // MARK: Reading

    @Test func readingDoesNotWrite() async throws {
        let document = makeProject()
        type("three, typed on", on: document.sortedPages[2])
        let before = document.textExportCache

        #expect(TextExporter.snapshots(for: document).map(\.plainText)[2] == "three, typed on")
        let structure = try #require(await SmartCleanupModel(document: document).structure())
        #expect(structure.pages.count == 6)
        #expect(document.textExportCache == before)
    }

    /// Another device writes a page and, a while later, the cache.
    @Test func aPageFromAnotherDeviceIsReadBeforeItsCacheComes() throws {
        let document = makeProject()
        let id = document.persistentModelID
        let elsewhere = ModelContext(container)
        try #require(try elsewhere.fetch(FetchDescriptor<Page>(predicate: Page.isPage(ofProject: id))).first { $0.pageNumber == 2 })
            .attributedText = NSAttributedString(string: "two, from elsewhere")
        try elsewhere.save()

        #expect(TextExporter.snapshots(for: document).map(\.plainText) == ["one", "two, from elsewhere", "three", "four", "five", "six"])
    }

    @Test func whatIsMoreThanBehindIsNotMended() throws {
        let document = makeProject()
        let whole = try #require(TextExportCacheService.loadCache(from: document))
        type("three, typed on", on: document.sortedPages[2])

        var short = whole
        short.pages.removeLast()
        #expect(TextExportCacheService.broughtUpToDate(short, for: document) == nil, "a page without an entry")
        var double = whole
        double.pages[5] = double.pages[5].renumbered(to: 1)
        #expect(TextExportCacheService.broughtUpToDate(double, for: document) == nil, "two entries with one number")
        #expect(TextExportCacheService.broughtUpToDate(whole, for: document, limit: 0) == nil, "too many to read on the way")

        document.sortedPages[1].pageNumber = 1
        #expect(TextExportCacheService.broughtUpToDate(whole, for: document) == nil, "two pages with one number")
    }

    // MARK: Statistics

    /// Counted for whoever asks, and right each time.
    @Test func theStatisticsFollowTheText() {
        let controller = PageTextController(page: makeProject().sortedPages[0])
        controller.performEdit(actionName: "Typing") { $0.mutableString.setString("two words") }
        #expect(controller.wordCount == 2 && controller.charCount == 9)

        nonisolated(unsafe) var told = false
        withObservationTracking { _ = controller.wordCount } onChange: { told = true }
        controller.performEdit(actionName: "Typing") { $0.mutableString.setString("now three words") }
        #expect(told)
        #expect(controller.wordCount == 3 && controller.charCount == 15)
    }

    @Test(arguments: ["", " ", "one", " one  two\nthree\t", "a\u{FFFC}b", "\u{FFFC}", "naïve café — 12", "日本 語", "e\u{301} x", "\r\na\r\nb"])
    func wordsAreCountedAsBefore(text: String) {
        let before = text.split(whereSeparator: { $0.isWhitespace || $0 == "\u{FFFC}" }).count
        #expect(TextStatistics.wordCount(of: text) == before)
        #expect(TextStatistics.wordCount(of: NSMutableString(string: text) as String) == before)
        #expect(TextStatistics.characterCount(of: NSMutableString(string: text) as String) == text.strippingAttachmentCharacters().count)
    }
}
