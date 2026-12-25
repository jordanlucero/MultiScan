//
//  SmartCleanupChangeTests.swift
//  MultiScanTests
//
//  A cleanup that takes something from every page with one click: that it can be taken back, and that it isn't applied to pages it wasn't worked out for. Either going wrong removes lines nobody chose to remove, on pages nobody is looking at.
//

import Foundation
import SwiftData
import Testing
@testable import MultiScan

@Suite("Undoing a cleanup of several pages")
struct SmartCleanupChangeTests {
    let container = Fixtures.container()

    /// A project whose pages have a header and a number, open in a navigation state with an undo manager.
    private struct Session {
        let document: Document
        let pages: [Page]
        let model: SmartCleanupModel
        let state: NavigationState
        let undoManager = UndoManager()

        var texts: [String] { pages.map(\.plainText) }

        /// Applies one of the suggestions for page 1 and registers it, as one event of the app.
        @discardableResult
        func apply(_ id: String) async throws -> SmartCleanupChange {
            let structure = try #require(await model.structure())
            let option = try #require(SmartCleanupOption.options(from: structure, forPage: 1, labels: document.pageLabels()).first { $0.id.hasPrefix(id) })
            let change = try #require(model.apply(option, currentPageNumber: 1, liveController: nil))
            // The analysis that follows is of no interest here, and mustn't outlive the test's store.
            model.scheduleAnalysis(forPage: nil)
            undoManager.beginUndoGrouping()
            state.registerCleanup(change)
            undoManager.endUndoGrouping()
            return change
        }
    }

    private static func body(_ page: Int) -> String { Fixtures.prose(page).joined(separator: "\n") }

