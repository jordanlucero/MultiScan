//
//  StoredFileTests.swift
//  MultiScanTests
//
//  What another device replaces or deletes in a store **on disk**. The export cache, layouts and illustrations are files of their own there, and an object here goes on naming a file that is gone. Reading it ends the app, and the test with it. A store in memory has no such files (RemoteDeletionTests.swift has what can be tested there).
//
//  A second context on the same store stands in for the other device.
//

import Foundation
import SwiftData
import Testing
@testable import MultiScan

@Suite("Files in the store that another device has replaced")
final class StoredFileTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "StoredFileTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    private let container: ModelContainer
    private let document: Document
    private let pages: [Page]

    /// Eight pages, and a cache of several hundred kilobytes.
    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        container = try ModelContainer(
            for: Document.self, Page.self, PageCapture.self, SharedScan.self, SchemaMetadata.self,
            configurations: ModelConfiguration(url: folder.appending(path: "test.store"), cloudKitDatabase: .none)
        )
        let texts = (1...8).map { "Page \($0)\n" + Fixtures.prose($0, sentences: 250).joined(separator: "\n") }
        // Made in a context of its own: the objects used here haven't read any file yet, as in a project that was just opened.
        let making = ModelContext(container)
        let made = Fixtures.makeProject(named: "As it was", texts: texts, in: making)
        try #require((made.textExportCache?.count ?? 0) > 300_000)
        for page in made.unwrappedPages {
            page.visionLayoutData = Data((0..<200_000).map { _ in UInt8.random(in: 0...255) })
            making.insert(PageCapture(page: page, imageData: nil, thumbnailData: nil, normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2), pixelSize: .zero))
        }
        try making.save()

        container.mainContext.autosaveEnabled = false
        document = try #require(try container.mainContext.fetch(FetchDescriptor<Document>()).first)
        pages = Fixtures.sortedPages(of: document)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    private func elsewhere(_ change: (Document, [Page], ModelContext) throws -> Void) throws {
        let context = ModelContext(container)
        let document = try #require(try context.fetch(FetchDescriptor<Document>()).first)
        try change(document, Fixtures.sortedPages(of: document), context)
        try context.save()
    }

    /// Puts `line` in front of a page's text and brings the cache up to date, as the editor on the other device does.
    private func typeElsewhere(_ line: String, onPage number: Int) throws {
        try elsewhere { document, pages, _ in
            let page = pages[number - 1]
            let text = NSMutableAttributedString(attributedString: page.attributedText)
            text.insert(NSAttributedString(string: line + "\n", attributes: [.font: PageTextStyle.storageFont]), at: 0)
            page.attributedText = text
            TextExportCacheService.updateEntry(pageNumber: number, attributedText: text, pageLastModified: page.lastModified, in: document)
        }
    }

    /// The project as a context sees it that has nothing in memory yet.
    private func stored<Value>(_ read: (Document, [Page]) throws -> Value) throws -> Value {
        let context = ModelContext(container)
        let document = try #require(try context.fetch(FetchDescriptor<Document>()).first)
        return try read(document, Fixtures.sortedPages(of: document))
    }

    private func makeState() -> (NavigationState, UndoManager) {
        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("stored-files")))
        state.setupNavigation(for: document)
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        state.undoManager = undoManager
        return (state, undoManager)
    }

    // MARK: The export cache

    @Test func typingInAPageThatIsBeingChangedElsewhereKeepsBoth() throws {
        let controller = PageTextController(page: pages[2])
        controller.performEdit(actionName: "Typing") { $0.append(NSAttributedString(string: "\ntyped here")) }
        try typeElsewhere("typed there", onPage: 3)

        controller.takeOverOutsideChanges()
        controller.saveNow()
        try stored { document, pages in
            #expect(pages[2].plainText.hasPrefix("typed there\nPage 3") && pages[2].plainText.hasSuffix("typed here"))
            let cache = try #require(TextExportCacheService.loadFreshCache(from: document))
            #expect(cache.pages[2].plainText == pages[2].plainText)
        }
    }

    @Test func typingWhileAnotherPageIsChangedElsewhereUpdatesTheCacheThatIsThereNow() throws {
        let controller = PageTextController(page: pages[2])
        controller.performEdit(actionName: "Typing") { $0.append(NSAttributedString(string: "\ntyped here")) }
        try typeElsewhere("typed there", onPage: 5)

        controller.saveNow()
        try stored { document, _ in
            let cache = try #require(TextExportCacheService.loadFreshCache(from: document))
            #expect(cache.pages[2].plainText.hasSuffix("typed here"))
            #expect(cache.pages[4].plainText.hasPrefix("typed there"))
        }
    }

    @Test func aCacheMadeAnewHasTheTextThatIsThereNow() throws {
        try typeElsewhere("typed there", onPage: 5)
        TextExportCacheService.rebuildCache(for: document)
        #expect(TextExportCacheService.loadFreshCache(from: document)?.pages[4].plainText.hasPrefix("typed there") == true)
    }

    @Test func aRunThroughSeveralPagesEndsWithTheTextThatIsThereNow() throws {
        let (state, _) = makeState()
        pages[2].attributedText = NSAttributedString(string: "read again")
        let entry = PageCacheEntry(from: pages[2])
        try container.mainContext.save()
        try typeElsewhere("typed there", onPage: 5)

        state.finishBatch([pages[2].persistentModelID: entry])
        let cache = try #require(TextExportCacheService.loadFreshCache(from: document))
        #expect(cache.pages[2].plainText == "read again")
        #expect(cache.pages[4].plainText.hasPrefix("typed there"))
    }

    /// A project with an unsaved change goes on listing a page that is gone, and so does a query when the page has one, too.
    @Test(arguments: [false, true])
    func aCacheMadeAnewLeavesOutAPageThatIsGone(pageHasChanged: Bool) throws {
        document.name = "Renamed here"
        if pageHasChanged { pages[7].increaseContrast = true }
        try elsewhere { _, pages, context in context.delete(pages[7]) }

        TextExportCacheService.rebuildCache(for: document)
        #expect(TextExportCacheService.loadCache(from: document)?.pages.map(\.pageNumber) == Array(1...7))
    }

    @Test(arguments: [false, true])
    func aRunThroughSeveralPagesLeavesOutAPageThatIsGone(pageHasChanged: Bool) throws {
        let (state, _) = makeState()
        pages[2].attributedText = NSAttributedString(string: "read again")
        let entry = PageCacheEntry(from: pages[2])
        document.name = "Renamed here"
        if pageHasChanged { pages[7].increaseContrast = true }
        // Its entry no longer matches, so its text would be read again.
        try elsewhere { _, pages, _ in pages[7].lastModified = Date(timeIntervalSinceNow: 60) }
        if !pageHasChanged { pages[7].refetch() }
        try elsewhere { _, pages, context in context.delete(pages[7]) }

        state.finishBatch([pages[2].persistentModelID: entry])
        let cache = try #require(TextExportCacheService.loadCache(from: document))
        #expect(cache.pages.map(\.pageNumber) == Array(1...7))
        #expect(cache.pages[2].plainText == "read again")
    }

    @Test func undoingAReplacedTextKeepsWhatWasDoneToTheProjectElsewhere() throws {
        let previous = PageReading(pages[2])
        try #require(document.name == "As it was")
        try elsewhere { document, pages, context in
            document.name = "Renamed"
            context.delete(pages[7])
        }
        PageRecognitionService.restore(previous, to: pages[2], isPartOfBatch: true)
        #expect(document.name == "Renamed")
        #expect(document.unwrappedPages.count == 7)
        try container.mainContext.save()
        #expect(try stored { document, _ in document.name } == "Renamed")
    }

    @Test func theCacheOfAProjectThatIsGoneIsNotRead() throws {
        try elsewhere { document, _, context in context.delete(document) }
        #expect(TextExportCacheService.loadCache(from: document) == nil)
        #expect(TextExportCacheService.loadFreshCache(from: document) == nil)
        // Doesn't go on to make one from pages that are gone as well.
        TextExportCacheService.updateEntry(pageNumber: 1, attributedText: NSAttributedString(string: "typed"), pageLastModified: nil, in: document)
        #expect(!container.mainContext.hasChanges)
    }

    /// Writing the file on a full disk would end the app.
    @Test func withoutRoomOnTheDiskTheCacheStaysAsItWas() throws {
        let page = pages[2]
        page.attributedText = NSAttributedString(string: "typed here")
        var cache = try #require(TextExportCacheService.loadCache(from: document))
        cache.pages[2] = PageCacheEntry(from: page)
        var asked = 0
        TextExportCacheService.saveCache(cache, to: document) { _, bytes in
            asked = bytes
            return false
        }
        #expect(asked > 200_000)
        #expect(TextExportCacheService.loadCache(from: document)?.pages[2].plainText.hasPrefix("Page 3") == true)
        // Nobody takes it for the text the pages have now.
        #expect(TextExportCacheService.loadFreshCache(from: document) == nil)

        // The next save with room for it puts things right.
        TextExportCacheService.saveCache(cache, to: document) { _, _ in true }
        #expect(TextExportCacheService.loadFreshCache(from: document)?.pages[2].plainText == "typed here")
    }

    // MARK: The project's row

    @Test func askingWhetherTheStoreTakesASaveKeepsANameGivenElsewhere() throws {
        try #require(document.name == "As it was")
        try elsewhere { document, _, _ in document.name = "Renamed" }
        #expect(container.mainContext.canBeWritten(with: document))
        #expect(try stored { document, _ in document.name } == "Renamed")
        #expect(document.name == "Renamed")
    }

    @Test func savingTypedTextKeepsANameGivenElsewhere() throws {
        try #require(document.name == "As it was")
        let controller = PageTextController(page: pages[2])
        controller.performEdit(actionName: "Typing") { $0.append(NSAttributedString(string: "\ntyped here")) }
        try elsewhere { document, _, _ in document.name = "Renamed" }

        controller.saveNow()
        try stored { document, pages in
            #expect(document.name == "Renamed")
            #expect(pages[2].plainText.hasSuffix("typed here"))
        }
    }

    // MARK: Commands about a page that is gone

    @Test(arguments: [1, 2])
    func aCommandLeavesOutAPageThatIsGone(selected: Int) throws {
        let (state, undoManager) = makeState()
        try elsewhere { _, pages, context in context.delete(pages[2]) }
        // Page 3 is gone, page 4 is there.
        let chosen = Array(pages[2..<(2 + selected)])

        undoManager.beginUndoGrouping()
        state.rotatePages(chosen, by: 90)
        state.setFlag(.increaseContrast, to: true, for: chosen)
        undoManager.endUndoGrouping()
        #expect(pages[3].rotation == (selected == 2 ? 90 : 0))
        #expect(pages[3].increaseContrast == (selected == 2))
    }

    /// The project has an unsaved change and goes on listing the page; a query returns it, too, because it has one itself.
    @Test func aCommandLeavesOutAPageThatWasChangedHereAndIsGone() throws {
        let (state, undoManager) = makeState()
        document.name = "Renamed here"
        let chosen = Array(pages[2...3])
        undoManager.beginUndoGrouping()
        state.setFlag(.increaseContrast, to: true, for: chosen)
        try elsewhere { _, pages, context in context.delete(pages[2]) }

        state.rotatePages(chosen, by: 90)
        undoManager.endUndoGrouping()
        #expect(pages[2].rotation == 0)
        #expect(pages[3].rotation == 90)
    }

    /// Deleting keeps what the pages hold, for Undo, and reads all of it.
    @Test(arguments: [false, true])
    func deletingLeavesOutAPageThatIsGone(pageHasChanged: Bool) throws {
        let (state, _) = makeState()
        document.name = "Renamed here"
        if pageHasChanged { pages[6].increaseContrast = true }
        try elsewhere { _, pages, context in context.delete(pages[6]) }

        state.deletePages([pages[5], pages[6]], modelContext: container.mainContext)
        try container.mainContext.save()
        #expect(try stored { _, pages in pages.map { $0.plainText.prefix(6) } } == ["Page 1", "Page 2", "Page 3", "Page 4", "Page 5", "Page 8"])
    }

    @Test func undoingACleanupLeavesOutAPageThatIsGone() throws {
        // Read in another context: the pages here haven't read their texts yet.
        let ids = [pages[5], pages[6]].map(\.persistentModelID)
        let kept = try stored { _, pages in pages[5...6].map(SmartCleanupChange.StoredText.init(of:)) }
        let change = SmartCleanupChange(actionName: "Remove", pages: zip(ids, kept).map { .init(pageID: $0, before: $1, after: $1) })
        document.name = "Renamed here"
        try elsewhere { _, pages, context in context.delete(pages[6]) }

        let swapped = change.toggle(undoing: true, in: document) { $0 }
        #expect(swapped.map(\.persistentModelID) == [ids[0]])
    }

    @Test func aChapterNameIsNotLookedForInAPageThatIsGone() throws {
        document.name = "Renamed here"
        try elsewhere { _, pages, context in context.delete(pages[3]) }

        let evidence = try #require(ChapterTitleSuggester.evidence(forChapterStartingAt: pages[2]))
        #expect(evidence.dossier.documentPageCount == 7)
        let opening = try #require(evidence.dossier.followingPageText.split(separator: "\n").first)
        #expect(pages[4].plainText.contains(opening))
    }

    @Test func undoingAReplacedTextOfAPageThatIsGoneDoesNothing() throws {
        let (state, undoManager) = makeState()
        let page = pages[1]
        undoManager.beginUndoGrouping()
        state.registerTextReplacement(of: page, replacing: PageReading(page), actionName: "Recognize Text Again")
        undoManager.endUndoGrouping()
        // The page object hasn't read its layout since the row was looked up.
        try elsewhere { _, pages, _ in pages[1].rotation = 90 }
        page.refetch()
        try elsewhere { _, pages, context in context.delete(pages[1]) }

        undoManager.undo()
        #expect(!undoManager.canRedo)
    }
}