    private func makeSession(pageCount: Int = 4) -> Session {
        let document = Fixtures.makeProject(texts: (1...pageCount).map { "\($0)\nThe Great Book\n" + Self.body($0) }, in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        for page in pages {
            // Read an hour ago and not touched since, with a word in bold.
            let text = NSMutableAttributedString(attributedString: page.attributedText)
            text.addAttribute(.font, value: PageTextStyle.storageFont.applyingTraits(bold: true, italic: false), range: NSRange(location: 24, length: 6))
            page.attributedText = text
            page.lastModified = Date(timeIntervalSinceNow: -3600 + Double(page.pageNumber))
            page.markTextAsRead()
        }
        TextExportCacheService.buildInitialCache(for: document, from: pages)
        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("cleanup")))
        state.setupNavigation(for: document)
        let session = Session(document: document, pages: pages, model: SmartCleanupModel(document: document), state: state)
        session.undoManager.groupsByEvent = false
        state.undoManager = session.undoManager
        return session
    }

    @Test func everyPageComesBackWithOneUndo() async throws {
        let session = makeSession()
        let (pages, undoManager) = (session.pages, session.undoManager)
        let (stored, texts) = (pages.map(\.richTextData), session.texts)
        try await session.apply("numbers")
        let cleaned = session.texts
        let cleanedData = pages.map(\.richTextData)
        #expect(cleaned == (1...4).map { "The Great Book\n" + Self.body($0) })
        #expect(undoManager.undoActionName == "Remove Page Number")
        // Reviewed since. That is no edit of the text, and not the cleanup's to take back.
        pages[1].isDone = true

        undoManager.undo()
        #expect(session.texts == texts)
        #expect(pages.map(\.richTextData) == stored)
        #expect(pages.allSatisfy { !$0.isTextEditedSinceRead })
        #expect(pages.map(\.isDone) == [false, true, false, false])
        #expect(TextExportCacheService.loadFreshCache(from: session.document)?.pages.map(\.plainText) == texts)
        #expect(!undoManager.canUndo)

        #expect(undoManager.redoActionName == "Remove Page Number")
        undoManager.redo()
        #expect(session.texts == cleaned)
        #expect(pages.map(\.richTextData) == cleanedData)
        #expect(TextExportCacheService.loadFreshCache(from: session.document)?.pages.map(\.plainText) == cleaned)
        undoManager.undo()
        #expect(pages.map(\.richTextData) == stored)
    }

    @Test func aPageThatWasEditedSinceKeepsItsText() async throws {
        let session = makeSession()
        let (pages, undoManager, texts) = (session.pages, session.undoManager, session.texts)
        try await session.apply("numbers")
        pages[1].attributedText = NSAttributedString(string: "corrected by hand", attributes: [.font: PageTextStyle.storageFont])
        // The words are the same, the formatting isn't: an edit as well.
        let formatted = NSMutableAttributedString(attributedString: pages[2].attributedText)
        formatted.addAttribute(.underlineStyle, value: 1, range: NSRange(location: 0, length: 3))
        pages[2].attributedText = formatted
        let underlined = pages[2].richTextData
        TextExportCacheService.buildInitialCache(for: session.document, from: pages)

        undoManager.undo()
        #expect(pages[0].plainText == texts[0])
        #expect(pages[1].plainText == "corrected by hand")
        #expect(pages[2].richTextData == underlined)
        #expect(pages[3].plainText == texts[3])
        #expect(TextExportCacheService.loadFreshCache(from: session.document)?.pages.map(\.plainText) == session.texts)

        undoManager.redo()
        #expect(pages[0].plainText == "The Great Book\n" + Self.body(1))
        #expect(pages[1].plainText == "corrected by hand")
        #expect(pages[2].richTextData == underlined)
    }

    /// The second cleanup's undo leaves what the first one wrote, with a new date. That is no edit.
    @Test func severalCleanupsAreUndoneOneAfterTheOther() async throws {
        let session = makeSession()
        let (texts, undoManager) = (session.texts, session.undoManager)
        try await session.apply("numbers")
        let withoutNumbers = session.texts
        try await session.apply("headers-")
        #expect(session.texts == (1...4).map(Self.body))
        #expect(undoManager.undoActionName == "Remove Header")

        undoManager.undo()
        #expect(session.texts == withoutNumbers)
        undoManager.undo()
        #expect(session.texts == texts)
        undoManager.redo()
        undoManager.redo()
        #expect(session.texts == (1...4).map(Self.body))
    }

    @Test func aPageThatWasDeletedAndBroughtBackIsStillPartOfIt() async throws {
        let session = makeSession()
        let undoManager = session.undoManager
        let texts = session.texts
        try await session.apply("numbers")
        undoManager.beginUndoGrouping()
        session.state.deletePages([session.pages[2]], modelContext: container.mainContext)
        undoManager.endUndoGrouping()

        undoManager.undo()
        undoManager.undo()
        #expect(Fixtures.sortedPages(of: session.document).map(\.plainText) == texts)
    }

    @Test func nothingOfItStaysBehindWhenTheProjectCloses() async throws {
        let session = makeSession()
        try await session.apply("numbers")
        #expect(session.undoManager.canUndo)
        session.state.forgetUndo()
        #expect(!session.undoManager.canUndo)
    }

    #if os(macOS)
    /// ⌘Z goes to the editor while it has focus, and has to find the cleanup there — all of it, not only the page on screen.
    @Test func undoInTheEditorTakesBackEveryPage() async throws {
        let session = makeSession()
        let (pages, state, texts) = (session.pages, session.state, session.texts)
        let change = try await session.apply("numbers")
        let cleaned = session.texts

        let controller = PageTextController(page: pages[0])
        controller.historyOrigin = state.historyOrigin(for: change)
        let editor = PageTextView.makeScrollable(editable: true)
        controller.attach(editor.textView)
        let history = controller.editorUndoManager
        #expect(history.undoActionName == "Remove Page Number")

        // Typed and taken back again: saved both times, by an editor that writes the page its own way.
        editor.textView.contentStorage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "TYPED ")
        controller.textDidChange()
        controller.saveNow()
        editor.textView.contentStorage.replaceCharacters(in: NSRange(location: 0, length: 6), with: "")
        controller.textDidChange()

        history.undo()
        #expect(session.texts == texts)
        #expect(editor.textView.string == texts[0])
        // The window doesn't offer to undo what is undone.
        #expect(!session.undoManager.canUndo)

        session.undoManager.beginUndoGrouping()
        history.redo()
        session.undoManager.endUndoGrouping()
        #expect(session.texts == cleaned)
        #expect(editor.textView.string == cleaned[0])
        session.undoManager.undo()
        #expect(session.texts == texts)
    }

    /// The window's undo leaves the page in the editor alone when it was edited since. The cleanup is still in that editor's history then, and must not be done again on the other pages from there.
    @Test func undoInTheEditorAfterUndoInTheWindow() async throws {
        let session = makeSession()
        let (pages, state, texts) = (session.pages, session.state, session.texts)
        let change = try await session.apply("numbers")
        let cleaned = session.texts

        let controller = PageTextController(page: pages[0])
        controller.historyOrigin = state.historyOrigin(for: change)
        let editor = PageTextView.makeScrollable(editable: true)
        controller.attach(editor.textView)
        let history = controller.editorUndoManager
        func type(_ text: String, replacing length: Int) {
            editor.textView.contentStorage.replaceCharacters(in: NSRange(location: 0, length: length), with: text)
            controller.textDidChange()
            controller.saveNow()
        }

        type("TYPED ", replacing: 0)
        session.undoManager.undo()
        #expect(session.texts == ["TYPED " + cleaned[0]] + texts[1...])
        type("", replacing: 6)

        // What is left of the cleanup is undone, and nothing else.
        history.undo()
        #expect(session.texts == texts)
        #expect(!change.isInEffect)
        #expect(session.undoManager.canRedo && !session.undoManager.canUndo)
        // Doing it again does all of it again.
        session.undoManager.beginUndoGrouping()
        history.redo()
        session.undoManager.endUndoGrouping()
        #expect(session.texts == cleaned)
        #expect(session.undoManager.canUndo)
        session.undoManager.undo()
        #expect(session.texts == texts)
    }
    #endif

    @Test func theSameTextWrittenByTheEditorIsTheSame() throws {
        let page = Page(pageNumber: 1, text: "", imageData: nil)
        let text = NSMutableAttributedString(string: "Heading\nSome text\n", attributes: [.font: PageTextStyle.storageFont])
        text.addAttribute(.font, value: PageTextStyle.headingFont(level: 2, base: PageTextStyle.storageFont), range: NSRange(location: 0, length: 7))
        text.append(InlineAttachments.attributedString(for: InlineAttachments.makeCaptureAttachment(captureID: UUID()), font: PageTextStyle.storageFont))
        page.attributedText = text
        let stored = try #require(page.richTextData)

        let shown = RichTextArchiver.normalizedForDisplay(page.attributedText)
        let saved = try #require(RichTextArchiver.richTextData(from: RichTextArchiver.normalizedForStorage(shown)))
        #expect(SmartCleanupChange.StoredText.isSameText(stored, saved))

        let edited = NSMutableAttributedString(attributedString: page.attributedText)
        edited.addAttribute(.strikethroughStyle, value: 1, range: NSRange(location: 8, length: 4))
        #expect(!SmartCleanupChange.StoredText.isSameText(stored, try #require(RichTextArchiver.richTextData(from: edited))))
        let other = NSMutableAttributedString(attributedString: page.attributedText)
        other.replaceCharacters(in: NSRange(location: other.length - 1, length: 1), with: InlineAttachments.attributedString(for: InlineAttachments.makeCaptureAttachment(captureID: UUID()), font: PageTextStyle.storageFont))
        #expect(!SmartCleanupChange.StoredText.isSameText(stored, try #require(RichTextArchiver.richTextData(from: other))))
    }
}

@Suite("Cleanup suggestions that are out of date")
struct SmartCleanupStalenessTests {
    let container = Fixtures.container()

    private func options(of model: SmartCleanupModel, for document: Document, page: Int) async throws -> [SmartCleanupOption] {
        SmartCleanupOption.options(from: try #require(await model.structure()), forPage: page, labels: document.pageLabels())
    }

    /// A chapter's title on its first page, and the same words as the header of the pages after it.
    private var chapter: [String] {
        (1...6).map { "THE SIEGE\n" + ($0 == 1 ? "\n" : "") + Fixtures.prose($0).joined(separator: "\n") }
    }

    @Test func aHeaderIsNotRemovedFromPagesThatHaveMovedSince() async throws {
        let document = Fixtures.makeProject(texts: chapter, in: container.mainContext)
        let model = SmartCleanupModel(document: document)
        defer { model.scheduleAnalysis(forPage: nil) }
        let option = try #require(try await options(of: model, for: document, page: 3).first { $0.id.hasPrefix("headers-") })
        model.scheduleAnalysis(forPage: 3)
        #expect(!model.options.isEmpty)

        // A page is put in front: what was page 1, with the title, is page 2.
        for page in document.unwrappedPages { page.pageNumber += 1 }
        let added = Page(pageNumber: 1, text: "Frontispiece", imageData: nil, originalFileName: "front.jpg")
        added.document = document
        document.pages?.append(added)
        TextExportCacheService.shiftEntries(from: 1, by: 1, in: document)
        TextExportCacheService.replaceEntries(for: [added], in: document)
        let texts = Fixtures.sortedPages(of: document).map(\.plainText)

        // What `ReviewView` does when the page order changes: nothing is offered until it has been worked out again.
        model.forgetAnalysis()
        model.scheduleAnalysis(forPage: 4)
        #expect(model.options.isEmpty)
        #expect(model.isAnalyzing)

        // Chosen all the same, from a menu that was open — with the old analysis, and with a new one.
        #expect(model.apply(option, currentPageNumber: 4, liveController: nil) == nil)
        _ = await model.structure()
        #expect(model.apply(option, currentPageNumber: 4, liveController: nil) == nil)
        #expect(Fixtures.sortedPages(of: document).map(\.plainText) == texts)
    }

    /// The page's own number is gone, and the finder takes the next best line for it: a figure in a list. Nobody was offered that one.
    @Test func aNumberDeletedByHandIsNotLookedForInTheText() async throws {
        let texts = (1...5).map { page in (Fixtures.prose(page) + ["\(page + 34)"]).joined(separator: "\n") }
        let document = Fixtures.makeProject(texts: texts, in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[2]
        let model = SmartCleanupModel(document: document)
        defer { model.scheduleAnalysis(forPage: nil) }
        let offered = try await options(of: model, for: document, page: 3)
        let everywhere = try #require(offered.first { $0.id == "numbers" })
        let here = try #require(offered.first { $0.id.hasPrefix("number-") })
        #expect(everywhere.pieces[3]?.count == 1)

        // The number at the foot is deleted, and the list has a line with the same figure.
        let corrected = Fixtures.prose(3).joined(separator: "\n") + "\n37\nbarrels in all."
        let controller = PageTextController(page: page)
        controller.performEdit(actionName: "") { $0.mutableString.setString(corrected) }

        // The analysis from before the edit isn't good enough.
        #expect(model.apply(everywhere, currentPageNumber: 3, liveController: controller) == nil)
        #expect(page.plainText == corrected)
        // A new one finds "37" again. It is not the one that was offered.
        let structure = try #require(await model.structure())
        #expect(structure[page: 3]?.furniture.map(\.text) == ["37"])
        #expect(model.apply(here, currentPageNumber: 3, liveController: controller) == nil)
        #expect(page.plainText == corrected)
        // The other pages still lose theirs.
        _ = await model.structure()
        let change = try #require(model.apply(everywhere, currentPageNumber: 3, liveController: controller))
        #expect(!change.covers(page))
        #expect(change.pages.count == 4)
        #expect(page.plainText == corrected)
    }

    /// The header is deleted by hand, and the chapter's title with the same words is the first line now, exactly where the header was.
    @Test func aTitleThatMovedIntoTheHeadersPlaceIsKept() async throws {
        let texts = (1...12).map { page in (["THE SIEGE"] + (page == 6 ? ["THE SIEGE"] : []) + Fixtures.prose(page)).joined(separator: "\n") }
        let document = Fixtures.makeProject(texts: texts, in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[5]
        let model = SmartCleanupModel(document: document)
        defer { model.scheduleAnalysis(forPage: nil) }
        let offered = try await options(of: model, for: document, page: 5)
        let option = try #require(offered.first { $0.id.hasPrefix("headers-") })
        try #require(option.pieces[6]?.first?.range.location == 0)

        let corrected = (["THE SIEGE"] + Fixtures.prose(6)).joined(separator: "\n")
        page.attributedText = NSAttributedString(string: corrected, attributes: [.font: PageTextStyle.storageFont])
        // It is found, and in the same place.
        let structure = try #require(await model.structure())
        try #require(structure[page: 6]?.furniture.map(\.range.location) == [0])
        let change = try #require(model.apply(option, currentPageNumber: 5, liveController: nil))
        #expect(change.pages.count == 11)
        #expect(page.plainText == corrected)
    }

    /// The same at the foot: a figure is the last line of the text, over the page's number.
    @Test func aFigureThatMovedIntoTheNumbersPlaceIsKept() async throws {
        let texts = (1...5).map { page in (Fixtures.prose(page) + (page == 3 ? ["37"] : []) + ["\(page + 34)"]).joined(separator: "\n") }
        let document = Fixtures.makeProject(texts: texts, in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[2]
        let model = SmartCleanupModel(document: document)
        defer { model.scheduleAnalysis(forPage: nil) }
        let option = try #require(try await options(of: model, for: document, page: 3).first { $0.id == "numbers" })
        try #require(option.pieces[3]?.map(\.lengthAfter) == [0])

        let corrected = (Fixtures.prose(3) + ["37"]).joined(separator: "\n")
        page.attributedText = NSAttributedString(string: corrected, attributes: [.font: PageTextStyle.storageFont])
        let structure = try #require(await model.structure())
        try #require(structure[page: 3]?.furniture.map(\.lengthAfter) == [0])
        let change = try #require(model.apply(option, currentPageNumber: 3, liveController: nil))
        #expect(change.pages.count == 4)
        #expect(page.plainText == corrected)
    }

    /// Correcting a word is no reason to refuse: the header and the number are where they were, seen from their end of the page.
    @Test func anEditInTheTextDoesNotStopACleanup() async throws {
        let texts = (1...5).map { page in (["The Great Book"] + Fixtures.prose(page) + ["\(page + 34)"]).joined(separator: "\n") }
        let document = Fixtures.makeProject(texts: texts, in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[2]
        let model = SmartCleanupModel(document: document)
        defer { model.scheduleAnalysis(forPage: nil) }
        let offered = try await options(of: model, for: document, page: 3)
        let controller = PageTextController(page: page)
        controller.performEdit(actionName: "") { $0.mutableString.insert("Some more words. ", at: 15) }
        // As `ReviewView` does before it asks for the analysis.
        controller.saveNow()

        for id in ["numbers", "headers-"] {
            _ = await model.structure()
            let option = try #require(offered.first { $0.id.hasPrefix(id) })
            let change = try #require(model.apply(option, currentPageNumber: 3, liveController: controller))
            #expect(change.pages.count == 5)
        }
        #expect(page.plainText == "Some more words. " + Fixtures.prose(3).joined(separator: "\n"))
    }

    /// Two devices each added a page: both are the last one. The number doesn't say which of them an entry of the cache is.
    @Test func nothingIsRemovedWhileTwoPagesHaveTheSameNumber() async throws {
        let document = Fixtures.makeProject(texts: chapter, in: container.mainContext)
        let model = SmartCleanupModel(document: document)
        defer { model.scheduleAnalysis(forPage: nil) }
        let option = try #require(try await options(of: model, for: document, page: 3).first { $0.id.hasPrefix("headers-") })

        let other = Page(pageNumber: 6, text: "THE SIEGE\nFrom the other device", imageData: nil, originalFileName: "other.jpg")
        other.document = document
        document.pages?.append(other)
        func texts() -> [String?: String] { Dictionary(document.unwrappedPages.map { ($0.originalFileName, $0.plainText) }, uniquingKeysWith: { first, _ in first }) }
        let before = texts()

        #expect(await model.structure() == nil)
        #expect(model.apply(option, currentPageNumber: 3, liveController: nil) == nil)
        #expect(texts() == before)
    }

    /// An entry without a date counts as current even when it isn't.
    @Test func anOldCopyInTheCacheIsNotWrittenOverThePage() async throws {
        let document = Fixtures.makeProject(texts: chapter, in: container.mainContext)
        var cache = try #require(TextExportCacheService.loadCache(from: document))
        cache.pages = cache.pages.map {
            PageCacheEntry(pageNumber: $0.pageNumber, fileName: $0.fileName, rtfData: $0.rtfData, plainText: $0.plainText, wordCount: $0.wordCount, charCount: $0.charCount, pageLastModified: nil)
        }
        TextExportCacheService.saveCache(cache, to: document)
        // Corrected on another device, whose cache didn't make it here.
        let page = Fixtures.sortedPages(of: document)[3]
        page.attributedText = NSAttributedString(string: chapter[3] + "\nA correction.", attributes: [.font: PageTextStyle.storageFont])

        let model = SmartCleanupModel(document: document)
        defer { model.scheduleAnalysis(forPage: nil) }
        let option = try #require(try await options(of: model, for: document, page: 3).first { $0.id.hasPrefix("headers-") })
        #expect(model.apply(option, currentPageNumber: 3, liveController: nil) != nil)
        #expect(page.plainText == Fixtures.prose(4).joined(separator: "\n") + "\nA correction.")
    }

    /// Another device can bring the pages and the cache out of step more than once while a project is open.
    /// A text that is ahead of the cache is analyzed as it is, and the cache is left to whoever is typing. One that doesn't match the pages in any other way is made again.
    @Test func aCacheThatStopsMatchingIsMendedOrRebuiltEveryTime() async throws {
        let document = Fixtures.makeProject(texts: chapter, in: container.mainContext)
        let model = SmartCleanupModel(document: document)
        defer { model.scheduleAnalysis(forPage: nil) }
        #expect(await model.structure() != nil)
        let first = document.textExportCache

        for round in 1...2 {
            // A page edited elsewhere: its text arrives, the cache doesn't.
            Fixtures.sortedPages(of: document)[round].attributedText = NSAttributedString(string: "Edited \(round)", attributes: [.font: PageTextStyle.storageFont])
            #expect(TextExportCacheService.loadFreshCache(from: document) == nil)
            #expect(await model.structure() != nil)
            #expect(document.textExportCache == first)
        }
        for _ in 1...2 {
            // A page was added elsewhere, and the cache that came is the one from before.
            var short = try #require(TextExportCacheService.loadCache(from: document))
            short.pages.removeLast()
            TextExportCacheService.saveCache(short, to: document)
            model.forgetAnalysis()
            #expect(await model.structure() != nil)
            #expect(TextExportCacheService.loadFreshCache(from: document) != nil)
        }
        // Or the pages were there already, and the other device's cache arrives after them.
        document.textExportCache = first
        model.forgetAnalysis()
        #expect(await model.structure() != nil)
    }

    /// While several pages are read again the cache is behind on purpose, and is written once at the end.
    @Test func theCacheIsNotRebuiltWhileSeveralPagesAreReadAgain() async throws {
        let document = Fixtures.makeProject(texts: chapter, in: container.mainContext)
        let model = SmartCleanupModel(document: document)
        defer { model.scheduleAnalysis(forPage: nil) }
        let before = document.textExportCache

        model.isCacheBehind = true
        Fixtures.sortedPages(of: document)[1].attributedText = NSAttributedString(string: "Read again", attributes: [.font: PageTextStyle.storageFont])
        #expect(await model.structure() == nil)
        #expect(document.textExportCache == before)

        // (`NavigationState.finishBatch` writes it then.)
        model.isCacheBehind = false
        #expect(await model.structure() != nil)
        #expect(document.textExportCache == before)
    }
}

/// A page is corrected on another device while the project is open here. The correction is in the store, and the page object still says what it said before.
@Suite("Cleaning up pages that another device has changed")
final class SmartCleanupOtherDeviceTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "cleanup-\(UUID().uuidString)")
    private let here: ModelContainer
    private let elsewhere: ModelContainer
    private let texts = (1...4).map { "\($0)\nThe Great Book\n" + Fixtures.prose($0).joined(separator: "\n") }

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func open(_ url: URL) throws -> ModelContainer {
            try ModelContainer(
                for: Document.self, Page.self, PageCapture.self, SharedScan.self, SchemaMetadata.self,
                configurations: ModelConfiguration(url: url, cloudKitDatabase: .none)
            )
        }
        here = try open(folder.appending(path: "test.store"))
        elsewhere = try open(folder.appending(path: "test.store"))
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    private func correct(page number: Int, to text: String) throws {
        let context = ModelContext(elsewhere)
        let page = try #require(try context.fetch(FetchDescriptor<Page>(predicate: #Predicate { $0.pageNumber == number })).first)
        page.attributedText = NSAttributedString(string: text, attributes: [.font: PageTextStyle.storageFont])
        try context.save()
    }

    private func storedTexts() throws -> [String] {
        try ModelContext(elsewhere).fetch(FetchDescriptor<Page>(sortBy: [SortDescriptor(\.pageNumber)])).map(\.attributedText.string)
    }

    private func numbers(of model: SmartCleanupModel, in document: Document) async throws -> SmartCleanupOption {
        let structure = try #require(await model.structure())
        return try #require(SmartCleanupOption.options(from: structure, forPage: 1, labels: document.pageLabels()).first { $0.id == "numbers" })
    }

    @Test func undoingLeavesTheCorrectionAlone() async throws {
        let document = Fixtures.makeProject(texts: texts, in: here.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        let model = SmartCleanupModel(document: document)
        let option = try await numbers(of: model, in: document)
        let change = try #require(model.apply(option, currentPageNumber: 1, liveController: nil))
        model.scheduleAnalysis(forPage: nil)
        #expect(change.pages.count == 4)

        try correct(page: 3, to: "Corrected")
        // Held, and not looked up since.
        try #require(pages[2].plainText != "Corrected")
        #expect(change.toggle(undoing: true, in: document, currentIdentity: { $0 }).count == 3)
        #expect(try storedTexts() == [texts[0], texts[1], "Corrected", texts[3]])
        #expect(pages[2].plainText == "Corrected")
    }

    @Test func cleaningUpKeepsTheCorrection() async throws {
        let document = Fixtures.makeProject(texts: texts, in: here.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        let model = SmartCleanupModel(document: document)
        defer { model.scheduleAnalysis(forPage: nil) }
        let option = try await numbers(of: model, in: document)
        // Read after the analysis, which looks the pages up again: an object holds on to what has been read since.
        _ = pages.map { ($0.richTextData, $0.plainText) }

        try correct(page: 3, to: texts[2] + "\nCorrected")
        try #require(pages[2].plainText == texts[2])
        // Not with the analysis from before the correction.
        #expect(model.apply(option, currentPageNumber: 1, liveController: nil) == nil)
        model.scheduleAnalysis(forPage: nil)
        #expect(try storedTexts() == [texts[0], texts[1], texts[2] + "\nCorrected", texts[3]])

        // With a new one, on the page as it is now.
        _ = await model.structure()
        #expect(model.apply(option, currentPageNumber: 1, liveController: nil)?.pages.count == 4)
        let cleaned = texts.map { String($0.dropFirst(2)) }
        #expect(try storedTexts() == [cleaned[0], cleaned[1], cleaned[2] + "\nCorrected", cleaned[3]])
    }

    /// The analysis alone notices as well, so nothing is suggested from the text before.
    @Test func theAnalysisIsOfTheTextInTheStore() async throws {
        let document = Fixtures.makeProject(texts: texts, in: here.mainContext)
        let model = SmartCleanupModel(document: document)
        #expect(await model.structure()?[page: 3]?.furniture.isEmpty == false)
        try correct(page: 3, to: "Corrected")
        #expect(await model.structure()?[page: 3]?.furniture == [])
        // And one that is gone. (Saved first, as the app does by itself: a project with unsaved changes isn't looked up again.)
        try here.mainContext.save()
        let context = ModelContext(elsewhere)
        context.delete(try #require(try context.fetch(FetchDescriptor<Page>(predicate: #Predicate { $0.pageNumber == 4 })).first))
        try context.save()
        #expect(await model.structure()?.pages.map(\.pageNumber) == [1, 2, 3])
    }

    /// With every page turn it is asked for again, and looking up all pages of a long project stops the app for a moment. It is told here by a change the analysis doesn't depend on: the page object would show it.
    @Test func thePagesAreNotLookedUpForAnAnalysisThatIsStillGood() async throws {
        let document = Fixtures.makeProject(texts: texts, in: here.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        let model = SmartCleanupModel(document: document)
        #expect(await model.structure() != nil)
        try #require(!pages[0].isDone)

        let context = ModelContext(elsewhere)
        try #require(try context.fetch(FetchDescriptor<Page>(predicate: #Predicate { $0.pageNumber == 1 })).first).isDone = true
        try context.save()
        #expect(await model.structure() != nil)
        #expect(!pages[0].isDone)
        document.refetchWithPages()
        #expect(pages[0].isDone)
    }
}
